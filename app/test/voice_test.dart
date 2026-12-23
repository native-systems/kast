// Voice messages: how a message is recognised as one.

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/chat_engine.dart';

ChatMessage _m(Map<String, dynamic>? media) =>
    ChatMessage(mine: false, seq: 1, ts: 1, text: '', media: media);

void main() {
  test('a file that states its length is a voice message', () {
    final m = _m({'t': 'file', 'f': 'voice-message.ogg', 'v': 4200, 's': 9000});
    expect(m.isVoice, isTrue);
    expect(m.isFile, isTrue);
    expect(m.voiceMs, 4200);
    expect(m.summary, 'Voice message');
  });

  test('a file without a length stays a file', () {
    final m = _m({'t': 'file', 'f': 'voice-message.ogg', 's': 9000});
    expect(m.isVoice, isFalse);
    expect(m.summary, 'File: voice-message.ogg');
  });

  test('a picture is never a voice message, whatever it claims', () {
    final m = _m({'t': 'img', 'v': 4200});
    expect(m.isVoice, isFalse);
    expect(m.summary, 'Picture');
  });

  test('a length that is not a number is ignored', () {
    expect(_m({'t': 'file', 'f': 'a.ogg', 'v': 0}).isVoice, isFalse);
    expect(_m({'t': 'file', 'f': 'a.ogg', 'v': -5}).isVoice, isFalse);
    expect(_m({'t': 'file', 'f': 'a.ogg', 'v': 1.5e3}).voiceMs, 1500);
    expect(_m({'t': 'file', 'f': 'a.ogg', 'v': '12'}).isVoice, isFalse);
  });
}
