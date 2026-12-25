// Finding the web addresses in a message, so that they can be tapped, and
// saying where one leads before it is opened. A message is written by
// someone else: nothing here trusts how an address looks.

/// A piece of a message: plain words, or with [url] an address to open
typedef TextPiece = ({String text, String? url});

final _link = RegExp(r'''(?:https?://|www\.)[^\s<>"]+''', caseSensitive: false);

/// What may end an address but more often ends the sentence around it
const _trailing = '.,;:!?\'"»”’…';

/// Characters that are not seen, or that change the order in which the
/// ones around them are drawn: controls, formatting (among it the marks
/// that turn the direction of writing, and the zero-width ones), private
/// and half characters, and letters that are drawn as nothing
final _hidden = RegExp(
  r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Co}\p{Cs}'
  r'\u034F\u115F\u1160\u17B4\u17B5\u180B-\u180F\u2800\u3164\uFFA0'
  r'\uFE00-\uFE0F\u{E0100}-\u{E01EF}]',
  unicode: true,
);

/// Whether [text] has characters in it that are not seen: see [showHidden]
bool hasHidden(String text) => _hidden.hasMatch(text);

/// [text] with what is not seen in it made visible: a character without a
/// shape of its own, or one that changes the order in which the others are
/// drawn, is written as its number, like ⟨U+202E⟩. For showing text that
/// someone else chose where it must not mislead.
String showHidden(String text) => text.replaceAllMapped(_hidden, (m) {
  final code = m[0]!.runes.first.toRadixString(16).toUpperCase();
  return '⟨U+${code.padLeft(4, '0')}⟩';
});

/// Where a web address leads, for the question asked before it is opened
class LinkTarget {
  const LinkTarget({
    required this.host,
    required this.secure,
    required this.foreign,
    this.port,
  });

  /// The name of the site the address leads to
  final String host;

  /// The port, when the address names one
  final int? port;

  /// Whether the connection is encrypted: https, not http
  final bool secure;

  /// Whether the name has letters from outside the plain Latin alphabet,
  /// or stands for such a name (xn--). Some of those look like others.
  final bool foreign;

  String get hostAndPort => port == null ? host : '$host:$port';
}

/// One part of a site's name, between its dots: letters and digits of any
/// alphabet, hyphens and underscores
final _label = RegExp(r'^[\p{L}\p{N}\p{M}_-]+$', unicode: true);

/// Where [url] leads, or null if it is not an address the app will open.
/// It is one only if it leaves no doubt about that:
///
/// - http or https, to a site named with a dot in it, the name no longer
///   than names of sites can be (253 characters, 63 between two dots);
/// - no name or password before the site (`https://bank.example@other.example`
///   leads to other.example), no escapes in the site's name, no backslash;
/// - nothing in it that is not seen: see [showHidden].
LinkTarget? linkTarget(String url) {
  final scheme = RegExp(r'^(https?)://', caseSensitive: false).firstMatch(url);
  if (scheme == null || hasHidden(url) || url.contains(r'\')) return null;
  final rest = url.substring(scheme.end);
  final cut = rest.indexOf(RegExp('[/?#]'));
  final authority = cut < 0 ? rest : rest.substring(0, cut);
  if (authority.contains('@') || authority.contains('%')) return null;
  var host = authority;
  int? port;
  final colon = authority.lastIndexOf(':');
  if (colon >= 0) {
    final digits = authority.substring(colon + 1);
    if (!RegExp(r'^[0-9]{1,5}$').hasMatch(digits)) return null;
    port = int.parse(digits);
    if (port > 65535) return null;
    host = authority.substring(0, colon);
  }
  final labels = host.split('.');
  // A name may end in a dot
  if (labels.length > 1 && labels.last.isEmpty) labels.removeLast();
  if (labels.length < 2 || labels.any((l) => !_label.hasMatch(l))) return null;
  if (host.length > 253 || labels.any((l) => l.length > 63)) return null;
  // And Dart must read it the same way
  final uri = Uri.tryParse(url);
  if (uri == null || uri.userInfo.isNotEmpty || uri.host.isEmpty) return null;
  final plain = RegExp(r'^[\x21-\x7e]+$').hasMatch(host);
  if (plain && uri.host != host.toLowerCase()) return null;
  return LinkTarget(
    host: plain ? host.toLowerCase() : host,
    port: port,
    secure: scheme[1]!.toLowerCase() == 'https',
    foreign: !plain || labels.any((l) => l.toLowerCase().startsWith('xn--')),
  );
}

/// The addresses in [text], in order, each once
List<String> linksIn(String text) =>
    textPieces(text).map((p) => p.url).nonNulls.toSet().toList();

/// An address in few enough characters to tell it from another in a menu:
/// the site it leads to, and as much of what follows as there is room for.
/// Of a site's name too long to fit, the end is kept: that is the part
/// which says whose site it is.
String linkLabel(String url, {int most = 26}) {
  String start(String s, int n) => String.fromCharCodes(s.runes.take(n));
  final target = linkTarget(url);
  if (target == null) {
    final shown = showHidden(url);
    return shown.runes.length <= most ? shown : '${start(shown, most - 1)}…';
  }
  final host = target.hostAndPort;
  final length = host.runes.length;
  if (length > most) {
    return '…${String.fromCharCodes(host.runes.skip(length - most + 1))}';
  }
  final from = url.indexOf(RegExp('[/?#]'), url.indexOf('://') + 3);
  var after = from < 0 ? '' : url.substring(from);
  if (after.endsWith('/')) after = after.substring(0, after.length - 1);
  final whole = '$host$after';
  return whole.runes.length <= most ? whole : '${start(whole, most - 1)}…';
}

/// Cut [text] into plain words and web addresses. Only what starts with
/// http://, https:// or www. counts, and only if [linkTarget] can say for
/// certain where it leads; an address is opened as written, with https://
/// in front when it has none.
List<TextPiece> textPieces(String text) {
  final pieces = <TextPiece>[];
  var at = 0;
  for (final m in _link.allMatches(text)) {
    var found = m[0]!;
    while (found.isNotEmpty) {
      final last = found[found.length - 1];
      // A bracket belongs to the address only if it was opened inside it
      final closes =
          (last == ')' && !found.contains('(')) ||
          (last == ']' && !found.contains('['));
      if (!_trailing.contains(last) && !closes) break;
      found = found.substring(0, found.length - 1);
    }
    // The scheme in small letters, as a keyboard may have capitalised it
    // and Android only knows it that way
    final colon = found.indexOf('://');
    final url = found.toLowerCase().startsWith('www.')
        ? 'https://$found'
        : '${found.substring(0, colon).toLowerCase()}${found.substring(colon)}';
    if (linkTarget(url) == null) continue;
    if (m.start > at) {
      pieces.add((text: text.substring(at, m.start), url: null));
    }
    pieces.add((text: found, url: url));
    at = m.start + found.length;
  }
  if (at < text.length) pieces.add((text: text.substring(at), url: null));
  return pieces;
}
