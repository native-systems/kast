// Two apps that talk over a stand-in for the network, with Veilid's own
// cryptography: how they agree on keys, and what happens when one is lost.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/group_keys.dart';
import 'package:kast_app/ratchet_crypto.dart';
import 'package:kast_app/wire.dart';
import 'package:veilid/veilid.dart';

/// The records of everyone, in memory
class _Net implements VeilidRoutingContext {
  final Map<String, Map<int, Uint8List>> records = {};

  /// Writes that fail before one goes through again
  int failing = 0;

  /// How many went through
  int writes = 0;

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
    if (data.length > (1 << 20) ~/ 128 - 64) throw StateError('too large');
    writes++;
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
    GroupKeys keys(ChatEngine e) => trip(e).group!.keys;
    GroupMember member(ChatEngine e, ChatEngine of) =>
        trip(e).group!.withTag(trip(of).group!.me)!;
    Future<void> tell(ChatEngine e, String text) => e.send(trip(e), text);
    List<String> read(ChatEngine e) => [
      for (final m in trip(e).messages)
        if (!m.mine && !m.event) m.extra == 'unreadable' ? '?' : m.text,
    ];
    List<String> events(ChatEngine e) => [
      for (final m in trip(e).messages)
        if (m.event) m.text,
    ];

    /// Those in [who], or everyone, look at the network a few times
    Future<void> round([int times = 4, List<ChatEngine>? who]) async {
      for (var i = 0; i < times; i++) {
        for (final e in who ?? all) {
          await e.catchUp();
        }
      }
    }

    Future<void> join(ChatEngine e, String by) async {
      final from = contact(e, by);
      expect(await e.joinGroup(from, from.invites.keys.single), isNull);
    }

    /// Everyone in [who] has everyone's newest keys and the same list, and
    /// nothing is left to be handed over or written
    Future<void> expectSettled([List<ChatEngine>? who]) async {
      final them = who ?? all;
      for (final e in them) {
        final g = trip(e).group!;
        expect(g.members, hasLength(them.length - 1));
        expect(g.stale, isFalse);
        for (final o in them) {
          if (identical(o, e)) continue;
          expect(g.keys.got[trip(o).group!.me], keys(o).epoch);
          expect(member(e, o).head, trip(o).record);
        }
        expect(utf8.decode(g.keys.boxes(1 << 20)), '{}');
      }
      expect({
        for (final e in them)
          trip(e).group!.roster!
              .digest(trip(e).group!.headsWith(trip(e).record)),
      }, hasLength(1));
      // and it stays like that: they do not keep each other busy
      final before = net.writes;
      await round(2, them);
      expect(net.writes, before);
    }

    /// Two who are not yet contacts
    Future<void> meet(
      ChatEngine a,
      String nameOfB,
      ChatEngine b,
      String nameOfA,
    ) async {
      final code = await a.createInvite(nameOfB);
      await b.acceptInvite(nameOfA, code);
      await round(3, [a, b]);
    }

    /// Ann has a group with Ben, and Cal is a contact of hers
    setUp(() async {
      cal = ChatEngine()
        ..runOn(net, cs, Directory('${dir.path}/cal')..createSync());
      all = [ann, ben, cal];
      await meet(ann, 'Cal', cal, 'Ann');
      await ann.createGroup('Trip', [contact(ann, 'Ben')]);
      expect(trip(ann).ready, isTrue);
      await round(2);
      await join(ben, 'Ann');
      expect(trip(ben).ready, isFalse);
      await round();
      expect(trip(ben).ready, isTrue);
    });

    Future<void> addCal() async {
      await ann.inviteToGroup(trip(ann), contact(ann, 'Cal'));
      await round(2);
      await join(cal, 'Ann');
      await round();
      expect(trip(cal).ready, isTrue);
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
      expect(
        trip(ben).reached(trip(ben).messages.lastWhere((m) => m.mine)),
        isTrue,
      );
      await expectSettled();
    });

    test('who has just joined writes without the others being there', () async {
      await ann.inviteToGroup(trip(ann), contact(ann, 'Cal'));
      await round(2);
      await join(cal, 'Ann');
      // Ben is away all this time
      await round(3, [ann, cal]);
      expect(trip(cal).ready, isTrue);
      await tell(cal, 'hello Ben');
      // Now Ben is there, and nobody else
      await round(2, [ben]);
      expect(read(ben), ['hello Ben']);
      await tell(ben, 'hello Cal');
      await round(2, [cal]);
      expect(read(cal), ['hello Cal']);
      await round();
      await expectSettled();
    });

    test('keys are renewed without the creator', () async {
      await addCal();
      await round();
      final others = [ben, cal];
      final before = [for (final e in others) keys(e).epoch];
      final offers = [for (final e in others) keys(e).offer!.public];
      for (final e in others) {
        await tell(e, 'one');
        e.epochAge = -1000;
      }
      await round(1, others);
      for (final e in others) {
        e.epochAge = 24 * 3600 * 1000;
      }
      await round(3, others);
      for (var i = 0; i < 2; i++) {
        expect(keys(others[i]).epoch, greaterThan(before[i]));
        expect(keys(others[i]).offer!.public, isNot(offers[i]));
      }
      await tell(ben, 'two');
      await tell(cal, 'two');
      await round(2, others);
      expect(read(ben), ['one', 'two']);
      expect(read(cal), ['one', 'two']);
      // Ann was away, and reads all of it
      await round(1, [ann]);
      expect(read(ann), unorderedEquals(['one', 'one', 'two', 'two']));
      await round();
      await expectSettled();
    });

    test('an admin invites and removes while the creator is away', () async {
      final dee = ChatEngine()
        ..runOn(net, cs, Directory('${dir.path}/dee')..createSync());
      await addCal();
      await meet(ben, 'Dee', dee, 'Ben');
      // Not before he is one
      await ben.inviteToGroup(trip(ben), contact(ben, 'Dee'));
      await ben.removeMember(trip(ben), trip(cal).record);
      await round(2);
      expect(trip(ben).group!.members, hasLength(2));
      expect(trip(ben).group!.invited, isEmpty);
      await ann.setAdmin(trip(ann), member(ann, ben), admin: true);
      await round();
      expect(trip(ben).group!.isAdmin, isTrue);
      // Ann is gone from here on
      final there = [ben, cal, dee];
      await ben.inviteToGroup(trip(ben), contact(ben, 'Dee'));
      await round(2, there);
      await join(dee, 'Ben');
      await round(4, there);
      expect(trip(dee).ready, isTrue);
      await tell(dee, 'new here');
      await tell(cal, 'welcome');
      await round(2, there);
      expect(read(cal), ['new here']);
      expect(read(dee), ['welcome']);
      await ben.removeMember(trip(ben), member(ben, cal).head);
      await round(4, there);
      await tell(dee, 'without Cal');
      await round(2, there);
      expect(trip(cal).group!.closed, isTrue);
      expect(read(cal), ['new here']);
      expect(read(ben).last, 'without Cal');
      // Ann comes back to a group that went on, and is still its creator
      all = [ann, ben, dee];
      await round();
      // but for what Cal wrote, who is not in it any more
      expect(read(ann), ['new here', 'without Cal']);
      await tell(ann, 'back');
      await round();
      expect(read(dee).last, 'back');
      expect(trip(dee).group!.createdBy(member(dee, ann)), isTrue);
      await expectSettled();
    });

    test(
      'who joins while the one who invited them moves on finds them',
      () async {
        await ann.inviteToGroup(trip(ann), contact(ann, 'Cal'));
        await round(2, [ann, cal]);
        // Cal knows the record Ann has now, and she gives it up before she
        // reads his answer
        await join(cal, 'Ann');
        await ann.removeMember(trip(ann), member(ann, ben).head);
        all = [ann, cal];
        await round();
        expect(trip(cal).ready, isTrue);
        await tell(ann, 'moved');
        await tell(cal, 'found you');
        await round();
        expect(read(cal), ['moved']);
        expect(read(ann), ['found you']);
      },
    );

    test('whoever is removed reads nothing more, and the others go '
        'on by themselves', () async {
      await addCal();
      await tell(ben, 'with Ben');
      await round();
      final had = jsonEncode(keys(ben).toJson());
      final old = trip(ann).record;
      await ann.removeMember(trip(ann), member(ann, ben).head);
      expect(trip(ann).record, isNot(old));
      // Ann is away again before Cal looks
      await round(2, [cal, ben]);
      await tell(cal, 'same here');
      await round(2, [ann]);
      await tell(ann, 'without Ben');
      all = [ann, cal];
      await round();
      expect(read(cal), ['with Ben', 'without Ben']);
      expect(read(ann), ['with Ben', 'same here']);
      expect(events(cal), contains('Ben was removed from the group'));
      await ben.catchUp();
      expect(trip(ben).group!.closed, isTrue);
      expect(read(ben), isEmpty);
      // Not with the keys he had either, nor does he learn where they went
      final thief = GroupKeys.fromJson(jsonDecode(had) as Map<String, dynamic>);
      for (final e in all) {
        expect(
          thief.standing(trip(e).group!.me, keys(e).epoch),
          EpochStanding.ahead,
        );
        expect(jsonEncode(trip(ben).toJson()), isNot(contains(trip(e).record)));
      }
      await expectSettled();
    });

    test('who was away during a removal finds everyone again', () async {
      await addCal();
      await tell(ann, 'before');
      await ann.removeMember(trip(ann), member(ann, ben).head);
      await tell(ann, 'after');
      // and once more, so that two records have to be followed
      final dee = ChatEngine()
        ..runOn(net, cs, Directory('${dir.path}/dee2')..createSync());
      await meet(ann, 'Dee', dee, 'Ann');
      await ann.inviteToGroup(trip(ann), contact(ann, 'Dee'));
      await round(2, [ann, dee]);
      await join(dee, 'Ann');
      await round(3, [ann, dee]);
      await ann.removeMember(trip(ann), member(ann, dee).head);
      await tell(ann, 'later still');
      all = [ann, cal];
      await round();
      expect(read(cal), ['before', 'after', 'later still']);
      await tell(cal, 'here');
      await round();
      expect(read(ann), ['here']);
      await expectSettled();
    });

    test('when the creator leaves, the group goes on', () async {
      await addCal();
      await ann.setAdmin(trip(ann), member(ann, ben), admin: true);
      await tell(ann, 'bye');
      await round();
      await ann.deleteContact(trip(ann));
      await ann.catchUp();
      all = [ben, cal];
      await round();
      expect(read(cal), ['bye']);
      expect(events(cal), contains('Ann left the group'));
      await tell(ben, 'she is gone');
      await tell(cal, 'yes');
      await round();
      expect(read(cal).last, 'she is gone');
      expect(read(ben).last, 'yes');
      final head = trip(cal).record;
      await ben.removeMember(trip(ben), member(ben, cal).head);
      await round();
      expect(trip(cal).group!.closed, isTrue);
      expect(trip(cal).record, head);
    });

    test('an admin who is one no longer changes nothing', () async {
      await addCal();
      await ann.setAdmin(trip(ann), member(ann, ben), admin: true);
      await round();
      await ann.setAdmin(trip(ann), member(ann, ben), admin: false);
      // Ben has not heard of it
      await ben.removeMember(trip(ben), member(ben, cal).head);
      await round();
      expect(trip(ann).group!.members, hasLength(2));
      expect(trip(cal).group!.closed, isFalse);
      expect(trip(ben).group!.isAdmin, isFalse);
      // For Ben too, Cal is back
      expect(trip(ben).group!.members, hasLength(2));
      await tell(cal, 'still here');
      await tell(ben, 'so I see');
      await round(8);
      expect(read(ann), containsAll(['still here', 'so I see']));
      expect(read(cal), contains('so I see'));
      expect(read(ben), contains('still here'));
    });

    test('a recorded message does not open for whoever takes a phone '
        'later', () async {
      await tell(ann, 'secret');
      final recorded = GroupMessage.decode(
        net.records[trip(ann).record]![groupRingSlot]!,
      );
      Future<String> steal(ChatEngine e) async => utf8.decode(
        await GroupKeys.fromJson(
          jsonDecode(jsonEncode(keys(e).toJson())) as Map<String, dynamic>,
        ).openMessage(
          VeilidRatchet(cs),
          gid: trip(ann).id,
          writer: trip(ann).group!.me,
          seq: 1,
          epoch: recorded.epoch,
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

    test('whoever restores a backup is given new keys', () async {
      await addCal();
      for (final who in [ben, ann]) {
        await tell(who, 'one');
        await round();
        await who.startAgain(fromBackup: true);
        expect(trip(who).ready, isFalse);
        expect(keys(who).offer, isNull);
        expect(keys(who).got, isEmpty);
        await tell(cal, 'while away');
        await round();
        expect(trip(who).ready, isTrue);
        await tell(who, 'back');
        await tell(cal, 'hello');
        await round();
        expect(read(who), containsAllInOrder(['?', 'hello']));
        expect(read(cal), containsAllInOrder(['one', 'back']));
        await expectSettled();
      }
    });

    test('a member added after the backup was made is not lost', () async {
      final (backup, _) = await ann.backupForTests();
      await addCal();
      await ann.startAgain(fromBackup: true, profile: backup);
      await round(6);
      expect(trip(ann).group!.members, hasLength(2));
      await tell(ann, 'both of you');
      await tell(cal, 'yes');
      await round();
      expect(read(cal), ['both of you']);
      expect(read(ann), contains('yes'));
      await expectSettled();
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
      await expectSettled();
    });

    test('a move that is interrupted is made good', () async {
      await addCal();
      await tell(ann, 'one');
      for (final failures in [8, 16, 24, 32]) {
        net.failing = failures;
        final m = trip(ann).group!.withTag(trip(ben).group!.me);
        if (m != null) await ann.removeMember(trip(ann), m.head);
        await ann.startAgain(fromBackup: false);
      }
      net.failing = 0;
      await round();
      await tell(ann, 'two');
      await tell(cal, 'three');
      all = [ann, cal];
      await round();
      expect(read(cal), ['one', 'two']);
      expect(read(ann), ['three']);
      await expectSettled();
    });

    test('what a relay changes in a record is not taken', () async {
      await tell(ann, 'one');
      final record = net.records[trip(ann).record]!;
      final good = Map.of(record);
      Map<String, dynamic> open(int slot) =>
          jsonDecode(utf8.decode(good[slot]!)) as Map<String, dynamic>;
      // A message in another place, or said to be of another epoch
      final message = open(groupRingSlot);
      record[groupRingSlot + 1] = good[groupRingSlot]!;
      record[groupRingSlot] = utf8.encode(
        jsonEncode({...message, 'e': (message['e'] as int) + 1}),
      );
      await ben.catchUp();
      expect(read(ben), isEmpty);
      record[groupRingSlot] = good[groupRingSlot]!;
      // A header that says that Ben was removed, that Ann left, or that
      // more was written
      final header = open(0);
      final body = jsonDecode(header['b'] as String) as Map<String, dynamic>;
      for (final change in <Map<String, Object>>[
        {
          'over': true,
          'gone': [trip(ben).group!.me],
        },
        {'left': true},
        {'next': 9},
      ]) {
        record[0] = utf8.encode(
          jsonEncode({
            ...header,
            'b': jsonEncode({
              ...body,
              ...change,
              'c': (body['c'] as int) + 100000,
            }),
          }),
        );
        await ben.catchUp();
        expect(trip(ben).group!.closed, isFalse);
        expect(read(ben), isEmpty);
      }
      record[0] = good[0]!;
      await round();
      expect(read(ben), ['one']);
      expect(events(ben), isEmpty);
    });

    test('a group of twelve fits, and renews its keys', () async {
      final many = [ann, ben, cal];
      for (var i = 0; i < 9; i++) {
        final e = ChatEngine()
          ..runOn(net, cs, Directory('${dir.path}/m$i')..createSync());
        await meet(ann, 'M$i', e, 'Ann');
        many.add(e);
      }
      all = many;
      for (final c in [...ann.conversations]) {
        if (!c.isGroup && c.name != 'Ben') {
          await ann.inviteToGroup(trip(ann), c);
        }
      }
      await round(1);
      for (final e in many.skip(2)) {
        await join(e, 'Ann');
      }
      await round(4);
      await tell(many.last, 'so many');
      await round(1);
      expect(read(ben), ['so many']);
      many.last.epochAge = -1000;
      await many.last.catchUp();
      many.last.epochAge = 24 * 3600 * 1000;
      await tell(many.last, 'again');
      await round(2);
      expect(read(ben), ['so many', 'again']);
      await expectSettled();
      final record = net.records[trip(ann).record]!;
      printOnFailure('header of ${record[0]!.length} bytes');
      expect(record[0]!.length, lessThan(4000));
    });
  });
}
