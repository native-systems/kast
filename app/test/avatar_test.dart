import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/main.dart';

void main() {
  test('a generated picture is the same every time for one conversation', () {
    final a = avatarBlend('conv-maya') as LinearGradient;
    final b = avatarBlend('conv-maya') as LinearGradient;
    expect(a.colors, b.colors);
    expect(a.begin, b.begin);
  });

  test('it blends two or three colours, and conversations differ', () {
    final seen = <String>{};
    for (var i = 0; i < 200; i++) {
      final g = avatarBlend('conversation-$i') as LinearGradient;
      expect(g.colors.length, anyOf(2, 3));
      // Dark enough for the white initial on top
      for (final c in g.colors) {
        expect(HSLColor.fromColor(c).lightness, lessThan(0.6));
      }
      seen.add('${g.colors.first.toARGB32()}');
    }
    expect(seen.length, greaterThan(100));
  });
}
