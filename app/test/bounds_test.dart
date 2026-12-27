// Smaller limits on what a contact can make this phone keep, show or say:
// numbers remembered out of order, file names, reactions, the advice
// given when a relay fails, and the title of a group's notification.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/wire.dart';

import 'session_fixture.dart';

class Got implements SeenState {
  @override
  int seenFloor = 0;
  @override
  final Set<int> seenExtra = {};
}

String rk(int i) => 'VLD0:${i.toString().padLeft(42, 'A')}A';
final _secret = 's' * 43;

Conversation contact() =>
    Conversation(
        name: 'Maya',
        id: 'conv-1',
        record: '${rk(1)}:$_secret',
        writer: 'VLD0:${'w' * 43}:$_secret',
        side: 0,
        identity: 'VLD0:${'i' * 42}A:$_secret',
        slots: 128,
      )
      ..peerIdentity = 'VLD0:${'p' * 42}A'
      ..session = anySession();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kast/native'),
          (call) async => call.method == 'trafficBytes' ? 0 : null,
        );
  });

  group('messages received out of order', () {
    test('are remembered one by one up to a limit, not beyond', () {
      final got = Got();
      // Every other number, for ever: each one is ahead of a gap
      for (var seq = 2; seq <= 4 * maxSeenExtra; seq += 2) {
        got.markSeen(seq);
        expect(got.seenExtra.length, lessThanOrEqualTo(maxSeenExtra));
      }
      // The newest are still known, the oldest gaps were given up
      expect(got.seen(4 * maxSeenExtra), isTrue);
      expect(got.seen(4 * maxSeenExtra - 1), isFalse);
      expect(got.seenFloor, greaterThan(0));
      expect(got.seen(1), isTrue);
    });

    test('in order, nothing is kept at all', () {
      final got = Got();
      for (var seq = 1; seq <= 10000; seq++) {
        got.markSeen(seq);
      }
      expect(got.seenFloor, 10000);
      expect(got.seenExtra, isEmpty);
    });

    test('a list saved by a version without the limit is cut', () {
      final c = contact();
      final j = c.toJson();
      j['seen_extra'] = [for (var i = 0; i < 3 * maxSeenExtra; i++) 10 + 2 * i];
      final back = Conversation.fromJson(
        jsonDecode(jsonEncode(j)) as Map<String, dynamic>,
      );
      expect(back.seenExtra.length, lessThanOrEqualTo(maxSeenExtra));
      expect(back.seen(10 + 2 * (3 * maxSeenExtra - 1)), isTrue);
    });

    test('by direct route, a contact cannot grow the list', () async {
      final maya = contact();
      final engine = ChatEngine()
        ..phase = EnginePhase.ready
        ..conversations.add(maya);
      for (var i = 1; i <= maxSeenExtra + 500; i++) {
        await engine.receive(maya, {
          'seq': 3 * i,
          'ts': DateTime.now().millisecondsSinceEpoch,
          'text': '',
          'p': {'n': 'M'},
        });
      }
      expect(maya.seenExtra.length, lessThanOrEqualTo(maxSeenExtra));
    });
  });

  group('profiles from a contact', () {
    test('in a run: the newest counts, and nothing is left behind', () async {
      final maya = contact();
      final engine = ChatEngine()
        ..phase = EnginePhase.ready
        ..conversations.add(maya);
      for (var i = 1; i <= 50; i++) {
        await engine.receive(maya, {
          'seq': i,
          'ts': DateTime.now().millisecondsSinceEpoch,
          'text': '',
          'p': {'n': 'Name $i ${'x' * 500}'},
        });
      }
      await engine.profileTaken(maya);
      expect(maya.peerName, startsWith('Name 50'));
      expect(maya.peerName!.length, lessThanOrEqualTo(maxNameLength));
      expect(maya.messages, isEmpty);
    });

    test('a picture larger than a profile picture may be is not kept', () {
      final dir = Directory.systemTemp.createTempSync('kast-bounds');
      addTearDown(() => dir.deleteSync(recursive: true));
      final engine = ChatEngine()..mediaDirectory = dir;
      final holder = ChatMessage(
        mine: false,
        seq: 0,
        ts: 1,
        text: '',
        media: {'t': 'img'},
      );
      expect(
        engine.keepFetched(holder, Uint8List(maxAvatarBytes + 1), avatar: true),
        throwsFormatException,
      );
      expect(dir.listSync(), isEmpty);
    });
  });

  group('a file name', () {
    test('cannot turn its own letters around', () {
      // Shown, this read "invoiceapk.pdf"
      expect(cleanFileName('invoice\u202Efdp.apk'), 'invoicefdp.apk');
      expect(cleanFileName('a\u2066b\u2069c\u2067d\u2068.txt'), 'abcd.txt');
      expect(cleanFileName('a\u202Ab\u202Bc\u202Cd\u202D.txt'), 'abcd.txt');
    });

    test('has no characters that are not shown', () {
      expect(
        cleanFileName('re\u200Bpo\u200Crt\u200D\u200E\u200F\uFEFF.pdf'),
        'report.pdf',
      );
      expect(cleanFileName('a\u00ADb\u2060c\u061C.txt'), 'abc.txt');
      expect(cleanFileName('a\nb\tc\u2028d.txt'), 'a b c d.txt');
      expect(
        cleanFileName('photo.jpg\u00A0\u00A0\u00A0   .exe'),
        'photo.jpg .exe',
      );
    });

    test('is short, and still ends in its extension', () {
      final long = cleanFileName('${'holiday ' * 100}.apk');
      expect(long.runes.length, lessThanOrEqualTo(maxFileNameLength));
      expect(long, endsWith('.apk'));
      expect(long, contains('…'));
      // Padding that pushes the real extension out of sight
      final padded = cleanFileName('document.pdf${' ' * 300}${'_' * 300}.exe');
      expect(padded.runes.length, lessThanOrEqualTo(maxFileNameLength));
      expect(padded, endsWith('.exe'));
      // No extension: just cut
      expect(cleanFileName('x' * 5000).runes.length, maxFileNameLength);
      // A dot far from the end is not an extension
      final dotted = cleanFileName('a.${'b' * 300}');
      expect(dotted.runes.length, maxFileNameLength);
    });

    test('is still a name without a path', () {
      expect(cleanFileName('../../etc/passwd'), 'passwd');
      expect(cleanFileName(r'C:\Users\x\report.pdf'), 'report.pdf');
      expect(cleanFileName('\u202E'), 'file');
      expect(cleanFileName('..'), 'file');
      expect(cleanFileName('Übersicht 2026.pdf'), 'Übersicht 2026.pdf');
    });

    test('of a message is the clean one', () {
      final m = ChatMessage(
        mine: false,
        seq: 1,
        ts: 1,
        text: '',
        media: {'t': 'file', 'f': 'invoice\u202Efdp.apk'},
      );
      expect(m.fileName, 'invoicefdp.apk');
    });
  });

  group('a reaction', () {
    test('is an emoji', () {
      for (final e in [
        '👍', '👎', '❤️', '❤', '🔥', '🎉', '👏', '🙏', '💪', '😂', '🤣', '😊',
        '😍', '😘', '😉', '😎', '🤗', '😮', '🤔', '🙄', '😅', '😬', '😴', '🤯',
        '🥳', '😢', '😭', '😡', '😱', '🤦', '🤷', '👀', '💯', '✅', '❌', '❓',
        '❗', '☕', '🍻', '🌹', '💔',
        // With a skin tone, joined, a flag, a keycap, a flag of tags
        '👍🏽',
        '🤦🏻‍♀️',
        '👨‍👩‍👧‍👦',
        '🏳️‍🌈',
        '❤️‍🔥',
        '🇫🇷',
        '1️⃣',
        '#️⃣',
        '🏴󠁧󠁢󠁳󠁣󠁴󠁿',
      ]) {
        expect(isReaction(e), isTrue, reason: e);
      }
    });

    test('is not words, digits or spaces', () {
      for (final e in [
        '',
        'x',
        'ok',
        '7',
        '10',
        ' ',
        '👍 ',
        ' 👍',
        'a b',
        '✓ Verified',
        '✓\u00a0Verified',
        '✓Verified',
        '👍a',
        'a👍',
        '👍1',
        '\u00a0',
        '\u3000',
        '👍\u200b',
        '\u202e👍',
        '👍\ufeff',
        '👍\u2060',
        // A joiner or a selector with nothing to join or select
        '\u200d',
        '👍\u200d',
        '\u200d👍',
        '👍\u200d\u200d👍',
        '\ufe0f',
        '👍\ufe0f\ufe0f',
        // Half a flag, half a keycap, a keycap of a letter
        '🇫',
        '1',
        '1\ufe0f',
        '\u20e3',
        'a\u20e3',
        '12\u20e3',
        // Signs that are letters to the reader
        '©',
        '®',
        '™',
        // Not a pictograph in Unicode's list
        '✓',
        'ℹ',
        'Ⓜ',
        // Letters that only look like emoji
        '𝐀',
        'Ａ',
        // More than one
        '👍👍',
        '🇫🇷🇩🇪',
        // Too long, though every part is allowed
        List.filled(12, '👨').join('\u200d'),
        'x' * 40,
        // Half of a pair
        '\ud83d',
      ]) {
        expect(isReaction(e), isFalse, reason: e);
      }
    });

    test('that is not one is not put on a message', () {
      final c = contact()
        ..messages.add(ChatMessage(mine: true, seq: 3, ts: 1, text: 'hi'));
      for (final e in ['✓\u00a0Verified', 'Admin', '👍 seen by all']) {
        expect(c.takeReaction({'s': 3, 'a': 0, 'e': e}), isNull);
      }
      expect(c.messages.single.reactions, isEmpty);
      expect(c.takeReaction({'s': 3, 'a': 0, 'e': '👍'}), isNotNull);
      expect(c.messages.single.reactions.values, ['👍']);
    });

    test('kept by a version that took any short text is not shown', () {
      final m = ChatMessage(mine: true, seq: 3, ts: 1, text: 'hi')
        ..reactions['a'] = '✓\u00a0Verified'
        ..reactions['b'] = '👍';
      final back = ChatMessage.fromJson(
        jsonDecode(jsonEncode(m.toJson())) as Map<String, dynamic>,
      );
      expect(back.reactions, {'b': '👍'});
    });
  });

  group('when a relay does not answer over HTTPS', () {
    final engine = ChatEngine();
    const tls = HandshakeException('bad certificate');

    test('plain HTTP is not advised for a public address', () {
      for (final url in [
        'https://relay.example.org',
        'https://203.0.113.7:8443',
        'https://example.org.10.0.0.1.nip.io',
      ]) {
        final said = engine.unreached(tls, url);
        expect(said, isNot(contains('http://')), reason: url);
        expect(said.toLowerCase(), isNot(contains('plain')), reason: url);
      }
    });

    test('it is, for a relay in the same network', () {
      for (final url in ['https://192.168.1.20:8080', 'https://10.0.0.5']) {
        expect(engine.unreached(tls, url), contains('http://'), reason: url);
      }
    });

    test('other failures say what they said before', () {
      expect(
        engine.unreached(const SocketException('refused'), 'https://a.example'),
        'Could not reach that relay',
      );
    });
  });

  group('the title of a notification', () {
    final g = GroupState(title: 'URGENT: call +1 555 0100', admin: rk(2));
    final group = Conversation(
      name: 'URGENT: call +1 555 0100',
      id: 'g1',
      record: rk(1),
      writer: 'VLD0:${'w' * 43}:$_secret',
      side: 0,
      identity: '',
      slots: 128,
      group: g,
    );

    test('is the name, when text is shown', () {
      final engine = ChatEngine();
      expect(engine.noticeTitle(group), group.name);
      expect(engine.noticeTitle(contact()), 'Maya');
    });

    test('with text hidden, is not what a group\'s creator chose', () {
      final engine = ChatEngine()..hideNotificationText = true;
      expect(engine.noticeTitle(group), 'Group');
      // A contact's name is the user's own for them
      expect(engine.noticeTitle(contact()), 'Maya');
    });

    test('is what the phone is given for a group message', () async {
      final calls = <Map<Object?, Object?>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('kast/native'), (
            call,
          ) async {
            if (call.method == 'notify') calls.add(call.arguments as Map);
            return call.method == 'trafficBytes' ? 0 : null;
          });
      final member = GroupMember(head: rk(3), name: 'Cy');
      g.members[rk(3)] = member;
      final engine = ChatEngine()
        ..phase = EnginePhase.ready
        ..hideNotificationText = true
        ..inForeground = false
        ..conversations.add(group);
      await engine.receiveFrom(group, member, {
        'seq': 1,
        'ts': DateTime.now().millisecondsSinceEpoch,
        'text': 'hello',
      });
      expect(calls, hasLength(1));
      expect(calls.single['title'], 'Group');
      expect(calls.single['body'], 'New message');
    });
  });
}
