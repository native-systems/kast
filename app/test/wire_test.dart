// What a contact, a group member or the holder of an old invite code can
// write into a record or a message, and what becomes of it.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/ratchet.dart';
import 'package:kast_app/wire.dart';

/// A record key that is well formed, different for each [i]
String rk(int i, {bool secret = false}) {
  final part = '${i.toString().padLeft(42, 'A')}A';
  return secret ? 'VLD0:$part:${'s' * 43}' : 'VLD0:$part';
}

final identity = 'VLD0:${'i' * 42}A';

List<int> bytes(Object? json) => utf8.encode(jsonEncode(json));

/// A conversation header as an honest peer writes it, with [change]s
List<int> header([Map<String, Object?> change = const {}]) => bytes({
  'v': 3,
  'next': 5,
  'route': null,
  'id': identity,
  'ack': 2,
  'main': null,
  ...change,
});

PeerHeader peer(
  List<int> data, {
  int per = 31,
  int sent = 10,
  bool Function(String)? ours,
}) => PeerHeader.parse(data, per: per, sent: sent, ours: ours ?? (_) => false);

const _me = '0123456789abcdef';

GroupHeader member(
  Map<String, Object?> json, {
  int per = 114,
  int sent = 10,
  bool Function(String)? ours,
}) => GroupHeader.parse(
  bytes({
    'b': jsonEncode({'v': 4, 'c': 5, ...json}),
    's': base64.encode(List.filled(64, 1)),
  }),
  per: per,
  sent: sent,
  me: _me,
  ours: ours ?? (_) => false,
);

/// What was received of one writer
class Got implements SeenState {
  @override
  int seenFloor = 0;
  @override
  final Set<int> seenExtra = {};
}

final isWireError = throwsA(isA<WireError>());

Map<String, Object?> media([Map<String, Object?> change = const {}]) => {
  't': 'img',
  'u': 'relay:${'ab' * 16}',
  'k': base64.encode(List.filled(32, 1)),
  'n': base64.encode(List.filled(24, 2)),
  's': 1000,
  ...change,
};

Map<String, Object?> message([Map<String, Object?> change = const {}]) => {
  'seq': 3,
  'ts': 1000,
  'text': 'hello',
  ...change,
};

void main() {
  group("a signed header", signedHeaderTests);
  group('a conversation header', () {
    test('as an honest peer writes it', () {
      final h = peer(header());
      expect(h.next, 5);
      expect(h.ack, 2);
      expect(h.id, identity);
      expect(h.route, isNull);
      expect(h.main, isNull);
      expect(h.pages, isEmpty);
    });

    test('next is a message number, not any number', () {
      // The number that filled the memory of a phone at every start
      expect(() => peer(header({'next': 4611686018427387904})), isWireError);
      expect(() => peer(header({'next': maxSeq + 1})), isWireError);
      expect(() => peer(header({'next': 0})), isWireError);
      expect(() => peer(header({'next': -5})), isWireError);
      expect(() => peer(header({'next': '5'})), isWireError);
      expect(() => peer(header({'next': 5.5})), isWireError);
      expect(() => peer(header({'next': null})), isWireError);
      expect(() => peer(header({'next': 1e300})), isWireError);
      expect(peer(header({'next': maxSeq})).next, maxSeq);
    });

    test('cannot confirm more than was sent', () {
      expect(peer(header({'ack': 10}), sent: 10).ack, 10);
      expect(() => peer(header({'ack': 11}), sent: 10), isWireError);
      expect(() => peer(header({'ack': maxSeq}), sent: 10), isWireError);
      expect(() => peer(header({'ack': -1})), isWireError);
      expect(() => peer(header({'ack': '2'})), isWireError);
      // A header from before confirmations has none
      expect(peer(header({'ack': null})).ack, 0);
    });

    test('names a writer', () {
      expect(() => peer(header({'id': null})), isWireError);
      expect(() => peer(header({'id': 7})), isWireError);
      expect(() => peer(header({'id': 'VLD0:short'})), isWireError);
      expect(() => peer(header({'id': '$identity:${'x' * 43}'})), isWireError);
      expect(() => peer(header({'id': 'x' * 100000})), isWireError);
    });

    test('has a route that is a blob, or none', () {
      final blob = base64.encode(List.filled(300, 7));
      expect(peer(header({'route': blob})).route, blob);
      expect(() => peer(header({'route': 'not base64!'})), isWireError);
      expect(() => peer(header({'route': 12})), isWireError);
      expect(
        () => peer(header({'route': base64.encode(List.filled(20000, 7))})),
        isWireError,
      );
    });

    test('lists a few pages, each a record of theirs that can exist', () {
      final h = peer(
        header({
          'next': 100,
          'main': 3,
          'pages': {'0': rk(10), '2': rk(12, secret: true)},
        }),
      );
      expect(h.main, 3);
      expect(h.pages, {0: rk(10), 2: rk(12, secret: true)});

      Object? pages(Map<String, Object?> p) =>
          peer(header({'next': 100, 'pages': p}));
      // More than a reader follows
      expect(
        () => pages({for (var i = 0; i < 17; i++) '$i': rk(i)}),
        isWireError,
      );
      // Beyond what was written: 99 messages are pages 0 to 3
      expect(() => pages({'4': rk(1)}), isWireError);
      expect(() => pages({'999999999999': rk(1)}), isWireError);
      expect(() => pages({'99999999999999999999999': rk(1)}), isWireError);
      expect(() => pages({'-1': rk(1)}), isWireError);
      expect(() => pages({'one': rk(1)}), isWireError);
      expect(() => pages({' 1': rk(1)}), isWireError);
      // Not a record
      expect(() => pages({'1': 'VLD0:nothing'}), isWireError);
      expect(() => pages({'1': 5}), isWireError);
      expect(() => pages({'1': null}), isWireError);
      expect(() => pages({'1': '${rk(1)}\n'}), isWireError);
      // The same record under two pages, however it is written
      expect(() => pages({'1': rk(1), '2': rk(1, secret: true)}), isWireError);
      // Not a list at all
      expect(() => peer(header({'pages': 'x'})), isWireError);
      expect(
        () => peer(
          header({
            'pages': [rk(1)],
          }),
        ),
        isWireError,
      );
    });

    test('cannot name one of our own records as a page', () {
      final mine = rk(77, secret: true);
      expect(
        () => peer(
          header({
            'next': 100,
            'pages': {'1': rk(77)},
          }),
          ours: (k) => sameRecord(k, mine),
        ),
        isWireError,
      );
    });

    test('holds a page that was written', () {
      expect(peer(header({'next': 100, 'main': 3})).main, 3);
      expect(() => peer(header({'next': 100, 'main': 4})), isWireError);
      expect(() => peer(header({'main': -1})), isWireError);
      expect(() => peer(header({'main': maxSeq})), isWireError);
      expect(() => peer(header({'main': 'x'})), isWireError);
    });

    test('is JSON of a size a record can hold', () {
      expect(() => peer(utf8.encode('not json')), isWireError);
      expect(() => peer(utf8.encode('[1,2,3]')), isWireError);
      expect(() => peer(utf8.encode('7')), isWireError);
      expect(() => peer(utf8.encode('null')), isWireError);
      expect(() => peer([0xff, 0xfe, 0x00]), isWireError);
      expect(() => peer(const []), isWireError);
      expect(
        () => peer(header({'junk': 'x' * (maxWireBytes + 1)})),
        isWireError,
      );
      // Nesting that would exhaust the stack of a careless reader
      expect(
        () => peer(utf8.encode('${'[' * 30000}${']' * 30000}')),
        isWireError,
      );
    });

    test('a record without room for messages has none', () {
      expect(() => peer(header(), per: 0), isWireError);
      expect(() => peer(header(), per: -1), isWireError);
    });
  });

  group('what is still to fetch', () {
    test('is the ring when nothing more is said', () {
      final got = Got();
      final box = Outbox(next: 6);
      expect(got.skipLost(box, 31), 0);
      expect(got.missing(box, 31), [1, 2, 3, 4, 5]);
    });

    test('is found without counting up to the number in the header', () {
      // An honest ring of 31 whose writer claims 2^40 messages: all but the
      // last 31 are lost, and that is a subtraction
      final got = Got();
      final box = Outbox(next: maxSeq);
      final watch = Stopwatch()..start();
      expect(got.skipLost(box, 31), maxSeq - 1 - 31);
      final wanted = got.missing(box, 31);
      expect(watch.elapsedMilliseconds, lessThan(1000));
      expect(wanted.length, 31);
      expect(wanted.first, maxSeq - 31);
      expect(wanted.last, maxSeq - 1);
      expect(got.seenFloor, maxSeq - 32);
      expect(got.seenExtra, isEmpty);
    });

    test('is never more than the records can hold', () {
      final got = Got();
      final box = Outbox(
        next: maxSeq,
        main: 5,
        pages: {
          for (var i = 0; i < maxPagesListed; i++) 1000000 + 7 * i: rk(i),
        },
      );
      got.skipLost(box, 511);
      expect(
        got.missing(box, 511).length,
        lessThanOrEqualTo((maxPagesListed + 1) * 511),
      );
    });

    test('follows pages and the page of the ring', () {
      final got = Got()..seenFloor = 3;
      // Pages of 10: page 0 is in an extra record, page 2 in the ring;
      // page 1 (11..20) is nowhere
      final box = Outbox(next: 26, main: 2, pages: {0: rk(1)});
      expect(box.held(10), [(1, 10), (21, 25)]);
      expect(got.skipLost(box, 10), 0);
      expect(got.missing(box, 10), [4, 5, 6, 7, 8, 9, 10, 21, 22, 23, 24, 25]);
      expect(box.pageOf(4, 10), rk(1));
      expect(box.pageOf(21, 10), isNull);
      // Once page 0 is in, the gap is passed over
      for (var s = 4; s <= 10; s++) {
        got.markSeen(s);
      }
      expect(got.skipLost(box, 10), 10);
      expect(got.seenFloor, 20);
      expect(got.missing(box, 10), [21, 22, 23, 24, 25]);
    });

    test('does not pass over what can still be fetched', () {
      final got = Got()..seenFloor = 2;
      final box = Outbox(next: 100);
      // The ring of 10 holds 90..99; 3..89 are gone
      expect(got.skipLost(box, 10), 87);
      expect(got.seenFloor, 89);
      got
        ..markSeen(91)
        ..markSeen(95);
      expect(got.skipLost(box, 10), 0);
      expect(got.seenFloor, 89);
      expect(got.missing(box, 10), [90, 92, 93, 94, 96, 97, 98, 99]);
    });

    test('does not count as lost what arrived another way', () {
      final got = Got()
        ..seenFloor = 2
        ..seenExtra.addAll([5, 6, 95]);
      final box = Outbox(next: 100);
      expect(got.skipLost(box, 10), 85);
      expect(got.seenFloor, 89);
      expect(got.seenExtra, {95});
    });

    test('adjacent pages are one range', () {
      final box = Outbox(next: 31, main: 2, pages: {0: rk(1), 1: rk(2)});
      expect(box.held(10), [(1, 30)]);
    });

    test('a message number beyond any is not noted', () {
      final got = Got()..markSeen(maxSeq + 1);
      expect(got.seenExtra, isEmpty);
      got.markSeen(1);
      expect(got.seenFloor, 1);
      got
        ..markSeen(3)
        ..markSeen(2);
      expect(got.seenFloor, 3);
      expect(got.seenExtra, isEmpty);
      got.raiseSeen(10);
      expect(got.seen(10), isTrue);
      expect(got.seen(11), isFalse);
    });
  });

  group('a group member header', () {
    final hash = 'ab' * 32;

    test('as an honest member writes it', () {
      final h = member({
        'next': 5,
        'first': 3,
        'acks': {_me: 7, 'fedcba9876543210': 99},
        'got': {_me: 1000},
        'e': 2000,
        'o': 'fedcba9876543210',
        'k': [2, hash],
        'x': {'n': base64.encode(List.filled(24, 0)), 'c': 'AQID'},
      });
      expect((h.next, h.first, h.count, h.epoch), (5, 3, 5, 2000));
      expect((h.ack, h.got), (7, 1000));
      expect((h.left, h.over), (false, false));
      expect(h.gone, isEmpty);
      expect((h.boxes!.count, h.boxes!.hash), (2, hash));
      expect(h.sealed, [1, 2, 3]);
      final last = member({
        'next': 5,
        'over': true,
        'gone': [_me],
      });
      expect(last.over, isTrue);
      expect(last.gone, {_me});
      expect((last.epoch, last.offer, last.boxes), (0, null, null));
    });

    test('with anything else in it is refused', () {
      for (final bad in <Map<String, Object?>>[
        {},
        {'next': 0},
        {'v': 3},
        {'c': 0},
        {'c': null},
        {'first': 6},
        {'first': 0},
        {
          'acks': {_me: 11},
        },
        {
          'acks': {_me: -1},
        },
        {'acks': 'x'},
        {
          'got': {_me: 'x'},
        },
        {'e': -1},
        {'o': 'x'},
        {'o': 7},
        {'k': 'x'},
        {
          'k': [0, hash],
        },
        {
          'k': [groupBoxSlots + 1, hash],
        },
        {
          'k': [1, 'short'],
        },
        {'gone': 'x'},
        {'x': 'sealed'},
        {
          'x': {'n': 'AAAA', 'c': 'AAAA'},
        },
        {
          'pages': {'0': 'x'},
        },
        {
          'pages': {'3': rk(4)},
        },
      ]) {
        final json = bad.isEmpty ? bad : {'next': 5, ...bad};
        expect(() => member(json), isWireError, reason: '$bad');
      }
      GroupHeader raw(Object? j) => GroupHeader.parse(
        bytes(j),
        per: 114,
        sent: 1,
        me: _me,
        ours: (_) => false,
      );
      expect(() => raw({'b': '{', 's': 'AAAA'}), isWireError);
      expect(() => raw({'b': 7}), isWireError);
      expect(() => raw([1]), isWireError);
    });

    test('is signed for its record, with its text as it was written', () {
      // The Linux client has this same case
      expect(
        GroupHeader.signedText('gid', 'VLD0:HHHH:EEEE', '{"v":4}'),
        'kast-g3|head|gid|VLD0:HHHH|{"v":4}',
      );
    });
  });

  group('what a member publishes beside the header', () {
    test('where they go on, and what their list is', () {
      GroupPrivate read(Object? j) => GroupPrivate.decode(bytes(j));
      final p = read({
        'to': rk(3),
        'l': [1, 'ab' * 32],
        'd': 'cd' * 16,
      });
      expect((p.to, p.list!.count, p.digest), (rk(3), 1, 'cd' * 16));
      for (final bad in [
        {'to': 'x'},
        {
          'l': [groupListSlots + 1, 'ab' * 32],
        },
        {'d': 7},
        'x',
      ]) {
        expect(() => read(bad), isWireError, reason: '$bad');
      }
    });

    test('a list names records', () {
      final (said, heads) = groupListOf(
        bytes({
          'say': [1, 'x'],
          'at': {_me: rk(3), 'other': 'ignored'},
        }),
      );
      expect(said, hasLength(2));
      expect(heads, {_me: rk(3)});
      for (final bad in [
        {'say': <Object>[]},
        {'say': 'x', 'at': <String, Object>{}},
        {
          'say': <Object>[],
          'at': {_me: 'x'},
        },
        {
          'say': <Object>[],
          'at': {for (var i = 0; i <= maxMembers; i++) '$i': rk(i)},
        },
      ]) {
        expect(() => groupListOf(bytes(bad)), isWireError);
      }
    });

    test('boxes are boxes, and an offer is an offer', () {
      final nonce = base64.encode(List.filled(24, 0));
      final public = 'VLD0:${'k' * 42}A';
      Map<String, Object?> with_(List<Object?> box, {Object? carried}) => {
        _me: [
          {
            'o': _me,
            'l': _me,
            'c': ?carried,
            'b': [box],
          },
        ],
      };
      final good = [0, 1000, public, nonce, 'AQID'];
      final read = groupBoxesFor(_me, bytes(with_(good)));
      expect(read.single.boxes.single.body, [1, 2, 3]);
      expect(groupBoxesFor('fedcba9876543210', bytes(with_(good))), isEmpty);
      for (final bad in [
        with_([0, 1000]),
        with_([-1, 1000, public, nonce, 'AQID']),
        with_([0, 1000, 'x', nonce, 'AQID']),
        with_([0, 1000, public, 'AAAA', 'AQID']),
        with_(good, carried: 'AAAA'),
        {_me: 'x'},
        {
          _me: List.filled(100, {'o': _me, 'l': _me, 'b': <Object>[]}),
        },
      ]) {
        expect(() => groupBoxesFor(_me, bytes(bad)), isWireError);
      }
      expect(() => groupOfferOf(bytes({'k': public, 'm': 'x'})), isWireError);
      expect(
        groupOfferOf(
          bytes({'k': public, 'm': base64.encode(List.filled(1184, 1))}),
        ).public,
        public,
      );
    });

    test('a message says its epoch', () {
      final nonce = base64.encode(List.filled(24, 0));
      final good = {'gk': 3, 'e': 1000, 'n': nonce, 'c': 'AQID'};
      expect(GroupMessage.decode(bytes(good)).epoch, 1000);
      for (final bad in [
        {...good, 'gk': 2},
        {...good, 'e': 0},
        {...good, 'n': 'AAAA'},
        {'e': 1},
      ]) {
        expect(() => GroupMessage.decode(bytes(bad)), isWireError);
      }
    });
  });

  group('a message', () {
    WireMessage parse(Map<String, Object?> change, {int now = 5000}) =>
        WireMessage.parse(jsonDecode(jsonEncode(message(change))), now: now);

    test('as an honest peer writes it', () {
      final m = parse({});
      expect(m.seq, 3);
      expect(m.ts, 1000);
      expect(m.text, 'hello');
      expect(m.unusable, isNull);
      expect(m.reacts, isFalse);
    });

    test('has a number that a message can have', () {
      expect(() => parse({'seq': 0}), isWireError);
      expect(() => parse({'seq': -3}), isWireError);
      expect(() => parse({'seq': maxSeq + 1}), isWireError);
      expect(() => parse({'seq': 9223372036854775807}), isWireError);
      expect(() => parse({'seq': '3'}), isWireError);
      expect(() => parse({'seq': null}), isWireError);
    });

    test('is not from the future', () {
      expect(parse({'ts': 4611686018427387904}).ts, 5000);
      expect(parse({'ts': -1}).ts, 5000);
      // A clock a few minutes ahead is a clock
      expect(parse({'ts': 5000 + 60000}).ts, 5000 + 60000);
      expect(() => parse({'ts': 'now'}), isWireError);
      expect(() => parse({'ts': null}), isWireError);
    });

    test('has a text of a size a record can hold', () {
      expect(() => parse({'text': 7}), isWireError);
      expect(() => parse({'text': null}), isWireError);
      expect(() => parse({'text': 'x' * (maxTextUnits + 1)}), isWireError);
    });

    test('that asks for nonsense is unusable, not an error', () {
      expect(parse({'d': 0}).unusable, isNotNull);
      expect(parse({'d': 'all'}).unusable, isNotNull);
      expect(parse({'d': 4611686018427387904}).unusable, isNotNull);
      expect(parse({'d': 2}).delete, 2);
      expect(parse({'g': 'x'}).unusable, isNotNull);
      expect(parse({'r': 5}).unusable, isNotNull);
      expect(parse({'p': 'me'}).unusable, isNotNull);
    });

    test('carries an attachment that is one, or is refused', () {
      expect(parse({'m': media()}).media!['t'], 'img');
      expect(() => parse({'m': 'x'}), isWireError);
      expect(
        () => parse({
          'm': media({'k': null}),
        }),
        isWireError,
      );
    });

    test('carries a second layer of the right shape', () {
      final m = parse({
        'x': {'t': 'psk', 'n': 'AAAA', 'd': 'AAAA'},
      });
      expect(m.extra!.kind, 'psk');
      expect(() => parse({'x': 'x'}), isWireError);
      expect(
        () => parse({
          'x': {'t': 'psk', 'd': 5},
        }),
        isWireError,
      );
      expect(
        () => parse({
          'x': {'t': 5, 'd': 'AAAA'},
        }),
        isWireError,
      );
    });

    test('is not an object, or nothing', () {
      expect(() => WireMessage.parse(null, now: 1), isWireError);
      expect(() => WireMessage.parse('x', now: 1), isWireError);
      expect(() => WireMessage.parse([1], now: 1), isWireError);
    });
  });

  group('a group control message', () {
    final key = 'VLD0:${'k' * 42}A';
    final by = 'VLD0:${'b' * 42}A';
    Map<String, Object?> invite([Map<String, Object?> change = const {}]) => {
      't': 'invite',
      'gid': 'abcdef0123456789',
      'name': 'Hiking',
      'creator': key,
      'by': by,
      'head': rk(4),
      'slots': 128,
      ...change,
    };

    test('an invitation as it is sent', () {
      final i = GroupCtl.parse(invite()) as GroupInvitation;
      expect(i.gid, 'abcdef0123456789');
      expect(i.title, 'Hiking');
      expect((i.creator, i.by, i.head), (key, by, rk(4)));
      expect(i.slots, 128);
    });

    test('slots are a count of subkeys a record can have', () {
      // Fewer leave no room for keys and messages
      for (final n in [
        0,
        1,
        minGroupSlots - 1,
        -1,
        1025,
        4611686018427387904,
        '128',
        1.5,
      ]) {
        expect(() => GroupCtl.parse(invite({'slots': n})), isWireError);
      }
      expect(
        (GroupCtl.parse(
          invite({'slots': minGroupSlots}),
        ) as GroupInvitation).slots,
        minGroupSlots,
      );
      expect(
        (GroupCtl.parse(invite({'slots': 1024})) as GroupInvitation).slots,
        1024,
      );
      // From a version that did not send the count
      expect(
        (GroupCtl.parse(invite({'slots': null})) as GroupInvitation).slots,
        128,
      );
    });

    test('the name is one clean line, and never missing', () {
      GroupInvitation named(Object? name) =>
          GroupCtl.parse(invite({'name': name})) as GroupInvitation;
      expect(named('Hi\nking\r\n\u0007').title, 'Hi king');
      expect(named('safe\u202Eevil').title, 'safeevil');
      expect(named('x' * 500).title.length, maxNameLength);
      expect(named('').title, 'Group');
      expect(named(' \n\t ').title, 'Group');
      expect(() => named(5), isWireError);
      expect(() => named(null), isWireError);
      expect(() => named('x' * 5000), isWireError);
    });

    test('records and keys are records and keys', () {
      for (final field in ['creator', 'by', 'head']) {
        for (final bad in ['x', null, 7]) {
          expect(() => GroupCtl.parse(invite({field: bad})), isWireError);
        }
      }
      expect(() => GroupCtl.parse(invite({'gid': 'a b'})), isWireError);
      expect(() => GroupCtl.parse(invite({'gid': 'x' * 65})), isWireError);
      expect(() => GroupCtl.parse(invite({'gid': null})), isWireError);
    });

    test('a reply names a record and a key', () {
      final good = {'t': 'join', 'gid': 'g1', 'head': rk(5), 'i': key};
      final j = GroupCtl.parse(good) as GroupJoin;
      expect((j.head, j.public), (rk(5), key));
      for (final bad in [
        {...good, 'head': 'x'},
        {...good, 'i': 'x'},
        {'t': 'join', 'gid': 'g1', 'head': rk(5)},
      ]) {
        expect(() => GroupCtl.parse(bad), isWireError);
      }
    });

    test('a kind from a later version is known as that', () {
      expect(GroupCtl.parse({'t': 'dance', 'gid': 'g1'}), isA<GroupOther>());
      expect(GroupCtl.parse({'gid': 'g1'}), isA<GroupOther>());
    });
  });

  group('a relay message', () {
    test('as it is sent', () {
      final r = RelayCtl.parse({
        't': 'offer',
        'u': 'https://relay.example',
        's': 'ab' * 32,
        'h': 1,
      });
      expect(r.type, 'offer');
      expect(r.url, 'https://relay.example');
      expect(r.secret, 'ab' * 32);
      expect(r.home, isTrue);
      expect(RelayCtl.parse({'t': 'off'}).url, isNull);
    });

    test('with nonsense in it', () {
      expect(() => RelayCtl.parse({'t': 5}), isWireError);
      expect(() => RelayCtl.parse(<String, Object?>{}), isWireError);
      expect(() => RelayCtl.parse({'t': 'offer', 'u': 5}), isWireError);
      expect(() => RelayCtl.parse({'t': 'offer', 'u': 'x' * 301}), isWireError);
      expect(() => RelayCtl.parse({'t': 'offer', 's': 'zz' * 32}), isWireError);
      expect(() => RelayCtl.parse({'t': 'offer', 's': 'ab'}), isWireError);
      expect(RelayCtl.parse({'t': 'offer', 'h': 'yes'}).home, isFalse);
    });
  });

  group('a profile', () {
    Map<String, Object?> avatar([Map<String, Object?> change = const {}]) =>
        media({'u': 'veilid:${rk(1)}', 'c': 3, 's': 90000, ...change});

    test('as it is sent', () {
      final p = ProfileCard.parse({'n': ' Maya ', 'm': avatar()});
      expect(p.name, 'Maya');
      expect(p.media!['c'], 3);
      expect(ProfileCard.parse(<String, Object?>{}).name, '');
      expect(ProfileCard.parse(<String, Object?>{}).media, isNull);
    });

    test('has a name that fits a line', () {
      expect(ProfileCard.parse({'n': 'x' * 900}).name.length, maxNameLength);
      expect(ProfileCard.parse({'n': 'A\nB'}).name, 'A B');
      expect(() => ProfileCard.parse({'n': 5}), isWireError);
      expect(() => ProfileCard.parse({'n': 'x' * 2000}), isWireError);
    });

    test('has a picture that is small, and in the DHT', () {
      Object? of(Map<String, Object?> change) =>
          ProfileCard.parse({'m': avatar(change)});
      expect(() => of({'s': maxAvatarBytes + 1}), isWireError);
      expect(() => of({'s': -1}), isWireError);
      expect(() => of({'c': 11, 'u': 'veilid:${rk(1)}'}), isWireError);
      expect(() => of({'c': 0}), isWireError);
      expect(() => of({'c': null}), isWireError);
      expect(() => of({'t': 'file'}), isWireError);
      expect(() => of({'u': 'relay:${'ab' * 16}'}), isWireError);
      expect(() => of({'u': 'https://example.org/a.png'}), isWireError);
      // More records than the values stated need
      expect(() => of({'u': 'veilid:${rk(1)},${rk(2)}'}), isWireError);
    });
  });

  group('an attachment', () {
    test('keeps only what is known', () {
      final m = cleanMedia(
        media({'w': 800, 'h': 600, 'evil': 'x' * 1000, 'file': '/etc/passwd'}),
      );
      expect(m.keys.toSet(), {'t', 'u', 'k', 'n', 's', 'w', 'h'});
      expect(m['w'], 800);
    });

    test('is a picture or a file', () {
      expect(cleanMedia(media({'t': 'video'}))['t'], 'file');
      expect(() => cleanMedia(media({'t': 5})), isWireError);
      expect(() => cleanMedia(media({'t': null})), isWireError);
    });

    test('has a key, a nonce and a size', () {
      expect(() => cleanMedia(media({'k': 'AAAA'})), isWireError);
      expect(() => cleanMedia(media({'k': 5})), isWireError);
      expect(() => cleanMedia(media({'n': 'AAAA'})), isWireError);
      expect(() => cleanMedia(media({'n': '!!'})), isWireError);
      expect(() => cleanMedia(media({'s': maxMediaBytes + 1})), isWireError);
      expect(() => cleanMedia(media({'s': -1})), isWireError);
      expect(() => cleanMedia(media({'s': '10'})), isWireError);
      expect(cleanMedia(media({'s': null}))['s'], 0);
    });

    test('is somewhere that is known', () {
      expect(() => cleanMedia(media({'u': 'relay:nothex'})), isWireError);
      expect(() => cleanMedia(media({'u': 'relay:../../x'})), isWireError);
      expect(() => cleanMedia(media({'u': 'file:///etc/passwd'})), isWireError);
      expect(
        () => cleanMedia(media({'u': 'ftp://example.org/x'})),
        isWireError,
      );
      expect(() => cleanMedia(media({'u': ''})), isWireError);
      expect(() => cleanMedia(media({'u': 5})), isWireError);
      expect(() => cleanMedia(media({'u': 'x' * 5000})), isWireError);
      // From before relays: known, and kept so that it can be named
      expect(
        cleanMedia(media({'u': 'https://example.org/abc'}))['u'],
        'https://example.org/abc',
      );
    });

    test('in the DHT names as many records as it has values', () {
      Map<String, dynamic> dht(String keys, Object? count) =>
          cleanMedia(media({'u': 'veilid:$keys', 'c': count}));
      expect(dht(rk(1), 32)['c'], 32);
      expect(dht('${rk(1)},${rk(2)}', 33)['c'], 33);
      expect(() => dht(rk(1), 33), isWireError);
      expect(() => dht('${rk(1)},${rk(1)}', 40), isWireError);
      expect(() => dht('${rk(1)},nonsense', 40), isWireError);
      expect(() => dht(rk(1), 0), isWireError);
      expect(() => dht(rk(1), -4), isWireError);
      expect(() => dht(rk(1), 4611686018427387904), isWireError);
      expect(() => dht(rk(1), null), isWireError);
      expect(() => dht('', 1), isWireError);
    });

    test('states a size in pixels that can be one, or none', () {
      expect(cleanMedia(media({'w': 0, 'h': 10})).containsKey('w'), isFalse);
      expect(cleanMedia(media({'w': -5, 'h': 10})).containsKey('h'), isFalse);
      expect(cleanMedia(media({'w': 'x', 'h': 10})).containsKey('w'), isFalse);
      expect(
        cleanMedia(media({'w': 4611686018427387904, 'h': 1})).containsKey('w'),
        isFalse,
      );
    });

    test('a file has a name without a path, a picture has none', () {
      final f = cleanMedia(
        media({'t': 'file', 'f': '../../etc/passwd', 'v': 3000}),
      );
      expect(f['f'], 'passwd');
      expect(f['v'], 3000);
      expect(cleanMedia(media({'f': 'x.png'})).containsKey('f'), isFalse);
      expect(
        cleanMedia(media({'t': 'file', 'f': 5, 'v': -1})).keys,
        isNot(contains('v')),
      );
      expect(cleanFileName(r'C:\Users\x\report.pdf'), 'report.pdf');
      expect(cleanFileName('..'), 'file');
      expect(cleanFileName(''), 'file');
      expect(cleanFileName('a\u0000b.txt'), 'ab.txt');
      expect(
        cleanFileName('x' * 5000).length,
        lessThanOrEqualTo(maxFileNameLength),
      );
    });
  });

  group('an invite code', () {
    String code(Map<String, Object?> j) =>
        base64Url.encode(utf8.encode(jsonEncode(j))).replaceAll('=', '');
    Map<String, Object?> invite([Map<String, Object?> change = const {}]) => {
      'v': 3,
      'id': 'c0ffee',
      'k': rk(1, secret: true),
      'hw': 'VLD0:${'p' * 42}A:${'s' * 43}',
      'n': 64,
      's': base64.encode(List.filled(32, 7)),
      'i': 'VLD0:${'p' * 42}A',
      ...change,
    };

    test('as it is made', () {
      final i = InviteCode.parse('  ${code(invite())}\n');
      expect(i.id, 'c0ffee');
      expect(i.record, rk(1, secret: true));
      expect(i.slots, 64);
    });

    test('with a count that leaves no room, or too much', () {
      for (final n in [0, 1, -1, 513, 4611686018427387904, '64', 2.5]) {
        expect(() => InviteCode.parse(code(invite({'n': n}))), isWireError);
      }
      expect(InviteCode.parse(code(invite({'n': 2}))).slots, 2);
      expect(InviteCode.parse(code(invite({'n': 512}))).slots, 512);
    });

    test('with keys that are not keys', () {
      expect(() => InviteCode.parse(code(invite({'k': 'x'}))), isWireError);
      expect(() => InviteCode.parse(code(invite({'k': null}))), isWireError);
      expect(
        () => InviteCode.parse(code(invite({'hw': 'VLD0:${'p' * 42}A'}))),
        isWireError,
      );
      expect(() => InviteCode.parse(code(invite({'hw': 5}))), isWireError);
      expect(() => InviteCode.parse(code(invite({'id': ''}))), isWireError);
      expect(() => InviteCode.parse(code(invite({'id': 'a/b'}))), isWireError);
      expect(() => InviteCode.parse(code(invite({'id': 7}))), isWireError);
    });

    test('that is something else', () {
      expect(() => InviteCode.parse(''), isWireError);
      expect(() => InviteCode.parse('hello there'), isWireError);
      expect(() => InviteCode.parse('!!!!'), isWireError);
      expect(() => InviteCode.parse('x' * 5000), isWireError);
      expect(
        () => InviteCode.parse(base64Url.encode(utf8.encode('[1,2]'))),
        isWireError,
      );
      expect(
        () => InviteCode.parse(base64Url.encode([0xff, 0xfe])),
        isWireError,
      );
    });
  });

  group('an envelope', () {
    final good = {
      'e': 1766700000000,
      'k': 'VLD0:${'k' * 42}A',
      'f': 3,
      'q': 7,
      'n': base64.encode(List.filled(24, 0)),
      's': base64.encode(List.filled(64, 0)),
      'b': base64.encode([1, 2, 3]),
    };

    test('is its place, a nonce, a signature and a body', () {
      final e = Envelope.decode(bytes(good));
      final m = e.message;
      expect((m.epoch, m.first, m.seq), (1766700000000, 3, 7));
      expect(m.nonce.length, 24);
      expect(e.signature.length, 64);
      expect(m.body, [1, 2, 3]);
      expect(e.toJson(), good);
      final longest = Envelope.parse({
        ...good,
        'f': maxSeq,
        'q': maxSeq,
        'b': '',
      });
      expect(
        jsonEncode(longest.toJson()).length,
        lessThanOrEqualTo(envelopeBytes),
      );
      for (final change in <Map<String, Object?>>[
        {'e': 0},
        {'e': null},
        {'k': 'somebody'},
        {'k': null},
        {'f': 0},
        {'f': 8},
        {'q': 0},
        {'q': maxSeq + 1},
        {'q': '7'},
      ]) {
        expect(
          () => Envelope.parse({...good, ...change}),
          isWireError,
          reason: '$change',
        );
      }
      expect(() => Envelope.parse({...good, 'n': 'AAAA'}), isWireError);
      expect(() => Envelope.parse({...good, 's': 'AAAA'}), isWireError);
      expect(() => Envelope.parse({...good, 'b': 5}), isWireError);
      expect(() => Envelope.parse({...good, 'b': '%%%'}), isWireError);
      expect(() => Envelope.parse('x'), isWireError);
      expect(() => Envelope.decode(utf8.encode('{}')), isWireError);
    });

    test('arrives over a route for a conversation, or only asks', () {
      final d = Direct.decode(bytes({'c': 'c0ffee', 'e': good}));
      expect(d.conversation, 'c0ffee');
      expect(d.envelope, isNotNull);
      expect(Direct.decode(bytes({'c': 'c0ffee', 'ping': 1})).envelope, isNull);
      expect(() => Direct.decode(bytes({'c': 5, 'e': good})), isWireError);
      expect(() => Direct.decode(bytes({'e': good})), isWireError);
      expect(() => Direct.decode(bytes({'c': 'c0ffee'})), isWireError);
      expect(() => Direct.decode(bytes({'c': 'c0ffee', 'e': 5})), isWireError);
      expect(() => Direct.decode(bytes([1])), isWireError);
    });
  });

  group('a reference to a message', () {
    test('is a number and a writer', () {
      expect(WireRef.of({'s': 4, 'a': 1})!.author, 1);
      expect(WireRef.of({'s': 4, 'a': '0123456789abcdef'})!.seq, 4);
      expect(WireRef.of({'s': 0, 'a': 1}), isNull);
      expect(WireRef.of({'s': 4611686018427387904, 'a': 1}), isNull);
      expect(WireRef.of({'s': '4', 'a': 1}), isNull);
      expect(WireRef.of({'s': 4}), isNull);
      expect(WireRef.of({'s': 4, 'a': 1.5}), isNull);
      expect(WireRef.of({'s': 4, 'a': 'x' * 65}), isNull);
      expect(WireRef.of('x'), isNull);
      expect(WireRef.of(null), isNull);
    });

    test('a reaction adds what is said', () {
      expect(Reaction.of({'s': 4, 'a': 1, 'e': '👍'})!.emoji, '👍');
      expect(Reaction.of({'s': 4, 'a': 1, 'e': ''})!.emoji, '');
      expect(Reaction.of({'s': 4, 'a': 1}), isNull);
      expect(Reaction.of({'s': 4, 'a': 1, 'e': 7}), isNull);
      expect(Reaction.of({'a': 1, 'e': '👍'}), isNull);
      expect(Reaction.of(7), isNull);
    });
  });

  group('the protected part of a message', () {
    test('is read like a message', () {
      final i = ExtraInner.parse(
        jsonEncode({'c': 'c0ffee', 'seq': 3, 'text': 'hi', 'm': media()}),
      );
      expect(i.conversation, 'c0ffee');
      expect(i.seq, 3);
      expect(i.text, 'hi');
      expect(i.media!['t'], 'img');
      expect(() => ExtraInner.parse('not json'), isWireError);
      expect(() => ExtraInner.parse('[]'), isWireError);
      expect(
        () => ExtraInner.parse(jsonEncode({'c': 'x', 'seq': 0, 'text': ''})),
        isWireError,
      );
      expect(
        () => ExtraInner.parse(jsonEncode({'c': 5, 'seq': 1, 'text': ''})),
        isWireError,
      );
      expect(
        () => ExtraInner.parse(jsonEncode({'c': 'x', 'seq': 1, 'text': 5})),
        isWireError,
      );
      expect(
        () => ExtraInner.parse(
          jsonEncode({'c': 'x', 'seq': 1, 'text': '', 'm': 'x'}),
        ),
        isWireError,
      );
      expect(() => ExtraInner.parse('"${'x' * 70000}"'), isWireError);
    });
  });

  group('keys and names', () {
    test('a record key is one, with or without its secret', () {
      expect(isRecordKey(rk(1)), isTrue);
      expect(isRecordKey(rk(1, secret: true)), isTrue);
      expect(isRecordKey('VLD1:${'A' * 43}'), isFalse);
      expect(isRecordKey('VLD0:${'A' * 42}'), isFalse);
      expect(isRecordKey('VLD0:${'A' * 42}+'), isFalse);
      // A last character that Veilid's own reading of the key refuses
      expect(isRecordKey('VLD0:${'A' * 42}B'), isFalse);
      expect(isRecordKey('VLD0:${'A' * 43}:${'A' * 42}7'), isFalse);
      expect(isPublicKey('VLD0:${'A' * 42}_'), isFalse);
      expect(isRecordKey('${rk(1)}:${'A' * 43}:${'A' * 43}'), isFalse);
      expect(isRecordKey(' ${rk(1)}'), isFalse);
      expect(isRecordKey(''), isFalse);
      expect(isRecordKey('x' * 1000000), isFalse);
      expect(sameRecord(rk(1), rk(1, secret: true)), isTrue);
      expect(sameRecord(rk(1), rk(2)), isFalse);
      expect(isPublicKey(identity), isTrue);
      expect(isPublicKey(rk(1, secret: true)), isFalse);
      expect(isKeyPair(rk(1, secret: true)), isTrue);
      expect(isKeyPair(rk(1)), isFalse);
    });

    test('a name is one line of what can be seen', () {
      expect(cleanName('  Maya  '), 'Maya');
      expect(cleanName('a\u00a0\u00a0b'), 'a b');
      expect(cleanName('a\r\nb\tc'), 'a b c');
      expect(cleanName('\u202eevil\u202c'), 'evil');
      expect(cleanName('a\u200bb\ufeffc'), 'abc');
      expect(cleanName('\u0000\u0007'), '');
      expect(cleanName('x' * 10000).length, maxNameLength);
      // Never half of a character
      final faces = cleanName('😀' * 200);
      expect(faces.runes.length, maxNameLength);
      expect(faces.runes.every((r) => r == 0x1F600), isTrue);
      // A family stays a family
      expect(cleanName('👨\u200d👩\u200d👧'), '👨\u200d👩\u200d👧');
    });

    test('names that look the same compare the same', () {
      expect(nameKey('You'), nameKey(' y o u '));
      expect(nameKey('You'), nameKey('Y\u200bou'));
      expect(nameKey('You'), nameKey('YOU\u200d'));
      expect(nameKey('You'), isNot(nameKey('Yuo')));
    });
  });
}

// ------------------------------------------------------- signed headers

/// A header as it is published, with [more] fields
List<int> _signedHeader(Map<String, dynamic> more) => utf8.encode(
  jsonEncode({
    'v': 4,
    'next': 42,
    'route': 'cnQ=',
    'id': 'VLD0:${'A' * 43}',
    'ack': 17,
    'main': 0,
    ...more,
  }),
);

void signedHeaderTests() {
  group('what is asked for inside the extra layer', () {
    ExtraInner inner(Map<String, Object?> more) => ExtraInner.parse(
      jsonEncode({'c': 'abc', 'seq': 7, 'text': '', ...more}),
    );

    test('is nothing in a message that is words', () {
      final i = inner({'text': 'hello'});
      expect(i.control, isEmpty);
      expect(i.controlMessage(ts: 5, now: 10), isNull);
    });

    test('is read like the same asked for outside it', () {
      final i = inner({'d': 3});
      expect(i.control, {'d': 3});
      final m = i.controlMessage(ts: 5, now: 10)!;
      expect(m.seq, 7);
      expect(m.ts, 5);
      expect(m.delete, 3);
      expect(m.extra, isNull);
      // The same message, written outside the layer
      final outside = WireMessage.parse({
        'seq': 7,
        'ts': 5,
        'text': '',
        'd': 3,
      }, now: 10);
      expect(outside.delete, m.delete);
    });

    test('is not a group invitation, nor a layer inside the layer', () {
      final i = inner({
        'g': {'t': 'invite'},
        'x': {'t': 'psk', 'n': 'AAAA', 'd': 'AAAA'},
      });
      expect(i.control, isEmpty);
    });

    test('that makes no sense is refused or marked, as outside', () {
      final i = inner({'d': 'three'});
      Object? outcome;
      try {
        outcome = i.controlMessage(ts: 5, now: 10)!.unusable;
      } on WireError catch (e) {
        outcome = e;
      }
      expect(outcome, isNotNull);
    });
  });

  test('the text signed where each side has a record of its own', () {
    // The Linux client has these same cases
    expect(
      headerSignedText(
        conversation: 'x',
        side: 0,
        count: 5,
        next: 1,
        ack: 0,
        main: null,
        pages: const {},
        route: null,
        id: 'VLD0:IIII',
        own: true,
      ),
      'kast-h4|x|0|5|1|0||||VLD0:IIII||0||',
    );
    expect(
      headerSignedText(
        conversation: 'AbCdEf0123456789',
        side: 1,
        count: 1766700000000,
        next: 42,
        ack: 17,
        main: 2,
        pages: {10: 'VLD0:QQQQ:FFFF', 3: 'VLD0:PPPP:EEEE'},
        route: 'cnQ=',
        id: 'VLD0:IIII',
        own: true,
        pinned: 'VLD0:JJJJ',
        epoch: 7,
        offer: const KeyOffer('VLD0:KKKK', 'bQ=='),
        answer: const KeyAnswer(
          epoch: 8,
          offer: 'VLD0:OOOO',
          once: 'VLD0:EEEE',
          first: 'VLD0:RRRR',
          carried: 'Yw==',
        ),
      ),
      'kast-h4|AbCdEf0123456789|1|1766700000000|42|17|2|'
      '3=VLD0:PPPP:EEEE,10=VLD0:QQQQ:FFFF|cnQ=|VLD0:IIII|VLD0:JJJJ|7|VLD0:KKKK,bQ==|'
      '8,VLD0:OOOO,VLD0:EEEE,VLD0:RRRR,Yw==',
    );
    // Whom a header names is not signed where it is not read
    expect(
      headerSignedText(
        conversation: 'x',
        side: 0,
        count: 5,
        next: 1,
        ack: 0,
        main: null,
        pages: const {},
        route: null,
        id: 'VLD0:IIII',
        pinned: 'VLD0:JJJJ',
      ),
      'kast-h2|x|0|5|1|0||||VLD0:IIII',
    );
  });

  test('an announcement is signed and keyed over one text', () {
    expect(
      helloText('AbCdEf0123456789', 'VLD0:IIII', 'VLD0:RRRR:EEEE'),
      'kast-hello1|AbCdEf0123456789|VLD0:IIII|VLD0:RRRR:EEEE',
    );
    expect(helloKeyed([1, 2, 3], 'ab'), [1, 2, 3, 0x61, 0x62]);
  });

  group('an invite code with a secret', () {
    final pub = 'VLD0:${'p' * 42}A';
    final pair = 'VLD0:${'p' * 42}A:${'s' * 43}';
    String code(Map<String, Object?> j) =>
        base64Url.encode(utf8.encode(jsonEncode(j))).replaceAll('=', '');
    Map<String, Object?> invite([Map<String, Object?> change = const {}]) => {
      'v': 3,
      'id': 'c0ffee',
      'k': rk(1, secret: true),
      'hw': pair,
      'n': 64,
      's': base64.encode(List.filled(32, 7)),
      'i': pub,
      ...change,
    };

    test('as it is made', () {
      final made = InviteCode.encode(
        id: 'c0ffee',
        record: rk(1, secret: true),
        writer: pair,
        slots: 64,
        secret: List.filled(32, 7),
        identity: pub,
      );
      expect(made, code(invite()));
      final i = InviteCode.parse(made);
      expect(i.writer, pair);
      expect(i.secret, List.filled(32, 7));
      expect(i.identity, pub);
      expect(i.slots, 64);
    });

    test('has no key where an app from before would look for one', () {
      final j = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(code(invite())))),
      );
      expect((j as Map).containsKey('w'), isFalse);
    });

    test('of another version is not taken, and says which way', () {
      expect(
        () => InviteCode.parse(code(invite({'hw': null, 'w': pair}))),
        isWireError,
      );
      for (final (v, said) in [
        (null, 'earlier version'),
        (1, 'earlier version'),
        (2, 'earlier version'),
        (4, 'later version'),
      ]) {
        expect(
          () => InviteCode.parse(code(invite({'v': v}))),
          throwsA(isA<WireError>().having((e) => '$e', 'text', contains(said))),
        );
      }
      expect(() => InviteCode.parse(code(invite({'v': 0}))), isWireError);
      expect(() => InviteCode.parse(code(invite({'v': '2'}))), isWireError);
    });

    test('without its secret, its inviter or its count', () {
      for (final change in <Map<String, Object?>>[
        {'s': null},
        {'s': base64.encode(List.filled(31, 7))},
        {'s': 'not base64 !'},
        {'s': 7},
        {'i': null},
        {'i': pair},
        {'i': 'somebody'},
        {'n': null},
        {'n': 1},
        {'n': 513},
        {'k': 'nowhere'},
      ]) {
        expect(
          () => InviteCode.parse(code(invite(change))),
          isWireError,
          reason: '$change',
        );
      }
    });
  });

  group('an announcement', () {
    final pub = 'VLD0:${'p' * 42}A';
    List<int> hello([Map<String, Object?> change = const {}]) => utf8.encode(
      jsonEncode({
        ...Hello.encode(
          id: pub,
          nonce: List.filled(24, 1),
          body: List.filled(80, 2),
          mac: List.filled(32, 3),
          signature: List.filled(64, 4),
        ),
        ...change,
      }),
    );

    test('as it is made', () {
      final h = Hello.parse(hello());
      expect(h.id, pub);
      expect(h.nonce, List.filled(24, 1));
      expect(h.body, List.filled(80, 2));
      expect(h.mac, List.filled(32, 3));
      expect(h.signature, List.filled(64, 4));
    });

    test('with a part missing, of the wrong size or the wrong kind', () {
      for (final change in <Map<String, Object?>>[
        {'v': null},
        {'v': 2},
        {'id': null},
        {'id': 'somebody'},
        {'n': base64.encode(List.filled(23, 1))},
        {'n': null},
        {'b': base64.encode(List.filled(400, 2))},
        {'b': 5},
        {'m': base64.encode(List.filled(31, 3))},
        {'m': null},
        {'sig': base64.encode(List.filled(63, 4))},
        {'sig': null},
      ]) {
        expect(
          () => Hello.parse(hello(change)),
          isWireError,
          reason: '$change',
        );
      }
      expect(() => Hello.parse(utf8.encode('[]')), isWireError);
      expect(() => Hello.parse([0xff, 0xfe]), isWireError);
    });

    test('names a record, or nothing', () {
      final record = rk(1, secret: true);
      expect(Hello.record(utf8.encode(record)), record);
      expect(() => Hello.record(utf8.encode('nowhere')), isWireError);
      expect(() => Hello.record([0xff, 0xfe]), isWireError);
      expect(() => Hello.record(const []), isWireError);
    });
  });

  test('a header offers keys, answers ours, or is refused', () {
    final pub = 'VLD0:${'p' * 42}A';
    final offer = {'k': pub, 'm': base64.encode(List.filled(1184, 1))};
    final answer = {
      'e': 5,
      'o': pub,
      'k': pub,
      'r': pub,
      'c': base64.encode(List.filled(1088, 2)),
    };
    PeerHeader parse(Map<String, Object?> more) => PeerHeader.parse(
      utf8.encode(jsonEncode({'v': 6, 'next': 1, 'id': pub, ...more})),
      per: 63,
      sent: 0,
      ours: (_) => false,
    );
    final none = parse({});
    expect((none.epoch, none.offer, none.answer), (0, null, null));
    final all = parse({'se': 4, 'so': offer, 'sa': answer});
    expect(all.epoch, 4);
    expect(all.offer!.toJson(), offer);
    expect(all.answer!.toJson(), answer);
    for (final change in <Map<String, Object?>>[
      {'se': -1},
      {'se': '4'},
      {'so': 'x'},
      {
        'so': {...offer, 'k': 'somebody'},
      },
      {
        'so': {...offer, 'm': base64.encode(List.filled(1183, 1))},
      },
      {
        'sa': {...answer, 'e': 0},
      },
      {
        'sa': {...answer, 'r': null},
      },
      {
        'sa': {...answer, 'c': 'AAAA'},
      },
    ]) {
      expect(() => parse(change), isWireError, reason: '$change');
    }
  });

  test('a header says whom its writer takes for the other side', () {
    final pub = 'VLD0:${'p' * 42}A';
    List<int> header(Object? pinned) => utf8.encode(
      jsonEncode({'v': 5, 'next': 1, 'id': pub, 'ack': 0, 'p': ?pinned}),
    );
    PeerHeader parse(Object? pinned) =>
        PeerHeader.parse(header(pinned), per: 63, sent: 0, ours: (_) => false);
    expect(parse(null).pinned, isNull);
    expect(parse(pub).pinned, pub);
    expect(() => parse('somebody'), isWireError);
    expect(() => parse(7), isWireError);
  });

  test('the text a header is signed over is the same everywhere', () {
    // The Linux client has this same case: the two must agree to the byte
    expect(
      headerSignedText(
        conversation: 'AbCdEf0123456789',
        side: 1,
        count: 1766700000000,
        next: 42,
        ack: 17,
        main: 2,
        pages: {10: 'VLD0:QQQQ:FFFF', 3: 'VLD0:PPPP:EEEE'},
        route: 'cnQ=',
        id: 'VLD0:IIII',
      ),
      'kast-h2|AbCdEf0123456789|1|1766700000000|42|17|2|'
      '3=VLD0:PPPP:EEEE,10=VLD0:QQQQ:FFFF|cnQ=|VLD0:IIII',
    );
    expect(
      headerSignedText(
        conversation: 'x',
        side: 0,
        count: 5,
        next: 1,
        ack: 0,
        main: null,
        pages: const {},
        route: null,
        id: 'VLD0:IIII',
      ),
      'kast-h2|x|0|5|1|0||||VLD0:IIII',
    );
  });

  test('a signed header has a count and a signature, both', () {
    PeerHeader parse(Map<String, dynamic> more) => PeerHeader.parse(
      _signedHeader(more),
      per: 127,
      sent: 100,
      ours: (_) => false,
    );
    final sig = base64.encode(List.filled(64, 7));
    final signed = parse({'c': 1766700000000, 'sig': sig});
    expect(signed.count, 1766700000000);
    expect(signed.signature, hasLength(64));
    expect(
      signed.signedText('conv', 1),
      'kast-h2|conv|1|1766700000000|42|17|0||cnQ=|VLD0:${'A' * 43}',
    );
    final plain = parse({});
    expect(plain.count, isNull);
    expect(plain.signature, isNull);
    expect(() => parse({'c': 5}), throwsA(isA<WireError>()));
    expect(() => parse({'sig': sig}), throwsA(isA<WireError>()));
    expect(() => parse({'c': 0, 'sig': sig}), throwsA(isA<WireError>()));
    expect(() => parse({'c': 1 << 60, 'sig': sig}), throwsA(isA<WireError>()));
    expect(() => parse({'c': '5', 'sig': sig}), throwsA(isA<WireError>()));
    expect(
      () => parse({'c': 5, 'sig': base64.encode(List.filled(63, 7))}),
      throwsA(isA<WireError>()),
    );
  });
}
