// A private relay is a server that one of two contacts runs or trusts. The
// two share a channel on it, through which they leave each other encrypted
// pictures and files. These are the parts that need no network.

import 'dart:typed_data';

import 'package:pqcrypto/pqcrypto.dart';

import 'links.dart' show hasHidden;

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

/// The SHA-256 of [bytes], in hex: what `sha256sum` prints for a file. A
/// function of its own so that it can run apart from the screen, as a
/// program of twenty megabytes takes a moment.
String sha256Hex(Uint8List bytes) => hexOf(sha256(bytes));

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
///
/// What comes back is the address as it is read, not as it was typed: the
/// scheme and the name in small letters, a port only where it is not the
/// usual one, no slash at the end. So `HTTP://Relay.Example` is
/// `http://relay.example`, and what is said about an address, and what is
/// done with it, go by the same text. A name is plain letters, digits,
/// dots and hyphens; an address with a space, a backslash or anything
/// unseen in it is none.
String? relayAddress(String input) {
  var url = input.trim();
  if (url.isEmpty || hasHidden(url) || RegExp(r'[\s\\]').hasMatch(url)) {
    return null;
  }
  if (!url.contains('://')) {
    final host = Uri.tryParse('https://$url')?.host ?? '';
    final plain = isLocalHost(host) || host.toLowerCase().endsWith('.onion');
    url = '${plain ? 'http' : 'https'}://$url';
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
  final origin = relayOrigin(url);
  if (origin == null) return null;
  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return '$origin$path';
}

/// Where the relay at [url] is and how it is reached: the scheme, the name
/// and the port of its address, as they are read. Null if it has no name
/// that can be shown as it is.
String? relayOrigin(String? url) {
  final uri = Uri.tryParse((url ?? '').trim());
  if (uri == null || uri.host.isEmpty) return null;
  final host = uri.host;
  // An IPv6 address is the one name with colons, and stands in brackets
  final v6 = host.contains(':');
  if (v6
      ? !RegExp(r'^[0-9a-f:.]+$').hasMatch(host)
      : !RegExp(r'^[a-z0-9]([a-z0-9._-]*[a-z0-9])?$').hasMatch(host)) {
    return null;
  }
  final port = uri.hasPort ? ':${uri.port}' : '';
  return '${uri.scheme}://${v6 ? '[$host]' : host}$port';
}

/// Whether what goes to the relay at [url] crosses the network unprotected:
/// its address is not HTTPS, and it is not a Tor hidden service, to which
/// Tor itself encrypts the way and makes sure of who answers. This goes by
/// the address as it is read: `HTTP://…` is plain HTTP like `http://…`.
bool relayUnprotected(String? url) {
  final uri = Uri.tryParse((url ?? '').trim());
  if (uri == null || uri.host.isEmpty) return false;
  return uri.scheme != 'https' && !uri.host.endsWith('.onion');
}

/// Whether setting up a personal relay at [url] would send its setup key
/// and the secret of the new account where others can read them: over
/// plain HTTP, to somewhere that is neither a numeric address on the local
/// network nor a Tor hidden service.
bool relaySetupExposed(String url) =>
    relayUnprotected(url) && !isLocalHost(Uri.tryParse(url)?.host ?? '');

/// Whether a blob id from a relay is what it should be
bool isBlobId(String id) => RegExp(r'^[0-9a-f]{32}$').hasMatch(id);
