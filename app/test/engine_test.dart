// What the engine does with messages from contacts, without a network: each
// is handed over as if it had just been decrypted.

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/group_move.dart';
import 'package:kast_app/wire.dart';
import 'package:veilid/veilid.dart';

/// A record key that is well formed, different for each [i]
String rk(int i) => 'VLD0:${i.toString().padLeft(42, 'A')}A';

final _secret = 's' * 43;

Conversation contact(String name, int i) => Conversation(
  name: name,
  id: 'conv-$i',
  record: '${rk(i)}:$_secret',
  writer: 'VLD0:${'w' * 43}:$_secret',
  side: 0,
  identity: 'VLD0:${'i' * 42}A:$_secret',
  slots: 128,
)..peerIdentity = 'VLD0:${'p' * 42}A';

/// A group with id [gid] whose own head record is [own] and whose creator's
/// is [admin]
Conversation groupOf(String gid, {required int own, required int admin}) =>
    Conversation(
      name: 'Hiking',
      id: gid,
      record: rk(own),
      writer: 'VLD0:${'w' * 43}:$_secret',
      side: 0,
      identity: '',
      slots: 128,
      group: GroupState(title: 'Hiking', admin: rk(admin)),
    );

ChatEngine engineWith(List<Conversation> conversations) => ChatEngine()
  ..phase = EnginePhase.ready
  ..conversations.addAll(conversations);

var _seq = 0;

/// A message as it is once decrypted, with [more] in it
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

  test('a key that passes the check is one Veilid reads', () {
    // Every last character there is, and every length near the right one:
    // whatever passes must not throw where the engine hands it to Veilid
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    var passed = 0;
    for (final last in alphabet.split('')) {
      for (final length in [41, 42, 43]) {
        final part = '${'k' * length}$last';
        for (final key in ['VLD0:$part', 'VLD0:$part:$part']) {
          if (isRecordKey(key)) {
            passed++;
            expect(RecordKey.fromString(key).toString(), key);
          }
          if (isPublicKey(key)) {
            expect(PublicKey.fromString(key).toString(), key);
          }
          if (isKeyPair(key)) {
            expect(KeyPair.fromString(key).toString(), key);
          }
        }
      }
    }
    expect(passed, 32);
  });
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('kast/native'), (
          call,
        ) async {
          // No Tor here: it fails at once and is not waited for
          if (call.method == 'torStart') throw PlatformException(code: 'no');
          return null;
        });
  });

  group('word that a group moved', () {
    // We are a member; Ana created the group and Ben is another member, and
    // both are contacts of ours
    late Conversation ana;
    late Conversation ben;
    late Conversation g;
    late ChatEngine engine;
    final key = base64.encode(List.filled(32, 5));

    setUp(() {
      ana = contact('Ana', 1);
      ben = contact('Ben', 2);
      g = groupOf('g1', own: 10, admin: 11);
      g.group!.members[rk(11)] = GroupMember(
        head: rk(11),
        name: 'Ana',
        via: ana.id,
      );
      g.group!.members[rk(12)] = GroupMember(head: rk(12), name: 'Ben');
      engine = engineWith([ana, ben, g]);
    });

    Map<String, dynamic> move(int to) => wire({
      'g': {'t': 'move', 'gid': 'g1', 'admin': rk(to), 'key': key},
    });

    test('is taken from the creator', () async {
      await engine.receive(ana, move(20));
      expect(g.group!.pendingMove, {
        'admin': rk(20),
        'via': ana.id,
        'key': key,
      });
    });

    test('is not taken from another member', () async {
      // Ben knows the real new record as well as we will; with his word
      // taken, our reply would go to him and the creator would never get it
      await engine.receive(ben, move(20));
      expect(g.group!.pendingMove, isNull);
      // And the creator's own word still counts afterwards
      await engine.receive(ana, move(20));
      expect(g.group!.pendingMove!['via'], ana.id);
    });

    test('is not taken from a contact who is not in the group', () async {
      final eve = contact('Eve', 3);
      engine.conversations.add(eve);
      await engine.receive(eve, move(20));
      expect(g.group!.pendingMove, isNull);
    });

    test('goes by the conversation, not by a name, once it is known', () async {
      // A contact renamed to the creator's name is still not the creator
      final eve = contact('Ana', 3);
      engine.conversations.add(eve);
      await engine.receive(eve, move(20));
      expect(g.group!.pendingMove, isNull);
    });

    test('a group from before conversations were noted goes by name', () async {
      g.group!.members[rk(11)] = GroupMember(head: rk(11), name: 'Ana');
      await engine.receive(ben, move(20));
      expect(g.group!.pendingMove, isNull);
      await engine.receive(ana, move(20));
      expect(g.group!.pendingMove!['via'], ana.id);
    });

    test('is not taken to a record already in use', () async {
      // Our own head, a member's, the creator's present one, a contact's
      for (final to in [10, 12, 11, 1]) {
        await engine.receive(ana, move(to));
        expect(g.group!.pendingMove, isNull, reason: 'to ${rk(to)}');
      }
    });
  });

  group('a reply to a group invitation', () {
    // We created the group; Ben is a member, Cy was invited
    late Conversation ben;
    late Conversation cy;
    late Conversation g;
    late ChatEngine engine;

    setUp(() {
      ben = contact('Ben', 2);
      cy = contact('Cy', 3);
      g = groupOf('g1', own: 10, admin: 10);
      g.group!.members[rk(12)] = GroupMember(
        head: rk(12),
        name: 'Ben',
        via: ben.id,
      );
      g.group!.invited[cy.id] = 'Cy';
      engine = engineWith([ben, cy, g]);
    });

    Map<String, dynamic> join(int head) => wire({
      'g': {'t': 'join', 'gid': 'g1', 'head': rk(head)},
    });

    test('adds the one who was invited', () async {
      await engine.receive(cy, join(13));
      expect(g.group!.members[rk(13)]!.name, 'Cy');
      expect(g.group!.members[rk(13)]!.via, cy.id);
      expect(g.group!.invited, isEmpty);
    });

    test('from someone who was not invited does nothing', () async {
      await engine.receive(ben, join(13));
      expect(g.group!.members.keys, [rk(12)]);
      expect(g.group!.invited, {cy.id: 'Cy'});
    });

    test('cannot name another member\'s record', () async {
      await engine.receive(cy, join(12));
      expect(g.group!.members[rk(12)]!.name, 'Ben');
      expect(g.group!.members[rk(12)]!.via, ben.id);
      expect(g.group!.members.length, 1);
      // The invitation stands: an honest reply is still taken
      expect(g.group!.invited, {cy.id: 'Cy'});
      await engine.receive(cy, join(13));
      expect(g.group!.members[rk(13)]!.name, 'Cy');
    });

    test('cannot name a record of ours', () async {
      // The group's own head, and the record of a conversation
      for (final head in [10, 2]) {
        await engine.receive(cy, join(head));
        expect(g.group!.members.keys, [rk(12)], reason: rk(head));
      }
    });

    test('cannot name a record that left with the last move, or was '
        'removed', () async {
      g.group!.old[rk(30)] = GroupMember(head: rk(30), name: 'Dee');
      g.group!.removed.add(rk(31));
      await engine.receive(cy, join(30));
      await engine.receive(cy, join(31));
      expect(g.group!.members.keys, [rk(12)]);
      expect(g.group!.old[rk(30)]!.name, 'Dee');
    });

    test('after a move takes the place of the sender only', () async {
      // The group moved: Ben and Dee are awaited at their new records
      g.group!.members.clear();
      g.group!.invited.clear();
      final dee = contact('Dee', 4);
      engine.conversations.add(dee);
      g.group!.old[rk(12)] = GroupMember(head: rk(12), name: 'Ben');
      g.group!.old[rk(14)] = GroupMember(head: rk(14), name: 'Dee');
      g.group!.moving[ben.id] = headTag(rk(12));
      g.group!.moving[dee.id] = headTag(rk(14));
      // Dee arrives first; Ben then claims Dee's new record
      await engine.receive(dee, join(24));
      await engine.receive(ben, join(24));
      expect(g.group!.members[rk(24)]!.name, 'Dee');
      expect(g.group!.members[rk(24)]!.was, headTag(rk(14)));
      expect(g.group!.members.length, 1);
      // Nor Dee's old one, nor his own old one
      await engine.receive(ben, join(14));
      await engine.receive(ben, join(12));
      expect(g.group!.members.length, 1);
      expect(g.group!.moving, {ben.id: headTag(rk(12))});
      await engine.receive(ben, join(22));
      expect(g.group!.members[rk(22)]!.name, 'Ben');
      expect(g.group!.members[rk(22)]!.was, headTag(rk(12)));
    });
  });

  group('a relay offered by a contact', () {
    late Conversation maya;
    late ChatEngine engine;
    const onion =
        'http://kastrelayexamplekastrelayexamplekastrelayexamplekastre.onion';

    setUp(() {
      maya = contact('Maya', 1);
      engine = engineWith([maya]);
    });

    void withOwnRelay() => engine
      ..homeRelayUrl = 'https://home.example.net'
      ..homeRelaySecret = 'cd' * 32
      // Not in use just now, so that nothing here looks for a network
      ..relayPaused = true;

    Map<String, dynamic> offer(String url) => wire({
      'r': {'t': 'offer', 'u': url, 's': 'ab' * 32, 'h': 1},
    });

    test('is a question on a phone without a relay of its own', () async {
      await engine.receive(maya, offer('https://relay.example.org'));
      expect(maya.relayState, 'asked');
      expect(maya.relayUrl, 'https://relay.example.org');
      expect(
        maya.messages.last.text,
        contains('Answer in the contact details'),
      );
    });

    test('is a question on a phone with a relay of its own', () async {
      // Taken unasked, the contact's relay would learn the address of ours,
      // and ours would connect wherever the contact said
      withOwnRelay();
      expect(engine.hasHomeRelay, isTrue);
      await engine.receive(maya, offer('https://relay.example.org'));
      expect(maya.relayState, 'asked');
      expect(maya.relayOn, isFalse);
      expect(maya.messages.last.event, isTrue);
      expect(maya.messages.last.quiet, isFalse);
      expect(
        maya.messages.last.text,
        contains('Answer in the contact details'),
      );
      // And the answer is the user's
      await engine.answerRelay(maya, accept: true);
      expect(maya.relayOn, isTrue);
      expect(maya.relayUnasked, isFalse);
    });

    test('is taken unasked where Tor hides this phone from it', () async {
      withOwnRelay();
      await engine.receive(maya, offer(onion));
      expect(maya.relayState, 'on');
      expect(maya.relayUnasked, isTrue);
      expect(maya.messages.last.text, contains('over Tor'));
    });

    test('taken because every relay goes through Tor, is a question once '
        'that is turned off', () async {
      withOwnRelay();
      engine.relaysOverTor = true;
      final jonas = contact('Jonas', 2);
      engine.conversations.add(jonas);
      await engine.receive(maya, offer('https://relay.example.org'));
      await engine.receive(jonas, offer(onion));
      expect(maya.relayState, 'on');
      expect(jonas.relayState, 'on');
      await engine.setRelaysOverTor(false);
      expect(maya.relayState, 'asked');
      expect(maya.messages.last.text, contains('Without Tor'));
      expect(maya.messages.last.text, contains('the address of your relay'));
      // A hidden service is reached through Tor whatever the setting
      expect(jonas.relayState, 'on');
      // What the user accepted knowingly stays accepted
      await engine.answerRelay(maya, accept: true);
      await engine.setRelaysOverTor(true);
      await engine.setRelaysOverTor(false);
      expect(maya.relayState, 'on');
    });

    test('that makes no sense is not an offer', () async {
      await engine.receive(
        maya,
        wire({
          'r': {'t': 'offer', 'u': 'ftp://relay.example.org', 's': 'ab' * 32},
        }),
      );
      await engine.receive(
        maya,
        wire({
          'r': {'t': 'offer', 'u': 'https://relay.example.org', 's': 'secret'},
        }),
      );
      await engine.receive(
        maya,
        wire({
          'r': {'t': 'offer', 'u': 7, 's': 'ab' * 32},
        }),
      );
      expect(maya.relayState, isNull);
      expect(maya.relayUrl, isNull);
      expect(maya.messages, isEmpty);
    });
  });
}
