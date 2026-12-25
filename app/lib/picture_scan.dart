// What a picture file holds besides its picture. A photo's file says where
// and when it was taken and with which phone, and may carry comments and a
// small copy of the picture as it was before it was cropped. The app sends
// none of that: this is how it checks, on the bytes it is about to send.
//
// It can be tried on any file:
//   cd app && PICTURES=some.jpg flutter test tool/picture_check_test.dart

import 'dart:convert';
import 'dart:typed_data';

/// Whether these are the bytes of a GIF
bool isGif(Uint8List b) =>
    b.length >= 6 &&
    b[0] == 0x47 &&
    b[1] == 0x49 &&
    b[2] == 0x46 &&
    b[3] == 0x38 &&
    (b[4] == 0x37 || b[4] == 0x39) &&
    b[5] == 0x61;

/// What a JPEG or PNG file holds besides its picture, each thing by a short
/// name: `Exif (Make, Model, GPS position)`, `XMP`, `comment`. Empty when
/// it holds the picture and nothing else. Null when the bytes are not a
/// whole JPEG or PNG, of which nothing can be said.
///
/// Whatever is not known to be part of the picture counts as something
/// else. A colour profile is part of the picture.
List<String>? pictureExtras(Uint8List bytes) {
  if (bytes.length >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
    return _jpegExtras(bytes);
  }
  if (_startsWith(bytes, 0, bytes.length, '\u0089PNG\r\n\u001a\n')) {
    return _pngExtras(bytes);
  }
  return null;
}

bool _startsWith(Uint8List b, int at, int end, String ascii) {
  if (at + ascii.length > end) return false;
  for (var i = 0; i < ascii.length; i++) {
    if (b[at + i] != ascii.codeUnitAt(i)) return false;
  }
  return true;
}

List<String>? _jpegExtras(Uint8List b) {
  final found = <String>[];
  var i = 2;
  while (true) {
    // A marker: FF, perhaps repeated, then what it is
    if (i >= b.length || b[i] != 0xFF) return null;
    while (i < b.length && b[i] == 0xFF) {
      i++;
    }
    if (i >= b.length) return null;
    final marker = b[i++];
    if (marker == 0xD9) {
      // The end of the picture: nothing belongs after it
      if (i < b.length) {
        found.add('${b.length - i} bytes after the end of the picture');
      }
      return found;
    }
    // Markers that stand alone
    if ((marker >= 0xD0 && marker <= 0xD7) || marker == 0x01) continue;
    if (i + 2 > b.length) return null;
    final length = (b[i] << 8) | b[i + 1];
    if (length < 2 || i + length > b.length) return null;
    final at = i + 2;
    final end = i + length;
    final extra = _jpegSegment(b, marker, at, end);
    if (extra != null) found.add(extra);
    i = end;
    if (marker != 0xDA) continue;
    // After the start of a scan come the pixels themselves, up to the next
    // marker: FF followed by anything but 00, a restart or another FF
    while (true) {
      if (i + 1 >= b.length) return null;
      if (b[i] != 0xFF) {
        i++;
        continue;
      }
      final next = b[i + 1];
      if (next == 0x00 || (next >= 0xD0 && next <= 0xD7)) {
        i += 2;
      } else if (next == 0xFF) {
        i++;
      } else {
        break;
      }
    }
  }
}

/// What one part of a JPEG is, if it is not part of the picture
String? _jpegSegment(Uint8List b, int marker, int at, int end) {
  switch (marker) {
    case 0xE0:
      if (_startsWith(b, at, end, 'JFIF\u0000')) {
        // The header every JPEG may have; it has room for a small copy
        final small = at + 14 <= end && (b[at + 12] != 0 || b[at + 13] != 0);
        return small ? 'a small copy of the picture (JFIF)' : null;
      }
      if (_startsWith(b, at, end, 'JFXX\u0000')) {
        return 'a small copy of the picture (JFXX)';
      }
      return 'APP0';
    case 0xE1:
      if (_startsWith(b, at, end, 'Exif\u0000\u0000')) {
        return _exif(Uint8List.sublistView(b, at + 6, end));
      }
      if (_startsWith(b, at, end, 'http://ns.adobe.com/x')) return 'XMP';
      return 'APP1';
    case 0xE2:
      if (_startsWith(b, at, end, 'ICC_PROFILE\u0000')) return null;
      if (_startsWith(b, at, end, 'MPF\u0000')) return 'more pictures (MPF)';
      return 'APP2';
    case 0xED:
      return _startsWith(b, at, end, 'Photoshop 3.0\u0000') ? 'IPTC' : 'APP13';
    case 0xEE:
      // Says how the colours are stored, and nothing else
      return _startsWith(b, at, end, 'Adobe') ? null : 'APP14';
    case 0xFE:
      return 'comment';
  }
  if (marker >= 0xE0 && marker <= 0xEF) return 'APP${marker - 0xE0}';
  if (marker >= 0xF0 && marker <= 0xFD) return 'JPG${marker - 0xF0}';
  // Tables, frames and scans: the picture
  return null;
}

const _exifNames = {
  0x010E: 'ImageDescription',
  0x010F: 'Make',
  0x0110: 'Model',
  0x0112: 'Orientation',
  0x0131: 'Software',
  0x0132: 'DateTime',
  0x013B: 'Artist',
  0x8298: 'Copyright',
  0x9003: 'DateTimeOriginal',
  0x9004: 'DateTimeDigitized',
  0x927C: 'MakerNote',
  0x9286: 'UserComment',
  0xA420: 'ImageUniqueID',
  0xA430: 'CameraOwnerName',
  0xA431: 'BodySerialNumber',
  0xA433: 'LensMake',
  0xA434: 'LensModel',
  0xA435: 'LensSerialNumber',
};

/// Exif data by the tags worth naming in it; [tiff] starts at its byte
/// order mark. Never fails: what cannot be followed is left unnamed.
String _exif(Uint8List tiff) {
  final names = <String>[];
  try {
    final little = tiff[0] == 0x49 && tiff[1] == 0x49;
    final data = ByteData.sublistView(tiff);
    final endian = little ? Endian.little : Endian.big;
    // The tags of one directory, and where the next one is
    int directory(int offset, void Function(int tag, int value) each) {
      final count = data.getUint16(offset, endian);
      for (var n = 0; n < count; n++) {
        final entry = offset + 2 + 12 * n;
        each(data.getUint16(entry, endian), data.getUint32(entry + 8, endian));
      }
      return data.getUint32(offset + 2 + 12 * count, endian);
    }

    void named(int tag, int value) {
      final name = _exifNames[tag];
      if (name != null && !names.contains(name)) names.add(name);
    }

    int? details;
    int? gps;
    final next = directory(data.getUint32(4, endian), (tag, value) {
      named(tag, value);
      if (tag == 0x8769) details = value;
      if (tag == 0x8825) gps = value;
    });
    if (details != null) directory(details!, named);
    if (gps != null) {
      var position = false;
      directory(gps!, (tag, value) {
        // Latitude, longitude
        if (tag == 2 || tag == 4) position = true;
      });
      names.add(position ? 'GPS position' : 'GPS');
    }
    if (next != 0) names.add('a small copy of the picture');
  } on Object {
    // Damaged, or cut short: it is Exif all the same
  }
  return names.isEmpty ? 'Exif' : 'Exif (${names.join(', ')})';
}

/// The parts of a PNG that make its picture, or say how its colours are to
/// be read. Any other part is something else.
const _pngPicture = {
  'IHDR', 'PLTE', 'IDAT', 'IEND', 'tRNS', 'gAMA', 'cHRM', 'sRGB', 'iCCP',
  'sBIT', 'bKGD', 'pHYs', 'cICP', 'mDCV', 'cLLI', 'acTL', 'fcTL', 'fdAT', //
};

List<String>? _pngExtras(Uint8List b) {
  final found = <String>[];
  final data = ByteData.sublistView(b);
  var i = 8;
  while (true) {
    if (i + 12 > b.length) return null;
    final length = data.getUint32(i);
    final type = latin1.decode(b.sublist(i + 4, i + 8));
    final at = i + 8;
    final end = at + length;
    if (end + 4 > b.length) return null;
    i = end + 4;
    if (type == 'IEND') {
      if (i < b.length) {
        found.add('${b.length - i} bytes after the end of the picture');
      }
      return found;
    }
    if (_pngPicture.contains(type)) continue;
    switch (type) {
      case 'tEXt' || 'zTXt' || 'iTXt':
        // Named by its keyword, which ends at the first zero byte
        var stop = at;
        while (stop < end && stop - at < 79 && b[stop] != 0) {
          stop++;
        }
        final keyword = latin1
            .decode(b.sublist(at, stop))
            .replaceAll(RegExp(r'[^\x20-\x7e]'), '?');
        found.add(
          keyword.startsWith('XML:com.adobe.xmp') ? 'XMP' : 'text ($keyword)',
        );
      case 'eXIf':
        found.add(_exif(Uint8List.sublistView(b, at, end)));
      case 'tIME':
        found.add('time of the last change');
      default:
        found.add('chunk ${type.replaceAll(RegExp(r'[^A-Za-z]'), '?')}');
    }
  }
}
