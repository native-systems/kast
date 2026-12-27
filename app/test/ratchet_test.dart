// The keys of a conversation, with a stand-in for Veilid's cryptography that
// gives the same every time. The Linux client's test in src/ratchet.rs has
// the same stand-in and the same exchange: the two must agree to the byte.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/ratchet.dart';

final _prime = (BigInt.one << 61) - BigInt.one;

Uint8List _hash(List<int> data) =>
    Uint8List.fromList(sha256.convert(data).bytes);

class _Fake implements RatchetCrypto {
  _Fake(this.name);
  final String name;
  var _made = 0;

  Uint8List _next(String what) => _hash(utf8.encode('$what|$name|${++_made}'));

  @override
  Future<(String, String)> newPair() async {
    final secret = _next('pair')
        .take(7)
        .fold(BigInt.zero, (n, b) => (n << 8) | BigInt.from(b));
    return ('P${BigInt.from(3).modPow(secret, _prime)}', 'S$secret');
  }

  @override
  Future<Uint8List> agree(String pair, String public) async {
    final agreed = BigInt.parse(public.substring(1))
        .modPow(BigInt.parse(pair.substring(1)), _prime);
    return _hash(utf8.encode('agree|$agreed'));
  }

  @override
  Future<(Uint8List, Uint8List)> newKem() async {
    final seed = _next('kem');
    return (seed, _hash(seed));
  }

  @override
  Future<(Uint8List, Uint8List)> encapsulate(Uint8List public) async {
    final carried = _next('carried');
    return (carried, _hash([...public, ...carried]));
  }

  @override
  Future<Uint8List> decapsulate(Uint8List seed, Uint8List carried) async =>
      _hash([..._hash(seed), ...carried]);

  List<int> _tag(List<int> key, List<int> nonce, List<int> ad, List<int> p) =>
      Hmac(sha256, key).convert([...nonce, ...ad, ...p]).bytes.sublist(0, 16);

  @override
  Future<(Uint8List, Uint8List)> seal(
    Uint8List key,
    Uint8List plain,
    Uint8List ad,
  ) async {
    final nonce = _next('nonce').sublist(0, 24);
    return (
      nonce,
      Uint8List.fromList([...plain, ..._tag(key, nonce, ad, plain)]),
    );
  }

  @override
  Future<Uint8List> open(
    Uint8List key,
    Uint8List nonce,
    Uint8List body,
    Uint8List ad,
  ) async {
    if (body.length < 16) throw const RatchetError('too short');
    final plain = body.sublist(0, body.length - 16);
    final tag = _tag(key, nonce, ad, plain);
    if (base64.encode(tag) != base64.encode(body.sublist(plain.length))) {
      throw const RatchetError('does not open');
    }
    return plain;
  }
}

/// One of the two: ann made the invite and is side 0, ben is side 1
class _Side {
  _Side(this.crypto, this.side, this.session);
  final _Fake crypto;
  final int side;
  Session session;

  Future<SealedMessage> seal(int seq) async {
    final (next, message) = await session.seal(
      crypto,
      conversation: 'conv',
      side: side,
      seq: seq,
      plain: utf8.encode('${crypto.name} $seq'),
    );
    session = next;
    return message;
  }

  Future<String> open(SealedMessage message) async {
    final (next, plain) = await session.open(
      crypto,
      conversation: 'conv',
      side: 1 - side,
      message: message,
    );
    session = next;
    return utf8.decode(plain);
  }
}

Future<(_Side, _Side)> _pair() async {
  final (ann, ben) = (_Fake('ann'), _Fake('ben'));
  final (annPublic, annIdentity) = await ann.newPair();
  final (benPublic, benIdentity) = await ben.newPair();
  final offer = await OwnOffer.make(ann);
  final (started, answer) = await Session.start(
    ben,
    conversation: 'conv',
    epoch: 1000,
    identity: benIdentity,
    identityPublic: benPublic,
    peerIdentity: annPublic,
    offer: offer.offer,
  );
  final followed = await Session.follow(
    ann,
    conversation: 'conv',
    identity: annIdentity,
    identityPublic: annPublic,
    peerIdentity: benPublic,
    offer: OwnOffer.fromJson(
      jsonDecode(jsonEncode(offer.toJson())) as Map<String, dynamic>,
    ),
    answer: KeyAnswer.fromJson(answer.toJson()),
  );
  return (_Side(ann, 0, followed), _Side(ben, 1, started));
}

final _refused = throwsA(isA<RatchetError>());

void main() {
  test('HKDF is the one of RFC 5869', () {
    // Its third test case: no salt and no info
    final third = hkdf(const [], List.filled(22, 0x0b), '', 42);
    expect(
      third.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      '8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d'
      '9d201395faa4b61a96c8',
    );
  });

  test('an exchange is the same as the Linux client\'s', () async {
    final (ann, ben) = await _pair();
    // Both write before either has heard from the other
    final b = [for (var i = 1; i <= 3; i++) await ben.seal(i)];
    final a = [for (var i = 1; i <= 2; i++) await ann.seal(i)];
    // Out of order, and one that stays behind for now
    expect(await ann.open(b[0]), 'ben 1');
    expect(await ann.open(b[2]), 'ben 3');
    expect(await ben.open(a[1]), 'ann 2');
    expect(await ben.open(a[0]), 'ann 1');
    // Ben has a new key now, and leaves out a number
    final c = [await ben.seal(4), await ben.seal(5), await ben.seal(7)];
    expect(c[0].key, isNot(b[0].key));
    expect((c[2].first, c[2].seq), (4, 7));
    final d = await ann.seal(3);
    expect(await ann.open(c[2]), 'ben 7');
    expect(await ann.open(b[1]), 'ben 2');
    expect(await ann.open(c[0]), 'ben 4');
    expect(await ann.open(c[1]), 'ben 5');
    final e = await ann.seal(4);
    expect(await ben.open(e), 'ann 4');
    expect(await ben.open(d), 'ann 3');
    final f = await ben.seal(8);
    expect(await ann.open(f), 'ben 8');
    final all = StringBuffer();
    for (final m in [...b, ...c, f]) {
      all.writeln(utf8.decode(m.signedText('conv', 1)));
    }
    for (final m in [...a, d, e]) {
      all.writeln(utf8.decode(m.signedText('conv', 0)));
    }
    expect(
      sha256.convert(utf8.encode('$all')).toString(),
      'd9c379f4fc581c9246aef3d9629a4fc4ae866a2e230ef3bf0d9530a8997df304',
    );
  });

  test('a key works once and leads nowhere back', () async {
    final (ann, ben) = await _pair();
    final first = await ben.seal(1);
    await ann.open(first);
    await expectLater(ann.open(first), _refused);
    await expectLater(ben.seal(1), _refused);
    // What ann holds after a few turns opens nothing from before
    final old = [for (var i = 2; i <= 4; i++) await ben.seal(i)];
    for (final m in old) {
      await ann.open(m);
    }
    await ben.open(await ann.seal(1));
    await ann.open(await ben.seal(5));
    final thief = _Side(_Fake('eve'), 0, ann.session);
    for (final m in [first, ...old]) {
      await expectLater(thief.open(m), _refused);
    }
    // and once ann has answered and ben too, nothing that comes later
    await ben.open(await ann.seal(2));
    await ann.open(await ben.seal(6));
    await ben.open(await ann.seal(3));
    final later = await ben.seal(7);
    await expectLater(thief.open(later), _refused);
    expect(await ann.open(later), 'ben 7');
  });

  test('what does not open changes nothing', () async {
    final (ann, ben) = await _pair();
    await ben.open(await ann.seal(1));
    final good = await ben.seal(1);
    final before = jsonEncode(ann.session.toJson());
    SealedMessage but({int? epoch, String? key, int? first, int? seq}) =>
        SealedMessage(
          epoch: epoch ?? good.epoch,
          key: key ?? good.key,
          first: first ?? good.first,
          seq: seq ?? good.seq,
          nonce: good.nonce,
          body: good.body,
        );
    for (final bad in [
      but(seq: 2),
      but(first: 2),
      but(seq: 1 << 40, first: 1),
      but(seq: 1 << 40, first: (1 << 40) - 1),
      but(key: 'P5'),
      but(epoch: 7),
    ]) {
      await expectLater(ann.open(bad), _refused);
      expect(jsonEncode(ann.session.toJson()), before);
    }
    // Kept and read back in between, as the profile is
    ann.session = Session.fromJson(jsonDecode(before) as Map<String, dynamic>);
    expect(await ann.open(good), 'ben 1');
  });

  test('keys passed over are kept within bounds', () async {
    final (ann, ben) = await _pair();
    final early = await ben.seal(1);
    final near = await ben.seal(5999);
    final far = await ben.seal(6000);
    await ann.open(far);
    expect(ann.session.keptKeys, maxKeptKeys);
    await expectLater(ann.open(early), _refused);
    await ann.open(near);
    ann.session = ann.session.forget(5990);
    expect(ann.session.keptKeys, 8);
    ann.session = ann.session.forget(1 << 40);
    expect(ann.session.keptKeys, 0);
  });
}
