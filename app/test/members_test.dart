// Who a group message is from: the head record it was read from, never the
// name its writer goes by, which someone else chose.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/group_move.dart';

/// A record key that is well formed, different for each [i]
String rk(int i) => 'VLD0:${i.toString().padLeft(42, 'A')}A';

final _writer = 'VLD0:${'w' * 43}:${'s' * 43}';

/// A group as seen from the phone whose own head record is number 1,
/// created by the member with head record number 2
Conversation groupWith(Map<int, String> members) {
  final g = GroupState(title: 'Hiking', admin: rk(2));
  for (final e in members.entries) {
    g.members[rk(e.key)] = GroupMember(head: rk(e.key), name: g.label(e.value));
  }
  return Conversation(
    name: 'Hiking',
    id: 'g1',
    record: rk(1),
    writer: _writer,
    side: 0,
    identity: '',
    slots: 128,
    group: g,
  );
}

ChatMessage from(GroupMember m, int seq, [String text = 'hi']) => ChatMessage(
  mine: false,
  seq: seq,
  ts: 1,
  text: text,
  from: m.name,
  by: m.tag,
);

void main() {
  group('what a member is called', () {
    test('is nobody else\'s name', () {
      final c = groupWith({
        2: 'Ana',
        3: 'Ben',
        4: 'Ben',
        5: 'ben ',
        6: 'B\u200ben',
      });
      expect(c.group!.members.values.map((m) => m.name), [
        'Ana',
        'Ben',
        'Ben (2)',
        'ben (3)',
        'Ben (4)',
      ]);
    });

    test('is never what the user is called', () {
      final c = groupWith({2: 'You', 3: 'YOU', 4: ' y o u ', 5: 'Y\u200bou'});
      final names = c.group!.members.values.map((m) => m.name).toList();
      expect(names, [
        'You (member)',
        'YOU (member) (2)',
        'y o u (member) (3)',
        'You (member) (4)',
      ]);
      expect(names.toSet().length, 4);
      expect(names, isNot(contains(GroupState.self)));
    });

    test('is one clean line, and never empty', () {
      final g = groupWith({}).group!;
      expect(g.label(''), 'Member');
      expect(g.label(' \n\t'), 'Member');
      expect(g.label('A\nB\u202e'), 'A B');
      expect(g.label('x' * 500).length, 40);
      g.members[rk(3)] = GroupMember(head: rk(3), name: g.label(''));
      expect(g.label(''), 'Member (2)');
    });

    test('stays theirs when they move to a new record', () {
      final c = groupWith({2: 'Ana', 3: 'Ben'});
      final g = c.group!;
      final ben = g.members[rk(3)]!;
      // For Ben at a new record the name is free; for anyone else it is not
      expect(g.label('Ben', was: ben.tag), 'Ben');
      expect(g.label('Ben'), 'Ben (2)');
    });

    test('a list kept by an earlier version gets names of their own', () {
      final g = GroupState(title: 'G', admin: rk(2));
      for (final (i, name) in [(2, 'Ben'), (3, 'Ben'), (4, 'You'), (5, '')]) {
        g.members[rk(i)] = GroupMember(head: rk(i), name: name);
      }
      g.uniqueLabels();
      expect(g.members.values.map((m) => m.name), [
        'Ben',
        'Ben (2)',
        'You (member)',
        'Member',
      ]);
      // Again changes nothing
      g.uniqueLabels();
      expect(g.members.values.map((m) => m.name).toList()[1], 'Ben (2)');
    });
  });

  group('two members with one name', () {
    // What an earlier version allowed, and a list from a creator who gives
    // two members one name still tries: here they are told apart
    late Conversation c;
    late GroupMember ben;
    late GroupMember other;

    setUp(() {
      c = groupWith({2: 'Ana', 3: 'Ben', 4: 'Ben'});
      ben = c.group!.members[rk(3)]!;
      other = c.group!.members[rk(4)]!;
      c.messages.addAll([
        from(ben, 5, 'from Ben'),
        from(other, 5, 'from the other'),
      ]);
    });

    test('cannot delete each other\'s messages', () {
      expect(c.written(5, other)!.text, 'from the other');
      expect(c.written(5, ben)!.text, 'from Ben');
      expect(c.written(6, ben), isNull);
      // Not even with the very same name on both
      other.name = 'Ben';
      c.messages[1] = from(other, 5, 'from the other');
      expect(c.written(5, ben)!.text, 'from Ben');
      expect(c.written(5, other)!.text, 'from the other');
    });

    test('a member names only their own message with a number', () {
      c.messages.removeAt(0);
      // Ben asks for his #5 to go: the other's #5 is not his
      expect(c.written(5, ben), isNull);
    });

    test('cannot put a reaction in each other\'s place', () {
      c.messages.add(ChatMessage(mine: true, seq: 9, ts: 1, text: 'mine'));
      final mine = c.messages.last;
      final on = c.wireRef(mine)!;
      // The same name on both, as before names were made unique
      other.name = 'Ben';
      expect(c.takeReaction({...on, 'e': '👍'}, ben), same(mine));
      expect(c.takeReaction({...on, 'e': '👎'}, other), same(mine));
      expect(mine.reactions, {'Ben': '👍', 'Ben (2)': '👎'});
      expect(mine.reactedBy, {ben.tag: 'Ben', other.tag: 'Ben (2)'});
      // Each changes and removes their own only
      expect(c.takeReaction({...on, 'e': '🎉'}, other), same(mine));
      expect(mine.reactions, {'Ben': '👍', 'Ben (2)': '🎉'});
      expect(c.takeReaction({...on, 'e': ''}, other), same(mine));
      expect(mine.reactions, {'Ben': '👍'});
      expect(c.takeReaction({...on, 'e': ''}, other), isNull);
      expect(mine.reactions, {'Ben': '👍'});
      expect(c.takeReaction({...on, 'e': ''}, ben), same(mine));
      expect(mine.reactions, isEmpty);
      expect(mine.reactedBy, isEmpty);
    });

    test('a reaction is named to the others by head record, as before', () {
      final theirs = c.wireRef(c.messages[1])!;
      expect(theirs, {'s': 5, 'a': headTag(rk(4))});
      final ref = c.readRef(theirs)!;
      expect(ref.by, other.tag);
      expect(ref.from, 'Ben (2)');
      expect(c.find(ref)!.text, 'from the other');
      expect(
        c.find(c.readRef({'s': 5, 'a': headTag(rk(3))})!)!.text,
        'from Ben',
      );
    });

    test('a reaction in a group comes from a member, in a conversation '
        'from the contact', () {
      c.messages.add(ChatMessage(mine: true, seq: 9, ts: 1, text: 'mine'));
      final on = c.wireRef(c.messages.last)!;
      expect(c.takeReaction({...on, 'e': '👍'}), isNull);
    });
  });

  group('a member who moved with the group', () {
    test('is the same member at the new record', () {
      final c = groupWith({2: 'Ana', 3: 'Ben'});
      final g = c.group!;
      final before = g.members[rk(3)]!;
      c.messages.addAll([
        from(before, 5, 'before the move'),
        ChatMessage(mine: true, seq: 9, ts: 1, text: 'mine'),
      ]);
      final mine = c.messages.last;
      final on = c.wireRef(mine)!;
      c.takeReaction({...on, 'e': '👍'}, before);
      // The group moves: Ben is read at his old record until he follows,
      // then appears in the creator's list at a new one
      g.members.remove(rk(3));
      g.old[rk(3)] = before;
      final after = GroupMember(
        head: rk(13),
        name: g.label('Ben', was: before.tag),
        was: before.tag,
        past: g.pastOf(before.tag),
      );
      g.members[rk(13)] = after;
      expect(after.name, 'Ben');
      expect(g.sameWriter(before.tag, after.tag), isTrue);
      g.old.remove(rk(3));
      // What he wrote before is still his: to delete, and to be named
      expect(c.written(5, after)!.text, 'before the move');
      expect(c.wireRef(c.messages[0]), {'s': 5, 'a': after.tag});
      expect(
        c.find(c.readRef({'s': 5, 'a': before.tag})!)!.text,
        'before the move',
      );
      // And his reaction is still his to change
      expect(c.takeReaction({...on, 'e': '🎉'}, after), same(mine));
      expect(mine.reactions, {'Ben': '🎉'});
      // A second move keeps the thread
      final later = GroupMember(
        head: rk(23),
        name: g.label('Ben', was: after.tag),
        was: after.tag,
        past: g.pastOf(after.tag),
      );
      g.members.remove(rk(13));
      g.members[rk(23)] = later;
      expect(later.past, [before.tag]);
      expect(c.written(5, later)!.text, 'before the move');
      expect(c.takeReaction({...on, 'e': ''}, later), same(mine));
      // Someone else at a new record is not him
      final cy = GroupMember(head: rk(30), name: g.label('Cy'));
      expect(c.written(5, cy), isNull);
    });

    test('is remembered through the profile', () {
      final m = GroupMember(
        head: rk(23),
        name: 'Ben',
        was: 'aaaaaaaaaaaaaaaa',
        past: ['bbbbbbbbbbbbbbbb', 'cccccccccccccccc'],
      );
      final back = GroupMember.fromJson(
        jsonDecode(jsonEncode(m.toJson())) as Map<String, dynamic>,
      );
      expect(back.past, ['bbbbbbbbbbbbbbbb', 'cccccccccccccccc']);
      expect(back.wrote('bbbbbbbbbbbbbbbb'), isTrue);
      expect(back.wrote('aaaaaaaaaaaaaaaa'), isTrue);
      expect(back.wrote(headTag(rk(23))), isTrue);
      expect(back.wrote('dddddddddddddddd'), isFalse);
      // Only so many moves back
      final many = GroupMember(
        head: rk(1),
        name: 'x',
        past: [for (var i = 0; i < 100; i++) '$i'.padLeft(16, '0')],
      );
      expect(many.past.length, 16);
      expect(many.past.last, '99'.padLeft(16, '0'));
    });
  });

  group('a group kept by a version that went by names', () {
    /// The profile of a group as 1.0.0-beta.1 saved it: members with names
    /// as the creator gave them, messages with the name only
    Map<String, dynamic> saved() => jsonDecode(
      jsonEncode({
        'name': 'Hiking',
        'id': 'g1',
        'record': rk(1),
        'writer': _writer,
        'side': 0,
        'identity': '',
        'next_seq': 4,
        'slots': 128,
        'group': {
          'title': 'Hiking',
          'admin': rk(2),
          'members': [
            {'head': rk(2), 'name': 'Ana'},
            {'head': rk(3), 'name': 'Ben'},
            {'head': rk(4), 'name': 'Ben'},
            {'head': rk(5), 'name': 'You'},
          ],
          'invited': <String, String>{},
        },
        'history': [
          {'mine': false, 'seq': 1, 'ts': 1, 'text': 'a1', 'from': 'Ana'},
          {'mine': false, 'seq': 1, 'ts': 2, 'text': 'b1', 'from': 'Ben'},
          {'mine': false, 'seq': 1, 'ts': 3, 'text': 'y1', 'from': 'You'},
          {'mine': false, 'seq': 7, 'ts': 4, 'text': 'gone', 'from': 'Cy'},
          {
            'mine': true,
            'seq': 1,
            'ts': 5,
            'text': 'mine',
            'rt': {'Ana': '👍', 'Ben': '👎', 'Cy': '🎉'},
          },
          {
            'mine': false,
            'seq': 2,
            'ts': 6,
            'text': 'a2',
            'from': 'Ana',
            're': {'s': 1, 'f': 'You'},
          },
          {'mine': false, 'seq': 0, 'ts': 7, 'text': 'Cy left', 'ev': true},
        ],
      }),
    ) as Map<String, dynamic>;

    test('loses nothing, and learns who wrote what where a name tells', () {
      final c = Conversation.fromJson(saved());
      final g = c.group!;
      expect(c.messages.map((m) => m.text), [
        'a1',
        'b1',
        'y1',
        'gone',
        'mine',
        'a2',
        'Cy left',
      ]);
      final ana = g.members[rk(2)]!;
      final you = g.members[rk(5)]!;
      // One member called Ana, one called You: theirs
      expect(c.messages[0].by, ana.tag);
      expect(c.messages[2].by, you.tag);
      expect(c.messages[5].by, ana.tag);
      expect(c.messages[5].reply!.by, you.tag);
      expect(c.find(c.messages[5].reply!)!.text, 'y1');
      // Two called Ben, nobody called Cy any more: not told, and so not
      // anyone's to delete
      expect(c.messages[1].by, isNull);
      expect(c.messages[3].by, isNull);
      expect(c.written(1, g.members[rk(3)]), isNull);
      expect(c.written(1, g.members[rk(4)]), isNull);
      expect(c.written(1, ana)!.text, 'a1');
      // Shown as they were, except what read as the user's own
      expect(c.messages[1].from, 'Ben');
      expect(c.messages[3].from, 'Cy');
      expect(c.messages[2].from, 'You (member)');
      expect(c.messages[5].reply!.from, 'You (member)');
      // The reactions stay; Ana's is hers to change, the others are not
      // anybody's
      final mine = c.messages[4];
      expect(mine.reactions, {'Ana': '👍', 'Ben': '👎', 'Cy': '🎉'});
      expect(mine.reactedBy, {ana.tag: 'Ana'});
      final on = c.wireRef(mine)!;
      c.takeReaction({...on, 'e': '❤️'}, ana);
      c.takeReaction({...on, 'e': '🔥'}, g.members[rk(3)]);
      expect(mine.reactions, {
        'Ana': '❤️',
        'Ben': '👎',
        'Cy': '🎉',
        'Ben (2)': '🔥',
      });
      // And from now on everyone has a name of their own
      expect(g.members.values.map((m) => m.name), [
        'Ana',
        'Ben',
        'Ben (2)',
        'You (member)',
      ]);
    });

    test('is gone through once: what a name could not tell stays '
        'untold', () {
      final first = Conversation.fromJson(saved());
      final again = Conversation.fromJson(
        jsonDecode(jsonEncode(first.toJson())) as Map<String, dynamic>,
      );
      // By now only one member is called Ben: the message from one of the
      // two who were is still nobody's
      expect(
        again.group!.members.values.where((m) => m.name == 'Ben').length,
        1,
      );
      expect(again.messages[1].from, 'Ben');
      expect(again.messages[1].by, isNull);
      expect(again.messages[0].by, first.messages[0].by);
      expect(again.messages.length, first.messages.length);
      expect(again.messages[4].reactedBy, first.messages[4].reactedBy);
      expect(again.group!.keyed, isTrue);
      expect(
        again.group!.members.values.map((m) => m.name),
        first.group!.members.values.map((m) => m.name),
      );
    });

    test('what was kept under the user\'s own label no longer reads as the '
        'user\'s', () {
      final j = saved();
      // Two members called You, so that a name tells nothing, and a
      // reaction from each
      ((j['group'] as Map)['members'] as List)[1]['name'] = 'You';
      (j['history'] as List)[4]['rt'] = {'You': '👍', 'Ana': '👎'};
      final c = Conversation.fromJson(j);
      expect(c.group!.members.values.map((m) => m.name), [
        'Ana',
        'You (member)',
        'Ben',
        'You (member) (2)',
      ]);
      expect(c.messages[2].by, isNull);
      expect(c.messages[2].from, 'You (member)');
      expect(c.messages[4].reactions, {'Ana': '👎', 'You (member)': '👍'});
      expect(
        c.messages.where((m) => !m.mine).map((m) => m.from),
        isNot(contains('You')),
      );
    });

    test('a name with more in it than a name is cleaned on the way in', () {
      final j = saved();
      ((j['group'] as Map)['members'] as List)[0]['name'] = 'A\u202ena\n';
      (j['history'] as List)[0]['from'] = 'A\u202ena\n';
      final c = Conversation.fromJson(j);
      expect(c.group!.members[rk(2)]!.name, 'Ana');
      expect(c.messages[0].from, 'Ana');
      expect(c.messages[0].by, c.group!.members[rk(2)]!.tag);
    });
  });

  test('the creator publishes the name a member chose, not its own for '
      'them', () {
    Conversation contact(String name, int i) => Conversation(
      name: name,
      id: 'conv-$i',
      record: '${rk(i)}:${'s' * 43}',
      writer: _writer,
      side: 0,
      identity: '',
      slots: 128,
    );
    final maya = contact('Maya from the bank', 7)..peerName = 'Maya';
    final jonas = contact('Jonas (owes me money)', 8);
    final ines = contact('Ines', 9)..peerName = '  \n ';
    final engine = ChatEngine()..conversations.addAll([maya, jonas, ines]);
    GroupMember member(Conversation c, int head) =>
        GroupMember(head: rk(head), name: c.name, via: c.id);
    // What the contact said they are called
    expect(engine.publishedName(member(maya, 3)), 'Maya');
    // Nothing said: the creator's name for them, as before
    expect(engine.publishedName(member(jonas, 4)), 'Jonas (owes me money)');
    expect(engine.publishedName(member(ines, 5)), 'Ines');
    // A member known by the list only
    expect(engine.publishedName(GroupMember(head: rk(6), name: 'Cy')), 'Cy');
    // Two who chose the same name are told apart in what is published,
    // for a member's app that goes by these names alone; and nobody is
    // published as what every app calls its own user
    final twin = contact('Maya from school', 10)..peerName = 'maya';
    final self = contact('Me, on the old phone', 11)..peerName = 'You';
    engine.conversations.addAll([twin, self]);
    final g = GroupState(title: 'G', admin: rk(1))
      ..members[rk(3)] = member(maya, 3)
      ..members[rk(4)] = member(jonas, 4)
      ..members[rk(5)] = member(twin, 5)
      ..members[rk(6)] = member(self, 6);
    expect(engine.publishedNames(g), {
      rk(3): 'Maya',
      rk(4): 'Jonas (owes me money)',
      rk(5): 'maya (2)',
      rk(6): 'You (member)',
    });
  });
}
