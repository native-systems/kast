// Two apps that talk over a stand-in for the network, with Veilid's own
// cryptography: how they agree on keys, and what happens when one is lost.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/ratchet_crypto.dart';
import 'package:kast_app/wire.dart';
import 'package:veilid/veilid.dart';

/// The records of everyone, in memory
class _Net implements VeilidRoutingContext {
  final Map<String, Map<int, Uint8List>> records = {};

  /// Writes that fail before one goes through again
  int failing = 0;

  Map<int, Uint8List> _of(RecordKey key) => records['$key']!;

  @override
  Future<DHTRecordDescriptor> createDHTRecord(
    CryptoKind kind,
    DHTSchema schema, {
    KeyPair? owner,
  }) async {
    final pair = await Veilid.instance.generateKeyPair(kind);
    final other = await Veilid.instance.generateKeyPair(kind);
    // A record key has the form of a public key, with a secret after it
    final key = RecordKey.fromString(
      '${pair.key}:${other.key.toString().split(':').last}',
    );
    records['$key'] = {};
    return DHTRecordDescriptor(
      key: key,
      owner: pair.key,
      schema: schema,
      ownerSecret: pair.secret,
    );
  }

  @override
  Future<DHTRecordDescriptor> openDHTRecord(
    RecordKey key, {
    KeyPair? writer,
    OpenDHTRecordOptions? options,
  }) async {
    _of(key);
    final pair = await Veilid.instance.generateKeyPair(cryptoKindVLD0);
    return DHTRecordDescriptor(
      key: key,
      owner: pair.key,
      schema: const DHTSchema.dflt(oCnt: 128),
    );
  }

  @override
  Future<ValueData?> getDHTValue(
    RecordKey key,
    int subkey, {
    bool forceRefresh = false,
  }) async {
    final data = _of(key)[subkey];
    return data == null ? null : ValueData(seq: 1, data: data, writer: _who);
  }

  @override
  Future<ValueData?> setDHTValue(
    RecordKey key,
    int subkey,
    Uint8List data, {
    SetDHTValueOptions? options,
  }) async {
    if (failing > 0) {
      failing--;
      throw StateError('no network');
    }
    if (data.length > (1 << 20) ~/ 129 - 64) throw StateError('too large');
    _of(key)[subkey] = data;
    return null;
  }

  @override
  Future<bool> watchDHTValues(
    RecordKey key, {
    List<ValueSubkeyRange>? subkeys,
    Timestamp? expiration,
    int? count,
  }) async => true;

  @override
  Future<bool> flushDHTRecord(RecordKey key, {Duration? timeout}) async => true;

  @override
  Future<void> closeDHTRecord(RecordKey key) async {}

  @override
  Future<void> deleteDHTRecord(RecordKey key) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

final _who = PublicKey.fromString('VLD0:${'p' * 42}A');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late VeilidCryptoSystem cs;
  late _Net net;
  late ChatEngine ann;
  late ChatEngine ben;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('kast-keys');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kast/native'),
          (_) async => null,
        );
    Veilid.instance.initializeVeilidCore(
      const VeilidFFIConfig(
        logging: VeilidFFIConfigLogging(
          terminal: VeilidFFIConfigLoggingTerminal(
            enabled: false,
            level: VeilidConfigLogLevel.error,
          ),
          api: VeilidFFIConfigLoggingApi(
            enabled: false,
            level: VeilidConfigLogLevel.error,
          ),
        ),
      ).toJson(),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    final config = await getDefaultVeilidConfig(
      isWeb: false,
      programName: 'kast-test',
    );
    // Started for its cryptography, and never attached to the network
    (await Veilid.instance.startupVeilidCore(
      config.copyWith(
        protectedStore: config.protectedStore.copyWith(
          allowInsecureFallback: true,
          alwaysUseInsecureStorage: true,
          directory: '${dir.path}/protected',
        ),
        tableStore: config.tableStore.copyWith(directory: '${dir.path}/table'),
      ),
    )).listen((_) {});
    cs = await Veilid.instance.getCryptoSystem(cryptoKindVLD0);
  });

  tearDownAll(() async {
    await Veilid.instance.shutdownVeilidCore();
    await dir.delete(recursive: true);
  });

  /// Ann invites Ben, who accepts
  setUp(() async {
    net = _Net();
    ChatEngine engine(String name) {
      final own = Directory('${dir.path}/$name')..createSync();
      return ChatEngine()..runOn(net, cs, own);
    }

    ann = engine('ann');
    ben = engine('ben');
    final code = await ann.createInvite('Ben');
    await ben.acceptInvite('Ann', code);
    await ann.catchUp();
    await ben.catchUp();
  });

  Conversation of(ChatEngine e) => e.conversations.single;
  Future<void> say(ChatEngine e, String text) => e.send(of(e), text);

  /// What came in, a message that could not be read as '?'
  List<String> heard(ChatEngine e) => [
    for (final m in of(e).messages)
      if (!m.mine) m.extra == 'unreadable' ? '?' : m.text,
  ];

  Future<void> settle() async {
    for (var i = 0; i < 4; i++) {
      await ann.catchUp();
      await ben.catchUp();
    }
    expect(of(ann).session!.epoch, of(ben).session!.epoch);
    expect(of(ann).answer, isNull);
    expect(of(ben).answer, isNull);
    expect(of(ann).again, isEmpty);
    expect(of(ben).again, isEmpty);
  }

  test(
    'an invite ends in keys on both sides, and either writes first',
    () async {
      expect(of(ann).ready && of(ben).ready, isTrue);
      expect(of(ann).answer, isNull);
      expect(of(ben).answer, isNull);
      expect(of(ann).safetyCode, of(ben).safetyCode);
      await say(ann, 'one');
      await say(ben, 'two');
      await settle();
      await say(ben, 'three');
      await say(ann, 'four');
      await settle();
      expect(heard(ben), ['one', 'four']);
      expect(heard(ann), ['two', 'three']);
    },
  );

  test('messages sent at the same time keep their order and arrive', () async {
    await Future.wait([for (var i = 0; i < 12; i++) say(ann, 'a$i')]);
    await Future.wait([for (var i = 0; i < 12; i++) say(ben, 'b$i')]);
    await settle();
    expect(heard(ben), [for (var i = 0; i < 12; i++) 'a$i']);
    expect(heard(ann), [for (var i = 0; i < 12; i++) 'b$i']);
  });

  test(
    'a stored message shows its place and nothing of what it says',
    () async {
      await say(ann, 'yes');
      await say(ann, 'yes');
      final stored = [
        for (final record in net.records.values)
          for (final e in record.entries)
            if (e.key > 0 && e.key < 128) utf8.decode(e.value),
      ];
      expect(stored, hasLength(2));
      expect(stored.first, isNot(stored.last));
      expect((jsonDecode(stored.first) as Map).keys, [
        'e',
        'k',
        'f',
        'q',
        'n',
        's',
        'b',
      ]);
    },
  );

  test(
    'a recorded message does not open for whoever takes the phone',
    () async {
      await say(ann, 'before');
      // As someone recorded it on its way
      final recorded = Envelope.decode(net.records[of(ann).record]![1]!)
          .message;
      Future<void> steal() async {
        final kept = [of(ben).session!, ...of(ben).pastSessions];
        for (final session in kept) {
          final (_, plain) = await session.open(
            VeilidRatchet(cs),
            conversation: of(ben).id,
            side: 0,
            message: recorded,
          );
          expect(utf8.decode(plain), contains('before'));
        }
      }

      // Until Ben has read it, his phone has to be able to
      await steal();
      await settle();
      expect(heard(ben), ['before']);
      await expectLater(steal(), throwsA(anything));
      await say(ben, 'answer');
      await settle();
      await expectLater(steal(), throwsA(anything));
    },
  );

  test('the app goes on where it was after it is started again', () async {
    await say(ann, 'one');
    await settle();
    await ann.startAgain(fromBackup: false);
    await ben.startAgain(fromBackup: false);
    await settle();
    await say(ann, 'two');
    await say(ben, 'three');
    await settle();
    expect(heard(ben), ['one', 'two']);
    expect(heard(ann), ['three']);
  });

  test('a restored backup holds no keys, and new ones are agreed on', () async {
    await say(ann, 'one');
    await say(ben, 'two');
    await settle();
    final before = of(ben).session!.epoch;
    await ben.startAgain(fromBackup: true);
    expect(of(ben).session, isNull);
    expect(of(ben).ready, isFalse);
    // Written while Ben's phone was lost: Ann cannot know yet
    await say(ann, 'three');
    await say(ann, 'four');
    // Ben can write as soon as he is back, before Ann has looked
    await ben.catchUp();
    expect(of(ben).ready, isTrue);
    await say(ben, 'back');
    await settle();
    expect(of(ben).session!.epoch, greaterThan(before));
    expect(heard(ann), ['two', 'back']);
    expect(heard(ben), ['one', 'three', 'four']);
    await say(ann, 'five');
    await settle();
    expect(heard(ben).last, 'five');
  });

  test('both restore a backup at the same time', () async {
    await say(ann, 'one');
    await settle();
    await ann.startAgain(fromBackup: true);
    await ben.startAgain(fromBackup: true);
    await settle();
    await say(ann, 'two');
    await say(ben, 'three');
    await settle();
    expect(heard(ben), ['one', 'two']);
    expect(heard(ann), ['three']);
  });

  test('a backup from before the invite was accepted still leads to a '
      'conversation', () async {
    net.records.clear();
    ann.conversations.clear();
    ben.conversations.clear();
    final code = await ann.createInvite('Ben');
    await ben.acceptInvite('Ann', code);
    // Ben answered an offer whose secret half Ann has lost
    await ann.startAgain(fromBackup: true);
    await say(ben, 'hello?');
    await settle();
    await say(ann, 'hello');
    await settle();
    expect(heard(ann), ['hello?']);
    expect(heard(ben), ['hello']);
  });

  test('what was interrupted while new keys took over is done later', () async {
    await say(ann, 'one');
    await settle();
    await ben.startAgain(fromBackup: true);
    await say(ann, 'two');
    await say(ann, 'three');
    await ben.catchUp();
    // Ann follows, and loses the network with her messages half stored
    net.failing = 1;
    await ann.catchUp();
    expect(of(ann).again, isNotEmpty);
    await ben.catchUp();
    expect(heard(ben), ['one']);
    await ann.startAgain(fromBackup: false);
    await settle();
    expect(heard(ben), ['one', 'two', 'three']);
  });

  test('a message that was tampered with is not taken', () async {
    await say(ann, 'one');
    final record = net.records[of(ann).record]!;
    final j = jsonDecode(utf8.decode(record[1]!)) as Map<String, dynamic>;
    record[1] = utf8.encode(jsonEncode({...j, 'f': 1, 'e': j['e'] + 1}));
    await say(ann, 'two');
    await settle();
    expect(heard(ben), ['?', 'two']);
  });

  test('a conversation of an earlier version is kept, and no more', () async {
    await say(ann, 'one');
    await settle();
    final j = of(ben).toJson()..remove('keys');
    final old = ChatEngine()
      ..runOn(net, cs, Directory('${dir.path}/old')..createSync());
    await File('${dir.path}/old/profile.json').writeAsString(
      jsonEncode({
        'fmt': 2,
        'contacts': [j],
      }),
    );
    await old.startAgain(fromBackup: false);
    await old.catchUp();
    expect(heard(old), ['one']);
    expect(of(old).outdated, isTrue);
    expect(of(old).open || of(old).ready, isFalse);
  });
}
