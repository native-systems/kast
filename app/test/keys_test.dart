// Two apps that talk over a stand-in for the network, with Veilid's own
// cryptography: how they agree on keys, and what happens when one is lost.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/group_move.dart';
import 'package:kast_app/group_keys.dart';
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

  group('in a group', () {
    late ChatEngine cal;
    late List<ChatEngine> all;

    Conversation contact(ChatEngine e, String name) =>
        e.conversations.firstWhere((c) => !c.isGroup && c.name == name);
    Conversation trip(ChatEngine e) =>
        e.conversations.firstWhere((c) => c.isGroup);
    Future<void> tell(ChatEngine e, String text) => e.send(trip(e), text);
    List<String> read(ChatEngine e) => [
      for (final m in trip(e).messages)
        if (!m.mine && !m.event) m.extra == 'unreadable' ? '?' : m.text,
    ];
    Future<void> round([int times = 6]) async {
      for (var i = 0; i < times; i++) {
        for (final e in all) {
          await e.catchUp();
        }
      }
    }

    Future<void> join(ChatEngine e) async {
      final from = contact(e, 'Ann');
      expect(await e.joinGroup(from, from.invites.keys.single), isNull);
    }

    /// Ann has a group with Ben, and Cal is a contact of hers
    setUp(() async {
      cal = ChatEngine()
        ..runOn(net, cs, Directory('${dir.path}/cal')..createSync());
      all = [ann, ben, cal];
      final code = await ann.createInvite('Cal');
      await cal.acceptInvite('Ann', code);
      await round(3);
      await ann.createGroup('Trip', [contact(ann, 'Ben')]);
      await round(2);
      await join(ben);
      expect(trip(ben).ready, isFalse);
      await round();
      expect(trip(ben).ready, isTrue);
    });

    Future<void> addCal() async {
      await ann.inviteToGroup(trip(ann), contact(ann, 'Cal'));
      await round(2);
      await join(cal);
      await round();
      expect(trip(cal).ready, isTrue);
    }

    int newest(ChatEngine e) => trip(e).group!.keys.newest;
    void expectSettled() {
      expect({for (final e in all) newest(e)}, hasLength(1));
      expect(trip(ann).group!.keys.owed, isEmpty);
      for (final e in all) {
        expect(trip(e).group!.keys.waiting, isFalse);
      }
    }

    test('everyone reads everyone, and who joins later not what was '
        'said before', () async {
      await tell(ann, 'before');
      await tell(ben, 'also before');
      await round();
      await addCal();
      await tell(ann, 'one');
      await tell(ben, 'two');
      await tell(cal, 'three');
      await round();
      expect(read(ann), ['also before', 'two', 'three']);
      expect(read(ben), ['before', 'one', 'three']);
      expect(read(cal), unorderedEquals(['one', 'two']));
      expectSettled();
    });

    test('a message written with keys from before a join is still read by '
        'those who were there', () async {
      await ann.inviteToGroup(trip(ann), contact(ann, 'Cal'));
      await round(2);
      await join(cal);
      // Ann lets Cal in; Ben has not looked since
      await ann.catchUp();
      await ann.catchUp();
      await tell(ben, 'not for Cal');
      await round();
      await tell(ben, 'for all');
      await round();
      expect(read(ann), ['not for Cal', 'for all']);
      expect(read(cal), ['for all']);
      expectSettled();
    });

    test('keys that were used are replaced once they are old', () async {
      await round();
      final first = trip(ann).group!.keys.newest;
      ann.epochAge = -1000;
      await round();
      expect(trip(ann).group!.keys.newest, first, reason: 'nothing written');
      await tell(ben, 'one');
      await round();
      final second = trip(ann).group!.keys.newest;
      expect(second, greaterThan(first));
      await round();
      expect(trip(ann).group!.keys.newest, second, reason: 'not used since');
      expect(trip(ben).group!.keys.newest, second);
      await tell(ben, 'two');
      ann.epochAge = 24 * 3600 * 1000;
      await round();
      expect(read(ann), ['one', 'two']);
      expect(trip(ann).group!.keys.newest, second, reason: 'not old yet');
      expect(trip(ann).group!.keys.owed, isEmpty);
    });

    test('messages whose keys come later wait for them', () async {
      final keys = trip(ann).group!.keys;
      final before = keys.newest;
      keys.due = true;
      ann.epochPauseOff = true;
      await ann.catchUp();
      expect(keys.newest, greaterThan(before));
      await tell(ann, 'early');
      // Ben sees the message, and not yet what came over the conversation
      await ben.syncOnly(trip(ben));
      expect(read(ben), isEmpty);
      expect(trip(ben).group!.members.values.single.seenFloor, 0);
      await round();
      expect(read(ben), ['early']);
    });

    test('a recorded message does not open for whoever takes a phone '
        'later', () async {
      await tell(ann, 'secret');
      final recorded = GroupMessage.decode(net.records[trip(ann).record]![1]!);
      Future<String> steal(ChatEngine e) async => utf8.decode(
        await GroupKeys.fromJson(
          jsonDecode(jsonEncode(trip(e).group!.keys.toJson()))
              as Map<String, dynamic>,
        ).open(
          VeilidRatchet(cs),
          gid: trip(ann).id,
          head: headTag(trip(ann).record),
          seq: 1,
          epoch: recorded.epoch,
          writer: recorded.writer,
          first: recorded.first,
          nonce: recorded.nonce,
          body: recorded.body,
        ),
      );
      expect(await steal(ben), contains('secret'));
      await expectLater(steal(ann), throwsA(anything));
      await round();
      expect(read(ben), ['secret']);
      await expectLater(steal(ben), throwsA(anything));
    });

    test('whoever is removed reads nothing more, and the others go '
        'on', () async {
      await addCal();
      await tell(ben, 'with Ben');
      await round();
      final had = GroupKeys.fromJson(
        jsonDecode(jsonEncode(trip(ben).group!.keys.toJson()))
            as Map<String, dynamic>,
      );
      final bens = trip(ann).group!.members.values
          .firstWhere((m) => m.name == 'Ben');
      await ann.removeMember(trip(ann), bens.head);
      await round(10);
      await tell(ann, 'without Ben');
      await tell(cal, 'same here');
      await round();
      expect(read(cal), ['with Ben', 'without Ben']);
      expect(read(ann), ['with Ben', 'same here']);
      expect(read(ben), isEmpty);
      expect(had.standing(newest(ann)), EpochStanding.ahead);
      expect(newest(cal), newest(ann));
      // Someone new among those who moved
      await tell(cal, 'once more');
      await round();
      expect(read(ann).last, 'once more');
    });

    test('a member who restores a backup is given new keys', () async {
      await addCal();
      await tell(ben, 'one');
      await round();
      await ben.startAgain(fromBackup: true);
      expect(trip(ben).ready, isFalse);
      expect(jsonEncode(trip(ben).toJson()), isNot(contains('"chains"')));
      await tell(ann, 'while away');
      ann.epochPauseOff = true;
      await round(8);
      expect(trip(ben).ready, isTrue);
      await tell(ben, 'back');
      await tell(cal, 'hello Ben');
      await round();
      expect(read(ann), ['one', 'back', 'hello Ben']);
      expect(read(ben), ['?', 'hello Ben']);
      expectSettled();
    });

    test('a creator who restores a backup makes new keys', () async {
      await tell(ben, 'one');
      await round();
      await ann.startAgain(fromBackup: true);
      await tell(ben, 'while away');
      await round(8);
      await tell(ann, 'back');
      await tell(ben, 'welcome');
      await round();
      expect(read(ben), ['back']);
      expect(read(ann).first, 'one');
      expect(read(ann).last, 'welcome');
      expect(newest(ann), newest(ben));
    });

    test('keys are taken from the creator alone', () async {
      await addCal();
      final before = newest(ben);
      // Ben and Cal become contacts, and Cal sends Ben a secret of his own
      final code = await cal.createInvite('Ben');
      await ben.acceptInvite('Cal', code);
      await round(3);
      await cal.sendControl(contact(cal, 'Ben'), {
        't': 'epoch',
        'gid': trip(cal).id,
        'e': before + 1000,
        's': base64.encode(List.filled(32, 7)),
      });
      await round();
      expect(newest(ben), before);
      expect(trip(ben).group!.keys.waiting, isFalse);
    });

    test('it goes on after every phone was started again', () async {
      await addCal();
      await tell(ann, 'one');
      for (final e in all) {
        await e.startAgain(fromBackup: false);
      }
      await round();
      await tell(cal, 'two');
      await tell(ann, 'three');
      await round();
      expect(read(ben), unorderedEquals(['one', 'two', 'three']));
      expectSettled();
    });

    test('a message moved to another place or changed is not read', () async {
      await tell(ann, 'one');
      final record = net.records[trip(ann).record]!;
      record[2] = record[1]!;
      final j = jsonDecode(utf8.decode(record[1]!)) as Map<String, dynamic>;
      record[1] = utf8.encode(jsonEncode({...j, 'f': 2}));
      await round();
      expect(read(ben), isEmpty);
      record[1] = utf8.encode(jsonEncode(j));
      await round();
      expect(read(ben), ['one']);
    });
  });
}
