// The parts of a voice call that need neither the network nor the phone.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/call.dart';

void main() {
  const id = '00112233445566778899aabbccddeeff';

  test('call messages are recognised, and nothing else', () {
    final key = base64.encode(Uint8List(32));
    final ring = '$callPrefix${jsonEncode({'t': 'ring', 'id': id, 'k': key})}';
    expect(callParse(ring)?['t'], 'ring');
    expect(callParse('$callPrefix{"t":"end","id":"$id"}')?['t'], 'end');
    expect(callParse('hello'), isNull);
    expect(callParse('$callPrefix{"t":"ring","id":"$id"}'), isNull);
    expect(callParse('$callPrefix{"t":"ring","id":"$id","k":"AAAA"}'), isNull);
    expect(callParse('$callPrefix{"t":"end","id":"../x"}'), isNull);
    expect(callParse('${callPrefix}not json'), isNull);
    expect(callParse('$callPrefix[1]'), isNull);
  });

  test('the relay address of each direction', () {
    final channel = 'ab' * 32;
    expect(
      callUri('https://relay.example.org', channel, id, 0, true).toString(),
      'wss://relay.example.org/c/$channel/call/$id/0/up',
    );
    expect(
      callUri('http://10.0.0.2:8787', channel, id, 1, false).toString(),
      'ws://10.0.0.2:8787/c/$channel/call/$id/1/down',
    );
  });

  test('nonces differ by side and by number', () {
    final seen = <String>{};
    for (final side in [0, 1]) {
      for (final n in [1, 2, 255, 256, 1 << 40]) {
        final nonce = callNonce(side, n);
        expect(nonce.length, 24);
        expect(seen.add(base64.encode(nonce)), isTrue);
      }
    }
  });

  test('frames keep their number and content', () {
    final sealed = Uint8List.fromList(List.generate(76, (i) => i));
    final (n, body) = callUnpack(callPack(123456789012, sealed))!;
    expect(n, 123456789012);
    expect(body, sealed);
    // Too short to hold a sealed frame, or longer than a relay forwards
    expect(callUnpack(Uint8List(20)), isNull);
    expect(callUnpack(Uint8List(callMaxFrame + 1)), isNull);
  });

  test('lengths and clocks read naturally', () {
    expect(callLength(const Duration(seconds: 45)), '45 s');
    expect(callLength(const Duration(seconds: 200)), '3 min');
    expect(callLength(const Duration(minutes: 75)), '1 h 15 min');
    expect(callClock(const Duration(seconds: 7)), '0:07');
    expect(callClock(const Duration(seconds: 760)), '12:40');
    expect(callClock(const Duration(seconds: 3723)), '1:02:03');
  });
}
