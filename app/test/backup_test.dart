import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/backup.dart';

// A stand-in for the real cipher that still notices a wrong key, nonce or
// associated data: the content is masked with them, and a checksum follows.
BackupCipher _seal(int key) => (data, nonce, aad) async {
  final out = Uint8List(data.length + 4);
  var sum = key + aad[0] * 7;
  for (final b in nonce) {
    sum = (sum * 31 + b) & 0xffffffff;
  }
  for (var i = 0; i < data.length; i++) {
    out[i] = data[i] ^ ((sum + i) & 0xff);
    sum = (sum * 33 + data[i]) & 0xffffffff;
  }
  ByteData.sublistView(out).setUint32(data.length, sum);
  return out;
};

BackupCipher _open(int key) => (sealed, nonce, aad) async {
  final n = sealed.length - 4;
  final out = Uint8List(n);
  var sum = key + aad[0] * 7;
  for (final b in nonce) {
    sum = (sum * 31 + b) & 0xffffffff;
  }
  for (var i = 0; i < n; i++) {
    out[i] = sealed[i] ^ ((sum + i) & 0xff);
    sum = (sum * 33 + out[i]) & 0xffffffff;
  }
  if (ByteData.sublistView(sealed).getUint32(n) != sum) {
    throw StateError('does not open');
  }
  return out;
};

void main() {
  late Directory dir;
  final salt = Uint8List.fromList(List.generate(16, (i) => i));
  final prefix = Uint8List.fromList(List.generate(16, (i) => 100 + i));

  setUp(() => dir = Directory.systemTemp.createTempSync('kast-backup-test'));
  tearDown(() => dir.deleteSync(recursive: true));

  Uint8List bytes(int n, int seed) =>
      Uint8List.fromList(List.generate(n, (i) => (i * 7 + seed) & 0xff));

  Future<File> write(List<Uint8List> files, {int key = 5}) async {
    final out = File('${dir.path}/b.kastbackup');
    final w = await BackupWriter.open(
      out,
      salt: salt,
      prefix: prefix,
      seal: _seal(key),
    );
    await w.manifest({
      'v': 1,
      'files': [
        for (var i = 0; i < files.length; i++)
          {'name': 'f$i', 'size': files[i].length},
      ],
    });
    for (var i = 0; i < files.length; i++) {
      final f = File('${dir.path}/in$i')..writeAsBytesSync(files[i]);
      await w.addFile(f);
    }
    await w.close();
    return out;
  }

  Future<List<Uint8List>> read(File file, {int key = 5}) async {
    final r = await BackupReader.open(file);
    expect(r.salt, salt);
    r.start(_open(key));
    final out = <Uint8List>[];
    try {
      final m = await r.manifest();
      for (final f in m['files'] as List) {
        final to = File('${dir.path}/out-${(f as Map)['name']}');
        await r.fileTo(to, f['size'] as int);
        out.add(to.readAsBytesSync());
      }
      await r.finish();
    } finally {
      await r.close();
    }
    return out;
  }

  test('what goes in comes out, across several frames', () async {
    final files = [
      bytes(10, 1),
      Uint8List(0),
      bytes(backupFrame * 2 + 12345, 2),
      bytes(backupFrame, 3),
    ];
    final file = await write(files);
    expect(file.lengthSync(), greaterThan(backupFrame * 3));
    expect(await read(file), files);
  });

  test('a backup with no files', () async {
    expect(await read(await write([])), isEmpty);
  });

  test('a wrong key is told apart from a damaged file', () async {
    final file = await write([bytes(100, 1)]);
    await expectLater(
      read(file, key: 6),
      throwsA(
        isA<BackupException>().having(
          (e) => e.message,
          'message',
          contains('Wrong passphrase'),
        ),
      ),
    );
  });

  test('a file cut short does not open', () async {
    final file = await write([bytes(backupFrame * 2, 1)]);
    final all = file.readAsBytesSync();
    // Cut exactly after the first frame: every frame present is intact
    final first = 40 + 4 + ByteData.sublistView(all, 40, 44).getUint32(0);
    file.writeAsBytesSync(all.sublist(0, first));
    await expectLater(read(file), throwsA(isA<BackupException>()));
    file.writeAsBytesSync(all.sublist(0, all.length - 10));
    await expectLater(read(file), throwsA(isA<BackupException>()));
  });

  test('frames in another order, or a changed byte, do not open', () async {
    final file = await write([bytes(backupFrame * 2, 1)]);
    final all = file.readAsBytesSync();
    final len = 4 + ByteData.sublistView(all, 40, 44).getUint32(0);
    final swapped = Uint8List.fromList([
      ...all.sublist(0, 40),
      ...all.sublist(40 + len, 40 + 2 * len),
      ...all.sublist(40, 40 + len),
      ...all.sublist(40 + 2 * len),
    ]);
    file.writeAsBytesSync(swapped);
    await expectLater(read(file), throwsA(isA<BackupException>()));
    all[all.length ~/ 2] ^= 1;
    file.writeAsBytesSync(all);
    await expectLater(read(file), throwsA(isA<BackupException>()));
  });

  test('something that is not a backup is refused at once', () async {
    final file = File('${dir.path}/x')..writeAsBytesSync(bytes(500, 9));
    await expectLater(
      BackupReader.open(file),
      throwsA(
        isA<BackupException>().having(
          (e) => e.message,
          'message',
          contains('not a Kast backup'),
        ),
      ),
    );
  });

  test('files of a profile are found, and moved on restore', () {
    Map<String, dynamic> profile() => {
      'my_avatar_file': '/old/media/me-1',
      'contacts': [
        {
          'chosen_avatar': '/old/media/chosen-2',
          'history': [
            {'text': 'a', 'file': '/old/media/in-3'},
            {'text': 'b'},
            {'text': 'c', 'file': '/old/media/out-4'},
          ],
        },
      ],
    };
    expect(backupPaths(profile(), messages: false), {
      '/old/media/me-1',
      '/old/media/chosen-2',
    });
    expect(backupPaths(profile(), messages: true).length, 4);

    final p = profile();
    backupRelocate(p, '/new/media', {'me-1', 'in-3'});
    expect(p['my_avatar_file'], '/new/media/me-1');
    final c = (p['contacts'] as List)[0] as Map;
    expect(c.containsKey('chosen_avatar'), isFalse);
    final h = c['history'] as List;
    expect((h[0] as Map)['file'], '/new/media/in-3');
    expect((h[2] as Map).containsKey('file'), isFalse);
  });
}
