// Who is in a group: the Linux client's test in src/group_roster.rs has the
// same statements and comes to the same lists.

import 'dart:math';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/group_keys.dart' show memberTag;
import 'package:kast_app/group_roster.dart';

/// A signature that anybody could make, and nobody here does for another
String _sign(String key, String text) =>
    '${sha256.convert('$key/$text'.codeUnits)}';
Future<bool> _verify(String key, String text, String signature) async =>
    signature == _sign(key, text);

Statement _say(
  String by,
  int count,
  String kind,
  String about, {
  int upTo = 0,
  String? key,
}) {
  final s = Statement(
    author: memberTag(by),
    kind: kind,
    count: count,
    public: kind == 'remove' ? '' : about,
    subject: kind == 'remove' ? memberTag(about) : '',
    head: kind == 'add' ? 'record of $about' : '',
    name: kind == 'add' ? about : '',
    upTo: upTo,
  );
  return s.signed(_sign(key ?? by, s.text('gid')));
}

/// The list these statements lead to, the same in every order
Future<Roster> _of(List<Statement> all) async {
  Roster? first;
  for (var i = 0; i < 12; i++) {
    final r = Roster('gid', 'ann');
    // In pieces, each perhaps before what makes it valid: so all of it twice
    final order = [...all]..shuffle(Random(i));
    for (final _ in [1, 2]) {
      for (final s in order) {
        await r.merge([Statement.of(s.toJson())!], _verify);
      }
    }
    first ??= r;
    expect(r.members.keys.toSet(), first.members.keys.toSet());
    expect(r.digest({}), first.digest({}));
  }
  return first!;
}

Set<String> _names(Roster r) => {for (final m in r.members.values) m.name};

void main() {
  final start = [
    _say('ann', 1, 'add', 'ann'),
    _say('ann', 2, 'add', 'ben'),
    _say('ann', 3, 'admin', 'ben'),
    _say('ben', 1, 'add', 'cal'),
  ];

  test('the text signed is the same as the Linux client\'s', () {
    expect(
      _say('ann', 7, 'demote', 'ben', upTo: 4).text('gid'),
      'kast-g3|say|gid|${memberTag('ann')}|7|demote|ben|||4|',
    );
    expect(memberTag('ann'), 'aab255384c23e9bc');
  });

  test('an admin adds and removes members', () async {
    final r = await _of(start);
    expect(_names(r), {'ann', 'ben', 'cal'});
    expect(r.isAdmin(memberTag('ben')), isTrue);
    expect(r.isAdmin(memberTag('cal')), isFalse);
    expect(r.members[memberTag('cal')]!.by, memberTag('ben'));
    expect(_names(await _of([...start, _say('ben', 2, 'remove', 'cal')])), {
      'ann',
      'ben',
    });
  });

  test('nobody else does', () async {
    final all = [
      ...start,
      _say('cal', 1, 'add', 'dee'),
      _say('cal', 2, 'admin', 'cal'),
      _say('cal', 3, 'remove', 'ben'),
      _say('eve', 1, 'add', 'eve'),
      // in another's name
      _say('ann', 9, 'add', 'eve', key: 'cal'),
      _say('ben', 9, 'admin', 'eve'),
      _say('ben', 10, 'demote', 'ann', upTo: 1),
      _say('ben', 11, 'remove', 'ann'),
    ];
    final r = await _of(all);
    expect(_names(r), {'ann', 'ben', 'cal'});
    expect(r.isAdmin(memberTag('ann')), isTrue);
  });

  test('a removal holds, whatever is said after it', () async {
    final r = await _of([
      ...start,
      _say('ben', 2, 'remove', 'cal'),
      _say('ben', 3, 'add', 'cal'),
      _say('ann', 9, 'add', 'cal'),
    ]);
    expect(_names(r), {'ann', 'ben'});
  });

  test('two admins at once: both removals count', () async {
    final r = await _of([
      ...start,
      _say('ann', 4, 'add', 'dee'),
      _say('ann', 5, 'admin', 'dee'),
      _say('ben', 2, 'add', 'eve'),
      _say('ben', 3, 'remove', 'cal'),
      _say('dee', 1, 'remove', 'eve'),
      // but admins do not remove each other
      _say('ben', 4, 'remove', 'dee'),
      _say('dee', 2, 'remove', 'ben'),
    ]);
    expect(_names(r), {'ann', 'ben', 'dee'});
  });

  test('of a former admin only what the creator had seen counts', () async {
    final r = await _of([
      ...start,
      _say('ann', 4, 'demote', 'ben', upTo: 1),
      _say('ben', 2, 'add', 'eve'),
      _say('ben', 3, 'remove', 'cal'),
    ]);
    expect(_names(r), {'ann', 'ben', 'cal'});
    expect(r.isAdmin(memberTag('ben')), isFalse);
    final out = await _of([
      ...start,
      _say('ann', 4, 'demote', 'ben', upTo: 1),
      _say('ann', 5, 'remove', 'ben'),
    ]);
    expect(_names(out), {'ann', 'cal'});
  });

  test('what is not a statement is left out', () async {
    final good = start[1].toJson();
    for (final bad in <Object?>[
      null,
      'x',
      {...good, 'a': 'ann'},
      {...good, 't': 'dance'},
      {...good, 'c': 0},
      {...good, 'c': 'x'},
      {...good, 'h': 'a|b'},
      {...good, 'n': 'n' * 201},
      {...good, 'i': null},
    ]) {
      expect(Statement.of(bad), isNull, reason: '$bad');
    }
    final r = Roster('gid', 'ann');
    expect(
      await r.merge([
        Statement.of({...good, 'n': 'Eve'})!,
      ], _verify),
      isFalse,
    );
    expect(await r.merge([start[1]], _verify), isTrue);
    expect(await r.merge([start[1]], _verify), isFalse);
    final back = Roster.fromJson('gid', r.toJson());
    expect(back.digest({}), r.digest({}));
    expect(back.nextCount(memberTag('ann'), 1), 3);
  });
}
