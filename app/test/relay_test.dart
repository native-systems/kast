import 'dart:typed_data';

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

  test('an address is kept as it is read, not as it was typed', () {
    // Capitals in the scheme and the name, the usual port, a slash
    expect(
      relayAddress('HTTP://Relay.Example.org'),
      'http://relay.example.org',
    );
    expect(
      relayAddress('HTTPS://RELAY.example.org:443/'),
      'https://relay.example.org',
    );
    expect(relayAddress('Http://10.0.0.2:80'), 'http://10.0.0.2');
    expect(
      relayAddress('https://relay.example.org:8443/kast/'),
      'https://relay.example.org:8443/kast',
    );
    expect(relayAddress('http://[FD00::1]:8787'), 'http://[fd00::1]:8787');
    // Made whole once, an address stays what it is
    for (final typed in [
      'relay.example.org',
      'HTTP://Relay.Example.org:8080/a/',
      '192.168.1.20:8787',
      'http://[fd00::1]:8787',
      'KastRelayAbcdefgh.onion',
    ]) {
      final whole = relayAddress(typed)!;
      expect(relayAddress(whole), whole, reason: typed);
    }
    // A name is plain letters, digits, dots and hyphens, with nothing
    // unseen and no space in it
    for (final no in [
      'https://relay.example.org\u202E',
      'https://relay\u200B.example.org',
      'https://relay .example.org',
      r'https://relay.example.org\@other.example',
      'https://rеlay.example.org',
      'https://relay.example.org.',
      'https://-relay.example.org',
      'https://relay.example.org#x',
      'https://',
    ]) {
      expect(relayAddress(no), isNull, reason: no);
    }
  });

  test('whether an address is protected goes by how it is read', () {
    expect(relayUnprotected('http://relay.example.org'), isTrue);
    // As typed before addresses were made plain, and kept that way
    expect(relayUnprotected('HTTP://relay.example.org'), isTrue);
    expect(relayUnprotected('Http://Relay.Example.org:8080'), isTrue);
    expect(relayUnprotected('http://192.168.1.20:8787'), isTrue);
    expect(relayUnprotected('https://relay.example.org'), isFalse);
    expect(relayUnprotected('HTTPS://relay.example.org'), isFalse);
    // Tor encrypts the way to a hidden service and knows who answers
    expect(relayUnprotected('http://kastrelayabcdefgh.onion'), isFalse);
    expect(relayUnprotected('HTTP://KastRelayAbcdefgh.ONION'), isFalse);
    expect(relayUnprotected('http://onion.example.org'), isTrue);
    expect(relayUnprotected(null), isFalse);

    // Setting up sends the setup key and the account's secret: a question
    // first, unless the relay is on this network or a hidden service
    expect(relaySetupExposed('http://relay.example.org'), isTrue);
    expect(
      relaySetupExposed(relayAddress('HTTP://Relay.example.org')!),
      isTrue,
    );
    expect(relaySetupExposed('http://203.0.113.7:8787'), isTrue);
    expect(relaySetupExposed('http://raspberrypi.local:8787'), isTrue);
    expect(relaySetupExposed('http://192.168.1.20:8787'), isFalse);
    expect(relaySetupExposed('http://10.0.0.2'), isFalse);
    expect(relaySetupExposed('http://kastrelayabcdefgh.onion'), isFalse);
    expect(relaySetupExposed('https://relay.example.org'), isFalse);

    // Where a relay is, for a line that has no room for the whole address
    expect(
      relayOrigin('HTTP://Relay.Example.org:8080/a/b'),
      'http://relay.example.org:8080',
    );
    expect(
      relayOrigin('https://relay.example.org'),
      'https://relay.example.org',
    );
    expect(relayOrigin('https://rеlay.example.org'), isNull);
    expect(relayOrigin(null), isNull);
  });

  test('the SHA-256 of a file is what sha256sum prints', () {
    expect(
      sha256Hex(Uint8List(0)),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      sha256Hex(Uint8List.fromList('abc'.codeUnits)),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    // Longer than one block, and not a whole number of them
    expect(
      sha256Hex(Uint8List.fromList(List.filled(1000, 0x61))),
      '41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3',
    );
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
