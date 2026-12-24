// Finding the web addresses in a message, so that they can be tapped.

/// A piece of a message: plain words, or with [url] an address to open
typedef TextPiece = ({String text, String? url});

final _link = RegExp(r'''(?:https?://|www\.)[^\s<>"]+''', caseSensitive: false);

/// What may end an address but more often ends the sentence around it
const _trailing = '.,;:!?\'"»”’…';

/// The addresses in [text], in order, each once
List<String> linksIn(String text) =>
    textPieces(text).map((p) => p.url).nonNulls.toSet().toList();

/// An address in few enough characters to tell it from another in a menu:
/// without its scheme, and cut in the middle of what follows the host
String linkLabel(String url, {int most = 26}) {
  final bare = url.replaceFirst(
    RegExp(r'^https?://', caseSensitive: false),
    '',
  );
  final plain = bare.endsWith('/') ? bare.substring(0, bare.length - 1) : bare;
  if (plain.length <= most) return plain;
  final tail = most ~/ 3;
  return '${plain.substring(0, most - tail - 1)}…'
      '${plain.substring(plain.length - tail)}';
}

/// Cut [text] into plain words and web addresses. Only what starts with
/// http://, https:// or www. counts; an address is opened as written, with
/// https:// in front when it has none.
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
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty || !uri.host.contains('.')) continue;
    if (m.start > at) {
      pieces.add((text: text.substring(at, m.start), url: null));
    }
    pieces.add((text: found, url: url));
    at = m.start + found.length;
  }
  if (at < text.length) pieces.add((text: text.substring(at), url: null));
  return pieces;
}
