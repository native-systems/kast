// Pictures whose files are small and whose size in pixels is not: what is
// kept of them, when they arrive and when an earlier version left them.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kast_app/chat_engine.dart';
import 'package:kast_app/wire.dart';

int _crc32(List<int> data) {
  var c = 0xffffffff;
  for (final b in data) {
    c ^= b;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1;
    }
  }
  return c ^ 0xffffffff;
}

/// A valid PNG of [w] by [h] pixels, all black, one bit a pixel: a few
/// kilobytes whatever its size
Uint8List png(int w, int h) {
  final out = BytesBuilder();
  void chunk(String type, List<int> data) {
    final body = [...type.codeUnits, ...data];
    out
      ..add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List())
      ..add(body)
      ..add((ByteData(4)..setUint32(0, _crc32(body))).buffer.asUint8List());
  }

  out.add([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  chunk(
    'IHDR',
    (ByteData(13)
          ..setUint32(0, w)
          ..setUint32(4, h)
          ..setUint8(8, 1))
        .buffer
        .asUint8List(),
  );
  final packed = BytesBuilder();
  final rows = ZLibEncoder(level: 9)
      .startChunkedConversion(ByteConversionSink.withCallback(packed.add));
  final row = Uint8List(1 + (w + 7) ~/ 8);
  for (var y = 0; y < h; y++) {
    rows.add(row);
  }
  rows.close();
  chunk('IDAT', packed.takeBytes());
  chunk('IEND', const []);
  return out.takeBytes();
}

const _key = 'VLD0:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
final _secret = 's' * 43;

Conversation contact(String name, int i) => Conversation(
  name: name,
  id: 'conv-$i',
  record: '${_key.substring(0, _key.length - 2)}${i}A:$_secret',
  writer: 'VLD0:${'w' * 43}:$_secret',
  side: 0,
  identity: 'VLD0:${'i' * 42}A:$_secret',
  slots: 128,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late Conversation maya;
  late ChatEngine engine;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kast/native'),
          (call) async => null,
        );
    dir = Directory.systemTemp.createTempSync('kast-picture-test');
    maya = contact('Maya', 1);
    engine = ChatEngine()
      ..phase = EnginePhase.ready
      ..conversations.add(maya)
      ..mediaDirectory = dir;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  /// A picture message from Maya, not fetched yet
  ChatMessage picture({String text = '', int seq = 1}) {
    final m = ChatMessage(
      mine: false,
      seq: seq,
      ts: 1000,
      text: text,
      media: {
        't': 'img',
        'u': 'relay:${'ab' * 16}',
        'k': base64.encode(List.filled(32, 1)),
        'n': base64.encode(List.filled(24, 2)),
        's': 100,
        // What the sender says about its size counts for nothing
        'w': 10,
        'h': 10,
      },
    );
    maya.messages.add(m);
    return m;
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  test('the limits: a side, and the pixels', () {
    expect(pictureVerdict((1600, 1200)), PictureVerdict.show);
    expect(pictureVerdict((4608, 3456)), PictureVerdict.show);
    expect(pictureVerdict((4096, 4096)), PictureVerdict.show);
    expect(pictureVerdict((8192, 2048)), PictureVerdict.show);
    expect(pictureVerdict((8193, 1)), PictureVerdict.refuse);
    expect(pictureVerdict((1, 8193)), PictureVerdict.refuse);
    expect(pictureVerdict((4097, 4096)), PictureVerdict.refuse);
    expect(pictureVerdict((8192, 8192)), PictureVerdict.refuse);
    expect(pictureVerdict((20000, 20000)), PictureVerdict.refuse);
    // Sizes whose product does not fit a number
    expect(pictureVerdict((1 << 40, 1 << 40)), PictureVerdict.refuse);
    expect(pictureVerdict(null), PictureVerdict.asFile);
    expect(pictureVerdict((0, 100)), PictureVerdict.asFile);
    expect(pictureVerdict((-1, 100)), PictureVerdict.asFile);
    // A profile picture: smaller, and a picture or nothing
    expect(pictureVerdict((512, 512), avatar: true), PictureVerdict.show);
    expect(pictureVerdict((1024, 1024), avatar: true), PictureVerdict.show);
    expect(pictureVerdict((1025, 1024), avatar: true), PictureVerdict.refuse);
    expect(pictureVerdict((2000, 100), avatar: true), PictureVerdict.refuse);
    expect(pictureVerdict(null, avatar: true), PictureVerdict.refuse);
    // Decoded, the largest take this much
    expect(maxPicturePixels * 4, 64 * 1024 * 1024);
    expect(maxAvatarPixels * 4, 4 * 1024 * 1024);
  });

  test('a picture of ordinary size is kept, with the size it really '
      'has', () async {
    final m = picture();
    await engine.keepFetched(m, png(300, 200));
    expect(m.file, isNotNull);
    expect(File(m.file!).existsSync(), isTrue);
    expect(m.checked, isTrue);
    expect(m.held, isFalse);
    expect(m.isFile, isFalse);
    expect(m.media!['w'], 300);
    expect(m.media!['h'], 200);
    expect(maya.messages, [m]);
  });

  test('a small file that states a huge size is not kept', () async {
    final bomb = png(20000, 20000);
    // The whole point: tens of kilobytes that decode to 1.6 GB
    expect(bomb.length, lessThan(100000));
    final m = picture();
    await engine.keepFetched(m, bomb);
    expect(m.file, isNull);
    expect(dir.listSync(), isEmpty);
    expect(maya.messages.length, 1);
    final notice = maya.messages.single;
    expect(notice.event, isTrue);
    expect(notice.media, isNull);
    expect(notice.text, contains('20000 × 20000'));
    expect(notice.text, contains('Maya'));
    expect(notice.text, contains('not kept'));
  });

  test('just within the limit is kept, just beyond is not', () async {
    final within = picture(seq: 1);
    await engine.keepFetched(within, png(8192, 2048));
    expect(within.file, isNotNull);
    final beyond = picture(seq: 2);
    await engine.keepFetched(beyond, png(8193, 16));
    expect(beyond.file, isNull);
    expect(maya.messages.first, same(within));
    expect(maya.messages.last.event, isTrue);
  });

  test('what was said with a refused picture stays', () async {
    final m = picture(text: 'look at this')..reactions[''] = '👍';
    await engine.keepFetched(m, png(20000, 20000));
    expect(maya.messages.length, 2);
    expect(maya.messages[0].text, 'look at this');
    expect(maya.messages[0].media, isNull);
    expect(maya.messages[0].seq, 1);
    expect(maya.messages[0].reactions, {'': '👍'});
    expect(maya.messages[1].event, isTrue);
  });

  test('what is called a picture and is none is kept as a file', () async {
    final m = picture();
    await engine.keepFetched(m, Uint8List.fromList(utf8.encode('<svg/>')));
    expect(m.file, isNotNull);
    expect(m.isFile, isTrue);
    expect(m.held, isFalse);
    expect(m.fileName, 'picture');
    expect(m.aspect, isNull);
    expect(m.summary, 'File: picture');
    // And stays one when the profile is read again
    final again = ChatMessage.fromJson(
      jsonDecode(jsonEncode(m.toJson())) as Map<String, dynamic>,
    );
    expect(again.isFile, isTrue);
    expect(again.file, m.file);
  });

  test('a file is kept as it comes', () async {
    final m = picture()..media!['t'] = 'file';
    await engine.keepFetched(m, png(20000, 20000));
    expect(m.file, isNotNull);
    expect(m.isFile, isTrue);
  });

  test('a profile picture is a small picture, or it is refused', () async {
    ChatMessage holder() => ChatMessage(
      mine: false,
      seq: 0,
      ts: 1,
      text: '',
      media: {'t': 'img', 'u': 'veilid:$_key', 'c': 1},
    );
    final good = holder();
    await engine.keepFetched(good, png(512, 512), avatar: true);
    expect(good.file, isNotNull);
    for (final bad in [
      png(1025, 1025),
      png(4000, 3000),
      png(20000, 20000),
      Uint8List.fromList([1, 2, 3]),
    ]) {
      final h = holder();
      await expectLater(
        engine.keepFetched(h, bad, avatar: true),
        throwsFormatException,
      );
      expect(h.file, isNull);
    }
    expect(dir.listSync().length, 1);
  });

  group('left on the phone by a version that did not look', () {
    /// A received picture as that version saved it, read from the profile
    ChatMessage kept(String name, Uint8List bytes, {int seq = 1}) {
      File('${dir.path}/$name').writeAsBytesSync(bytes);
      final saved = picture(seq: seq);
      final m = ChatMessage.fromJson({
        ...jsonDecode(jsonEncode(saved.toJson())) as Map<String, dynamic>,
        'file': '${dir.path}/$name',
      });
      maya.messages[maya.messages.indexOf(saved)] = m;
      return m;
    }

    test('a picture is not shown before it was checked', () async {
      final m = kept('a', png(300, 200));
      expect(m.checked, isFalse);
      expect(m.held, isTrue);
      expect(m.file, isNull);
      expect(engine.hasAttachment(m), isFalse);
      // Still known to be there: saved, and counted as in use
      expect(m.toJson()['file'], '${dir.path}/a');
      await engine.checkKept();
      expect(m.held, isFalse);
      expect(m.file, '${dir.path}/a');
      expect(m.media!['w'], 300);
      // Once: the answer is saved with the message
      expect(m.toJson()['pc'], isTrue);
      final again = ChatMessage.fromJson(
        jsonDecode(jsonEncode(m.toJson())) as Map<String, dynamic>,
      );
      expect(again.held, isFalse);
      expect(again.file, '${dir.path}/a');
    });

    test('a huge one goes, and a notice says so', () async {
      final good = kept('a', png(300, 200), seq: 1);
      final bomb = kept('b', png(20000, 20000), seq: 2);
      expect(bomb.file, isNull);
      await engine.checkKept();
      await settle();
      expect(File('${dir.path}/b').existsSync(), isFalse);
      expect(File('${dir.path}/a').existsSync(), isTrue);
      expect(maya.messages.length, 2);
      expect(maya.messages[0], same(good));
      expect(maya.messages[1].event, isTrue);
      expect(maya.messages[1].text, contains('20000 × 20000'));
    });

    test('one that is no picture becomes a file', () async {
      final m = kept('a', Uint8List.fromList(utf8.encode('not a picture')));
      await engine.checkKept();
      expect(m.isFile, isTrue);
      expect(m.file, '${dir.path}/a');
      expect(File(m.file!).existsSync(), isTrue);
    });

    test('a tap on one that waits checks it, and fetches nothing', () async {
      final m = kept('a', png(300, 200));
      await engine.fetchMedia(m);
      expect(m.file, '${dir.path}/a');
      expect(m.fetchFailed, isFalse);
      final bomb = kept('b', png(20000, 20000), seq: 2);
      await engine.fetchMedia(bomb);
      expect(maya.messages.last.event, isTrue);
    });

    test('one whose file is gone can be fetched again', () async {
      final m = kept('nothing', Uint8List(0));
      File('${dir.path}/nothing').deleteSync();
      expect(m.held, isTrue);
      await engine.checkKept();
      expect(m.onDisk, isNull);
      expect(m.held, isFalse);
    });

    test('our own pictures and files are not held back', () async {
      final file = File('${dir.path}/out')..writeAsBytesSync(png(10, 10));
      final mine = ChatMessage(
        mine: true,
        seq: 1,
        ts: 1,
        text: '',
        media: {'t': 'img', 'u': 'relay:${'ab' * 16}'},
        file: file.path,
      );
      final doc = picture()
        ..media!['t'] = 'file'
        ..file = file.path;
      expect(mine.held, isFalse);
      expect(mine.file, file.path);
      expect(doc.held, isFalse);
      expect(doc.file, file.path);
    });

    test('a profile picture is checked before anything shows it', () async {
      final small = File('${dir.path}/small')..writeAsBytesSync(png(512, 512));
      final huge = File('${dir.path}/huge')
        ..writeAsBytesSync(png(20000, 20000));
      final none = File('${dir.path}/none')..writeAsBytesSync([1, 2, 3]);
      final jonas = contact('Jonas', 2)..avatar = huge.path;
      final ines = contact('Ines', 3)..avatar = none.path;
      maya.avatar = small.path;
      engine.conversations.addAll([jonas, ines]);
      await engine.checkKept();
      await settle();
      expect(maya.avatar, small.path);
      expect(maya.avatarChecked, isTrue);
      expect(maya.toJson()['avatar_ok'], isTrue);
      expect(jonas.avatar, isNull);
      expect(ines.avatar, isNull);
      expect(huge.existsSync(), isFalse);
      expect(none.existsSync(), isFalse);
      expect(small.existsSync(), isTrue);
    });
  });
}
