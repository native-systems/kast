// The ratchet's cryptography in the app: Veilid's, and the ML-KEM-768 that
// the extra encryption uses too.

import 'dart:convert';
import 'dart:typed_data';

import 'package:veilid/veilid.dart';

import 'extra_layer.dart';
import 'ratchet.dart';

class VeilidRatchet implements RatchetCrypto {
  const VeilidRatchet(this._cs);
  final VeilidCryptoSystem _cs;

  static SharedSecret _key(Uint8List bytes) => SharedSecret(
    kind: cryptoKindVLD0,
    value: BareSharedSecret.fromBytes(bytes),
  );

  @override
  Future<(String, String)> newPair() async {
    final pair = await Veilid.instance.generateKeyPair(cryptoKindVLD0);
    return (pair.key.toString(), pair.toString());
  }

  @override
  Future<Uint8List> agree(String pair, String public) async =>
      (await _cs.generateSharedSecret(
        PublicKey.fromString(public),
        KeyPair.fromString(pair).secret,
        utf8.encode('$ratchetDomain-dh'),
      )).value.toBytes();

  @override
  Future<(Uint8List, Uint8List)> newKem() async {
    final seed = await _cs.randomBytes(64);
    return (seed, kemPublic(seed));
  }

  @override
  Future<(Uint8List, Uint8List)> encapsulate(Uint8List public) async =>
      kemEncapsulate(public);

  @override
  Future<Uint8List> decapsulate(Uint8List seed, Uint8List carried) async =>
      kemDecapsulate(seed, carried);

  @override
  Future<(Uint8List, Uint8List)> seal(
    Uint8List key,
    Uint8List plain,
    Uint8List ad,
  ) async {
    // Random, though a key is used once: should a phone ever lose the last
    // state it saved, the same key with another nonce gives nothing away
    final nonce = await _cs.randomNonce();
    return (
      nonce.toBytes(),
      await _cs.encryptAead(plain, nonce, _key(key), ad),
    );
  }

  @override
  Future<Uint8List> open(
    Uint8List key,
    Uint8List nonce,
    Uint8List body,
    Uint8List ad,
  ) => _cs.decryptAead(body, Nonce.fromBytes(nonce), _key(key), ad);
}
