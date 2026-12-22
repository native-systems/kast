// The file a backup is kept in.
//
//   "KASTBAK1"            8 bytes
//   salt                  16 bytes, for the key made from the passphrase
//   nonce prefix          16 bytes, random
//   frames, each          4 bytes big-endian length, then that many bytes
//
// Each frame is up to 1 MiB of the content, sealed with the key under the
// nonce "prefix, then the frame's number as 8 bytes". Its associated data is
// one byte: 1 for the last frame and 0 for the others, so that a file cut
// short, or with frames swapped or dropped, does not open.
//
// The content is: 4 bytes big-endian length, a JSON manifest of that length,
// then the bytes of each file the manifest lists, in order.
//
// The cipher is given from outside: the app uses Veilid's XChaCha20-Poly1305
// with a key made by Argon2id.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const backupMagic = 'KASTBAK1';
const backupSaltLength = 16;
const backupPrefixLength = 16;
const backupFrame = 1 << 20;
const backupExtension = 'kastbackup';

/// Larger than any sealed frame: a length above this is not a backup
const _maxSealed = backupFrame + 1024;

typedef BackupCipher = Future<Uint8List> Function(
  Uint8List data,
  Uint8List nonce,
  Uint8List aad,
);

class BackupException implements Exception {
  const BackupException(this.message);
  final String message;
  @override
  String toString() => message;
}

Uint8List backupNonce(Uint8List prefix, int frame) {
  final nonce = Uint8List(backupPrefixLength + 8)..setAll(0, prefix);
  ByteData.sublistView(nonce).setUint64(backupPrefixLength, frame);
  return nonce;
}

Uint8List _u32(int n) => Uint8List(4)..buffer.asByteData().setUint32(0, n);

/// A file in a backup: the name it is kept under, and how long it is
typedef BackupFile = ({String name, int size});

/// Writes a backup's content frame by frame.
class BackupWriter {
  BackupWriter._(this._out, this._seal, this._prefix);

  static Future<BackupWriter> open(
    File file, {
    required Uint8List salt,
    required Uint8List prefix,
    required BackupCipher seal,
  }) async {
    if (salt.length != backupSaltLength ||
        prefix.length != backupPrefixLength) {
      throw ArgumentError('wrong salt or prefix length');
    }
    final out = await file.open(mode: FileMode.write);
    await out.writeFrom(ascii.encode(backupMagic));
    await out.writeFrom(salt);
    await out.writeFrom(prefix);
    return BackupWriter._(out, seal, prefix);
  }

  final RandomAccessFile _out;
  final BackupCipher _seal;
  final Uint8List _prefix;
  final _pending = BytesBuilder(copy: false);
  int _frame = 0;

  /// The manifest comes first, once.
  Future<void> manifest(Map<String, dynamic> manifest) async {
    final bytes = utf8.encode(jsonEncode(manifest));
    await add(_u32(bytes.length));
    await add(bytes);
  }

  Future<void> add(List<int> bytes) async {
    _pending.add(bytes);
    // The last frame is written by close, so one always stays behind
    while (_pending.length > backupFrame) {
      final all = _pending.takeBytes();
      await _write(Uint8List.sublistView(all, 0, backupFrame), last: false);
      _pending.add(Uint8List.sublistView(all, backupFrame));
    }
  }

  Future<void> addFile(File file) async {
    final input = await file.open();
    try {
      while (true) {
        final chunk = await input.read(backupFrame);
        if (chunk.isEmpty) break;
        await add(chunk);
      }
    } finally {
      await input.close();
    }
  }

  Future<void> _write(Uint8List plain, {required bool last}) async {
    final sealed = await _seal(
      plain,
      backupNonce(_prefix, _frame++),
      Uint8List.fromList([if (last) 1 else 0]),
    );
    await _out.writeFrom(_u32(sealed.length));
    await _out.writeFrom(sealed);
  }

  Future<void> close() async {
    await _write(_pending.takeBytes(), last: true);
    await _out.flush();
    await _out.close();
  }

  /// After a failure: close without completing the file.
  Future<void> abandon() async {
    try {
      await _out.close();
    } on Object catch (_) {}
  }
}

/// Reads a backup: first [start], then [manifest], then each file with
/// [fileTo], in the manifest's order, then [finish].
class BackupReader {
  BackupReader._(this._in, this.salt, this._prefix);

  /// Opens the file and reads what is needed to make the key.
  static Future<BackupReader> open(File file) async {
    final input = await file.open();
    try {
      final head = await input.read(
        backupMagic.length + backupSaltLength + backupPrefixLength,
      );
      if (head.length <
              backupMagic.length + backupSaltLength + backupPrefixLength ||
          ascii.decode(
                head.sublist(0, backupMagic.length),
                allowInvalid: true,
              ) !=
              backupMagic) {
        throw const BackupException('This file is not a Kast backup');
      }
      return BackupReader._(
        input,
        Uint8List.sublistView(
          head,
          backupMagic.length,
          backupMagic.length + backupSaltLength,
        ),
        Uint8List.sublistView(head, backupMagic.length + backupSaltLength),
      );
    } on Object {
      await input.close();
      rethrow;
    }
  }

  final RandomAccessFile _in;
  final Uint8List salt;
  final Uint8List _prefix;
  late BackupCipher _open;
  int _frame = 0;
  bool _sawLast = false;
  Uint8List _buffer = Uint8List(0);
  int _at = 0;

  void start(BackupCipher open) => _open = open;

  /// The next frame's content, or null after the last one.
  Future<Uint8List?> _next() async {
    if (_sawLast) return null;
    final lengthBytes = await _in.read(4);
    if (lengthBytes.length != 4) {
      throw const BackupException('The backup is incomplete');
    }
    final length = ByteData.sublistView(lengthBytes).getUint32(0);
    if (length > _maxSealed) {
      throw const BackupException('The backup is damaged');
    }
    final sealed = await _in.read(length);
    if (sealed.length != length) {
      throw const BackupException('The backup is incomplete');
    }
    final nonce = backupNonce(_prefix, _frame);
    // A frame says itself whether it is the last: try what the file's length
    // suggests first, so that an honest file costs one attempt per frame
    final atEnd = await _in.position() == await _in.length();
    for (final last in [atEnd, !atEnd]) {
      try {
        final plain = await _open(
          sealed,
          nonce,
          Uint8List.fromList([if (last) 1 else 0]),
        );
        if (last != atEnd) {
          throw BackupException(
            last
                ? 'The backup has something after its end'
                : 'The backup is incomplete',
          );
        }
        _frame++;
        _sawLast = last;
        return plain;
      } on BackupException {
        rethrow;
      } on Object catch (_) {
        // Not sealed that way
      }
    }
    throw BackupException(
      _frame == 0
          ? 'Wrong passphrase, or the backup is damaged'
          : 'The backup is damaged',
    );
  }

  /// Exactly [count] bytes of the content.
  Future<Uint8List> _take(int count) async {
    final out = BytesBuilder(copy: false);
    var need = count;
    while (need > 0) {
      if (_at == _buffer.length) {
        final next = await _next();
        if (next == null) {
          throw const BackupException('The backup is incomplete');
        }
        _buffer = next;
        _at = 0;
        continue;
      }
      final n = need < _buffer.length - _at ? need : _buffer.length - _at;
      out.add(Uint8List.sublistView(_buffer, _at, _at + n));
      _at += n;
      need -= n;
    }
    return out.takeBytes();
  }

  Future<Map<String, dynamic>> manifest() async {
    final length = ByteData.sublistView(await _take(4)).getUint32(0);
    if (length > 256 << 20) {
      throw const BackupException('The backup is damaged');
    }
    try {
      return jsonDecode(utf8.decode(await _take(length)))
          as Map<String, dynamic>;
    } on FormatException {
      throw const BackupException('The backup is damaged');
    }
  }

  /// The next [size] bytes, written to [to].
  Future<void> fileTo(File to, int size) async {
    final out = await to.open(mode: FileMode.write);
    try {
      var left = size;
      while (left > 0) {
        final n = left < backupFrame ? left : backupFrame;
        await out.writeFrom(await _take(n));
        left -= n;
      }
      await out.flush();
    } finally {
      await out.close();
    }
  }

  /// Checks that nothing is left, and closes the file.
  Future<void> finish() async {
    try {
      if (_at != _buffer.length || await _next() != null || !_sawLast) {
        throw const BackupException('The backup has something after its end');
      }
    } finally {
      await close();
    }
  }

  Future<void> close() async {
    try {
      await _in.close();
    } on Object catch (_) {}
  }
}

/// The name a file goes by inside a backup: its last path segment
String backupName(String path) => path.substring(path.lastIndexOf('/') + 1);

/// The files a saved profile points to, by where the profile says they are.
/// [messages] says whether to include pictures and files of conversations, or
/// only profile pictures.
Set<String> backupPaths(
  Map<String, dynamic> profile, {
  required bool messages,
}) {
  final paths = <String>{};
  void add(Object? p) {
    if (p is String && p.isNotEmpty) paths.add(p);
  }

  add(profile['my_avatar_file']);
  for (final c in (profile['contacts'] as List?) ?? const []) {
    if (c is! Map) continue;
    add(c['chosen_avatar']);
    add(c['avatar']);
    if (!messages) continue;
    for (final m in (c['history'] as List?) ?? const []) {
      if (m is Map) add(m['file']);
    }
  }
  return paths;
}

/// Point a restored profile's files at [dir], and forget those not in
/// [restored] (names as [backupName] gives them).
void backupRelocate(
  Map<String, dynamic> profile,
  String dir,
  Set<String> restored,
) {
  String? move(Object? p) {
    if (p is! String || p.isEmpty) return null;
    final name = backupName(p);
    return restored.contains(name) ? '$dir/$name' : null;
  }

  void field(Map<dynamic, dynamic> m, String key) {
    if (!m.containsKey(key)) return;
    final to = move(m[key]);
    if (to == null) {
      m.remove(key);
    } else {
      m[key] = to;
    }
  }

  field(profile, 'my_avatar_file');
  for (final c in (profile['contacts'] as List?) ?? const []) {
    if (c is! Map) continue;
    field(c, 'chosen_avatar');
    field(c, 'avatar');
    for (final m in (c['history'] as List?) ?? const []) {
      if (m is Map) field(m, 'file');
    }
  }
}
