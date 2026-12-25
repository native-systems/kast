// Says what picture files hold besides their picture, as the app itself
// checks before it sends one. To see what a picture that was sent holds,
// save it from the conversation on the receiving phone, copy it here, and
//
//   cd app && PICTURES=/path/one.jpg:/path/two.png \
//       flutter test tool/picture_check_test.dart
//
// A picture the app sent must come out as "nothing but the picture"; the
// run fails if one holds more.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/picture_scan.dart';

void main() {
  test('pictures hold nothing but the picture', () {
    final files = (Platform.environment['PICTURES'] ?? '')
        .split(':')
        .where((f) => f.isNotEmpty)
        .toList();
    if (files.isEmpty) {
      fail('Name the files in PICTURES, separated by colons');
    }
    final more = <String>[];
    for (final name in files) {
      final bytes = File(name).readAsBytesSync();
      final extras = pictureExtras(bytes);
      final said = extras == null
          ? isGif(bytes)
                ? 'a GIF, which is not looked into'
                : 'not a whole JPEG or PNG'
          : extras.isEmpty
          ? 'nothing but the picture'
          : extras.join('; ');
      // ignore: avoid_print
      print('$name: $said');
      if (extras == null || extras.isNotEmpty) more.add(name);
    }
    expect(more, isEmpty);
  });
}
