// Renders the main screens into build/screenshots from the app's own widgets,
// filled with made-up people and messages, to look at them without a phone. Nothing here touches the network
// or a real profile.
//
//   cd app && flutter test tool/screenshots_test.dart

import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/main.dart';
import 'package:kast_app/relay_page.dart';

const _ratio = 2.625;
const _size = Size(1080, 2340);
final _out = Directory('build/screenshots');
final _tmp = Directory.systemTemp.createTempSync('kast-shots');
final _rng = Random(7);

String _b64(int bytes) {
  const alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  // 32 bytes are 43 characters of unpadded base64url
  final chars = (bytes * 4 / 3).ceil();
  return List.generate(chars, (i) {
    // The last character of 32 bytes only carries two bits
    final limit = i == chars - 1 ? 4 : 64;
    return alphabet[(_rng.nextInt(limit)) * (i == chars - 1 ? 16 : 1)];
  }).join();
}

String _key() => 'VLD0:${_b64(32)}';
String _pair() => 'VLD0:${_b64(32)}:${_b64(32)}';

Future<void> _loadFonts() async {
  final root =
      Platform.environment['FLUTTER_ROOT'] ??
      File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.path;
  final dir = '$root/bin/cache/artifacts/material_fonts';
  final roboto = FontLoader('Roboto');
  for (final f in [
    'Roboto-Regular.ttf',
    'Roboto-Medium.ttf',
    'Roboto-Bold.ttf',
    'Roboto-Italic.ttf',
    'Roboto-Light.ttf',
  ]) {
    roboto.addFont(
      File('$dir/$f').readAsBytes().then((b) => ByteData.view(b.buffer)),
    );
  }
  await roboto.load();
  final icons = FontLoader('MaterialIcons')
    ..addFont(
      File('$dir/MaterialIcons-Regular.otf')
          .readAsBytes()
          .then((b) => ByteData.view(b.buffer)),
    );
  await icons.load();
  // The app's own font, from its assets: without it every letter is a box
  final plex = FontLoader('IBM Plex Sans');
  for (final f in ['Regular', 'Italic', 'Medium', 'SemiBold', 'Bold']) {
    plex.addFont(
      File('assets/fonts/IBMPlexSans-$f.ttf')
          .readAsBytes()
          .then((b) => ByteData.view(b.buffer)),
    );
  }
  await plex.load();
  // The safety code and keys use the system's monospace font
  for (final path in [
    '/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf',
    '/usr/share/fonts/truetype/noto/NotoSansMono-Regular.ttf',
    '/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf',
  ]) {
    if (File(path).existsSync()) {
      final mono = FontLoader(
        'monospace',
      )..addFont(File(path).readAsBytes().then((b) => ByteData.view(b.buffer)));
      await mono.load();
      break;
    }
  }
}

/// Paint a picture and save it as a PNG; returns the file's path.
Future<String> _paint(
  String name,
  int w,
  int h,
  void Function(Canvas, Size) draw,
) async {
  final recorder = ui.PictureRecorder();
  draw(Canvas(recorder), Size(w.toDouble(), h.toDouble()));
  final image = await recorder.endRecording().toImage(w, h);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  final file = File('${_tmp.path}/$name.png')
    ..writeAsBytesSync(bytes!.buffer.asUint8List());
  return file.path;
}

void _landscape(Canvas c, Size s) {
  final rect = Offset.zero & s;
  c.drawRect(
    rect,
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFF27407A), Color(0xFFE8825A), Color(0xFFF6C98B)],
        stops: [0, 0.62, 1],
      ).createShader(rect),
  );
  c.drawCircle(
    Offset(s.width * 0.68, s.height * 0.56),
    s.width * 0.085,
    Paint()..color = const Color(0xFFFFE7B0),
  );
  void ridge(double base, double height, Color color, int seed) {
    final r = Random(seed);
    final path = Path()..moveTo(0, s.height);
    var y = s.height * base;
    for (var x = 0.0; x <= s.width + 40; x += 40) {
      y += (r.nextDouble() - 0.5) * s.height * height;
      y = y.clamp(s.height * (base - 0.12), s.height * (base + 0.08));
      path.lineTo(x, y);
    }
    path
      ..lineTo(s.width, s.height)
      ..close();
    c.drawPath(path, Paint()..color = color);
  }

  ridge(0.62, 0.05, const Color(0xFF6B4C7A), 3);
  ridge(0.72, 0.06, const Color(0xFF3E3463), 5);
  ridge(0.84, 0.05, const Color(0xFF1F1D3A), 8);
}

void Function(Canvas, Size) _blend(Color a, Color b) => (c, s) {
  final rect = Offset.zero & s;
  c.drawRect(
    rect,
    Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [a, b],
      ).createShader(rect),
  );
  c.drawCircle(
    Offset(s.width * 0.5, s.height * 0.42),
    s.width * 0.19,
    Paint()..color = Colors.white.withValues(alpha: 0.85),
  );
  c.drawOval(
    Rect.fromCenter(
      center: Offset(s.width * 0.5, s.height * 1.02),
      width: s.width * 0.78,
      height: s.height * 0.78,
    ),
    Paint()..color = Colors.white.withValues(alpha: 0.85),
  );
};

late int _today;
int _at(int hour, int minute, {int daysAgo = 0}) =>
    _today + ((hour * 60 + minute) * 60 - daysAgo * 86400) * 1000;

Conversation _contact(String name, {String? avatar, bool joined = true}) {
  final c =
      Conversation(
          name: name,
          id: _b64(9),
          record: _pair(),
          writer: _pair(),
          side: 0,
          identity: _pair(),
          slots: 128,
        )
        ..open = true
        ..created = _at(10, 0, daysAgo: 40)
        ..avatar = avatar;
  if (joined) {
    c
      ..peerIdentity = _key()
      ..safetyCode = 'd130 14fa b9ac 63f7\n2409 06f6 169b fab4';
  }
  return c;
}

var _seq = 1;
ChatMessage _theirs(
  String text,
  int ts, {
  String? from,
  Map<String, dynamic>? m,
  String? file,
}) => ChatMessage(
  mine: false,
  seq: _seq++,
  ts: ts,
  text: text,
  from: from,
  media: m,
  file: file,
);
ChatMessage _mine(
  String text,
  int ts, {
  bool read = true,
  Map<String, dynamic>? m,
  String? file,
}) => ChatMessage(
  mine: true,
  seq: _seq++,
  ts: ts,
  text: text,
  info: read ? 'acknowledged' : 'stored in DHT',
  media: m,
  file: file,
);
ChatMessage _note(String text, int ts) =>
    ChatMessage(mine: false, seq: 0, ts: ts, text: text, event: true);

void main() {
  testWidgets('screenshots', (tester) async {
    await tester.runAsync(_loadFonts);
    final now = DateTime.now();
    _today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;

    var traffic = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kast/native'),
      (call) async => switch (call.method) {
        'trafficBytes' => traffic += 46000,
        'isMetered' => false,
        _ => null,
      },
    );

    late String photo;
    late String maya;
    late String jonas;
    late String lea;
    await tester.runAsync(() async {
      photo = await _paint('ridge', 1600, 1067, _landscape);
      maya = await _paint(
        'maya',
        256,
        256,
        _blend(const Color(0xFFEF6C57), const Color(0xFF7A3E9D)),
      );
      jonas = await _paint(
        'jonas',
        256,
        256,
        _blend(const Color(0xFF2E9E8F), const Color(0xFF2B4C9B)),
      );
      lea = await _paint(
        'lea',
        256,
        256,
        _blend(const Color(0xFFE2A93B), const Color(0xFFD1495B)),
      );
    });

    final engine = ChatEngine()
      ..phase = EnginePhase.ready
      ..status = 'Connected'
      ..myName = 'Alex';

    final chat = _contact('Maya Okafor', avatar: maya)
      ..messages.addAll([
        _mine('Yes! Jonas is bringing the stove', _at(9, 5, daysAgo: 1)),
        _mine('I can drive if we leave before 8', _at(9, 5, daysAgo: 1)),
        _theirs(
          'Perfect. Look what the ridge looked like last week',
          _at(8, 40),
          m: {'t': 'img', 'u': 'veilid:x', 's': 412000, 'w': 1600, 'h': 1067},
          file: photo,
        ),
        _mine('Wow. Ok, I am properly excited now', _at(8, 44))
          ..reactions[''] = '😂',
        _theirs('Here is the route, it works offline', _at(8, 51))
          ..myReaction = '👍',
        _theirs(
          '',
          _at(8, 51),
          m: {'t': 'file', 'f': 'ridge-loop.gpx', 'u': 'veilid:y', 's': 184320},
          file: photo,
        ),
        _mine('Got it. See you at the trailhead', _at(9, 41), read: false),
      ]);
    // An answer to the first message
    chat.messages.insert(
      2,
      ChatMessage(
        mine: false,
        seq: _seq++,
        ts: _at(8, 39),
        text: 'Before 8 it is',
        reply: MessageRef.of(chat.messages[1]),
      ),
    );

    final group = Conversation(
      name: 'Hiking weekend',
      id: _b64(9),
      record: _pair(),
      writer: _pair(),
      side: 0,
      identity: '',
      slots: 64,
      group: GroupState(title: 'Hiking weekend', admin: 'x'),
    )..open = true;
    final heads = {
      for (final n in ['Maya Okafor', 'Jonas Lindqvist', 'Léa Moreau'])
        n: _pair(),
    };
    group.group!.admin = group.record;
    group
      ..created = _at(18, 30, daysAgo: 6)
      ..messages.addAll([
        _theirs(
          'Forecast says clear until Sunday evening',
          _at(7, 58),
          from: 'Jonas Lindqvist',
        ),
        _theirs(
          'I have two spare headlamps',
          _at(7, 59),
          from: 'Jonas Lindqvist',
        ),
        _theirs('Bringing coffee for everyone', _at(8, 12), from: 'Léa Moreau'),
        _mine('You are a hero', _at(8, 13)),
        _note('You removed Sam Whitlock from the group', _at(8, 20)),
        _note('The group moved to new keys', _at(8, 20)),
        _theirs('Trailhead at 8:30 then?', _at(8, 34), from: 'Maya Okafor'),
        _mine('8:30 works. I will bring the map', _at(8, 36)),
        _theirs('See you all there', _at(8, 37), from: 'Léa Moreau'),
      ]);

    final jonasC = _contact('Jonas Lindqvist', avatar: jonas)
      ..messages.add(_theirs('Did you get the tickets?', _at(8, 15)))
      ..unread = 2;
    final leaC = _contact(
      'Léa Moreau',
      avatar: lea,
    )..messages.add(_mine('Thank you for yesterday!', _at(21, 12, daysAgo: 1)));
    final priya = _contact('Priya Raman')
      ..messages.add(
        _theirs(
          '',
          _at(17, 3, daysAgo: 1),
          m: {'t': 'img', 'u': 'veilid:z', 's': 1, 'w': 4, 'h': 3},
          file: photo,
        ),
      );
    final tomas = _contact('Tomás Herrera')
      ..messages.add(_mine('Call you after lunch', _at(12, 30, daysAgo: 2)));
    // As on the phone of a group's creator: each member joined through the
    // conversation with them, and that, not the name, gives them the
    // contact's picture
    final through = {
      'Maya Okafor': chat,
      'Jonas Lindqvist': jonasC,
      'Léa Moreau': leaC,
    };
    group.group!.members.addAll({
      for (final e in heads.entries)
        e.value: GroupMember(
          head: e.value,
          name: e.key,
          via: through[e.key]!.id,
        ),
    });
    final flat = Conversation(
      name: 'Flat 4B',
      id: _b64(9),
      record: _pair(),
      writer: _pair(),
      side: 0,
      identity: '',
      slots: 64,
      group: GroupState(title: 'Flat 4B', admin: heads.values.first),
    )..open = true;
    flat.group!.members[heads.values.first] = GroupMember(
      head: heads.values.first,
      name: 'Priya Raman',
      via: priya.id,
    );
    flat.messages.add(
      _theirs(
        'The plumber comes Thursday morning',
        _at(19, 45, daysAgo: 3),
        from: 'Priya Raman',
      ),
    );
    final pending = _contact('Noor', joined: false);

    engine.conversations.addAll([
      chat,
      group,
      jonasC,
      leaC,
      priya,
      tomas,
      flat,
      pending,
    ]);
    jonasC
      ..relayUrl = 'https://relay.lindqvist.example'
      ..relaySecret = '00' * 32
      ..relayState = 'asked';

    tester.view
      ..physicalSize = _size
      ..devicePixelRatio = _ratio
      // Room for the status bar and the gesture bar, as on a phone
      ..padding = const FakeViewPadding(top: 84, bottom: 42);
    addTearDown(tester.view.reset);
    _out.createSync(recursive: true);

    final boundary = GlobalKey();
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        await tester.pump(const Duration(milliseconds: 400));
      }
    }

    Future<void> shoot(String name) async {
      await settle();
      final object =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await object.toImage(pixelRatio: _ratio);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        File('${_out.path}/$name.png')
            .writeAsBytesSync(bytes!.buffer.asUint8List());
      });
    }

    NavigatorState nav() =>
        tester.state<NavigatorState>(find.byType(Navigator));
    Future<void> open(Widget page) async {
      nav().push(MaterialPageRoute<void>(builder: (_) => page));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> back() async {
      nav().pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: KastApp(engine: engine),
      ),
    );
    // Two samples of the data counter make a rate to show
    await tester.pump(const Duration(seconds: 3));
    await shoot('01-conversations');

    await open(ChatPage(engine: engine, conversation: chat));
    await shoot('02-chat');
    // The menu of a message in the middle, of the newest one, and a reply
    await tester.longPress(find.text('Wow. Ok, I am properly excited now'));
    await shoot('08-message-menu');
    await tester.tap(find.byTooltip('More reactions'));
    await shoot('09-more-reactions');
    await tester.tapAt(const Offset(10, 60));
    await tester.pump();
    await tester.longPress(find.text('Got it. See you at the trailhead'));
    await shoot('10-menu-newest');
    await tester.tapAt(const Offset(10, 60));
    await tester.pump();
    await tester.longPress(find.text('Here is the route, it works offline'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Reply'));
    await shoot('11-replying');
    await back();

    await open(ChatPage(engine: engine, conversation: group));
    await shoot('03-group');
    await back();

    await open(DetailsPage(engine: engine, conv: chat));
    await shoot('04-contact-details');
    await back();

    await open(RelayPage(engine: engine, conv: jonasC));
    await shoot('05-private-relay');
    await back();

    await open(SettingsPage(engine: engine));
    await shoot('06-settings');
    await back();

    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await tester.pump(const Duration(seconds: 1));
    await open(ChatPage(engine: engine, conversation: chat));
    await shoot('07-chat-dark');
    await back();

    // Let timers end before the test does
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
    _tmp.deleteSync(recursive: true);
  });
}
