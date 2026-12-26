// Replies and reactions: how a message is named to the other side, and what
// is taken from a reaction that arrives.

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/group_move.dart';

// Made up, never real keys: 32 bytes of 0x11, of 0x22 and of 0x33
const _k = 'ERERERERERERERERERERERERERERERERERERERERERE';
const _s = 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI';
const _t = 'MzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM';

Conversation _conv(int side, {GroupState? group, String record = _k}) =>
    Conversation(
      name: 'Maya',
      id: 'c',
      record: 'VLD0:$record:$_s',
      writer: 'VLD0:$_k:$_s',
      side: side,
      identity: '',
      group: group,
    );

ChatMessage _msg(
  bool mine,
  int seq, {
  String? from,
  String? by,
  String text = 'hi',
}) => ChatMessage(mine: mine, seq: seq, ts: 1, text: text, from: from, by: by);

void main() {
  test('both sides of a conversation name a message the same way', () {
    final inviter = _conv(0)..messages.addAll([_msg(true, 4), _msg(false, 4)]);
    final invitee = _conv(1)..messages.addAll([_msg(false, 4), _msg(true, 4)]);
    // The inviter's own #4 is, for the invitee, the contact's #4
    final own = inviter.wireRef(inviter.messages[0])!;
    expect(own, {'s': 4, 'a': 0});
    expect(invitee.find(invitee.readRef(own)!), same(invitee.messages[0]));
    final theirs = inviter.wireRef(inviter.messages[1])!;
    expect(theirs, {'s': 4, 'a': 1});
    expect(invitee.find(invitee.readRef(theirs)!), same(invitee.messages[1]));
  });

  test('a reference that makes no sense is not taken', () {
    final c = _conv(0);
    expect(c.readRef(null), isNull);
    expect(c.readRef('4'), isNull);
    expect(c.readRef({'s': 0, 'a': 0}), isNull);
    expect(c.readRef({'s': 'x', 'a': 0}), isNull);
    expect(c.readRef({'s': 4, 'a': 2}), isNull);
    expect(c.readRef({'s': 4, 'a': 'tag'}), isNull);
    // Well formed, but about a message this phone does not have
    expect(c.find(c.readRef({'s': 9, 'a': 1})!), isNull);
  });

  test('in a group a message is named by its writer\'s head record', () {
    GroupState group(String other, String name, {String? was}) =>
        GroupState(title: 'G', admin: 'VLD0:$_k')
          ..members['VLD0:$other'] = GroupMember(
            head: 'VLD0:$other',
            name: name,
            was: was,
          );
    // Ana's phone, where Ben is a member, and Ben's, where Ana is. Each
    // message of another is kept with the tag of the record it came from.
    final anaTag = headTag('VLD0:$_k:$_s');
    final benTag = headTag('VLD0:$_t:$_s');
    final ana = _conv(0, group: group('$_t:$_s', 'Ben'))
      ..messages.addAll([
        _msg(true, 2),
        _msg(false, 2, from: 'Ben', by: benTag),
      ]);
    final ben = _conv(0, record: _t, group: group('$_k:$_s', 'Ana'))
      ..messages.addAll([
        _msg(false, 2, from: 'Ana', by: anaTag),
        _msg(true, 2),
      ]);
    final own = ana.wireRef(ana.messages[0])!;
    expect(own['a'], headTag(ana.record));
    expect(ben.find(ben.readRef(own)!), same(ben.messages[0]));
    final bens = ana.wireRef(ana.messages[1])!;
    expect(ben.find(ben.readRef(bens)!), same(ben.messages[1]));
    // A member who is gone cannot be named, nor found; nor one known by
    // a name alone
    expect(
      ana.wireRef(_msg(false, 1, from: 'Cy', by: '0123456789abcdef')),
      isNull,
    );
    expect(ana.wireRef(_msg(false, 1, from: 'Ben')), isNull);
    expect(ana.readRef({'s': 1, 'a': 'ffffffffffffffff'}), isNull);
    // After a move, the record a member had before still names them
    final moved = _conv(
      0,
      group: group(_s, 'Ben', was: headTag('VLD0:$_t:$_s')),
    )..messages.add(_msg(false, 2, from: 'Ben', by: benTag));
    expect(moved.find(moved.readRef(bens)!), same(moved.messages[0]));
  });

  test('a reaction is put on, changed and taken off', () {
    final c = _conv(0)..messages.add(_msg(true, 3));
    final m = c.messages.single;
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': '👍'}, null), same(m));
    expect(m.reactions, {'': '👍'});
    // The same again changes nothing
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': '👍'}, null), isNull);
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': '❤️'}, null), same(m));
    expect(m.reactions, {'': '❤️'});
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': ''}, null), same(m));
    expect(m.reactions, isEmpty);
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': ''}, null), isNull);
  });

  test('a reaction that is not an emoji, or on nothing, is ignored', () {
    final c = _conv(0)
      ..messages.addAll([
        _msg(true, 3),
        ChatMessage(mine: false, seq: 0, ts: 1, text: 'left', event: true),
      ]);
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': 'x' * 40}, null), isNull);
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': 'a b'}, null), isNull);
    expect(c.takeReaction({'s': 3, 'a': 0, 'e': 7}, null), isNull);
    expect(c.takeReaction({'s': 3, 'a': 0}, null), isNull);
    expect(c.takeReaction({'s': 8, 'a': 0, 'e': '👍'}, null), isNull);
    expect(c.takeReaction({'s': 0, 'a': 1, 'e': '👍'}, null), isNull);
    expect(c.messages.first.reactions, isEmpty);
  });

  test('replies and reactions are kept with the history', () {
    final m = ChatMessage(
      mine: false,
      seq: 5,
      ts: 1,
      text: 'yes',
      from: 'Ben',
      reply: const MessageRef(mine: false, seq: 2, from: 'Cy'),
      myReaction: '🎉',
    )..reactions['Cy'] = '👍';
    final back = ChatMessage.fromJson(m.toJson());
    expect(back.reply!.seq, 2);
    expect(back.reply!.mine, isFalse);
    expect(back.reply!.from, 'Cy');
    expect(back.myReaction, '🎉');
    expect(back.reactions, {'Cy': '👍'});
    // And a message without them is saved as before
    final plain = _msg(true, 1).toJson();
    expect(plain.keys, isNot(contains('re')));
    expect(plain.keys, isNot(contains('rm')));
    expect(plain.keys, isNot(contains('rt')));
  });
}
