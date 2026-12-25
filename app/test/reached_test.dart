// When one of our messages counts as having reached the other side.

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/chat_engine.dart';

// Made up, never real keys: 32 bytes of 0x11 and of 0x22
const _k = 'ERERERERERERERERERERERERERERERERERERERERERE';
const _s = 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI';

ChatMessage _mine(int seq, [String info = 'stored in DHT in 900 ms']) =>
    ChatMessage(mine: true, seq: seq, ts: 0, text: 'x', info: info);

void main() {
  test('one to one: the route answer or the read floor', () {
    final c = Conversation(
      name: 'A',
      id: 'a',
      record: 'VLD0:$_k:$_s',
      writer: 'VLD0:$_k:$_s',
      side: 0,
      identity: 'VLD0:$_k:$_s',
    );
    expect(c.reached(_mine(3)), isFalse);
    expect(c.reached(_mine(3, 'acknowledged over route in 80 ms')), isTrue);
    c.ackedFloor = 3;
    expect(c.reached(_mine(3)), isTrue);
    expect(c.reached(_mine(4)), isFalse);
    expect(
      c.reached(ChatMessage(mine: false, seq: 1, ts: 0, text: 'x')),
      isFalse,
    );
  });

  test('group: every member still there has read that far', () {
    final g = GroupState(title: 'G', admin: 'VLD0:$_k')
      ..members['VLD0:$_k'] = GroupMember(head: 'VLD0:$_k', name: 'A', acked: 5)
      ..members['VLD0:$_s'] = GroupMember(
        head: 'VLD0:$_s',
        name: 'B',
        acked: 2,
      );
    final c = Conversation(
      name: 'G',
      id: 'g',
      record: 'VLD0:$_k:$_s',
      writer: 'VLD0:$_k:$_s',
      side: 0,
      identity: '',
      group: g,
    );
    expect(c.reached(_mine(2)), isTrue);
    expect(c.reached(_mine(4)), isFalse);
    g.members['VLD0:$_s']!.left = true;
    expect(c.reached(_mine(4)), isTrue);
  });
}
