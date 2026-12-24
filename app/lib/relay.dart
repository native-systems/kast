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

/// Whether a host typed as numbers is on a home or office network, or this
/// very device: where a relay is reached directly, and so speaks plain HTTP
bool isLocalHost(String host) {
  final p = host.split('.').map(int.tryParse).toList();
  if (p.length != 4 || p.any((n) => n == null || n < 0 || n > 255)) {
    return false;
  }
  final a = p[0]!, b = p[1]!;
  return a == 10 ||
      a == 127 ||
      (a == 172 && b >= 16 && b <= 31) ||
      (a == 192 && b == 168) ||
      (a == 169 && b == 254);
}

/// How many characters of a Tor hidden service's name are shown at each end
const onionShown = 6;

/// [text] with every Tor hidden service address in it cut down to the start
/// and the end of its name, which is 56 characters long and says nothing:
/// enough to tell one's own relay from another, in a line that stays short.
/// Not for where an address is to be checked or copied.
String shortOnion(String text) => text.replaceAllMapped(
  RegExp(r'([a-z2-7]{56})\.onion', caseSensitive: false),
  (m) {
    final name = m[1]!;
    return '${name.substring(0, onionShown)}…'
        '${name.substring(name.length - onionShown)}.onion';
  },
);

/// A relay's address as typed, made whole, or null if it cannot be one.
/// Without http:// or https:// in front it is taken as HTTPS, unless it is
/// a numeric address on the local network or a Tor hidden service, where
/// there is no certificate.
String? relayAddress(String input) {
  var url = input.trim();
  if (url.isEmpty) return null;
  if (!url.contains('://')) {
    final host = Uri.tryParse('https://$url')?.host ?? '';
    final plain = isLocalHost(host) || host.toLowerCase().endsWith('.onion');
    url = '${plain ? 'http' : 'https'}://$url';
  }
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
