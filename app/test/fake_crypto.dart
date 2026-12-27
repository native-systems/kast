// A stand-in for Veilid's cryptography that gives the same every time. The
// Linux client's tests have the same one, in src/ratchet.rs.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:kast_app/ratchet.dart';

final _prime = (BigInt.one << 61) - BigInt.one;

Uint8List _hash(List<int> data) =>
    Uint8List.fromList(sha256.convert(data).bytes);

class FakeCrypto implements RatchetCrypto {
  FakeCrypto(this.name);
  final String name;

  var _made = 0;

  Uint8List _next(String what) => _hash(utf8.encode('$what|$name|${++_made}'));

  @override
  Future<(String, String)> newPair() async {
    final secret = _next('pair')
        .take(7)
        .fold(BigInt.zero, (n, b) => (n << 8) | BigInt.from(b));
    return ('P${BigInt.from(3).modPow(secret, _prime)}', 'S$secret');
  }

  @override
  Future<Uint8List> agree(String pair, String public) async {
    final agreed = BigInt.parse(public.substring(1))
        .modPow(BigInt.parse(pair.substring(1)), _prime);
    return _hash(utf8.encode('agree|$agreed'));
  }

  @override
  Future<(Uint8List, Uint8List)> newKem() async {
    final seed = _next('kem');
    return (seed, _hash(seed));
  }

  @override
  Future<(Uint8List, Uint8List)> encapsulate(Uint8List public) async {
    final carried = _next('carried');
    return (carried, _hash([...public, ...carried]));
  }

  @override
  Future<Uint8List> decapsulate(Uint8List seed, Uint8List carried) async =>
      _hash([..._hash(seed), ...carried]);

  List<int> _tag(List<int> key, List<int> nonce, List<int> ad, List<int> p) =>
      Hmac(sha256, key).convert([...nonce, ...ad, ...p]).bytes.sublist(0, 16);

  @override
  Future<(Uint8List, Uint8List)> seal(
    Uint8List key,
    Uint8List plain,
    Uint8List ad,
  ) async {
    final nonce = _next('nonce').sublist(0, 24);
    return (
      nonce,
      Uint8List.fromList([...plain, ..._tag(key, nonce, ad, plain)]),
    );
  }

  @override
  Future<Uint8List> open(
    Uint8List key,
    Uint8List nonce,
    Uint8List body,
    Uint8List ad,
  ) async {
    if (body.length < 16) throw const RatchetError('too short');
    final plain = body.sublist(0, body.length - 16);
    final tag = _tag(key, nonce, ad, plain);
    if (base64.encode(tag) != base64.encode(body.sublist(plain.length))) {
      throw const RatchetError('does not open');
    }
    return plain;
  }
}
