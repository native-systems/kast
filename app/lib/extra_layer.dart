// The building blocks of the optional second layer of encryption: ML-KEM-768
// key pairs and OpenPGP keys. Everything here is plain computation with no
// state, so the slow parts can run on another isolate.

import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_pg/dart_pg.dart';
import 'package:pqcrypto/pqcrypto.dart';

/// Separates this layer's keys and bindings from any other use
const xDomain = 'kast-x1';

/// Marks an ML-KEM public key sent as an ordinary message
const kemPrefix = 'kast-mlkem:';

const kemPublicLength = 1184;
const kemCiphertextLength = 1088;

/// Bound into the encryption: the kind, the conversation and the message.
Uint8List extraAd(String kind, String conversation, int seq) =>
    utf8.encode('$xDomain|$kind|$conversation|$seq');

/// Sixteen bytes as groups of four hex digits, for two people to compare
String _groups(List<int> bytes) {
  final hex = bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join()
      .toUpperCase();
  return [for (var i = 0; i < hex.length; i += 4) hex.substring(i, i + 4)]
      .join(' ');
}

/// The public key of the ML-KEM-768 pair that a 64-byte seed stands for
Uint8List kemPublic(Uint8List seed) => PqcKem.kyber768.generateKeyPair(seed).$1;

/// A short stand-in for an ML-KEM public key: the first 16 bytes of its
/// SHA-256, which both sides can read out to each other
String kemFingerprint(Uint8List public) =>
    _groups(sha256(public).sublist(0, 16));

/// The key in a text the user pasted, or null if it is not one. This reads
/// generously (the prefix or not, wrapped or not), which suits a paste and
/// nothing else: whether a message is a key is [keyMessage]'s to say.
Uint8List? kemParse(String text) {
  var t = text.trim();
  if (t.startsWith(kemPrefix)) {
    t = t.substring(kemPrefix.length).trim();
  }
  try {
    final raw = base64.decode(t.replaceAll(RegExp(r'\s'), ''));
    return raw.length == kemPublicLength ? raw : null;
  } on FormatException {
    return null;
  }
}

/// A fresh secret for one message, and the ciphertext that carries it to the
/// holder of [peerPublic]
(Uint8List ciphertext, Uint8List secret) kemEncapsulate(Uint8List peerPublic) =>
    PqcKem.kyber768.encapsulate(peerPublic);

/// The secret a ciphertext carries, for the key pair of [seed]
Uint8List kemDecapsulate(Uint8List seed, Uint8List ciphertext) {
  if (ciphertext.length != kemCiphertextLength) {
    throw const FormatException('the ML-KEM ciphertext has the wrong size');
  }
  final (_, secret) = PqcKem.kyber768.generateKeyPair(seed);
  return PqcKem.kyber768.decapsulate(secret, ciphertext);
}

/// What the app shows of an OpenPGP key
class PgpInfo {
  const PgpInfo(this.fingerprint, this.user, this.publicArmored);

  final String fingerprint;
  final String user;
  final String publicArmored;
}

final _kemBody = RegExp(r'^[A-Za-z0-9+/_-]+={0,2}$');

/// Whether a message is an ML-KEM public key as the app sends one: the
/// prefix, the key in base64, and nothing else. No space or line break
/// inside, so that nothing which is shown as a key can also be read as
/// words, and nothing shown as words is taken for a key.
bool isKemKeyMessage(String text) {
  final t = text.trim();
  if (!t.startsWith(kemPrefix)) return false;
  final body = t.substring(kemPrefix.length);
  // 1184 bytes are 1580 characters of base64
  if (body.length != (kemPublicLength + 2) ~/ 3 * 4) return false;
  if (!_kemBody.hasMatch(body)) return false;
  try {
    return base64.decode(body).length == kemPublicLength;
  } on FormatException {
    return false;
  }
}

const _pgpBegin = '-----BEGIN PGP PUBLIC KEY BLOCK-----';
const _pgpEnd = '-----END PGP PUBLIC KEY BLOCK-----';
final _armorHeader = RegExp(r'^[A-Za-z][A-Za-z0-9-]*: ');
final _armorData = RegExp(r'^[A-Za-z0-9+/]+(={1,2})?$');
final _armorSum = RegExp(r'^=[A-Za-z0-9+/]{4}$');

/// Whether a text is one armored OpenPGP public key and nothing else: the
/// line that begins the block, its headers, the key in base64, the line
/// that ends it. Text before, after or between is not a key, and neither
/// are two blocks.
bool looksLikePgpPublic(String text) {
  final t = text.trim();
  if (t.length < _pgpBegin.length + _pgpEnd.length ||
      !t.startsWith(_pgpBegin) ||
      !t.endsWith(_pgpEnd)) {
    return false;
  }
  final lines = const LineSplitter().convert(
    t.substring(_pgpBegin.length, t.length - _pgpEnd.length),
  );
  // What is left of the first line, and a last line that must be whole
  if (lines.length < 2 || lines.first.trim().isNotEmpty) return false;
  // 0: headers, 1: the key, 2: after its last line, 3: after its checksum
  var part = 0;
  var data = 0;
  for (final raw in lines.skip(1)) {
    final line = raw.trimRight();
    if (line.isEmpty) {
      if (part == 0) {
        part = 1;
      } else if (data > 0) {
        part = 2;
      }
      continue;
    }
    if (part == 0 && _armorHeader.hasMatch(line)) continue;
    if (part == 3) return false;
    if (data > 0 && _armorSum.hasMatch(line)) {
      part = 3;
      continue;
    }
    if (part == 2) return false;
    final m = _armorData.firstMatch(line);
    if (m == null) return false;
    // A public key packet comes first, and its first byte starts one of
    // two ways in base64
    if (data == 0 && !line.startsWith('m') && !line.startsWith('x')) {
      return false;
    }
    data++;
    part = m.group(1) == null ? 1 : 2;
  }
  return data > 0;
}

/// The kind of public key that a message is ('mlkem' or 'pgp'), or null
/// when it is anything else. One answer for the two questions that must
/// never differ: whether a message is shown as a key, and whether it may
/// arrive outside the extra layer without a warning.
String? keyMessage(String text) => isKemKeyMessage(text)
    ? 'mlkem'
    : looksLikePgpPublic(text)
    ? 'pgp'
    : null;

/// A new Ed25519 and Curve25519 key in the format GnuPG reads, locked with
/// [passphrase]; armored
String pgpGenerate((String user, String passphrase) a) {
  // dart_pg checks the signatures of the key it has just made, and its check
  // fails for about one Ed25519 signature in a hundred (those with a part
  // that starts with a zero byte). A key made again does not meet it twice.
  for (var attempt = 0; ; attempt++) {
    try {
      return OpenPGP.generateKey(
        [a.$1],
        a.$2,
        type: KeyType.ecc,
        curve: Ecc.ed25519,
      ).armor();
    } on Object {
      // Also when the new key's own secret starts with a zero byte, which
      // the library refuses with a plain Exception
      if (attempt == 4) rethrow;
    }
  }
}

/// Reads a private key, checking that the passphrase opens it
PgpInfo pgpPrivateInfo((String armored, String passphrase) a) {
  final key = OpenPGP.decryptPrivateKey(a.$1.trim(), a.$2);
  return PgpInfo(
    _groups(key.fingerprint),
    key.users.isEmpty ? '' : key.users.first.userID,
    key.publicKey.armor(),
  );
}

PgpInfo pgpPublicInfo(String armored) {
  final key = OpenPGP.readPublicKey(armored.trim());
  return PgpInfo(
    _groups(key.fingerprint),
    key.users.isEmpty ? '' : key.users.first.userID,
    key.armor(),
  );
}

/// Sign with our key and encrypt to the contact's; armored
String pgpSeal(
  (String payload, String peerPublic, String ownPrivate, String passphrase) a,
) => OpenPGP.encryptCleartext(
  a.$1,
  encryptionKeys: [OpenPGP.readPublicKey(a.$2)],
  signingKeys: [OpenPGP.decryptPrivateKey(a.$3, a.$4)],
).armor();

/// Decrypt with our key. The second value says whether the contact's key
/// signed it.
(String payload, bool signed) pgpOpen(
  (String armored, String peerPublic, String ownPrivate, String passphrase) a,
) {
  final message = OpenPGP.decrypt(
    a.$1,
    decryptionKeys: [OpenPGP.decryptPrivateKey(a.$3, a.$4)],
  );
  final signed = message
      .verify([OpenPGP.readPublicKey(a.$2)])
      .any((v) => v.isVerified);
  final data = message.literalData;
  // GnuPG sends bytes, this library text
  final payload = data.text.isNotEmpty ? data.text : utf8.decode(data.binary);
  return (payload, signed);
}
