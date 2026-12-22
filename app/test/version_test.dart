import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/main.dart';

void main() {
  test('the version shown in Settings is the one in pubspec.yaml', () {
    final line = File('pubspec.yaml')
        .readAsLinesSync()
        .firstWhere((l) => l.startsWith('version:'));
    expect(line.split(':')[1].trim().split('+').first, kastVersion);
  });
}
