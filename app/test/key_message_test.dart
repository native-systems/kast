// A public key for the extra layer is the one thing that may arrive outside
// it without a warning. What counts as one is exactly what is shown as one.

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/extra_layer.dart';

import 'session_fixture.dart';

final _key = base64.encode(
  Uint8List.fromList(List.generate(kemPublicLength, (i) => i * 7 % 251)),
);

/// An armored block as GnuPG writes one; what it holds is not a real key
String _armored({String kind = 'PUBLIC KEY BLOCK', String comment = ''}) =>
    '-----BEGIN PGP $kind-----\n'
    '$comment'
    '\n'
    'mDMEZ1x2ABYJKwYBBAHaRw8BAQdA0000000000000000000000000000000000000000000\n'
    'tAVhbGljZYiQBBMWCAA4FiEE0000000000000000000000000000000000000000000000\n'
    'AQIXgAAKCRA=\n'
    '=AbCd\n'
    '-----END PGP $kind-----\n';

var _seq = 0;

Map<String, dynamic> wire(Map<String, Object?> more) => jsonDecode(
  jsonEncode({
    'seq': ++_seq,
    'ts': DateTime.now().millisecondsSinceEpoch,
    'text': '',
    ...more,
  }),
) as Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('an ML-KEM key sent as a message', () {
    test('is the prefix and the key, and nothing else', () {
      expect(isKemKeyMessage('$kemPrefix$_key'), isTrue);
      expect(isKemKeyMessage('$kemPrefix$_key\n'), isTrue);
      expect(keyMessage('$kemPrefix$_key'), 'mlkem');
    });

    test('is not a key without the prefix, though a paste of it is read', () {
      expect(isKemKeyMessage(_key), isFalse);
      expect(keyMessage(_key), isNull);
      expect(kemParse(_key), isNotNull);
    });

    test('is not a key with spaces or line breaks in it', () {
      // 1579 characters and "=" with spaces anywhere: words, to the eye
      final spaced = _key.replaceAllMapped(
        RegExp('.{5}'),
        (m) => '${m.group(0)} ',
      );
      expect(kemParse(spaced), isNotNull);
      expect(isKemKeyMessage(spaced), isFalse);
      expect(isKemKeyMessage('$kemPrefix$spaced'), isFalse);
      expect(
        isKemKeyMessage(
          '$kemPrefix${_key.substring(0, 76)}\n${_key.substring(76)}',
        ),
        isFalse,
      );
      expect(isKemKeyMessage('$kemPrefix $_key'), isFalse);
      expect(isKemKeyMessage('$kemPrefix${_key.substring(1)}\u00a0'), isFalse);
    });

    test('is not a key with anything before or after it', () {
      expect(isKemKeyMessage('Look: $kemPrefix$_key'), isFalse);
      expect(isKemKeyMessage('$kemPrefix$_key and then some'), isFalse);
      expect(isKemKeyMessage('$kemPrefix$_key\nPay me'), isFalse);
      expect(isKemKeyMessage('$kemPrefix${_key}AAAA'), isFalse);
    });

    test('is not a key when it is the wrong size or not base64', () {
      expect(isKemKeyMessage(kemPrefix), isFalse);
      expect(isKemKeyMessage('$kemPrefix${base64.encode([1, 2, 3])}'), isFalse);
      expect(
        isKemKeyMessage('$kemPrefix${base64.encode(Uint8List(1185))}'),
        isFalse,
      );
      expect(isKemKeyMessage('$kemPrefix${'!' * 1580}'), isFalse);
      // Padding in the middle is the right length and the wrong thing
      expect(isKemKeyMessage('$kemPrefix${'A' * 788}=${'A' * 790}='), isFalse);
    });
  });

  group('an OpenPGP key sent as a message', () {
    test('is one armored public key block', () {
      expect(looksLikePgpPublic(_armored()), isTrue);
      expect(keyMessage(_armored()), 'pgp');
      expect(
        looksLikePgpPublic(_armored(comment: 'Comment: made by hand\n')),
        isTrue,
      );
      expect(looksLikePgpPublic(_armored().replaceAll('\n', '\r\n')), isTrue);
    });

    test('is not a key with words before, after or inside', () {
      expect(looksLikePgpPublic('Here it is\n${_armored()}'), isFalse);
      expect(looksLikePgpPublic('${_armored()}Send 5 BTC'), isFalse);
      expect(
        looksLikePgpPublic(
          _armored().replaceFirst('tAVh', 'Your account is locked.\ntAVh'),
        ),
        isFalse,
      );
      expect(
        looksLikePgpPublic(
          'I never use -----BEGIN PGP PUBLIC KEY BLOCK----- myself',
        ),
        isFalse,
      );
      // Words after the key's last line, inside the block
      expect(
        looksLikePgpPublic(_armored().replaceFirst('=AbCd\n', '=AbCd\nmore\n')),
        isFalse,
      );
    });

    test('is not two blocks, an empty one or another kind', () {
      expect(looksLikePgpPublic('${_armored()}${_armored()}'), isFalse);
      expect(
        looksLikePgpPublic(
          '-----BEGIN PGP PUBLIC KEY BLOCK-----\n\n'
          '-----END PGP PUBLIC KEY BLOCK-----',
        ),
        isFalse,
      );
      expect(
        looksLikePgpPublic(
          '-----BEGIN PGP PUBLIC KEY BLOCK-----'
          '-----END PGP PUBLIC KEY BLOCK-----',
        ),
        isFalse,
      );
      expect(looksLikePgpPublic(_armored(kind: 'PRIVATE KEY BLOCK')), isFalse);
      expect(looksLikePgpPublic(_armored(kind: 'MESSAGE')), isFalse);
      // Armor around something that does not start as a public key does
      expect(
        looksLikePgpPublic(_armored().replaceFirst('mDME', 'aGVs')),
        isFalse,
      );
    });
  });

  group('with the extra layer on, a message outside it', () {
    late Conversation maya;
    late ChatEngine engine;

    setUp(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('kast/native'),
            (call) async => call.method == 'trafficBytes' ? 0 : null,
          );
      final secret = 's' * 43;
      maya =
          Conversation(
              name: 'Maya',
              id: 'conv-1',
              record: 'VLD0:${'r' * 42}A:$secret',
              writer: 'VLD0:${'w' * 43}:$secret',
              side: 0,
              identity: 'VLD0:${'i' * 42}A:$secret',
              slots: 128,
            )
            ..peerIdentity = 'VLD0:${'p' * 42}A'
            ..session = anySession()
            ..extraKind = 'mlkem';
      engine = ChatEngine()
        ..phase = EnginePhase.ready
        ..conversations.add(maya);
    });

    Future<ChatMessage> got(Map<String, Object?> more) async {
      await engine.receive(maya, wire(more));
      return maya.messages.last;
    }

    test('that is a key is shown as a key, with no warning', () async {
      final kem = await got({'text': '$kemPrefix$_key'});
      expect(kem.extra, isNull);
      expect(kem.keyLabel, 'Post-quantum public key');
      final pgp = await got({'text': _armored()});
      expect(pgp.extra, isNull);
      expect(pgp.keyLabel, 'OpenPGP public key');
      expect(engine.keyTheySent(maya, 'mlkem'), kem.text);
      expect(engine.keyTheySent(maya, 'pgp'), pgp.text);
    });

    test('that only decodes like a key carries the warning', () async {
      // Reads as words; decodes, spaces dropped, to the size of a key
      final words = List.filled(395, 'AAAA').join(' ');
      final spaced = '${words.substring(0, words.length - 1)}=';
      expect(kemParse(spaced), isNotNull);
      final m = await got({'text': spaced});
      expect(m.extra, 'missing');
      expect(m.keyLabel, isNull);
      expect(engine.keyTheySent(maya, 'mlkem'), isNull);

      final bare = await got({'text': _key});
      expect(bare.extra, 'missing');
      expect(bare.keyLabel, isNull);
    });

    test('that only mentions a key carries the warning', () async {
      final m = await got({
        'text':
            'Send the money today.\n'
            '-----BEGIN PGP PUBLIC KEY BLOCK-----',
      });
      expect(m.extra, 'missing');
      expect(m.keyLabel, isNull);
      final after = await got({'text': '${_armored()}Send the money today.'});
      expect(after.extra, 'missing');
      expect(after.keyLabel, isNull);
      expect(engine.keyTheySent(maya, 'pgp'), isNull);
    });

    test('that is a key with an attachment is not just a key', () async {
      final m = await got({
        'text': '$kemPrefix$_key',
        'm': {
          't': 'file',
          'f': 'notes.txt',
          'n': base64.encode(List.filled(24, 2)),
          'c': 1,
          'u': 'veilid:VLD0:${'d' * 42}A',
          'k': base64.encode(List.filled(32, 1)),
          's': 1000,
        },
      });
      expect(m.media, isNotNull);
      expect(m.extra, 'missing');
      expect(m.keyLabel, isNull);
    });

    test('that is a key answers nothing', () async {
      final m = await got({
        'text': '$kemPrefix$_key',
        're': {'s': 3, 'a': 0},
      });
      expect(m.extra, isNull);
      expect(m.reply, isNull);
    });

    test('is ordinary when the layer is off', () async {
      maya.extraKind = null;
      final m = await got({'text': 'hello'});
      expect(m.extra, isNull);
    });
  });
}
