import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/relay.dart';

void main() {
  test('a channel is the SHA-256 of its secret', () {
    // The same vector as the relay's own test: 32 zero bytes
    expect(
      relayChannel('00' * 32),
      '66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925',
    );
  });

  test('a secret that is not 32 bytes of hex opens nothing', () {
    expect(relayChannel(''), isNull);
    expect(relayChannel('00' * 31), isNull);
    expect(relayChannel('zz' * 32), isNull);
    expect(relayChannel('AB' * 32), isNull);
  });

  test('addresses are made whole or refused', () {
    expect(relayAddress('relay.example.org'), 'https://relay.example.org');
    expect(
      relayAddress(' https://relay.example.org/// '),
      'https://relay.example.org',
    );
    expect(relayAddress('http://10.0.0.2:8787'), 'http://10.0.0.2:8787');
    expect(relayAddress(''), isNull);
    expect(relayAddress('ftp://relay.example.org'), isNull);
    expect(relayAddress('https://user:pw@relay.example.org'), isNull);
    expect(relayAddress('https://relay.example.org/?x=1'), isNull);
  });

  test('blob ids are 32 hex characters', () {
    expect(isBlobId('0123456789abcdef0123456789abcdef'), isTrue);
    expect(isBlobId('../../etc/passwd'), isFalse);
    expect(isBlobId('0123456789ABCDEF0123456789abcdef'), isFalse);
  });
}
