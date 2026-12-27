// Finding the web addresses in a message, so that they can be tapped, and
// saying where one leads before it is opened. A message is written by
// someone else: nothing here trusts how an address looks. The same goes
// for a name that someone else gave: see [memberLabel].

import 'l10n.dart';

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

/// Letters drawn like y, o and u without being them, for [readsAsYou]
final _looksLike = {
  for (final e in const {
    'y': 'ýÿŷỳỵỷỹƴʏУуҮүΥγ¥',
    'o': 'òóôõöōŏőǒọỏơøОоΟοՕօ0ᴏ',
    'u': 'ùúûüũūŭůűųǔụủưυՍսᴜʋµ',
  }.entries)
    for (final r in e.value.runes) r: e.key,
};

/// Where the alphabet starts over in another dress: wide letters, letters
/// in circles, brackets and squares, and the letters of flags
const _dressed = [
  0xFF21, 0xFF41, 0x24B6, 0x24D0, 0x249C, //
  0x1F110, 0x1F130, 0x1F150, 0x1F170, 0x1F1E6,
];

final _marks = RegExp(r'\p{M}', unicode: true);
final _spaces = RegExp(r'[\s\p{Z}]+', unicode: true);

/// [text] in plain small letters, as far as y, o and u go: without what is
/// not seen and without accents, a look-alike or a dressed-up letter as
/// the letter it reads as, and its spaces single
String _plainLetters(String text) {
  final out = StringBuffer();
  final bare = text.replaceAll(_hidden, '').replaceAll(_marks, '');
  for (final r in bare.runes) {
    // The mathematical alphabets: capitals then small letters, over and over
    if (r >= 0x1D400 && r <= 0x1D6A3) {
      out.writeCharCode(0x61 + (r - 0x1D400) % 26);
      continue;
    }
    final start = _dressed.where((s) => r >= s && r < s + 26).firstOrNull;
    if (start != null) {
      out.writeCharCode(0x61 + r - start);
      continue;
    }
    final small = String.fromCharCode(r).toLowerCase();
    out.write(_looksLike[r] ?? _looksLike[small.runes.first] ?? small);
  }
  return out.toString().replaceAll(_spaces, ' ').trim();
}

final _you = RegExp(r'^you( ?[^\p{L}\p{N} ].*)?$', unicode: true, dotAll: true);

/// Whether [name] reads as the word the app uses for the user: "You", in
/// any case or dress, with letters that only look like these, with unseen
/// characters in between, or followed by something that is not part of a
/// name ("You: on my way"). "Youssef" and "You Jin" are names.
///
/// The same holds for that word in the language in use: where the app says
/// "Vous", a member called "Vous" is no more allowed to pass for it.
bool readsAsYou(String name) {
  final plain = _plainLetters(name);
  if (_you.hasMatch(plain)) return true;
  final word = _plainLetters(tr.mbYou);
  if (word.isEmpty || !plain.startsWith(word)) return false;
  final rest = plain.substring(word.length);
  return rest.isEmpty || _afterYou.hasMatch(rest);
}

final _afterYou = RegExp(r'^ ?[^\p{L}\p{N} ]', unicode: true);

/// The name of a group's member as it is shown. A group's creator gives
/// the members their names, so a name is not allowed to pass for the app's
/// own words: one that reads as "You" is set in quotes and called a
/// member's, and one with nothing to see in it is said to be none.
String memberLabel(String name) {
  final shown = name.trim();
  if (_plainLetters(shown).isEmpty) return tr.pgMemberNameless;
  return readsAsYou(shown) ? tr.pgMemberQuoted(showHidden(shown)) : shown;
}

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
