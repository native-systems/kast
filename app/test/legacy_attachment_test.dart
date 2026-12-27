// An attachment held by a web server its sender chose, as before relays:
// it is shown for what it is, and the phone never goes there.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';

import 'session_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an attachment at a web address is taken, and never fetched', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kast/native'),
          (call) async => call.method == 'trafficBytes' ? 0 : null,
        );
    // Any connection the engine opens would be seen here
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var asked = 0;
    server.listen((r) {
      asked++;
      r.response.close();
    });
    addTearDown(() => server.close(force: true));

    final secret = 's' * 43;
    final maya =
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
          ..session = anySession();
    final engine = ChatEngine()
      ..phase = EnginePhase.ready
      ..conversations.add(maya);

    for (final kind in ['img', 'file']) {
      await engine.receive(
        maya,
        jsonDecode(
          jsonEncode({
            'seq': kind == 'img' ? 1 : 2,
            'ts': DateTime.now().millisecondsSinceEpoch,
            'text': '',
            'm': {
              't': kind,
              'f': 'a.bin',
              'u': 'http://127.0.0.1:${server.port}/x/${'ab' * 16}',
              'k': base64.encode(List.filled(32, 1)),
              'n': base64.encode(List.filled(24, 2)),
              's': 1000,
            },
          }),
        ) as Map<String, dynamic>,
      );
    }
    expect(maya.messages, hasLength(2));
    for (final m in maya.messages) {
      expect(m.legacyHeld, isTrue);
      expect(m.mediaHost, '127.0.0.1');
      await engine.fetchMedia(m);
      expect(m.fetching, isFalse);
      expect(m.fetchFailed, isFalse);
      expect(m.onDisk, isNull);
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(asked, 0);
  });
}
