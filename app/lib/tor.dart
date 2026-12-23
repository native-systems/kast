// Connections to relays through Tor.
//
// The app carries a Tor client of its own, so that nobody has to install
// one: neither the person who wants their phone's address hidden from a
// relay, nor a contact who is offered a relay that is a Tor hidden service.
// Tor runs inside the app and takes connections on a port of this phone
// (SOCKS5). This file starts it when it is first needed and opens
// connections through it, in a form Dart's HTTP client and WebSockets use
// like any other.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _native = MethodChannel('kast/native');

/// Whether a host is a Tor hidden service, which only Tor can reach
bool isOnion(String host) => host.toLowerCase().endsWith('.onion');

/// How long a connection through Tor may take to be made. A hidden service
/// is found in several steps, each across the Tor network.
const torConnectTimeout = Duration(seconds: 60);

/// The Tor client inside the app
class Tor {
  Tor._();

  static int? _port;
  static Future<int>? _starting;

  /// How far Tor has come in joining its network, 0 to 100; null while it
  /// is not running
  static final ValueNotifier<int?> progress = ValueNotifier(null);

  static bool get ready => _port != null;

  /// Start Tor if it is not running and wait until it can carry
  /// connections. Returns the port it listens on.
  static Future<int> ensure() {
    if (_port case final port?) return Future.value(port);
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  static Future<int> _start() async {
    progress.value = 0;
    try {
      await _native.invokeMethod<void>('torStart');
      // The first start fetches Tor's directory; later ones find it on disk
      for (var i = 0; i < 240; i++) {
        final state = await _native.invokeMapMethod<String, int>('torState');
        final now = state?['progress'] ?? 0;
        final port = state?['port'] ?? 0;
        progress.value = now;
        if (now >= 100 && port > 0) {
          _port = port;
          return port;
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } on PlatformException catch (e) {
      await stop();
      throw SocketException('Tor could not be started: ${e.message}');
    } on MissingPluginException {
      await stop();
      throw const SocketException('Tor is not part of this build');
    }
    final reached = progress.value ?? 0;
    await stop();
    throw SocketException('Tor did not connect (stopped at $reached%)');
  }

  /// Stop Tor. The next connection that needs it starts it again.
  static Future<void> stop() async {
    _port = null;
    progress.value = null;
    try {
      await _native.invokeMethod<void>('torStop');
    } on Object catch (_) {}
  }

  /// A SOCKS5 server to use in place of the app's own Tor, for tests
  @visibleForTesting
  static void usePort(int? port) {
    _port = port;
    progress.value = port == null ? null : 100;
  }
}

/// A web client whose connections all go through Tor
HttpClient torClient() => HttpClient()
  ..connectionTimeout = torConnectTimeout
  ..connectionFactory = (uri, _, _) {
    var cancelled = false;
    Socket? made;
    final tls = uri.isScheme('https');
    // A WebSocket's address without a port arrives here with port 0
    final port = uri.port != 0 ? uri.port : (tls ? 443 : 80);
    final socket = torConnect(uri.host, port, tls: tls).then((socket) {
      if (cancelled) socket.destroy();
      return made = socket;
    });
    return Future.value(
      ConnectionTask.fromSocket(socket, () {
        cancelled = true;
        made?.destroy();
      }),
    );
  };

/// A web client for an address: through Tor if [tor] says so, and always
/// for a hidden service
HttpClient relayClient(Uri uri, {required bool tor}) =>
    tor || isOnion(uri.host) ? torClient() : HttpClient();

/// A connection to [host] made by Tor, which also looks the name up, so
/// that nothing about the destination leaves this phone outside Tor.
Future<Socket> torConnect(String host, int port, {required bool tls}) async {
  final name = utf8.encode(host);
  if (name.isEmpty || name.length > 255) {
    throw SocketException('not a host name: $host');
  }
  final proxy = await Tor.ensure();
  final Socket socket;
  try {
    socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      proxy,
      timeout: const Duration(seconds: 5),
    );
  } on SocketException {
    // Tor is gone: start it afresh the next time
    unawaited(Tor.stop());
    throw const SocketException('Tor is not running');
  }
  final reader = _Reader(socket);
  try {
    socket.setOption(SocketOption.tcpNoDelay, true);
    // SOCKS5: no authentication, then "connect to this name and port"
    socket.add([5, 1, 0]);
    final hello = await reader.take(2);
    if (hello[0] != 5 || hello[1] != 0) {
      throw const SocketException('Tor did not accept the connection');
    }
    socket.add([5, 1, 0, 3, name.length, ...name, port >> 8, port & 0xff]);
    final head = await reader.take(4);
    if (head[0] != 5 || head[1] != 0) {
      throw SocketException(_refusal(head[1], host));
    }
    // The address Tor connected from, which says nothing: skipped
    final rest = switch (head[3]) {
      1 => 6,
      4 => 18,
      3 => (await reader.take(1))[0] + 2,
      _ => throw const SocketException('Tor answered strangely'),
    };
    await reader.take(rest);
  } on Object {
    reader.drop();
    rethrow;
  }
  if (!tls) return _Tunnel(socket, reader);
  // Takes the socket over; what listened until now hears nothing more
  return SecureSocket.secure(socket, host: host);
}

String _refusal(int code, String host) => switch (code) {
  3 => 'Tor has no network',
  4 => isOnion(host) ? 'Tor did not find $host' : 'Tor could not reach $host',
  5 => '$host refused the connection',
  6 => 'Tor timed out reaching $host',
  _ => 'Tor could not connect to $host (code $code)',
};

/// Reads exact numbers of bytes from a socket while a connection is being
/// set up, and hands on what follows
class _Reader {
  _Reader(this.socket) {
    sub = socket.listen(
      (data) {
        _held.add(data);
        _check();
      },
      onError: (Object e) => _fail(e),
      onDone: () => _fail(const SocketException('Tor closed the connection')),
    );
  }

  final Socket socket;
  late final StreamSubscription<Uint8List> sub;
  final _held = BytesBuilder(copy: false);
  Completer<Uint8List>? _waiting;
  int _wanted = 0;

  Future<Uint8List> take(int count) {
    _wanted = count;
    final waiting = _waiting = Completer<Uint8List>();
    _check();
    return waiting.future.timeout(
      torConnectTimeout,
      onTimeout: () => throw const SocketException('Tor did not answer'),
    );
  }

  void _check() {
    final waiting = _waiting;
    if (waiting == null || _held.length < _wanted) return;
    final all = _held.takeBytes();
    _held.add(Uint8List.sublistView(all, _wanted));
    _waiting = null;
    waiting.complete(Uint8List.sublistView(all, 0, _wanted));
  }

  void _fail(Object error) {
    final waiting = _waiting;
    _waiting = null;
    if (waiting != null && !waiting.isCompleted) waiting.completeError(error);
  }

  /// What arrived beyond what was taken
  Uint8List get left => _held.takeBytes();

  void drop() {
    unawaited(sub.cancel());
    socket.destroy();
  }
}

/// A socket that has already been listened to, to set the connection up,
/// as one that can be listened to: what a web client expects to be given.
class _Tunnel extends Stream<Uint8List> implements Socket {
  _Tunnel(this._socket, _Reader reader) : _sub = reader.sub {
    final left = reader.left;
    _in = StreamController<Uint8List>(
      onPause: _sub.pause,
      onResume: _sub.resume,
      onCancel: _sub.cancel,
      sync: true,
    );
    if (left.isNotEmpty) _in.add(left);
    _sub
      ..onData(_in.add)
      ..onError(_in.addError)
      ..onDone(_in.close);
  }

  final Socket _socket;
  final StreamSubscription<Uint8List> _sub;
  late final StreamController<Uint8List> _in;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _in.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Encoding get encoding => _socket.encoding;
  @override
  set encoding(Encoding value) => _socket.encoding = value;
  @override
  void add(List<int> data) => _socket.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _socket.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _socket.addStream(stream);
  @override
  Future<void> flush() => _socket.flush();
  @override
  Future<void> close() => _socket.close();
  @override
  Future<void> get done => _socket.done;
  @override
  void destroy() {
    _socket.destroy();
    if (!_in.isClosed) unawaited(_in.close());
  }

  @override
  void write(Object? object) => _socket.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _socket.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _socket.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _socket.writeln(object);

  @override
  InternetAddress get address => _socket.address;
  @override
  int get port => _socket.port;
  @override
  InternetAddress get remoteAddress => _socket.remoteAddress;
  @override
  int get remotePort => _socket.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _socket.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _socket.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _socket.setRawOption(option);
}
