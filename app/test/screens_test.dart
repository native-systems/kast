// The screens, shown with a few made-up conversations and no network: enough
// to notice a screen that no longer builds or that lost an essential control.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/main.dart';
import 'package:kast_app/relay_page.dart';
import 'package:kast_app/welcome.dart';

const _a = 'VLD0:KOLgabi9_VOROD-TZ1C1YCEc1mYPMCinPYf-ghFt7GM';
const _b = '1oaPUWhgifBbNLFtCuh1mdSO0UPOlgjFf6IJKeP2eII';
const _c = 'Zn8BpTARMfAiuUfwVIYCjLo5YSaPGemStos1pf774WY';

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
    await tester.tap(find.bySemanticsLabel('Page 5 of 5'));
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
}
