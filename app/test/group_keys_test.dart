// The keys of a group, with a stand-in for Veilid's cryptography. The Linux
// client's test in src/group_keys.rs has the same exchange: the two must
// agree to the byte.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/group_keys.dart';
import 'package:kast_app/ratchet.dart';

import 'fake_crypto.dart';

/// Someone in the group, with what the others read of them
class _One {
  _One(this.tag, int byte) : crypto = FakeCrypto(tag), _byte = byte;
  final String tag;
  final FakeCrypto crypto;
  final int _byte;
  GroupKeys keys = GroupKeys();
  int next = 1;

  Future<void> start(int now) async {
    await keys.renewOffer(crypto, now, 0);
    begin(now);
  }

  void begin(int now) =>
      keys.begin(Uint8List(64)..fillRange(0, 64, _byte), now: now, next: next);

  Future<bool> share(List<_One> others) => keys.share(
    crypto,
    gid: 'gid',
    me: tag,
    readers: {
      for (final o in others)
        o.tag: (offer: o.keys.offer, got: o.keys.got[tag] ?? 0),
    },
  );

  /// Open the boxes [from] has published
  Future<int?> take(_One from, {Uint8List? boxes}) {
    final all = jsonDecode(
      utf8.decode(boxes ?? from.keys.boxes(1 << 20)),
    ) as Map<String, dynamic>;
    return keys.open(
      crypto,
      gid: 'gid',
      me: tag,
      writer: from.tag,
      parcels: [
        for (final p in (all[tag] as List?) ?? const [])
          Parcel.fromJson(p as Map<String, dynamic>),
      ],
    );
  }

  Future<(int, Map<String, dynamic>)> write(String text) async {
    final seq = next++;
    return (
      seq,
      await keys.seal(
        crypto,
        gid: 'gid',
        me: tag,
        seq: seq,
        plain: utf8.encode(text),
      ),
    );
  }

  Future<String> read(_One from, (int, Map<String, dynamic>) m) async =>
      utf8.decode(
        await keys.openMessage(
          crypto,
          gid: 'gid',
          writer: from.tag,
          seq: m.$1,
          epoch: m.$2['e'] as int,
          nonce: base64.decode(m.$2['n'] as String),
          body: base64.decode(m.$2['c'] as String),
        ),
      );

  /// As after the app was closed and opened
  void reload() => keys = GroupKeys.fromJson(
    jsonDecode(jsonEncode(keys.toJson())) as Map<String, dynamic>,
  );
}

final _refused = throwsA(isA<RatchetError>());

void main() {
  late _One ann, ben, cal;
  setUp(() async {
    ann = _One('aaaaaaaaaaaaaaaa', 1);
    ben = _One('bbbbbbbbbbbbbbbb', 2);
    cal = _One('cccccccccccccccc', 3);
    for (final o in [ann, ben, cal]) {
      await o.start(1000);
    }
  });

  test('the values are the same as the Linux client\'s', () async {
    final all = <int>[];
    expect(await ann.share([ben]), isTrue);
    all.addAll(ann.keys.boxes(1 << 20));
    expect(await ben.take(ann), 1);
    final one = await ann.write('one');
    expect(await ben.read(ann, one), 'one');
    // Cal comes later, and is given the chain from here
    expect(await ann.share([ben, cal]), isTrue);
    all.addAll(ann.keys.boxes(1 << 20));
    expect(await cal.take(ann), 2);
    final two = await ann.write('two');
    ann.begin(500);
    expect(ann.keys.epoch, 1001);
    expect(await ann.share([ben, cal]), isTrue);
    all.addAll(ann.keys.boxes(1 << 20));
    expect(await ben.take(ann), 0);
    expect(await cal.take(ann), 0);
    final three = await ann.write('three');
    for (final o in [ben, cal]) {
      expect(await o.read(ann, two), 'two');
      expect(await o.read(ann, three), 'three');
    }
    for (final m in [one, two, three]) {
      all.addAll(utf8.encode(jsonEncode(m.$2)));
    }
    expect(
      '${sha256.convert(all)}',
      '8feb6d893a7a86e725e290636ed11d16ee587d7fa7e51a162cbf5c53592cf03e',
    );
  });

  test(
    'a message opens once, in any order, and not for who came later',
    () async {
      await ann.share([ben]);
      await ben.take(ann);
      final m = [for (var i = 0; i < 4; i++) await ann.write('$i')];
      await ann.share([ben, cal]);
      await cal.take(ann);
      expect(await ben.read(ann, m[2]), '2');
      ben.reload();
      expect(await ben.read(ann, m[0]), '0');
      expect(await ben.read(ann, m[3]), '3');
      expect(await ben.read(ann, m[1]), '1');
      for (final x in m) {
        await expectLater(ben.read(ann, x), _refused);
        await expectLater(cal.read(ann, x), _refused);
      }
      expect(await cal.read(ann, await ann.write('now')), 'now');
    },
  );

  test('who is taken out is given no more', () async {
    await ann.share([ben, cal]);
    await cal.take(ann);
    ann.begin(2000);
    await ann.share([ben]);
    expect(ann.keys.readers, [ben.tag]);
    expect(await cal.take(ann), isNull);
    final after = await ann.write('after');
    expect(cal.keys.standing(ann.tag, 2000), EpochStanding.ahead);
    await expectLater(cal.read(ann, after), _refused);
    await ben.take(ann);
    expect(await ben.read(ann, after), 'after');
  });

  test('boxes wait for who is away, and go once confirmed', () async {
    final first = await ann.write('1');
    await ann.share([ben]);
    // Written before Ben was given anything
    final wrote = <(int, Map<String, dynamic>)>[];
    for (var i = 1; i <= 5; i++) {
      wrote.add(await ann.write('day $i'));
      ann.begin(1000 + i);
      await ann.share([ben]);
      ann.reload();
    }
    expect(await ben.take(ann), 2);
    for (var i = 0; i < 5; i++) {
      expect(await ben.read(ann, wrote[i]), 'day ${i + 1}');
    }
    await expectLater(ben.read(ann, first), _refused);
    expect(await ann.share([ben]), isFalse);
    expect(utf8.decode(ann.keys.boxes(1 << 20)), '{}');
    // The secret of the boxes goes on without being sent again
    ann.begin(3000);
    await ann.share([ben]);
    final boxes = utf8.decode(ann.keys.boxes(1 << 20));
    expect(boxes, contains('"l"'));
    expect(boxes, isNot(contains('"c"')));
    expect(await ben.take(ann), 0);
    expect(await ben.read(ann, await ann.write('x')), 'x');
  });

  test('too many boxes: the oldest give way', () async {
    for (var i = 1; i <= maxBoxes + 4; i++) {
      ann.begin(1000 + i);
      await ann.share([ben, cal]);
    }
    expect(await ben.take(ann), isNotNull);
    expect(ben.keys.standing(ann.tag, 1002), EpochStanding.missed);
    expect(ben.keys.standing(ann.tag, 1005), EpochStanding.here);
    final small = ann.keys.boxes(1500);
    expect(small.length, lessThanOrEqualTo(1500));
    expect(await cal.take(ann, boxes: small), isNotNull);
    expect(cal.keys.standing(ann.tag, ann.keys.epoch), EpochStanding.here);
  });

  test('who lost their keys is given new ones', () async {
    await ann.share([ben]);
    await ben.take(ann);
    await ann.write('gone');
    await ann.share([ben]);
    ben.keys = GroupKeys.fromJson(null);
    expect(ben.keys.lost, isTrue);
    await ben.start(5000);
    expect(await ann.share([ben]), isTrue);
    expect(await ben.take(ann), 2);
    expect(await ben.read(ann, await ann.write('again')), 'again');
  });

  test('a new offer while a box waits: either box will do', () async {
    for (final late in [false, true]) {
      ann = _One('aaaaaaaaaaaaaaaa', 1);
      ben = _One('bbbbbbbbbbbbbbbb', 2);
      await ann.start(1000);
      await ben.start(1000);
      await cal.share([ben]);
      await ben.take(cal);
      await ann.share([ben]);
      final early = ann.keys.boxes(1 << 20);
      final said = await ann.write('between');
      expect(await ben.keys.renewOffer(ben.crypto, 9000, 8000), isTrue);
      await ann.share([ben]);
      // Ben reads what was there before or after his new offer was seen
      await ben.take(ann, boxes: late ? null : early);
      expect(await ben.read(ann, said), 'between');
      // and what comes after opens in both cases
      for (var i = 0; i < 3; i++) {
        ann.begin(10000 + i);
        await ann.share([ben]);
        expect(await ben.take(ann), 0);
        expect(await ben.read(ann, await ann.write('$i')), '$i');
      }
    }
  });

  test(
    'keys copied once are of no use after both sides renewed theirs',
    () async {
      await ann.share([ben]);
      await ben.take(ann);
      final thief = _One(ben.tag, 9)
        ..keys = GroupKeys.fromJson(
          jsonDecode(jsonEncode(ben.keys.toJson())) as Map<String, dynamic>,
        );
      expect(await ben.keys.renewOffer(ben.crypto, 9000, 8000), isTrue);
      expect(await ben.keys.renewOffer(ben.crypto, 9001, 8000), isFalse);
      ann.begin(9000);
      await ann.share([ben]);
      final m = await ann.write('safe');
      expect(await thief.take(ann), isNull);
      await expectLater(thief.read(ann, m), _refused);
      await ben.take(ann);
      expect(await ben.read(ann, m), 'safe');
    },
  );

  test('a recorded box does not open once the offer is gone', () async {
    await ann.share([ben]);
    final recorded = ann.keys.boxes(1 << 20);
    await ben.take(ann);
    expect(await ben.keys.renewOffer(ben.crypto, 9000, 8000), isTrue);
    Future<bool> opens() async {
      // All that is on the phone but what it has of the others
      final kept =
          jsonDecode(jsonEncode(ben.keys.toJson())) as Map<String, dynamic>;
      expect(kept.remove('from'), isNotNull);
      final thief = _One(ben.tag, 9)..keys = GroupKeys.fromJson(kept);
      return await thief.take(ann, boxes: recorded) != null;
    }

    // For as long as it is kept, for boxes that were on their way
    expect(await opens(), isTrue);
    expect(await ben.keys.renewOffer(ben.crypto, 9500, 9000), isFalse);
    expect(await opens(), isTrue);
    expect(await ben.keys.renewOffer(ben.crypto, 9999, 9001), isFalse);
    expect(await opens(), isFalse);
    // What was given before is still read, and new keys arrive
    expect(await ben.read(ann, await ann.write('on')), 'on');
    ann.begin(10000);
    await ann.share([ben]);
    expect(await ben.take(ann), 0);
    expect(await ben.read(ann, await ann.write('new')), 'new');
  });

  test('who was forgotten can be read again', () async {
    await ann.share([ben]);
    await ben.take(ann);
    await ann.share([ben]);
    ben.keys.forget(ann.tag);
    expect(ben.keys.got, isEmpty);
    await ann.write('missed');
    expect(await ann.share([ben]), isTrue);
    expect(await ben.take(ann), 2);
    expect(await ben.read(ann, await ann.write('back')), 'back');
  });

  test('a box changed on the way changes nothing', () async {
    await ann.share([ben]);
    final good = utf8.decode(ann.keys.boxes(1 << 20));
    final before = jsonEncode(ben.keys.toJson());
    for (final (was, now) in [
      ('[0,1000', '[0,1001'),
      ('[0,1000', '[1,1000'),
      ('"P', '"P1'),
    ]) {
      expect(good, contains(was));
      expect(
        await ben.take(ann, boxes: utf8.encode(good.replaceFirst(was, now))),
        isNull,
      );
      expect(jsonEncode(ben.keys.toJson()), before);
    }
    expect(await ben.take(ann), 1);
  });

  test('old epochs go once everything before the newer one was read', () async {
    await ann.share([ben]);
    await ann.write('1');
    ann.begin(2000);
    await ann.share([ben]);
    await ben.take(ann);
    ben.keys.tidy(ann.tag, 0);
    expect(ben.keys.standing(ann.tag, 1000), EpochStanding.here);
    ben.keys.tidy(ann.tag, 1);
    expect(ben.keys.standing(ann.tag, 1000), EpochStanding.missed);
    expect(ben.keys.standing(ann.tag, 2000), EpochStanding.here);
  });
}
