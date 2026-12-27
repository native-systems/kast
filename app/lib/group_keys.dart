// The keys of a group's messages: every member makes their own, and hands
// them to the others.
//
// A member's messages have keys from a chain that only goes forward, as in
// the one-to-one ratchet. A chain begins an epoch, which is the member's own
// affair: nobody else has to be there. Each of the others is given the chain
// as it stands, sealed in a box that waits in the member's record.
//
// A box is sealed to one-time keys the reader publishes, an offer: an X25519
// key, used with a new key for every box, and an ML-KEM-768 key, whose secret
// is used once and then moves on box by box. Offers are replaced as well, so
// whoever copied a phone's keys once loses the thread on both sides.
//
// The Linux client has the same in src/group_keys.rs, and both have the same
// test of the values.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import 'ratchet.dart';

/// Separates these keys and texts from any other use
const groupDomain = 'kast-g3';

/// Epochs of one writer kept for messages that may still come
const maxEpochs = 64;

/// Boxes waiting for one reader; the oldest give way, and what was written
/// with their keys is lost to a reader who was away for that long
const maxBoxes = 16;

/// Our own offers kept, the published one included: a box may have been
/// sealed to the one before
const maxOffers = 3;

/// How far a box can be ahead of the last one opened
const _maxBoxSteps = 4096;

/// What a member goes by: a short form of their signing key in the group,
/// the same through every move to a new record
String memberTag(String public) =>
    '${sha256.convert(utf8.encode('kast-member|$public'))}'.substring(0, 16);

/// What an offer is named by
String offerId(KeyOffer offer) =>
    '${sha256.convert(utf8.encode(offer.text))}'.substring(0, 16);

/// What a group message is bound to: its writer, not the record, so that it
/// stays the same message when the writer moves
Uint8List groupMessageAad(String gid, String writer, int epoch, int seq) =>
    utf8.encode('$groupDomain|msg|$gid|$writer|$epoch|$seq');

Uint8List _bytes(Object? j) => base64.decode(j as String);

/// A writer's keys from some message on: what a box holds
class Grant {
  const Grant(this.epoch, this.chain, this.head, this.next);

  factory Grant.fromJson(Map<String, dynamic> j) =>
      Grant(j['e'] as int, _bytes(j['c']), _bytes(j['h']), j['n'] as int);

  Map<String, dynamic> toJson() => {
    'e': epoch,
    'c': base64.encode(chain),
    'h': base64.encode(head),
    'n': next,
  };

  factory Grant._unpack(int epoch, Uint8List b) {
    if (b.length != 72) throw const RatchetError('a box holds no keys');
    final n = ByteData.sublistView(b, 64);
    final next = n.getUint32(0) * 0x100000000 + n.getUint32(4);
    if (next < 1 || next > 1 << 53) {
      throw const RatchetError('a box begins nowhere');
    }
    return Grant(epoch, b.sublist(0, 32), b.sublist(32, 64), next);
  }

  Uint8List _pack() {
    final n = ByteData(8)
      ..setUint32(0, next ~/ 0x100000000)
      ..setUint32(4, next % 0x100000000);
    return Uint8List.fromList([...chain, ...head, ...n.buffer.asUint8List()]);
  }

  /// A time in milliseconds that only grows
  final int epoch;
  final Uint8List chain;

  /// What the members' part of the writer's header is sealed with
  final Uint8List head;

  /// The number of the message the chain stands at
  final int next;
}

/// A sealed grant
class KeyBox {
  const KeyBox(this.step, this.epoch, this.public, this.nonce, this.body);

  factory KeyBox.fromJson(List<dynamic> j) => KeyBox(
    j[0] as int,
    j[1] as int,
    j[2] as String,
    _bytes(j[3]),
    _bytes(j[4]),
  );

  List<dynamic> toJson() => [
    step,
    epoch,
    public,
    base64.encode(nonce),
    base64.encode(body),
  ];

  final int step;
  final int epoch;
  final String public;
  final Uint8List nonce;
  final Uint8List body;
}

/// Boxes for one reader, sealed to one of their offers
class Parcel {
  Parcel(this.offer, this.link, this.carried, this.boxes);

  factory Parcel.fromJson(Map<String, dynamic> j) => Parcel(
    j['o'] as String,
    j['l'] as String,
    j['c'] == null ? null : _bytes(j['c']),
    [for (final b in j['b'] as List) KeyBox.fromJson(b as List)],
  );

  Map<String, dynamic> toJson() => {
    'o': offer,
    'l': link,
    if (carried case final c?) 'c': base64.encode(c),
    'b': [for (final b in boxes) b.toJson()],
  };

  final String offer;

  /// What the secret in [carried] is named by, once that is gone too
  final String link;

  /// The ML-KEM ciphertext; gone once the reader is known to have used it
  Uint8List? carried;
  final List<KeyBox> boxes;
}

/// What we keep for one reader of ours
class _Reader {
  _Reader();

  factory _Reader.fromJson(Map<String, dynamic> j) => _Reader()
    ..key = j['k'] == null ? null : _bytes(j['k'])
    ..step = (j['s'] as int?) ?? 0
    ..parcels.addAll([
      for (final p in (j['p'] as List?) ?? const [])
        Parcel.fromJson(p as Map<String, dynamic>),
    ])
    ..owed.addAll([
      for (final o in (j['owed'] as List?) ?? const [])
        Grant.fromJson(o as Map<String, dynamic>),
    ]);

  Map<String, dynamic> toJson() => {
    if (key case final k?) 'k': base64.encode(k),
    's': step,
    if (parcels.isNotEmpty) 'p': [for (final p in parcels) p.toJson()],
    if (owed.isNotEmpty) 'owed': [for (final o in owed) o.toJson()],
  };

  /// Oldest first; the last one is what [key] goes on in
  final List<Parcel> parcels = [];

  /// What the next box to the last parcel's offer is sealed with
  Uint8List? key;
  int step = 0;

  /// To be boxed once we have read their offer
  final List<Grant> owed = [];
}

/// A writer's epoch as a reader holds it
class _Held {
  _Held(this.epoch, this.start, this.head, this._chain, this._next, this._kept);

  factory _Held.of(Grant g) =>
      _Held(g.epoch, g.next, g.head, g.chain, g.next, {});

  factory _Held.fromJson(Map<String, dynamic> j) => _Held(
    j['e'] as int,
    j['b'] as int,
    _bytes(j['h']),
    _bytes(j['c']),
    j['n'] as int,
    {
      for (final e in ((j['kept'] as Map?) ?? const {}).entries)
        int.parse(e.key as String): _bytes(e.value),
    },
  );

  Map<String, dynamic> toJson() => {
    'e': epoch,
    'b': start,
    'h': base64.encode(head),
    'c': base64.encode(_chain),
    'n': _next,
    if (_kept.isNotEmpty)
      'kept': {
        for (final e in _kept.entries) '${e.key}': base64.encode(e.value),
      },
  };

  final int epoch;

  /// The first message we can read in it
  final int start;
  final Uint8List head;
  Uint8List _chain;
  int _next;

  /// Keys of messages passed over
  final Map<int, Uint8List> _kept;

  /// The key of message [seq], and what makes it used up. Nothing changes
  /// before that is called.
  (Uint8List, void Function()) at(int seq) {
    if (_kept[seq] case final key?) return (key, () => _kept.remove(seq));
    if (seq < _next) throw RatchetError('the key of #$seq is gone');
    if (seq - _next > maxChainSteps) {
      throw RatchetError('#$seq is too far ahead');
    }
    var chain = _chain;
    final passed = <int, Uint8List>{};
    for (var n = _next; n < seq; n++) {
      final (key, next) = advanceChain(chain);
      if (seq - n <= maxKeptKeys) passed[n] = key;
      chain = next;
    }
    final (key, next) = advanceChain(chain);
    return (
      key,
      () {
        _chain = next;
        _next = seq + 1;
        _kept.addAll(passed);
        while (_kept.length > maxKeptKeys) {
          _kept.remove(_kept.keys.reduce(min));
        }
      },
    );
  }
}

/// What we hold of one writer
class _Writer {
  _Writer();

  factory _Writer.fromJson(Map<String, dynamic> j) => _Writer()
    ..got = (j['got'] as int?) ?? 0
    ..links.addAll({
      for (final e in ((j['links'] as Map?) ?? const {}).entries)
        e.key as String: (
          (e.value as List)[0] as String,
          _bytes((e.value as List)[1]),
          (e.value as List)[2] as int,
        ),
    })
    ..epochs.addAll([
      for (final e in (j['epochs'] as List?) ?? const [])
        _Held.fromJson(e as Map<String, dynamic>),
    ]);

  Map<String, dynamic> toJson() => {
    'got': got,
    if (links.isNotEmpty)
      'links': {
        for (final e in links.entries)
          e.key: [e.value.$1, base64.encode(e.value.$2), e.value.$3],
      },
    'epochs': [for (final e in epochs) e.toJson()],
  };

  /// The newest epoch we were given: what our header confirms
  int got = 0;

  /// By the name of a secret they sent: the offer of ours it came with, the
  /// key of the next box, and its number
  final Map<String, (String, Uint8List, int)> links = {};

  /// Newest first
  final List<_Held> epochs = [];
}

/// How a message's epoch stands to the keys we have of its writer
enum EpochStanding {
  /// We have its keys
  here,

  /// They have not reached us
  ahead,

  /// They passed us by
  missed,
}

/// What a reader's header says that decides what they are given: their
/// offer, null if it could not be read, and the epoch of ours they have
typedef ReaderState = ({KeyOffer? offer, int got});

/// Everything one phone keeps of a group's message keys. A backup has none
/// of it.
class GroupKeys {
  GroupKeys();

  factory GroupKeys.fromJson(Map<String, dynamic>? j) {
    // Nothing kept: this comes from a backup
    if (j == null) return GroupKeys()..lost = true;
    final keys = GroupKeys()
      ..lost = j['lost'] == true
      .._used = j['used'] == true;
    if (j['own'] case final Map<String, dynamic> own) {
      keys._own = Grant.fromJson(own);
    }
    for (final o in (j['offers'] as List?) ?? const []) {
      final m = o as Map<String, dynamic>;
      keys._offers.add((OwnOffer.fromJson(m), m['at'] as int));
    }
    for (final e in ((j['to'] as Map?) ?? const {}).entries) {
      keys._to[e.key as String] = _Reader.fromJson(
        e.value as Map<String, dynamic>,
      );
    }
    for (final e in ((j['from'] as Map?) ?? const {}).entries) {
      keys._from[e.key as String] = _Writer.fromJson(
        e.value as Map<String, dynamic>,
      );
    }
    return keys;
  }

  Map<String, dynamic> toJson() => {
    if (_own case final own?) 'own': own.toJson(),
    if (_used) 'used': true,
    if (lost) 'lost': true,
    'offers': [
      for (final (o, at) in _offers) {...o.toJson(), 'at': at},
    ],
    'to': {for (final e in _to.entries) e.key: e.value.toJson()},
    'from': {for (final e in _from.entries) e.key: e.value.toJson()},
  };

  /// Our own chain, as it stands
  Grant? _own;
  bool _used = false;

  /// We had keys before, which a backup did not bring back
  bool lost = false;

  /// Newest first, with when each was made
  final List<(OwnOffer, int)> _offers = [];
  final Map<String, _Reader> _to = {};
  final Map<String, _Writer> _from = {};

  bool get canWrite => _own != null;
  int get epoch => _own?.epoch ?? 0;

  /// What the members' part of our own header is sealed with
  Uint8List? get headKey => _own?.head;

  /// Whether our epoch began before [time] and was written in
  bool worn(int time) => _used && epoch < time;

  /// The offer we publish
  KeyOffer? get offer => _offers.firstOrNull?.$1.offer;

  /// Those who were given our present keys, or will be
  Iterable<String> get readers => _to.keys;

  /// Confirmations for our header: the newest epoch we have of each writer
  Map<String, int> get got => {
    for (final e in _from.entries)
      if (e.value.got > 0) e.key: e.value.got,
  };

  /// Publish a new offer if there is none, or if the present one was made
  /// before [time] and used. Whether there is a new one. One that was
  /// replaced before [time] is forgotten: with it, whoever recorded the boxes
  /// sealed to it could still open them.
  Future<bool> renewOffer(RatchetCrypto crypto, int now, int time) async {
    while (_offers.length > 1 && _offers[_offers.length - 2].$2 < time) {
      _offers.removeLast();
      _dropLinks();
    }
    if (_offers.isNotEmpty) {
      final (last, at) = _offers.first;
      final id = offerId(last.offer);
      if (at >= time ||
          !_from.values.any((w) => w.links.values.any((l) => l.$1 == id))) {
        return false;
      }
    }
    _offers.insert(0, (await OwnOffer.make(crypto), now));
    if (_offers.length > maxOffers) _offers.length = maxOffers;
    _dropLinks();
    return true;
  }

  /// Forget what belongs to offers that are gone
  void _dropLinks() {
    final ids = {for (final (o, _) in _offers) offerId(o.offer)};
    for (final w in _from.values) {
      w.links.removeWhere((_, l) => !ids.contains(l.$1));
    }
    _from.removeWhere((_, w) => w.links.isEmpty && w.epochs.isEmpty);
  }

  /// Begin an epoch of ours from 64 random bytes. [next] is the number of
  /// the first message to be sealed in it.
  void begin(Uint8List random, {required int now, required int next}) {
    _own = Grant(
      max(now, epoch + 1),
      random.sublist(0, 32),
      random.sublist(32, 64),
      next,
    );
    _used = false;
  }

  /// See that everyone in [readers], by tag, has our keys or a box with
  /// them, and nobody else is given any more. The keys have to be saved
  /// before the boxes are published. Whether there are new boxes.
  Future<bool> share(
    RatchetCrypto crypto, {
    required String gid,
    required String me,
    required Map<String, ReaderState> readers,
  }) async {
    final own = _own;
    if (own == null) return false;
    _to.removeWhere((tag, _) => !readers.containsKey(tag));
    (String, String)? pair;
    var made = false;
    for (final MapEntry(key: tag, value: state) in readers.entries) {
      final r = _to.putIfAbsent(tag, _Reader.new);
      // Two parcels with one epoch: which of them they opened is not known,
      // so neither is gone on with
      final again = {
        for (final p in r.parcels.take(max(0, r.parcels.length - 1)))
          for (final b in p.boxes) b.epoch,
      };
      for (final p in r.parcels) {
        final before = p.boxes.length;
        final unsure =
            p == r.parcels.last &&
            p.boxes.any((b) => b.epoch <= state.got && again.contains(b.epoch));
        p.boxes.removeWhere((b) => b.epoch <= state.got);
        if (unsure) r.key = null;
        if (p.boxes.length < before && !unsure) p.carried = null;
      }
      final last = r.parcels.lastOrNull;
      r.parcels.removeWhere((p) => p.boxes.isEmpty && p != last);
      r.owed.removeWhere((g) => g.epoch <= state.got);
      final offer = state.offer;
      final id = offer == null ? null : offerId(offer);
      final under = r.parcels.any(
        (p) =>
            (id == null || p.offer == id) &&
            p.boxes.any((b) => b.epoch == own.epoch),
      );
      if (state.got < own.epoch &&
          !under &&
          !r.owed.any((g) => g.epoch == own.epoch)) {
        r.owed.add(own);
      }
      if (offer == null || id == null || r.owed.isEmpty) continue;
      if (r.parcels.lastOrNull?.offer != id || r.key == null) {
        final (carried, secret) = await crypto.encapsulate(
          base64.decode(offer.kem),
        );
        r
          ..parcels.removeWhere((p) => p.boxes.isEmpty)
          ..parcels.add(Parcel(id, _linkId(carried), carried, []))
          ..key = hkdf(
            Uint8List(32),
            secret,
            '$groupDomain|link|$gid|$me|$tag|$id',
            32,
          )
          ..step = 0;
      }
      pair ??= await crypto.newPair();
      final agreed = await crypto.agree(pair.$2, offer.public);
      for (final g in r.owed) {
        final (key, next) = advanceChain(r.key!);
        final text = _boxText(gid, me, tag, id, g.epoch, r.step, pair.$1);
        final (nonce, body) = await crypto.seal(
          hkdf(agreed, key, text, 32),
          g._pack(),
          utf8.encode(text),
        );
        r.parcels.last.boxes.add(KeyBox(r.step, g.epoch, pair.$1, nonce, body));
        r
          ..key = next
          ..step += 1;
        made = true;
      }
      r.owed.clear();
      while (r.parcels.fold(0, (n, p) => n + p.boxes.length) > maxBoxes) {
        _dropOldest(r);
      }
    }
    return made;
  }

  static String _linkId(Uint8List carried) =>
      '${sha256.convert(carried)}'.substring(0, 16);

  static String _boxText(
    String gid,
    String from,
    String to,
    String offer,
    int epoch,
    int step,
    String public,
  ) => '$groupDomain|box|$gid|$from|$to|$offer|$epoch|$step|$public';

  void _dropOldest(_Reader r) {
    r.parcels.firstWhere((p) => p.boxes.isNotEmpty).boxes.removeAt(0);
    final last = r.parcels.last;
    r.parcels.removeWhere((p) => p.boxes.isEmpty && p != last);
  }

  /// The boxes as they are published, in [room] bytes at most: whoever has
  /// the most waiting gives up their oldest first.
  Uint8List boxes(int room) {
    for (;;) {
      final out = utf8.encode(
        jsonEncode({
          for (final e in _to.entries)
            if (e.value.parcels.any((p) => p.boxes.isNotEmpty))
              e.key: [
                for (final p in e.value.parcels)
                  if (p.boxes.isNotEmpty) p.toJson(),
              ],
        }),
      );
      if (out.length <= room) return out;
      int waiting(_Reader r) => r.parcels.fold(0, (n, p) => n + p.boxes.length);
      _dropOldest(_to.values.reduce((a, b) => waiting(b) > waiting(a) ? b : a));
    }
  }

  /// Open the boxes [writer] has for us. Null if none held anything new;
  /// else the number of the first message we can read, if we could read
  /// none of theirs before, or 0.
  Future<int?> open(
    RatchetCrypto crypto, {
    required String gid,
    required String me,
    required String writer,
    required List<Parcel> parcels,
  }) async {
    final w = _from[writer] ?? _Writer();
    final first = w.epochs.isEmpty;
    var news = false;
    for (final p in parcels) {
      final own = _offers
          .map((o) => o.$1)
          .where((o) => offerId(o.offer) == p.offer)
          .firstOrNull;
      if (own == null) continue;
      final known = w.links[p.link];
      Uint8List at;
      var step = 0;
      if (known != null) {
        if (known.$1 != p.offer) continue;
        (_, at, step) = known;
      } else {
        final carried = p.carried;
        if (carried == null || _linkId(carried) != p.link) continue;
        final secret = await crypto.decapsulate(own.seed, carried);
        at = hkdf(
          Uint8List(32),
          secret,
          '$groupDomain|link|$gid|$writer|$me|${p.offer}',
          32,
        );
      }
      for (final b in p.boxes) {
        if (b.step < step || b.step - step > _maxBoxSteps) continue;
        var key = at;
        for (var n = step; n < b.step; n++) {
          key = advanceChain(key).$2;
        }
        final (box, next) = advanceChain(key);
        final text = _boxText(
          gid,
          writer,
          me,
          p.offer,
          b.epoch,
          b.step,
          b.public,
        );
        final Grant grant;
        try {
          grant = Grant._unpack(
            b.epoch,
            await crypto.open(
              hkdf(await crypto.agree(own.pair, b.public), box, text, 32),
              b.nonce,
              b.body,
              utf8.encode(text),
            ),
          );
        } on Object catch (_) {
          continue;
        }
        at = next;
        step = b.step + 1;
        w.links[p.link] = (p.offer, at, step);
        if (grant.epoch <= w.got) continue;
        w.epochs.insert(0, _Held.of(grant));
        if (w.epochs.length > maxEpochs) w.epochs.removeLast();
        w.got = grant.epoch;
        news = true;
      }
    }
    if (!news) return null;
    _from[writer] = w;
    return first ? w.epochs.last.start : 0;
  }

  /// What the members' part of [writer]'s header is sealed with in [epoch]
  Uint8List? headKeyOf(String writer, int epoch) =>
      _from[writer]?.epochs.where((e) => e.epoch == epoch).firstOrNull?.head;

  /// Whether we can read anything of [writer]
  bool reads(String writer) => _from[writer]?.epochs.isNotEmpty ?? false;

  EpochStanding standing(String writer, int epoch) {
    final w = _from[writer];
    if (w == null || epoch > w.got) return EpochStanding.ahead;
    return w.epochs.any((e) => e.epoch == epoch)
        ? EpochStanding.here
        : EpochStanding.missed;
  }

  /// Encrypt our message [seq]. The keys have to be saved before it leaves.
  Future<Map<String, dynamic>> seal(
    RatchetCrypto crypto, {
    required String gid,
    required String me,
    required int seq,
    required Uint8List plain,
  }) async {
    final own = _own;
    if (own == null) {
      throw const RatchetError('there are no keys to write with yet');
    }
    if (seq < own.next) throw RatchetError('the key of #$seq is gone');
    if (seq - own.next > maxChainSteps) {
      throw RatchetError('#$seq is too far ahead');
    }
    var chain = own.chain;
    for (var n = own.next; n < seq; n++) {
      chain = advanceChain(chain).$2;
    }
    final (key, next) = advanceChain(chain);
    _own = Grant(own.epoch, next, own.head, seq + 1);
    _used = true;
    final (nonce, body) = await crypto.seal(
      key,
      plain,
      groupMessageAad(gid, me, own.epoch, seq),
    );
    return {
      'gk': 3,
      'e': own.epoch,
      'n': base64.encode(nonce),
      'c': base64.encode(body),
    };
  }

  /// Decrypt message [seq] of [writer]
  Future<Uint8List> openMessage(
    RatchetCrypto crypto, {
    required String gid,
    required String writer,
    required int seq,
    required int epoch,
    required Uint8List nonce,
    required Uint8List body,
  }) async {
    final held = _from[writer]?.epochs
        .where((e) => e.epoch == epoch)
        .firstOrNull;
    if (held == null) throw const RatchetError('its keys are not here');
    final (key, use) = held.at(seq);
    final plain = await crypto.open(
      key,
      nonce,
      body,
      groupMessageAad(gid, writer, epoch, seq),
    );
    use();
    return plain;
  }

  /// Everything of [writer] up to [floor] was read: drop the keys that
  /// nothing can come for any more
  void tidy(String writer, int floor) {
    final epochs = _from[writer]?.epochs;
    if (epochs == null) return;
    final past = epochs.indexWhere((e) => floor >= e.start - 1);
    if (past >= 0) epochs.length = past + 1;
    for (final e in epochs) {
      e._kept.removeWhere((seq, _) => seq <= floor);
    }
  }

  /// [writer] is gone from the group. What the next box of theirs would be
  /// opened with stays, for as long as the offer it belongs to: they may
  /// turn out not to have been removed.
  void forget(String writer) => _from[writer]
    ?..epochs.clear()
    ..got = 0;
}
