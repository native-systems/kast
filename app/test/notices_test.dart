import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/extra_layer.dart';
import 'package:kast_app/l10n.dart';
import 'package:kast_app/notices.dart';

Notice _sample(String name) => switch (name) {
  'callLasted' => Notice.call(const Duration(minutes: 5)),
  'callCutOff' => Notice.call(const Duration(minutes: 75), cut: true),
  'pictureNotKept' => Notice(name, ['Maya', '20000', '30000']),
  _ => Notice(
    name,
    ['Maya', 'relay.example.org'].sublist(0, Notice.count(name)),
  ),
};

ChatMessage _saved(String text, {Object? n}) => ChatMessage.fromJson({
  'mine': false,
  'seq': 0,
  'ts': 1,
  'text': text,
  'ev': true,
  'n': ?n,
});

void main() {
  setUp(() => useLanguage('en'));
  tearDown(() => useLanguage('en'));

  test('a notice reads in the language in use, also once saved', () {
    for (final name in Notice.names) {
      final m = ChatMessage(
        mine: false,
        seq: 0,
        ts: 1,
        event: true,
        notice: _sample(name),
      );
      useLanguage('en');
      final english = m.text;
      final again = ChatMessage.fromJson(m.toJson());
      useLanguage('ja');
      expect(m.text, isNot(english), reason: name);
      expect(again.text, m.text, reason: name);
      expect(again.summary, m.text, reason: name);
    }
  });

  test('one an earlier version saved as a sentence is recognised', () {
    for (final from in languages) {
      for (final name in Notice.names) {
        useLanguage(from);
        final notice = _sample(name);
        final kept = _saved(notice.text);
        for (final to in ['en', 'ja', from]) {
          useLanguage(to);
          expect(kept.text, notice.text, reason: '$name, $from to $to');
        }
      }
    }
  });

  test('those seen in English in a Japanese app', () {
    useLanguage('ja');
    expect(_saved('Call · 5 min · cut off').text, '通話 · 5分 · 切断されました');
    expect(_saved('Missed call').text, '不在着信');
    expect(
      _saved(
        'Murky offers their relay at 10.0.0.2:8788 for pictures, files and '
        'calls. Answer in the contact details.',
      ).text,
      tr.enTheyOfferRelay('Murky', '10.0.0.2:8788'),
    );
  });

  test('what is not known is shown as it was saved', () {
    useLanguage('ja');
    expect(_saved('Something from long ago').text, 'Something from long ago');
    for (final bad in <Object>[
      'callMissed',
      <Object>[],
      ['later'],
      ['callMissed', 'x'],
      ['callLasted', 'x'],
      ['callDeclinedBy', 1],
    ]) {
      expect(_saved('As it was', n: bad).text, 'As it was', reason: '$bad');
    }
  });

  test('words a person wrote are never taken for a notice', () {
    useLanguage('ja');
    final m = ChatMessage.fromJson({
      'mine': false,
      'seq': 1,
      'ts': 1,
      'text': 'Missed call',
      'n': ['callMissed'],
    });
    expect(m.notice, isNull);
    expect(m.text, 'Missed call');
  });

  test('a public key is named in the language in use', () {
    useLanguage('ja');
    final key = ChatMessage(
      mine: false,
      seq: 1,
      ts: 1,
      text: '$kemPrefix${base64.encode(Uint8List(kemPublicLength))}',
    );
    expect(key.summary, tr.keyLabelPostQuantum);
    expect(key.summary, isNot('Post-quantum public key'));
  });
}
