import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/group_move.dart';

void main() {
  // The same values as the Linux client's tests, so the two agree
  const head = 'VLD0:abc:def';

  test('a head tag is short and stable', () {
    expect(headTag(head), '7e43d17e327a7e55');
    expect(headTag(head), isNot(headTag('VLD0:abc:deg')));
  });

  test('the proof of a move names the new record without revealing it', () {
    final proof = moveProof(head);
    expect(
      proof,
      '461322c03dfccfb405d833da0c0a9b2714700d03791002f68c39f754c9c42543',
    );
    expect(proof.contains('abc'), isFalse);
    expect(proof, isNot(moveProof('VLD0:abc:deg')));
  });

  test('a sealed group value is bound to group, record and kind', () {
    // The same value as in src/main.rs
    expect(
      utf8.decode(groupAad('gid1', 'VLD0:abc:def', 'm')),
      'kast-group|m|gid1|7e43d17e327a7e55',
    );
    expect(
      groupAad('gid1', 'VLD0:abc:def', 'h'),
      isNot(groupAad('gid1', 'VLD0:abc:def', 'm')),
    );
  });
}
