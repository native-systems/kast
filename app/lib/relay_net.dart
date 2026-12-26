// The Veilid network through a personal relay.
//
// With a personal relay the phone never joins Veilid itself. Each operation
// it would have done (open a record, read or write a value, call a route)
// goes to the relay as a small request, and the relay's node does it. What
// the network sends back the other way arrives on a connection the phone
// keeps open. The engine uses this in place of Veilid's own routing
// context; the two answer the same calls.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:veilid/veilid.dart';

import 'l10n.dart';
import 'relay.dart';
import 'tor.dart';

/// What the relay says when the phone connects
class RelayHello {
  RelayHello(Map<String, dynamic> j)
    : boot = (j['boot'] as String?) ?? '',
      attached = (j['attached'] as bool?) ?? false,
      records = (j['records'] as num?)?.toInt() ?? 0,
      routes = [...?(j['routes'] as List?)?.cast<String>()],
      dirty = [...?(j['dirty'] as List?)?.cast<String>()],
      deadRemotes = [...?(j['dead_remotes'] as List?)?.cast<String>()];

  /// Changes when the relay's node restarted and forgot what was open
  final String boot;

  /// Whether the relay's node is on the Veilid network
  final bool attached;

  /// How many records the node still holds open for this account
  final int records;

  /// Our routes that still lead to the node
  final List<String> routes;

  /// Records that changed while the phone was away
  final List<String> dirty;

  /// Routes of other people that died while the phone was away
  final List<String> deadRemotes;
}

/// The address of a request that the personal relay passes on to another
/// relay: `<mine>/a/<account>/via/<their address, base64url>/<path>`
Uri relayVia(String mine, String account, Uri theirs) {
  final origin = '${theirs.scheme}://${theirs.host}:${theirs.port}';
  final enc = base64Url.encode(utf8.encode(origin)).replaceAll('=', '');
  final base = Uri.parse('$mine/a/$account/via/$enc${theirs.path}');
  return theirs.hasQuery ? base.replace(query: theirs.query) : base;
}

class RelayNet implements VeilidRoutingContext {
  RelayNet({
    required this.url,
    required this.secret,
    required this.onUpdate,
    required this.onAttached,
    required this.onLost,
    this.tor = false,
  }) : _client =
           (tor
                 ? torClient()
                 : (HttpClient()
                     ..connectionTimeout = const Duration(seconds: 15)))
             ..idleTimeout = const Duration(seconds: 50)
             // Operations queue here, not as connections on the relay
             ..maxConnectionsPerHost = 3;

  /// The relay's address, and the secret that opens our account on it
  final String url;
  final String secret;

  /// Whether the relay is reached through Tor
  final bool tor;

  /// What the network sent: the same updates Veilid itself would give
  final void Function(VeilidUpdate) onUpdate;

  /// The relay's node joined or left the network
  final void Function(bool) onAttached;

  /// The listening connection died without being closed by us
  final void Function() onLost;

  String get account => relayChannel(secret)!;
  Map<String, String> get auth => {'Authorization': 'Bearer $secret'};

  final HttpClient _client;

  WebSocket? _down;
  Timer? _watchdog;
  DateTime _heard = DateTime.now();
  int _beat = 30;

  /// The heartbeat asked for, in seconds
  int get beat => _beat;

  bool get connected => _down != null;

  /// Open the listening connection and wait for the relay's greeting.
  /// [beat] is how often, in seconds, the relay writes when it has nothing
  /// to say: the price of noticing a dead connection.
  Future<RelayHello> connect({required int beat}) async {
    await disconnect();
    _beat = beat;
    final ws = url.replaceFirst('http', 'ws');
    // Tor may still have to start, which is not the relay being slow
    if (tor) await Tor.ensure();
    final socket = await WebSocket.connect(
      '$ws/a/$account/node/down?beat=$beat',
      headers: auth,
      customClient: tor ? torClient() : null,
    ).timeout(tor ? torConnectTimeout : const Duration(seconds: 20));
    final hello = Completer<RelayHello>();
    _down = socket;
    _heard = DateTime.now();
    socket.listen(
      (data) {
        _heard = DateTime.now();
        if (data is! String) return;
        final Object? j;
        try {
          j = jsonDecode(data);
        } on FormatException {
          return;
        }
        if (j is! Map<String, dynamic>) return;
        if (j['hello'] case final Map<String, dynamic> h) {
          if (!hello.isCompleted) hello.complete(RelayHello(h));
        } else if (j['ev'] case final Map<String, dynamic> ev) {
          try {
            onUpdate(VeilidUpdate.fromJson(ev));
          } on Object catch (_) {
            // An update this version does not know: nothing to do with it
          }
        } else if (j['attached'] case final bool attached) {
          onAttached(attached);
        }
      },
      onDone: () => _gone(socket),
      onError: (Object _) => _gone(socket),
      cancelOnError: true,
    );
    _watchdog = Timer.periodic(const Duration(seconds: 10), (_) {
      // Two beats missed: the connection is dead, whatever the system says
      if (DateTime.now().difference(_heard).inSeconds > 2 * _beat + 15) {
        _gone(socket);
      }
    });
    try {
      return await hello.future.timeout(const Duration(seconds: 20));
    } on Object {
      await disconnect();
      rethrow;
    }
  }

  void _gone(WebSocket socket) {
    if (!identical(_down, socket)) return;
    _down = null;
    _watchdog?.cancel();
    unawaited(socket.close().catchError((Object _) {}));
    onLost();
  }

  /// Stop listening. The relay's node keeps everything open for our return.
  Future<void> disconnect() async {
    final socket = _down;
    _down = null;
    _watchdog?.cancel();
    if (socket != null) {
      try {
        await socket.close().timeout(const Duration(seconds: 3));
      } on Object catch (_) {}
    }
  }

  /// One operation on the relay's node. Fails the way Veilid itself would:
  /// a relay that cannot be reached is "try again".
  Future<dynamic> _op(
    String op, [
    Map<String, dynamic> args = const {},
    Duration timeout = const Duration(seconds: 90),
  ]) async {
    final Map<String, dynamic> answer;
    try {
      final req = await _client.postUrl(Uri.parse('$url/a/$account/node'));
      req.headers
        ..set('Authorization', 'Bearer $secret')
        ..contentType = ContentType.json;
      final body = utf8.encode(jsonEncode({'op': op, ...args}));
      req.contentLength = body.length;
      req.add(body);
      final res = await req.close().timeout(timeout);
      final text = await utf8.decodeStream(res).timeout(timeout);
      if (res.statusCode != 200) {
        throw VeilidAPIExceptionGeneric(
          tr.enRelayAnswered(res.statusCode, text),
        );
      }
      answer = jsonDecode(text) as Map<String, dynamic>;
    } on VeilidAPIException {
      rethrow;
    } on TimeoutException {
      throw VeilidAPIExceptionTimeout();
    } on Object catch (e) {
      throw VeilidAPIExceptionTryAgain(tr.enRelayNotReached('$e'));
    }
    if (answer['err'] case final Object err) {
      throw VeilidAPIException.fromJson(err);
    }
    return answer['ok'];
  }

  /// Whether the relay's node is on the network right now
  Future<bool> attached() async =>
      ((await _op('state')) as Map<String, dynamic>)['attached'] == true;

  Future<RouteBlob> newPrivateRoute() async =>
      RouteBlob.fromJson(await _op('route_new'));

  Future<void> releasePrivateRoute(RouteId route) =>
      _op('route_release', {'route': route.toJson()});

  Future<RouteId> importRemotePrivateRoute(Uint8List blob) async =>
      RouteId.fromJson(
        await _op('route_import', {'blob': base64UrlNoPadEncode(blob)}),
      );

  Future<void> appCallReply(String call, Uint8List message) =>
      _op('reply', {'call': call, 'message': base64UrlNoPadEncode(message)});

  // ------------------------------------------------- VeilidRoutingContext

  @override
  Future<Uint8List> appCall(Target target, Uint8List request) async =>
      base64UrlNoPadDecode(
        (await _op('call', {
          'target': target.toJson(),
          'message': base64UrlNoPadEncode(request),
        })) as String,
      );

  @override
  Future<DHTRecordDescriptor> createDHTRecord(
    CryptoKind kind,
    DHTSchema schema, {
    KeyPair? owner,
  }) async {
    final descriptor = DHTRecordDescriptor.fromJson(
      await _op('create', {
        // The four letters packed into a number, as the relay reads it
        'kind': kind.kind,
        'schema': schema.toJson(),
        'owner': owner?.toJson(),
      }),
    );
    // Opened again as its owner: that is when the relay notes who we
    // write as, which it must say with every write
    await _op('open', {
      'key': descriptor.key.toJson(),
      'writer': descriptor.ownerKeyPair?.toJson(),
    });
    return descriptor;
  }

  @override
  Future<DHTRecordDescriptor> openDHTRecord(
    RecordKey key, {
    KeyPair? writer,
    OpenDHTRecordOptions? options,
  }) async => DHTRecordDescriptor.fromJson(
    await _op('open', {'key': key.toJson(), 'writer': writer?.toJson()}),
  );

  @override
  Future<void> closeDHTRecord(RecordKey key) =>
      _op('close', {'key': key.toJson()});

  @override
  Future<void> deleteDHTRecord(RecordKey key) =>
      _op('delete', {'key': key.toJson()});

  @override
  Future<ValueData?> getDHTValue(
    RecordKey key,
    int subkey, {
    bool forceRefresh = false,
  }) async {
    final value = await _op('get', {
      'key': key.toJson(),
      'subkey': subkey,
      'force': forceRefresh,
    });
    return value == null ? null : ValueData.fromJson(value);
  }

  @override
  Future<ValueData?> setDHTValue(
    RecordKey key,
    int subkey,
    Uint8List data, {
    SetDHTValueOptions? options,
  }) async {
    final value = await _op('set', {
      'key': key.toJson(),
      'subkey': subkey,
      'data': base64UrlNoPadEncode(data),
    });
    return value == null ? null : ValueData.fromJson(value);
  }

  @override
  Future<bool> watchDHTValues(
    RecordKey key, {
    List<ValueSubkeyRange>? subkeys,
    Timestamp? expiration,
    int? count,
  }) async => (await _op('watch', {
    'key': key.toJson(),
    'subkeys': subkeys?.map((r) => r.toJson()).toList(),
  })) as bool;

  @override
  Future<bool> flushDHTRecord(RecordKey key, {Duration? timeout}) async =>
      (await _op(
        'flush',
        {'key': key.toJson(), 'timeout_ms': timeout?.inMilliseconds ?? 0},
        (timeout ?? const Duration(seconds: 60)) + const Duration(seconds: 30),
      )) as bool;

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'not available through a relay: ${invocation.memberName}',
  );
}
