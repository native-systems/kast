// What comes from outside this phone, checked before anything acts on it.
//
// A header in a DHT record, a message, a group's member list and an invite
// code are all written by someone else: the contact, any member of a group,
// or whoever holds a record's writer key, which an old invite code contains.
// None of it is signed as a whole, and all of it is JSON that can say
// anything. This file turns each of these into a value with a type and a
// range, or into a [WireError]; the engine uses nothing of a peer's that did
// not pass through here.
//
// Nothing here needs the network, Veilid or the phone.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'extra_layer.dart' show kemCiphertextLength, kemPublicLength;
import 'ratchet.dart' show KeyAnswer, KeyOffer, SealedMessage;
import 'group_keys.dart' show Parcel, maxBoxes;
import 'relay.dart' show inRelay, isBlobId;

/// Something from the network is not what the protocol says it is
class WireError extends FormatException {
  const WireError(super.message);

  @override
  String toString() => message;
}

// ------------------------------------------------------------------ limits

/// No count of messages comes near this. A larger number is not a number of
/// a message, and everything that is added to one stays far from overflow.
const maxSeq = 1 << 40;

/// How many messages received ahead of a gap are remembered one by one.
/// Out of order is a few messages, in passing; a writer who sends numbers
/// with holes between them for ever would otherwise grow this list, which
/// is saved with the profile, without end. Past this many, the oldest
/// holes are given up: only that writer's own messages can be lost by it.
const maxSeenExtra = 4096;

/// Subkeys per side of a conversation, and of a group member's record: at
/// least a header and one message, at most what Veilid gives one record
/// (1024 subkeys, shared by the two sides of a conversation)
const minSlots = 2;
const maxSideSlots = 512;
const maxGroupSlots = 1024;

/// Extra records a header may list. A writer keeps eight at most; a reader
/// follows no more than this.
const maxPagesListed = 16;

/// Members a group's list may name
const maxMembers = 256;

/// Invitations to groups that one contact can have waiting for an answer:
/// a further one takes the place of the oldest
const maxInvitesPerContact = 8;

/// The longest value read as JSON: twice what Veilid stores in one subkey
const maxWireBytes = 65536;

/// The longest text of a message, in UTF-16 units; more than fits any record
const maxTextUnits = 32768;

/// The longest names taken from others, in characters
const maxNameLength = 60;
const maxMemberNameLength = 40;
const maxFileNameLength = 100;

/// The longest name a group member is shown by: the name published for
/// them, and what is added to tell them from another member
const maxLabelLength = maxMemberNameLength + 24;

/// Largest picture or file sent or fetched
const maxMediaBytes = 8 * 1024 * 1024;

/// Largest profile picture accepted, ours or a contact's
const maxAvatarBytes = 250000;

/// The largest picture that is shown, as its header states its size: a
/// side, and width times height. Decoded, a picture takes four bytes for
/// each pixel whatever its file weighs: 2^24 pixels are 64 MiB, which a
/// phone can spare and which a camera's 12 to 16 megapixels fit in; a file
/// of a few kilobytes that states 20000 by 20000 would take 1.6 GB. The
/// side keeps out strips that no screen or texture holds.
const maxPictureSide = 8192;
const maxPicturePixels = 1 << 24;

/// The same for a profile picture, which is decoded unasked, at every
/// start, for each conversation in the list and again by Android for
/// notifications: 2^20 pixels are 4 MiB. The app's own are 512 a side.
const maxAvatarSide = 1024;
const maxAvatarPixels = 1 << 20;

/// A picture kept in the DHT is cut into values of this size, this many to
/// a record
const mediaChunk = 32768 - 64;
const mediaChunks = 32;

/// Start of the address of a picture kept in DHT records, not on a server
const inDht = 'veilid:';

/// A message's clock may be this far ahead of ours before ours is used
const _clockSkewMs = 10 * 60 * 1000;

// -------------------------------------------------------------------- keys

// 32 bytes in base64url without padding: 43 characters, of which the last
// carries four bits only. Veilid refuses any other last character, here and
// in its own code, so a key that passes these can be handed to it.
const _b43 = '[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]';
final _recordKey = RegExp('^VLD0:$_b43(:$_b43)?\$');
final _publicKey = RegExp('^VLD0:$_b43\$');
final _keyPair = RegExp('^VLD0:$_b43:$_b43\$');
final _hex64 = RegExp(r'^[0-9a-f]{64}$');
final _tag = RegExp(r'^[0-9a-f]{16}$');
final _id = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

/// Whether a text is the key of a DHT record, with or without the record's
/// encryption key: 32 bytes each, as Veilid writes them
bool isRecordKey(String s) => s.length <= 100 && _recordKey.hasMatch(s);

/// Whether a text is a public key as Veilid writes it
bool isPublicKey(String s) => s.length <= 60 && _publicKey.hasMatch(s);

/// Whether a text is a key pair as Veilid writes it
bool isKeyPair(String s) => s.length <= 100 && _keyPair.hasMatch(s);

/// Whether a text can be the id of a conversation or a group
bool isConversationId(String s) => _id.hasMatch(s);

/// Whether two record key strings name the same record, whether or not each
/// carries the record's encryption key as its last part.
bool sameRecord(String a, String b) {
  String base(String s) => s.split(':').take(2).join(':');
  return base(a) == base(b);
}

// ------------------------------------------------------------------- names

// Characters that are not shown but change what is: controls, the marks
// that set the direction of text or override it, invisible spaces, and the
// tag characters beyond the basic plane (written here as their two halves)
final _unseen = RegExp(
  '[\\x00-\\x1f\\x7f-\\x9f\\u00ad\\u061c\\u180e\\u200b\\u200e\\u200f'
  '\\u202a-\\u202e\\u2060-\\u206f\\ufeff\\ufff9-\\ufffb]'
  '|\\udb40[\\udc00-\\udc7f]',
);

// The two joiners, which some scripts and many emoji need between letters:
// kept in a name that is shown, left out when two names are compared
final _joiners = RegExp('[\\u200c\\u200d]');

// Everything that is a space or ends a line
final _spaces = RegExp(
  '[\\t\\n\\x0b\\x0c\\r \\x85\\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029'
  '\\u202f\\u205f\\u3000]+',
);

/// At most [max] characters of [s], never half of a pair
String _cap(String s, int max) {
  if (s.length <= max) return s;
  final runes = s.runes;
  return runes.length <= max ? s : String.fromCharCodes(runes.take(max));
}

/// The start of [s], at most [units] long and never ending in half a pair
String _start(String s, int units) {
  if (s.length <= units) return s;
  final high = s.codeUnitAt(units - 1) & 0xfc00 == 0xd800;
  return s.substring(0, high ? units - 1 : units);
}

/// A name someone else chose, made fit to show on one line: no control or
/// direction characters, no line breaks, spaces single, and no longer than
/// [max] characters. May be empty.
String cleanName(String raw, {int max = maxNameLength}) => _cap(
  // Cut first, so that the work is bounded by what can be kept
  _start(raw, 8 * max).replaceAll(_spaces, ' ').replaceAll(_unseen, '').trim(),
  max,
).trim();

/// What two names are compared by: the same for names that look the same
/// though they differ in case, in spaces or in characters that are not shown
String nameKey(String name) => name
    .replaceAll(_spaces, '')
    .replaceAll(_unseen, '')
    .replaceAll(_joiners, '')
    .toLowerCase();

// ---------------------------------------------------------------- the JSON

Object? _decode(List<int> bytes) {
  if (bytes.length > maxWireBytes) {
    throw const WireError('too large to be read');
  }
  try {
    return jsonDecode(utf8.decode(bytes));
  } on FormatException {
    throw const WireError('not JSON');
  }
}

/// The JSON object in [bytes]
Map<String, dynamic> decodeObject(List<int> bytes) =>
    _object(_decode(bytes), 'the value');

Map<String, dynamic> _object(Object? v, String what) {
  if (v is Map<String, dynamic>) return v;
  throw WireError('$what is not an object');
}

int _int(
  Map<String, dynamic> j,
  String key, {
  required int min,
  required int max,
  int? orElse,
}) {
  final v = j[key];
  if (v == null && orElse != null) return orElse;
  if (v is! int) throw WireError('"$key" is not a whole number');
  if (v < min || v > max) throw WireError('"$key" is out of range');
  return v;
}

String _string(Map<String, dynamic> j, String key, {required int max}) {
  final v = j[key];
  if (v is! String) throw WireError('"$key" is not a text');
  if (v.length > max) throw WireError('"$key" is too long');
  return v;
}

String? _stringOrNull(Map<String, dynamic> j, String key, {required int max}) =>
    j[key] == null ? null : _string(j, key, max: max);

/// Bytes written in base64, of exactly [length] if one is given
Uint8List _bytes(
  Map<String, dynamic> j,
  String key, {
  int? length,
  int max = maxWireBytes,
}) {
  final text = _string(j, key, max: 4 * ((max + 2) ~/ 3) + 4);
  final Uint8List raw;
  try {
    raw = base64.decode(text);
  } on FormatException {
    throw WireError('"$key" is not base64');
  }
  if (length != null && raw.length != length) {
    throw WireError('"$key" has the wrong length');
  }
  return raw;
}

String _recordKeyOf(Map<String, dynamic> j, String key) {
  final v = j[key];
  if (v is! String || !isRecordKey(v)) {
    throw WireError('"$key" is not a record key');
  }
  return v;
}

// ------------------------------------------------- what has been received

/// The messages of one writer that have been received: all up to a floor,
/// and some above it
abstract interface class SeenState {
  int get seenFloor;
  set seenFloor(int value);
  Set<int> get seenExtra;
}

extension Seen on SeenState {
  bool seen(int seq) => seq <= seenFloor || seenExtra.contains(seq);

  void _absorb() {
    while (seenExtra.remove(seenFloor + 1)) {
      seenFloor++;
    }
  }

  /// Note message [seq] as received. A number no message can have is not
  /// noted.
  void markSeen(int seq) {
    if (seq <= seenFloor || seq > maxSeq) return;
    seenExtra.add(seq);
    _absorb();
    trimSeen();
  }

  /// Keep what is remembered beyond the floor within [maxSeenExtra], by
  /// raising the floor over the oldest gaps
  void trimSeen() {
    if (seenExtra.length <= maxSeenExtra) return;
    final sorted = seenExtra.toList()..sort();
    // The floor moves to the first of those that stay within the limit
    raiseSeen(sorted[sorted.length - maxSeenExtra - 1]);
  }

  /// Everything up to [floor] counts as received
  void raiseSeen(int floor) {
    if (floor <= seenFloor) return;
    seenFloor = floor;
    seenExtra.removeWhere((s) => s <= floor);
    _absorb();
  }

  /// Count as received what the writer of [box] no longer keeps anywhere,
  /// as far as nothing that can still be fetched is passed over. Returns
  /// how many messages were given up. The work does not grow with the
  /// numbers in the header: what is lost is a difference, never a list.
  int skipLost(Outbox box, int per) {
    final held = box.held(per);
    var lost = 0;
    while (seenFloor + 1 < box.next) {
      final want = seenFloor + 1;
      final at = held.where((r) => r.$2 >= want).firstOrNull;
      if (at != null && at.$1 <= want) {
        // Still there: the floor passes it only once it has been received
        if (!seenExtra.remove(want)) break;
        seenFloor = want;
        continue;
      }
      // From here to the next thing kept, or to the end, nothing is left
      final last = at == null ? box.next - 1 : at.$1 - 1;
      lost +=
          last -
          want +
          1 -
          seenExtra.where((s) => s >= want && s <= last).length;
      seenFloor = last;
      seenExtra.removeWhere((s) => s <= last);
    }
    return lost;
  }

  /// The messages of [box] still to fetch, lowest first: at most what its
  /// records can hold, however large the numbers in it
  List<int> missing(Outbox box, int per) => [
    for (final (first, last) in box.held(per))
      for (var seq = max(first, seenFloor + 1); seq <= last; seq++)
        if (!seenExtra.contains(seq)) seq,
  ];
}

// ----------------------------------------------------------------- headers

/// Where a writer's messages are, as its header says: the number the next
/// one gets, the page its record's ring holds, and the pages kept in extra
/// records.
class Outbox {
  Outbox({required this.next, this.main, this.pages = const {}});

  /// A header of our own, read back from the network
  factory Outbox.parse(List<int> data, {required int per}) =>
      Outbox._read(decodeObject(data), per, (_) => false);

  factory Outbox._read(
    Map<String, dynamic> j,
    int per,
    bool Function(String) ours,
  ) {
    if (per < 1) throw const WireError('the record has no room for messages');
    final next = _int(j, 'next', min: 1, max: maxSeq);
    final lastPage = (next - 1) ~/ per;
    final main = j['main'] == null
        ? null
        : _int(j, 'main', min: 0, max: lastPage);
    final pages = <int, String>{};
    final listed = j['pages'];
    if (listed != null) {
      if (listed is! Map<String, dynamic> || listed.length > maxPagesListed) {
        throw const WireError('"pages" is not a short list of records');
      }
      final keys = <String>{};
      for (final e in listed.entries) {
        final page = RegExp(r'^\d{1,13}$').hasMatch(e.key)
            ? int.parse(e.key)
            : -1;
        final key = e.value;
        if (page < 0 || page > lastPage) {
          throw const WireError('a page is beyond the messages written');
        }
        if (key is! String || !isRecordKey(key)) {
          throw const WireError('a page is not a record key');
        }
        if (ours(key)) {
          throw const WireError('a page names one of our own records');
        }
        if (!keys.add(key.split(':').take(2).join(':'))) {
          throw const WireError('two pages name the same record');
        }
        pages[page] = key;
      }
    }
    return Outbox(next: next, main: main, pages: pages);
  }

  /// The number the writer's next message will get: 1..next-1 were written
  final int next;

  /// The page the record's ring holds; null in a plain ring of the latest
  final int? main;

  /// Extra records, by the page each holds
  final Map<int, String> pages;

  /// The ranges of message numbers that can still be fetched, in order and
  /// apart from each other. Only these exist: a page is [per] messages, and
  /// without a page number the ring holds the last [per] before [next].
  List<(int, int)> held(int per) {
    if (per < 1) throw const WireError('the record has no room for messages');
    final ranges = <(int, int)>[];
    void add(int first, int last) {
      final end = min(last, next - 1);
      if (first <= end) ranges.add((first, end));
    }

    for (final page in pages.keys) {
      add(page * per + 1, (page + 1) * per);
    }
    final ring = main;
    if (ring == null) {
      add(max(1, next - per), next - 1);
    } else {
      add(ring * per + 1, (ring + 1) * per);
    }
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    final out = <(int, int)>[];
    for (final r in ranges) {
      if (out.isNotEmpty && r.$1 <= out.last.$2 + 1) {
        out.last = (out.last.$1, max(out.last.$2, r.$2));
      } else {
        out.add(r);
      }
    }
    return out;
  }

  /// Where message [seq] is: the extra record that holds its page, or null
  /// for the ring. Only for a number that [held] contains.
  String? pageOf(int seq, int per) => pages[(seq - 1) ~/ per];
}

/// The header of a contact's side of a conversation
class PeerHeader extends Outbox {
  PeerHeader._(
    Outbox box,
    this.id,
    this.route,
    this.ack,
    this.count,
    this.signature,
    this.pinned,
    this.epoch,
    this.offer,
    this.answer,
  ) : super(next: box.next, main: box.main, pages: box.pages);

  /// [per] is how many messages the record's ring holds, [sent] the number
  /// of our last message, and [ours] says whether a record is one of our
  /// own, which no page of theirs can be.
  factory PeerHeader.parse(
    List<int> data, {
    required int per,
    required int sent,
    required bool Function(String) ours,
  }) {
    final j = decodeObject(data);
    final id = peerIdentityOf(j);
    final box = Outbox._read(j, per, ours);
    // The route is a blob of Veilid's; it is only checked to be one
    final route = j['route'] == null ? null : _string(j, 'route', max: 16384);
    if (route != null) _bytes(j, 'route', max: 12288);
    final ack = _int(j, 'ack', min: 0, max: maxSeq, orElse: 0);
    if (ack > sent) {
      // Believed, it would mark as read what was never read, and let the
      // messages still waiting be written over
      throw WireError('it confirms message $ack, and only $sent were sent');
    }
    // Both or neither: a count without a signature says nothing, and a
    // signature without a count could be published again later
    final signature = j['sig'] == null ? null : _bytes(j, 'sig', length: 64);
    final count = j['c'] == null
        ? null
        : _int(j, 'c', min: 1, max: maxHeaderCount);
    if ((signature == null) != (count == null)) {
      throw const WireError('a signed header has "c" and "sig", both');
    }
    final pinned = j['p'];
    if (pinned != null && (pinned is! String || !isPublicKey(pinned))) {
      throw const WireError('"p" is not a public key');
    }
    return PeerHeader._(
      box,
      id,
      route,
      ack,
      count,
      signature,
      pinned as String?,
      _int(j, 'se', min: 0, max: maxHeaderCount, orElse: 0),
      _offerOf(j['so']),
      _answerOf(j['sa']),
    );
  }

  static KeyOffer? _offerOf(Object? json) {
    if (json == null) return null;
    final j = _object(json, 'the offer of keys');
    _bytes(j, 'm', length: kemPublicLength);
    return KeyOffer(_publicKeyOf(j, 'k'), j['m'] as String);
  }

  static KeyAnswer? _answerOf(Object? json) {
    if (json == null) return null;
    final j = _object(json, 'the answer to our keys');
    _bytes(j, 'c', length: kemCiphertextLength);
    return KeyAnswer(
      epoch: _int(j, 'e', min: 1, max: maxHeaderCount),
      offer: _publicKeyOf(j, 'o'),
      once: _publicKeyOf(j, 'k'),
      first: _publicKeyOf(j, 'r'),
      carried: j['c'] as String,
    );
  }

  /// What the writer's identity key signs in this header, for the
  /// conversation [conversation] and the writer's [side] of it. [own] says
  /// the conversation is one where each side has a record of its own, whose
  /// headers also say whom the writer takes for the other side.
  String signedText(String conversation, int side, {bool own = false}) =>
      headerSignedText(
        conversation: conversation,
        side: side,
        count: count ?? 0,
        next: next,
        ack: ack,
        main: main,
        pages: pages,
        route: route,
        id: id,
        own: own,
        pinned: pinned,
        epoch: epoch,
        offer: offer,
        answer: answer,
      );

  /// The session the writer sends in, 0 before there is one
  final int epoch;

  /// One-time keys to start a session with the writer, and what they say of
  /// a session they started with ours: see ratchet.dart
  final KeyOffer? offer;
  final KeyAnswer? answer;

  /// Whose identity key the writer takes for the other side's, in a
  /// conversation where each side has a record of its own; null while the
  /// inviter has heard from nobody
  final String? pinned;

  /// Which writing of the header this is: it only grows. Null in a header
  /// that is not signed, as all were before signatures.
  final int? count;

  /// The identity key's signature over [signedText]; null if not signed
  final Uint8List? signature;

  /// The writer's identity public key
  final String id;

  /// The writer's private route, base64, while they are reachable
  final String? route;

  /// How far the writer has read our messages
  final int ack;
}

/// The largest count a header can carry: it is a time in milliseconds, and
/// this is far beyond any clock
const maxHeaderCount = 1 << 50;

/// The text a conversation header's signature is made over. It names the
/// conversation and the side, so that a header cannot be moved to another
/// place, and every field a reader acts on, in one fixed order:
///
///   kast-h2|conversation|side|count|next|ack|main|pages|route|id
///
/// with `main` empty when there is none, `pages` as `page=key` in rising
/// order of page joined by commas, and `route` as published or empty. No
/// field can contain the separator.
///
/// Where each side has a record of its own ([own]) the text starts with
/// `kast-h4` and goes on with whom the writer takes for the other side, the
/// session they send in, their offer of keys and their answer to ours.
String headerSignedText({
  required String conversation,
  required int side,
  required int count,
  required int next,
  required int ack,
  required int? main,
  required Map<int, String> pages,
  required String? route,
  required String id,
  bool own = false,
  String? pinned,
  int epoch = 0,
  KeyOffer? offer,
  KeyAnswer? answer,
}) {
  final listed = pages.keys.toList()..sort();
  return [
    own ? 'kast-h4' : 'kast-h2',
    conversation,
    side,
    count,
    next,
    ack,
    main ?? '',
    [for (final p in listed) '$p=${pages[p]}'].join(','),
    route ?? '',
    id,
    if (own) ...[pinned ?? '', epoch, offer?.text ?? '', answer?.text ?? ''],
  ].join('|');
}

/// The identity key in a conversation header, which is all that is read of
/// an inviter's header before the conversation exists
String _publicKeyOf(Map<String, dynamic> j, String key) {
  final v = j[key];
  if (v is! String || !isPublicKey(v)) {
    throw WireError('"$key" is not a public key');
  }
  return v;
}

String peerIdentityOf(Map<String, dynamic> header) {
  final id = header['id'];
  if (id is! String || !isPublicKey(id)) {
    throw const WireError('"id" is not a public key');
  }
  return id;
}

/// How a group member's record is laid out: the header, then what changes
/// seldom and is read only when the header says that it did, then a ring of
/// messages.
const groupOfferSlot = 1;
const groupBoxSlot = 2;
const groupBoxSlots = 8;
const groupListSlot = groupBoxSlot + groupBoxSlots;
const groupListSlots = 4;
const groupRingSlot = groupListSlot + groupListSlots;

/// The fewest subkeys a member's record can have
const minGroupSlots = groupRingSlot + 2;

/// A group message as stored: encrypted with a key of its own
class GroupMessage {
  GroupMessage._(this.epoch, this.nonce, this.body);

  factory GroupMessage.decode(List<int> data) {
    final j = decodeObject(data);
    if (j['gk'] != 3) {
      throw const WireError('it is not sealed with its writer\'s keys');
    }
    return GroupMessage._(
      _int(j, 'e', min: 1, max: maxHeaderCount),
      _bytes(j, 'n', length: 24),
      _bytes(j, 'c'),
    );
  }

  /// The epoch of its writer's
  final int epoch;
  final Uint8List nonce;
  final Uint8List body;
}

/// The most sealing adds to a group message in base64
const groupEnvelopeBytes = 110;

/// Something kept in subkeys of its own: in how many, and the SHA-256 of
/// it, in hex
class PartsRef {
  const PartsRef(this.count, this.hash);

  static PartsRef? _of(Map<String, dynamic> j, String key, int most) {
    final v = j[key];
    if (v == null) return null;
    if (v is! List || v.length != 2) {
      throw WireError('"$key" does not say where to read');
    }
    final [count, hash] = v;
    if (count is! int ||
        count < 1 ||
        count > most ||
        hash is! String ||
        !_hex64.hasMatch(hash)) {
      throw WireError('"$key" does not say where to read');
    }
    return PartsRef(count, hash);
  }

  final int count;
  final String hash;

  List<Object> toJson() => [count, hash];
}

/// Numbers by the tag of a member
Map<String, int> _byTag(Map<String, dynamic> j, String key, int most) {
  final v = j[key];
  if (v == null) return const {};
  if (v is! Map<String, dynamic> || v.length > 4 * maxMembers) {
    throw WireError('"$key" is not a list by member');
  }
  return {
    for (final e in v.entries)
      if (_tag.hasMatch(e.key)) e.key: _int(v, e.key, min: 0, max: most),
  };
}

/// The header of a group member's record. It is signed with the member's
/// key in the group, over the text as it was written.
class GroupHeader extends Outbox {
  GroupHeader._(
    Outbox box, {
    required this.count,
    required this.first,
    required this.left,
    required this.over,
    required this.gone,
    required this.ack,
    required this.got,
    required this.epoch,
    required this.offer,
    required this.boxes,
    required this.nonce,
    required this.sealed,
    required this.signature,
    required this.body,
  }) : super(next: box.next, main: box.main, pages: box.pages);

  /// [me] is our tag in the group and [sent] the number of our last message
  /// there: a header cannot confirm more than that.
  factory GroupHeader.parse(
    List<int> data, {
    required int per,
    required int sent,
    required String me,
    required bool Function(String) ours,
  }) {
    final outer = decodeObject(data);
    final body = _string(outer, 'b', max: maxWireBytes);
    final j = decodeObject(utf8.encode(body));
    if (j['v'] != 4) throw const WireError('it is of another version');
    final box = Outbox._read(j, per, ours);
    final ack = _byTag(j, 'acks', maxSeq)[me] ?? 0;
    if (ack > sent) {
      throw WireError('it confirms message $ack, and only $sent were sent');
    }
    final gone = j['gone'];
    if (gone != null && (gone is! List || gone.length > 4 * maxMembers)) {
      throw const WireError('"gone" is not a list of members');
    }
    final offer = _stringOrNull(j, 'o', max: 16);
    if (offer != null && !_tag.hasMatch(offer)) {
      throw const WireError('"o" names no offer');
    }
    final x = j['x'] == null ? null : _object(j['x'], '"x"');
    return GroupHeader._(
      box,
      count: _int(j, 'c', min: 1, max: maxHeaderCount),
      first: _int(j, 'first', min: 1, max: box.next, orElse: 1),
      left: j['left'] == true,
      over: j['over'] == true,
      gone: {...?(gone as List?)?.whereType<String>()},
      ack: ack,
      got: _byTag(j, 'got', maxHeaderCount)[me] ?? 0,
      epoch: _int(j, 'e', min: 0, max: maxHeaderCount, orElse: 0),
      offer: offer,
      boxes: PartsRef._of(j, 'k', groupBoxSlots),
      nonce: x == null ? null : _bytes(x, 'n', length: 24),
      sealed: x == null ? null : _bytes(x, 'c'),
      signature: _bytes(outer, 's', length: 64),
      body: body,
    );
  }

  /// Which writing of the header this is: it only grows
  final int count;

  /// The first message number kept in this record: where a record made when
  /// its writer moved starts
  final int first;

  /// The member announced that they left
  final bool left;

  /// The member goes on in another record, which the sealed part names
  final bool over;

  /// The tags of those the writer moved away from
  final Set<String> gone;

  /// How far the writer has read our messages, and the newest of our epochs
  /// they were given
  final int ack;
  final int got;

  /// The writer's epoch, 0 before there is one
  final int epoch;

  /// The name of the offer in [groupOfferSlot]
  final String? offer;

  /// What is in the subkeys from [groupBoxSlot]
  final PartsRef? boxes;

  /// The members' part
  final Uint8List? nonce;
  final Uint8List? sealed;

  final Uint8List signature;
  final String body;

  /// What the signature is over, for the header in the record [head]
  static String signedText(String gid, String head, String body) =>
      'kast-g3|head|$gid|${head.split(':').take(2).join(':')}|$body';
}

/// The members' part of a group header
class GroupPrivate {
  GroupPrivate(this.to, this.list, this.digest);

  factory GroupPrivate.decode(List<int> data) {
    final j = decodeObject(data);
    final digest = _stringOrNull(j, 'd', max: 32);
    return GroupPrivate(
      j['to'] == null ? null : _recordKeyOf(j, 'to'),
      PartsRef._of(j, 'l', groupListSlots),
      digest,
    );
  }

  /// The record its writer goes on in
  final String? to;

  /// The list of members in the subkeys from [groupListSlot], and what is
  /// in it: the same for everyone who has the same
  final PartsRef? list;
  final String? digest;
}

/// The offer a member publishes
KeyOffer groupOfferOf(List<int> data) {
  final j = decodeObject(data);
  final kem = _bytes(j, 'm', length: kemPublicLength);
  return KeyOffer(_publicKeyOf(j, 'k'), base64.encode(kem));
}

/// The list of members as one passes it on: the statements, not yet
/// checked, and where each member writes, by tag
(List<Object?> said, Map<String, String> heads) groupListOf(List<int> data) {
  final j = decodeObject(data);
  final said = j['say'];
  final at = j['at'];
  if (said is! List || at is! Map<String, dynamic> || at.length > maxMembers) {
    throw const WireError('it is not a list of members');
  }
  return (
    said,
    {
      for (final e in at.entries)
        if (_tag.hasMatch(e.key)) e.key: _recordKeyOf(at, e.key),
    },
  );
}

/// The boxes for one reader among those a member publishes
List<Parcel> groupBoxesFor(String tag, List<int> data) {
  final j = decodeObject(data);
  final mine = j[tag];
  if (mine == null) return const [];
  try {
    if (mine is! List || mine.length > 2 * maxBoxes) {
      throw const FormatException();
    }
    final parcels = [
      for (final p in mine) Parcel.fromJson(p as Map<String, dynamic>),
    ];
    for (final p in parcels) {
      final carried = p.carried;
      if (p.boxes.length > 2 * maxBoxes ||
          carried != null && carried.length != kemCiphertextLength ||
          p.boxes.any(
            (b) => !isPublicKey(b.public) || b.nonce.length != 24 || b.step < 0,
          )) {
        throw const FormatException();
      }
    }
    return parcels;
    // Whatever is wrong with it, it is not what this app writes
    // ignore: avoid_catching_errors
  } on Object catch (_) {
    throw const WireError('its boxes are not boxes');
  }
}

// --------------------------------------------------------------- envelopes

/// A one-to-one message as stored and sent: encrypted, then signed
class Envelope {
  Envelope(this.message, this.signature);

  factory Envelope.parse(Object? json) {
    final j = _object(json, 'the message');
    final seq = _int(j, 'q', min: 1, max: maxSeq);
    return Envelope(
      SealedMessage(
        epoch: _int(j, 'e', min: 1, max: maxHeaderCount),
        key: _publicKeyOf(j, 'k'),
        first: _int(j, 'f', min: 1, max: seq),
        seq: seq,
        nonce: _bytes(j, 'n', length: 24),
        body: _bytes(j, 'b'),
      ),
      _bytes(j, 's', length: 64),
    );
  }

  factory Envelope.decode(List<int> data) => Envelope.parse(_decode(data));

  Map<String, dynamic> toJson() => {
    'e': message.epoch,
    'k': message.key,
    'f': message.first,
    'q': message.seq,
    'n': base64.encode(message.nonce),
    's': base64.encode(signature),
    'b': base64.encode(message.body),
  };

  final SealedMessage message;

  /// The sender's identity key's signature over the message as encrypted
  final Uint8List signature;
}

/// The most an [Envelope] adds to the encrypted message in base64: keys,
/// numbers, nonce and signature, and the JSON around them
const envelopeBytes = 256;

/// What arrives over our route: a message of a conversation, or the
/// question whether we are there
class Direct {
  Direct(this.conversation, this.envelope);

  factory Direct.decode(List<int> data) {
    final j = decodeObject(data);
    final c = j['c'];
    if (c is! String || !isConversationId(c)) {
      throw const WireError('"c" is not a conversation');
    }
    return Direct(c, j['ping'] == 1 ? null : Envelope.parse(j['e']));
  }

  final String conversation;

  /// Null when it only asks whether we are there
  final Envelope? envelope;
}

// ---------------------------------------------------------------- messages

/// A message named by another: its number and who wrote it, as a side of
/// the conversation's record or, in a group, the tag of a head record
class WireRef {
  WireRef(this.seq, this.author);

  /// Null if [json] is not a reference
  static WireRef? of(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final seq = json['s'];
    final author = json['a'];
    if (seq is! int || seq < 1 || seq > maxSeq) return null;
    if (author is int) return WireRef(seq, author);
    if (author is String && author.length <= 64) return WireRef(seq, author);
    return null;
  }

  final int seq;

  /// An int for a side, a String for a tag
  final Object author;
}

/// A reaction as it arrives: the message it is on and the emoji, empty to
/// take it off. Whether the emoji is one is for [isReaction] to say.
class Reaction {
  Reaction(this.on, this.emoji);

  /// Null if [json] is not a reaction
  static Reaction? of(Object? json) {
    final on = WireRef.of(json);
    final emoji = json is Map<String, dynamic> ? json['e'] : null;
    return on == null || emoji is! String ? null : Reaction(on, emoji);
  }

  final WireRef on;
  final String emoji;
}

/// The longest reaction taken from the other side, in UTF-16 units: room for
/// an emoji made of several joined ones
const maxReaction = 32;

// Unicode's Extended_Pictographic property as pairs of first and last,
// in order, without the few that are letters in the eye of a reader
// (©, ®, ™, ℹ, Ⓜ). Made from the Dart runtime's own tables.
const _pictographic = <int>[
  0x203C,
  0x203C,
  0x2049,
  0x2049,
  0x2194,
  0x2199,
  0x21A9,
  0x21AA,
  0x231A,
  0x231B,
  0x2328,
  0x2328,
  0x23CF,
  0x23CF,
  0x23E9,
  0x23F3,
  0x23F8,
  0x23FA,
  0x25AA,
  0x25AB,
  0x25B6,
  0x25B6,
  0x25C0,
  0x25C0,
  0x25FB,
  0x25FE,
  0x2600,
  0x2604,
  0x260E,
  0x260E,
  0x2611,
  0x2611,
  0x2614,
  0x2615,
  0x2618,
  0x2618,
  0x261D,
  0x261D,
  0x2620,
  0x2620,
  0x2622,
  0x2623,
  0x2626,
  0x2626,
  0x262A,
  0x262A,
  0x262E,
  0x262F,
  0x2638,
  0x263A,
  0x2640,
  0x2640,
  0x2642,
  0x2642,
  0x2648,
  0x2653,
  0x265F,
  0x2660,
  0x2663,
  0x2663,
  0x2665,
  0x2666,
  0x2668,
  0x2668,
  0x267B,
  0x267B,
  0x267E,
  0x267F,
  0x2692,
  0x2697,
  0x2699,
  0x2699,
  0x269B,
  0x269C,
  0x26A0,
  0x26A1,
  0x26A7,
  0x26A7,
  0x26AA,
  0x26AB,
  0x26B0,
  0x26B1,
  0x26BD,
  0x26BE,
  0x26C4,
  0x26C5,
  0x26C8,
  0x26C8,
  0x26CE,
  0x26CF,
  0x26D1,
  0x26D1,
  0x26D3,
  0x26D4,
  0x26E9,
  0x26EA,
  0x26F0,
  0x26F5,
  0x26F7,
  0x26FA,
  0x26FD,
  0x26FD,
  0x2702,
  0x2702,
  0x2705,
  0x2705,
  0x2708,
  0x270D,
  0x270F,
  0x270F,
  0x2712,
  0x2712,
  0x2714,
  0x2714,
  0x2716,
  0x2716,
  0x271D,
  0x271D,
  0x2721,
  0x2721,
  0x2728,
  0x2728,
  0x2733,
  0x2734,
  0x2744,
  0x2744,
  0x2747,
  0x2747,
  0x274C,
  0x274C,
  0x274E,
  0x274E,
  0x2753,
  0x2755,
  0x2757,
  0x2757,
  0x2763,
  0x2764,
  0x2795,
  0x2797,
  0x27A1,
  0x27A1,
  0x27B0,
  0x27B0,
  0x27BF,
  0x27BF,
  0x2934,
  0x2935,
  0x2B05,
  0x2B07,
  0x2B1B,
  0x2B1C,
  0x2B50,
  0x2B50,
  0x2B55,
  0x2B55,
  0x3030,
  0x3030,
  0x303D,
  0x303D,
  0x3297,
  0x3297,
  0x3299,
  0x3299,
  0x1F004,
  0x1F004,
  0x1F02C,
  0x1F02F,
  0x1F094,
  0x1F09F,
  0x1F0AF,
  0x1F0B0,
  0x1F0C0,
  0x1F0C0,
  0x1F0CF,
  0x1F0D0,
  0x1F0F6,
  0x1F0FF,
  0x1F170,
  0x1F171,
  0x1F17E,
  0x1F17F,
  0x1F18E,
  0x1F18E,
  0x1F191,
  0x1F19A,
  0x1F1AE,
  0x1F1E5,
  0x1F201,
  0x1F20F,
  0x1F21A,
  0x1F21A,
  0x1F22F,
  0x1F22F,
  0x1F232,
  0x1F23A,
  0x1F23C,
  0x1F23F,
  0x1F249,
  0x1F25F,
  0x1F266,
  0x1F321,
  0x1F324,
  0x1F393,
  0x1F396,
  0x1F397,
  0x1F399,
  0x1F39B,
  0x1F39E,
  0x1F3F0,
  0x1F3F3,
  0x1F3F5,
  0x1F3F7,
  0x1F3FA,
  0x1F400,
  0x1F4FD,
  0x1F4FF,
  0x1F53D,
  0x1F549,
  0x1F54E,
  0x1F550,
  0x1F567,
  0x1F56F,
  0x1F570,
  0x1F573,
  0x1F57A,
  0x1F587,
  0x1F587,
  0x1F58A,
  0x1F58D,
  0x1F590,
  0x1F590,
  0x1F595,
  0x1F596,
  0x1F5A4,
  0x1F5A5,
  0x1F5A8,
  0x1F5A8,
  0x1F5B1,
  0x1F5B2,
  0x1F5BC,
  0x1F5BC,
  0x1F5C2,
  0x1F5C4,
  0x1F5D1,
  0x1F5D3,
  0x1F5DC,
  0x1F5DE,
  0x1F5E1,
  0x1F5E1,
  0x1F5E3,
  0x1F5E3,
  0x1F5E8,
  0x1F5E8,
  0x1F5EF,
  0x1F5EF,
  0x1F5F3,
  0x1F5F3,
  0x1F5FA,
  0x1F64F,
  0x1F680,
  0x1F6C5,
  0x1F6CB,
  0x1F6D2,
  0x1F6D5,
  0x1F6E5,
  0x1F6E9,
  0x1F6E9,
  0x1F6EB,
  0x1F6F0,
  0x1F6F3,
  0x1F6FF,
  0x1F7DA,
  0x1F7FF,
  0x1F80C,
  0x1F80F,
  0x1F848,
  0x1F84F,
  0x1F85A,
  0x1F85F,
  0x1F888,
  0x1F88F,
  0x1F8AE,
  0x1F8AF,
  0x1F8BC,
  0x1F8BF,
  0x1F8C2,
  0x1F8CF,
  0x1F8D9,
  0x1F8FF,
  0x1F90C,
  0x1F93A,
  0x1F93C,
  0x1F945,
  0x1F947,
  0x1F9FF,
  0x1FA58,
  0x1FA5F,
  0x1FA6E,
  0x1FAFF,
  0x1FC00,
  0x1FFFD,
];

bool _isPictographic(int cp) {
  var lo = 0;
  var hi = _pictographic.length ~/ 2 - 1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    if (cp < _pictographic[2 * mid]) {
      hi = mid - 1;
    } else if (cp > _pictographic[2 * mid + 1]) {
      lo = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}

bool _isRegional(int cp) => cp >= 0x1F1E6 && cp <= 0x1F1FF;
bool _isSelector(int cp) => cp == 0xFE0E || cp == 0xFE0F;
bool _isSkin(int cp) => cp >= 0x1F3FB && cp <= 0x1F3FF;

/// Whether a text can be shown as a reaction: one emoji and nothing else.
/// That is a pictograph with its variation selector and skin tone, several
/// of those joined by zero-width joiners, a flag of two regional
/// indicators or of tags, or a keycap. No letter, no digit outside a
/// keycap, no space of any kind, no other character that is not shown: a
/// reaction stands beside a message in the reader's own interface and
/// must not be able to say anything there.
bool isReaction(String emoji) {
  if (emoji.isEmpty || emoji.length > maxReaction) return false;
  final cps = emoji.runes.toList();
  final n = cps.length;
  // A lone half of a pair is no character at all
  if (cps.any((c) => c >= 0xD800 && c <= 0xDFFF)) return false;
  var i = 0;
  // A keycap: a digit, # or *, then the enclosing mark
  if (n >= 2 &&
      (cps[0] >= 0x30 && cps[0] <= 0x39 || cps[0] == 0x23 || cps[0] == 0x2A)) {
    i = cps[1] == 0xFE0F ? 2 : 1;
    return i == n - 1 && cps[i] == 0x20E3;
  }
  // A flag: two regional indicators
  if (_isRegional(cps[0])) {
    return n == 2 && _isRegional(cps[1]);
  }
  // A flag of a part of a country: the black flag, tags, the end tag
  if (cps[0] == 0x1F3F4 && n > 2 && cps[1] >= 0xE0020 && cps[1] <= 0xE007E) {
    for (i = 1; i < n - 1; i++) {
      if (cps[i] < 0xE0020 || cps[i] > 0xE007E) return false;
    }
    return cps[n - 1] == 0xE007F;
  }
  // Pictographs, each with what may follow it, joined by joiners
  while (true) {
    if (i >= n || !_isPictographic(cps[i])) return false;
    i++;
    if (i < n && _isSelector(cps[i])) i++;
    if (i < n && _isSkin(cps[i])) i++;
    if (i == n) return true;
    if (cps[i] != 0x200D) return false;
    i++;
  }
}

/// The second layer of encryption around a message's text
class ExtraBlob {
  ExtraBlob(this.kind, this.nonce, this.carried, this.data);

  factory ExtraBlob.parse(Object? json) {
    final j = _object(json, '"x"');
    return ExtraBlob(
      _string(j, 't', max: 16),
      _stringOrNull(j, 'n', max: 64) ?? '',
      _stringOrNull(j, 'e', max: 4096) ?? '',
      _string(j, 'd', max: maxWireBytes),
    );
  }

  /// 'psk', 'mlkem' or 'pgp'
  final String kind;

  /// Nonce, base64; not for pgp
  final String nonce;

  /// mlkem: the ciphertext that carries this message's key, base64
  final String carried;

  /// The encrypted payload: base64, or for pgp an armored OpenPGP message
  final String data;
}

/// What the second layer protects, once opened
class ExtraInner {
  ExtraInner(
    this.conversation,
    this.seq,
    this.text,
    this.media,
    this.reply,
    this.reaction,
    this.control,
  );

  factory ExtraInner.parse(String plain) {
    if (plain.length > maxWireBytes) {
      throw const WireError('too large to be read');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(plain);
    } on FormatException {
      throw const WireError('not JSON');
    }
    final j = _object(decoded, 'the protected part');
    return ExtraInner(
      _string(j, 'c', max: 64),
      _int(j, 'seq', min: 1, max: maxSeq),
      _string(j, 'text', max: maxTextUnits),
      j['m'] == null ? null : cleanMedia(j['m']),
      j['re'],
      j['rx'],
      {
        for (final k in controlKeys)
          if (j[k] != null) k: j[k],
      },
    );
  }

  /// What a message can ask for besides being shown, and travels inside the
  /// layer when the contact's version reads it there: a deletion, a
  /// profile, a word about the relay. A group invitation is not among
  /// them: it has to be acted on by a side whose layer is not set up.
  static const controlKeys = ['d', 'p', 'r'];

  /// What was asked for inside the layer, as it was written
  final Map<String, dynamic> control;

  /// The message that asks for what [control] holds, read like one that
  /// asked for it outside the layer; null if nothing is asked for
  WireMessage? controlMessage({required int ts, required int now}) =>
      control.isEmpty
      ? null
      : WireMessage.parse({
          'seq': seq,
          'ts': ts,
          'text': '',
          ...control,
        }, now: now);

  final String conversation;
  final int seq;
  final String text;
  final Map<String, dynamic>? media;

  /// The message this one answers, as it was written: see [WireRef.of]
  final Object? reply;

  /// A reaction, as it was written: see [Reaction.of]
  final Object? reaction;
}

/// A group invitation or the reply to one, carried in a one-to-one message
sealed class GroupCtl {
  GroupCtl(this.gid);

  factory GroupCtl.parse(Object? json) {
    final j = _object(json, '"g"');
    final gid = j['gid'];
    if (gid is! String || !isConversationId(gid)) {
      throw const WireError('"gid" is not the id of a group');
    }
    switch (j['t']) {
      case 'invite':
        final title = cleanName(_string(j, 'name', max: 1024));
        return GroupInvitation(
          gid,
          title: title.isEmpty ? 'Group' : title,
          creator: _publicKeyOf(j, 'creator'),
          by: _publicKeyOf(j, 'by'),
          head: _recordKeyOf(j, 'head'),
          slots: _int(
            j,
            'slots',
            min: minGroupSlots,
            max: maxGroupSlots,
            orElse: 128,
          ),
        );
      case 'join':
        return GroupJoin(
          gid,
          head: _recordKeyOf(j, 'head'),
          public: _publicKeyOf(j, 'i'),
        );
      default:
        return GroupOther(gid);
    }
  }

  /// The group's id
  final String gid;
}

class GroupInvitation extends GroupCtl {
  GroupInvitation(
    super.gid, {
    required this.title,
    required this.creator,
    required this.by,
    required this.head,
    required this.slots,
  });

  /// The group's name: one line, never empty
  final String title;

  /// The creator's key in the group, which all authority there comes from
  final String creator;

  /// The key of whoever invites, and their record
  final String by;
  final String head;

  /// Subkeys of each member's record
  final int slots;
}

class GroupJoin extends GroupCtl {
  GroupJoin(super.gid, {required this.head, required this.public});

  /// The new member's record, and their key in the group
  final String head;
  final String public;
}

/// A group message of a kind this version does not know
class GroupOther extends GroupCtl {
  GroupOther(super.gid);
}

/// What a contact says about a private relay
class RelayCtl {
  RelayCtl(this.type, this.url, this.secret, {this.home = false});

  factory RelayCtl.parse(Object? json) {
    final j = _object(json, '"r"');
    final secret = _stringOrNull(j, 's', max: 64);
    if (secret != null && !_hex64.hasMatch(secret)) {
      throw const WireError('"s" is not the secret of a channel');
    }
    return RelayCtl(
      _string(j, 't', max: 16),
      _stringOrNull(j, 'u', max: 300),
      secret,
      home: j['h'] == 1,
    );
  }

  /// 'offer', 'accept', 'decline', 'off' or 'hold'
  final String type;

  /// offer: the relay's address, as they wrote it
  final String? url;

  /// offer: the channel's secret, 32 bytes in hex
  final String? secret;

  /// offer: the relay is their personal relay
  final bool home;
}

/// What a contact says about themselves
class ProfileCard {
  ProfileCard(this.name, this.media);

  factory ProfileCard.parse(Object? json) {
    final j = _object(json, '"p"');
    final name = j['n'] == null ? '' : _string(j, 'n', max: 1024);
    return ProfileCard(
      cleanName(name),
      j['m'] == null ? null : cleanMedia(j['m'], avatar: true),
    );
  }

  /// Their name, fit to show; empty if they gave none
  final String name;

  /// Their picture, if they have one: see [cleanMedia]
  final Map<String, dynamic>? media;
}

/// The description of a picture or file, reduced to what is known and
/// checked: nothing else of what the sender wrote is kept. With [avatar],
/// only what a profile picture may be.
///
/// - `t`: 'img' or 'file'; any other kind is a file
/// - `u`: where the encrypted bytes are: DHT records, a blob in the
///   conversation's relay channel, or a web address from before relays
/// - `k`, `n`: the key and nonce, base64, of the right length
/// - `s`: the size stated, within the limit
/// - `c`: for DHT records, how many values, matching the records named
/// - `f`, `v`: a file's name and a voice message's length
/// - `w`, `h`: a picture's size in pixels as the sender states it, which
///   only shapes the frame until the picture is measured here
Map<String, dynamic> cleanMedia(Object? json, {bool avatar = false}) {
  final j = _object(json, 'the attachment');
  final kind = _string(j, 't', max: 16) == 'img' ? 'img' : 'file';
  if (avatar && kind != 'img') {
    throw const WireError('a profile picture is a picture');
  }
  final address = _string(j, 'u', max: 1200);
  _bytes(j, 'k', length: 32);
  _bytes(j, 'n', length: 24);
  final size = _int(
    j,
    's',
    min: 0,
    max: avatar ? maxAvatarBytes : maxMediaBytes,
    orElse: 0,
  );
  var count = 0;
  if (address.startsWith(inDht)) {
    final keys = address.substring(inDht.length).split(',');
    final most = avatar ? 10 : maxMediaBytes ~/ mediaChunk + 1;
    count = _int(j, 'c', min: 1, max: most);
    if (keys.length != (count / mediaChunks).ceil() ||
        !keys.every(isRecordKey) ||
        keys.toSet().length != keys.length) {
      throw const WireError('the attachment names the wrong records');
    }
  } else if (avatar) {
    throw const WireError('a profile picture is kept in the DHT');
  } else if (address.startsWith(inRelay)) {
    if (!isBlobId(address.substring(inRelay.length))) {
      throw const WireError('the attachment is not a blob of a relay');
    }
  } else {
    final uri = Uri.tryParse(address);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      throw const WireError('the attachment has an unknown kind of address');
    }
  }
  final name = j['f'];
  final voice = j['v'];
  final w = j['w'];
  final h = j['h'];
  return {
    't': kind,
    if (kind == 'file' && name is String) 'f': cleanFileName(name),
    if (kind == 'file' && voice is int && voice > 0 && voice <= 3600000)
      'v': voice,
    'u': address,
    'k': _string(j, 'k', max: 64),
    'n': _string(j, 'n', max: 64),
    's': size,
    if (kind == 'img' && w is int && h is int && _side(w) && _side(h)) ...{
      'w': w,
      'h': h,
    },
    if (count > 0) 'c': count,
  };
}

bool _side(int n) => n > 0 && n <= 1 << 20;

/// What becomes of something received as a picture
enum PictureVerdict {
  /// Shown as a picture
  show,

  /// Kept as a file to open elsewhere: it is not a picture this app reads
  asFile,

  /// Not kept: decoding it would take more memory than a picture may
  refuse,
}

/// What to do with something received as a picture, given the [size] in
/// pixels its header states, or null if it has none that can be read.
/// With [avatar], as a profile picture: smaller, and never kept as a file.
PictureVerdict pictureVerdict((int, int)? size, {bool avatar = false}) {
  if (size == null || size.$1 < 1 || size.$2 < 1) {
    return avatar ? PictureVerdict.refuse : PictureVerdict.asFile;
  }
  final (w, h) = size;
  final side = avatar ? maxAvatarSide : maxPictureSide;
  final pixels = avatar ? maxAvatarPixels : maxPicturePixels;
  // Compared one side at a time first: the product of two sides within
  // the limit cannot overflow
  return w > side || h > side || w * h > pixels
      ? PictureVerdict.refuse
      : PictureVerdict.show;
}

/// A file's name as its sender gave it, made safe to show and to save
/// under: without any path; without control characters, or characters
/// that are not shown or that turn the direction of the text around
/// (U+202A–202E, U+2066–2069, U+200B–200F, U+FEFF and their kind), so
/// that `invoice\u202Efdp.apk` reads as what it is; spaces single; and
/// no longer than [maxFileNameLength], the extension kept, since that is
/// what says what opens it.
String cleanFileName(String raw) {
  final some = raw.length > 4096 ? raw.substring(raw.length - 4096) : raw;
  final name = some
      .split(RegExp(r'[/\\]'))
      .last
      .replaceAll(_spaces, ' ')
      .replaceAll(_unseen, '')
      .replaceAll(_joiners, '')
      .trim();
  final short = _capKeepingEnd(name, maxFileNameLength);
  return short.isEmpty || short == '.' || short == '..' ? 'file' : short;
}

/// [name] in at most [max] characters: the middle gives way, the
/// extension stays
String _capKeepingEnd(String name, int max) {
  final runes = name.runes.toList();
  if (runes.length <= max) return name;
  final dot = runes.lastIndexOf(0x2e);
  // An extension is short; a dot far from the end is just a dot
  final ext = dot > 0 && runes.length - dot <= 16
      ? runes.sublist(dot)
      : const <int>[];
  return String.fromCharCodes([
    ...runes.take(max - ext.length - 1),
    0x2026,
    ...ext,
  ]);
}

/// A message, once decrypted: of a conversation or of a group
class WireMessage {
  WireMessage._({
    required this.seq,
    required this.ts,
    required this.text,
    this.media,
    this.extra,
    this.delete,
    this.ctl,
    this.relay,
    this.profile,
    this.reply,
    this.reaction,
    this.reacts = false,
    this.unusable,
  });

  /// [now] is this phone's clock in milliseconds: a message cannot be from
  /// later than that.
  factory WireMessage.parse(Object? json, {required int now}) {
    final j = _object(json, 'the message');
    final seq = _int(j, 'seq', min: 1, max: maxSeq);
    final stated = j['ts'];
    if (stated is! int) throw const WireError('"ts" is not a time');
    final ts = stated < 0 || stated > now + _clockSkewMs ? now : stated;
    final text = _string(j, 'text', max: maxTextUnits);
    // What is not said but done: a message of this kind that makes no
    // sense is dropped whole, without a trace in the conversation
    GroupCtl? ctl;
    RelayCtl? relay;
    ProfileCard? profile;
    int? delete;
    String? unusable;
    try {
      if (j['d'] != null) delete = _int(j, 'd', min: 1, max: maxSeq);
      if (j['g'] != null) ctl = GroupCtl.parse(j['g']);
      if (j['r'] != null) relay = RelayCtl.parse(j['r']);
      if (j['p'] != null) profile = ProfileCard.parse(j['p']);
    } on WireError catch (e) {
      unusable = e.message;
    }
    return WireMessage._(
      seq: seq,
      ts: ts,
      text: text,
      media: j['m'] == null ? null : cleanMedia(j['m']),
      extra: j['x'] == null ? null : ExtraBlob.parse(j['x']),
      delete: delete,
      ctl: ctl,
      relay: relay,
      profile: profile,
      reply: j['re'],
      reaction: j['rx'],
      reacts: j['rx'] != null,
      unusable: unusable,
    );
  }

  final int seq;

  /// When it was sent, by the sender's clock, in milliseconds; this phone's
  /// time of reading if the sender's makes no sense
  final int ts;
  final String text;

  /// A picture or file: see [cleanMedia]
  final Map<String, dynamic>? media;
  final ExtraBlob? extra;

  /// A request to remove the sender's earlier message with this number
  final int? delete;
  final GroupCtl? ctl;
  final RelayCtl? relay;
  final ProfileCard? profile;

  /// The message this one answers, as it was written: see [WireRef.of]
  final Object? reply;

  /// A reaction, as it was written: see [Reaction.of]
  final Object? reaction;

  /// Whether the message is a reaction, usable or not: never something said
  final bool reacts;

  /// Why a message that asks for something to be done cannot be acted on;
  /// null for a message that is in order
  final String? unusable;
}

// ------------------------------------------------------------- invite code

/// What an invite code holds
class InviteCode {
  InviteCode(
    this.id,
    this.record,
    this.writer,
    this.slots,
    this.secret,
    this.identity,
  );

  factory InviteCode.parse(String code) {
    final text = code.trim();
    if (text.isEmpty || text.length > 2048) {
      throw const WireError('not an invite code');
    }
    final Map<String, dynamic> j;
    try {
      j = decodeObject(base64Url.decode(base64Url.normalize(text)));
    } on FormatException {
      throw const WireError('not an invite code');
    }
    final id = j['id'];
    if (id is! String || !isConversationId(id)) {
      throw const WireError('the invite names no conversation');
    }
    final version = _int(j, 'v', min: 1, max: 1 << 20, orElse: 1);
    if (version > _version) {
      throw const WireError('the invite is of a later version of Kast');
    }
    if (version < _version) {
      throw const WireError('the invite is of an earlier version of Kast');
    }
    final writer = j['hw'];
    if (writer is! String || !isKeyPair(writer)) {
      throw const WireError('the invite holds no key to write with');
    }
    final record = _recordKeyOf(j, 'k');
    final identity = j['i'];
    if (identity is! String || !isPublicKey(identity)) {
      throw const WireError('the invite names nobody');
    }
    return InviteCode(
      id,
      record,
      writer,
      _int(j, 'n', min: minSlots, max: maxSideSlots),
      _bytes(j, 's', length: 32),
      identity,
    );
  }

  /// 3 since conversations have sessions: the two before it are not taken
  static const _version = 3;

  /// The code for an invite
  static String encode({
    required String id,
    required String record,
    required String writer,
    required int slots,
    required List<int> secret,
    required String identity,
  }) => base64Url
      .encode(
        utf8.encode(
          jsonEncode({
            'v': _version,
            'id': id,
            'k': record,
            'hw': writer,
            'n': slots,
            's': base64.encode(secret),
            'i': identity,
          }),
        ),
      )
      .replaceAll('=', '');

  /// The conversation's id
  final String id;

  /// The inviter's record
  final String record;

  /// The key pair in the code, which writes nothing but the place where the
  /// invited side announces itself
  final String writer;

  /// Subkeys per side
  final int slots;

  /// What only the two who hold the code know. A relay opens the record for
  /// a phone and learns the key to write with, but never this.
  final Uint8List secret;

  /// The inviter's identity key
  final String identity;
}

/// The text an invited side's announcement is signed and keyed over: the
/// conversation, the identity key it announces and the record it will
/// write to
String helloText(String conversation, String id, String record) =>
    'kast-hello1|$conversation|$id|$record';

/// What the invite's secret is hashed in front of, to key an announcement:
/// BLAKE3 over the two is a keyed hash, the secret being of a fixed length
Uint8List helloKeyed(List<int> secret, String text) =>
    Uint8List.fromList([...secret, ...utf8.encode(text)]);

/// An invited side's announcement, in the one subkey of the inviter's
/// record that the key in the invite code writes: who they are and, sealed
/// for the inviter, the record they write to
class Hello {
  Hello._(this.id, this.nonce, this.body, this.mac, this.signature);

  factory Hello.parse(List<int> data) {
    final j = decodeObject(data);
    if (_int(j, 'v', min: 1, max: 1 << 20) != 1) {
      throw const WireError('the announcement is of a later version');
    }
    return Hello._(
      peerIdentityOf(j),
      _bytes(j, 'n', length: 24),
      _bytes(j, 'b', max: 256),
      _bytes(j, 'm', length: 32),
      _bytes(j, 'sig', length: 64),
    );
  }

  static Map<String, dynamic> encode({
    required String id,
    required List<int> nonce,
    required List<int> body,
    required List<int> mac,
    required List<int> signature,
  }) => {
    'v': 1,
    'id': id,
    'n': base64.encode(nonce),
    'b': base64.encode(body),
    'm': base64.encode(mac),
    'sig': base64.encode(signature),
  };

  /// The record the sealed part names, once opened: a record key, or an
  /// error
  static String record(List<int> plain) {
    final String text;
    try {
      text = utf8.decode(plain);
    } on FormatException {
      throw const WireError('the announcement names no record');
    }
    if (!isRecordKey(text)) {
      throw const WireError('the announcement names no record');
    }
    return text;
  }

  /// The identity key announced
  final String id;

  /// Nonce and body of the sealed record key
  final Uint8List nonce;
  final Uint8List body;

  /// BLAKE3 of the invite's secret and [helloText]
  final Uint8List mac;

  /// The announced identity key's signature over [helloText]
  final Uint8List signature;
}
