// The keys of a one-to-one conversation: how two people agree on a session,
// and the Double Ratchet that gives every message a key of its own.
//
// A session starts from an offer, one-time public keys that each side keeps
// published in its signed header, and an answer to it in the other side's
// header. It mixes three X25519 agreements, as X3DH does, with an ML-KEM-768
// secret. From there on it is the Double Ratchet as Signal describes it, with
// one difference: a message's place in its chain is worked out from its number
// in the conversation, which only grows, so no other counters are sent.
//
// Everything here works on values: nothing is changed in place, so a message
// that does not open leaves the keys as they were. The Linux client has the
// same in src/ratchet.rs, and both have the same test of a whole exchange.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;

/// What the ratchet needs from outside: Veilid's cryptography in the app, a
/// stand-in in tests
abstract interface class RatchetCrypto {
  /// A new key pair: its public key, and the pair as text
  Future<(String public, String pair)> newPair();

  /// The 32 bytes that [pair] and [public] agree on
  Future<Uint8List> agree(String pair, String public);

  /// A new ML-KEM key pair: its seed and its public key
  Future<(Uint8List seed, Uint8List public)> newKem();

  /// A fresh secret for the holder of [public], and what carries it
  Future<(Uint8List carried, Uint8List secret)> encapsulate(Uint8List public);

  Future<Uint8List> decapsulate(Uint8List seed, Uint8List carried);

  Future<(Uint8List nonce, Uint8List body)> seal(
    Uint8List key,
    Uint8List plain,
    Uint8List ad,
  );

  Future<Uint8List> open(
    Uint8List key,
    Uint8List nonce,
    Uint8List body,
    Uint8List ad,
  );
}

/// Why a message was not opened or keys were not agreed on
class RatchetError implements Exception {
  const RatchetError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Separates these keys and texts from any other use
const ratchetDomain = 'kast-r1';

/// How far one message can be ahead of the last one in its chain: far more
/// than anyone leaves unread, and still a moment's work
const maxChainSteps = 100000;

/// Keys kept for messages that were passed over and may still come. A writer
/// keeps about a thousand unread messages.
const maxKeptKeys = 2000;

Uint8List _hmac(List<int> key, List<int> data) =>
    Uint8List.fromList(Hmac(sha256, key).convert(data).bytes);

/// HKDF-SHA256 (RFC 5869)
Uint8List hkdf(List<int> salt, List<int> secret, String info, int length) {
  final prk = _hmac(salt, secret);
  final out = BytesBuilder();
  var last = Uint8List(0);
  for (var i = 1; out.length < length; i++) {
    last = _hmac(prk, [...last, ...utf8.encode(info), i]);
    out.add(last);
  }
  return Uint8List.sublistView(out.toBytes(), 0, length);
}

(Uint8List root, Uint8List chain) _step(Uint8List root, Uint8List agreed) {
  final both = hkdf(root, agreed, '$ratchetDomain|step', 64);
  return (both.sublist(0, 32), both.sublist(32));
}

/// One step of a chain: the key of the message it stands at, and the chain
/// after it. Neither leads back to what was before.
(Uint8List key, Uint8List next) advanceChain(Uint8List chain) =>
    (_hmac(chain, const [1]), _hmac(chain, const [2]));

/// One-time keys that the other side can start a session with
class KeyOffer {
  const KeyOffer(this.public, this.kem);

  /// An X25519 key, and an ML-KEM-768 key in base64
  final String public;
  final String kem;

  Map<String, dynamic> toJson() => {'k': public, 'm': kem};

  /// As it stands in the text a header is signed over
  String get text => '$public,$kem';
}

/// Our own offer, with its secret halves. Used once, then replaced.
class OwnOffer {
  const OwnOffer(this.pair, this.seed, this.offer);

  factory OwnOffer.fromJson(Map<String, dynamic> j) => OwnOffer(
    j['pair'] as String,
    base64.decode(j['seed'] as String),
    KeyOffer(j['k'] as String, j['m'] as String),
  );

  static Future<OwnOffer> make(RatchetCrypto crypto) async {
    final (public, pair) = await crypto.newPair();
    final (seed, kem) = await crypto.newKem();
    return OwnOffer(pair, seed, KeyOffer(public, base64.encode(kem)));
  }

  final String pair;
  final Uint8List seed;
  final KeyOffer offer;

  Map<String, dynamic> toJson() => {
    'pair': pair,
    'seed': base64.encode(seed),
    ...offer.toJson(),
  };
}

/// What the side that starts a session says of it: all public
class KeyAnswer {
  const KeyAnswer({
    required this.epoch,
    required this.offer,
    required this.once,
    required this.first,
    required this.carried,
  });

  factory KeyAnswer.fromJson(Map<String, dynamic> j) => KeyAnswer(
    epoch: j['e'] as int,
    offer: j['o'] as String,
    once: j['k'] as String,
    first: j['r'] as String,
    carried: j['c'] as String,
  );

  /// Which session this is: a time in milliseconds that only grows
  final int epoch;

  /// The X25519 key of the offer it answers
  final String offer;

  /// The one-time key of whoever answers, and their first ratchet key
  final String once;
  final String first;

  /// The ML-KEM ciphertext, base64
  final String carried;

  Map<String, dynamic> toJson() => {
    'e': epoch,
    'o': offer,
    'k': once,
    'r': first,
    'c': carried,
  };

  String get text => '$epoch,$offer,$once,$first,$carried';
}

/// A message as it is stored and sent. All but the body can be read by
/// whoever can read the record, and all of it is signed.
class SealedMessage {
  const SealedMessage({
    required this.epoch,
    required this.key,
    required this.first,
    required this.seq,
    required this.nonce,
    required this.body,
  });

  /// The session it belongs to
  final int epoch;

  /// The sender's ratchet key, and the number of the first message under it
  final String key;
  final int first;

  /// The message's number in the conversation
  final int seq;
  final Uint8List nonce;
  final Uint8List body;

  String _place(String kind, String conversation, int side) =>
      '$ratchetDomain|$kind|$conversation|$side|$epoch|$key|$first|$seq';

  /// Bound into the encryption; [side] is the sender's
  Uint8List ad(String conversation, int side) =>
      utf8.encode(_place('msg', conversation, side));

  /// What the sender's identity key signs. It covers the encrypted form, so
  /// the signature tells nothing of what the message says, and a message is
  /// known to be the contact's before any key is worked out for it.
  Uint8List signedText(String conversation, int side) => utf8.encode(
    '${_place('sent', conversation, side)}'
    '|${base64.encode(nonce)}|${base64.encode(body)}',
  );
}

/// One side's keys in a session
class Session {
  Session._({
    required this.epoch,
    required this._root,
    required this._own,
    required this._ownPublic,
    required this._peer,
    required this._send,
    this._sendFirst,
    this._sendNext,
    this._receive,
    this._receiveNext,
    this.heardFrom,
    Map<String, Uint8List> kept = const {},
  }) : _kept = Map.unmodifiable(kept);

  factory Session.fromJson(Map<String, dynamic> j) => Session._(
    epoch: j['e'] as int,
    root: base64.decode(j['root'] as String),
    own: j['own'] as String,
    ownPublic: j['pub'] as String,
    peer: j['peer'] as String,
    send: base64.decode(j['send'] as String),
    sendFirst: j['send_first'] as int?,
    sendNext: j['send_next'] as int?,
    receive: j['receive'] == null
        ? null
        : base64.decode(j['receive'] as String),
    receiveNext: j['receive_next'] as int?,
    heardFrom: j['heard_from'] as int?,
    kept: {
      for (final e in ((j['kept'] as Map?) ?? const {}).entries)
        e.key as String: base64.decode(e.value as String),
    },
  );

  Map<String, dynamic> toJson() => {
    'e': epoch,
    'root': base64.encode(_root),
    'own': _own,
    'pub': _ownPublic,
    'peer': _peer,
    'send': base64.encode(_send),
    'send_first': ?_sendFirst,
    'send_next': ?_sendNext,
    if (_receive case final r?) 'receive': base64.encode(r),
    'receive_next': ?_receiveNext,
    'heard_from': ?heardFrom,
    if (_kept.isNotEmpty)
      'kept': {for (final e in _kept.entries) e.key: base64.encode(e.value)},
  };

  Session _with({
    Uint8List? root,
    String? own,
    String? ownPublic,
    String? peer,
    Uint8List? send,
    (int?, int?)? sent,
    Uint8List? receive,
    int? receiveNext,
    int? heardFrom,
    Map<String, Uint8List>? kept,
  }) => Session._(
    epoch: epoch,
    root: root ?? _root,
    own: own ?? _own,
    ownPublic: ownPublic ?? _ownPublic,
    peer: peer ?? _peer,
    send: send ?? _send,
    sendFirst: sent == null ? _sendFirst : sent.$1,
    sendNext: sent == null ? _sendNext : sent.$2,
    receive: receive ?? _receive,
    receiveNext: receiveNext ?? _receiveNext,
    heardFrom: heardFrom ?? this.heardFrom,
    kept: kept ?? _kept,
  );

  final int epoch;
  final Uint8List _root;

  /// Our current ratchet key pair, and theirs as last heard
  final String _own;
  final String _ownPublic;
  final String _peer;

  /// The chain we send with, where it began and the number it stands at
  final Uint8List _send;
  final int? _sendFirst;
  final int? _sendNext;

  /// The chain we receive with, and the number it stands at
  final Uint8List? _receive;
  final int? _receiveNext;

  /// The lowest number a message of theirs can have in this session; null
  /// until one arrived
  final int? heardFrom;

  /// Keys of messages passed over, by ratchet key and number
  final Map<String, Uint8List> _kept;

  /// How many such keys there are
  int get keptKeys => _kept.length;

  static Uint8List _first({
    required String conversation,
    required String starter,
    required String offerer,
    required KeyAnswer answer,
    required String kem,
    required List<Uint8List> agreed,
  }) {
    final bound = sha256.convert(utf8.encode('$kem|${answer.carried}'));
    return hkdf(
      Uint8List(32),
      [...List.filled(32, 0xff), for (final a in agreed) ...a],
      '$ratchetDomain|session|$conversation|${answer.epoch}|$starter|$offerer'
      '|${answer.offer}|${answer.once}|${answer.first}|$bound',
      32,
    );
  }

  /// Start a session from the contact's offer. We can send at once; they can
  /// follow as soon as they read the answer.
  static Future<(Session, KeyAnswer)> start(
    RatchetCrypto crypto, {
    required String conversation,
    required int epoch,
    required String identity,
    required String identityPublic,
    required String peerIdentity,
    required KeyOffer offer,
  }) async {
    final (once, oncePair) = await crypto.newPair();
    final (first, firstPair) = await crypto.newPair();
    final (carried, secret) = await crypto.encapsulate(
      base64.decode(offer.kem),
    );
    final answer = KeyAnswer(
      epoch: epoch,
      offer: offer.public,
      once: once,
      first: first,
      carried: base64.encode(carried),
    );
    final root = _first(
      conversation: conversation,
      starter: identityPublic,
      offerer: peerIdentity,
      answer: answer,
      kem: offer.kem,
      agreed: [
        await crypto.agree(identity, offer.public),
        await crypto.agree(oncePair, peerIdentity),
        await crypto.agree(oncePair, offer.public),
        secret,
      ],
    );
    final (next, send) = _step(
      root,
      await crypto.agree(firstPair, offer.public),
    );
    return (
      Session._(
        epoch: epoch,
        root: next,
        own: firstPair,
        ownPublic: first,
        peer: offer.public,
        send: send,
      ),
      answer,
    );
  }

  /// Follow the contact into the session they started from [offer], which
  /// is not to be used again.
  static Future<Session> follow(
    RatchetCrypto crypto, {
    required String conversation,
    required String identity,
    required String identityPublic,
    required String peerIdentity,
    required OwnOffer offer,
    required KeyAnswer answer,
  }) async {
    final root = _first(
      conversation: conversation,
      starter: peerIdentity,
      offerer: identityPublic,
      answer: answer,
      kem: offer.offer.kem,
      agreed: [
        await crypto.agree(offer.pair, peerIdentity),
        await crypto.agree(identity, answer.once),
        await crypto.agree(offer.pair, answer.once),
        await crypto.decapsulate(offer.seed, base64.decode(answer.carried)),
      ],
    );
    final (middle, receive) = _step(
      root,
      await crypto.agree(offer.pair, answer.first),
    );
    final (public, pair) = await crypto.newPair();
    final (next, send) = _step(middle, await crypto.agree(pair, answer.first));
    return Session._(
      epoch: answer.epoch,
      root: next,
      own: pair,
      ownPublic: public,
      peer: answer.first,
      send: send,
      receive: receive,
    );
  }

  /// Encrypt our message [seq], which has to be beyond every one sealed
  /// before it. The session returned takes this one's place, and has to be
  /// saved before the message leaves.
  Future<(Session, SealedMessage)> seal(
    RatchetCrypto crypto, {
    required String conversation,
    required int side,
    required int seq,
    required Uint8List plain,
  }) async {
    final first = _sendFirst ?? seq;
    var at = _sendNext ?? seq;
    if (seq < at) throw RatchetError('the key of #$seq was already used');
    if (seq - at > maxChainSteps) {
      throw RatchetError('#$seq is too far ahead');
    }
    var chain = _send;
    for (; at < seq; at++) {
      chain = advanceChain(chain).$2;
    }
    final (key, next) = advanceChain(chain);
    final place = SealedMessage(
      epoch: epoch,
      key: _ownPublic,
      first: first,
      seq: seq,
      nonce: Uint8List(0),
      body: Uint8List(0),
    );
    final (nonce, body) = await crypto.seal(
      key,
      plain,
      place.ad(conversation, side),
    );
    return (
      _with(send: next, sent: (first, seq + 1)),
      SealedMessage(
        epoch: epoch,
        key: _ownPublic,
        first: first,
        seq: seq,
        nonce: nonce,
        body: body,
      ),
    );
  }

  /// Decrypt a message of the contact's, whose signature was checked. [side]
  /// is theirs. The session returned takes this one's place.
  Future<(Session, Uint8List)> open(
    RatchetCrypto crypto, {
    required String conversation,
    required int side,
    required SealedMessage message,
  }) async {
    final ad = message.ad(conversation, side);
    final seq = message.seq;
    if (message.first > seq) {
      throw const RatchetError('its chain begins after it');
    }
    final name = '${message.key}|$seq';
    final heard = min(heardFrom ?? message.first, message.first);
    if (_kept[name] case final key?) {
      final plain = await crypto.open(key, message.nonce, message.body, ad);
      return (
        _with(kept: Map.of(_kept)..remove(name), heardFrom: heard),
        plain,
      );
    }

    final kept = Map.of(_kept);
    // Walk a chain from [at] to [to], keeping the keys passed over
    Uint8List walk(Uint8List chain, String under, int at, int to) {
      if (to - at > maxChainSteps) {
        throw RatchetError('#$seq is too far ahead');
      }
      for (; at < to; at++) {
        final (key, next) = advanceChain(chain);
        if (to - at <= maxKeptKeys) kept['$under|$at'] = key;
        chain = next;
      }
      return chain;
    }

    var session = this;
    final Uint8List chain;
    if (message.key == _peer) {
      final receive = _receive;
      if (receive == null) {
        throw const RatchetError('it names a key that sends nothing');
      }
      final at = _receiveNext ?? message.first;
      if (seq < at) throw RatchetError('the key of #$seq is gone');
      chain = walk(receive, _peer, at, seq);
    } else {
      // They heard from us and turned to a new key. What is missing under
      // the last one ends where this one begins.
      final (receive, at) = (_receive, _receiveNext);
      if (receive != null && at != null && message.first > at) {
        walk(receive, _peer, at, message.first);
      }
      final (middle, theirs) = _step(
        _root,
        await crypto.agree(_own, message.key),
      );
      chain = walk(theirs, message.key, message.first, seq);
      final (public, pair) = await crypto.newPair();
      final (root, send) = _step(middle, await crypto.agree(pair, message.key));
      session = _with(
        root: root,
        own: pair,
        ownPublic: public,
        peer: message.key,
        send: send,
        sent: (null, null),
      );
    }
    final (key, next) = advanceChain(chain);
    final plain = await crypto.open(key, message.nonce, message.body, ad);
    while (kept.length > maxKeptKeys) {
      kept.remove(kept.keys.first);
    }
    return (
      session._with(
        receive: next,
        receiveNext: seq + 1,
        heardFrom: heard,
        kept: kept,
      ),
      plain,
    );
  }

  /// Without the keys of messages up to [floor], which are all accounted for
  Session forget(int floor) {
    bool gone(String name) =>
        int.parse(name.substring(name.lastIndexOf('|') + 1)) <= floor;
    if (!_kept.keys.any(gone)) return this;
    return _with(kept: Map.of(_kept)..removeWhere((name, _) => gone(name)));
  }
}
