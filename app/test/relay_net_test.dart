// The parts of the personal relay's connection that need no network.

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/relay_net.dart';

void main() {
  const account =
      '66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925';

  test('a request for another relay names it whole, port included', () {
    final via = relayVia(
      'https://mine.example.org',
      account,
      Uri.parse('https://theirs.example.net/c/abc/b/123'),
    );
    expect(
      via.toString(),
      'https://mine.example.org/a/$account/via/'
      'aHR0cHM6Ly90aGVpcnMuZXhhbXBsZS5uZXQ6NDQz/c/abc/b/123',
    );
    // aHR0… is https://theirs.example.net:443
  });

  test('a plain address and its port are kept', () {
    final via = relayVia(
      'http://10.0.0.2:8787',
      account,
      Uri.parse('http://10.0.0.3:8788/c/abc/call/1/0/up'),
    );
    expect(via.host, '10.0.0.2');
    expect(via.port, 8787);
    expect(via.pathSegments[3], 'aHR0cDovLzEwLjAuMC4zOjg3ODg');
    expect(via.path.endsWith('/c/abc/call/1/0/up'), isTrue);
  });

  test('the greeting says what is left and what changed', () {
    final hello = RelayHello({
      'boot': 'ab12',
      'attached': true,
      'records': 3,
      'routes': ['VLD0:r'],
      'dirty': ['VLD0:k:e'],
      'dead_remotes': <String>[],
    });
    expect(hello.boot, 'ab12');
    expect(hello.attached, isTrue);
    expect(hello.records, 3);
    expect(hello.routes, ['VLD0:r']);
    expect(hello.dirty, ['VLD0:k:e']);
    expect(hello.deadRemotes, isEmpty);
    // A relay that says nothing is one that knows nothing of us
    final empty = RelayHello({});
    expect(empty.records, 0);
    expect(empty.attached, isFalse);
  });
}
