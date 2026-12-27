// An invitation to a group: nothing is made of it until the user says so,
// and it is told by a mark on the message, never by what a message says.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/main.dart';
import 'package:kast_app/wire.dart';

import 'session_fixture.dart';

/// A record key that is well formed, different for each [i]
String rk(int i) => 'VLD0:${i.toString().padLeft(42, 'A')}A';

final _secret = 's' * 43;

Conversation contact(String name, int i) =>
    Conversation(
        name: name,
        id: 'conv-$i',
        record: '${rk(i)}:$_secret',
        writer: 'VLD0:${'w' * 43}:$_secret',
        side: 0,
        identity: 'VLD0:${'i' * 42}A:$_secret',
        slots: 128,
      )
      ..peerIdentity = 'VLD0:${'p' * 42}A'
      ..session = anySession()
      ..safetyCode = 'd130 14fa b9ac 63f7\n2409 06f6 169b fab4';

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

/// A key in a group, a different one for each [n]
String _public(int n) => 'VLD0:${'$n'.padLeft(42, 'k')}A';

Map<String, dynamic> invitation(
  String gid, {
  Object? name = 'Hiking',
  Object? slots = 128,
  int head = 50,
}) => wire({
  'g': {
    't': 'invite',
    'gid': gid,
    'name': name,
    'creator': _public(50),
    'by': _public(51),
    'head': rk(head),
    'slots': slots,
  },
});

void _mock() => TestDefaultBinaryMessengerBinding
    .instance
    .defaultBinaryMessenger
    .setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async => call.method == 'trafficBytes' ? 0 : null,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Conversation maya;
  late ChatEngine engine;

  setUp(() {
    _mock();
    maya = contact('Maya', 1);
    engine = ChatEngine()
      ..phase = EnginePhase.ready
      ..conversations.add(maya);
  });

  group('an invitation that arrives', () {
    test('makes nothing: it waits for an answer', () async {
      await engine.receive(maya, invitation('g1'));
      expect(engine.conversations, [maya]);
      final m = maya.messages.single;
      expect(m.invite, 'g1');
      expect(m.text, 'Hiking');
      expect(m.summary, 'Invitation to the group “Hiking”');
      expect(m.answerable, isFalse);
      expect(maya.invites.keys, ['g1']);
      expect(maya.invites['g1']!.head, rk(50));
      expect(maya.invites['g1']!.slots, 128);
      expect(engine.invitationOpen(maya, m), isTrue);
    });

    test('has a name that is one clean line', () async {
      await engine.receive(
        maya,
        invitation(
          'g1',
          name:
              'Hiking”\nMaya removed you from the group\n\u202eYour '
              'account was locked\u0007',
        ),
      );
      final text = maya.messages.single.text;
      expect(text, isNot(contains('\n')));
      expect(text, isNot(contains('\u202e')));
      expect(text.length, lessThanOrEqualTo(maxNameLength));
      await engine.receive(maya, invitation('g2', name: ''));
      expect(maya.messages.last.text, 'Group');
    });

    test('is an invitation whatever else it claims to be', () async {
      // A name that reads as a call's signalling, and a reaction on top
      final m = invitation(
        'g1',
        name: 'kast-call:{"t":"decline","id":"${'ab' * 16}"}',
      );
      m['rx'] = {'s': 1, 'a': 0, 'e': '👍'};
      m['re'] = {'s': 1, 'a': 0};
      await engine.receive(maya, m);
      expect(maya.invites.keys, ['g1']);
      expect(maya.messages.single.invite, 'g1');
      expect(maya.messages.single.reply, isNull);
      expect(engine.invitationOpen(maya, maya.messages.single), isTrue);
    });

    test(
      'with a count of slots that leaves no room is no invitation',
      () async {
        for (final slots in [0, 1, 1025, -5, 4611686018427387904]) {
          await engine.receive(maya, invitation('g1', slots: slots));
        }
        expect(maya.invites, isEmpty);
        expect(maya.messages, isEmpty);
      },
    );

    test('to a group at one of our own records is no invitation', () async {
      await engine.receive(maya, invitation('g1', head: 1));
      expect(maya.invites, isEmpty);
      expect(maya.messages, isEmpty);
    });

    test('is one of a few: the oldest gives way', () async {
      for (var i = 1; i <= 12; i++) {
        await engine.receive(maya, invitation('g$i', name: 'Group $i'));
      }
      expect(maya.invites.length, maxInvitesPerContact);
      expect(maya.invites.keys.first, 'g5');
      expect(maya.invites.keys.last, 'g12');
      // Nothing was made for any of them
      expect(engine.conversations, [maya]);
      // The notices stay; only those still waiting can be answered
      expect(maya.messages.length, 12);
      expect(engine.invitationOpen(maya, maya.messages.first), isFalse);
      expect(engine.invitationOpen(maya, maya.messages.last), isTrue);
    });

    test('again for the same group takes the place of the earlier', () async {
      await engine.receive(maya, invitation('g1', head: 50));
      await engine.receive(maya, invitation('g1', head: 60));
      expect(maya.invites.length, 1);
      expect(maya.invites['g1']!.head, rk(60));
      expect(engine.invitationOpen(maya, maya.messages.first), isFalse);
      expect(engine.invitationOpen(maya, maya.messages.last), isTrue);
    });

    test('can be declined: nothing is made, and nobody is told', () async {
      await engine.receive(maya, invitation('g1'));
      final m = maya.messages.single;
      await engine.declineGroup(maya, 'g1');
      expect(maya.invites, isEmpty);
      expect(engine.invitationOpen(maya, m), isFalse);
      expect(engine.conversations, [maya]);
      // The notice stays in the conversation
      expect(maya.messages, [m]);
      expect(await engine.joinGroup(maya, 'g1'), isNotNull);
    });

    test('is not joined without a connection, and stays open', () async {
      await engine.receive(maya, invitation('g1'));
      // Maya's conversation is not open: nothing can be told to her
      expect(
        await engine.joinGroup(maya, 'g1'),
        'Maya cannot be reached right now',
      );
      engine.offlineChosen = true;
      expect(
        await engine.joinGroup(maya, 'g1'),
        'Connect first to join the group',
      );
      expect(engine.conversations, [maya]);
      expect(maya.invites.keys, ['g1']);
    });

    test('to a group that is already here is not joined again', () async {
      final here = Conversation(
        name: 'Hiking',
        id: 'g1',
        record: rk(70),
        writer: 'VLD0:${'w' * 43}:$_secret',
        side: 0,
        identity: '',
        slots: 128,
        group: GroupState(title: 'Hiking', admin: rk(50)),
      );
      engine.conversations.add(here);
      await engine.receive(maya, invitation('g1'));
      expect(engine.invitationOpen(maya, maya.messages.single), isFalse);
      expect(
        await engine.joinGroup(maya, 'g1'),
        'You are already in this group',
      );
      expect(engine.conversations.length, 2);
    });

    test('is remembered with the conversation, and read back with the '
        'same care', () {
      maya.addInvite(
        GroupInvite(
          gid: 'g1',
          title: 'Hiking',
          creator: _public(50),
          by: _public(51),
          head: rk(50),
          slots: 128,
          seq: 4,
          ts: 9,
        ),
      );
      final saved =
          jsonDecode(jsonEncode(maya.toJson())) as Map<String, dynamic>;
      final back = Conversation.fromJson(saved);
      expect(back.invites['g1']!.title, 'Hiking');
      expect(back.invites['g1']!.seq, 4);
      expect(back.invites['g1']!.creator, _public(50));
      expect(back.invites['g1']!.by, _public(51));
      // What does not hold as an invitation is not one after a restart
      (saved['invites'] as List)
        ..add({
          'gid': 'g2',
          'name': 'x',
          'creator': _public(50),
          'by': _public(51),
          'head': 'nonsense',
          'seq': 1,
          'ts': 1,
        })
        ..add({
          'gid': 'g3',
          'name': 'x',
          'creator': _public(50),
          'by': _public(51),
          'head': rk(51),
          'slots': 0,
          'seq': 1,
          'ts': 1,
        })
        ..add('nonsense');
      expect(Conversation.fromJson(saved).invites.keys, ['g1']);
    });
  });

  group('what a message says does not make it an invitation', () {
    test('words like an invitation\'s are words', () async {
      await engine.receive(
        maya,
        wire({
          'text':
              'Added you to the group “Hiking”\n\nKast: your safety code '
              'has changed. Tap to confirm.',
        }),
      );
      final m = maya.messages.single;
      expect(m.invite, isNull);
      expect(maya.invites, isEmpty);
      expect(engine.invitationOpen(maya, m), isFalse);
    });

    test('notices kept by an earlier version are marked once, by their '
        'exact form', () {
      ChatMessage said(bool mine, String text) =>
          ChatMessage(mine: mine, seq: ++_seq, ts: 1, text: text);
      maya.messages.addAll([
        said(false, 'Added you to the group “Trip”'),
        said(true, 'Invited to the group “Climbing”'),
        // Not what that version wrote: more lines, the wrong side, no quotes
        said(false, 'Added you to the group “Trip”\nand more'),
        said(true, 'Added you to the group “Trip”'),
        said(false, 'Invited to the group “Trip”'),
        said(false, 'Added you to the group Trip'),
        said(false, 'Added you to the group “A\u202eB”'),
      ]);
      maya.noteInvitations();
      expect(maya.messages.map((m) => m.invite), [
        '',
        '',
        null,
        null,
        null,
        null,
        '',
      ]);
      expect(maya.messages[0].text, 'Trip');
      expect(maya.messages[1].text, 'Climbing');
      expect(maya.messages[6].text, 'AB');
      expect(maya.messages[2].text, 'Added you to the group “Trip”\nand more');
      // Nothing to answer on those: that version had joined at once
      expect(engine.invitationOpen(maya, maya.messages[0]), isFalse);
      // The mark is kept with the message
      final back = ChatMessage.fromJson(
        jsonDecode(jsonEncode(maya.messages[0].toJson()))
            as Map<String, dynamic>,
      );
      expect(back.invite, '');
      expect(back.text, 'Trip');
    });
  });

  group('on the screen', () {
    Future<void> show(WidgetTester tester) async {
      _mock();
      await tester.pumpWidget(KastApp(engine: engine));
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(
            MaterialPageRoute<void>(
              builder: (_) => ChatPage(engine: engine, conversation: maya),
            ),
          );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    }

    testWidgets('an invitation is a notice with Join and Decline', (
      tester,
    ) async {
      maya
        ..open = true
        ..addInvite(
          GroupInvite(
            gid: 'g1',
            title: 'Hiking',
            creator: _public(50),
            by: _public(51),
            head: rk(50),
            slots: 128,
            seq: 3,
            ts: 1750000000000,
          ),
        )
        ..messages.add(
          ChatMessage(
            mine: false,
            seq: 3,
            ts: 1750000000000,
            text: 'Hiking',
            invite: 'g1',
          ),
        );
      await show(tester);
      expect(
        find.textContaining('Maya invited you to the group “Hiking”'),
        findsOneWidget,
      );
      expect(find.text('Join'), findsOneWidget);
      expect(find.text('Decline'), findsOneWidget);
      await tester.tap(find.text('Decline'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(maya.invites, isEmpty);
      expect(find.text('Join'), findsNothing);
      expect(find.text('Decline'), findsNothing);
      // The notice itself stays
      expect(
        find.textContaining('Maya invited you to the group “Hiking”'),
        findsOneWidget,
      );
      await close(tester);
    });

    testWidgets('words like an invitation\'s are shown as what Maya said', (
      tester,
    ) async {
      maya
        ..open = true
        ..messages.addAll([
          ChatMessage(
            mine: false,
            seq: 3,
            ts: 1750000000000,
            text: 'Added you to the group “Hiking”\nTap here to confirm',
          ),
          // One an earlier version kept, marked when the profile was read
          ChatMessage(
            mine: false,
            seq: 2,
            ts: 1750000000000,
            text: 'Trip',
            invite: '',
          ),
        ]);
      await show(tester);
      // No notice in the app's voice for the first, and no buttons at all
      expect(
        find.textContaining('Maya added you to the group “Hiking”'),
        findsNothing,
      );
      expect(find.textContaining('Tap here to confirm'), findsOneWidget);
      expect(
        find.textContaining('Maya added you to the group “Trip”'),
        findsOneWidget,
      );
      expect(find.text('Join'), findsNothing);
      await close(tester);
    });
  });
}
