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
    // A bare numeric address on the local network has no certificate
    expect(relayAddress('172.20.10.3:8788'), 'http://172.20.10.3:8788');
    expect(relayAddress('192.168.1.20:8787'), 'http://192.168.1.20:8787');
    // A Tor hidden service has no certificate either
    expect(
      relayAddress('kastrelayabcdefgh.onion'),
      'http://kastrelayabcdefgh.onion',
    );
    expect(relayAddress('https://x.onion'), 'https://x.onion');
    expect(relayAddress('10.0.0.2'), 'http://10.0.0.2');
    expect(relayAddress('127.0.0.1:8787'), 'http://127.0.0.1:8787');
    // Anything else stays HTTPS unless http:// is typed
    expect(relayAddress('172.32.0.1:8787'), 'https://172.32.0.1:8787');
    expect(relayAddress('203.0.113.7:8787'), 'https://203.0.113.7:8787');
    expect(
      relayAddress('192.168.1.20.example.org'),
      'https://192.168.1.20.example.org',
    );
    expect(relayAddress('https://192.168.1.20'), 'https://192.168.1.20');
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

  test('a hidden service is shown by the two ends of its name', () {
    // Made up: the name of the key that is 32 bytes of 0x11
    const name = 'ceirceirceirceirceirceirceirceirceirceirceirceircei7l4yd';
    expect(name.length, 56);
    expect(shortOnion('$name.onion'), 'ceirce…i7l4yd.onion');
    expect(
      shortOnion('You offered Emu your relay at $name.onion · 22:25'),
      'You offered Emu your relay at ceirce…i7l4yd.onion · 22:25',
    );
    expect(
      shortOnion('http://$name.onion:8787'),
      'http://ceirce…i7l4yd.onion:8787',
    );
    // Anything else is left as it is, an older or shorter name included
    expect(shortOnion('relay.example.org'), 'relay.example.org');
    expect(shortOnion('expyuzz4wqqyqhjn.onion'), 'expyuzz4wqqyqhjn.onion');
    expect(shortOnion(shortOnion('$name.onion')), 'ceirce…i7l4yd.onion');
  });
}
