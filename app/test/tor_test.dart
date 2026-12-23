import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/tor.dart';

/// Stands in for Tor: a SOCKS5 server that notes the name and port it was
/// asked for and connects to [target] whatever that name was. A name starting
/// with "gone" is not found.
Future<ServerSocket> socks(int target, List<String> asked) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((client) async {
    final held = <int>[];
    Socket? far;
    var step = 0;
    client.listen(
      (data) async {
        if (step == 2) {
          far?.add(data);
          return;
        }
        held.addAll(data);
        if (step == 0 && held.length >= 3) {
          held.removeRange(0, 3);
          client.add([5, 0]);
          step = 1;
        }
        if (step == 1 && held.length >= 5 && held.length >= 7 + held[4]) {
          final name = utf8.decode(held.sublist(5, 5 + held[4]));
          final at = 5 + held[4];
          asked.add('$name:${held[at] << 8 | held[at + 1]}');
          step = 2;
          if (name.startsWith('gone')) {
            client.add([5, 4, 0, 1, 0, 0, 0, 0, 0, 0]);
            await client.close();
            return;
          }
          final there = far = await Socket.connect(
            InternetAddress.loopbackIPv4,
            target,
          );
          client.add([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
          there.listen(client.add, onDone: client.destroy, onError: (_) {});
        }
      },
      onDone: () => far?.destroy(),
      onError: (_) {},
    );
  });
  return server;
}

void main() {
  late HttpServer web;
  late ServerSocket proxy;
  final asked = <String>[];

  setUp(() async {
    asked.clear();
    web = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    web.listen((req) async {
      if (WebSocketTransformer.isUpgradeRequest(req)) {
        final socket = await WebSocketTransformer.upgrade(req);
        socket.listen((m) => socket.add('heard $m'));
        return;
      }
      final body = await req.fold<int>(0, (n, chunk) => n + chunk.length);
      req.response.write('${req.method} ${req.uri.path} $body');
      await req.response.close();
    });
    proxy = await socks(web.port, asked);
    Tor.usePort(proxy.port);
  });

  tearDown(() async {
    Tor.usePort(null);
    await proxy.close();
    await web.close(force: true);
  });

  test('a hidden service is an address that ends in .onion', () {
    expect(isOnion('abcdefgh.onion'), isTrue);
    expect(isOnion('ABC.ONION'), isTrue);
    expect(isOnion('onion.example.org'), isFalse);
    expect(isOnion('127.0.0.1'), isFalse);
  });

  test('a request goes through Tor, which is given the name', () async {
    final client = torClient();
    final req = await client.getUrl(Uri.parse('http://kastrelay.onion/c/x'));
    final res = await req.close();
    expect(await utf8.decodeStream(res), 'GET /c/x 0');
    expect(asked, ['kastrelay.onion:80']);
    client.close(force: true);
  });

  test('a body is carried, and the connection is used again', () async {
    final client = torClient();
    for (var i = 0; i < 3; i++) {
      final req = await client.postUrl(Uri.parse('http://kastrelay.onion/b'));
      req.add(Uint8List(100000));
      final res = await req.close();
      expect(await utf8.decodeStream(res), 'POST /b 100000');
    }
    expect(asked, hasLength(1));
    client.close(force: true);
  });

  test('a WebSocket goes through Tor', () async {
    final socket = await WebSocket.connect(
      'ws://kastrelay.onion/down',
      customClient: torClient(),
    );
    socket.add('this');
    expect(await socket.first, 'heard this');
    expect(asked, ['kastrelay.onion:80']);
    await socket.close();
  });

  test('a port in the address is the one Tor is asked for', () async {
    final socket = await WebSocket.connect(
      'ws://kastrelay.onion:8787/down',
      customClient: torClient(),
    );
    await socket.close();
    final client = torClient();
    final req = await client.getUrl(Uri.parse('http://kastrelay.onion:81/'));
    await (await req.close()).drain<void>();
    expect(asked, ['kastrelay.onion:8787', 'kastrelay.onion:81']);
    client.close(force: true);
  });

  test('a service Tor does not find is said to be so', () async {
    final client = torClient();
    await expectLater(
      client.getUrl(Uri.parse('http://gone.onion/')),
      throwsA(
        isA<SocketException>().having(
          (e) => e.message,
          'message',
          contains('did not find gone.onion'),
        ),
      ),
    );
    client.close(force: true);
  });

  test('only what needs Tor gets a client that uses it', () async {
    // Through the stand-in: answered. Direct: no such host.
    final onion = relayClient(Uri.parse('http://x.onion'), tor: false);
    final res = await (await onion.getUrl(Uri.parse('http://x.onion/')))
        .close();
    expect(res.statusCode, 200);
    await res.drain<void>();
    onion.close(force: true);
    final plain = relayClient(Uri.parse('http://127.0.0.1'), tor: false);
    final direct = await (await plain.getUrl(
      Uri.parse('http://127.0.0.1:${web.port}/'),
    )).close();
    await direct.drain<void>();
    expect(asked, ['x.onion:80']);
    plain.close(force: true);
  });
}
