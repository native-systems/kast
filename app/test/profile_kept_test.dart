// The profile is sealed with a key in the phone's key store. When that
// fails the app goes on, and says so: nothing about it is silent.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ChatEngine engine;
  // What the key store does: null to fail, or a function over the bytes
  Uint8List? Function(Uint8List)? seal;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kast-profile');
    seal = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('kast/native'), (
          call,
        ) async {
          final data = (call.arguments as Map?)?['data'] as Uint8List?;
          switch (call.method) {
            case 'sealProfile':
              if (seal == null) throw PlatformException(code: 'keystore');
              return seal!(data!);
            case 'openProfile':
              return Uint8List.fromList(data!.reversed.toList());
            case 'trafficBytes':
              return 0;
          }
          return null;
        });
    engine = ChatEngine()
      ..phase = EnginePhase.ready
      ..profileDirectory = dir;
  });

  tearDown(() => dir.deleteSync(recursive: true));

  File plain() => File('${dir.path}/kast_profile_v3.json');
  File sealed() => File('${dir.path}/kast_profile_v4.bin');
  Uint8List reversed(Uint8List b) => Uint8List.fromList(b.reversed.toList());

  test('sealed: no warning, and no unencrypted file', () async {
    seal = reversed;
    await engine.writeProfile();
    expect(engine.profileKept, ProfileKept.encrypted);
    expect(engine.profileWarning, isNull);
    expect(sealed().existsSync(), isTrue);
    expect(plain().existsSync(), isFalse);
  });

  test('sealing fails on the first save: stored, and said', () async {
    var told = 0;
    engine.addListener(() => told++);
    await engine.writeProfile();
    expect(engine.profileKept, ProfileKept.plain);
    expect(engine.profileWarning, contains('without encryption'));
    expect(told, greaterThan(0));
    expect(jsonDecode(plain().readAsStringSync()), isA<Map>());
    expect(sealed().existsSync(), isFalse);

    // The key store comes back: sealed, the plain file gone, warning gone
    seal = reversed;
    await engine.writeProfile();
    expect(engine.profileWarning, isNull);
    expect(sealed().existsSync(), isTrue);
    expect(plain().existsSync(), isFalse);
  });

  test('sealing fails later: the sealed file stays, and it is said', () async {
    seal = reversed;
    await engine.writeProfile();
    final before = sealed().readAsBytesSync();
    seal = null;
    engine.myName = 'Changed';
    await engine.writeProfile();
    expect(engine.profileKept, ProfileKept.unsaved);
    expect(engine.profileWarning, contains('could not be saved'));
    expect(sealed().readAsBytesSync(), before);
    expect(plain().existsSync(), isFalse);
  });

  test('a key store that answers with nothing counts as failing', () async {
    seal = (_) => null;
    await engine.writeProfile();
    expect(engine.profileKept, ProfileKept.plain);
  });

  test('the failure reaches the system log only when that is on', () async {
    final printed = <String>[];
    final old = debugPrint;
    debugPrint = (String? m, {int? wrapWidth}) => printed.add(m ?? '');
    try {
      await engine.writeProfile();
    } finally {
      debugPrint = old;
    }
    // Under test kDebugMode is on, so the line is printed: what is checked
    // is that it went through the one gate, the engine's own log
    expect(
      engine.log.any((l) => l.startsWith('profile not encrypted')),
      isTrue,
    );
    expect(printed.where((l) => !l.startsWith('[kast] ')), isEmpty);
  });
}
