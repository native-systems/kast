// A private relay is a server that one of two contacts runs or trusts. The
// two share a channel on it, through which they leave each other encrypted
// pictures and files. These are the parts that need no network.

import 'dart:typed_data';

import 'package:pqcrypto/pqcrypto.dart';

/// Start of the address of a blob held in the conversation's relay channel
const inRelay = 'relay:';

String hexOf(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List? unhex(String s) {
  if (s.length.isOdd || !RegExp(r'^[0-9a-f]*$').hasMatch(s)) return null;
  return Uint8List.fromList([
    for (var i = 0; i < s.length; i += 2)
      int.parse(s.substring(i, i + 2), radix: 16),
  ]);
}

/// The channel a secret opens: the SHA-256 of its 32 bytes, in hex. The relay
/// knows the channel and never the secret itself, except while it is being
/// used.
String? relayChannel(String secretHex) {
  final secret = unhex(secretHex);
  if (secret == null || secret.length != 32) return null;
  return hexOf(sha256(secret));
}

/// A relay's address as typed, made whole, or null if it cannot be one
String? relayAddress(String input) {
  var url = input.trim();
  if (url.isEmpty) return null;
  if (!url.contains('://')) url = 'https://$url';
  while (url.endsWith('/')) {
    url = url.substring(0, url.length - 1);
  }
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.host.isEmpty ||
      (uri.scheme != 'https' && uri.scheme != 'http') ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return url;
}

/// Whether a blob id from a relay is what it should be
bool isBlobId(String id) => RegExp(r'^[0-9a-f]{32}$').hasMatch(id);
