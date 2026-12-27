// What is sent as a picture holds the picture and nothing else: the check
// the app makes on the bytes, and that nothing goes out without it.

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/main.dart';
import 'package:kast_app/picture_clean.dart';
import 'package:kast_app/picture_scan.dart';

import 'session_fixture.dart';

List<int> _segment(int marker, List<int> data) => [
  0xFF,
  marker,
  (data.length + 2) >> 8,
  (data.length + 2) & 0xFF,
  ...data,
];

/// The parts of a JPEG in their order, with [extra] ones after the header
/// and [after] behind the end. Enough to be walked through, not to be shown.
Uint8List _jpeg({
  List<List<int>> extra = const [],
  List<int> after = const [],
}) => Uint8List.fromList([
  0xFF, 0xD8, //
  ..._segment(0xE0, [...'JFIF\u0000'.codeUnits, 1, 1, 0, 0, 1, 0, 1, 0, 0]),
  for (final e in extra) ...e,
  ..._segment(0xDB, List.filled(65, 1)),
  ..._segment(0xC0, [8, 0, 1, 0, 1, 1, 1, 0x11, 0]),
  ..._segment(0xC4, List.filled(17, 0)),
  ..._segment(0xDA, [1, 1, 0, 0, 63, 0]),
  // The pixels: an FF among them is followed by 00, or is a restart
  0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56, //
  0xFF, 0xD9, //
  ...after,
]);

/// Exif as a camera writes it: the phone, which way up, when, and where
Uint8List _exif({bool position = true, bool small = false}) {
  final out = ByteData(256);
  var at = 0;
  void u16(int v) {
    out.setUint16(at, v, Endian.little);
    at += 2;
  }

  void u32(int v) {
    out.setUint32(at, v, Endian.little);
    at += 4;
  }

  void entry(int tag, int type, int count, int value) {
    u16(tag);
    u16(type);
    u32(count);
    u32(value);
  }

  out
    ..setUint8(0, 0x49)
    ..setUint8(1, 0x49);
  at = 2;
  u16(42);
  u32(8);
  // The first directory, at 8: four entries, then where the next one is
  u16(4);
  entry(0x010F, 2, 5, 62); // Make
  entry(0x0112, 3, 1, 6); // Orientation
  entry(0x8769, 4, 1, 68); // The directory of details
  entry(0x8825, 4, 1, 118); // The directory of the position
  u32(small ? 172 : 0);
  // "Kast", at 62
  for (final c in 'Kast\u0000'.codeUnits) {
    out.setUint8(at++, c);
  }
  at = 68;
  u16(2);
  entry(0x9003, 2, 20, 98); // DateTimeOriginal
  entry(0x927C, 7, 4, 0); // MakerNote
  u32(0);
  at = 118;
  u16(2);
  entry(0x0001, 2, 2, 0x4E); // North
  entry(position ? 0x0002 : 0x0007, 5, 3, 148); // Latitude, or the time
  u32(0);
  at = 172;
  u16(0);
  u32(0);
  return out.buffer.asUint8List(0, 180);
}

List<int> _exifSegment({bool position = true, bool small = false}) => _segment(
  0xE1,
  [...'Exif\u0000\u0000'.codeUnits, ..._exif(position: position, small: small)],
);

/// A real PNG, as the graphics library that Android also uses encodes it
Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    const Rect.fromLTWH(0, 0, 8, 6),
    Paint()..color = const Color(0xFF2E9E5B),
  );
  final image = await recorder.endRecording().toImage(8, 6);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// [png] with one more chunk in it, just after its header
Uint8List _withChunk(Uint8List png, String type, List<int> data) {
  // The signature, then the header: 4 of length, 4 of name, 13, 4 of sum
  const header = 8 + 4 + 4 + 13 + 4;
  final length = ByteData(4)..setUint32(0, data.length);
  return Uint8List.fromList([
    ...png.sublist(0, header),
    ...length.buffer.asUint8List(),
    ...type.codeUnits,
    ...data,
    0, 0, 0, 0, //
    ...png.sublist(header),
  ]);
}

const _native = MethodChannel('kast/native');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('kast-picture-test');
  tearDownAll(() => tmp.deleteSync(recursive: true));
  var n = 0;
  String file(Uint8List bytes) {
    final f = File('${tmp.path}/${n++}')..writeAsBytesSync(bytes);
    return f.path;
  }

  /// Stand in for the Android side: it answers `cleanPicture` with [made]
  List<MethodCall> android(WidgetTester? tester, String? Function() made) {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_native, (call) async {
          if (call.method == 'trafficBytes') return 0;
          if (call.method != 'cleanPicture') return null;
          calls.add(call);
          return made();
        });
    return calls;
  }

  test('a JPEG that is only a picture holds nothing else', () {
    expect(pictureExtras(_jpeg()), isEmpty);
    // A colour profile says how to read the colours: part of the picture
    expect(
      pictureExtras(
        _jpeg(
          extra: [
            _segment(0xE2, [...'ICC_PROFILE\u0000'.codeUnits, 1, 1, 0, 0]),
            _segment(0xEE, [...'Adobe'.codeUnits, 0, 100, 0, 0, 0, 0, 1]),
          ],
        ),
      ),
      isEmpty,
    );
  });

  test('what a camera writes into a photo is found, and named', () {
    expect(pictureExtras(_jpeg(extra: [_exifSegment()])), [
      'Exif (Make, Orientation, DateTimeOriginal, MakerNote, GPS position)',
    ]);
    expect(pictureExtras(_jpeg(extra: [_exifSegment(position: false)])), [
      'Exif (Make, Orientation, DateTimeOriginal, MakerNote, GPS)',
    ]);
    expect(
      pictureExtras(_jpeg(extra: [_exifSegment(small: true)]))!.single,
      endsWith('GPS position, a small copy of the picture)'),
    );
    // Cut short, or not what it says: it is still Exif
    expect(
      pictureExtras(
        _jpeg(
          extra: [
            _segment(0xE1, [...'Exif\u0000\u0000'.codeUnits, 0x49, 0x49, 42]),
          ],
        ),
      ),
      ['Exif'],
    );
  });

  test('so is everything else that is not the picture', () {
    List<String>? of(int marker, String start) => pictureExtras(
      _jpeg(
        extra: [
          _segment(marker, [...start.codeUnits, 1, 2, 3]),
        ],
      ),
    );
    expect(of(0xE1, 'http://ns.adobe.com/xap/1.0/\u0000'), ['XMP']);
    expect(of(0xE1, 'http://ns.adobe.com/xmp/extension/\u0000'), ['XMP']);
    expect(of(0xE1, 'other'), ['APP1']);
    expect(of(0xE2, 'MPF\u0000'), ['more pictures (MPF)']);
    expect(of(0xED, 'Photoshop 3.0\u0000'), ['IPTC']);
    expect(of(0xFE, 'made with love'), ['comment']);
    expect(of(0xE5, 'anything'), ['APP5']);
    expect(of(0xE0, 'JFXX\u0000'), ['a small copy of the picture (JFXX)']);
    // Several are all named, in their order
    expect(
      pictureExtras(
        _jpeg(
          extra: [_exifSegment(), _segment(0xFE, 'hello'.codeUnits)],
          after: [1, 2, 3],
        ),
      ),
      [startsWith('Exif ('), 'comment', '3 bytes after the end of the picture'],
    );
  });

  test('of what is not a whole JPEG or PNG nothing is said', () {
    expect(pictureExtras(Uint8List(0)), isNull);
    expect(pictureExtras(Uint8List.fromList('hello there'.codeUnits)), isNull);
    final whole = _jpeg();
    // Without its end, and cut in the middle of a part
    expect(pictureExtras(whole.sublist(0, whole.length - 2)), isNull);
    expect(pictureExtras(whole.sublist(0, 30)), isNull);
    final gif = Uint8List.fromList('GIF89a\u0001\u0000\u0001\u0000'.codeUnits);
    expect(pictureExtras(gif), isNull);
    expect(isGif(gif), isTrue);
    expect(isGif(whole), isFalse);
  });

  testWidgets('a PNG is looked through the same way', (tester) async {
    final png = (await tester.runAsync(_png))!;
    expect(pictureExtras(png), isEmpty);
    expect(
      pictureExtras(_withChunk(png, 'tEXt', 'Software\u0000Kast'.codeUnits)),
      ['text (Software)'],
    );
    expect(
      pictureExtras(
        _withChunk(png, 'iTXt', 'XML:com.adobe.xmp\u0000\u0000'.codeUnits),
      ),
      ['XMP'],
    );
    expect(pictureExtras(_withChunk(png, 'eXIf', _exif())), [
      startsWith('Exif (Make, '),
    ]);
    expect(pictureExtras(_withChunk(png, 'tIME', [7, 234, 12, 26, 7, 0, 0])), [
      'time of the last change',
    ]);
    expect(pictureExtras(_withChunk(png, 'prVt', [1])), ['chunk prVt']);
    expect(pictureExtras(Uint8List.fromList([...png, 9, 9])), [
      '2 bytes after the end of the picture',
    ]);
    expect(pictureExtras(png.sublist(0, png.length - 5)), isNull);
  });

  test('a picture is sent as the new file Android made of it', () async {
    final photo = file(_jpeg(extra: [_exifSegment()]));
    final made = file(_jpeg());
    final calls = android(null, () => made);
    expect(await cleanPicture(photo, side: 1600), made);
    expect(calls.single.arguments, {
      'path': photo,
      'side': 1600,
      'quality': 80,
    });
  });

  test('a new file that still holds more is not sent, and removed', () async {
    final photo = file(_jpeg(extra: [_exifSegment()]));
    final made = file(_jpeg(extra: [_exifSegment()]));
    android(null, () => made);
    await expectLater(
      cleanPicture(photo, side: 1600),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          allOf(contains('was not sent'), contains('GPS position')),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(File(made).existsSync(), isFalse);
    // Neither is the photo itself when Android made nothing, or something
    // that cannot be looked through
    android(null, () => null);
    await expectLater(
      cleanPicture(photo, side: 1600),
      throwsA(isA<FormatException>()),
    );
    android(null, () => file(Uint8List.fromList([1, 2, 3])));
    await expectLater(
      cleanPicture(photo, side: 1600),
      throwsA(isA<FormatException>()),
    );
    android(null, () => '${tmp.path}/missing');
    await expectLater(
      cleanPicture(photo, side: 1600),
      throwsA(isA<FormatException>()),
    );
  });

  test('a picture that holds nothing else goes as it is', () async {
    final bare = file(_jpeg());
    final photo = file(_jpeg(extra: [_segment(0xFE, 'hello'.codeUnits)]));
    final made = file(_jpeg());
    final calls = android(null, () => made);
    expect(await barePicture(bare), bare);
    expect(calls, isEmpty);
    // One with a comment in it does not
    expect(await barePicture(photo), made);
    expect(calls.single.arguments, containsPair('path', photo));
    // A GIF would stop moving
    final gif = file(Uint8List.fromList('GIF89a....'.codeUnits));
    expect(await barePicture(gif), gif);
    expect(calls, hasLength(1));
    // What cannot be looked through goes to Android, never out as it is
    final odd = file(Uint8List.fromList('RIFF....WEBP'.codeUnits));
    expect(await barePicture(odd), made);
    expect(calls, hasLength(2));
    await expectLater(
      barePicture('${tmp.path}/missing'),
      throwsA(isA<FormatException>()),
    );
  });

  testWidgets('a picture another app shared is sent only as its pixels', (
    tester,
  ) async {
    final png = (await tester.runAsync(_png))!;
    final tagged = file(_withChunk(png, 'tEXt', 'Comment\u0000home'.codeUnits));
    final bare = file(png);
    final maya =
        Conversation(
            name: 'Maya',
            id: 'conv-maya',
            record:
                'VLD0:KOLgabi9_VOROD-TZ1C1YCEc1mYPMCinPYf-ghFt7GM:'
                '1oaPUWhgifBbNLFtCuh1mdSO0UPOlgjFf6IJKeP2eII',
            writer:
                'VLD0:Zn8BpTARMfAiuUfwVIYCjLo5YSaPGemStos1pf774WY:'
                '1oaPUWhgifBbNLFtCuh1mdSO0UPOlgjFf6IJKeP2eII',
            side: 0,
            identity:
                'VLD0:Zn8BpTARMfAiuUfwVIYCjLo5YSaPGemStos1pf774WY:'
                '1oaPUWhgifBbNLFtCuh1mdSO0UPOlgjFf6IJKeP2eII',
            slots: 128,
          )
          ..open = true
          ..peerIdentity = 'VLD0:Zn8BpTARMfAiuUfwVIYCjLo5YSaPGemStos1pf774WY'
          ..session = anySession();
    // Offline: what gets as far as being sent is refused there, at once
    final engine = ChatEngine()
      ..phase = EnginePhase.ready
      ..offlineChosen = true
      ..conversations.add(maya);
    final calls = android(tester, () => null);

    Future<void> share(String path) async {
      await tester.pumpWidget(KastApp(engine: engine));
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(
            MaterialPageRoute<void>(
              builder: (_) => ChatPage(
                engine: engine,
                conversation: maya,
                shared: SharedIn(
                  files: [SharedFile(name: 'p', path: path, picture: true)],
                ),
              ),
            ),
          );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.widgetWithText(FilledButton, 'Send'));
      // Reading the file takes real time
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pump(const Duration(milliseconds: 300));
      }
    }

    // One that says more than it shows goes to Android for a new file, and
    // without one nothing is sent
    await share(tagged);
    expect(calls.single.arguments, containsPair('path', tagged));
    expect(find.text('That picture could not be read'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));

    // One that holds only its picture goes on as it is
    calls.clear();
    await share(bare);
    expect(calls, isEmpty);
    expect(find.text('Not connected'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
