// Who is in a group, and who may change that.
//
// Nobody keeps the list. The creator and the admins they appoint make
// statements, each signed with its author's key in the group, and every
// member keeps and passes on all of them. Whoever has the same statements
// comes to the same list, in whatever order they arrived, so it does not
// matter who is online, or whether two admins act at once:
//
// - only the creator appoints admins and takes that back;
// - a removal holds for good: whoever comes back is a new member;
// - an admin removes members, not other admins or the creator;
// - of an admin who is one no longer, only what the creator had seen counts.
//
// The Linux client has the same in src/group_roster.rs, and both have the
// same test.

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' show sha256;

import 'group_keys.dart' show groupDomain, memberTag;

/// The most statements kept: far more than a group comes to
const maxStatements = 512;

/// One signed statement
class Statement {
  const Statement({
    required this.author,
    required this.kind,
    required this.count,
    this.public = '',
    this.head = '',
    this.subject = '',
    this.upTo = 0,
    this.name = '',
    this.signature = '',
  });

  /// Null if [j] is not a statement; its signature is not checked here
  static Statement? of(Object? j) {
    if (j is! Map<String, dynamic>) return null;
    String text(String key) => j[key] is String ? j[key] as String : '';
    int number(String key) => j[key] is int ? j[key] as int : 0;
    final s = Statement(
      author: text('a'),
      kind: text('t'),
      count: number('c'),
      public: text('i'),
      head: text('h'),
      subject: text('m'),
      upTo: number('u'),
      name: text('n'),
      signature: text('s'),
    );
    final fits =
        _tag.hasMatch(s.author) &&
        s.count > 0 &&
        s.count <= 1 << 50 &&
        s.upTo >= 0 &&
        s.upTo <= 1 << 50 &&
        s.name.length <= 200 &&
        s.head.length <= 200 &&
        s.public.length <= 100 &&
        !s.head.contains('|') &&
        !s.public.contains('|') &&
        s.signature.length <= 100;
    if (!fits) return null;
    return switch (s.kind) {
      'add' when s.public.isNotEmpty && s.head.isNotEmpty => s,
      'admin' || 'demote' when s.public.isNotEmpty => s,
      'remove' when _tag.hasMatch(s.subject) => s,
      _ => null,
    };
  }

  static final _tag = RegExp(r'^[0-9a-f]{16}$');

  Map<String, dynamic> toJson() => {
    'a': author,
    't': kind,
    'c': count,
    if (public.isNotEmpty) 'i': public,
    if (head.isNotEmpty) 'h': head,
    if (subject.isNotEmpty) 'm': subject,
    if (upTo > 0) 'u': upTo,
    if (name.isNotEmpty) 'n': name,
    's': signature,
  };

  Statement signed(String signature) => Statement(
    author: author,
    kind: kind,
    count: count,
    public: public,
    head: head,
    subject: subject,
    upTo: upTo,
    name: name,
    signature: signature,
  );

  /// The tag of who says it
  final String author;

  /// 'add', 'remove', 'admin' or 'demote'
  final String kind;

  /// Grows with every statement of its author
  final int count;

  /// All but remove: the member's signing key
  final String public;

  /// add: the member's record at the time
  final String head;

  /// remove: the member's tag
  final String subject;

  /// demote: the last of the subject's own statements that still count
  final int upTo;

  /// add: what the member is called
  final String name;
  final String signature;

  /// Whom it is about
  String get about => subject.isEmpty ? memberTag(public) : subject;

  /// What the signature is over. The name is last: nothing else can hold
  /// the character between them.
  String text(String gid) =>
      '$groupDomain|say|$gid|$author|$count|$kind|$public|$head|$subject|'
      '$upTo|$name';
}

/// A member as the statements have it
typedef Listed = ({String public, String head, String name, String by});

/// The statements of a group, and what follows from them
class Roster {
  Roster(this.gid, this.creator);

  factory Roster.fromJson(String gid, Map<String, dynamic> j) {
    final r = Roster(gid, j['by'] as String);
    for (final s in (j['say'] as List?) ?? const []) {
      if (Statement.of(s) case final s?) r._keep(s);
    }
    return r;
  }

  Map<String, dynamic> toJson() => {
    'by': creator,
    'say': [for (final s in _said.values) s.toJson()],
  };

  final String gid;

  /// The creator's signing key: where all authority comes from
  final String creator;
  late final String creatorTag = memberTag(creator);

  /// The last statement of each author about each member, kind by kind
  final Map<String, Statement> _said = {};

  Iterable<Statement> get statements => _said.values;

  static String _slot(Statement s) {
    final kind = s.kind == 'demote' ? 'admin' : s.kind;
    return '$kind|${s.author}|${s.about}';
  }

  /// Keep [s] unless a later one of the same author on the same matter is
  /// here. Whether it is news.
  bool _keep(Statement s) {
    final slot = _slot(s);
    final had = _said[slot];
    if (had != null) {
      if (had.count > s.count) return false;
      if (had.count == s.count && had.signature.compareTo(s.signature) >= 0) {
        return false;
      }
    } else if (_said.length >= maxStatements) {
      return false;
    }
    _said[slot] = s;
    return true;
  }

  /// The creator's last word on whether [tag] is an admin
  Statement? _standing(String tag) => _said['admin|$creatorTag|$tag'];

  bool isAdmin(String tag) =>
      tag == creatorTag || _standing(tag)?.kind == 'admin' && !isGone(tag);

  bool _counts(Statement s) {
    if (s.author == creatorTag) return true;
    final standing = _standing(s.author);
    return switch (standing?.kind) {
      'admin' => true,
      'demote' => s.count <= standing!.upTo,
      _ => false,
    };
  }

  /// Whether [tag] was removed
  bool isGone(String tag) {
    if (tag == creatorTag) return false;
    if (_said.containsKey('remove|$creatorTag|$tag')) return true;
    if (_standing(tag)?.kind == 'admin') return false;
    return _said.values.any(
      (s) => s.kind == 'remove' && s.subject == tag && _counts(s),
    );
  }

  /// Everyone who is in the group, by tag
  Map<String, Listed> get members {
    final best = <String, Statement>{};
    for (final s in _said.values) {
      if (s.kind != 'add' || !_counts(s)) continue;
      final tag = s.about;
      // Only the creator speaks of the creator
      if (tag == creatorTag && s.author != creatorTag) continue;
      final had = best[tag];
      if (had == null ||
          s.count > had.count ||
          s.count == had.count && s.author.compareTo(had.author) > 0) {
        best[tag] = s;
      }
    }
    return {
      for (final e in best.entries)
        if (!isGone(e.key))
          e.key: (
            public: e.value.public,
            head: e.value.head,
            name: e.value.name,
            by: e.value.author,
          ),
    };
  }

  /// Take what another member passed on, as far as [verify] finds each
  /// signed by whoever it names. Whether anything was news.
  Future<bool> merge(
    Iterable<Statement> given,
    Future<bool> Function(String public, String text, String signature) verify,
  ) async {
    var news = false;
    // The creator's first: they say whose the others have to be
    final ordered = [
      ...given.where((s) => s.author == creatorTag),
      ...given.where((s) => s.author != creatorTag),
    ];
    for (final s in ordered) {
      if (_said[_slot(s)]?.signature == s.signature) continue;
      if ((s.kind == 'admin' || s.kind == 'demote') && s.author != creatorTag) {
        continue;
      }
      final key = s.author == creatorTag
          ? creator
          : _standing(s.author)?.public;
      if (key == null || !await verify(key, s.text(gid), s.signature)) {
        continue;
      }
      news = _keep(s) || news;
    }
    return news;
  }

  /// Add a statement of our own
  void say(Statement s) => _keep(s);

  /// The number for a statement of [author]'s made now
  int nextCount(String author, int now) => max(now, lastCount(author) + 1);

  /// The last statement of [author]'s that is here
  int lastCount(String author) => _said.values
      .where((s) => s.author == author)
      .fold(0, (n, s) => max(n, s.count));

  /// The same for everyone who has the same statements and [heads], the
  /// members' records by tag
  String digest(Map<String, String> heads) {
    final all = [
      for (final s in _said.values) s.signature,
      for (final e in heads.entries) '${e.key}=${e.value}',
    ]..sort();
    return '${sha256.convert(utf8.encode(all.join('\n')))}'.substring(0, 32);
  }
}
