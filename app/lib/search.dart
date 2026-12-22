import 'chat_engine.dart';

/// One message found by a search, with the conversation it is in
class MessageHit {
  MessageHit(this.conv, this.message, this.text);

  final Conversation conv;
  final ChatMessage message;

  /// The text the words were found in: the message, or its file's name
  final String text;
}

/// What a search found
class SearchResult {
  SearchResult(this.conversations, this.messages, this.more);

  /// Conversations whose name holds every word, most recent first
  final List<Conversation> conversations;

  /// Messages that hold every word, newest first
  final List<MessageHit> messages;

  /// Whether more messages matched than are listed
  final bool more;

  bool get isEmpty => conversations.isEmpty && messages.isEmpty;
}

/// The most messages a search lists
const searchMost = 60;

/// The words of a query, in lower case
List<String> searchWords(String query) => query
    .toLowerCase()
    .split(RegExp(r'\s+'))
    .where((w) => w.isNotEmpty)
    .toList();

bool _holds(String text, List<String> words) {
  final lower = text.toLowerCase();
  return words.every(lower.contains);
}

/// Looks for [query] in the names of [all] conversations and in what was
/// said in them. Everything searched is already on this device.
SearchResult search(Iterable<Conversation> all, String query) {
  final words = searchWords(query);
  if (words.isEmpty) return SearchResult(const [], const [], false);
  final named = all.where((c) => _holds(c.name, words)).toList()
    ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
  final hits = <MessageHit>[];
  for (final c in all) {
    for (final m in c.messages) {
      // Notes such as "the group moved" are not something anyone said
      // nor are the public keys two phones exchange: long runs of letters
      // in which any short word would be found
      if (m.event || m.broken || m.keyLabel != null) continue;
      final text = m.text.isNotEmpty
          ? m.text
          : m.isFile
          ? m.fileName
          : '';
      if (text.isNotEmpty && _holds(text, words)) {
        hits.add(MessageHit(c, m, text));
      }
    }
  }
  hits.sort((a, b) => b.message.ts.compareTo(a.message.ts));
  final more = hits.length > searchMost;
  return SearchResult(named, more ? hits.sublist(0, searchMost) : hits, more);
}

/// Where the first of [words] found in [text] starts and ends, to show it
/// in bold; null when none is there
(int, int)? searchFirst(String text, List<String> words) {
  final lower = text.toLowerCase();
  (int, int)? best;
  for (final w in words) {
    final at = lower.indexOf(w);
    if (at >= 0 && (best == null || at < best.$1)) best = (at, at + w.length);
  }
  return best;
}

/// A piece of [text] around the place the words were found, short enough
/// for one line, with the place of the match inside the piece
(String, (int, int)?) searchSnippet(String text, List<String> words) {
  final flat = text.replaceAll(RegExp(r'\s+'), ' ');
  final found = searchFirst(flat, words);
  if (found == null || found.$1 <= 24) return (flat, found);
  final from = found.$1 - 16;
  return ('…${flat.substring(from)}', (17, 17 + found.$2 - found.$1));
}
