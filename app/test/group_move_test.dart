import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/group_move.dart';

void main() {
  test('a record\'s tag', () {
    expect(headTag('VLD0:abc:def'), '7e43d17e327a7e55');
    expect(headTag('VLD0:abc:def'), isNot(headTag('VLD0:abc:deg')));
  });
}
