// The screens, shown with a few made-up conversations and no network: enough
// to notice a screen that no longer builds or that lost an essential control.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/backup_page.dart';
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/extra_layer.dart';
import 'package:kast_app/extra_pages.dart';
import 'package:kast_app/l10n.dart';
import 'package:kast_app/main.dart';
import 'package:kast_app/relay.dart' show sha256Hex;
import 'package:kast_app/relay_page.dart';
import 'package:kast_app/share_app_page.dart';
import 'package:kast_app/welcome.dart';

// Made up, never real keys: 32 bytes of 0x11, of 0x22 and of 0x33
const _a = 'VLD0:ERERERERERERERERERERERERERERERERERERERERERE';
const _b = 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI';
const _c = 'MzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM';

Conversation _contact(String name, String id) =>
    Conversation(
        name: name,
        id: id,
        record: '$_a:$_b',
        writer: 'VLD0:$_c:$_b',
        side: 0,
        identity: 'VLD0:$_c:$_b',
        slots: 128,
      )
      ..open = true
      ..peerIdentity = 'VLD0:$_c'
      ..safetyCode = 'd130 14fa b9ac 63f7\n2409 06f6 169b fab4';

ChatEngine _engine() {
  final maya = _contact('Maya', 'conv-maya')
    ..messages.add(
      ChatMessage(mine: false, seq: 1, ts: 1750000000000, text: 'Hello there'),
    )
    ..unread = 3;
  final jonas = _contact('Jonas', 'conv-jonas')
    ..relayUrl = 'https://relay.example.org'
    ..relaySecret = '00' * 32
    ..relayState = 'asked';
  return ChatEngine()
    ..phase = EnginePhase.ready
    ..conversations.addAll([maya, jonas]);
}

Future<void> _show(
  WidgetTester tester,
  ChatEngine engine, [
  Widget? page,
]) async {
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('kast/native'),
    (call) async => call.method == 'trafficBytes' ? 0 : null,
  );
  await tester.pumpWidget(KastApp(engine: engine));
  if (page != null) {
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(MaterialPageRoute<void>(builder: (_) => page));
  }
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

/// Let the screens' timers end before the test does.
Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 3));
}

void main() {
  testWidgets('the list shows conversations, previews and unread counts', (
    tester,
  ) async {
    await _show(tester, _engine());
    expect(find.text('Conversations'), findsOneWidget);
    expect(find.text('Maya'), findsOneWidget);
    expect(find.text('Hello there'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('Jonas'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('a chat shows its messages and a field to write in', (
    tester,
  ) async {
    final engine = _engine();
    await _show(
      tester,
      engine,
      ChatPage(engine: engine, conversation: engine.conversations.first),
    );
    expect(find.text('Hello there'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.byTooltip('Contact details'), findsOneWidget);
    // Opening a conversation reads it
    expect(engine.conversations.first.unread, 0);
    await _close(tester);
  });

  testWidgets('a long press opens a menu beside the message', (tester) async {
    final engine = _engine();
    final maya = engine.conversations.first;
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    await tester.longPress(find.text('Hello there'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // Beside the message, not in a sheet across the bottom of the screen
    expect(find.byType(BottomSheet), findsNothing);
    final menu = tester.getRect(find.text('Delete for me'));
    final bubble = tester.getRect(find.text('Hello there'));
    // The newest message has no room under it: the menu sits just above
    expect(menu.bottom, lessThan(bubble.top));
    expect(bubble.top - menu.bottom, lessThan(120));
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Details'), findsOneWidget);
    // Someone else's message cannot be deleted for everyone
    expect(find.text('Delete for everyone'), findsNothing);
    expect(find.bySemanticsLabel('React 👍'), findsOneWidget);
    await tester.tap(find.byTooltip('More reactions'));
    await tester.pump();
    expect(find.bySemanticsLabel('React 🎉'), findsOneWidget);
    // A tap elsewhere closes it and does nothing
    await tester.tapAt(const Offset(400, 300));
    await tester.pump();
    expect(find.text('Delete for me'), findsNothing);
    expect(maya.messages, hasLength(1));
    // Back closes the menu, not the conversation
    await tester.longPress(find.text('Hello there'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Reply'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Reply'), findsNothing);
    expect(find.text('Hello there'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('Reply puts the message above the field, until cancelled', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first;
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    await tester.longPress(find.text('Hello there'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Reply'));
    await tester.pump();
    // The strip slides in
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Replying to Maya'), findsOneWidget);
    expect(find.text('Hello there'), findsNWidgets(2));
    await tester.tap(find.byTooltip('Cancel reply'));
    await tester.pump();
    expect(find.text('Replying to Maya'), findsNothing);
    await _close(tester);
  });

  testWidgets('our messages are on the right, theirs on the left', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first
      ..messages.add(
        ChatMessage(mine: true, seq: 1, ts: 1750000100000, text: 'Hi Maya'),
      );
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    final width = tester.getSize(find.byType(ChatPage)).width;
    expect(tester.getRect(find.text('Hello there')).left, lessThan(60));
    expect(tester.getRect(find.text('Hi Maya')).right, greaterThan(width - 60));
    await _close(tester);
  });

  testWidgets('dragging a message to the right starts an answer to it', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first;
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    // A short drag does nothing
    await tester.drag(find.text('Hello there'), const Offset(40, 0));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Replying to Maya'), findsNothing);
    await tester.drag(find.text('Hello there'), const Offset(120, 0));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Replying to Maya'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('a tapped quote leads to the message, far up the conversation', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first;
    final old = DateTime.now().millisecondsSinceEpoch - 86400000;
    maya.messages
      ..clear()
      ..addAll([
        for (var i = 1; i <= 80; i++)
          ChatMessage(
            mine: false,
            seq: i,
            ts: old + i * 61000,
            text: i == 2 ? 'The very old one' : 'Line $i',
          ),
        ChatMessage(
          mine: true,
          seq: 1,
          ts: old + 81 * 61000,
          text: 'About that',
          reply: const MessageRef(mine: false, seq: 2),
        ),
      ]);
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    // Too far up to be on the screen, or even built
    expect(find.text('Line 3'), findsNothing);
    expect(find.byTooltip('Latest messages').hitTestable(), findsNothing);
    // The quote shows how it began; a tap goes there
    await tester.tap(find.text('The very old one'));
    await tester.pumpAndSettle();
    expect(find.text('Line 3'), findsOneWidget);
    expect(find.text('The very old one').hitTestable(), findsOneWidget);
    // Away from the newest message, a button leads back
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.byTooltip('Latest messages'));
    await tester.pumpAndSettle();
    expect(find.text('About that'), findsOneWidget);
    expect(find.text('Line 3'), findsNothing);
    await _close(tester);
  });

  testWidgets('what is typed and not sent waits in the conversation', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first..unread = 0;
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    await tester.enterText(find.byType(TextField), 'Half a thought');
    await tester.pump(const Duration(milliseconds: 300));
    expect(maya.draft, 'Half a thought');
    await _close(tester);
    // The list says so, and the conversation has it back
    await _show(tester, engine, ContactsPage(engine: engine));
    expect(find.textContaining('Draft: ', findRichText: true), findsOneWidget);
    await _close(tester);
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    expect(find.text('Half a thought'), findsOneWidget);
    expect(find.byTooltip('Send'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('a message can be forwarded to another conversation', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first;
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    await tester.longPress(find.text('Hello there'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Forward'));
    await tester.pumpAndSettle();
    expect(find.text('Send to…'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('a bubble shows what it answers and the reactions on it', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first
      ..messages.addAll([
        ChatMessage(
          mine: true,
          seq: 1,
          ts: 1750000060000,
          text: 'Hi Maya',
          reply: const MessageRef(mine: false, seq: 1),
          myReaction: '👍',
        )..reactions[''] = '👍',
        ChatMessage(
          mine: false,
          seq: 2,
          ts: 1750000120000,
          text: 'What was that?',
          reply: const MessageRef(mine: true, seq: 7),
        ),
      ]);
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    // The answered message appears twice: itself, and quoted
    expect(find.text('Hello there'), findsNWidgets(2));
    expect(find.text('Maya'), findsNWidgets(2));
    expect(find.text('👍 2'), findsOneWidget);
    // An answer to a message that was deleted here says so
    expect(find.text('Message no longer on this phone'), findsOneWidget);
    // Not connected: a reaction is refused, in words
    engine.offlineChosen = true;
    await tester.tap(find.text('👍 2'));
    await tester.pump();
    expect(find.text('Connect first to react'), findsOneWidget);
    expect(maya.messages[1].myReaction, '👍');
    await _close(tester);
  });

  testWidgets('a picture can be saved and shared from its menu', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first
      ..messages.add(
        ChatMessage(
          mine: false,
          seq: 2,
          ts: 1750000060000,
          text: 'Look at this',
          media: {'t': 'img', 'u': 'veilid:x', 's': 10, 'w': 4, 'h': 3},
          file: '/nowhere/picture',
        ),
      );
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async {
        if (call.method == 'trafficBytes') return 0;
        if (call.method != 'share' && call.method != 'saveImage') return null;
        calls.add(call);
        return true;
      },
    );
    Future<void> choose(String on, String action) async {
      await tester.longPress(find.text(on));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text(action));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    await choose('Look at this', 'Save to gallery');
    expect(calls.last.method, 'saveImage');
    expect(find.text('Saved to Pictures/Kast'), findsOneWidget);
    // The picture goes with its words; nothing says it is a file
    await choose('Look at this', 'Share');
    expect(calls.last.method, 'share');
    expect(calls.last.arguments, {
      'text': 'Look at this',
      'path': '/nowhere/picture',
    });
    // Words alone are shared as text, and there is nothing to save
    await tester.longPress(find.text('Hello there'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Save to gallery'), findsNothing);
    await tester.tap(find.text('Share'));
    await tester.pump();
    expect(calls.last.arguments, {'text': 'Hello there'});
    await _close(tester);
  });

  testWidgets('text shared from another app asks for whom, then waits in '
      'the field', (tester) async {
    final engine = _engine()
      ..profileLoaded = true
      ..welcomed = true;
    await _show(tester, engine);
    engine
      ..shared = SharedIn.fromNative({
        'text': ' https://example.org/a ',
        'files': [],
      })
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      ..notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Send to…'), findsOneWidget);
    expect(find.text('“https://example.org/a”'), findsOneWidget);
    await tester.tap(find.text('Maya'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    // In the conversation, not sent: the text is there to be read first
    expect(find.text('Send to…'), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'https://example.org/a',
    );
    expect(engine.conversations.first.messages, hasLength(1));
    expect(engine.shared, isNull);
    await _close(tester);
  });

  testWidgets('a contact chosen in the share sheet is not asked for again', (
    tester,
  ) async {
    final engine = _engine()
      ..profileLoaded = true
      ..welcomed = true;
    await _show(tester, engine);
    engine
      ..shared = SharedIn.fromNative({
        'conv': shortcutKey('conv-jonas'),
        'text': 'for Jonas',
      })
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      ..notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Send to…'), findsNothing);
    expect(find.byTooltip('Contact details'), findsOneWidget);
    expect(find.text('Jonas'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'for Jonas',
    );
    await _close(tester);
  });

  test('what Android hands over for a share is read with care', () {
    final s = SharedIn.fromNative({
      'conv': null,
      'text': '   ',
      'files': [
        {'path': '/c/0/picture.jpg', 'name': 'a.heic', 'picture': true},
        {'name': 'big.zip', 'error': 'too large: 8 MB at most'},
        'nonsense',
      ],
      'more': 2,
    });
    expect(s.text, isNull);
    expect(s.isEmpty, isFalse);
    expect(s.files, hasLength(2));
    expect(s.files[0].picture, isTrue);
    expect(s.files[1].path, isNull);
    expect(s.more, 2);
    expect(SharedIn.fromNative({'conv': 'k'}).isEmpty, isTrue);
    // The shortcut's name is not the conversation's id, and is stable
    expect(shortcutKey('conv-maya'), isNot(contains('maya')));
    expect(shortcutKey('conv-maya'), shortcutKey('conv-maya'));
  });

  testWidgets('a link opens with a tap, after a question; or from the menu', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first
      ..messages.add(
        ChatMessage(
          mine: false,
          seq: 2,
          ts: 1750000060000,
          text: 'Read https://example.org/a and www.kast.example today',
        ),
      );
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    final opened = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async {
        if (call.method == 'trafficBytes') return 0;
        if (call.method != 'openUrl') return null;
        opened.add((call.arguments as Map)['url']);
        return true;
      },
    );
    final words = find.textContaining(
      'Read https://example.org/a',
      findRichText: true,
    );
    // On the address itself: near the start of the first line
    await tester.tapAt(tester.getTopLeft(words) + const Offset(90, 10));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Open this link?'), findsOneWidget);
    expect(find.text('https://example.org/a'), findsOneWidget);
    expect(opened, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, 'Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(opened, ['https://example.org/a']);

    // With the setting off, the words are plain and the menu has the links
    engine.tapLinks = false;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    engine.notifyListeners();
    await tester.pump();
    await tester.longPress(words);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Open this link?'), findsNothing);
    expect(find.text('Open link example.org/a'), findsOneWidget);
    await tester.tap(find.text('Open link www.kast.example'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('https://www.kast.example'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    expect(opened, hasLength(1));
    // A message with one link says only "Open link"; one without has none
    maya.messages.last = ChatMessage(
      mine: false,
      seq: 3,
      ts: 1750000120000,
      text: 'Just https://example.org',
    );
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    engine.notifyListeners();
    await tester.pump();
    await tester.longPress(find.text('Just https://example.org'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Open link'), findsOneWidget);
    await tester.tapAt(const Offset(400, 100));
    await tester.pump();
    await tester.longPress(find.text('Hello there'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Open link'), findsNothing);
    await _close(tester);
  });

  testWidgets('the question about a link says where it leads, and shows '
      'all of it', (tester) async {
    final engine = _engine();
    // Words that look like a site, enough of them to push the rest out of
    // sight, and only then the site; after it, a long path
    final long =
        'http://accounts.example.com.${'signin.' * 28}xn--80ak6aa92e.example'
        '/a?next=https://accounts.example.com/${'session-' * 8}end';
    final maya = engine.conversations.first
      ..messages.add(
        ChatMessage(mine: false, seq: 2, ts: 1750000060000, text: long),
      )
      ..messages.add(
        ChatMessage(
          mine: false,
          seq: 3,
          ts: 1750000120000,
          text: 'Log in at https://bank.example@evil.example today',
        ),
      );
    await _show(tester, engine, ChatPage(engine: engine, conversation: maya));
    await tester.tapAt(
      tester.getTopLeft(find.textContaining('accounts', findRichText: true)) +
          const Offset(40, 10),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Open this link?'), findsOneWidget);
    // The site, from the address itself, on a line of its own
    final site = tester.widget<Text>(find.byKey(const ValueKey('link-site')));
    expect(site.data, endsWith('.xn--80ak6aa92e.example'));
    expect(site.maxLines, isNull);
    expect(site.overflow, isNull);
    // And the address whole: nothing cut, the end included
    final address = tester.widget<Text>(
      find.byKey(const ValueKey('link-address')),
    );
    expect(address.data, long);
    expect(address.maxLines, isNull);
    expect(address.overflow, isNull);
    expect(
      find.ancestor(
        of: find.byKey(const ValueKey('link-address')),
        matching: find.byType(Scrollbar),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Not encrypted (http)'), findsOneWidget);
    expect(find.textContaining('can look like others'), findsOneWidget);
    // Another app may take the address, not only the browser
    expect(find.textContaining('or in another app'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // An address with a name before the site is not a link at all: a tap
    // on it opens the message's menu, which offers no link either
    final words = find.textContaining('bank.example', findRichText: true);
    await tester.tapAt(tester.getTopLeft(words) + const Offset(120, 10));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Open this link?'), findsNothing);
    engine.tapLinks = false;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    engine.notifyListeners();
    await tester.pump();
    await tester.tapAt(const Offset(400, 100));
    await tester.pump();
    await tester.longPress(words);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Copy'), findsOneWidget);
    expect(find.textContaining('Open link'), findsNothing);
    await _close(tester);
  });

  testWidgets('a group member is a contact only where this phone knows it', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations[0];
    final jonas = engine.conversations[1];
    // A group that Jonas made and invited us to. He gave the members their
    // names: one is called like our contact Maya, one like the app's word
    // for ourselves.
    const admin = 'VLD0:$_c';
    const stranger = 'VLD0:$_b';
    const other = 'VLD0:KOLgabi9_VOROD-TZ1C1YCEc1mYPMCinPYf-ghFt7GQ';
    final state = GroupState(title: 'Trip', admin: admin)
      ..members[admin] = GroupMember(head: admin, name: 'Jonas', via: jonas.id)
      ..members[stranger] = GroupMember(head: stranger, name: 'Maya')
      ..members[other] = GroupMember(head: other, name: 'You');
    final group =
        Conversation(
            name: 'Trip',
            id: 'conv-trip',
            record: '$_a:$_b',
            writer: 'VLD0:$_c:$_b',
            side: 0,
            identity: '',
            slots: 64,
            group: state,
          )
          ..open = true
          ..messages.addAll([
            ChatMessage(
              mine: false,
              seq: 1,
              ts: 1750000000000,
              text: 'Send it to me',
              from: 'Maya',
            ),
            ChatMessage(
              mine: false,
              seq: 2,
              ts: 1750000060000,
              text: 'I agree',
              from: 'You',
            ),
          ]);
    engine.conversations.add(group);

    // The name of a contact does not make a member that contact
    expect(memberContact(engine, group, 'Maya'), isNull);
    expect(memberContact(engine, group, 'Nobody'), isNull);
    // The creator is the contact the invitation came from
    expect(memberContact(engine, group, 'Jonas'), same(jonas));
    // Unless someone else in the group has that name too: a message only
    // says the name
    state.members[_a] = GroupMember(head: _a, name: 'Jonas');
    expect(memberContact(engine, group, 'Jonas'), isNull);
    state.members.remove(_a);
    // A contact deleted since is no contact
    state.members[stranger] = GroupMember(
      head: stranger,
      name: 'Maya',
      via: 'conv-gone',
    );
    expect(memberContact(engine, group, 'Maya'), isNull);
    state.members[stranger] = GroupMember(head: stranger, name: 'Maya');
    expect(maya.name, 'Maya');

    // In the list, a member called "You" does not read as our own message
    await _show(tester, engine);
    expect(find.text('“You” (a member): I agree'), findsOneWidget);
    expect(find.textContaining('You: I agree'), findsNothing);

    // Nor above their message
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(
            builder: (_) => ChatPage(engine: engine, conversation: group),
          ),
        );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('“You” (a member)'), findsOneWidget);
    expect(find.text('You'), findsNothing);

    // The details say who gave the names
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(
            builder: (_) => DetailsPage(engine: engine, conv: group),
          ),
        );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final note = find.byKey(const ValueKey('member-names'));
    await tester.scrollUntilVisible(note, 200);
    expect(
      tester.widget<Text>(note).data,
      contains('given by the group’s creator'),
    );
    expect(find.text('“You” (a member)'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('the theme follows the phone unless one is chosen', (
    tester,
  ) async {
    final engine = _engine();
    await _show(tester, engine, SettingsPage(engine: engine));
    MaterialApp app() => tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app().themeMode, ThemeMode.system);
    await tester.dragUntilVisible(
      find.text('Theme'),
      find.byType(ListView),
      const Offset(0, -300),
    );
    expect(find.text('Same as the phone'), findsOneWidget);
    engine.theme.value = 'dark';
    await tester.pump();
    expect(app().themeMode, ThemeMode.dark);
    engine.theme.value = 'light';
    await tester.pump();
    expect(app().themeMode, ThemeMode.light);
    await _close(tester);
  });

  testWidgets('contact details show the safety code', (tester) async {
    final engine = _engine();
    await _show(
      tester,
      engine,
      DetailsPage(engine: engine, conv: engine.conversations.first),
    );
    expect(find.text('Safety code'), findsOneWidget);
    expect(find.textContaining('d130 14fa'), findsOneWidget);
    expect(find.byTooltip('Change picture'), findsOneWidget);
    await _close(tester);
  });

  test('a picture chosen here is shown instead of the contact\'s own', () {
    final c = _contact('Maya', 'conv-maya')..avatar = '/theirs';
    expect(c.picture, '/theirs');
    c.chosenAvatar = '/mine';
    expect(c.picture, '/mine');
    final back = Conversation.fromJson(c.toJson());
    expect(back.chosenAvatar, '/mine');
    expect(back.avatar, '/theirs');
  });

  testWidgets('a proposed relay is a question, with its address in full', (
    tester,
  ) async {
    final engine = _engine();
    await _show(
      tester,
      engine,
      RelayPage(engine: engine, conv: engine.conversations.last),
    );
    expect(find.textContaining('https://relay.example.org'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Accept'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Decline'), findsOneWidget);
    // Nothing is in use before the answer
    expect(engine.conversations.last.relayOn, isFalse);
    await _close(tester);
  });

  testWidgets('an offered relay is answered where its address stands whole', (
    tester,
  ) async {
    final engine = _engine();
    final jonas = engine.conversations.last
      // As it may have been kept before addresses were made plain
      ..relayUrl = 'HTTP://relay.example.org:8080/kast';
    await _show(tester, engine, DetailsPage(engine: engine, conv: jonas));
    final row = find.widgetWithText(ListTile, 'Relay');
    await tester.scrollUntilVisible(row, 300);
    // How it is reached, its name and its port; and that it is not HTTPS
    expect(
      find.descendant(
        of: row,
        matching: find.textContaining('http://relay.example.org:8080'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row, matching: find.textContaining('not HTTPS')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: row,
        matching: find.textContaining('this phone’s network address'),
      ),
      findsOneWidget,
    );
    // Nothing is accepted from here: the button leads to the relay's page
    expect(find.text('Accept'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, 'Answer'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(jonas.relayOn, isFalse);
    expect(find.widgetWithText(FilledButton, 'Accept'), findsOneWidget);
    expect(find.textContaining('HTTP://relay.example.org:8080/kast'), findsOne);
    expect(find.textContaining('This relay’s address is not HTTPS'), findsOne);
    expect(find.textContaining('shows it your network address'), findsOne);

    // With a relay of our own, that relay goes to theirs, not this phone
    engine
      ..homeRelayUrl = 'https://mine.example.org'
      ..homeRelaySecret = '11' * 32;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    engine.notifyListeners();
    await tester.pump();
    expect(
      find.textContaining('shows it your relay’s network address'),
      findsOne,
    );
    expect(find.textContaining('your relay will contact'), findsOne);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.descendant(
        of: row,
        matching: find.textContaining('your relay’s network address'),
      ),
      findsOneWidget,
    );
    await _close(tester);
  });

  testWidgets('a relay is not set up over plain HTTP without a question', (
    tester,
  ) async {
    final engine = _engine();
    await _show(tester, engine, HomeRelayPage(engine: engine));
    // The setup key is not shown as it is typed, unless asked for
    final key = find.widgetWithText(TextField, 'Setup key');
    expect(tester.widget<TextField>(key).obscureText, isTrue);
    await tester.tap(find.byTooltip('Show the key'));
    await tester.pump();
    expect(tester.widget<TextField>(key).obscureText, isFalse);
    await tester.tap(find.byTooltip('Hide the key'));
    await tester.pump();
    expect(tester.widget<TextField>(key).obscureText, isTrue);

    // Capitals do not get an address past the question
    await tester.enterText(
      find.widgetWithText(TextField, 'Relay address'),
      'HTTP://Relay.Example.org:8787',
    );
    await tester.enterText(key, 'setup-key');
    await tester.tap(find.widgetWithText(FilledButton, 'Use this relay'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Set up without encryption?'), findsOneWidget);
    expect(
      find.textContaining('http://relay.example.org:8787'),
      findsOneWidget,
    );
    expect(find.textContaining('cross the network unprotected'), findsOne);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // Nothing was sent: the page still waits for the button
    expect(find.text('Contacting the relay…'), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Use this relay'), findsOneWidget);
    expect(engine.hasHomeRelay, isFalse);
    await _close(tester);
  });

  testWidgets('a contact\'s key is not replaced or given up with one tap', (
    tester,
  ) async {
    final engine = _engine();
    Uint8List key(int fill) =>
        Uint8List(kemPublicLength)..fillRange(0, 64, fill);
    final old = key(1);
    final sent = key(2);
    final maya = engine.conversations.first
      ..extraKind = 'mlkem'
      ..kemSeed = base64.encode(Uint8List(64))
      ..extraPeerKey = base64.encode(old)
      ..messages.add(
        ChatMessage(
          mine: false,
          seq: 2,
          ts: 1750000060000,
          text: '$kemPrefix${base64.encode(sent)}',
        ),
      );
    // Tall enough for the whole page to be built
    tester.view
      ..physicalSize = const Size(800, 2400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _show(tester, engine, ExtraPage(engine: engine, conv: maya));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(kemFingerprint(old)), findsOneWidget);

    // The key that came in the chat: both fingerprints, then a choice
    final use = find.widgetWithText(FilledButton, 'Use the key they sent');
    await tester.ensureVisible(use);
    await tester.tap(use);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Replace Maya’s key?'), findsOneWidget);
    Text shown(String id) => tester.widget<Text>(find.byKey(ValueKey(id)));
    expect(shown('key-current').data, kemFingerprint(old));
    expect(shown('key-next').data, kemFingerprint(sent));
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(maya.extraPeerKey, base64.encode(old));

    await tester.tap(use);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(FilledButton, 'Replace'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(maya.extraPeerKey, base64.encode(sent));
    await tester.pump(const Duration(seconds: 5));

    // The same key again is not a question
    await tester.tap(use);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Replace Maya’s key?'), findsNothing);
    expect(find.text('That is the key already in use'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));

    // Off: the key that would be given up is shown, and nothing happens
    // without a yes
    final off = find.widgetWithText(RadioListTile<String>, 'Off');
    await tester.ensureVisible(off);
    await tester.tap(off);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Turn extra encryption off?'), findsOneWidget);
    expect(shown('key-current').data, kemFingerprint(sent));
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(maya.extraKind, 'mlkem');
    expect(maya.extraPeerKey, isNotNull);
    await tester.tap(off);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(FilledButton, 'Turn off'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(maya.extraKind, isNull);
    expect(maya.extraPeerKey, isNull);
    await _close(tester);
  });

  testWidgets('a secret and a private key are hidden as they are entered', (
    tester,
  ) async {
    final engine = _engine();
    final maya = engine.conversations.first;
    await _show(tester, engine, ExtraPage(engine: engine, conv: maya));
    await tester.tap(
      find.widgetWithText(RadioListTile<String>, 'Shared secret'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final secret = find.widgetWithText(TextField, 'Secret');
    expect(tester.widget<TextField>(secret).obscureText, isTrue);
    await tester.tap(find.byTooltip('Show'));
    await tester.pump();
    expect(tester.widget<TextField>(secret).obscureText, isFalse);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(maya.extraKind, isNull);

    // A private key has several lines: hidden, it is pasted whole
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(builder: (_) => PgpKeyPage(engine: engine)),
        );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Import a private key'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final private = find.widgetWithText(TextField, 'Private key');
    expect(tester.widget<TextField>(private).obscureText, isTrue);
    expect(tester.widget<TextField>(private).readOnly, isTrue);
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Passphrase'))
          .obscureText,
      isTrue,
    );
    const armored = '-----BEGIN PGP PRIVATE KEY BLOCK-----\n\nabc\ndef\n';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData'
          ? <String, dynamic>{'text': armored}
          : null,
    );
    await tester.tap(find.byTooltip('Paste from clipboard'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // Its line ends are kept, and it stays hidden
    expect(tester.widget<TextField>(private).controller!.text, armored.trim());
    expect(tester.widget<TextField>(private).obscureText, isTrue);
    await tester.tap(find.byTooltip('Show'));
    await tester.pump();
    expect(tester.widget<TextField>(private).obscureText, isFalse);
    expect(tester.widget<TextField>(private).readOnly, isFalse);
    expect(tester.widget<TextField>(private).maxLines, 5);
    expect(tester.widget<TextField>(private).controller!.text, armored.trim());
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await _close(tester);
  });

  testWidgets('an invite is copied as a secret, to be cleared again', (
    tester,
  ) async {
    final engine = _engine();
    final noor = Conversation(
      name: 'Noor',
      id: 'conv-noor',
      record: '$_a:$_b',
      writer: 'VLD0:$_c:$_b',
      side: 0,
      identity: 'VLD0:$_c:$_b',
      slots: 128,
      invite: 'kast:invite-code-for-noor',
    )..open = true;
    engine.conversations.add(noor);
    await _show(tester, engine, InvitePage(engine: engine, conversation: noor));
    final calls = <MethodCall>[];
    final plain = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async {
        calls.add(call);
        return call.method == 'copySecret' ? true : null;
      },
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') plain.add(call);
        return null;
      },
    );
    final copy = find.widgetWithText(OutlinedButton, 'Copy invite code');
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // Through the app's own channel, which marks and later clears it, and
    // not a second time the plain way
    final secret = calls.where((c) => c.method == 'copySecret').single;
    expect((secret.arguments as Map)['text'], 'kast:invite-code-for-noor');
    expect(plain, isEmpty);
    expect(find.textContaining('cleared in a minute'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));

    // Where that cannot be done, it is still copied, and nothing is
    // promised
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async => null,
    );
    await tester.tap(copy);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(plain, hasLength(1));
    expect(
      (plain.single.arguments as Map)['text'],
      'kast:invite-code-for-noor',
    );
    expect(find.text('Invite code copied'), findsOneWidget);
    expect(find.textContaining('cleared in a minute'), findsNothing);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
    await _close(tester);
  });

  testWidgets('a new backup needs a passphrase of twelve characters', (
    tester,
  ) async {
    final engine = _engine();
    await _show(tester, engine, BackupPage(engine: engine));
    await tester.tap(find.widgetWithText(FilledButton, 'Save a backup'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Choose a passphrase'), findsOneWidget);
    expect(find.textContaining('At least 12 characters.'), findsOneWidget);
    final first = find.widgetWithText(TextField, 'Passphrase');
    final second = find.widgetWithText(TextField, 'Once more');
    // Eleven, twice the same: not enough, and the dialog stays
    await tester.enterText(first, 'elevenchars');
    await tester.enterText(second, 'elevenchars');
    await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
    await tester.pump();
    expect(find.text('At least 12 characters'), findsOneWidget);
    expect(find.text('Choose a passphrase'), findsOneWidget);
    // Characters are counted, not the units they are stored in: six
    // pictures are six, though they take twelve units. (Shown, as a field
    // of dots cannot draw half a picture.)
    await tester.tap(find.byTooltip('Show'));
    await tester.pump();
    await tester.enterText(first, '🙂🙂🙂🙂🙂🙂');
    await tester.enterText(second, '🙂🙂🙂🙂🙂🙂');
    await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
    await tester.pump();
    expect(find.text('At least 12 characters'), findsOneWidget);
    await tester.tap(find.byTooltip('Hide'));
    await tester.pump();
    // Twelve that do not match are told so, which means they were enough
    await tester.enterText(first, 'twelve chars');
    await tester.enterText(second, 'twelve char5');
    await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
    await tester.pump();
    expect(find.text('The two do not match'), findsOneWidget);
    expect(find.text('At least 12 characters'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await _close(tester);
  });

  test('an invite says which conversation it makes', () {
    String code(Object what) =>
        base64Url.encode(utf8.encode(jsonEncode(what))).replaceAll('=', '');
    // As the engine reads it: the id the invite carries
    expect(
      inviteId(code({'id': 'conv-new', 'k': 'x', 'w': 'y', 'n': 128})),
      'conv-new',
    );
    expect(inviteId('  ${code({'id': 'conv-new'})}\n'), 'conv-new');
    // Not a code, or one without an id: nothing is opened on a guess
    expect(inviteId('not an invite'), isNull);
    expect(inviteId(code({'k': 'x'})), isNull);
    expect(inviteId(code({'id': 7})), isNull);
    expect(inviteId(code(['id'])), isNull);
    expect(inviteId(''), isNull);
  });

  test('message details say what protects a message, group key or not', () {
    Conversation group(GroupState state) => Conversation(
      name: 'Trip',
      id: 'conv-trip',
      record: '$_a:$_b',
      writer: 'VLD0:$_c:$_b',
      side: 0,
      identity: '',
      slots: 64,
      group: state,
    );
    // A group with a key: sealed with it, and not by the records' keys
    final keyed = messageProtection(
      group(GroupState(title: 'Trip', admin: 'VLD0:$_c')..key = 'a2V5'),
    );
    expect(keyed, contains('Sealed with the group’s key'));
    expect(keyed, contains('only its members hold'));
    expect(keyed, contains('Not signed per message'));
    expect(keyed, isNot(contains('record keys')));
    expect(keyed, isNot(contains('relay')));
    expect(keyed, isNot(contains('before it last moved')));
    // One that got its key at its last move says what came before
    final moved = messageProtection(
      group(
        GroupState(title: 'Trip', admin: 'VLD0:$_c')
          ..key = 'a2V5'
          ..plainBefore = true,
      ),
    );
    expect(moved, contains('Sealed with the group’s key'));
    expect(moved, contains('before it last moved'));
    // A group from before keys: the records' keys alone
    final old = messageProtection(
      group(GroupState(title: 'Trip', admin: 'VLD0:$_c')),
    );
    expect(old, contains('keys of the group’s records alone'));
    expect(old, contains('relay'));
    expect(old, isNot(contains('Sealed with the group’s key')));
    // And one contact
    expect(
      messageProtection(_contact('Maya', 'conv-maya')),
      contains('signed with Ed25519'),
    );
  });

  testWidgets('a relay program is shown with its SHA-256', (tester) async {
    final engine = _engine();
    const name = 'kast-relay-linux-x86_64.tar.gz';
    final copied = <MethodCall>[];
    await _show(
      tester,
      engine,
      Scaffold(
        body: ListView(
          children: [
            RelayPrograms(
              engine: engine,
              here: Future.value({name: 3}),
              read: (_) async => Uint8List.fromList('abc'.codeUnits),
              hash: (bytes) async => sha256Hex(bytes),
            ),
          ],
        ),
      ),
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copied.add(call);
        return null;
      },
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Linux (x86-64)'), findsOneWidget);
    // The number sha256sum prints for the same bytes, in groups of four
    const sum =
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
    final shown = tester.widget<Text>(
      find.byKey(const ValueKey('sha256-$name')),
    );
    expect(shown.data!.replaceAll(' ', ''), sum);
    expect(shown.data, startsWith('ba78 16bf 8f01 '));
    expect(find.textContaining('sha256sum'), findsOneWidget);
    expect(find.textContaining('certutil -hashfile'), findsOneWidget);
    // Copied whole, without the spaces
    await tester.tap(find.byTooltip('Copy the SHA-256'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect((copied.single.arguments as Map)['text'], sum);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
    await _close(tester);
  });

  testWidgets('Share Kast shows the file and its numbers, and hands it on', (
    tester,
  ) async {
    final engine = _engine();
    await _show(tester, engine);
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async {
        calls.add(call);
        return switch (call.method) {
          'appPackage' => {
            'path': '/data/app/base.apk',
            'size': 80000000,
            'sha256': 'ab' * 32,
            'signer': 'cd' * 32,
            'single': true,
          },
          'share' || 'saveFile' => true,
          _ => null,
        };
      },
    );
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(
            builder: (_) => ShareAppPage(engine: engine, version: '9.9.9'),
          ),
        );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('kast-9.9.9.apk'), findsOneWidget);
    expect(find.text('Version 9.9.9 · 80.0 MB'), findsOneWidget);
    expect(find.text(hexGroups('ab' * 32)), findsOneWidget);
    expect(find.text(hexGroups('cd' * 32)), findsOneWidget);
    await tester.tap(find.text('Share the app'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final share = calls.singleWhere((c) => c.method == 'share');
    expect(share.arguments, {
      'path': '/data/app/base.apk',
      'name': 'kast-9.9.9.apk',
    });
    await tester.tap(find.text('Save to Downloads'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text('Saved to Downloads/Kast as kast-9.9.9.apk'),
      findsOneWidget,
    );
    await tester.dragUntilVisible(
      find.text('Checking it'),
      find.byType(ListView),
      const Offset(0, -400),
    );
    await _close(tester);
  });

  testWidgets('an app installed in parts cannot be shared', (tester) async {
    final engine = _engine();
    await _show(tester, engine);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async => call.method == 'appPackage'
          ? {
              'path': '/data/app/base.apk',
              'size': 1,
              'sha256': 'ab' * 32,
              'signer': null,
              'single': false,
            }
          : null,
    );
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(
            builder: (_) => ShareAppPage(engine: engine, version: '9.9.9'),
          ),
        );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('installed in several parts'), findsOneWidget);
    expect(find.text('Share the app'), findsNothing);
    await _close(tester);
  });

  testWidgets('settings no longer offer anything meant for testing', (
    tester,
  ) async {
    final engine = _engine();
    await _show(tester, engine, SettingsPage(engine: engine));
    expect(find.text('Settings'), findsOneWidget);
    expect(find.textContaining('Test a background'), findsNothing);
    await tester.dragUntilVisible(
      find.text('Version $kastVersion'),
      find.byType(ListView),
      const Offset(0, -400),
    );
    expect(find.text('Not yet independently reviewed'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('a first start shows the welcome, and only then', (tester) async {
    WelcomePage.everyStart = false;
    final engine = ChatEngine()
      ..phase = EnginePhase.ready
      ..profileLoaded = true;
    await _show(tester, engine);
    expect(find.text('Get started'), findsOneWidget);
    expect(find.text('Conversations'), findsNothing);
    // One idea per page: by swiping, or by the dots
    expect(find.text('Swipe to see how'), findsOneWidget);
    expect(find.textContaining('a network run by the people'), findsNothing);
    await tester.drag(find.byType(PageView), const Offset(-600, 0));
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('a network run by the people'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Page 4 of 4'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('You decide'), findsOneWidget);
    expect(find.text('Restore from a backup'), findsOneWidget);
    engine
      ..welcomed = true
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      ..notifyListeners();
    await tester.pump();
    expect(find.text('Get started'), findsNothing);
    expect(find.text('Conversations'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('someone with conversations is not welcomed again', (
    tester,
  ) async {
    WelcomePage.everyStart = false;
    final engine = _engine()
      ..profileLoaded = true
      ..welcomed = true;
    await _show(tester, engine);
    expect(find.text('Get started'), findsNothing);
    expect(find.text('Maya'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('the list and a chat draw in every language', (tester) async {
    addTearDown(() => useLanguage('en'));
    WelcomePage.everyStart = false;
    for (final language in languages) {
      final engine = _engine()
        ..profileLoaded = true
        ..welcomed = true;
      useLanguage(language);
      engine.language.value = language;
      await _show(tester, engine);
      // An old message's date and a tooltip come from Flutter's own texts
      expect(tester.takeException(), isNull, reason: language);
      expect(find.text('Maya'), findsOneWidget, reason: language);
      await tester.tap(find.text('Maya'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull, reason: language);
      expect(find.text('Hello there'), findsWidgets, reason: language);
      await _close(tester);
    }
  });
}
