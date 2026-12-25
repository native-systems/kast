// Searching names and messages from the home page.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/extra_layer.dart';
import 'package:kast_app/search.dart';

// Made up, never real keys: 32 bytes of 0x11 and of 0x22
const _k = 'ERERERERERERERERERERERERERERERERERERERERERE';
const _s = 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI';

Conversation _conv(String name, List<ChatMessage> messages) => Conversation(
  name: name,
  id: name,
  record: 'VLD0:$_k:$_s',
  writer: 'VLD0:$_k:$_s',
  side: 0,
  identity: 'VLD0:$_k:$_s',
)..messages.addAll(messages);

ChatMessage _m(int ts, String text, {bool event = false}) =>
    ChatMessage(mine: false, seq: ts, ts: ts, text: text, event: event);

void main() {
  test('bookkeeping notices do not reorder the list', () {
    ChatMessage note(int ts, String text, {bool quiet = true}) => ChatMessage(
      mine: false,
      seq: 0,
      ts: ts,
      text: text,
      event: true,
      quiet: quiet,
    );
    final talk = _conv('a', [_m(10, 'hi'), note(50, 'The group moved')]);
    expect(talk.lastActivity, 10);
    expect(talk.lastShown!.text, 'hi');
    final call = _conv('b', [
      _m(10, 'hi'),
      note(40, 'Missed call', quiet: false),
    ]);
    expect(call.lastActivity, 40);
    // Nothing but notices: the newest one stands in
    expect(_conv('c', [note(5, 'x'), note(7, 'y')]).lastActivity, 7);
    expect(_conv('d', []).lastActivity, 0);
    // Notices saved by an earlier build are told apart by their words
    ChatMessage old(String text) => ChatMessage.fromJson({
      'mine': false,
      'seq': 0,
      'ts': 1,
      'text': text,
      'ev': true,
    });
    expect(old('The group moved to new keys').quiet, isTrue);
    expect(old('Missed call').quiet, isFalse);
    expect(old('You were removed from the group').quiet, isFalse);
    final kept = ChatMessage.fromJson(
      note(1, 'Sam is here', quiet: false).toJson(),
    );
    expect(kept.quiet, isFalse);
  });

  final all = [
    _conv('Ana Lima', [_m(10, 'See you at the station'), _m(30, 'Train at 9')]),
    _conv('Station crew', [
      _m(20, 'Who brings the keys?'),
      _m(40, 'Ana left the group', event: true),
    ]),
  ];

  test('an empty query finds nothing', () {
    expect(search(all, '  ').isEmpty, isTrue);
  });

  test('names and messages, whatever the case', () {
    final r = search(all, 'STATION');
    expect(r.conversations.map((c) => c.name), ['Station crew']);
    expect(r.messages.map((h) => h.message.text), ['See you at the station']);
  });

  test('every word must be there, in any order', () {
    expect(search(all, 'keys who').messages.single.conv.name, 'Station crew');
    expect(search(all, 'keys train').isEmpty, isTrue);
  });

  test('notes are not searched', () {
    expect(search(all, 'left the group').isEmpty, isTrue);
  });

  test('newest message first', () {
    final r = search(all, 'a');
    expect(r.messages.first.message.ts, 30);
  });

  test('a file is found by its name', () {
    final c = _conv('Bo', [
      ChatMessage(
        mine: true,
        seq: 1,
        ts: 1,
        text: '',
        media: {'t': 'file', 'f': 'invoice-march.pdf'},
      ),
    ]);
    expect(search([c], 'invoice').messages.single.text, 'invoice-march.pdf');
  });

  test('the list is cut and says so', () {
    final c = _conv('Many', [for (var i = 0; i < 80; i++) _m(i, 'word $i')]);
    final r = search([c], 'word');
    expect(r.messages.length, searchMost);
    expect(r.more, isTrue);
    expect(r.messages.first.message.ts, 79);
  });

  test('the snippet starts near the match', () {
    final long = '${'x' * 60} needle and more';
    final (piece, at) = searchSnippet(long, ['needle']);
    expect(piece.startsWith('…'), isTrue);
    expect(piece.substring(at!.$1, at.$2), 'needle');
    final (short, here) = searchSnippet('a needle', ['needle']);
    expect(short, 'a needle');
    expect(short.substring(here!.$1, here.$2), 'needle');
  });

  test('public keys that were exchanged are not messages to find', () {
    final key = '$kemPrefix${base64Url.encode(Uint8List(kemPublicLength))}';
    final c = _conv('Keyed', [_m(50, key), _m(60, 'kast is nice')]);
    expect(c.messages.first.keyLabel, isNotNull);
    expect(search([c], 'kast').messages.map((h) => h.message.text), [
      'kast is nice',
    ]);
    expect(search([c], 'aaaa').isEmpty, isTrue);
  });
}
