// Messaging logic on top of Veilid. Wire-compatible with the Rust CLI in ../src/main.rs.
//
// Each conversation is one DHT record with two writers, created by the inviter:
//   side 0 (inviter, the record owner)   the first half of the subkeys
//   side 1 (invitee, a schema member)    the second half
// Within a side, the first subkey is a header (next sequence number and the
// writer's current private route) and the rest is a ring of recent messages.
// New conversations have 128 subkeys per side; older ones have 32.
//
// The invite code carries the record key, which includes the record's encryption
// key, and the invitee's writer keypair. Only the two holders can read or write.
//
// Each side also has its own identity keypair, generated on its own device and
// published in its header. Messages are signed with it and encrypted with a key
// agreed between the two identities, so a party who only intercepted the invite
// code cannot read them, and neither side can forge the other's messages. The
// peer's identity is pinned the first time it is seen; comparing the safety code
// out of band detects an attacker who used an intercepted invite first.
//
// Delivery paths:
//   route  an app call over the peer's private route; instant, needs both online
//   dht    the message is written to the record; the peer reads it when next online

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:veilid/veilid.dart';

/// Subkeys per side in new conversations. Veilid limits each value to 1 MiB
/// divided by the record's subkey count, so more subkeys keep more messages
/// but make the longest possible one shorter: 128 per side keeps 127 messages
/// of up to about 2,800 bytes of text, and leaves room for the header, whose
/// route alone can exceed 1,400 bytes.
const _sideSubkeys = 128;

/// Subkeys per side in conversations created before the count was configurable
const _legacySideSubkeys = 32;
const maxTextBytes = 4096;

/// Bytes Veilid adds to a value when it encrypts it for the record
const _valueOverhead = 64;
const _pollInterval = Duration(seconds: 20);

/// How many missed messages to fetch from the DHT at the same time
const _fetchBatch = 16;
final _domain = utf8.encode('kast1');
const _native = MethodChannel('kast/native');

int _nowMs() => DateTime.now().millisecondsSinceEpoch;

class ChatMessage {
  ChatMessage({
    required this.mine,
    required this.seq,
    required this.ts,
    required this.text,
    this.info = '',
  });

  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
    mine: j['mine'] as bool,
    seq: j['seq'] as int,
    ts: j['ts'] as int,
    text: j['text'] as String,
    info: (j['info'] as String?) ?? '',
  );

  final bool mine;
  final int seq;
  final int ts;
  final String text;

  /// How the message travelled; shown when delivery details are turned on
  String info;

  /// Whether our message is safely stored on the network for the contact
  bool get stored => info.contains('stored in DHT');

  /// Whether the contact's device confirmed receiving our message
  bool get delivered => info.contains('acknowledged');

  Map<String, dynamic> toJson() => {
    'mine': mine,
    'seq': seq,
    'ts': ts,
    'text': text,
    'info': info,
  };
}

class Conversation {
  Conversation({
    required this.name,
    required this.id,
    required this.record,
    required this.writer,
    required this.side,
    required this.identity,
    this.peerIdentity,
    this.invite,
    this.nextSeq = 1,
    this.seenFloor = 0,
    this.slots = _legacySideSubkeys,
  }) : key = RecordKey.fromString(record);

  factory Conversation.fromJson(Map<String, dynamic> j) {
    final c = Conversation(
      name: j['name'] as String,
      id: j['id'] as String,
      record: j['record'] as String,
      writer: j['writer'] as String,
      side: j['side'] as int,
      identity: j['identity'] as String,
      peerIdentity: j['peer_identity'] as String?,
      invite: j['invite'] as String?,
      nextSeq: j['next_seq'] as int,
      seenFloor: (j['seen_floor'] as int?) ?? 0,
      slots: (j['slots'] as int?) ?? _legacySideSubkeys,
    );
    c.seenExtra.addAll(((j['seen_extra'] as List?) ?? []).cast<int>());
    c.unread = (j['unread'] as int?) ?? 0;
    c.messages.addAll(
      ((j['history'] as List?) ?? []).map(
        (m) => ChatMessage.fromJson(m as Map<String, dynamic>),
      ),
    );
    return c;
  }

  /// Our name for the contact
  String name;

  /// Random id shared by both sides; tags direct messages
  final String id;

  /// The conversation's record key, including its encryption key
  final String record;

  /// Our writer keypair for our side of the record
  final String writer;

  /// 0 if we created the conversation, 1 if we were invited
  final int side;

  /// Our identity keypair for this conversation; never leaves this device
  final String identity;

  /// The contact's identity public key, pinned when first seen
  String? peerIdentity;

  /// The invite code, kept by the inviter so it can be shown again
  final String? invite;

  /// Subkeys per side of the record
  final int slots;

  /// How many of each side's latest messages the record keeps
  int get ring => slots - 1;

  /// Largest value Veilid accepts in this record
  int get maxValue => min(32768, 1048576 ~/ (2 * slots)) - _valueOverhead;

  int headerSlot(int side) => side * slots;
  int slot(int side, int seq) => headerSlot(side) + 1 + (seq - 1) % ring;

  final RecordKey key;
  int nextSeq;
  int seenFloor;
  final Set<int> seenExtra = {};

  int unread = 0;
  final List<ChatMessage> messages = [];

  // Not persisted
  bool open = false;

  /// Short code both sides can compare to confirm nobody sits between them
  String? safetyCode;

  /// Set when the contact's side shows a different identity than the pinned one
  bool identityChanged = false;

  /// Whether the contact has accepted the invite
  bool get peerJoined => peerIdentity != null;
  String? peerRouteB64;
  RouteId? peerRoute;

  int get peerSide => 1 - side;

  /// When the conversation last saw a message, for sorting
  int get lastActivity => messages.isEmpty ? 0 : messages.last.ts;

  /// Stable id for this conversation's notification (the service uses 1000)
  int get notificationId =>
      id.codeUnits.fold(7, (h, u) => (h * 31 + u) & 0x3fffffff) | 0x40000000;
  bool seen(int seq) => seq <= seenFloor || seenExtra.contains(seq);

  Map<String, dynamic> toJson() => {
    'name': name,
    'id': id,
    'record': record,
    'writer': writer,
    'side': side,
    'identity': identity,
    'peer_identity': peerIdentity,
    'invite': invite,
    'next_seq': nextSeq,
    'seen_floor': seenFloor,
    'slots': slots,
    'seen_extra': seenExtra.toList(),
    'unread': unread,
    'history': messages.map((m) => m.toJson()).toList(),
  };
}

enum EnginePhase { starting, ready, failed }

/// What to do on a metered network: mobile data, or Wi-Fi that Android treats
/// as metered, such as a phone hotspot
enum MeteredPolicy {
  /// Treat it like any other network
  use,

  /// Hold back until the user agrees, in the app or from a notification
  ask,

  /// Stay disconnected until the user connects by hand in the app; that
  /// lasts while the app is on screen, and nothing runs in the background
  manual,

  /// Never connect on it
  never,
}

/// The connection as the user should see it
enum Link { connecting, online, offline, metered, failed }

class ChatEngine extends ChangeNotifier {
  EnginePhase phase = EnginePhase.starting;
  String status = 'Starting…';
  final List<Conversation> conversations = [];
  final List<String> log = [];

  /// The conversation on screen, whose incoming messages count as read
  Conversation? viewing;

  /// Whether the app is on screen; when it is not, new messages are notified
  bool inForeground = true;

  /// Whether to stay connected while the app is in the background. Off by
  /// default: a connected node moves hundreds of megabytes per hour.
  bool backgroundReceive = false;

  /// Minutes between brief background checks for messages; 0 for none. Only
  /// used when [backgroundReceive] is off.
  int checkMinutes = 0;

  /// Completes when [start] has finished, whether or not it connected
  final Completer<void> _startup = Completer<void>();

  /// Whether the user switched the connection off by hand. Kept across
  /// restarts, so the app never joins the network until it is switched on.
  bool offline = false;

  /// Whether the network in use is metered: mobile data, or Wi-Fi that Android
  /// treats as metered, such as a phone hotspot
  bool metered = false;

  /// Whether the user chose to connect on the current metered network anyway.
  /// Forgotten as soon as the network stops being metered.
  bool allowMetered = false;

  MeteredPolicy meteredPolicy = MeteredPolicy.ask;

  /// Whether the user was already asked about the current metered network
  bool _askedMetered = false;

  /// Whether the app is holding back from the network because it is metered
  bool get meteredHold =>
      metered &&
      switch (meteredPolicy) {
        MeteredPolicy.use => false,
        MeteredPolicy.ask || MeteredPolicy.manual => !allowMetered,
        MeteredPolicy.never => true,
      };

  /// Whether chat bubbles show how each message travelled
  bool showDetails = false;

  Link get link => offline
      ? Link.offline
      : meteredHold
      ? Link.metered
      : phase == EnginePhase.ready
      ? Link.online
      : phase == EnginePhase.failed
      ? Link.failed
      : Link.connecting;

  /// Whether the node is detached from the network
  bool _suspended = false;

  bool get _wantDetached =>
      offline || meteredHold || (!inForeground && !backgroundReceive);

  String get _detachedStatus =>
      offline ? 'Offline' : 'Not connecting: metered network';

  /// Whether the connection switch can be used right now
  bool get canSwitchConnection => phase == EnginePhase.ready || _suspended;
  Timer? _routeRetry;

  late File _profileFile;
  late VeilidRoutingContext _rc;
  late VeilidCryptoSystem _cs;
  RouteBlob? _ownRoute;
  Timer? _pollTimer;
  StreamSubscription<VeilidUpdate>? _updates;

  /// Chain that runs network work one step at a time, in order
  Future<void> _queue = Future.value();

  Future<void> _serial(String what, Future<void> Function() f) {
    final next = _queue.then((_) async {
      try {
        await f();
      } on Object catch (e) {
        _log('$what failed: $e');
      }
    });
    _queue = next;
    return next;
  }

  void _log(String line) {
    debugPrint('[kast] $line');
    log.add(line);
    if (log.length > 200) {
      log.removeAt(0);
    }
    notifyListeners();
  }

  void _setStatus(EnginePhase p, String s) {
    phase = p;
    status = s;
    _log(s);
  }

  Future<T> _retry<T>(
    String what,
    Future<T> Function() f, {
    int attempts = 60,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await f();
      } on VeilidAPIExceptionTryAgain {
        if (attempt >= attempts) rethrow;
      } on VeilidAPIExceptionTimeout {
        if (attempt >= attempts) rethrow;
      }
      if (attempt == 0) {
        _log('$what: network not ready, retrying');
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  // ---------------------------------------------------------------- profile

  Future<void> _loadProfile() async {
    final dir = await getApplicationSupportDirectory();
    _profileFile = File('${dir.path}/kast_profile_v3.json');
    if (!_profileFile.existsSync()) {
      return;
    }
    final j = jsonDecode(await _profileFile.readAsString()) as Map<String, dynamic>;
    backgroundReceive = (j['background_receive'] as bool?) ?? false;
    offline = (j['offline'] as bool?) ?? false;
    checkMinutes = (j['check_minutes'] as int?) ?? 0;
    meteredPolicy = MeteredPolicy.values.asNameMap()[j['metered_policy']] ?? MeteredPolicy.ask;
    allowMetered =
        meteredPolicy != MeteredPolicy.manual && ((j['metered_allowed'] as bool?) ?? false);
    _askedMetered = (j['metered_asked'] as bool?) ?? false;
    showDetails = (j['show_details'] as bool?) ?? false;
    conversations.addAll(
      ((j['contacts'] as List?) ?? []).map(
        (c) => Conversation.fromJson(c as Map<String, dynamic>),
      ),
    );
  }

  Future<void> _saveProfile() async {
    final tmp = File('${_profileFile.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'background_receive': backgroundReceive,
        'offline': offline,
        'check_minutes': checkMinutes,
        'metered_policy': meteredPolicy.name,
        'metered_allowed': allowMetered,
        'metered_asked': _askedMetered,
        'show_details': showDetails,
        'contacts': conversations.map((c) => c.toJson()).toList(),
      }),
    );
    await tmp.rename(_profileFile.path);
  }

  // ---------------------------------------------------------------- startup

  Future<void> start() async {
    try {
      // First, so that calls from the Android side are not lost
      _native.setMethodCallHandler((call) async {
        switch (call.method) {
          case 'metered':
            _onMetered(call.arguments as bool);
          case 'backgroundCheck':
            return backgroundCheck();
          case 'meteredAnswer':
            // "Use this network" was tapped on the notification
            await setAllowMetered(true);
        }
        return null;
      });
      await _loadProfile();
      try {
        await _native.invokeMethod<void>('ready');
        // False when Android started the app for a background check
        inForeground = (await _native.invokeMethod<bool>('isVisible')) ?? true;
      } on Object catch (e) {
        _log('could not reach the Android side: $e');
      }
      notifyListeners();

      Veilid.instance.initializeVeilidCore(
        const VeilidFFIConfig(
          logging: VeilidFFIConfigLogging(
            terminal: VeilidFFIConfigLoggingTerminal(
              enabled: false,
              level: VeilidConfigLogLevel.debug,
            ),
            api: VeilidFFIConfigLoggingApi(
              enabled: true,
              level: VeilidConfigLogLevel.warn,
            ),
          ),
        ).toJson(),
      );

      final defaults = await getDefaultVeilidConfig(isWeb: false, programName: 'kast');
      // A phone should use the network, not carry it: do not offer to relay,
      // route or store data for other nodes. Left on, these moved hundreds of
      // megabytes per hour. APPM stays on; it is how direct messages arrive.
      final config = defaults.copyWith(
        capabilities: const VeilidConfigCapabilities(
          disable: ['ROUT', 'TUNL', 'SGNL', 'RLAY', 'DIAL', 'DHTV', 'BOOT'],
        ),
      );
      final started = Stopwatch()..start();
      final stream = await Veilid.instance.startupVeilidCore(config);
      _updates = stream.listen(_onUpdate);
      _rc = await Veilid.instance.routingContext();
      _cs = await Veilid.instance.getCryptoSystem(cryptoKindVLD0);
      await _refreshMetered();
      if (backgroundReceive && !offline) {
        await _setService(running: true);
      }
      if (_wantDetached) {
        // Conversations are opened once the node connects
        _suspended = true;
        _setStatus(
          EnginePhase.starting,
          offline || meteredHold ? _detachedStatus : 'Disconnected in background',
        );
        return;
      }
      await Veilid.instance.attach();
      _setStatus(EnginePhase.starting, 'Attaching to the Veilid network…');
      final state = await Veilid.instance.waitForAttachmentCondition(
        condition: const VeilidStateAttachmentCondition(
          optMinState: AttachmentState.attachedWeak,
          optPublicInternetReady: true,
        ),
        timeout: const Duration(seconds: 180),
      );
      _log(
        'attached in ${(started.elapsedMilliseconds / 1000).toStringAsFixed(1)}s '
        '(${state.state.name})',
      );
      unawaited(_logNodeInfo());

      _setStatus(EnginePhase.starting, 'Opening conversations…');
      await _newRoute();
      for (final c in conversations) {
        await _open(c);
      }
      // Watches are best-effort, so poll as a fallback
      _pollTimer = Timer.periodic(_pollInterval, (_) => _syncAll());
      _setStatus(EnginePhase.ready, 'Ready');
      // In case the network became metered or the app left the screen meanwhile
      unawaited(_serial('disconnect', _suspend));
    } on Object catch (e) {
      _setStatus(EnginePhase.failed, 'Startup failed: $e');
    } finally {
      _startup.complete();
    }
  }

  /// Record how this node is connected and how much it has transferred, every
  /// few minutes, for diagnostics (visible with `adb logcat | grep nodeinfo`).
  Future<void> _logNodeInfo() async {
    for (var round = 0; ; round++) {
      await Future<void>.delayed(Duration(seconds: round == 0 ? 20 : 300));
      try {
        final info = await Veilid.instance.debug('nodeinfo');
        debugPrint('[nodeinfo] ===== round $round');
        for (final line in info.split('\n')) {
          debugPrint('[nodeinfo] $line');
        }
      } on Object catch (e) {
        _log('nodeinfo unavailable: $e');
        return;
      }
    }
  }

  // ----------------------------------------------------------------- crypto

  Uint8List _signedData(Conversation c, Uint8List plain) =>
      Uint8List.fromList([..._domain, 0x7c, ...utf8.encode(c.id), 0x7c, ...plain]);

  Future<SharedSecret> _shared(Conversation c) => _cs.generateSharedSecret(
    PublicKey.fromString(c.peerIdentity!),
    KeyPair.fromString(c.identity).secret,
    _domain,
  );

  /// Sign with our identity and encrypt for the peer's.
  Future<Map<String, dynamic>> _seal(Conversation c, Uint8List plain) async {
    final own = KeyPair.fromString(c.identity);
    final sig = await _cs.sign(own.key, own.secret, _signedData(c, plain));
    final nonce = await _cs.randomNonce();
    final body = await _cs.encryptAead(plain, nonce, await _shared(c), null);
    return {
      'n': base64.encode(nonce.toBytes()),
      's': base64.encode(sig.value.toBytes()),
      'b': base64.encode(body),
    };
  }

  /// Decrypt and check the peer's signature.
  Future<Map<String, dynamic>> _unseal(Conversation c, Map<String, dynamic> env) async {
    final plain = await _cs.decryptAead(
      base64.decode(env['b'] as String),
      Nonce.fromBytes(base64.decode(env['n'] as String)),
      await _shared(c),
      null,
    );
    final sig = Signature(
      kind: cryptoKindVLD0,
      value: BareSignature.fromBytes(base64.decode(env['s'] as String)),
    );
    final ok = await _cs.verify(
      PublicKey.fromString(c.peerIdentity!),
      _signedData(c, plain),
      sig,
    );
    if (!ok) {
      throw const FormatException('signature does not match the contact');
    }
    return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
  }

  Future<void> _updateSafetyCode(Conversation c) async {
    final peer = c.peerIdentity;
    if (peer == null) return;
    final own = KeyPair.fromString(c.identity).key.toString();
    final pair = own.compareTo(peer) < 0 ? '$own|$peer' : '$peer|$own';
    final digest = await _cs.generateHash(utf8.encode(pair));
    final hex = digest.value
        .toBytes()
        .sublist(0, 8)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    c.safetyCode = [
      for (var i = 0; i < 16; i += 4) hex.substring(i, i + 4),
    ].join(' ');
  }

  // ------------------------------------------------------------- lifecycle

  Future<void> _setService({required bool running}) async {
    try {
      await _native.invokeMethod<void>(running ? 'startService' : 'stopService');
    } on Object catch (e) {
      _log('background service change failed: $e');
    }
  }

  /// Choose how messages arrive while the app is closed: stay connected
  /// ([always]), connect briefly every [minutes], or neither.
  Future<void> setBackgroundMode({required bool always, int minutes = 0}) async {
    backgroundReceive = always;
    checkMinutes = always ? 0 : minutes;
    await _saveProfile();
    await _setService(running: always && !offline);
    try {
      await _native.invokeMethod<void>('scheduleChecks', {'minutes': checkMinutes});
    } on Object catch (e) {
      _log('could not schedule background checks: $e');
    }
    _log(
      always
          ? 'background: stay connected'
          : checkMinutes > 0
          ? 'background: check every $checkMinutes minutes'
          : 'background: off',
    );
    notifyListeners();
  }

  /// Run one background check shortly, whatever the schedule says.
  Future<void> checkSoon(int seconds) async {
    await _native.invokeMethod<void>('checkSoon', {'seconds': seconds});
    _log('background check requested in $seconds s');
  }

  /// Called by Android on a schedule while the app is closed: connect, fetch
  /// waiting messages (which notifies), and disconnect again.
  Future<String> backgroundCheck() async {
    _log('background check: requested');
    await _startup.future;
    var outcome = 'failed';
    await _serial('background check', () async {
      outcome = await _check();
    });
    _log('background check: $outcome');
    return outcome;
  }

  Future<String> _check() async {
    if (phase == EnginePhase.failed) return 'skipped: not started';
    if (inForeground) return 'skipped: app on screen';
    if (offline) return 'skipped: offline';
    await _refreshMetered();
    if (meteredHold) return 'skipped: metered network';
    if (backgroundReceive || !_suspended) return 'skipped: already connected';
    final sw = Stopwatch()..start();
    final before = conversations.fold(0, (n, c) => n + c.unread);
    await Veilid.instance.attach();
    RouteBlob? probe;
    try {
      final state = await Veilid.instance.waitForAttachmentCondition(
        condition: const VeilidStateAttachmentCondition(
          optMinState: AttachmentState.attachedWeak,
          optPublicInternetReady: true,
        ),
        timeout: const Duration(seconds: 60),
      );
      _log('background check: attached in ${sw.elapsedMilliseconds} ms (${state.state.name})');
      // Veilid can report attached before it can reach anyone, and reads then
      // quietly return old local data. Building a route only succeeds once
      // the network really answers, so use that as the go-ahead.
      for (var attempt = 0; attempt < 30 && probe == null; attempt++) {
        try {
          probe = await Veilid.instance.newPrivateRoute();
        } on Object catch (_) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
      _log(
        probe == null
            ? 'background check: network not answering; reading anyway'
            : 'background check: network answering at ${sw.elapsedMilliseconds} ms',
      );
      // Read only: no route and no header are published, so contacts keep
      // using the DHT and the check stays short
      for (final c in List.of(conversations)) {
        try {
          if (!c.open) {
            await _retry(
              'open conversation',
              () => _rc.openDHTRecord(c.key, writer: KeyPair.fromString(c.writer)),
            );
            c.open = true;
            await _updateSafetyCode(c);
          }
          await _sync(c);
        } on Object catch (e) {
          _log('${c.name}: check failed: $e');
        }
      }
    } finally {
      if (probe != null) {
        try {
          await Veilid.instance.releasePrivateRoute(probe.routeId);
        } on Object catch (_) {}
      }
      await Veilid.instance.detach();
    }
    final fresh = conversations.fold(0, (n, c) => n + c.unread) - before;
    return '$fresh new in ${sw.elapsedMilliseconds} ms';
  }

  Future<void> setShowDetails(bool value) async {
    showDetails = value;
    await _saveProfile();
    notifyListeners();
  }

  /// Switch the connection off or back on by hand.
  Future<void> setOffline(bool value) async {
    if (offline == value) {
      return;
    }
    offline = value;
    await _saveProfile();
    _log(value ? 'going offline' : 'going online');
    notifyListeners();
    if (value) {
      await _setService(running: false);
      await _serial('disconnect', _suspend);
    } else {
      if (backgroundReceive) {
        await _setService(running: true);
      }
      await _serial('reconnect', _resume);
    }
  }

  /// Record whether the network is metered. Returns whether that changed.
  bool _noteMetered(bool value) {
    final changed = metered != value;
    metered = value;
    if (!value && (allowMetered || _askedMetered)) {
      // An answer only holds for the metered network it was given on
      allowMetered = false;
      _askedMetered = false;
      unawaited(_saveProfile());
      unawaited(_native.invokeMethod<void>('cancelAsk').catchError((Object _) {}));
    }
    return changed;
  }

  void _onMetered(bool value) {
    if (!_noteMetered(value)) {
      return;
    }
    _log(value ? 'network is metered' : 'network is not metered');
    notifyListeners();
    _maybeAskMetered();
    _serial(value ? 'disconnect' : 'reconnect', value ? _suspend : _resume);
  }

  /// Ask Android directly, because its notice of a network change may not
  /// have arrived yet when the app has been asleep.
  Future<void> _refreshMetered() async {
    try {
      final now = (await _native.invokeMethod<bool>('isMetered')) ?? false;
      if (_noteMetered(now)) {
        _log(now ? 'network is metered' : 'network is not metered');
        notifyListeners();
      }
    } on Object catch (e) {
      _log('could not tell whether the network is metered: $e');
    }
    _maybeAskMetered();
  }

  /// Post the "use this metered network?" notification, once per network,
  /// when the app is closed and would otherwise be receiving.
  void _maybeAskMetered() {
    if (!metered ||
        meteredPolicy != MeteredPolicy.ask ||
        allowMetered ||
        _askedMetered ||
        inForeground ||
        offline ||
        !(backgroundReceive || checkMinutes > 0)) {
      return;
    }
    _askedMetered = true;
    unawaited(_saveProfile());
    unawaited(_native.invokeMethod<void>('askMetered').catchError((Object _) {}));
    _log('asked whether to use the metered network');
  }

  Future<void> setMeteredPolicy(MeteredPolicy value) async {
    meteredPolicy = value;
    _askedMetered = false;
    await _saveProfile();
    unawaited(_native.invokeMethod<void>('cancelAsk').catchError((Object _) {}));
    _log('metered networks: ${value.name}');
    notifyListeners();
    await _serial('apply metered setting', meteredHold ? _suspend : _resume);
  }

  /// Connect on the current metered network anyway, or stop doing so.
  Future<void> setAllowMetered(bool value) async {
    allowMetered = value;
    await _saveProfile();
    _log(value ? 'connecting on a metered network' : 'leaving the metered network');
    notifyListeners();
    await _serial(value ? 'reconnect' : 'disconnect', value ? _resume : _suspend);
  }

  /// Bytes the app has sent and received since the phone started, counted by
  /// Android on the wire; null if the system does not say.
  Future<int?> trafficBytes() async {
    try {
      return await _native.invokeMethod<int>('trafficBytes');
    } on Object {
      return null;
    }
  }

  /// Called when the app moves on or off the screen.
  void setForeground(bool foreground) {
    if (inForeground == foreground) {
      return;
    }
    inForeground = foreground;
    _log(foreground ? 'app on screen' : 'app left the screen');
    if (foreground) {
      // The banner in the app takes over from the notification
      unawaited(_native.invokeMethod<void>('cancelAsk').catchError((Object _) {}));
      final v = viewing;
      if (v != null) {
        markRead(v);
      }
      // Always queued: it runs after any disconnect still in progress, and
      // does nothing if the node is connected
      _serial('reconnect', _resume);
    } else {
      if (meteredPolicy == MeteredPolicy.manual && allowMetered) {
        // A connection made by hand ends when the app leaves the screen
        allowMetered = false;
        unawaited(_saveProfile());
        notifyListeners();
      }
      if (!backgroundReceive || meteredHold) {
        // No grace period: Android may freeze the app within seconds
        _serial('disconnect', _suspend);
      }
    }
  }

  /// Leave the network: in the background, or because the user went offline.
  Future<void> _suspend() async {
    if (_suspended || !_wantDetached || phase != EnginePhase.ready) {
      return;
    }
    _suspended = true;
    _pollTimer?.cancel();
    _routeRetry?.cancel();
    final sw = Stopwatch()..start();
    await Veilid.instance.detach();
    _setStatus(
      EnginePhase.starting,
      offline || meteredHold
          ? _detachedStatus
          : 'Disconnected in background (${sw.elapsedMilliseconds} ms)',
    );
  }

  /// Rejoin the network and catch up on every conversation.
  Future<void> _resume() async {
    if (!_suspended || _wantDetached) {
      return;
    }
    final sw = Stopwatch()..start();
    _setStatus(EnginePhase.starting, 'Reconnecting…');
    await Veilid.instance.attach();
    await Veilid.instance.waitForAttachmentCondition(
      condition: const VeilidStateAttachmentCondition(
        optMinState: AttachmentState.attachedWeak,
        optPublicInternetReady: true,
      ),
      timeout: const Duration(seconds: 180),
    );
    _suspended = false;
    _log('reattached in ${sw.elapsedMilliseconds} ms');
    // Routes and watches do not survive a detach
    await _newRoute();
    for (final c in List.of(conversations)) {
      if (!c.open) {
        // The app started offline, or the first attempt failed
        await _open(c);
        continue;
      }
      try {
        await _writeHeader(c);
        await _sync(c);
        await _rc.watchDHTValues(c.key);
      } on Object catch (e) {
        _log('${c.name}: could not refresh: $e');
      }
    }
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(_pollInterval, (_) => _syncAll());
    _setStatus(EnginePhase.ready, 'Ready');
    _log('caught up in ${sw.elapsedMilliseconds} ms');
  }

  void _syncAll() {
    for (final c in conversations) {
      if (c.open) {
        _serial('sync ${c.name}', () => _sync(c));
      }
    }
  }

  /// Create our private route. Veilid sometimes cannot build one for a while;
  /// that must not block anything, because the DHT path works without it, so
  /// on failure this keeps retrying in the background.
  Future<void> _newRoute() async {
    _routeRetry?.cancel();
    final old = _ownRoute;
    _ownRoute = null;
    if (old != null) {
      try {
        await Veilid.instance.releasePrivateRoute(old.routeId);
      } on Object catch (_) {}
    }
    final sw = Stopwatch()..start();
    try {
      _ownRoute = await _retry(
        'create route',
        Veilid.instance.newPrivateRoute,
        attempts: 5,
      );
      _log('route created in ${sw.elapsedMilliseconds} ms');
    } on Object catch (_) {
      _log('no route yet; receiving through the DHT until one can be built');
      _routeRetry = Timer(const Duration(seconds: 15), () {
        _serial('create route', () async {
          if (_ownRoute != null || _suspended) {
            return;
          }
          await _newRoute();
          if (_ownRoute != null) {
            for (final c in conversations) {
              if (c.open) {
                await _writeHeader(c);
              }
            }
          }
        });
      });
    }
  }

  Future<void> _writeHeader(Conversation c) async {
    final route = _ownRoute?.blob;
    List<int> encode(String? route) => utf8.encode(
      jsonEncode({
        'v': 2,
        'next': c.nextSeq,
        'route': route,
        'id': KeyPair.fromString(c.identity).key.toString(),
      }),
    );
    var bytes = encode(route == null ? null : base64.encode(route));
    if (bytes.length > c.maxValue) {
      // Better reachable through the DHT only than not at all
      _log('${c.name}: route too large to publish; they will use the DHT');
      bytes = encode(null);
    }
    await _retry(
      'publish header',
      () => _rc.setDHTValue(c.key, c.headerSlot(c.side), Uint8List.fromList(bytes)),
    );
  }

  Future<void> _flush(Conversation c, String what) async {
    final ok = await _rc.flushDHTRecord(c.key, timeout: const Duration(seconds: 60));
    if (!ok) {
      _log('$what NOT confirmed on the network within 60s');
    }
  }

  /// Open a conversation's record, publish our route in it and catch up.
  Future<void> _open(Conversation c) async {
    try {
      await _retry(
        'open conversation',
        () => _rc.openDHTRecord(c.key, writer: KeyPair.fromString(c.writer)),
      );
      c.open = true;
      await _updateSafetyCode(c);
      await _writeHeader(c);
      await _sync(c);
      final ok = await _rc.watchDHTValues(c.key);
      if (!ok) {
        _log('${c.name}: watch was not accepted; relying on polling');
      }
    } on Object catch (e) {
      _log('${c.name}: could not open conversation: $e');
    }
  }

  // ------------------------------------------------------------- contacts

  void _checkNewName(String name) {
    if (name.isEmpty) {
      throw const FormatException('Enter a name for the contact');
    }
    if (conversations.any((c) => c.name == name)) {
      throw FormatException('You already have a contact named $name');
    }
  }

  /// Create a conversation and return the invite code to give to the contact.
  Future<String> createInvite(String rawName) async {
    final name = rawName.trim();
    _checkNewName(name);
    final member = await Veilid.instance.generateKeyPair(cryptoKindVLD0);
    final memberId = await Veilid.instance.generateMemberId(member.key);
    final desc = await _rc.createDHTRecord(
      cryptoKindVLD0,
      DHTSchema.smpl(
        oCnt: _sideSubkeys,
        members: [DHTSchemaMember(mKey: memberId.value, mCnt: _sideSubkeys)],
      ),
    );
    final rng = Random.secure();
    final id = base64Url
        .encode(List.generate(12, (_) => rng.nextInt(256)))
        .replaceAll('=', '');
    final record = desc.key.toString();
    final invite = base64Url
        .encode(
          utf8.encode(
            jsonEncode({
              'id': id,
              'k': record,
              'w': member.toString(),
              'n': _sideSubkeys,
            }),
          ),
        )
        .replaceAll('=', '');
    final c = Conversation(
      name: name,
      id: id,
      record: record,
      writer: desc.ownerKeyPair!.toString(),
      side: 0,
      identity: (await Veilid.instance.generateKeyPair(cryptoKindVLD0)).toString(),
      invite: invite,
      slots: _sideSubkeys,
    )..open = true;
    conversations.add(c);
    await _saveProfile();
    notifyListeners();

    final sw = Stopwatch()..start();
    await _writeHeader(c);
    await _flush(c, 'conversation');
    _log('${c.name}: conversation published in ${sw.elapsedMilliseconds} ms');
    await _rc.watchDHTValues(c.key);
    return invite;
  }

  /// Join the conversation an invite code describes.
  Future<void> acceptInvite(String rawName, String code) async {
    final name = rawName.trim();
    _checkNewName(name);
    final Map<String, dynamic> j;
    final Conversation c;
    try {
      j =
          jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(code.trim()))))
              as Map<String, dynamic>;
      c = Conversation(
        name: name,
        id: j['id'] as String,
        record: j['k'] as String,
        writer: j['w'] as String,
        side: 1,
        identity: (await Veilid.instance.generateKeyPair(cryptoKindVLD0)).toString(),
        slots: (j['n'] as int?) ?? _legacySideSubkeys,
      );
      KeyPair.fromString(c.writer);
    } on Object catch (_) {
      throw const FormatException('That is not a valid invite code');
    }
    if (conversations.any((o) => o.id == c.id)) {
      throw const FormatException('You are already part of this conversation');
    }
    // The inviter's side can only be written with the record owner's key, so
    // the identity found there is the inviter's
    await _retry(
      'open conversation',
      () => _rc.openDHTRecord(c.key, writer: KeyPair.fromString(c.writer)),
    );
    final header = await _retry(
      'read inviter header',
      () => _rc.getDHTValue(c.key, c.headerSlot(0), forceRefresh: true),
    );
    if (header == null) {
      await _rc.closeDHTRecord(c.key);
      throw const FormatException(
        'The invite is not on the network yet; try again shortly',
      );
    }
    c.peerIdentity =
        (jsonDecode(utf8.decode(header.data)) as Map<String, dynamic>)['id'] as String;
    conversations.add(c);
    await _saveProfile();
    notifyListeners();
    await _serial('join ${c.name}', () async {
      await _open(c);
      await _flush(c, 'conversation');
      _log('${c.name}: joined conversation');
    });
  }

  Future<void> renameContact(Conversation c, String rawName) async {
    final name = rawName.trim();
    if (name == c.name) {
      return;
    }
    _checkNewName(name);
    _log('${c.name}: renamed to $name');
    c.name = name;
    await _saveProfile();
    notifyListeners();
  }

  /// Forget a contact and its messages on this device. The contact is not
  /// told; to them it looks as if we never come online again.
  Future<void> deleteContact(Conversation c) async {
    markRead(c);
    conversations.remove(c);
    c.open = false;
    if (identical(viewing, c)) {
      viewing = null;
    }
    await _saveProfile();
    _log('${c.name}: deleted');
    notifyListeners();
    // Queued, so it runs after any work on the record already under way
    await _serial('forget ${c.name}', () => _rc.deleteDHTRecord(c.key));
  }

  void markRead(Conversation c) {
    unawaited(
      _native
          .invokeMethod<void>('cancel', {'id': c.notificationId})
          .catchError((Object _) {}),
    );
    if (c.unread != 0) {
      c.unread = 0;
      unawaited(_saveProfile());
      notifyListeners();
    }
  }

  // ------------------------------------------------------------ messaging

  Future<void> _deliver(Conversation c, Map<String, dynamic> msg, String path) async {
    final seq = msg['seq'] as int;
    if (c.seen(seq)) {
      return;
    }
    c.seenExtra.add(seq);
    while (c.seenExtra.remove(c.seenFloor + 1)) {
      c.seenFloor++;
    }
    final ts = msg['ts'] as int;
    final lag = _nowMs() - ts;
    c.messages.add(
      ChatMessage(
        mine: false,
        seq: seq,
        ts: ts,
        text: msg['text'] as String,
        info: 'via $path, $lag ms',
      ),
    );
    if (!identical(viewing, c) || !inForeground) {
      c.unread++;
    }
    if (!inForeground) {
      unawaited(
        _native
            .invokeMethod<void>('notify', {
              'id': c.notificationId,
              'title': c.name,
              'body': msg['text'] as String,
            })
            .catchError((Object _) {}),
      );
    }
    _log('${c.name}: received #$seq via $path, $lag ms after sending');
    await _saveProfile();
    notifyListeners();
  }

  /// Read the peer's side of the record: their route and any messages we lack.
  Future<void> _sync(Conversation c) async {
    if (!c.open) {
      return;
    }
    final value = await _retry(
      'read peer header',
      () => _rc.getDHTValue(c.key, c.headerSlot(c.peerSide), forceRefresh: true),
    );
    if (value == null) {
      // The contact has not accepted the invite yet
      return;
    }
    final header = jsonDecode(utf8.decode(value.data)) as Map<String, dynamic>;
    final peerId = header['id'] as String;
    if (c.peerIdentity == null) {
      c.peerIdentity = peerId;
      await _updateSafetyCode(c);
      _log('${c.name}: accepted the invite');
      await _saveProfile();
      notifyListeners();
    } else if (c.peerIdentity != peerId) {
      if (!c.identityChanged) {
        c.identityChanged = true;
        _log('${c.name}: WARNING: identity changed; ignoring their side');
        notifyListeners();
      }
      return;
    }
    final route = header['route'] as String?;
    if (route == null) {
      c.peerRouteB64 = null;
      c.peerRoute = null;
    } else if (route != c.peerRouteB64) {
      try {
        c.peerRoute = await Veilid.instance.importRemotePrivateRoute(base64.decode(route));
        c.peerRouteB64 = route;
        _log('${c.name}: route found; direct delivery available');
      } on Object catch (e) {
        _log('${c.name}: could not import route: $e');
      }
    }

    final next = header['next'] as int;
    var first = next - c.ring;
    if (first < 1) first = 1;
    if (first < c.seenFloor + 1) first = c.seenFloor + 1;
    final wanted = [
      for (var seq = first; seq < next; seq++)
        if (!c.seen(seq)) seq,
    ];
    // Fetch a batch at a time in parallel, but deliver in order
    for (var i = 0; i < wanted.length; i += _fetchBatch) {
      final batch = wanted.sublist(i, min(i + _fetchBatch, wanted.length));
      final values = await Future.wait(
        batch.map(
          (seq) => _retry(
            'read message',
            () => _rc.getDHTValue(c.key, c.slot(c.peerSide, seq), forceRefresh: true),
          ),
        ),
      );
      for (var j = 0; j < batch.length; j++) {
        await _takeStored(c, batch[j], values[j]);
      }
    }
  }

  /// Open one message read from the peer's side of the record and deliver it.
  Future<void> _takeStored(Conversation c, int seq, ValueData? v) async {
    if (v == null) return;
    try {
      final msg = await _unseal(
        c,
        jsonDecode(utf8.decode(v.data)) as Map<String, dynamic>,
      );
      // Otherwise the slot holds another message; a later sync will retry
      if (msg['seq'] == seq) {
        await _deliver(c, msg, 'dht');
      }
    } on Object catch (e) {
      _log('${c.name}: unreadable message #$seq: $e');
    }
  }

  /// How many bytes too long a message is for a conversation; 0 if it fits.
  /// The limit is on the stored, encrypted form, so this works that size out.
  int excessBytes(Conversation c, String text) {
    final trimmed = text.trim();
    final plain = utf8
        .encode(jsonEncode({'seq': c.nextSeq, 'ts': _nowMs(), 'text': trimmed}))
        .length;
    // Encryption tag, base64, then the nonce, signature and JSON around them
    final stored = 4 * ((plain + 16 + 2) ~/ 3) + 150;
    return max(
      max(0, stored - c.maxValue),
      max(0, utf8.encode(trimmed).length - maxTextBytes),
    );
  }

  Future<void> send(Conversation c, String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || !c.open || !c.peerJoined || offline || meteredHold) {
      return;
    }
    if (excessBytes(c, trimmed) > 0) {
      _log('message too long for this conversation; not sent');
      return;
    }
    final seq = c.nextSeq++;
    final entry = ChatMessage(
      mine: true,
      seq: seq,
      ts: _nowMs(),
      text: trimmed,
      info: 'sending…',
    );
    c.messages.add(entry);
    await _saveProfile();
    notifyListeners();
    final env = await _seal(
      c,
      utf8.encode(jsonEncode({'seq': seq, 'ts': entry.ts, 'text': trimmed})),
    );
    final stored = utf8.encode(jsonEncode(env));
    final direct = utf8.encode(jsonEncode({'c': c.id, 'e': env}));

    final notes = <String>[];
    void note(String n) {
      notes.add(n);
      entry.info = notes.join(' · ');
      _log('${c.name}: #$seq $n');
      unawaited(_saveProfile());
    }

    // Fast path: not queued, so a dead route cannot delay the DHT write
    final route = c.peerRoute;
    if (route != null) {
      final sw = Stopwatch()..start();
      unawaited(
        _rc
            .appCall(TargetRouteId(routeId: route), direct)
            .then(
              (_) => note('acknowledged over route in ${sw.elapsedMilliseconds} ms'),
              onError: (Object e) => note('route failed'),
            ),
      );
    }

    // Reliable path: store in the record for the peer to fetch
    await _serial('store message', () async {
      final sw = Stopwatch()..start();
      await _retry(
        'store message',
        () => _rc.setDHTValue(c.key, c.slot(c.side, seq), stored),
      );
      await _writeHeader(c);
      await _flush(c, 'message');
      note('stored in DHT in ${sw.elapsedMilliseconds} ms');
    });
  }

  void _onUpdate(VeilidUpdate update) {
    switch (update) {
      case VeilidLog(:final logLevel, :final message):
        debugPrint('[veilid ${logLevel.name}] $message');
      case VeilidAppCall(:final callId, :final message):
        // Acknowledge first so the sender is not kept waiting
        unawaited(
          Veilid.instance
              .appCallReply(callId, utf8.encode('ok'))
              .catchError((Object _) {}),
        );
        _serial('direct message', () async {
          final d = jsonDecode(utf8.decode(message)) as Map<String, dynamic>;
          final c = conversations.where((c) => c.id == d['c']).firstOrNull;
          if (c != null && c.peerJoined) {
            await _deliver(
              c,
              await _unseal(c, d['e'] as Map<String, dynamic>),
              'route',
            );
          }
        });
      case VeilidUpdateValueChange(:final key):
        final c = conversations.where((c) => c.key == key).firstOrNull;
        if (c != null) {
          _serial('sync ${c.name}', () => _sync(c));
        }
      case VeilidUpdateRouteChange(:final deadRoutes, :final deadRemoteRoutes):
        final own = _ownRoute;
        if (own != null && deadRoutes.contains(own.routeId.toString())) {
          _log('our route died; publishing a new one');
          _serial('publish route', () async {
            await _newRoute();
            for (final c in conversations) {
              if (c.open) {
                await _writeHeader(c);
              }
            }
          });
        }
        for (final c in conversations) {
          final peer = c.peerRoute;
          if (peer != null && deadRemoteRoutes.contains(peer.toString())) {
            _log('${c.name}: route died; looking for a new one');
            c.peerRoute = null;
            c.peerRouteB64 = null;
            _serial('sync ${c.name}', () => _sync(c));
          }
        }
      default:
        break;
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    unawaited(_updates?.cancel());
    super.dispose();
  }
}
