// The chains of a group, without a network. The Linux client's test of the
// same name checks the same values.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/group_keys.dart';
import 'package:kast_app/ratchet.dart';

/// Encryption that gives the same every time
class _Plain implements RatchetCrypto {
  int _made = 0;

  Uint8List _tag(List<int> key, List<int> nonce, List<int> ad, List<int> p) =>
      Uint8List.fromList(
        Hmac(sha256, key).convert([...nonce, ...ad, ...p]).bytes.sublist(0, 16),
      );

  @override
  Future<(Uint8List, Uint8List)> seal(
    Uint8List key,
    Uint8List plain,
    Uint8List ad,
  ) async {
    final nonce = Uint8List(24)..[0] = ++_made;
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
    final plain = body.sublist(0, body.length - 16);
    if ('${_tag(key, nonce, ad, plain)}' !=
        '${body.sublist(body.length - 16)}') {
      throw const RatchetError('does not open');
    }
    return plain;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

const _a = 'aaaaaaaaaaaaaaaa', _b = 'bbbbbbbbbbbbbbbb', _c = 'cccccccccccccccc';

GroupKeys _keys(String own, {int epoch = 1000, int byte = 1}) {
  final keys = GroupKeys();
  _add(keys, own, epoch, byte);
  return keys;
}

void _add(GroupKeys keys, String own, int epoch, int byte) {
  keys.take(epoch, Uint8List(32)..fillRange(0, 32, byte));
  keys.divide(
    gid: 'gid',
    told: epoch,
    listed: {_a, _b},
    known: const {},
    own: [own],
  );
}

final _crypto = _Plain();

Future<Map<String, dynamic>> _seal(GroupKeys keys, String head, int seq) =>
    keys.seal(
      _crypto,
      gid: 'gid',
      head: head,
      seq: seq,
      plain: utf8.encode('$head $seq'),
    );

Future<String> _open(
  GroupKeys keys,
  String head,
  int seq,
  Map<String, dynamic> m,
) async => utf8.decode(
  await keys.open(
    _crypto,
    gid: 'gid',
    head: head,
    seq: seq,
    epoch: m['e'] as int,
    writer: m['w'] as String,
    first: m['f'] as int,
    nonce: base64.decode(m['n'] as String),
    body: base64.decode(m['c'] as String),
  ),
);

GroupKeys _reload(GroupKeys keys) => GroupKeys.fromJson(
  jsonDecode(jsonEncode(keys.toJson())) as Map<String, dynamic>,
);

final _refused = throwsA(isA<RatchetError>());

void main() {
  test('the values are the same as the Linux client\'s', () async {
    final crypto = _Plain();
    final keys = _keys(_a);
    final said = StringBuffer();
    for (final seq in [5, 6, 9]) {
      final m = await keys.seal(
        crypto,
        gid: 'gid',
        head: _a,
        seq: seq,
        plain: utf8.encode('#$seq'),
      );
      said.write('${m['e']}|${m['w']}|${m['f']}|${m['n']}|${m['c']}\n');
    }
    expect(
      '${sha256.convert(utf8.encode('$said'))}',
      'd6047b9ddd8072d16378a20506363126e6d9d7d65517336efd5beb986ee37f92',
    );
  });

  test('messages open in any order, once each', () async {
    final (ann, ben) = (_keys(_a), _reload(_keys(_b)));
    final m = {
      for (final s in [3, 4, 5, 6]) s: await _seal(ann, _a, s),
    };
    expect(await _open(ben, _a, 5, m[5]!), '$_a 5');
    final kept = _reload(ben);
    for (final s in [3, 6, 4]) {
      expect(await _open(kept, _a, s, m[s]!), '$_a $s');
    }
    for (final s in [3, 4, 5, 6]) {
      await expectLater(_open(kept, _a, s, m[s]!), _refused);
    }
    // Nor again by its writer
    await expectLater(_seal(ann, _a, 6), _refused);
  });

  test('one that does not open changes nothing', () async {
    final (ann, ben) = (_keys(_a), _keys(_b));
    final m = await _seal(ann, _a, 7);
    final before = jsonEncode(ben.toJson());
    for (final (head, seq, bad) in [
      (_b, 7, m),
      (_a, 8, m),
      (_a, 7, {...m, 'f': 6}),
      (_a, 7, {...m, 'w': _b}),
      (_a, 7, {...m, 'w': _c}),
      (_a, 7, {...m, 'f': 8}),
      (_a, 200000, m),
    ]) {
      await expectLater(_open(ben, head, seq, bad), _refused);
    }
    expect(jsonEncode(ben.toJson()), before);
    expect(await _open(ben, _a, 7, m), '$_a 7');
  });

  test('a secret is kept only until the creator\'s header has it', () {
    final keys = GroupKeys()..take(1000, Uint8List(32)..fillRange(0, 32, 9));
    final secret = base64.encode(List.filled(32, 9));
    bool divide(int told, Set<String> listed, List<String> own) => keys.divide(
      gid: 'gid',
      told: told,
      listed: listed,
      known: const {},
      own: own,
    );
    expect(divide(999, {_a, _b}, [_b]), isFalse);
    expect(jsonEncode(keys.toJson()), contains(secret));
    expect(keys.standing(1000), EpochStanding.ahead);
    expect(divide(1000, {_a, _b}, [_c, _b]), isTrue);
    expect(jsonEncode(keys.toJson()), isNot(contains(secret)));
    expect(keys.epochs.single.mine, _b);
    // Not listed: nothing to write with
    final other = GroupKeys()..take(1000, Uint8List(32));
    other.divide(
      gid: 'gid',
      told: 1000,
      listed: {_a},
      known: const {},
      own: [_b],
    );
    expect(other.canWrite, isFalse);
  });

  test('an epoch the header has moved past is read and not written in', () {
    final keys = _keys(_b)..take(2000, Uint8List(32));
    keys.divide(
      gid: 'gid',
      told: 3000,
      listed: {_a, _b},
      known: const {},
      own: [_b],
    );
    expect(keys.newest, 2000);
    expect(keys.epochs.first.mine, isNull);
    expect(keys.canWrite, isTrue);
    expect(keys.behind, isTrue);
    keys.stopWriting();
    expect(keys.canWrite, isFalse);
  });

  test('how an epoch stands to ours', () {
    final keys = _keys(_a);
    _add(keys, _a, 3000, 2);
    expect(keys.standing(1000), EpochStanding.here);
    expect(keys.standing(999), EpochStanding.before);
    expect(keys.standing(2000), EpochStanding.missed);
    expect(keys.standing(3001), EpochStanding.ahead);
    expect(GroupKeys().standing(5), EpochStanding.ahead);
    expect(keys.take(3000, Uint8List(32)), isFalse);
    expect(keys.nextEpoch(5), 3001);
  });

  test('old chains go once their writer has turned to a new epoch', () async {
    final (ann, ben) = (_keys(_a), _keys(_b));
    final early = [await _seal(ann, _a, 1), await _seal(ann, _a, 2)];
    _add(ann, _a, 2000, 2);
    _add(ben, _b, 2000, 2);
    final late_ = await _seal(ann, _a, 3);
    await _open(ben, _a, 3, late_);
    ben.tidy([_a], 0);
    expect(await _open(ben, _a, 1, early[0]), '$_a 1');
    ben.tidy([_a], 1);
    expect(await _open(ben, _a, 2, early[1]), '$_a 2');
    ben.tidy([_a], 3);
    expect(ben.epochs.last.chains.keys, [_b]);
  });
}
