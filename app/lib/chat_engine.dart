// Messaging logic on top of Veilid. Wire-compatible with the Rust CLI in ../src/main.rs.
//
// Each conversation is one DHT record with two writers, created by the inviter:
//   side 0 (inviter, the record owner)   the first half of the subkeys
//   side 1 (invitee, a schema member)    the second half
// Within a side, the first subkey is a header (next sequence number and the
// writer's current private route) and the rest is a ring of recent messages.
// New conversations have 128 subkeys per side; older ones have 32.
//
// The invite code carries the record key, which includes the record's encryption
// key, and the invitee's writer keypair. Only the two holders can read or write.
//
// Each side also has its own identity keypair, generated on its own device and
// published in its header. Messages are signed with it and encrypted with a key
// agreed between the two identities, so a party who only intercepted the invite
// code cannot read them, and neither side can forge the other's messages. The
// peer's identity is pinned the first time it is seen; comparing the safety code
// out of band detects an attacker who used an intercepted invite first.
//
// Delivery paths:
//   route  an app call over the peer's private route; instant, needs both online
//   dht    the message is written to the record; the peer reads it when next online

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:veilid/veilid.dart';

import 'backup.dart';
import 'call.dart';
import 'extra_layer.dart';
import 'group_move.dart';
import 'group_keys.dart';
import 'group_roster.dart';
import 'ratchet.dart';
import 'ratchet_crypto.dart';
import 'relay.dart';
import 'relay_net.dart';
import 'tor.dart';
import 'usage.dart';
import 'wire.dart';

export 'wire.dart' show inDht, maxReaction;

/// Subkeys per side in new conversations. Veilid limits each value to 1 MiB
/// divided by the record's subkey count, so more subkeys keep more messages
/// but make the longest possible one shorter: 128 per side keeps 127 messages
/// of up to about 2,800 bytes of text, and leaves room for the header, whose
/// route alone can exceed 1,400 bytes.
const _sideSubkeys = 128;

/// Subkeys per side in conversations created before the count was configurable
const _legacySideSubkeys = 32;
const maxTextBytes = 4096;

/// Bytes Veilid adds to a value when it encrypts it for the record
const _valueOverhead = 64;
const _pollInterval = Duration(seconds: 20);

/// How many missed messages to fetch from the DHT at the same time
const _fetchBatch = 16;
const _native = MethodChannel('kast/native');

/// Extra records kept per outbox before the oldest unread one is given up
const _maxPages = 8;

/// Subkeys in a group member's head record
const _groupSlots = 128;

int _nowMs() => DateTime.now().millisecondsSinceEpoch;

/// How far the playback of a voice message is
class VoiceNow {
  const VoiceNow(this.path, this.posMs, this.durMs, this.playing);

  final String path;
  final int posMs;
  final int durMs;
  final bool playing;
}

/// A file another app shared to Kast, copied to this app's cache
class SharedFile {
  const SharedFile({
    required this.name,
    this.path,
    this.picture = false,
    this.error,
  });

  final String name;

  /// Where the copy is; null if it could not be taken
  final String? path;

  /// Whether it is sent as a picture, shown in the conversation
  final bool picture;

  /// Why it could not be taken
  final String? error;
}

/// What another app shared to Kast, or a contact's shortcut that was
/// tapped: then there is a conversation and nothing to send.
class SharedIn {
  const SharedIn({this.key, this.text, this.files = const [], this.more = 0});

  factory SharedIn.fromNative(Map<Object?, Object?> j) => SharedIn(
    key: j['conv'] as String?,
    text: switch (j['text']) {
      final String t when t.trim().isNotEmpty => t.trim(),
      _ => null,
    },
    files: [
      for (final f in (j['files'] as List?) ?? const [])
        if (f is Map)
          SharedFile(
            name: (f['name'] as String?) ?? 'file',
            path: f['path'] as String?,
            picture: (f['picture'] as bool?) ?? false,
            error: f['error'] as String?,
          ),
    ],
    more: (j['more'] as int?) ?? 0,
  );

  /// The shortcut of the conversation it is for, if one was chosen in the
  /// system's share sheet: see [shortcutKey]
  final String? key;
  final String? text;
  final List<SharedFile> files;

  /// How many files were left out because there were too many
  final int more;

  bool get isEmpty => text == null && files.isEmpty;

  /// The same, for another conversation or none
  SharedIn only() => SharedIn(text: text, files: files, more: more);

  /// Remove the copies, once sent or given up
  void discard() {
    for (final f in files) {
      final p = f.path;
      if (p != null) {
        unawaited(File(p).delete().then((_) {}, onError: (Object _) {}));
      }
    }
  }
}

/// The name Android knows a conversation's shortcut by. Not the
/// conversation's own id, which stays inside the app.
String shortcutKey(String conversationId) =>
    headTag('kast-shortcut|$conversationId');

/// One message as another names it, to answer it or to react to it: whose
/// it is and its number among that person's messages
class MessageRef {
  const MessageRef({required this.mine, required this.seq, this.from, this.by});

  factory MessageRef.fromJson(Map<String, dynamic> j) => MessageRef(
    mine: (j['me'] as bool?) ?? false,
    seq: j['s'] as int,
    from: _savedName(j['f']),
    by: j['b'] as String?,
  );

  /// The message [m] itself
  MessageRef.of(ChatMessage m)
    : mine = m.mine,
      seq = m.seq,
      from = m.from,
      by = m.by;

  final bool mine;
  final int seq;

  /// In a group, the name of the member who wrote it, unless it is ours:
  /// for showing. Who it is goes by [by].
  final String? from;

  /// In a group, the tag of the writer's head record, unless it is ours
  final String? by;

  Map<String, dynamic> toJson() => {
    's': seq,
    if (mine) 'me': true,
    'f': ?from,
    'b': ?by,
  };
}

/// A member's name as an earlier version may have saved it, made fit to
/// show the way a name from the network now is before it is kept
String? _savedName(Object? name) =>
    name is String ? cleanName(name, max: maxLabelLength) : null;

class ChatMessage {
  ChatMessage({
    required this.mine,
    required this.seq,
    required this.ts,
    required this.text,
    this.info = '',
    this.from,
    this.by,
    this.media,
    String? file,
    this.extra,
    this.event = false,
    this.quiet = false,
    this.reply,
    this.myReaction,
    this.checked = true,
    this.invite,
  }) : onDisk = file;

  factory ChatMessage.fromJson(Map<String, dynamic> j) =>
      ChatMessage(
          mine: j['mine'] as bool,
          seq: j['seq'] as int,
          ts: j['ts'] as int,
          text: j['text'] as String,
          info: (j['info'] as String?) ?? '',
          from: _savedName(j['from']),
          by: j['by'] as String?,
          media: _storedMedia(j['m'], (j['mine'] as bool?) ?? false),
          file: j['file'] as String?,
          extra: j['x'] as String?,
          event: (j['ev'] as bool?) ?? false,
          // Events saved before there were quiet ones: told apart by their words
          quiet:
              (j['q'] as bool?) ??
              ((j['ev'] as bool?) ?? false) && !_noticed(j['text'] as String),
          reply: j['re'] is Map<String, dynamic>
              ? MessageRef.fromJson(j['re'] as Map<String, dynamic>)
              : null,
          myReaction: j['rm'] as String?,
          // Absent in what a version that did not look has saved
          checked: j['pc'] == true,
          invite: j['gi'] as String?,
        )
        ..reactions.addAll({
          // One kept by a version that took any short text is not shown
          for (final e in ((j['rt'] as Map?) ?? const {}).entries)
            if (e.key is String && e.value is String && isReaction(e.value))
              e.key as String: e.value as String,
        })
        ..reactedBy.addAll(
          ((j['rb'] as Map?) ?? const {}).cast<String, String>(),
        );

  /// The description of an attachment as it was saved. One of our own is
  /// as we wrote it. A received one saved by a version that kept whatever
  /// the sender wrote is reduced to what is checked; if nothing of it
  /// holds, the message is kept without it.
  static Map<String, dynamic>? _storedMedia(Object? saved, bool mine) {
    if (saved is! Map<String, dynamic>) return null;
    if (mine) return saved;
    try {
      return cleanMedia(saved);
    } on WireError {
      return null;
    }
  }

  static bool _noticed(String text) =>
      text.toLowerCase().contains('call') ||
      text.contains('Answer in the contact details') ||
      text.startsWith('You were removed');

  final bool mine;
  final int seq;
  final int ts;

  /// What was said. For an invitation to a group ([invite]), the group's
  /// name and nothing else.
  String text;

  /// Set on an invitation to a group, ours or the contact's: the group's
  /// id. This, and never what a message says, is what makes it be shown
  /// as an invitation. Empty on one from a version that joined at once,
  /// where there is nothing left to answer.
  String? invite;

  /// Something that happened in the conversation, such as a member leaving
  /// a group; nobody said it
  final bool event;

  /// An event that is only bookkeeping, such as a group moving to new keys:
  /// it is shown in the conversation, but does not bring the conversation
  /// to the top of the list or become its preview
  final bool quiet;

  /// In a group, the name of the member who sent it, as it was then: for
  /// showing. Who sent it goes by [by], never by this.
  String? from;

  /// In a group, the tag of the head record it was read from: who sent it.
  /// Null in a message kept by a version that noted the name only, when no
  /// single member had that name by the time writers were noted.
  String? by;

  /// The earlier message this one answers
  MessageRef? reply;

  /// The emoji we put on this message
  String? myReaction;

  /// The emoji the others put on it, for showing: by member name in a
  /// group, and under the empty name for the contact of a conversation
  final Map<String, String> reactions = {};

  /// In a group, whose each of [reactions] is: the name it stands under,
  /// by the tag of the head record of the member who put it there. Two
  /// members never share an entry, whatever they are called.
  final Map<String, String> reactedBy = {};

  /// Whether it can be answered and reacted to: something a person said,
  /// that was sent and could be read
  bool get answerable =>
      !event && !broken && keyLabel == null && invite == null && seq > 0;

  /// A picture: where its encrypted form is held, and the key to it
  final Map<String, dynamic>? media;

  /// Where the picture or file is on this phone, once fetched: for the
  /// engine's own bookkeeping. What is shown goes by [file].
  String? onDisk;

  /// Whether a received picture's size in pixels was read from its header
  /// on this phone and found within what is shown. Saved with the message;
  /// one read from a profile that does not say so was kept by a version
  /// that did not look, and is checked once: see [held].
  bool checked;

  /// Whether this is a received picture that is on the phone but was never
  /// checked: it is not offered for showing until it has been
  bool get held =>
      onDisk != null && !mine && media != null && !isFile && !checked;

  /// Where the picture or file is on this phone, for showing, opening and
  /// sharing: null until it is fetched, and while a picture is [held]
  String? get file => held ? null : onDisk;
  set file(String? path) => onDisk = path;

  /// Being fetched right now, or the last attempt failed; not saved
  bool fetching = false;
  bool fetchFailed = false;

  /// What stands for the message in a list or a notification
  String get summary => broken
      ? 'Message that could not be read'
      : invite != null
      ? 'Invitation to the group “$text”'
      : keyLabel ??
            (text.isNotEmpty || media == null
                ? text
                : isVoice
                ? 'Voice message'
                : isFile
                ? 'File: $fileName'
                : 'Picture');

  /// A picture's width divided by its height, once known: from the sender,
  /// or measured on this phone
  double? get aspect {
    final w = media?['w'];
    final h = media?['h'];
    return w is num && h is num && w > 0 && h > 0 ? w / h : null;
  }

  /// Set while the picture is being measured, so that it happens once
  bool measuring = false;

  /// Whether the attachment is a file to save, not a picture to show
  bool get isFile => media?['t'] == 'file';

  /// Whether the file is a voice message: one that states how long it is.
  /// An app that does not know them shows it as a sound file.
  bool get isVoice => isFile && voiceMs > 0;

  /// A voice message's length in milliseconds, as the sender stated it
  int get voiceMs {
    final v = media?['v'];
    return v is num && v.isFinite ? v.toInt() : 0;
  }

  /// The attachment's name as the sender gave it, without any path
  String get fileName {
    final name = media?['f'];
    return cleanFileName(name is String ? name : '');
  }

  /// The attachment's size in bytes, as the sender stated it
  int get mediaSize {
    final size = media?['s'];
    return size is int ? size : 0;
  }

  /// Where the attachment's encrypted form is held
  String get _address {
    final address = media?['u'];
    return address is String ? address : '';
  }

  /// The kind of public key for the extra layer that the message is, or
  /// null: a key and nothing else, so not one with an attachment
  String? get keyKind =>
      invite != null || media != null ? null : keyMessage(text);

  /// What to show in place of the text when the message is a public key for
  /// the extra layer
  String? get keyLabel => switch (keyKind) {
    'mlkem' => 'Post-quantum public key',
    'pgp' => 'OpenPGP public key',
    _ => null,
  };

  /// Whether the picture is kept in a DHT record instead of on a server
  bool get overVeilid => _address.startsWith(inDht);

  /// Whether the attachment is held in the conversation's relay channel
  bool get overRelay => _address.startsWith(inRelay);

  /// For an attachment from before relays: the server holding it
  String get mediaHost => Uri.tryParse(_address)?.host ?? '';

  /// Whether the attachment is held by a web server the sender chose, as
  /// was done before relays. Nothing sends this any more and it is never
  /// fetched: that would be the phone connecting, by its own address, to a
  /// place a contact names.
  bool get legacyHeld => media != null && !overVeilid && !overRelay;

  /// How the message travelled; shown when delivery details are turned on
  String info;

  /// What the conversation's extra encryption did for this message: its kind
  /// ('psk', 'mlkem' or 'pgp') when it protected it, 'missing' when it was
  /// set but the message came without it, 'failed' when it could not be
  /// opened or applied, 'unreadable' when the message itself could not be
  String? extra;

  /// Whether the extra layer protected this message
  bool get extraOk => extra == 'psk' || extra == 'mlkem' || extra == 'pgp';

  /// Whether there is nothing to show but that something went wrong
  bool get broken =>
      extra == 'failed' || extra == 'notset' || extra == 'unreadable';

  /// Whether our message is safely stored on the network for the contact
  bool get stored => info.contains('stored in DHT');

  /// Whether the contact's device confirmed receiving our message
  bool get delivered => info.contains('acknowledged');

  Map<String, dynamic> toJson() => {
    'mine': mine,
    'seq': seq,
    'ts': ts,
    'text': text,
    'info': info,
    if (from != null) 'from': from,
    'by': ?by,
    if (media != null) 'm': media,
    if (onDisk != null) 'file': onDisk,
    if (checked && onDisk != null && !mine && media != null && !isFile)
      'pc': true,
    if (extra != null) 'x': extra,
    if (event) 'ev': true,
    if (event) 'q': quiet,
    're': ?reply?.toJson(),
    'rm': ?myReaction,
    if (reactions.isNotEmpty) 'rt': reactions,
    if (reactedBy.isNotEmpty) 'rb': reactedBy,
    'gi': ?invite,
  };
}

/// An invitation to a group that waits for the user's answer
class GroupInvite {
  GroupInvite({
    required this.gid,
    required this.title,
    required this.creator,
    required this.by,
    required this.head,
    required this.slots,
    required this.seq,
    required this.ts,
  });

  /// Null if what was saved is not an invitation
  static GroupInvite? fromJson(Object? j) {
    if (j is! Map<String, dynamic>) return null;
    try {
      // Read the way it was when it arrived: nothing more is taken on trust
      // from the profile than from the contact
      final ctl = GroupCtl.parse({...j, 't': 'invite'});
      final seq = j['seq'];
      final ts = j['ts'];
      if (ctl is! GroupInvitation || seq is! int || ts is! int) return null;
      return GroupInvite(
        gid: ctl.gid,
        title: ctl.title,
        creator: ctl.creator,
        by: ctl.by,
        head: ctl.head,
        slots: ctl.slots,
        seq: seq,
        ts: ts,
      );
    } on WireError {
      return null;
    }
  }

  /// The group's id
  final String gid;

  /// The group's name: one clean line
  final String title;

  /// The creator's key in the group, which all authority there comes from
  final String creator;

  /// The key of whoever invites, and their record
  final String by;
  final String head;

  /// Subkeys of each member's record
  final int slots;

  /// The number of the contact's message that carried it, and its time
  final int seq;
  final int ts;

  Map<String, dynamic> toJson() => {
    'gid': gid,
    'name': title,
    'creator': creator,
    'by': by,
    'head': head,
    'slots': slots,
    'seq': seq,
    'ts': ts,
  };
}

/// An extra record holding one page of our messages
class PageRec {
  PageRec(this.key, this.owner);
  final String key;
  final String owner;
}

/// Another member of a group, identified by their key in it
class GroupMember implements SeenState {
  GroupMember({
    required this.head,
    required this.name,
    this.seenFloor = 0,
    this.acked = 0,
    this.left = false,
    this.via,
    this.public,
    this.was,
    List<String> past = const [],
  }) : key = RecordKey.fromString(head),
       tag = public == null ? headTag(head) : memberTag(public),
       past = [...past.skip(max(0, past.length - _mostPast))];

  factory GroupMember.fromJson(Map<String, dynamic> j) =>
      GroupMember(
          head: j['head'] as String,
          name: _savedName(j['name']) ?? '',
          seenFloor: (j['seen_floor'] as int?) ?? 0,
          acked: (j['acked'] as int?) ?? 0,
          left: (j['left'] as bool?) ?? false,
          via: j['via'] as String?,
          public: j['public'] as String?,
          was: j['was'] as String?,
          past: ((j['past'] as List?) ?? const []).whereType<String>().toList(),
        )
        ..seenExtra.addAll(((j['seen_extra'] as List?) ?? []).whereType<int>())
        ..headerCount = (j['header_count'] as int?) ?? 0
        ..got = (j['got'] as int?) ?? 0
        ..offerId = j['offer_id'] as String?
        ..offer = switch (j['offer']) {
          {'k': final String k, 'm': final String m} => KeyOffer(k, m),
          _ => null,
        }
        ..trimSeen();

  /// The same member, who writes in another record from now on
  GroupMember at(String head) =>
      GroupMember.fromJson({...toJson(), 'head': head})..listed = listed;

  /// How many earlier records of a member are remembered: one for each
  /// time the group moved
  static const _mostPast = 16;

  /// Where they write now
  final String head;
  final RecordKey key;

  /// The member's signing key in the group; null in a group of an earlier
  /// version
  final String? public;

  /// A short form of that key: what this member's messages, deletions and
  /// reactions go by. A name is only what is shown.
  final String tag;

  /// The newest epoch of ours their header says they were given
  int got = 0;

  /// The keys they publish for boxes to be sealed to
  String? offerId;
  KeyOffer? offer;

  // Not persisted

  /// The list of theirs that we took in, and the boxes that held nothing
  /// for us
  String? listed;
  String? tried;

  /// They write in another record, since when we have known, and which it
  /// is as another member has it
  int? overSince;
  String? elsewhere;

  /// What the member is called on this phone: unique among the members of
  /// the group, and never what the user is called. See [GroupState.label].
  String name;

  /// The tags of the head records this member had before [was], oldest
  /// first: a member is the same person through every move of the group
  final List<String> past;

  /// Whether this member writes, or wrote before the group moved, under
  /// the head record with this tag
  bool wrote(String tag) => tag == this.tag || tag == was || past.contains(tag);

  /// The one-to-one conversation with this member, if we invited them or
  /// they us
  final String? via;

  /// The tag of the head record this member had before the group last moved
  final String? was;

  /// What we have received from this member
  @override
  int seenFloor;
  @override
  final Set<int> seenExtra = {};

  /// How far this member has confirmed reading our messages
  int acked;

  /// The member announced that they left the group
  bool left;

  Map<String, dynamic> toJson() => {
    'head': head,
    'name': name,
    'seen_floor': seenFloor,
    'seen_extra': seenExtra.toList(),
    'acked': acked,
    if (left) 'left': true,
    'via': ?via,
    'public': ?public,
    if (got > 0) 'got': got,
    'offer_id': ?offerId,
    'offer': ?offer?.toJson(),
    'was': ?was,
    if (past.isNotEmpty) 'past': past,
    if (headerCount > 0) 'header_count': headerCount,
  };

  /// The count of the newest header of theirs: an older one is not taken
  int headerCount = 0;
}

/// What makes a conversation a group
class GroupState {
  GroupState({required this.title, this.admin = ''});

  factory GroupState.fromJson(Map<String, dynamic> j, String gid) {
    final g = GroupState(
      title: j['title'] as String,
      admin: (j['admin'] as String?) ?? '',
    );
    for (final m in [
      ...(j['members'] as List?) ?? const [],
      // From a version that kept a member twice while the group moved
      ...(j['old'] as List?) ?? const [],
    ]) {
      final member = GroupMember.fromJson(m as Map<String, dynamic>);
      g.members[member.head] = member;
    }
    g.invited.addAll(((j['invited'] as Map?) ?? {}).cast<String, String>());
    g.closed = (j['closed'] as bool?) ?? false;
    g.first = (j['first'] as int?) ?? 1;
    g.headerCount = (j['header_count'] as int?) ?? 0;
    g.pair = j['pair'] as String?;
    if (j['roster'] case final Map<String, dynamic> roster) {
      g.roster = Roster.fromJson(gid, roster);
    }
    if (j['next'] case final Map<String, dynamic> next) {
      g.next = (
        record: next['record'] as String,
        writer: next['writer'] as String,
      );
    }
    g.gone.addAll(((j['gone'] as List?) ?? const []).cast<String>());
    g.wrote.addAll(((j['wrote'] as Map?) ?? {}).cast<String, String>());
    g.keys = GroupKeys.fromJson(j['keys'] as Map<String, dynamic>?);
    // Absent in what a version that went by names has saved
    g.keyed = j['keyed'] == true;
    return g;
  }

  /// Whether what is kept of this group says who wrote each message by
  /// head record. A group saved by a version that kept names only does
  /// not, until [Conversation.noteWriters] has gone through it, once.
  bool keyed = true;

  /// The group's name as its creator set it
  final String title;

  /// In a group of an earlier version, the creator's record
  final String admin;

  /// Our signing key pair in this group: who we are here, through every
  /// move to a new record
  String? pair;

  /// What we go by in this group; nothing in a group of an earlier version
  late final String me = pair == null
      ? ''
      : memberTag(KeyPair.fromString(pair!).key.toString());

  /// Who is in the group and who may change that; null in a group of an
  /// earlier version
  Roster? roster;

  /// The keys of messages: each has one of its own
  GroupKeys keys = GroupKeys();

  bool get isAdmin => roster?.isAdmin(me) ?? false;
  bool get isCreator => roster?.creatorTag == me;

  /// Whether [m] made the group
  bool createdBy(GroupMember m) =>
      roster == null ? m.head == admin : m.tag == roster!.creatorTag;

  /// Where everyone writes, by tag, as far as we know
  Map<String, String> headsWith(String own) => {
    for (final m in members.values) m.tag: m.head,
    me: own,
  };

  /// The record we are about to go on in: kept before the old record says
  /// so, since the others go by that
  ({String record, String writer})? next;

  /// Those we have to leave behind and still share a record with
  final Set<String> gone = {};

  /// What the subkeys beside the header hold, so that they are written only
  /// when it changes: 'o' the offer, 'k' the boxes, 'l' the list
  final Map<String, String> wrote = {};

  /// Our header is not yet as it should be
  bool stale = false;

  /// The first message number kept in our current record
  int first = 1;

  /// Which writing of our header the last one was: it only grows
  int headerCount = 0;

  /// The other members, by head record
  final Map<String, GroupMember> members = {};

  /// What the app calls the user among the members of a group: no member
  /// goes by it
  static const self = 'You';

  Iterable<GroupMember> get everyone => members.values;

  GroupMember? withTag(String tag) =>
      members.values.where((m) => m.tag == tag).firstOrNull;

  /// The member who writes, or wrote, under the head record with [tag]
  GroupMember? writer(String tag) =>
      everyone.where((m) => m.tag == tag).firstOrNull ??
      everyone.where((m) => m.wrote(tag)).firstOrNull;

  /// Whether two tags are records of one member
  bool sameWriter(String a, String b) =>
      a == b || everyone.any((m) => m.wrote(a) && m.wrote(b));

  /// The one member called [name], if exactly one is: what a message kept
  /// with nothing but a name can still be told by
  GroupMember? named(String name) {
    final all = everyone.where((m) => m.name == name).toList();
    if (all.isEmpty) return null;
    final first = all.first;
    // Before and after a move, a member is listed twice and is one
    return all.every((m) => first.wrote(m.tag) || m.wrote(first.tag))
        ? first
        : null;
  }

  /// A name to show a member by, made from the name published for them:
  /// one line, not what the user is called, and not the name of another
  /// member, where names that look alike count as the same. [of] is
  /// the member it is for, if they are here already.
  String label(String published, {GroupMember? of}) {
    var name = cleanName(published, max: maxMemberNameLength);
    if (name.isEmpty) name = 'Member';
    if (nameKey(name) == nameKey(self)) name = '$name (member)';
    final taken = {
      for (final m in everyone)
        if (!identical(m, of)) nameKey(m.name),
    };
    if (!taken.contains(nameKey(name))) return name;
    for (var i = 2; ; i++) {
      final next = '$name ($i)';
      if (!taken.contains(nameKey(next))) return next;
    }
  }

  /// Give every member a name of their own: for a list kept by a version
  /// that took names as they came.
  void uniqueLabels() {
    final seen = <GroupMember>[];
    final taken = <String>{};
    for (final m in everyone.toList()) {
      final same = seen
          .where((o) => o.wrote(m.tag) || m.wrote(o.tag))
          .firstOrNull;
      if (same != null) {
        m.name = same.name;
      } else {
        var name = cleanName(m.name, max: maxLabelLength);
        if (name.isEmpty) name = 'Member';
        if (nameKey(name) == nameKey(self)) name = '$name (member)';
        var unique = name;
        for (var i = 2; taken.contains(nameKey(unique)); i++) {
          unique = '$name ($i)';
        }
        m.name = unique;
        taken.add(nameKey(unique));
      }
      seen.add(m);
    }
  }

  /// Whether [head] is a record we already read for this group, however its
  /// key is written
  bool reads(String head) => members.keys.any((k) => sameRecord(k, head));

  /// Contacts we invited who have not joined yet, by conversation id
  final Map<String, String> invited = {};

  /// We were taken out of the group: nothing more is sent or read
  bool closed = false;

  /// Set while we announce that we are leaving
  bool leaving = false;

  /// Not persisted: the read confirmations last published in our header
  String acksSent = '';

  String get acksNow =>
      members.values.map((m) => '${m.tag}:${m.seenFloor}').join(',');

  Map<String, dynamic> toJson() => {
    'title': title,
    if (admin.isNotEmpty) 'admin': admin,
    'members': members.values.map((m) => m.toJson()).toList(),
    'invited': invited,
    if (closed) 'closed': true,
    if (first > 1) 'first': first,
    if (headerCount > 0) 'header_count': headerCount,
    'pair': ?pair,
    'roster': ?roster?.toJson(),
    if (next case final n?) 'next': {'record': n.record, 'writer': n.writer},
    if (gone.isNotEmpty) 'gone': gone.toList(),
    if (wrote.isNotEmpty) 'wrote': wrote,
    'keys': keys.toJson(),
    if (keyed) 'keyed': true,
  };
}

class Conversation implements SeenState {
  Conversation({
    required this.name,
    required this.id,
    required this.record,
    required this.writer,
    required this.side,
    required this.identity,
    this.peerIdentity,
    this.invite,
    this.nextSeq = 1,
    this.seenFloor = 0,
    this.slots = _legacySideSubkeys,
    this.group,
  }) : key = RecordKey.fromString(record),
       ackSent = seenFloor;

  factory Conversation.fromJson(Map<String, dynamic> j) {
    final c = Conversation(
      name: j['name'] as String,
      id: j['id'] as String,
      record: j['record'] as String,
      writer: j['writer'] as String,
      side: j['side'] as int,
      identity: j['identity'] as String,
      peerIdentity: j['peer_identity'] as String?,
      invite: j['invite'] as String?,
      nextSeq: j['next_seq'] as int,
      seenFloor: (j['seen_floor'] as int?) ?? 0,
      slots: (j['slots'] as int?) ?? _legacySideSubkeys,
      group: j['group'] == null
          ? null
          : GroupState.fromJson(
              j['group'] as Map<String, dynamic>,
              j['id'] as String,
            ),
    );
    c.mainPage = j['main_page'] as int?;
    ((j['pages'] as Map?) ?? {}).forEach((page, rec) {
      c.pages[int.parse(page as String)] = PageRec(
        (rec as Map)['key'] as String,
        rec['owner'] as String,
      );
    });
    c.ackedFloor = (j['acked_floor'] as int?) ?? 0;
    c.headerCount = (j['header_count'] as int?) ?? 0;
    c.proto = (j['proto'] as int?) ?? 1;
    c.peerRecord = j['peer_record'] as String?;
    c.helloWriter = j['hello_writer'] as String?;
    c.inviteSecret = j['invite_secret'] as String?;
    c.joined = (j['joined'] as bool?) ?? false;
    c.inviteTaken = (j['invite_taken'] as bool?) ?? false;
    c.peerHeaderCount = (j['peer_header_count'] as int?) ?? 0;
    c.seenExtra.addAll(((j['seen_extra'] as List?) ?? []).whereType<int>());
    c.trimSeen();
    c.unread = (j['unread'] as int?) ?? 0;
    c.archived = (j['archived'] as bool?) ?? false;
    c.created = j['created'] as int?;
    c.relayRefused = (j['relay_refused'] as bool?) ?? false;
    final relay = j['relay'] as Map<String, dynamic>?;
    if (relay != null) {
      c.relayUrl = relay['url'] as String?;
      c.relaySecret = relay['secret'] as String?;
      c.relayState = relay['state'] as String?;
      c.relayHome = (relay['home'] as bool?) ?? false;
      c.relayUnasked = (relay['unasked'] as bool?) ?? false;
    }
    c.profileSent = (j['profile_sent'] as int?) ?? 0;
    c.peerName = j['peer_name'] as String?;
    c.avatar = j['avatar'] as String?;
    c.avatarChecked = (j['avatar_ok'] as bool?) ?? false;
    c.chosenAvatar = j['chosen_avatar'] as String?;
    c.restored = (j['restored'] as bool?) ?? false;
    c.outdated = (j['outdated'] as bool?) ?? false;
    if (j['keys'] case final Map<String, dynamic> k) {
      List<Map<String, dynamic>> all(String name) => [
        for (final v in (k[name] as List?) ?? const [])
          v as Map<String, dynamic>,
      ];
      c.session = all('sessions').map(Session.fromJson).firstOrNull;
      c.pastSessions.addAll(all('sessions').skip(1).map(Session.fromJson));
      if (k['offer'] case final Map<String, dynamic> o) {
        c.offer = OwnOffer.fromJson(o);
      }
      if (k['answer'] case final Map<String, dynamic> a) {
        c.answer = KeyAnswer.fromJson(a);
      }
      ((k['again'] as Map?) ?? const {}).forEach((seq, sealed) {
        c.again[int.parse(seq as String)] = sealed as String;
      });
    }
    final x = j['extra'] as Map<String, dynamic>?;
    if (x != null) {
      c.extraKind = x['kind'] as String?;
      c.extraSecret = x['secret'] as String?;
      c.kemSeed = x['kem_seed'] as String?;
      c.extraPeerKey = x['peer_key'] as String?;
    }
    c.messages.addAll(
      ((j['history'] as List?) ?? []).map(
        (m) => ChatMessage.fromJson(m as Map<String, dynamic>),
      ),
    );
    for (final saved in (j['invites'] as List?) ?? const []) {
      final invite = GroupInvite.fromJson(saved);
      if (invite != null && c.invites.length < maxInvitesPerContact) {
        c.invites[invite.gid] = invite;
      }
    }
    c.noteWriters();
    return c;
  }

  /// Invitations to groups from this contact that wait for an answer, by
  /// the group's id: nothing exists of a group here until one is accepted
  final Map<String, GroupInvite> invites = {};

  /// Note an invitation as waiting. One for the same group takes the place
  /// of the earlier; beyond [maxInvitesPerContact] the oldest gives way.
  void addInvite(GroupInvite invite) {
    invites.remove(invite.gid);
    while (invites.length >= maxInvitesPerContact) {
      invites.remove(invites.keys.first);
    }
    invites[invite.gid] = invite;
  }

  /// Whether [m] is an invitation from the contact that still waits for
  /// an answer: the one to show Join and Decline with
  bool invitationOpen(ChatMessage m) {
    final gid = m.invite;
    return !m.mine &&
        gid != null &&
        gid.isNotEmpty &&
        invites[gid]?.seq == m.seq;
  }

  static final _added = RegExp(r'^Added you to the group “(.*)”$');
  static final _invited = RegExp(r'^Invited to the group “(.*)”$');

  /// In a conversation kept by a version that told an invitation by the
  /// words of a message: mark those messages as invitations, so that they
  /// go on being shown as such now that words no longer make one. Only a
  /// message that is exactly what that version wrote is marked, and only
  /// the group's name is kept of it, as one clean line.
  void noteInvitations() {
    if (group != null) return;
    for (final m in messages) {
      if (m.event || m.invite != null || m.media != null) continue;
      final match = (m.mine ? _invited : _added).firstMatch(m.text);
      if (match == null) continue;
      final title = cleanName(match.group(1)!);
      m
        ..text = title.isEmpty ? 'Group' : title
        ..invite = '';
    }
  }

  /// In a group kept by a version that went by names: note for each
  /// message, reaction and answer which member it is from, while the names
  /// can still tell. From then on it goes by the member's head record, and
  /// a name is only shown. Where two members share the name, or nobody has
  /// it any more, nothing is noted: the message stays, shown as before,
  /// and no member can have it removed or put a reaction in another's
  /// place. This happens once, before the names change: then every member
  /// gets a name of their own.
  void noteWriters() {
    final g = group;
    if (g == null) return;
    if (g.keyed) {
      g.uniqueLabels();
      return;
    }
    g.keyed = true;
    final byName = <String, String?>{};
    String? tagOf(String? name) => name == null
        ? null
        : byName.putIfAbsent(name, () => g.named(name)?.tag);
    for (final m in messages) {
      if (!m.mine && !m.event) m.by ??= tagOf(m.from);
      final reply = m.reply;
      if (reply != null && !reply.mine && reply.by == null) {
        final tag = tagOf(reply.from);
        if (tag != null) {
          m.reply = MessageRef(
            mine: false,
            seq: reply.seq,
            from: reply.from,
            by: tag,
          );
        }
      }
      for (final name in m.reactions.keys) {
        if (m.reactedBy.containsValue(name)) continue;
        final tag = tagOf(name);
        if (tag != null && !m.reactedBy.containsKey(tag)) {
          m.reactedBy[tag] = name;
        }
      }
    }
    g.uniqueLabels();
    // What is shown follows: a message whose writer is now known shows
    // the name that member has from here on, and nothing kept under what
    // the user is called goes on reading as the user's
    String shown(String? by, String name) {
      final member = by == null ? null : g.writer(by);
      if (member != null) return member.name;
      return nameKey(name) == nameKey(GroupState.self)
          ? '$name (member)'
          : name;
    }

    for (final m in messages) {
      final from = m.from;
      if (!m.mine && !m.event && from != null) m.from = shown(m.by, from);
      final reply = m.reply;
      final answered = reply?.from;
      if (reply != null && !reply.mine && answered != null) {
        m.reply = MessageRef(
          mine: false,
          seq: reply.seq,
          from: shown(reply.by, answered),
          by: reply.by,
        );
      }
      if (m.reactions.isEmpty) continue;
      final tags = {for (final e in m.reactedBy.entries) e.value: e.key};
      final before = Map.of(m.reactions);
      m.reactions.clear();
      m.reactedBy.clear();
      // Those whose writer is known first: the names of members are
      // theirs, and what is left over gives way
      for (final known in [true, false]) {
        for (final e in before.entries) {
          final tag = tags[e.key];
          if ((tag != null) != known) continue;
          final name = shown(tag, e.key);
          var free = name;
          for (var i = 2; m.reactions.containsKey(free); i++) {
            free = '$name ($i)';
          }
          m.reactions[free] = e.value;
          if (tag != null) m.reactedBy[tag] = free;
        }
      }
    }
  }

  /// Our name for the contact
  String name;

  /// Random id shared by both sides; tags direct messages
  final String id;

  /// The conversation's record key, including its encryption key
  String record;

  /// Our writer keypair for our side of the record
  String writer;

  /// 0 if we created the conversation, 1 if we were invited
  final int side;

  /// Our identity keypair for this conversation; never leaves this device
  final String identity;

  /// The contact's identity public key, pinned when first seen
  String? peerIdentity;

  /// The invite code, kept by the inviter so it can be shown again
  String? invite;

  /// Subkeys per side of the record
  final int slots;

  /// How many of each side's latest messages the record keeps
  int get ring => slots - (group?.roster == null ? 1 : groupRingSlot);

  /// Largest value Veilid accepts in this record
  int get maxValue =>
      min(32768, 1048576 ~/ ((group == null ? 2 : 1) * slots)) - _valueOverhead;

  /// Largest header. With a record of its own each side has one subkey more
  /// than its slots at most (the announcement), and the header needs the
  /// room: a route and the public keys for the next session.
  int get maxHeader => own && !isGroup
      ? min(32768, 1048576 ~/ (slots + 1)) - _valueOverhead
      : maxValue;

  /// Set for a group: this record is then our head, read by the other members
  final GroupState? group;

  bool get isGroup => group != null;

  /// From a backup, and not yet compared with what the network holds of
  /// ours: nothing is written before that
  bool restored = false;

  /// Page of our messages held by the record's ring; unset before paging
  int? mainPage;

  /// Pages of our messages held in extra records, by page number
  final Map<int, PageRec> pages = {};

  /// Which of our messages the contact has confirmed receiving
  int ackedFloor = 0;

  /// Whether one of our messages reached the other side: their app
  /// answered when it was sent, or their record says they have read that
  /// far. In a group, every member who is still in it has read that far.
  bool reached(ChatMessage m) {
    if (!m.mine) return false;
    if (m.delivered) return true;
    final g = group;
    if (g == null) return m.seq <= ackedFloor;
    final there = g.members.values.where((x) => !x.left);
    return there.isNotEmpty && there.every((x) => x.acked >= m.seq);
  }

  /// Not persisted: the read confirmation last published in our header
  int ackSent;
  Timer? ackTimer;

  /// 1: both sides write to the one record, the invited side with a key
  /// that was in the invite code. 2: each side has a record of its own;
  /// [record] is ours and [peerRecord] the contact's.
  int proto = 1;

  /// Whether each side writes to a record of its own
  bool get own => proto == 2;

  /// Where the contact writes, when each side has a record of its own: for
  /// the invited side, the inviter's record; for the inviter, the record
  /// the invited side announced, null until then
  String? peerRecord;

  /// The invited side: the key pair that writes its announcement, in the
  /// one subkey of the inviter's record after the inviter's own
  String? helloWriter;

  /// What only the two who hold the invite code know, in base64. It keys
  /// the announcement, which a relay that learnt [helloWriter] cannot make.
  String? inviteSecret;

  /// The invited side: the inviter's header names us as the other side
  bool joined = false;

  /// The invited side: the inviter's header names somebody else, who used
  /// the invite code first. Nothing said here would reach the inviter.
  bool inviteTaken = false;

  /// The record the contact's side is read from; null while the invited
  /// side has not announced its own
  RecordKey? get inKey => !own
      ? key
      : peerRecord == null
      ? null
      : RecordKey.fromString(peerRecord!);

  /// The subkey of the inviter's record that holds the announcement
  int get helloSlot => slots;

  int headerSlot(int side) => own ? 0 : side * slots;

  /// The subkey before the ring of messages
  int ringBase(int side) =>
      group?.roster == null ? headerSlot(side) : groupRingSlot - 1;

  RecordKey key;

  /// Groups: continue in a new head record. Message numbers carry on, so
  /// nothing already shown changes its number.
  void moveTo(String newRecord, String newWriter) {
    record = newRecord;
    writer = newWriter;
    key = RecordKey.fromString(newRecord);
    mainPage = null;
    pages.clear();
  }

  int nextSeq;
  @override
  int seenFloor;
  @override
  final Set<int> seenExtra = {};

  int unread = 0;
  final List<ChatMessage> messages = [];

  /// Kept out of the main list until a new message arrives
  bool archived = false;

  /// When the conversation was added on this device; unknown for old ones
  int? created;

  /// A private relay shared with the contact for pictures and files: its
  /// address, the channel's secret in hex, and where things stand: 'offered'
  /// by us, 'asked' of us, or 'on'
  String? relayUrl;
  String? relaySecret;
  String? relayState;

  /// Whether that relay is the personal relay of one of the two, offered
  /// without being asked for
  bool relayHome = false;

  /// Whether the contact's relay was taken into use without a question,
  /// because this phone reaches it through Tor: the question is asked once
  /// Tor no longer stands between
  bool relayUnasked = false;

  /// Whether one of the two said no to a relay, or stopped one: ours is
  /// then not offered again unless we ask for it
  bool relayRefused = false;

  bool get relayOn => relayState == 'on';

  /// The relay's host, for showing: a hidden service's name is shortened
  String get relayHost => shortOnion(Uri.tryParse(relayUrl ?? '')?.host ?? '');

  /// Which version of our own profile the contact was last sent
  int profileSent = 0;

  /// What the contact calls themselves, and their picture on this phone
  String? peerName;
  String? avatar;

  /// Whether their picture's size in pixels was checked on this phone
  bool avatarChecked = false;

  /// A picture we chose for this conversation ourselves. It stays on this
  /// phone and is shown instead of the contact's own.
  String? chosenAvatar;

  /// What was typed here and not sent. Kept while the app runs, not saved.
  String draft = '';

  /// The picture to show: ours if we chose one, else the contact's own
  String? get picture => chosenAvatar ?? avatar;

  /// The second layer of encryption agreed with the contact: 'psk' (a shared
  /// secret), 'mlkem' (ML-KEM-768 keys), 'pgp' (OpenPGP keys) or none
  String? extraKind;

  /// psk: the secret both sides typed in
  String? extraSecret;

  /// mlkem: the seed of our key pair, base64; kept when the layer is off
  String? kemSeed;

  /// mlkem: the contact's public key, base64. pgp: their armored public key
  String? extraPeerKey;

  /// psk: the key the secret stands for, worked out once
  SharedSecret? pskKey;

  // Not persisted
  bool open = false;

  /// Short code both sides can compare to confirm nobody sits between them
  String? safetyCode;

  /// Set when the contact's side shows a different identity than the pinned one
  bool identityChanged = false;

  /// Whether the contact has accepted the invite
  bool get peerJoined => group != null || peerIdentity != null && !inviteTaken;

  /// Whether there are keys to write with: from when the two sides agreed
  /// on them, a moment after the invite is accepted or a backup restored;
  /// in a group, from when whoever invited us has let us in
  bool get ready => peerJoined && (group?.keys.canWrite ?? (session != null));

  /// Made by a version whose messages had one key for the whole
  /// conversation. What was said is kept; nothing more is sent or read.
  bool outdated = false;

  /// The keys we write and read with, and those of sessions before it that
  /// messages may still arrive in
  Session? session;
  final List<Session> pastSessions = [];

  /// One-time keys the contact can start a session with, published in our
  /// header
  OwnOffer? offer;

  /// What we say of the session we started, until the contact is in it
  KeyAnswer? answer;

  /// Messages the contact has not confirmed, encrypted again for a new
  /// session and still to be stored, as they are stored. Our header says
  /// nothing of the session before they are.
  final Map<int, String> again = {};

  /// Not persisted: messages with a number that are not encrypted yet, and
  /// those not stored yet
  final Set<int> unsealed = {};
  final Set<int> unstored = {};

  Future<void> _keysTurn = Future.value();

  /// Run [use] alone with the conversation's keys, in the order asked: every
  /// use of them leads to other keys, and two at once would undo each other.
  Future<T> withKeys<T>(Future<T> Function() use) {
    final before = _keysTurn;
    final done = Completer<void>();
    _keysTurn = done.future;
    return before.then((_) => use()).whenComplete(done.complete);
  }

  /// Go on in [next], and keep a way to read what is still under way in the
  /// session before
  void turnTo(Session next) {
    if (session case final last?) {
      pastSessions.insert(0, last);
      if (pastSessions.length > 2) pastSessions.removeLast();
    }
    session = next;
  }

  /// Drop the keys that nothing can come for any more
  void tidyKeys() {
    session = session?.forget(seenFloor);
    final from = session?.heardFrom;
    if (from != null && seenFloor >= from - 1) pastSessions.clear();
    for (var i = 0; i < pastSessions.length; i++) {
      pastSessions[i] = pastSessions[i].forget(seenFloor);
    }
  }

  String? peerRouteB64;
  RouteId? peerRoute;

  /// Whether the contact's relay last answered for them: they have a relay
  /// and their phone was not connected to it
  bool peerHeld = false;

  int get peerSide => 1 - side;

  /// The count in the header we last signed. It only grows, and is taken
  /// from the clock so that it also grows after a restore from a backup.
  int headerCount = 0;

  /// The count of the newest signed header of theirs that we took; 0 while
  /// they have not signed one. Once they sign, a header of theirs counts
  /// only if it is signed and no older than this: whoever else can write
  /// their side of the record, with an old invite code or as a relay, can
  /// then neither change a header nor put an old one back unnoticed.
  int peerHeaderCount = 0;

  /// The message another one names, if this phone still has it
  ChatMessage? find(MessageRef r) {
    for (var i = messages.length - 1; i >= 0; i--) {
      final m = messages[i];
      if (m.seq == r.seq &&
          m.mine == r.mine &&
          !m.event &&
          (r.mine || _sameWriter(m, r))) {
        return m;
      }
    }
    return null;
  }

  /// The message with the number [seq] that the contact wrote, or in a
  /// group the member [from]: what a request to delete names. A member
  /// names their own messages only, whatever anyone is called.
  ChatMessage? written(int seq, [GroupMember? from]) {
    if ((group != null) != (from != null)) return null;
    for (final m in messages) {
      if (m.mine || m.event || m.seq != seq) continue;
      final by = m.by;
      if (from == null || (by != null && from.wrote(by))) return m;
    }
    return null;
  }

  /// Whether a message of someone else's is by the one a reference names
  bool _sameWriter(ChatMessage m, MessageRef r) {
    final g = group;
    final by = m.by;
    final named = r.by;
    if (g == null) return true;
    if (by != null && named != null) return g.sameWriter(by, named);
    // Both from before writers were noted, and told by no name since: an
    // answer kept then still shows what it answered
    return by == null && named == null && m.from == r.from;
  }

  /// How a message is named to the other side: its number and who wrote
  /// it. In a conversation that is the writer's side of the record; in a
  /// group, the tag of the writer's head record. Null for a group member
  /// who is no longer known.
  Map<String, dynamic>? wireRef(ChatMessage m) {
    final g = group;
    if (g == null) {
      return {'s': m.seq, 'a': m.mine ? side : peerSide};
    }
    if (m.mine) {
      return {'s': m.seq, 'a': g.pair == null ? headTag(record) : g.me};
    }
    final by = m.by;
    final member = by == null ? null : g.writer(by);
    return member == null ? null : {'s': m.seq, 'a': member.tag};
  }

  /// The message the other side names with [wire], in this phone's terms;
  /// null if it makes no sense here.
  MessageRef? readRef(Object? wire) {
    final ref = WireRef.of(wire);
    if (ref == null) return null;
    final seq = ref.seq;
    final author = ref.author;
    final g = group;
    if (g == null) {
      return author == side || author == peerSide
          ? MessageRef(mine: author == side, seq: seq)
          : null;
    }
    if (author is! String) return null;
    if (author == (g.pair == null ? headTag(record) : g.me))
      return MessageRef(mine: true, seq: seq);
    final member = g.writer(author);
    return member == null
        ? null
        : MessageRef(mine: false, seq: seq, from: member.name, by: member.tag);
  }

  /// Someone else put an emoji on a message, or with an empty one took
  /// theirs off; [from] is the member in a group. Returns the message, or
  /// null if nothing changed.
  ChatMessage? takeReaction(Object? rx, [GroupMember? from]) {
    final reaction = Reaction.of(rx);
    final ref = readRef(rx);
    final m = ref == null ? null : find(ref);
    if (reaction == null || m == null || !m.answerable) return null;
    if ((group != null) != (from != null)) return null;
    final emoji = reaction.emoji;
    if (emoji.isNotEmpty && !isReaction(emoji)) return null;
    // The entry this member has on the message already, under whichever
    // of their records they put it there
    final tag = from == null
        ? null
        : m.reactedBy.keys.where(from.wrote).firstOrNull;
    final known = from == null ? '' : m.reactedBy[tag];
    if (emoji.isEmpty) {
      if (known == null) return null;
      m.reactedBy.remove(tag);
      return m.reactions.remove(known) == null ? null : m;
    }
    var who = known ?? from!.name;
    if (known == null) {
      // A place of their own: never the one another member's reaction
      // stands under, even one who was here before under the same name
      for (var i = 2; m.reactions.containsKey(who); i++) {
        who = '${from!.name} ($i)';
      }
      m.reactedBy[from!.tag] = who;
    }
    if (m.reactions[who] == emoji) return null;
    m.reactions[who] = emoji;
    return m;
  }

  /// The newest thing worth showing for the conversation in a list: a
  /// message, a call, or an event the user has to know about. Bookkeeping
  /// events only count when there is nothing else.
  ChatMessage? get lastShown {
    for (var i = messages.length - 1; i >= 0; i--) {
      if (!messages[i].quiet) return messages[i];
    }
    return messages.isEmpty ? null : messages.last;
  }

  /// When the conversation last saw something worth showing, for sorting
  int get lastActivity => lastShown?.ts ?? 0;

  /// Stable id for this conversation's notification (the service uses 1000)
  int get notificationId =>
      id.codeUnits.fold(7, (h, u) => (h * 31 + u) & 0x3fffffff) | 0x40000000;

  Map<String, dynamic> toJson() => {
    'name': name,
    'id': id,
    'record': record,
    'writer': writer,
    'side': side,
    'identity': identity,
    'peer_identity': peerIdentity,
    'invite': invite,
    'next_seq': nextSeq,
    'seen_floor': seenFloor,
    'slots': slots,
    if (headerCount > 0) 'header_count': headerCount,
    if (proto != 1) 'proto': proto,
    if (peerRecord != null) 'peer_record': peerRecord,
    if (helloWriter != null) 'hello_writer': helloWriter,
    if (inviteSecret != null) 'invite_secret': inviteSecret,
    if (joined) 'joined': true,
    if (inviteTaken) 'invite_taken': true,
    if (peerHeaderCount > 0) 'peer_header_count': peerHeaderCount,
    'seen_extra': seenExtra.toList(),
    'unread': unread,
    'archived': archived,
    'history': messages.map((m) => m.toJson()).toList(),
    if (group != null) 'group': group!.toJson(),
    'main_page': mainPage,
    'pages': {
      for (final e in pages.entries)
        '${e.key}': {'key': e.value.key, 'owner': e.value.owner},
    },
    'acked_floor': ackedFloor,
    if (created != null) 'created': created,
    'profile_sent': profileSent,
    if (relayState != null)
      'relay': {
        'url': relayUrl,
        'secret': relaySecret,
        'state': relayState,
        if (relayHome) 'home': true,
        if (relayUnasked) 'unasked': true,
      },
    if (relayRefused) 'relay_refused': true,
    if (invites.isNotEmpty)
      'invites': invites.values.map((i) => i.toJson()).toList(),
    if (peerName != null) 'peer_name': peerName,
    if (avatar != null) 'avatar': avatar,
    if (avatar != null && avatarChecked) 'avatar_ok': true,
    if (chosenAvatar != null) 'chosen_avatar': chosenAvatar,
    if (restored) 'restored': true,
    if (outdated) 'outdated': true,
    if (session != null || offer != null)
      'keys': {
        'sessions': [
          if (session case final now?) now.toJson(),
          for (final past in pastSessions) past.toJson(),
        ],
        'offer': ?offer?.toJson(),
        'answer': ?answer?.toJson(),
        if (again.isNotEmpty)
          'again': {for (final e in again.entries) '${e.key}': e.value},
      },
    if (extraKind != null || kemSeed != null)
      'extra': {
        'kind': extraKind,
        'secret': extraSecret,
        'kem_seed': kemSeed,
        'peer_key': extraPeerKey,
      },
  };
}

enum EnginePhase { starting, ready, failed }

/// What to do on a metered network: mobile data, or Wi-Fi that Android treats
/// as metered, such as a phone hotspot
enum MeteredPolicy {
  /// Treat it like any other network
  use,

  /// Hold back until the user agrees, in the app or from a notification
  ask,

  /// Stay disconnected until the user connects by hand in the app; that
  /// lasts while the app is on screen, and nothing runs in the background
  manual,

  /// Never connect on it
  never,
}

/// The connection as the user should see it
enum Link { connecting, online, offline, metered, failed }

enum CallPhase {
  /// Ringing on the other side
  outgoing,

  /// Ringing here
  incoming,

  /// Answered; reaching the relay
  connecting,

  /// Sound is flowing
  active,
}

/// A voice call with one contact
class Call {
  Call({
    required this.conv,
    required this.id,
    required this.key,
    required this.phase,
  });

  final Conversation conv;
  final String id;

  /// Made for this call alone, and forgotten with it
  final SharedSecret key;
  CallPhase phase;

  /// When the sound started
  DateTime? answered;

  /// When a frame from the other side was last played
  DateTime? heard;

  /// Nothing heard for a few seconds
  bool weak = false;
  bool muted = false;
  bool speaker = false;

  /// The numbers of the last frame sent and of the last one played
  int sent = 0;
  int received = 0;
}

/// The app's own installation file, as it is on this phone
class AppPackage {
  const AppPackage({
    required this.path,
    required this.size,
    required this.sha256,
    required this.signer,
    required this.single,
  });

  final String path;
  final int size;

  /// SHA-256 of the file, in hex
  final String sha256;

  /// SHA-256 of the certificate the app is signed with, in hex, if known
  final String? signer;

  /// False when the app was installed in several parts: this file alone
  /// does not install on another phone
  final bool single;
}

/// How the profile is kept on the phone
enum ProfileKept {
  /// Sealed with a key in the phone's key store
  encrypted,

  /// Written as it is, because sealing failed and nothing sealed existed
  plain,

  /// Not written: sealing failed, and the sealed file was left as it was
  unsaved,
}

class ChatEngine extends ChangeNotifier {
  /// Record an error that nothing else caught. Only its kind and message are
  /// kept, never a message's text.
  void noteError(String where, Object error) {
    var text = '$error';
    if (text.length > 300) text = '${text.substring(0, 300)}…';
    // No listeners are told: this may run while the screen is being built
    final line = 'unexpected error ($where): $text';
    if (debugLog || kDebugMode) debugPrint('[kast] $line');
    log.add(line);
    if (log.length > 200) log.removeAt(0);
  }

  EnginePhase phase = EnginePhase.starting;
  String status = 'Starting…';
  final List<Conversation> conversations = [];
  final List<String> log = [];

  /// The conversation on screen, whose incoming messages count as read
  Conversation? viewing;

  /// Whether the app is on screen; when it is not, new messages are notified
  bool inForeground = true;

  // The three settings below are about this phone joining Veilid itself,
  // which is heavy. With a personal relay the phone keeps one light
  // connection to it instead, at all times, as an app does with its server:
  // the settings are kept for the day the relay is removed, and not applied.

  /// The setting: stay connected to Veilid while the app is in the
  /// background. Off by default: a connected node moves hundreds of
  /// megabytes per hour.
  bool backgroundChosen = false;

  /// The setting: minutes between brief background checks for messages; 0
  /// for none. Only used when [backgroundChosen] is off.
  int checkChosen = 0;

  /// Whether the connection is kept while the app is in the background
  bool get backgroundReceive => viaRelay || backgroundChosen;

  /// Minutes between background checks, when the connection is not kept
  int get checkMinutes => viaRelay ? 0 : checkChosen;

  /// Completes when [start] has finished, whether or not it connected
  final Completer<void> _startup = Completer<void>();

  /// The setting: the user switched the connection to Veilid off by hand.
  /// Kept across restarts, so the app never joins the network until it is
  /// switched on.
  bool offlineChosen = false;

  /// The user set the personal relay aside for now: the phone joins Veilid
  /// itself, as if no relay were set, and keeps its account on the relay.
  /// Forgotten when the relay is changed or removed.
  bool relayPaused = false;

  /// Whether the app is kept off the network by the user's switch
  bool get offline => offlineChosen && !viaRelay;

  /// Whether the network in use is metered: mobile data, or Wi-Fi that Android
  /// treats as metered, such as a phone hotspot
  bool metered = false;

  /// Whether the user chose to connect on the current metered network anyway.
  /// Forgotten as soon as the network stops being metered.
  bool allowMetered = false;

  MeteredPolicy meteredPolicy = MeteredPolicy.ask;

  /// Whether the user was already asked about the current metered network
  bool _askedMetered = false;

  /// Whether the app is holding back from the network because it is metered.
  /// Never with a personal relay: the one light connection to it costs
  /// little, which is what the rule about metered networks is there to save.
  bool get meteredHold =>
      metered &&
      !viaRelay &&
      switch (meteredPolicy) {
        MeteredPolicy.use => false,
        MeteredPolicy.ask || MeteredPolicy.manual => !allowMetered,
        MeteredPolicy.never => true,
      };

  /// Whether chat bubbles show how each message travelled
  bool showDetails = false;

  /// The setting: whether a web address in a message opens with a tap on
  /// it. When off, addresses are plain text and the message's menu offers
  /// to open each.
  bool tapLinks = true;

  Future<void> setTapLinks(bool value) async {
    tapLinks = value;
    await _saveProfile();
    notifyListeners();
  }

  /// The setting: whether Android's share sheet offers recent contacts
  /// directly. Their names and pictures are then given to the phone's
  /// system, which also lists them under the app's icon.
  bool shareContacts = true;

  /// What another app shared to Kast, until a screen takes it
  SharedIn? shared;

  SharedIn? takeShared() {
    final s = shared;
    shared = null;
    return s;
  }

  /// Whether something can be sent in a conversation at all. Not whether
  /// it is connected right now: a share often starts the app.
  bool canReceiveShare(Conversation c) =>
      c.ready && !(c.group?.closed ?? false) && extraReady(c);

  /// The conversations to offer for something shared, most recent first
  List<Conversation> get shareChoices =>
      conversations.where(canReceiveShare).toList()
        ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));

  Future<void> setShareContacts(bool value) async {
    shareContacts = value;
    await _saveProfile();
    notifyListeners();
  }

  String? _shortcutsPushed;

  /// Tell Android which contacts to offer when something is shared: the
  /// few written to or heard from last, and not the archived ones.
  void _pushShortcuts() {
    final targets = !shareContacts
        ? const <Map<String, String>>[]
        : [
            for (final c in shareChoices.where((c) => !c.archived).take(4))
              {'id': shortcutKey(c.id), 'name': c.name, 'avatar': ?c.picture},
          ];
    final now = jsonEncode(targets);
    if (now == _shortcutsPushed) return;
    _shortcutsPushed = now;
    unawaited(
      _native
          .invokeMethod<void>('shareTargets', targets)
          .catchError((Object _) {}),
    );
  }

  /// The setting: 'light', 'dark', or 'system' to follow the phone. On its
  /// own so that changing it redraws the app, and nothing else does.
  final theme = ValueNotifier<String>('system');

  Future<void> setTheme(String value) async {
    theme.value = value;
    await _saveProfile();
    notifyListeners();
  }

  /// Whether a new message brings an archived conversation back to the main list
  bool unarchiveOnMessage = true;

  /// Our own name and picture, as our contacts are told; the version goes
  /// up with every change so that each contact is sent the latest once
  String myName = '';
  String? myAvatarFile;
  Map<String, dynamic>? myAvatar;
  int profileVersion = 0;

  /// Notifications say only that a message came, not what it says
  bool hideNotificationText = false;

  /// The system may not take screenshots of the app or show it in the list
  /// of recent apps
  bool blockScreenshots = false;

  /// Write what the app does to the system log, with contact names in it
  bool debugLog = false;

  /// Our OpenPGP key for the extra layer, armored, and what unlocks it
  String? pgpKey;
  String? pgpPassphrase;
  PgpInfo? pgpInfo;

  /// The saved profile, encrypted with a key held by the Android Keystore
  late File _sealedFile;

  /// Set when a saved profile exists but cannot be opened: nothing may then
  /// be written over it
  bool _profileLocked = false;

  /// Whether the welcome has been read. False only on a first start.
  bool welcomed = false;

  /// Whether the welcome was left behind since the app started
  bool welcomeDone = false;

  /// Whether what was saved has been read, so that [welcomed] means something
  bool profileLoaded = false;
  bool _sealedNoted = false;
  bool _sealFailed = false;

  /// How the last save of the profile went
  ProfileKept profileKept = ProfileKept.encrypted;

  /// What the user must be told about how the profile is kept, or null
  /// when it is encrypted with the phone's key as promised
  String? get profileWarning => switch (profileKept) {
    ProfileKept.encrypted => null,
    ProfileKept.plain =>
      'Your conversations and keys are stored on this phone without '
          'encryption: the phone\'s key store could not be used. They are '
          'still private to this app, but not protected if the phone\'s '
          'storage is read directly.',
    ProfileKept.unsaved =>
      'The latest changes could not be saved: the phone\'s key store is '
          'not answering. What was saved before is kept; anything newer is '
          'lost if the app stops now.',
  };

  void _kept(ProfileKept how) {
    if (profileKept == how) return;
    profileKept = how;
    _log(switch (how) {
      ProfileKept.encrypted => 'profile stored encrypted again',
      ProfileKept.plain => 'profile stored WITHOUT encryption',
      ProfileKept.unsaved => 'profile NOT saved: it could not be encrypted',
    });
    notifyListeners();
  }

  /// Whether to keep contacts from seeing when we are connected: no route is
  /// published, so they cannot deliver directly, and read confirmations wait
  /// until we send something ourselves
  bool hidePresence = false;

  late Directory _mediaDir;

  /// Whether the personal relay is set, wanted, and not answering
  bool get relayDown =>
      viaRelay &&
      homeRelayProblem != null &&
      !offline &&
      !meteredHold &&
      phase != EnginePhase.ready;

  Link get link => offline
      ? Link.offline
      : meteredHold
      ? Link.metered
      : phase == EnginePhase.ready
      ? Link.online
      : phase == EnginePhase.failed
      ? Link.failed
      : Link.connecting;

  /// Whether the node is detached from the network
  bool _suspended = false;

  bool get _wantDetached =>
      offline ||
      meteredHold ||
      // A call is ended through the network, so it keeps the connection
      (!inForeground && !backgroundReceive && call == null);

  String get _detachedStatus =>
      offline ? 'Offline' : 'Not connecting: metered network';

  /// Whether the connection switch can be used right now
  bool get canSwitchConnection => phase == EnginePhase.ready || _suspended;
  Timer? _routeRetry;

  late File _profileFile;

  /// Where network operations go: Veilid on this phone, or the node of the
  /// personal relay
  late VeilidRoutingContext _rc;
  late VeilidRoutingContext _localRc;
  late VeilidCryptoSystem _cs;

  /// The personal relay, if one is set: its address and the secret of our
  /// account on it. With one, this phone never joins Veilid itself.
  String? homeRelayUrl;
  String? homeRelaySecret;
  bool get viaRelay => hasHomeRelay && !relayPaused;

  /// Whether a personal relay is set, in use or paused
  bool get hasHomeRelay => homeRelayUrl != null && homeRelaySecret != null;

  /// Our relay's host, for showing: a hidden service's name is shortened
  String get homeRelayHost =>
      shortOnion(Uri.tryParse(homeRelayUrl ?? '')?.host ?? '');

  /// Whether our relay's address is one inside a home or office network:
  /// a contact elsewhere cannot reach it, and learns an address of ours
  bool get homeRelayIsLocal => isLocalHost(homeRelayHost);
  RelayNet? _relay;

  /// Which run of the relay's node we last talked to: a new one has
  /// forgotten everything we had open
  String? _relayBoot;
  Timer? _relayRetry;
  int _relayFails = 0;

  /// Why the relay could not be reached last time, for the settings page
  String? homeRelayProblem;

  /// Whether our relay is offered to every contact without being asked
  /// for. Off, it is offered one contact at a time, from their details:
  /// an offer tells the contact the relay's address.
  bool offerRelayToAll = false;

  /// Whether every connection to a relay, ours or a contact's, goes
  /// through Tor, so that no relay sees this phone's network address. A
  /// relay that is a Tor hidden service is reached through Tor either way.
  bool relaysOverTor = false;

  /// Whether a request to this address goes through Tor
  bool _torFor(Uri uri) => relaysOverTor || isOnion(uri.host);

  /// Whether this phone reaches the relay at this address through Tor,
  /// and so without showing it a network address
  bool overTor(String? url) =>
      relaysOverTor || isOnion(Uri.tryParse(url ?? '')?.host ?? '');

  /// Whether our relay is a Tor hidden service: it has no certificate and
  /// needs none, and it never learns who connects
  bool get homeRelayIsOnion => isOnion(homeRelayHost);

  /// Whether this phone reaches our relay through Tor
  bool get homeRelayOverTor => relaysOverTor || homeRelayIsOnion;

  /// Whether anything set up needs Tor
  bool get _torWanted =>
      relaysOverTor ||
      (hasHomeRelay && homeRelayIsOnion) ||
      conversations.any((c) => c.relayUrl != null && isOnion(c.relayHost));
  RouteBlob? _ownRoute;
  Timer? _pollTimer;
  StreamSubscription<VeilidUpdate>? _updates;

  /// Chain that runs network work one step at a time, in order
  Future<void> _queue = Future.value();

  Future<void> _serial(String what, Future<void> Function() f) {
    final next = _queue.then((_) async {
      try {
        await f();
      } on Object catch (e) {
        _log('$what failed: $e');
      }
    });
    _queue = next;
    return next;
  }

  void _log(String line) {
    // Lines name contacts, so they reach the system log only when asked for
    if (debugLog || kDebugMode) {
      debugPrint('[kast] $line');
    }
    log.add(line);
    if (log.length > 200) {
      log.removeAt(0);
    }
    notifyListeners();
  }

  void _setStatus(EnginePhase p, String s) {
    phase = p;
    status = s;
    _log(s);
  }

  Future<T> _retry<T>(
    String what,
    Future<T> Function() f, {
    int attempts = 60,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await f();
      } on VeilidAPIExceptionTryAgain {
        if (attempt >= attempts) rethrow;
      } on VeilidAPIExceptionTimeout {
        if (attempt >= attempts) rethrow;
      }
      if (attempt == 0) {
        _log('$what: network not ready, retrying');
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  // ---------------------------------------------------------------- profile

  Future<void> _loadProfile() async {
    final dir = await getApplicationSupportDirectory();
    _profileFile = File('${dir.path}/kast_profile_v3.json');
    _sealedFile = File('${dir.path}/kast_profile_v4.bin');
    _mediaDir = Directory('${dir.path}/media');
    unawaited(_loadUsage(dir));
    final String text;
    if (_sealedFile.existsSync()) {
      try {
        final opened = await _native.invokeMethod<Uint8List>('openProfile', {
          'data': await _sealedFile.readAsBytes(),
        });
        text = utf8.decode(opened!);
      } on Object catch (e) {
        // Never start afresh over conversations that exist but cannot be
        // opened: the next save would destroy them
        _profileLocked = true;
        throw StateError('The saved conversations could not be unlocked: $e');
      }
    } else if (_profileFile.existsSync()) {
      // From before profiles were encrypted, or from a phone whose key
      // store failed; the next save converts it if it can
      text = await _profileFile.readAsString();
      profileKept = ProfileKept.plain;
    } else {
      return;
    }
    _applyProfile(jsonDecode(text) as Map<String, dynamic>);
    await _checkKept();
  }

  /// Take settings, contacts and conversations from a saved profile.
  void _applyProfile(Map<String, dynamic> j) {
    // A profile from before the welcome existed belongs to someone who
    // already knows the app
    welcomed = (j['welcomed'] as bool?) ?? true;
    myName = (j['my_name'] as String?) ?? '';
    myAvatarFile = j['my_avatar_file'] as String?;
    myAvatar = j['my_avatar'] as Map<String, dynamic>?;
    profileVersion = (j['profile_version'] as int?) ?? 0;
    hideNotificationText = (j['hide_notification_text'] as bool?) ?? false;
    blockScreenshots = (j['block_screenshots'] as bool?) ?? false;
    debugLog = (j['debug_log'] as bool?) ?? false;
    pgpKey = j['pgp_key'] as String?;
    pgpPassphrase = j['pgp_passphrase'] as String?;
    backgroundChosen = (j['background_receive'] as bool?) ?? false;
    offlineChosen = (j['offline'] as bool?) ?? false;
    checkChosen = (j['check_minutes'] as int?) ?? 0;
    meteredPolicy =
        MeteredPolicy.values.asNameMap()[j['metered_policy']] ??
        MeteredPolicy.ask;
    allowMetered =
        meteredPolicy != MeteredPolicy.manual &&
        ((j['metered_allowed'] as bool?) ?? false);
    _askedMetered = (j['metered_asked'] as bool?) ?? false;
    showDetails = (j['show_details'] as bool?) ?? false;
    shareContacts = (j['share_contacts'] as bool?) ?? true;
    tapLinks = (j['tap_links'] as bool?) ?? true;
    theme.value = switch (j['theme']) {
      'light' => 'light',
      'dark' => 'dark',
      _ => 'system',
    };
    hidePresence = (j['hide_presence'] as bool?) ?? false;
    if (j['home_relay'] case final Map<String, dynamic> home) {
      homeRelayUrl = home['url'] as String?;
      homeRelaySecret = home['secret'] as String?;
      offerRelayToAll = (home['offer_all'] as bool?) ?? false;
      relayPaused = (home['paused'] as bool?) ?? false;
    } else {
      homeRelayUrl = null;
      homeRelaySecret = null;
      offerRelayToAll = false;
      relayPaused = false;
    }
    relaysOverTor = (j['relays_over_tor'] as bool?) ?? false;
    unarchiveOnMessage = (j['unarchive_on_message'] as bool?) ?? true;

    conversations
      ..clear()
      ..addAll(
        ((j['contacts'] as List?) ?? []).map(
          (c) => Conversation.fromJson(c as Map<String, dynamic>),
        ),
      );
    if (((j['fmt'] as int?) ?? 1) < _profileFormat) {
      // Saved by a version that told invitations by their words
      for (final c in conversations) {
        c.noteInvitations();
      }
    }
    if (((j['fmt'] as int?) ?? 1) < 3) {
      for (final c in conversations) {
        if (c.isGroup) continue;
        c
          ..outdated = true
          ..invite = null;
      }
    }
    if (((j['fmt'] as int?) ?? 1) < 5) {
      for (final c in conversations) {
        if (c.isGroup) c.outdated = true;
      }
    }
  }

  /// What a saved profile says of itself, so that what an earlier version
  /// kept differently is converted once: 2 since invitations to groups
  /// are marked as such, 3 since conversations have sessions
  /// and 5 since every member of a group makes their own keys
  static const _profileFormat = 5;

  Future<void> _saveQueue = Future.value();

  /// Save the profile. Saves run one after another, because two at once
  /// would fight over the temporary file; a failed save is logged, not thrown.
  Future<void> _saveProfile() {
    _saveQueue = _saveQueue.then((_) => _writeProfile()).catchError((Object e) {
      _log('could not save the profile: $e');
    });
    return _saveQueue;
  }

  Future<void> _writeProfile() async {
    if (_profileLocked) {
      return;
    }
    _pushShortcuts();
    final bytes = utf8.encode(jsonEncode(_profileJson()));
    Uint8List? sealed;
    try {
      sealed = await _native.invokeMethod<Uint8List>('sealProfile', {
        'data': bytes,
      });
    } on Object catch (e) {
      // To the system log only when that is asked for, like every line
      if (!_sealFailed) {
        _sealFailed = true;
        _log('profile not encrypted: $e');
      }
    }
    await _storeProfile(bytes, sealed);
  }

  /// Everything that is saved: settings, contacts, keys and conversations
  Map<String, dynamic> _profileJson() => {
    'welcomed': welcomed,
    'my_name': myName,
    'my_avatar_file': myAvatarFile,
    'my_avatar': myAvatar,
    'profile_version': profileVersion,
    'hide_notification_text': hideNotificationText,
    'block_screenshots': blockScreenshots,
    'debug_log': debugLog,
    'pgp_key': pgpKey,
    'pgp_passphrase': pgpPassphrase,
    'background_receive': backgroundChosen,
    'offline': offlineChosen,
    'check_minutes': checkChosen,
    'metered_policy': meteredPolicy.name,
    'metered_allowed': allowMetered,
    'metered_asked': _askedMetered,
    'show_details': showDetails,
    'share_contacts': shareContacts,
    'tap_links': tapLinks,
    'theme': theme.value,
    'hide_presence': hidePresence,
    'unarchive_on_message': unarchiveOnMessage,
    if (relaysOverTor) 'relays_over_tor': true,
    if (hasHomeRelay)
      'home_relay': {
        'url': homeRelayUrl,
        'secret': homeRelaySecret,
        if (offerRelayToAll) 'offer_all': true,
        if (relayPaused) 'paused': true,
      },

    'contacts': conversations.map((c) => c.toJson()).toList(),
    'fmt': _profileFormat,
  };

  Future<void> _storeProfile(List<int> bytes, Uint8List? sealed) async {
    if (sealed == null) {
      if (_sealedFile.existsSync()) {
        // An unencrypted copy beside the encrypted one would be ignored at
        // the next start: better to keep the last good state
        _kept(ProfileKept.unsaved);
        return;
      }
      final tmp = File('${_profileFile.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(_profileFile.path);
      // Usable, and said plainly in Settings
      _kept(ProfileKept.plain);
      return;
    }
    final tmp = File('${_sealedFile.path}.tmp');
    await tmp.writeAsBytes(sealed, flush: true);
    await tmp.rename(_sealedFile.path);
    _sealFailed = false;
    _kept(ProfileKept.encrypted);
    if (!_sealedNoted) {
      _sealedNoted = true;
      _log('profile stored encrypted (${sealed.length} bytes)');
    }
    if (_profileFile.existsSync()) {
      // The unencrypted profile goes only once the new one is known to open
      try {
        final back = await _native.invokeMethod<Uint8List>('openProfile', {
          'data': sealed,
        });
        if (back != null && listEquals(back, bytes)) {
          await _profileFile.delete();
        }
      } on Object catch (_) {}
    }
  }

  // ---------------------------------------------------------------- startup

  Future<void> start() async {
    try {
      // First, so that calls from the Android side are not lost
      _native.setMethodCallHandler((call) async {
        switch (call.method) {
          case 'metered':
            _onMetered(call.arguments as bool);
          case 'backgroundCheck':
            return backgroundCheck();
          case 'meteredAnswer':
            // "Use this network" was tapped on the notification
            await setAllowMetered(true);
          case 'callAudio':
            _callOut(call.arguments as Uint8List);
          case 'shared':
            // The latest wins: an earlier one nobody took is dropped
            shared?.discard();
            shared = SharedIn.fromNative(call.arguments as Map);
            notifyListeners();
        }
        return null;
      });
      await _loadProfile();
      profileLoaded = true;
      _pushShortcuts();
      if (blockScreenshots) {
        try {
          await _native.invokeMethod<void>('setSecure', {'on': true});
        } on Object catch (_) {}
      }
      // The screen waits for this to draw anything
      notifyListeners();
      if (pgpKey case final key?) {
        final pass = pgpPassphrase ?? '';
        try {
          pgpInfo = await compute(pgpPrivateInfo, (key, pass));
        } on Object catch (e) {
          _log('OpenPGP key not usable: $e');
        }
      }
      try {
        await _native.invokeMethod<void>('ready');
        if (_torWanted) _warmTor();
        // False when Android started the app for a background check
        inForeground = (await _native.invokeMethod<bool>('isVisible')) ?? true;
      } on Object catch (e) {
        _log('could not reach the Android side: $e');
      }
      notifyListeners();

      Veilid.instance.initializeVeilidCore(
        const VeilidFFIConfig(
          logging: VeilidFFIConfigLogging(
            terminal: VeilidFFIConfigLoggingTerminal(
              enabled: false,
              level: VeilidConfigLogLevel.debug,
            ),
            api: VeilidFFIConfigLoggingApi(
              enabled: true,
              level: VeilidConfigLogLevel.warn,
            ),
          ),
        ).toJson(),
      );

      final defaults = await getDefaultVeilidConfig(
        isWeb: false,
        programName: 'kast',
      );
      // A phone should use the network, not carry it: do not offer to relay,
      // route or store data for other nodes. Left on, these moved hundreds of
      // megabytes per hour. APPM stays on; it is how direct messages arrive.
      final config = defaults.copyWith(
        capabilities: const VeilidConfigCapabilities(
          disable: ['ROUT', 'TUNL', 'SGNL', 'RLAY', 'DIAL', 'DHTV', 'BOOT'],
        ),
      );
      final started = Stopwatch()..start();
      final stream = await Veilid.instance.startupVeilidCore(config);
      _updates = stream.listen(_onUpdate);
      _localRc = await Veilid.instance.routingContext();
      _cs = await Veilid.instance.getCryptoSystem(cryptoKindVLD0);
      _useNet();
      await _refreshMetered();
      if (viaRelay) {
        // Also ends any schedule of checks left from before the relay
        await _applyBackground();
      } else if (backgroundReceive && !offline) {
        await _setService(running: true);
      }
      if (_wantDetached) {
        // Conversations are opened once the node connects
        _suspended = true;
        _setStatus(
          EnginePhase.starting,
          offline || meteredHold
              ? _detachedStatus
              : 'Disconnected in background',
        );
        return;
      }
      _setStatus(
        EnginePhase.starting,
        viaRelay
            ? 'Connecting to your relay…'
            : 'Attaching to the Veilid network…',
      );
      if (viaRelay) {
        // A relay that is down must not keep the app from starting: go on
        // without the network and keep trying
        _suspended = true;
        await _relayResume();
        return;
      }
      final how = await _attach();
      _log(
        'attached in ${(started.elapsedMilliseconds / 1000).toStringAsFixed(1)}s '
        '($how)',
      );
      unawaited(_logNodeInfo());

      _setStatus(EnginePhase.starting, 'Opening conversations…');
      await _newRoute();
      for (final c in conversations) {
        await _open(c);
      }
      _startPolling();
      _setStatus(EnginePhase.ready, 'Ready');
      // In case the network became metered or the app left the screen meanwhile
      unawaited(_serial('disconnect', _suspend));
    } on Object catch (e) {
      _setStatus(EnginePhase.failed, 'Startup failed: $e');
    } finally {
      _startup.complete();
    }
  }

  // ------------------------------------------------- one network or the other

  /// Point network operations at the relay if one is set, or at Veilid here
  void _useNet() {
    final url = homeRelayUrl;
    final secret = homeRelaySecret;
    if (url == null || secret == null || relayPaused) {
      _relay = null;
      _rc = _localRc;
      return;
    }
    final net = RelayNet(
      url: url,
      secret: secret,
      onUpdate: _onUpdate,
      onAttached: (attached) => _log(
        attached
            ? 'the relay is back on the network'
            : 'the relay lost the network',
      ),
      onLost: _relayLost,
      tor: _torFor(Uri.parse(url)),
    );
    _relay = net;
    _rc = net;
  }

  /// How often the relay writes to an idle connection, in seconds: often
  /// while someone is looking, rarely in the background, where each write
  /// wakes the phone's radio
  int get _relayBeat => inForeground ? 30 : 240;

  /// Join the network: Veilid itself, or the connection to the relay.
  /// Returns a word on how it went, for the log.
  Future<String> _attach({
    Duration timeout = const Duration(seconds: 180),
  }) async {
    if (_relay != null) {
      throw StateError('with a relay, _relayConnect joins the network');
    }
    await Veilid.instance.attach();
    final state = await Veilid.instance.waitForAttachmentCondition(
      condition: const VeilidStateAttachmentCondition(
        optMinState: AttachmentState.attachedWeak,
        optPublicInternetReady: true,
      ),
      timeout: timeout,
    );
    return state.state.name;
  }

  /// Leave the network. A relay keeps everything open for our return.
  Future<void> _detach() async {
    final relay = _relay;
    if (relay != null) {
      await relay.disconnect();
    } else {
      await Veilid.instance.detach();
    }
  }

  Future<RouteBlob> _netNewRoute() =>
      _relay?.newPrivateRoute() ?? Veilid.instance.newPrivateRoute();

  Future<void> _netReleaseRoute(RouteId route) =>
      _relay?.releasePrivateRoute(route) ??
      Veilid.instance.releasePrivateRoute(route);

  Future<RouteId> _netImportRoute(Uint8List blob) =>
      _relay?.importRemotePrivateRoute(blob) ??
      Veilid.instance.importRemotePrivateRoute(blob);

  /// Write a value. Veilid hands back a value when the network already
  /// holds a newer one than this node knew of, which happens after the
  /// writing moved between this phone and a relay: the node has then caught
  /// up, and the write is made again on top.
  Future<void> _setValue(RecordKey key, int subkey, Uint8List data) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      final newer = await _rc.setDHTValue(key, subkey, data);
      if (newer == null || listEquals(newer.data, data)) return;
    }
    throw StateError('the network keeps a newer value at subkey $subkey');
  }

  /// Watches are best-effort, so poll as a fallback. A relay does that
  /// itself, on its own connection, and only says what changed.
  void _startPolling() {
    _pollTimer?.cancel();
    if (_relay == null) {
      _pollTimer = Timer.periodic(_pollInterval, (_) => _syncAll());
    }
  }

  /// Connect to the relay and bring every conversation up to date: all of
  /// them if the relay's node has forgotten us, or else only what it says
  /// changed while we were away.
  Future<void> _relayConnect() async {
    final relay = _relay!;
    final sw = Stopwatch()..start();
    final hello = await relay.connect(beat: _relayBeat);
    if (!hello.attached) {
      // Its node is still joining the network; operations would only fail
      for (var i = 0; i < 90 && !await relay.attached(); i++) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
    final known = hello.boot == _relayBoot && hello.records > 0;
    _relayBoot = hello.boot;
    _log(
      'relay connected in ${sw.elapsedMilliseconds} ms '
      '(${known ? '${hello.dirty.length} changed while away' : 'starting afresh'})',
    );
    if (!known) {
      // Nothing of ours is open there: start over
      _ownRoute = null;
      _opened.clear();
      for (final c in conversations) {
        c
          ..open = false
          ..peerRoute = null
          ..peerRouteB64 = null;
      }
      await _newRoute();
      for (final c in List.of(conversations)) {
        await _open(c);
      }
      return;
    }
    final own = _ownRoute;
    final routeGone =
        own == null || !hello.routes.contains(own.routeId.toString());
    if (routeGone) {
      _ownRoute = null;
      await _newRoute();
    }
    for (final c in List.of(conversations)) {
      if (!c.open) {
        await _open(c);
        continue;
      }
      try {
        final peer = c.peerRoute?.toString();
        final peerGone = peer != null && hello.deadRemotes.contains(peer);
        if (peerGone) {
          c
            ..peerRoute = null
            ..peerRouteB64 = null;
        }
        if (routeGone) await _writeHeader(c);
        final keys = c.isGroup
            ? c.group!.members.keys
            : [c.key.toString(), if (c.own) ?c.peerRecord];
        final changed = hello.dirty.any(
          (d) => keys.any((k) => sameRecord(k, d)),
        );
        if (changed || peerGone || c.isGroup && hello.dirty.isNotEmpty) {
          await _sync(c);
        }
      } on Object catch (e) {
        _log('${c.name}: could not refresh: $e');
      }
    }
  }

  /// Ask over the contact's route whether their phone is there. A phone
  /// answers itself; a relay answers "held" for one that is away. Nothing
  /// is asked of a contact who publishes no route.
  void probePresence(Conversation c) {
    final route = c.peerRoute;
    if (route == null || c.isGroup || link != Link.online) return;
    unawaited(
      _rc
          .appCall(
            TargetRouteId(routeId: route),
            utf8.encode(jsonEncode({'c': c.id, 'ping': 1})),
          )
          .then((answer) {
            final held = utf8.decode(answer, allowMalformed: true) == 'held';
            if (c.peerHeld != held) {
              c.peerHeld = held;
              notifyListeners();
            }
          }, onError: (Object _) {}),
    );
  }

  /// Open the listening connection again with the heartbeat that suits
  /// where the app is now: on screen or in the background.
  Future<void> _relayRebeat() async {
    final relay = _relay;
    if (relay == null || _suspended || !relay.connected) return;
    if (relay.beat == _relayBeat) return;
    try {
      await _relayConnect();
    } on Object catch (e) {
      _log('relay: could not reconnect: $e');
      _suspended = true;
      await _relayResume();
    }
  }

  /// The connection to the relay died. Try again, less and less often.
  void _relayLost() {
    if (_suspended || _relay == null) return;
    _log('connection to the relay lost');
    _suspended = true;
    _setStatus(EnginePhase.starting, 'Reconnecting to your relay…');
    _serial('reconnect', _relayResume);
  }

  /// Whether the notification about a relay that stopped answering is up
  bool _relayDownTold = false;
  static const _relayDownNotice = 0x3fffff01;

  /// Like [_resume] for a relay, and it keeps trying if the relay is not
  /// there
  Future<void> _relayResume() async {
    _relayRetry?.cancel();
    if (!_suspended || _wantDetached || _relay == null) {
      return;
    }
    try {
      await _relayConnect();
      _suspended = false;
      _relayFails = 0;
      homeRelayProblem = null;
      if (_relayDownTold) {
        _relayDownTold = false;
        unawaited(
          _native
              .invokeMethod<void>('cancel', {'id': _relayDownNotice})
              .catchError((Object _) {}),
        );
      }
      _setStatus(EnginePhase.ready, 'Ready');
      _offerHomeRelay();
      // In case the app left the screen meanwhile
      unawaited(_serial('disconnect', _suspend));
    } on Object catch (e) {
      await _relay?.disconnect();
      _relayFails++;
      homeRelayProblem = '$e';
      // Never gives up, but less and less often: every minute at most while
      // someone is looking, every five in the background
      final wait = min(5 * (1 << min(_relayFails, 6)), inForeground ? 60 : 300);
      _log('relay not reached ($e); trying again in $wait s');
      _setStatus(EnginePhase.starting, 'Your relay is not answering…');
      if (!inForeground && _relayFails >= 3 && !_relayDownTold) {
        // Otherwise nothing would say that messages have stopped arriving
        _relayDownTold = true;
        unawaited(
          _native
              .invokeMethod<void>('notify', {
                'id': _relayDownNotice,
                'title': 'Your relay is not answering',
                'body':
                    'Nothing is sent or received until it does. Kast keeps '
                    'trying; you can pause the relay in Settings to connect '
                    'without it.',
              })
              .catchError((Object _) {}),
        );
      }
      _relayRetry = Timer(
        Duration(seconds: wait),
        () => _serial('reconnect', _relayResume),
      );
    }
  }

  /// Record how this node is connected and how much it has transferred, every
  /// few minutes, for diagnostics (visible with `adb logcat | grep nodeinfo`).
  Future<void> _logNodeInfo() async {
    for (var round = 0; ; round++) {
      await Future<void>.delayed(Duration(seconds: round == 0 ? 20 : 300));
      // Addresses and peers: for the system log only when it is asked for
      if (!(debugLog || kDebugMode)) continue;
      try {
        final info = await Veilid.instance.debug('nodeinfo');
        debugPrint('[nodeinfo] ===== round $round');
        for (final line in info.split('\n')) {
          debugPrint('[nodeinfo] $line');
        }
      } on Object catch (e) {
        _log('nodeinfo unavailable: $e');
        return;
      }
    }
  }

  // ----------------------------------------------------------------- crypto

  RatchetCrypto get _ratchet => VeilidRatchet(_cs);

  /// Encrypt message [seq] with the next key of the conversation, and sign
  /// it. Only inside [Conversation.withKeys], and the profile has to be
  /// saved before what this returns leaves the phone.
  Future<Envelope> _seal(Conversation c, int seq, Uint8List plain) async {
    final own = KeyPair.fromString(c.identity);
    final (next, message) = await c.session!.seal(
      _ratchet,
      conversation: c.id,
      side: c.side,
      seq: seq,
      plain: plain,
    );
    final sig = await _cs.sign(
      own.key,
      own.secret,
      message.signedText(c.id, c.side),
    );
    c.session = next;
    return Envelope(message, sig.value.toBytes());
  }

  /// Check the contact's signature, and decrypt. The key is gone afterwards.
  Future<WireMessage> _unseal(Conversation c, Envelope env) async {
    final message = env.message;
    final ok = await _cs.verify(
      PublicKey.fromString(c.peerIdentity!),
      message.signedText(c.id, c.peerSide),
      Signature(
        kind: cryptoKindVLD0,
        value: BareSignature.fromBytes(env.signature),
      ),
    );
    if (!ok) {
      throw const FormatException('signature does not match the contact');
    }
    final plain = await c.withKeys(() async {
      Object? problem;
      for (final session in [?c.session, ...c.pastSessions]) {
        if (session.epoch != message.epoch) continue;
        try {
          final (next, plain) = await session.open(
            _ratchet,
            conversation: c.id,
            side: c.peerSide,
            message: message,
          );
          if (identical(session, c.session)) {
            c.session = next;
          } else {
            c.pastSessions[c.pastSessions.indexOf(session)] = next;
          }
          return plain;
        } on Object catch (e) {
          problem = e;
        }
      }
      throw problem ?? const RatchetError('its session is not known here');
    });
    final read = WireMessage.parse(decodeObject(plain), now: _nowMs());
    if (read.seq != message.seq) {
      throw const FormatException('it has another number inside');
    }
    return read;
  }

  /// See that there are one-time keys to publish in our header
  Future<void> _ensureOffer(Conversation c) async {
    if (c.offer != null) return;
    c.offer = await OwnOffer.make(_ratchet);
    // Never published without its secret half being safe
    await _saveProfile();
  }

  /// Start a session with the keys the contact offers
  Future<void> _startSession(
    Conversation c,
    KeyOffer offer, {
    int after = 0,
  }) async {
    final epoch = [
      _nowMs(),
      (c.session?.epoch ?? 0) + 1,
      after + 1,
    ].reduce(max);
    final (session, answer) = await Session.start(
      _ratchet,
      conversation: c.id,
      epoch: epoch,
      identity: c.identity,
      identityPublic: KeyPair.fromString(c.identity).key.toString(),
      peerIdentity: c.peerIdentity!,
      offer: offer,
    );
    c
      ..turnTo(session)
      ..answer = answer;
  }

  /// Agree with the contact on the keys to use, by what their header says:
  /// follow them into a session they started with the keys we offered, or
  /// start one with theirs if we have none, or none they can follow into.
  Future<void> _agreeKeys(Conversation c, PeerHeader header) async {
    final had = c.session;
    await c.withKeys(() async {
      if (c.answer case final ours? when header.epoch >= ours.epoch) {
        c.answer = null;
        await _saveProfile();
      }
      final now = c.session?.epoch ?? 0;
      final theirs = header.answer;
      final offer = c.offer;
      final ours = c.answer;
      if (theirs != null &&
          offer != null &&
          theirs.offer == offer.offer.public &&
          // Both may start one at the same time: the later one stands, and
          // of two at the same moment the inviter's
          (theirs.epoch > now ||
              theirs.epoch == now && ours != null && c.side == 1)) {
        c
          ..turnTo(
            await Session.follow(
              _ratchet,
              conversation: c.id,
              identity: c.identity,
              identityPublic: KeyPair.fromString(c.identity).key.toString(),
              peerIdentity: c.peerIdentity!,
              offer: offer,
              answer: theirs,
            ),
          )
          ..answer = null
          // Used once, and gone: whoever takes the phone later cannot work
          // out the session's first keys
          ..offer = await OwnOffer.make(_ratchet);
      } else if (header.offer case final offered?
          when c.session == null ||
              ours != null &&
                  ours.offer != offered.public &&
                  header.epoch < ours.epoch) {
        await _startSession(
          c,
          offered,
          after: max(header.epoch, theirs?.epoch ?? 0),
        );
      } else {
        return;
      }
      await _sealAgain(c);
      await _saveProfile();
    });
    if (identical(had, c.session)) return;
    _log('${c.name}: new keys agreed on');
    await _storeAgain(c);
    await _writeHeader(c);
    notifyListeners();
    if (had == null) {
      _offerHomeRelay();
      unawaited(_shareProfile(c));
    }
  }

  /// Encrypt for a new session the messages the contact has not confirmed:
  /// they may have lost the keys to read them as they are stored. Only what
  /// the history shows can be made again, not a deletion or a reaction.
  Future<void> _sealAgain(Conversation c) async {
    c.again.clear();
    final waiting = [
      for (final m in c.messages)
        if (m.mine &&
            !m.event &&
            m.invite == null &&
            m.seq > c.ackedFloor &&
            !c.unsealed.contains(m.seq))
          m,
    ]..sort((a, b) => a.seq.compareTo(b.seq));
    for (final m in waiting) {
      if (m.extra != null && m.extra != c.extraKind) continue;
      final answered = m.reply == null ? null : c.find(m.reply!);
      final re = answered == null ? null : c.wireRef(answered);
      try {
        final head = {'seq': m.seq, 'ts': m.ts};
        final body = m.extra == null
            ? {...head, 'text': m.text, 'm': ?m.media, 're': ?re}
            : {
                ...head,
                'text': '',
                'x': await _sealExtra(c, m.seq, m.text, m.media, reply: re),
              };
        final env = await _seal(c, m.seq, utf8.encode(jsonEncode(body)));
        c.again[m.seq] = jsonEncode(env.toJson());
      } on Object catch (e) {
        _log('${c.name}: #${m.seq} could not be encrypted again: $e');
      }
    }
  }

  /// Store what [_sealAgain] made in the places the messages had. One that
  /// was never stored is left to whoever is about to.
  Future<void> _storeAgain(Conversation c) async {
    if (c.again.isEmpty) return;
    for (final seq in c.again.keys.toList()) {
      if (c.unstored.contains(seq)) continue;
      final page = (seq - 1) ~/ c.ring;
      final main = c.mainPage;
      final given =
          main != null && page < main && (c.pages[page]?.owner ?? '').isEmpty;
      if (!given) {
        final (key, subkey) = await _place(c, seq, c.ackedFloor);
        final bytes = utf8.encode(c.again[seq]!);
        await _retry('store message', () => _setValue(key, subkey, bytes));
      }
      c.again.remove(seq);
    }
    await _saveProfile();
  }

  Future<void> _updateSafetyCode(Conversation c) async {
    final peer = c.peerIdentity;
    if (peer == null) return;
    final own = KeyPair.fromString(c.identity).key.toString();
    final pair = own.compareTo(peer) < 0 ? '$own|$peer' : '$peer|$own';
    final digest = await _cs.generateHash(utf8.encode(pair));
    final hex = digest.value
        .toBytes()
        // 128 bits: too many for anyone to search for a look-alike pair of keys
        .sublist(0, 16)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    c.safetyCode = [for (var i = 0; i < 32; i += 4) hex.substring(i, i + 4)]
        .join(' ');
  }

  // ------------------------------------------------------------- lifecycle

  Future<void> _setService({required bool running}) async {
    try {
      await _native.invokeMethod<void>(
        running ? 'startService' : 'stopService',
      );
    } on Object catch (e) {
      _log('background service change failed: $e');
    }
  }

  /// Choose how messages arrive while the app is closed: stay connected
  /// ([always]), connect briefly every [minutes], or neither.
  Future<void> setBackgroundMode({
    required bool always,
    int minutes = 0,
  }) async {
    backgroundChosen = always;
    checkChosen = always ? 0 : minutes;
    await _saveProfile();
    await _applyBackground();
    if (viaRelay) {
      notifyListeners();
      return;
    }
    _log(
      always
          ? 'background: stay connected'
          : checkMinutes > 0
          ? 'background: check every $checkMinutes minutes'
          : 'background: off',
    );
    notifyListeners();
  }

  /// Make Android's side match how the app receives while closed: the
  /// service that keeps the connection, and the schedule of brief checks.
  Future<void> _applyBackground() async {
    await _setService(running: backgroundReceive && !offline);
    try {
      await _native.invokeMethod<void>('scheduleChecks', {
        'minutes': checkMinutes,
      });
    } on Object catch (e) {
      _log('could not schedule background checks: $e');
    }
  }

  /// Called by Android on a schedule while the app is closed: connect, fetch
  /// waiting messages (which notifies), and disconnect again.
  Future<String> backgroundCheck() async {
    _log('background check: requested');
    await _startup.future;
    var outcome = 'failed';
    await _serial('background check', () async {
      outcome = await _check();
    });
    _log('background check: $outcome');
    return outcome;
  }

  Future<String> _check() async {
    if (phase == EnginePhase.failed) return 'skipped: not started';
    if (inForeground) return 'skipped: app on screen';
    if (offline) return 'skipped: offline';
    await _refreshMetered();
    if (meteredHold) return 'skipped: metered network';
    if (backgroundReceive || !_suspended) return 'skipped: already connected';
    final sw = Stopwatch()..start();
    final before = conversations.fold(0, (n, c) => n + c.unread);
    final relay = _relay;
    if (relay != null) {
      // The relay says what changed since last time: a short visit
      try {
        await _relayConnect();
      } on Object catch (e) {
        return 'failed: relay not reached ($e)';
      } finally {
        await relay.disconnect();
      }
      final fresh = conversations.fold(0, (n, c) => n + c.unread) - before;
      return '$fresh new in ${sw.elapsedMilliseconds} ms, through the relay';
    }
    await Veilid.instance.attach();
    RouteBlob? probe;
    try {
      final state = await Veilid.instance.waitForAttachmentCondition(
        condition: const VeilidStateAttachmentCondition(
          optMinState: AttachmentState.attachedWeak,
          optPublicInternetReady: true,
        ),
        timeout: const Duration(seconds: 60),
      );
      _log(
        'background check: attached in ${sw.elapsedMilliseconds} ms (${state.state.name})',
      );
      // Veilid can report attached before it can reach anyone, and reads then
      // quietly return old local data. Building a route only succeeds once
      // the network really answers, so use that as the go-ahead.
      for (var attempt = 0; attempt < 30 && probe == null; attempt++) {
        try {
          probe = await Veilid.instance.newPrivateRoute();
        } on Object catch (_) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
      _log(
        probe == null
            ? 'background check: network not answering; reading anyway'
            : 'background check: network answering at ${sw.elapsedMilliseconds} ms',
      );
      // Read only: no route and no header are published, so contacts keep
      // using the DHT and the check stays short
      for (final c in List.of(conversations)) {
        try {
          if (!c.open) {
            await _openRecords(c);
            c.open = true;
            await _updateSafetyCode(c);
          }
          await _sync(c);
        } on Object catch (e) {
          _log('${c.name}: check failed: $e');
        }
      }
    } finally {
      if (probe != null) {
        try {
          await Veilid.instance.releasePrivateRoute(probe.routeId);
        } on Object catch (_) {}
      }
      await Veilid.instance.detach();
    }
    final fresh = conversations.fold(0, (n, c) => n + c.unread) - before;
    return '$fresh new in ${sw.elapsedMilliseconds} ms';
  }

  Future<void> setUnarchiveOnMessage(bool value) async {
    unarchiveOnMessage = value;
    await _saveProfile();
    notifyListeners();
  }

  Future<void> setHidePresence(bool value) async {
    hidePresence = value;
    await _saveProfile();
    _log(value ? 'presence hidden' : 'presence shown');
    notifyListeners();
    await _serial('update presence', () async {
      if (_suspended) {
        return;
      }
      for (final c in conversations) {
        if (c.open && !c.isGroup) {
          await _writeHeader(c);
        }
      }
    });
  }

  Future<void> setHideNotificationText(bool value) async {
    hideNotificationText = value;
    await _saveProfile();
    notifyListeners();
  }

  Future<void> setBlockScreenshots(bool value) async {
    blockScreenshots = value;
    await _saveProfile();
    try {
      await _native.invokeMethod<void>('setSecure', {'on': value});
    } on Object catch (_) {}
    notifyListeners();
  }

  Future<void> setDebugLog(bool value) async {
    debugLog = value;
    await _saveProfile();
    notifyListeners();
  }

  /// What a notification may say about a message
  String _notice(String text) => hideNotificationText ? 'New message' : text;

  /// The title of a notification about [c]. A contact's is the name the
  /// user gave them; a group's name is what its creator chose, so with
  /// the text hidden it is not shown either.
  String _noticeTitle(Conversation c) =>
      hideNotificationText && c.isGroup ? 'Group' : c.name;

  /// For tests
  @visibleForTesting
  String noticeTitle(Conversation c) => _noticeTitle(c);

  // ------------------------------------------------------- extra encryption
  /// Whether messages can be sent under the conversation's extra layer; true
  /// when it has none
  bool extraReady(Conversation c) => switch (c.extraKind) {
    null => true,
    'psk' => c.extraSecret != null,
    'mlkem' => c.kemSeed != null && c.extraPeerKey != null,
    'pgp' => c.extraPeerKey != null && pgpKey != null,
    _ => false,
  };

  /// Our ML-KEM public key for a conversation, made on first use
  Future<Uint8List> kemOwnPublic(Conversation c) async {
    if (c.kemSeed == null) {
      c.kemSeed = base64.encode(await _cs.randomBytes(64));
      await _saveProfile();
    }
    return kemPublic(base64.decode(c.kemSeed!));
  }

  /// Use our own ML-KEM key pair, given as its 64-byte seed in base64.
  /// Returns what is wrong with it, or null.
  Future<String?> setKemSeed(Conversation c, String seed) async {
    try {
      final raw = base64.decode(seed.trim());
      if (raw.length != 64) {
        return 'A seed is 64 bytes in base64';
      }
      kemPublic(raw);
      c.kemSeed = base64.encode(raw);
    } on Object {
      return 'That is not a valid seed';
    }
    await _saveProfile();
    notifyListeners();
    return null;
  }

  /// Set or clear a conversation's extra layer. Returns what is wrong, or
  /// null.
  Future<String?> setExtra(
    Conversation c,
    String? kind, {
    String? secret,
    String? peerKey,
  }) async {
    switch (kind) {
      case null:
        break;
      case 'psk':
        if (secret == null || secret.runes.length < 12) {
          return 'The secret needs at least 12 characters';
        }
        c.extraSecret = secret;
      case 'mlkem':
        await kemOwnPublic(c);
        if (peerKey != null && peerKey.trim().isNotEmpty) {
          final raw = kemParse(peerKey);
          if (raw == null) {
            return 'That is not an ML-KEM-768 public key';
          }
          c.extraPeerKey = base64.encode(raw);
        } else if (c.extraKind != 'mlkem') {
          c.extraPeerKey = null;
        }
      case 'pgp':
        if (pgpKey == null) {
          return 'Create or import your own OpenPGP key first';
        }
        if (peerKey != null && peerKey.trim().isNotEmpty) {
          try {
            c.extraPeerKey = (await compute(
              pgpPublicInfo,
              peerKey,
            )).publicArmored;
          } on Object {
            return 'That is not an OpenPGP public key';
          }
        } else if (c.extraKind != 'pgp') {
          c.extraPeerKey = null;
        }
      default:
        return 'Unknown kind';
    }
    if (kind != c.extraKind && kind != 'mlkem' && kind != 'pgp') {
      c.extraPeerKey = null;
    }
    if (kind != 'psk') {
      c.extraSecret = null;
    }
    c.pskKey = null;
    c.extraKind = kind;
    await _saveProfile();
    _log('${c.name}: extra encryption ${kind ?? 'off'}');
    notifyListeners();
    return null;
  }

  /// Make our OpenPGP key. Returns what went wrong, or null.
  Future<String?> createPgpKey(String name) async {
    final user = name.trim().isEmpty ? 'Kast user' : name.trim();
    // The key is as safe as the rest of the profile it is stored in; the
    // passphrase only satisfies the format
    final pass = base64.encode(await _cs.randomBytes(24));
    try {
      final armored = await compute(pgpGenerate, (user, pass));
      return await _usePgpKey(armored, pass);
    } on Object catch (e) {
      _log('OpenPGP key not created: $e');
      return 'The key could not be created';
    }
  }

  /// Use an OpenPGP private key made elsewhere.
  Future<String?> importPgpKey(String armored, String passphrase) =>
      _usePgpKey(armored.trim(), passphrase);

  Future<String?> _usePgpKey(String armored, String passphrase) async {
    try {
      pgpInfo = await compute(pgpPrivateInfo, (armored, passphrase));
    } on Object catch (e) {
      _log('OpenPGP key not usable: $e');
      return 'That key could not be opened: check the key and its passphrase';
    }
    pgpKey = armored;
    pgpPassphrase = passphrase;
    await _saveProfile();
    notifyListeners();
    return null;
  }

  Future<void> removePgpKey() async {
    pgpKey = null;
    pgpPassphrase = null;
    pgpInfo = null;
    await _saveProfile();
    notifyListeners();
  }

  /// The fingerprint of the contact's key as set for the extra layer
  Future<String?> extraPeerFingerprint(Conversation c) async {
    final key = c.extraPeerKey;
    if (key == null) return null;
    try {
      return switch (c.extraKind) {
        'mlkem' => kemFingerprint(base64.decode(key)),
        'pgp' => (await compute(pgpPublicInfo, key)).fingerprint,
        _ => null,
      };
    } on Object {
      return null;
    }
  }

  /// The newest key of a kind that the contact sent as a message
  String? keyTheySent(Conversation c, String kind) {
    for (final m in c.messages.reversed) {
      if (m.mine) continue;
      // Only what was shown as a key: the same rule as for the notice
      if (m.keyKind == kind) return m.text;
    }
    return null;
  }

  Future<SharedSecret> _pskKey(Conversation c) async =>
      c.pskKey ??= await _cs.deriveSharedSecret(
        utf8.encode(c.extraSecret!),
        (await _cs.generateHash(utf8.encode('$xDomain-psk|${c.id}'))).value
            .toBytes(),
      );

  Future<SharedSecret> _kemKey(Uint8List shared) async => SharedSecret(
    kind: cryptoKindVLD0,
    value: BareSharedSecret.fromBytes(
      (await _cs.generateHash(
        Uint8List.fromList([...utf8.encode('$xDomain-mlkem|'), ...shared]),
      )).value.toBytes(),
    ),
  );

  /// Put a message's text and picture under the conversation's extra layer.
  Future<Map<String, dynamic>> _sealExtra(
    Conversation c,
    int seq,
    String text,
    Map<String, dynamic>? media, {
    Map<String, dynamic>? reply,
    Map<String, dynamic>? react,
    Map<String, dynamic>? control,
  }) async {
    final kind = c.extraKind!;
    if (!extraReady(c)) {
      throw StateError('extra encryption is not fully set up');
    }
    final inner = jsonEncode({
      'c': c.id,
      'seq': seq,
      'text': text,
      'm': ?media,
      're': ?reply,
      'rx': ?react,
      ...?control,
    });
    if (kind == 'pgp') {
      final (peer, own, pass) = (c.extraPeerKey!, pgpKey!, pgpPassphrase!);
      return {'t': kind, 'd': await compute(pgpSeal, (inner, peer, own, pass))};
    }
    final SharedSecret key;
    String? carried;
    if (kind == 'psk') {
      key = await _pskKey(c);
    } else {
      final (ciphertext, shared) = kemEncapsulate(
        base64.decode(c.extraPeerKey!),
      );
      key = await _kemKey(shared);
      carried = base64.encode(ciphertext);
    }
    final nonce = await _cs.randomNonce();
    final body = await _cs.encryptAead(
      utf8.encode(inner),
      nonce,
      key,
      extraAd(kind, c.id, seq),
    );
    return {
      't': kind,
      'n': base64.encode(nonce.toBytes()),
      'e': ?carried,
      'd': base64.encode(body),
    };
  }

  /// Open a message's extra layer: its text, its picture, and all it held.
  Future<ExtraInner> _openExtra(Conversation c, int seq, ExtraBlob x) async {
    final kind = x.kind;
    if (kind != c.extraKind || !extraReady(c)) {
      throw StateError(
        'extra encryption ($kind) is not set up for this contact',
      );
    }
    final String plain;
    if (kind == 'pgp') {
      final (armored, peer, own, pass) = (
        x.data,
        c.extraPeerKey!,
        pgpKey!,
        pgpPassphrase!,
      );
      final (payload, signed) = await compute(pgpOpen, (
        armored,
        peer,
        own,
        pass,
      ));
      if (!signed) {
        throw StateError('not signed with the contact\'s OpenPGP key');
      }
      plain = payload;
    } else {
      final key = kind == 'psk'
          ? await _pskKey(c)
          : await _kemKey(
              kemDecapsulate(
                base64.decode(c.kemSeed!),
                base64.decode(x.carried),
              ),
            );
      plain = utf8.decode(
        await _cs.decryptAead(
          base64.decode(x.data),
          Nonce.fromBytes(base64.decode(x.nonce)),
          key,
          extraAd(kind, c.id, seq),
        ),
      );
    }
    final inner = ExtraInner.parse(plain);
    if (inner.conversation != c.id || inner.seq != seq) {
      throw StateError('made for another message');
    }
    return inner;
  }

  Future<void> setShowDetails(bool value) async {
    showDetails = value;
    await _saveProfile();
    notifyListeners();
  }

  /// Switch the connection to Veilid off or back on by hand. Not used with
  /// a personal relay, which is always connected.
  Future<void> setOffline(bool value) async {
    if (offlineChosen == value) {
      return;
    }
    offlineChosen = value;
    await _saveProfile();
    if (viaRelay) {
      notifyListeners();
      return;
    }
    _log(value ? 'going offline' : 'going online');
    notifyListeners();
    if (value) {
      await _setService(running: false);
      await _serial('disconnect', _suspend);
    } else {
      if (backgroundReceive) {
        await _setService(running: true);
      }
      await _serial('reconnect', _resume);
    }
  }

  /// Set the personal relay aside and join Veilid from this phone, as if no
  /// relay were set, or go back to the relay. The account on the relay and
  /// the channels with contacts stay as they are.
  Future<void> setRelayPaused(bool value) async {
    if (!hasHomeRelay || relayPaused == value) {
      return;
    }
    relayPaused = value;
    homeRelayProblem = null;
    _relayFails = 0;
    _relayDownTold = false;
    unawaited(
      _native
          .invokeMethod<void>('cancel', {'id': _relayDownNotice})
          .catchError((Object _) {}),
    );
    await _saveProfile();
    _log(
      value
          ? 'personal relay paused: joining Veilid from this phone'
          : 'personal relay resumed',
    );
    notifyListeners();
    await _applyBackground();
    await _switchNet();
  }

  /// Start Tor ahead of the first connection that needs it, so that this
  /// one does not wait for it
  void _warmTor() => unawaited(
    Tor.ensure().then((_) {}, onError: (Object e) => _log('Tor: $e')),
  );

  /// Send every connection to a relay through Tor, or stop doing so.
  Future<void> setRelaysOverTor(bool value) async {
    if (relaysOverTor == value) return;
    relaysOverTor = value;
    await _saveProfile();
    _log(
      value ? 'relays are reached through Tor' : 'relays are reached directly',
    );
    notifyListeners();
    if (_torWanted) {
      _warmTor();
    } else {
      unawaited(Tor.stop());
    }
    if (!value) {
      // A contact's relay that was taken into use because Tor hid us from
      // it would now see an address of ours: that was never agreed to
      for (final c in conversations) {
        if (!c.relayOn || !c.relayUnasked || overTor(c.relayUrl)) continue;
        c
          ..relayState = 'asked'
          ..relayUnasked = false;
        _event(
          c,
          hasHomeRelay
              ? 'Without Tor, ${c.relayHost} would see the address of your '
                    'relay. Answer in the contact details.'
              : 'Without Tor, ${c.relayHost} would see your network '
                    'address. Answer in the contact details.',
          quiet: false,
        );
        // Their side still shows the relay in use: it is not, until we answer
        unawaited(_post(c, '', relay: {'t': 'hold'}));
      }
      await _saveProfile();
      notifyListeners();
    }
    // Our own relay is reached the other way from now on
    if (viaRelay && !homeRelayIsOnion) {
      homeRelayProblem = null;
      await _switchNet();
    }
  }

  /// Record whether the network is metered. Returns whether that changed.
  bool _noteMetered(bool value) {
    final changed = metered != value;
    metered = value;
    if (!value && (allowMetered || _askedMetered)) {
      // An answer only holds for the metered network it was given on
      allowMetered = false;
      _askedMetered = false;
      unawaited(_saveProfile());
      unawaited(
        _native.invokeMethod<void>('cancelAsk').catchError((Object _) {}),
      );
    }
    return changed;
  }

  void _onMetered(bool value) {
    if (!_noteMetered(value)) {
      return;
    }
    _log(value ? 'network is metered' : 'network is not metered');
    notifyListeners();
    _maybeAskMetered();
    _serial(value ? 'disconnect' : 'reconnect', value ? _suspend : _resume);
  }

  /// Ask Android directly, because its notice of a network change may not
  /// have arrived yet when the app has been asleep.
  Future<void> _refreshMetered() async {
    try {
      final now = (await _native.invokeMethod<bool>('isMetered')) ?? false;
      if (_noteMetered(now)) {
        _log(now ? 'network is metered' : 'network is not metered');
        notifyListeners();
      }
    } on Object catch (e) {
      _log('could not tell whether the network is metered: $e');
    }
    _maybeAskMetered();
  }

  /// Post the "use this metered network?" notification, once per network,
  /// when the app is closed and would otherwise be receiving.
  void _maybeAskMetered() {
    if (!metered ||
        viaRelay ||
        meteredPolicy != MeteredPolicy.ask ||
        allowMetered ||
        _askedMetered ||
        inForeground ||
        offline ||
        !(backgroundReceive || checkMinutes > 0)) {
      return;
    }
    _askedMetered = true;
    unawaited(_saveProfile());
    unawaited(
      _native.invokeMethod<void>('askMetered').catchError((Object _) {}),
    );
    _log('asked whether to use the metered network');
  }

  Future<void> setMeteredPolicy(MeteredPolicy value) async {
    meteredPolicy = value;
    _askedMetered = false;
    await _saveProfile();
    unawaited(
      _native.invokeMethod<void>('cancelAsk').catchError((Object _) {}),
    );
    _log('metered networks: ${value.name}');
    notifyListeners();
    await _serial('apply metered setting', meteredHold ? _suspend : _resume);
  }

  /// Connect on the current metered network anyway, or stop doing so.
  Future<void> setAllowMetered(bool value) async {
    allowMetered = value;
    await _saveProfile();
    _log(
      value ? 'connecting on a metered network' : 'leaving the metered network',
    );
    notifyListeners();
    await _serial(
      value ? 'reconnect' : 'disconnect',
      value ? _resume : _suspend,
    );
  }

  /// Bytes the app has sent and received since the phone started, counted by
  /// Android on the wire; null if the system does not say.
  Future<int?> trafficBytes() async {
    try {
      return await _native.invokeMethod<int>('trafficBytes');
    } on Object {
      return null;
    }
  }

  // ---------------------------------------------------------------- backup

  Future<void> setWelcomed() async {
    if (!welcomeDone) {
      welcomeDone = true;
      notifyListeners();
    }
    if (welcomed) return;
    welcomed = true;
    await _saveProfile();
    notifyListeners();
  }

  /// The profile as a backup would hold it, and the files it points to that
  /// exist, with their sizes.
  Future<(Map<String, dynamic>, Map<String, int>)> _backupContent({
    required bool withMedia,
  }) async {
    await _saveQueue;
    // A copy: the live objects go on changing
    final profile =
        jsonDecode(jsonEncode(_profileJson())) as Map<String, dynamic>;
    for (final c in profile['contacts'] as List) {
      // Keys that are used once have no place in a copy: an old one would
      // lead back into a conversation that went on. After a restore the two
      // sides agree on new ones.
      (c as Map<String, dynamic>).remove('keys');
      (c['group'] as Map<String, dynamic>?)?.remove('keys');
    }
    final files = <String, int>{};
    final names = <String>{};
    for (final path in backupPaths(profile, messages: withMedia)) {
      final file = File(path);
      // Names are unique in the media folder; anything else is left out
      if (file.existsSync() && names.add(backupName(path))) {
        files[path] = file.lengthSync();
      }
    }
    return (profile, files);
  }

  /// How large a backup would be, in bytes: without and with the pictures
  /// and files of conversations.
  Future<(int, int)> backupSizes() async {
    final (profile, small) = await _backupContent(withMedia: false);
    final (_, large) = await _backupContent(withMedia: true);
    final base = utf8.encode(jsonEncode(profile)).length;
    int sum(Map<String, int> m) => m.values.fold(base, (a, b) => a + b);
    return (sum(small), sum(large));
  }

  Future<SharedSecret> _backupKey(String passphrase, Uint8List salt) =>
      _cs.deriveSharedSecret(Uint8List.fromList(utf8.encode(passphrase)), salt);

  /// Write an encrypted backup into Downloads/Kast. Returns the file's name.
  Future<String> saveBackup(
    String passphrase, {
    required bool withMedia,
  }) async {
    final (profile, files) = await _backupContent(withMedia: withMedia);
    final now = DateTime.now();
    final name =
        'kast-${usageDayOf(now)}-'
        '${now.hour.toString().padLeft(2, '0')}'
        '${now.minute.toString().padLeft(2, '0')}.$backupExtension';
    final dir = await getTemporaryDirectory();
    final tmp = File('${dir.path}/$name');
    final salt = await _cs.randomBytes(backupSaltLength);
    final key = await _backupKey(passphrase, salt);
    final writer = await BackupWriter.open(
      tmp,
      salt: salt,
      prefix: await _cs.randomBytes(backupPrefixLength),
      seal: (data, nonce, aad) =>
          _cs.encryptAead(data, Nonce.fromBytes(nonce), key, aad),
    );
    try {
      await writer.manifest({
        'v': 1,
        'app': 'kast',
        'created': now.millisecondsSinceEpoch,
        'conversations': conversations.length,
        'profile': profile,
        'files': [
          for (final e in files.entries)
            {'name': backupName(e.key), 'size': e.value},
        ],
      });
      for (final e in files.entries) {
        final file = File(e.key);
        if (file.lengthSync() != e.value) {
          throw const BackupException(
            'A file changed while the backup was being made. Try again.',
          );
        }
        await writer.addFile(file);
      }
      await writer.close();
      final ok =
          (await _native.invokeMethod<bool>('saveFile', {
            'path': tmp.path,
            'name': name,
          })) ??
          false;
      if (!ok) {
        throw const BackupException(
          'The backup could not be written to Downloads',
        );
      }
      _log(
        'backup saved: ${conversations.length} conversations, '
        '${files.length} files, ${tmp.lengthSync()} bytes',
      );
      return name;
    } on Object {
      await writer.abandon();
      rethrow;
    } finally {
      try {
        if (tmp.existsSync()) await tmp.delete();
      } on Object catch (_) {}
    }
  }

  /// Let the user choose a backup file. Returns a copy of it and its name.
  Future<(String path, String name)?> pickBackup() async {
    final picked = await _native.invokeMapMethod<String, dynamic>('pickFile', {
      'max': 0,
    });
    if (picked == null || picked['error'] != null) return null;
    return (picked['path'] as String, picked['name'] as String);
  }

  /// Replace everything on this phone with what a backup holds. Nothing is
  /// touched unless the whole backup opens.
  Future<void> restoreBackup(String path, String passphrase) async {
    final staging = Directory('${_mediaDir.parent.path}/restore');
    if (staging.existsSync()) await staging.delete(recursive: true);
    await staging.create(recursive: true);
    final Map<String, dynamic> profile;
    final restored = <String>{};
    final reader = await BackupReader.open(File(path));
    try {
      final key = await _backupKey(passphrase, reader.salt);
      reader.start(
        (data, nonce, aad) =>
            _cs.decryptAead(data, Nonce.fromBytes(nonce), key, aad),
      );
      final manifest = await reader.manifest();
      if (manifest['app'] != 'kast' || manifest['v'] != 1) {
        throw const BackupException(
          'This backup was made by a newer version of Kast',
        );
      }
      for (final f in (manifest['files'] as List?) ?? const []) {
        final name = (f as Map)['name'] as String;
        if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(name)) {
          throw const BackupException('The backup is damaged');
        }
        await reader.fileTo(File('${staging.path}/$name'), f['size'] as int);
        restored.add(name);
      }
      await reader.finish();
      profile = manifest['profile'] as Map<String, dynamic>;
    } on Object {
      await reader.close();
      await staging.delete(recursive: true);
      rethrow;
    }

    // From here on the phone's own state goes
    final oldRelay = (homeRelayUrl, homeRelaySecret);
    for (final key in [..._opened, ...conversations.map((c) => c.record)]) {
      try {
        await _rc.closeDHTRecord(RecordKey.fromString(key));
      } on Object catch (_) {}
    }
    if (_mediaDir.existsSync()) await _mediaDir.delete(recursive: true);
    await staging.rename(_mediaDir.path);
    backupRelocate(profile, _mediaDir.path, restored);
    viewing = null;
    _applyProfile(profile);
    await _checkKept();
    welcomed = true;
    welcomeDone = true;
    for (final c in conversations) {
      c.restored = true;
    }
    await _saveProfile();
    _log(
      'backup restored: ${conversations.length} conversations, '
      '${restored.length} files',
    );
    if (oldRelay.$1 != null &&
        oldRelay.$2 != null &&
        oldRelay.$1 != homeRelayUrl) {
      // Best effort: the account this phone had on a relay it no longer uses
      unawaited(
        _http(
          'DELETE',
          Uri.parse('${oldRelay.$1}/a/${relayChannel(oldRelay.$2!)}'),
          headers: {'Authorization': 'Bearer ${oldRelay.$2}'},
        ).then((_) {}, onError: (Object _) {}),
      );
    }
    try {
      await _native.invokeMethod<void>('setSecure', {'on': blockScreenshots});
    } on Object catch (_) {}
    pgpInfo = null;
    if (pgpKey case final key?) {
      final pass = pgpPassphrase ?? '';
      try {
        pgpInfo = await compute(pgpPrivateInfo, (key, pass));
      } on Object catch (e) {
        _log('OpenPGP key not usable: $e');
      }
    }
    await setBackgroundMode(always: backgroundChosen, minutes: checkChosen);
    notifyListeners();
    await _switchNet();
  }

  // ------------------------------------------------------------ data usage

  /// What the app has sent and received, per day
  Usage usage = Usage();
  File? _usageFile;
  Timer? _usageTimer;
  int _usageSaved = 0;

  Future<void> _loadUsage(Directory dir) async {
    _usageFile = File('${dir.path}/usage.json');
    try {
      if (_usageFile!.existsSync()) {
        usage = Usage.fromJson(
          jsonDecode(await _usageFile!.readAsString()) as Map<String, dynamic>,
        );
      }
    } on Object catch (e) {
      _log('data usage not read, starting afresh: $e');
    }
    _usageTimer?.cancel();
    _usageTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => sampleUsage(),
    );
    await sampleUsage();
  }

  /// Read Android's counters into today's total. Saved at most once a minute
  /// unless [save] asks for it now.
  Future<void> sampleUsage({bool save = false}) async {
    final file = _usageFile;
    if (file == null) return;
    try {
      final split = await _native.invokeListMethod<int>('trafficSplit');
      if (split == null || split.length != 2) return;
      final now = DateTime.now();
      final changed = usage.sample(
        split[0],
        split[1],
        now,
        metered: metered,
        relay: viaRelay,
      );
      final ms = now.millisecondsSinceEpoch;
      if (changed && (save || ms - _usageSaved > 60000)) {
        _usageSaved = ms;
        await file.writeAsString(jsonEncode(usage.toJson()), flush: true);
      }
    } on Object {
      // Not worth a word in the log every half minute
    }
  }

  Future<void> resetUsage() async {
    await sampleUsage();
    usage.reset(DateTime.now());
    _usageSaved = DateTime.now().millisecondsSinceEpoch;
    try {
      await _usageFile?.writeAsString(jsonEncode(usage.toJson()), flush: true);
    } on Object catch (e) {
      _log('data usage not saved: $e');
    }
    notifyListeners();
  }

  /// Called when the app moves on or off the screen.
  void setForeground(bool foreground) {
    if (inForeground == foreground) {
      return;
    }
    inForeground = foreground;
    _log(foreground ? 'app on screen' : 'app left the screen');
    // Android may stop the app at any time once it is off the screen
    unawaited(sampleUsage(save: !foreground));
    if (foreground) {
      // The banner in the app takes over from the notification
      unawaited(
        _native.invokeMethod<void>('cancelAsk').catchError((Object _) {}),
      );
      final v = viewing;
      if (v != null) {
        markRead(v);
      }
      // Always queued: it runs after any disconnect still in progress, and
      // does nothing if the node is connected
      _serial('reconnect', _resume);
      _serial('relay beat', _relayRebeat);
    } else {
      if (meteredPolicy == MeteredPolicy.manual && allowMetered) {
        // A connection made by hand ends when the app leaves the screen
        allowMetered = false;
        unawaited(_saveProfile());
        notifyListeners();
      }
      if (!backgroundReceive || meteredHold) {
        // No grace period: Android may freeze the app within seconds
        _serial('disconnect', _suspend);
      } else {
        _serial('relay beat', _relayRebeat);
      }
    }
  }

  /// Leave the network: in the background, or because the user went offline.
  Future<void> _suspend() async {
    if (_suspended || !_wantDetached || phase != EnginePhase.ready) {
      return;
    }
    _suspended = true;
    _pollTimer?.cancel();
    _routeRetry?.cancel();
    _relayRetry?.cancel();
    final sw = Stopwatch()..start();
    await _detach();
    _setStatus(
      EnginePhase.starting,
      offline || meteredHold
          ? _detachedStatus
          : 'Disconnected in background (${sw.elapsedMilliseconds} ms)',
    );
  }

  /// Rejoin the network and catch up on every conversation.
  Future<void> _resume() async {
    if (!_suspended || _wantDetached) {
      return;
    }
    final sw = Stopwatch()..start();
    _setStatus(
      EnginePhase.starting,
      viaRelay ? 'Connecting to your relay…' : 'Reconnecting…',
    );
    if (_relay != null) {
      return _relayResume();
    }
    await _attach();
    _suspended = false;
    _log('reattached in ${sw.elapsedMilliseconds} ms');
    // Routes and watches do not survive a detach
    await _newRoute();
    for (final c in List.of(conversations)) {
      if (!c.open) {
        // The app started offline, or the first attempt failed
        await _open(c);
        continue;
      }
      try {
        await _writeHeader(c);
        await _sync(c);
        if (c.isGroup) {
          for (final m in c.group!.members.values) {
            if (_opened.contains(m.head)) {
              await _rc.watchDHTValues(m.key);
            }
          }
        } else {
          await _watch(c);
        }
      } on Object catch (e) {
        _log('${c.name}: could not refresh: $e');
      }
    }
    _startPolling();
    _setStatus(EnginePhase.ready, 'Ready');
    _log('caught up in ${sw.elapsedMilliseconds} ms');
  }

  void _syncAll() {
    for (final c in conversations) {
      if (c.open) {
        _serial('sync ${c.name}', () => _sync(c));
        unawaited(_shareProfile(c));
      }
    }
  }

  /// Create our private route. Veilid sometimes cannot build one for a while;
  /// that must not block anything, because the DHT path works without it, so
  /// on failure this keeps retrying in the background.
  Future<void> _newRoute() async {
    _routeRetry?.cancel();
    final old = _ownRoute;
    _ownRoute = null;
    if (old != null) {
      try {
        await _netReleaseRoute(old.routeId);
      } on Object catch (_) {}
    }
    final sw = Stopwatch()..start();
    try {
      _ownRoute = await _retry('create route', _netNewRoute, attempts: 5);
      _log('route created in ${sw.elapsedMilliseconds} ms');
    } on Object catch (_) {
      _log('no route yet; receiving through the DHT until one can be built');
      _routeRetry = Timer(const Duration(seconds: 15), () {
        _serial('create route', () async {
          if (_ownRoute != null || _suspended) {
            return;
          }
          await _newRoute();
          if (_ownRoute != null) {
            for (final c in conversations) {
              if (c.open) {
                await _writeHeader(c);
              }
            }
          }
        });
      });
    }
  }

  /// Records opened besides each conversation's own
  final Set<String> _opened = {};

  /// Open a record unless it already is. Returns whether it was opened now.
  Future<bool> _ensureOpen(String key, {KeyPair? writer}) async {
    if (_opened.contains(key)) {
      return false;
    }
    await _retry(
      'open record',
      () => _rc.openDHTRecord(RecordKey.fromString(key), writer: writer),
    );
    _opened.add(key);
    return true;
  }

  /// Forget an extra record nobody needs any more.
  Future<void> _dropRecord(String key) async {
    _opened.remove(key);
    try {
      final record = RecordKey.fromString(key);
      await _rc.closeDHTRecord(record);
      await _rc.deleteDHTRecord(record);
    } on Object catch (_) {}
  }

  /// Decide where our message [seq] goes, given that its readers have
  /// confirmed everything up to [acked]: the record's ring, or an extra record
  /// when the ring still holds messages they have not read.
  Future<(RecordKey, int)> _place(Conversation c, int seq, int acked) async {
    final per = c.ring;
    final page = (seq - 1) ~/ per;
    final inPage = 1 + (seq - 1) % per;
    final main = (c.key, c.ringBase(c.side) + inPage);
    for (final p
        in c.pages.keys.where((p) => (p + 1) * per <= acked).toList()) {
      await _dropRecord(c.pages.remove(p)!.key);
    }
    c.mainPage ??= page;
    if (c.mainPage == page) {
      return main;
    }
    final known = c.pages[page];
    if (known != null && known.owner.isNotEmpty) {
      await _ensureOpen(known.key, writer: KeyPair.fromString(known.owner));
      return (RecordKey.fromString(known.key), inPage);
    }
    if (known != null) {
      // Known from the network after a restore, without the key to write it
      c.pages.remove(page);
    }
    if (acked >= page * per) {
      // Everything before this page has been read: reuse the ring
      c.mainPage = page;
      return main;
    }
    while (c.pages.length >= _maxPages) {
      final oldest = c.pages.keys.reduce(min);
      _log('${c.name}: giving up unread page $oldest: too many are waiting');
      await _dropRecord(c.pages.remove(oldest)!.key);
    }
    final desc = await _rc.createDHTRecord(
      cryptoKindVLD0,
      DHTSchema.dflt(oCnt: c.slots),
    );
    final key = desc.key.toString();
    _opened.add(key);
    c.pages[page] = PageRec(key, desc.ownerKeyPair!.toString());
    _log(
      '${c.name}: unread messages fill the ring; page $page goes to an extra record',
    );
    return (desc.key, inPage);
  }

  /// Fetch messages of an outbox whose main record is [main], with its ring
  /// after subkey [base]: each from the extra record that holds its page, or
  /// from the record's ring. [batch] holds only numbers the header's records
  /// still keep: see [Seen.missing].
  Future<List<ValueData?>> _fetch(
    RecordKey main,
    int base,
    int per,
    Outbox header,
    List<int> batch,
  ) async {
    final jobs = <Future<ValueData?>>[];
    for (final seq in batch) {
      final inPage = 1 + (seq - 1) % per;
      final extra = header.pageOf(seq, per);
      if (extra != null) {
        await _ensureOpen(extra);
        final key = RecordKey.fromString(extra);
        jobs.add(
          _retry(
            'read message',
            () => _rc.getDHTValue(key, inPage, forceRefresh: true),
          ),
        );
      } else {
        jobs.add(
          _retry(
            'read message',
            () => _rc.getDHTValue(main, base + inPage, forceRefresh: true),
          ),
        );
      }
    }
    return Future.wait(jobs);
  }

  /// Whether a record is one of our own: a conversation's, a group head of
  /// ours, or an extra record holding a page of our messages. Nothing a
  /// peer names may be one of these: it would be opened again without the
  /// key we write it with, or closed under us.
  bool _isOurs(String key) => conversations.any(
    (c) =>
        sameRecord(c.record, key) ||
        c.pages.values.any((p) => sameRecord(p.key, key)),
  );

  static String _hexHash(List<int> data) => '${sha256.convert(data)}';

  /// Write [data] to the subkeys of our record from [slot] on. Returns what
  /// our header says of it.
  Future<PartsRef> _writeParts(
    Conversation c,
    int slot,
    int slots,
    Uint8List data,
  ) async {
    final size = c.maxValue;
    final count = (data.length + size - 1) ~/ size;
    if (count > slots) throw StateError('too large for its place');
    await Future.wait([
      for (var i = 0; i < count; i++)
        _retry(
          'publish group keys',
          () => _setValue(
            c.key,
            slot + i,
            Uint8List.sublistView(
              data,
              i * size,
              min(data.length, (i + 1) * size),
            ),
          ),
        ),
    ]);
    return PartsRef(count, _hexHash(data));
  }

  /// Read what a member's header says is in the subkeys from [slot] on. Null
  /// if what is there is not that, or not yet.
  Future<Uint8List?> _readParts(RecordKey key, int slot, PartsRef ref) async {
    final parts = await Future.wait([
      for (var i = 0; i < ref.count; i++)
        _retry(
          'read group keys',
          () => _rc.getDHTValue(key, slot + i, forceRefresh: true),
        ),
    ]);
    final out = BytesBuilder();
    for (final p in parts) {
      if (p == null) return null;
      out.add(p.data);
    }
    final data = out.toBytes();
    return _hexHash(data) == ref.hash ? data : null;
  }

  /// Seal something for the members in our header's keys: [what] says
  /// which, 'head' or 'list'
  Future<(Uint8List, Uint8List)> _sealForMembers(
    Conversation c,
    String what,
    Object value,
  ) {
    final g = c.group!;
    return _ratchet.seal(
      g.keys.headKey!,
      utf8.encode(jsonEncode(value)),
      utf8.encode('$groupDomain|$what|${c.id}|${g.me}|${g.keys.epoch}'),
    );
  }

  Future<Uint8List?> _openOfMember(
    Conversation c,
    String what,
    GroupMember m,
    int epoch,
    Uint8List nonce,
    Uint8List body,
  ) async {
    final key = c.group!.keys.headKeyOf(m.tag, epoch);
    if (key == null) return null;
    return _ratchet.open(
      key,
      nonce,
      body,
      utf8.encode('$groupDomain|$what|${c.id}|${m.tag}|$epoch'),
    );
  }

  /// Whether the header in the record [head] is signed by [public]
  Future<bool> _headerIsBy(
    Conversation c,
    String head,
    String public,
    GroupHeader header,
  ) => _cs.verify(
    PublicKey.fromString(public),
    utf8.encode(GroupHeader.signedText(c.id, head, header.body)),
    Signature(
      kind: cryptoKindVLD0,
      value: BareSignature.fromBytes(header.signature),
    ),
  );

  /// Publish our side of a group: what changed of our offer, the boxes with
  /// our keys and the list of members, and then the header that vouches for
  /// them. With [to], the last header of this record: it names the next one,
  /// for those who have our newest keys, and [cut] is where that begins.
  Future<void> _writeGroupHeader(Conversation c, {String? to, int? cut}) async {
    final g = c.group!;
    final keys = g.keys;
    final offer = keys.offer;
    if (g.closed || offer == null) return;
    g.stale = false;
    final acks = g.acksNow;
    final id = offerId(offer);
    if (g.wrote['o'] != id) {
      await _retry(
        'publish group keys',
        () => _setValue(
          c.key,
          groupOfferSlot,
          utf8.encode(jsonEncode(offer.toJson())),
        ),
      );
      g.wrote['o'] = id;
    }
    PartsRef? boxes;
    Map<String, dynamic>? sealed;
    if (keys.canWrite) {
      final data = keys.boxes(groupBoxSlots * c.maxValue);
      if (g.wrote['k'] != _hexHash(data)) {
        boxes = await _writeParts(c, groupBoxSlot, groupBoxSlots, data);
        g.wrote['k'] = boxes.hash;
      } else {
        boxes = PartsRef(
          (data.length + c.maxValue - 1) ~/ c.maxValue,
          g.wrote['k']!,
        );
      }
      final heads = g.headsWith(to ?? c.record);
      final digest = g.roster!.digest(heads);
      if (g.wrote['l'] != '$digest ${keys.epoch}') {
        final (nonce, body) = await _sealForMembers(c, 'list', {
          'say': [for (final s in g.roster!.statements) s.toJson()],
          'at': heads,
        });
        final ref = await _writeParts(
          c,
          groupListSlot,
          groupListSlots,
          Uint8List.fromList([...nonce, ...body]),
        );
        g.wrote['l'] = '$digest ${keys.epoch}';
        g.wrote['lh'] = '${ref.count} ${ref.hash}';
      }
      final [count, hash] = g.wrote['lh']!.split(' ');
      final (nonce, body) = await _sealForMembers(c, 'head', {
        'to': ?to,
        'l': [int.parse(count), hash],
        'd': digest,
      });
      sealed = {'n': base64.encode(nonce), 'c': base64.encode(body)};
    }
    final got = keys.got;
    g.headerCount = max(_nowMs(), g.headerCount + 1);
    final text = jsonEncode({
      'v': 4,
      'c': g.headerCount,
      // A record that is given up holds nothing from where the next begins
      'next': cut ?? c.nextSeq,
      'main': c.mainPage,
      if (c.pages.isNotEmpty)
        'pages': {for (final e in c.pages.entries) '${e.key}': e.value.key},
      'acks': {for (final m in g.members.values) m.tag: m.seenFloor},
      if (got.isNotEmpty) 'got': got,
      if (keys.canWrite) 'e': keys.epoch,
      'o': id,
      'k': ?boxes?.toJson(),
      'x': ?sealed,
      if (g.first > 1) 'first': g.first,
      if (g.leaving) 'left': true,
      if (to != null) 'over': true,
      if (to != null) 'gone': g.gone.toList(),
    });
    final own = KeyPair.fromString(g.pair!);
    final sig = await _cs.sign(
      own.key,
      own.secret,
      utf8.encode(GroupHeader.signedText(c.id, c.record, text)),
    );
    final bytes = utf8.encode(
      jsonEncode({'b': text, 's': base64.encode(sig.value.toBytes())}),
    );
    if (bytes.length > c.maxValue) {
      throw StateError('the group has too many members for its header');
    }
    await _retry('publish group header', () => _setValue(c.key, 0, bytes));
    g.acksSent = acks;
  }

  Future<void> _writeHeader(Conversation c) async {
    final pages = {for (final e in c.pages.entries) '${e.key}': e.value.key};
    if (c.isGroup) return _writeGroupHeader(c);
    final route = hidePresence ? null : _ownRoute?.blob;
    final ack = c.seenFloor;
    await _ensureOffer(c);
    // While messages wait to be stored for a new session, nothing is said
    // of it: the contact would look for them and find what they cannot read
    final told = c.again.isEmpty;
    final epoch = told ? c.session?.epoch ?? 0 : 0;
    final offer = told ? c.offer!.offer : null;
    final answer = told ? c.answer : null;
    final own = KeyPair.fromString(c.identity);
    final id = own.key.toString();
    c.headerCount = max(_nowMs(), c.headerCount + 1);
    // Signed with the identity key: the record's writer key is not enough
    // to say this, and the invitee's is in the invite code
    Future<List<int>> encode(String? route) async {
      final sig = await _cs.sign(
        own.key,
        own.secret,
        Uint8List.fromList(
          utf8.encode(
            headerSignedText(
              conversation: c.id,
              side: c.side,
              count: c.headerCount,
              next: c.nextSeq,
              ack: ack,
              main: c.mainPage,
              pages: {for (final e in c.pages.entries) e.key: e.value.key},
              route: route,
              id: id,
              own: c.own,
              pinned: c.peerIdentity,
              epoch: epoch,
              offer: offer,
              answer: answer,
            ),
          ),
        ),
      );
      return utf8.encode(
        jsonEncode({
          'v': 6,
          'p': ?c.peerIdentity,
          'se': epoch,
          'so': ?offer?.toJson(),
          'sa': ?answer?.toJson(),
          'next': c.nextSeq,
          'route': route,
          'id': id,
          'ack': ack,
          'main': c.mainPage,
          if (pages.isNotEmpty) 'pages': pages,
          'c': c.headerCount,
          'sig': base64.encode(sig.value.toBytes()),
        }),
      );
    }

    var bytes = await encode(route == null ? null : base64.encode(route));
    if (bytes.length > c.maxHeader) {
      // Better reachable through the DHT only than not at all
      _log('${c.name}: route too large to publish; they will use the DHT');
      bytes = await encode(null);
    }
    await _retry(
      'publish header',
      () => _setValue(c.key, c.headerSlot(c.side), Uint8List.fromList(bytes)),
    );
    c.ackSent = ack;
  }

  /// The name we publish for a member we invited: the one they chose for
  /// themselves, once they have said it. What we call a contact is our own
  /// business, and is published only for a contact who has given no name.
  @visibleForTesting
  String publishedName(GroupMember m) {
    final contact = m.via == null
        ? null
        : conversations.where((o) => o.id == m.via && !o.isGroup).firstOrNull;
    final own = cleanName(contact?.peerName ?? '', max: maxMemberNameLength);
    return own.isEmpty ? m.name : own;
  }

  Future<void> _flush(Conversation c, String what) async {
    final ok = await _rc.flushDHTRecord(
      c.key,
      timeout: const Duration(seconds: 60),
    );
    if (!ok) {
      _log('$what NOT confirmed on the network within 60s');
    }
  }

  /// Open a conversation's record to write to, and the contact's own if
  /// they have one
  Future<void> _openRecords(Conversation c) async {
    await _retry(
      'open conversation',
      () => _rc.openDHTRecord(c.key, writer: KeyPair.fromString(c.writer)),
    );
    final theirs = c.own ? c.peerRecord : null;
    if (theirs != null) {
      final hello = c.helloWriter;
      await _ensureOpen(
        theirs,
        writer: hello == null ? null : KeyPair.fromString(hello),
      );
    }
  }

  /// Ask to be told of changes to what a conversation is read from
  Future<bool> _watch(Conversation c) async {
    if (!c.own) return _rc.watchDHTValues(c.key);
    // The inviter's own record is where the invited side announces itself
    var ok = c.side != 0 || c.peerRecord != null
        ? true
        : await _rc.watchDHTValues(c.key);
    final theirs = c.inKey;
    if (theirs != null) ok = await _rc.watchDHTValues(theirs) && ok;
    return ok;
  }

  /// Open a conversation's record, publish our route in it and catch up.
  Future<void> _open(Conversation c) async {
    if (c.outdated) return;
    try {
      await _openRecords(c);
      if (c.restored) {
        await _reconcile(c);
        if (c.group?.closed ?? false) {
          // Its old header tells the others where it went: leave it be
          return;
        }
      }
      c.open = true;
      await _updateSafetyCode(c);
      await _writeHeader(c);
      await _sync(c);
      if (c.isGroup) {
        // Members' records are watched as they are opened
        return;
      }
      final ok = await _watch(c);
      if (!ok) {
        _log('${c.name}: watch was not accepted; relying on polling');
      }
    } on Object catch (e) {
      _log('${c.name}: could not open conversation: $e');
    }
  }

  /// After a restore: before writing anything, take from the network what we
  /// wrote there since the backup was made. Our next message must not reuse a
  /// number the contact has already seen, nor land on one they have not read.
  Future<void> _reconcile(Conversation c) async {
    final g = c.group;
    final value = await _retry(
      'read our own header',
      () => _rc.getDHTValue(
        c.key,
        g != null ? 0 : c.headerSlot(c.side),
        forceRefresh: true,
      ),
    );
    // Our own header, but read from the network, where our relay and
    // whoever holds an old invite code can write it too
    Outbox? h;
    GroupHeader? head;
    if (value != null) {
      try {
        h = g == null
            ? Outbox.parse(value.data, per: c.ring)
            : head = GroupHeader.parse(
                value.data,
                per: c.ring,
                sent: maxSeq,
                me: g.me,
                ours: (_) => false,
              );
        if (head != null &&
            g != null &&
            !await _headerIsBy(
              c,
              c.record,
              KeyPair.fromString(g.pair!).key.toString(),
              head,
            )) {
          throw const WireError('it is not signed with our key');
        }
      } on WireError catch (e) {
        _log('${c.name}: what the network holds of ours is not usable: $e');
      }
    }
    if (h != null) {
      final next = h.next;
      if (next > c.nextSeq) {
        _log(
          '${c.name}: sent since the backup: ${next - c.nextSeq}; carrying on '
          'from #$next',
        );
        final current = (next - 1) ~/ c.ring;
        final pages = <int, PageRec>{};
        h.pages.forEach((p, key) {
          final mine = c.pages[p];
          if (mine != null && mine.key == key) {
            pages[p] = mine;
          } else if (p != current) {
            // Still listed for the contact to read; we cannot write it
            pages[p] = PageRec(key, '');
          }
        });
        c.pages
          ..clear()
          ..addAll(pages);
        c
          ..nextSeq = next
          ..mainPage = h.main;
      }
      if (g != null && head != null) {
        if (head.over || head.left) {
          // We went on in a record that the backup knows nothing of
          g.closed = true;
          _event(
            c,
            'This group changed after the backup was made. Ask to be invited '
            'again.',
          );
        }
        g
          ..first = max(g.first, head.first)
          ..headerCount = max(g.headerCount, head.count)
          ..wrote.clear();
      }
    }
    c.restored = false;
    await _saveProfile();
  }

  // ------------------------------------------------------------- contacts

  void _checkNewName(String name) {
    if (name.isEmpty) {
      throw const FormatException('Enter a name for the contact');
    }
    if (conversations.any((c) => c.name == name)) {
      throw FormatException('You already have a contact or group named $name');
    }
  }

  /// Create a conversation and return the invite code to give to the contact.
  Future<String> createInvite(String rawName) async {
    final name = rawName.trim();
    _checkNewName(name);
    final member = await Veilid.instance.generateKeyPair(cryptoKindVLD0);
    final memberId = await Veilid.instance.generateMemberId(member.key);
    // The key in the code writes one subkey: where the invited side says
    // who it is and which record of its own it writes to
    final desc = await _rc.createDHTRecord(
      cryptoKindVLD0,
      DHTSchema.smpl(
        oCnt: _sideSubkeys,
        members: [DHTSchemaMember(mKey: memberId.value, mCnt: 1)],
      ),
    );
    final rng = Random.secure();
    final id = base64Url
        .encode(List.generate(12, (_) => rng.nextInt(256)))
        .replaceAll('=', '');
    final record = desc.key.toString();
    final identity = await Veilid.instance.generateKeyPair(cryptoKindVLD0);
    final secret = List.generate(32, (_) => rng.nextInt(256));
    final invite = InviteCode.encode(
      id: id,
      record: record,
      writer: member.toString(),
      slots: _sideSubkeys,
      secret: secret,
      identity: identity.key.toString(),
    );
    final c =
        Conversation(
            name: name,
            id: id,
            record: record,
            writer: desc.ownerKeyPair!.toString(),
            side: 0,
            identity: identity.toString(),
            invite: invite,
            slots: _sideSubkeys,
          )
          ..open = true
          ..proto = 2
          ..inviteSecret = base64.encode(secret);
    c.created = _nowMs();
    conversations.add(c);
    await _saveProfile();
    notifyListeners();

    final sw = Stopwatch()..start();
    await _writeHeader(c);
    await _flush(c, 'conversation');
    _log('${c.name}: conversation published in ${sw.elapsedMilliseconds} ms');
    await _watch(c);
    return invite;
  }

  /// Join the conversation an invite code describes.
  Future<void> acceptInvite(String rawName, String code) async {
    final name = rawName.trim();
    _checkNewName(name);
    final InviteCode invite;
    try {
      invite = InviteCode.parse(code);
    } on WireError catch (e) {
      throw FormatException(
        e.message.contains('later version')
            ? 'That invite was made by a later version of Kast'
            : e.message.contains('earlier version')
            ? 'That invite was made by an earlier version of Kast: ask for a '
                  'new one, made after they update'
            : 'That is not a valid invite code',
      );
    }
    return _acceptOwn(name, invite);
  }

  /// The rest of [acceptInvite]: we write to a record of our own. The
  /// inviter's identity key is in the code, so nothing a relay or the network
  /// hands us stands in for it.
  Future<void> _acceptOwn(String name, InviteCode invite) async {
    if (conversations.any((o) => o.id == invite.id)) {
      throw const FormatException('You are already part of this conversation');
    }
    if (_isOurs(invite.record)) {
      throw const FormatException(
        'That invite is for a record this phone already uses',
      );
    }
    final theirs = RecordKey.fromString(invite.record);
    final hello = KeyPair.fromString(invite.writer);
    await _retry(
      'open conversation',
      () => _rc.openDHTRecord(theirs, writer: hello),
    );
    Future<Never> refuse(String why) async {
      try {
        await _rc.closeDHTRecord(theirs);
      } on Object catch (_) {}
      throw FormatException(why);
    }

    final stored = await _retry(
      'read inviter header',
      () => _rc.getDHTValue(theirs, 0, forceRefresh: true),
    );
    if (stored == null) {
      await refuse('The invite is not on the network yet; try again shortly');
    }
    const useless =
        'The invite does not lead to a conversation: ask for a new one';
    // Said first: a header that names somebody has more in it that would
    // not fit a conversation nobody has joined
    try {
      if (decodeObject(stored.data)['p'] != null) {
        await refuse('This invite was already used: ask for a new one');
      }
    } on WireError {
      await refuse(useless);
    }
    final PeerHeader header;
    try {
      header = PeerHeader.parse(
        stored.data,
        per: invite.slots - 1,
        sent: 0,
        ours: _isOurs,
      );
    } on WireError {
      await refuse(useless);
    }
    final offer = header.offer;
    if (header.id != invite.identity || offer == null) await refuse(useless);
    final desc = await _rc.createDHTRecord(
      cryptoKindVLD0,
      DHTSchema.dflt(oCnt: invite.slots),
    );
    final c =
        Conversation(
            name: name,
            id: invite.id,
            record: desc.key.toString(),
            writer: desc.ownerKeyPair!.toString(),
            side: 1,
            identity: (await Veilid.instance.generateKeyPair(cryptoKindVLD0))
                .toString(),
            peerIdentity: invite.identity,
            slots: invite.slots,
          )
          ..proto = 2
          ..peerRecord = invite.record
          ..helloWriter = invite.writer
          ..inviteSecret = base64.encode(invite.secret);
    if (await _headerUnsigned(c, header) != null) {
      await _dropRecord(c.record);
      await refuse(useless);
    }
    _opened.add(invite.record);
    // From here on we can write: they follow once they read our header
    await _startSession(c, offer, after: header.epoch);
    c.created = _nowMs();
    conversations.add(c);
    await _saveProfile();
    notifyListeners();
    await _serial('join ${c.name}', () async {
      await _open(c);
      await _flush(c, 'conversation');
      await _rc.flushDHTRecord(theirs, timeout: const Duration(seconds: 60));
      _log('${c.name}: joined conversation');
    });
  }

  /// Move a conversation out of, or back into, the main list.
  Future<void> setArchived(Conversation c, bool value) async {
    c.archived = value;
    await _saveProfile();
    notifyListeners();
  }

  Future<void> renameContact(Conversation c, String rawName) async {
    final name = rawName.trim();
    if (name == c.name) {
      return;
    }
    _checkNewName(name);
    _log('${c.name}: renamed to $name');
    c.name = name;
    await _saveProfile();
    notifyListeners();
  }

  /// Forget a contact and its messages on this device. The contact is not
  /// told; to them it looks as if we never come online again.
  Future<void> deleteContact(Conversation c) async {
    markRead(c);
    conversations.remove(c);
    c.open = false;
    if (identical(viewing, c)) {
      viewing = null;
    }
    c.ackTimer?.cancel();
    _dropFiles([
      for (final m in c.messages) m.onDisk,
      c.avatar,
      c.chosenAvatar,
    ]);
    await _saveProfile();
    _log('${c.name}: deleted');
    notifyListeners();
    // Queued, so it runs after any work on the record already under way
    await _serial('forget ${c.name}', () async {
      final g = c.group;
      if (g != null && !g.closed && link == Link.online) {
        // Tell the others we are leaving, while the record is still ours
        try {
          g.leaving = true;
          await _writeHeader(c);
          await _rc.flushDHTRecord(c.key, timeout: const Duration(seconds: 30));
        } on Object catch (e) {
          _log('${c.name}: leaving was not announced: $e');
        }
      }
      for (final rec in c.pages.values) {
        await _dropRecord(rec.key);
      }
      for (final head in c.group?.members.keys ?? const <String>[]) {
        // Another group may share the member, but not their head record
        await _dropRecord(head);
      }
      if (c.own && c.peerRecord != null) await _dropRecord(c.peerRecord!);
      await _rc.deleteDHTRecord(c.key);
    });
  }

  void markRead(Conversation c) {
    unawaited(
      _native
          .invokeMethod<void>('cancel', {'id': c.notificationId})
          .catchError((Object _) {}),
    );
    if (c.unread != 0) {
      c.unread = 0;
      unawaited(_saveProfile());
      notifyListeners();
    }
  }

  // ------------------------------------------------------------ messaging

  Future<void> _deliver(Conversation c, WireMessage read, String path) async {
    var msg = read;
    final seq = msg.seq;
    if (c.seen(seq)) {
      return;
    }
    c.markSeen(seq);
    c.tidyKeys();
    // A deletion, a profile or a word about the relay can be inside the
    // extra layer: it is then taken as if it had been asked for outside
    ExtraInner? opened;
    if (msg.extra case final x?
        when msg.delete == null &&
            msg.relay == null &&
            msg.profile == null &&
            msg.ctl == null) {
      try {
        opened = await _openExtra(c, seq, x);
        final inside = opened.controlMessage(ts: msg.ts, now: _nowMs());
        if (inside != null) msg = inside;
      } on WireError catch (e) {
        _log('${c.name}: #$seq asks for something that makes no sense: $e');
        await _saveProfile();
        return;
      } on Object catch (_) {
        // Said below, where the message is shown as one that was not opened
      }
    }
    _scheduleAck(c);
    if (msg.unusable case final why?) {
      _log('${c.name}: #$seq asks for something that makes no sense: $why');
      await _saveProfile();
      return;
    }
    if (msg.delete case final del?) {
      _forgetTheirs(c, del, null);
      await _saveProfile();
      notifyListeners();
      return;
    }
    if (msg.relay case final relay?) {
      await _takeRelay(c, relay);
      return;
    }
    if (msg.profile case final profile?) {
      await _saveProfile();
      // Not awaited: fetching a picture must not hold up the messages.
      // One at a time for a contact, and of several that wait only the
      // newest: a run of profiles costs one fetch, not one each.
      final turn = _profileTurn[c] = (_profileTurn[c] ?? 0) + 1;
      _profileTaking[c] = (_profileTaking[c] ?? Future.value()).then((_) async {
        if (_profileTurn[c] != turn) return;
        try {
          await _takeProfile(c, profile);
        } on Object catch (e) {
          _log('${c.name}: their profile was not taken: $e');
        }
      });
      return;
    }
    final ts = msg.ts;
    final lag = _nowMs() - ts;
    final ctl = msg.ctl;
    String? invite;
    if (ctl is GroupInvitation) {
      // Nothing is made of a group until the user says so: the invitation
      // is noted, and shown with the question
      if (_isOurs(ctl.head)) {
        _log('${c.name}: #$seq invites to a group at one of our own records');
        await _saveProfile();
        return;
      }
      final joined = conversations
          .where((o) => o.id == ctl.gid && o.isGroup && !o.outdated)
          .firstOrNull
          ?.group;
      if (joined != null && !joined.closed) {
        // Said again while we joined: they write elsewhere by now
        for (final m in joined.members.values) {
          if (m.via == c.id && m.public == ctl.by && m.head != ctl.head) {
            m.elsewhere = ctl.head;
          }
        }
      }
      c.addInvite(
        GroupInvite(
          gid: ctl.gid,
          title: ctl.title,
          creator: ctl.creator,
          by: ctl.by,
          head: ctl.head,
          slots: ctl.slots,
          seq: seq,
          ts: ts,
        ),
      );
      invite = ctl.gid;
    } else if (ctl != null) {
      // Queued, not awaited: this already runs inside the queue
      unawaited(_serial('group message', () => _handleCtl(c, ctl)));
      await _saveProfile();
      return;
    }
    var text = ctl is GroupInvitation ? ctl.title : msg.text;
    var media = ctl == null ? msg.media : null;
    String? extra;
    // An answer or a reaction is said inside the extra layer when the
    // message has one
    // An invitation is that and nothing else, whatever came with it
    var reply = invite == null ? msg.reply : null;
    var reaction = invite == null ? msg.reaction : null;
    var reacts = invite == null && msg.reacts;
    if (ctl == null) {
      final x = msg.extra;
      if (x != null) {
        try {
          final inner = opened ?? await _openExtra(c, seq, x);
          text = inner.text;
          media = inner.media;
          reply = inner.reply;
          reaction = inner.reaction;
          reacts = inner.reaction != null;
          extra = x.kind;
        } on Object catch (e) {
          _log('${c.name}: #$seq extra encryption not opened: $e');
          text = '';
          media = null;
          reply = null;
          reaction = null;
          reacts = false;
          // They turned the layer on and we have not, or not the same one:
          // that is something to finish here, not a damaged message
          extra = x.kind != c.extraKind || !extraReady(c) ? 'notset' : 'failed';
        }
      } else if (reacts) {
        if (c.extraKind != null) {
          // Like a message, a reaction is only taken inside the layer
          _log('${c.name}: #$seq is a reaction outside the extra encryption');
          await _saveProfile();
          return;
        }
      } else if (text.isEmpty && media == null) {
        // Sent in place of a message whose extra encryption failed, so that
        // nothing left the sender unprotected: nothing to show
        await _saveProfile();
        return;
      } else if (c.extraKind != null) {
        // Public keys for the layer are the one thing that travels outside
        // it: a message that is a key and nothing else, which is shown as
        // "a public key" and not as words. Anything else carries the
        // warning.
        if (media == null && keyMessage(text) != null) {
          reply = null;
        } else {
          extra = 'missing';
        }
      }
    }
    if (invite == null && text.startsWith(callPrefix)) {
      // With the extra layer on, a call that came outside it is not taken
      final v = extra == null || extra == c.extraKind ? callParse(text) : null;
      if (v != null) {
        await _takeCall(c, v, ts);
      }
      await _saveProfile();
      notifyListeners();
      return;
    }
    if (reacts) {
      _reacted(c, reaction, null);
      await _saveProfile();
      notifyListeners();
      return;
    }
    c.messages.add(
      ChatMessage(
        mine: false,
        seq: seq,
        ts: ts,
        text: text,
        info: 'via $path, $lag ms',
        media: media,
        extra: extra,
        reply: c.readRef(reply),
        invite: invite,
      ),
    );
    _autoFetch(c.messages.last);
    if (unarchiveOnMessage) {
      c.archived = false;
    }
    if (!identical(viewing, c) || !inForeground) {
      c.unread++;
    }
    if (!inForeground) {
      unawaited(
        _native
            .invokeMethod<void>('notify', {
              'id': c.notificationId,
              'title': _noticeTitle(c),
              'body': _notice(c.messages.last.summary),
            })
            .catchError((Object _) {}),
      );
    }
    _log('${c.name}: received #$seq via $path, $lag ms after sending');
    await _saveProfile();
    notifyListeners();
  }

  /// For tests: take [message] as contact [c] wrote it, as if it had just
  /// been decrypted, and wait for what that sets off.
  @visibleForTesting
  Future<void> receive(Conversation c, Map<String, dynamic> message) async {
    await _deliver(c, WireMessage.parse(message, now: _nowMs()), 'test');
    await _serial('test', () async {});
  }

  /// For tests: take [message] as member [m] of group [c] wrote it, as if
  /// it had just been read from their record and opened.
  @visibleForTesting
  Future<void> receiveFrom(
    Conversation c,
    GroupMember m,
    Map<String, dynamic> message,
  ) => _deliverGroup(c, m, WireMessage.parse(message, now: _nowMs()));

  /// For tests: run on [net] in place of a network, with Veilid's own [cs],
  /// and keep the profile in [dir].
  @visibleForTesting
  void runOn(VeilidRoutingContext net, VeilidCryptoSystem cs, Directory dir) {
    _rc = net;
    _cs = cs;
    _profileFile = File('${dir.path}/profile.json');
    _sealedFile = File('${dir.path}/profile.bin');
    _mediaDir = Directory('${dir.path}/media');
    phase = EnginePhase.ready;
  }

  /// For tests: open what is not open, read what the contacts wrote, and
  /// wait for all that was under way
  @visibleForTesting
  Future<void> catchUp() async {
    for (final c in conversations) {
      await _serial('test', () => c.open ? _sync(c) : _open(c));
    }
    await _serial('test', () async {});
  }

  /// How old our keys in a group get once they were used:
  /// whoever copied a phone's keys can read no further than that. Changed
  /// only by tests.
  @visibleForTesting
  int epochAge = 24 * 3600 * 1000;

  /// How old the one-time keys we publish in a group get once used, and how
  /// long they are kept after that for what is on its way
  static const _offerAge = 3600 * 1000;

  /// For tests: read one conversation and nothing else
  @visibleForTesting
  Future<void> syncOnly(Conversation c) => _serial('test', () => _sync(c));

  @visibleForTesting
  Future<void> sendControl(Conversation c, Map<String, dynamic> ctl) =>
      _post(c, '', ctl: ctl);

  @visibleForTesting
  Future<(Map<String, dynamic>, Object)> backupForTests() =>
      _backupContent(withMedia: false);

  /// For tests: go on from the profile as a backup holds it, or as it was
  /// last saved
  @visibleForTesting
  Future<void> startAgain({
    required bool fromBackup,
    Map<String, dynamic>? profile,
  }) async {
    profile ??= (await _backupContent(withMedia: false)).$1;
    _applyProfile(
      fromBackup
          ? profile
          : jsonDecode(await _profileFile.readAsString())
                as Map<String, dynamic>,
    );
    for (final c in conversations) {
      c.restored = fromBackup;
    }
  }

  /// Tell the contact how far we have read, shortly after receiving directly.
  void _scheduleAck(Conversation c) {
    if (c.ackTimer != null || c.isGroup || hidePresence) {
      return;
    }
    c.ackTimer = Timer(const Duration(seconds: 3), () {
      c.ackTimer = null;
      _serial('confirm ${c.name}', () async {
        if (c.open && !_suspended && c.seenFloor != c.ackSent) {
          await _writeHeader(c);
        }
      });
    });
  }

  String _freeName(String wanted) {
    bool taken(String n) => conversations.any((c) => c.name == n);
    if (!taken(wanted)) {
      return wanted;
    }
    for (var i = 2; ; i++) {
      if (!taken('$wanted-$i')) {
        return '$wanted-$i';
      }
    }
  }

  /// A group invitation, or the reply to one, arrived from contact [c].
  Future<void> _handleCtl(Conversation c, GroupCtl ctl) async {
    final gid = ctl.gid;
    try {
      switch (ctl) {
        case GroupInvitation():
          // Noted where it arrived, to be answered by the user: see
          // [joinGroup]
          break;
        case GroupJoin():
          final g = conversations
              .where((o) => o.id == gid && o.isGroup && !o.outdated)
              .firstOrNull;
          final group = g?.group;
          if (g == null || group == null || group.closed || !group.isAdmin) {
            return;
          }
          if (!group.invited.containsKey(c.id)) {
            _log(
              '${g.name}: ignored a reply from ${c.name}, who was not invited',
            );
            return;
          }
          // The record and the key they say are theirs: not ours, and not
          // somebody's who is or was in this group. Taken as it comes, a
          // reply could put its sender in another member's place.
          final tag = memberTag(ctl.public);
          if (_isOurs(ctl.head) ||
              group.reads(ctl.head) ||
              tag == group.me ||
              group.withTag(tag) != null ||
              group.roster!.isGone(tag)) {
            _log(
              '${g.name}: ignored a reply from ${c.name}: the record or the '
              'key in it is already in use',
            );
            return;
          }
          group.invited.remove(c.id);
          final m = GroupMember(
            head: ctl.head,
            public: ctl.public,
            name: group.label(c.name),
            via: c.id,
          );
          await _declare(
            g,
            'add',
            public: ctl.public,
            head: ctl.head,
            name: publishedName(m),
          );
          group.members[m.head] = m;
          await _saveProfile();
          notifyListeners();
          _log('${g.name}: ${c.name} joined');
          await _sync(g);
        case GroupOther():
          break;
      }
    } on Object catch (e) {
      _log('${c.name}: group message not handled: $e');
    }
  }

  /// Whether [m], in the conversation with contact [c], is an invitation
  /// to a group that can still be answered: it waits, and no group with
  /// its id is on this phone.
  bool invitationOpen(Conversation c, ChatMessage m) =>
      c.invitationOpen(m) && !conversations.any((o) => o.id == m.invite);

  /// Join the group that contact [c] invited to: only now is anything
  /// made for it. Returns what stands in the way, or null.
  Future<String?> joinGroup(Conversation c, String gid) async {
    final invite = c.invites[gid];
    if (invite == null) return 'This invitation is no longer open';
    final had = conversations.where((o) => o.id == gid).firstOrNull;
    if (had != null) {
      if (had.isGroup && !had.group!.closed) {
        c.invites.remove(gid);
        await _saveProfile();
        notifyListeners();
        return 'You are already in this group';
      }
      return 'This group is still on this phone from before. Delete it '
          'there, then join again.';
    }
    if (phase != EnginePhase.ready ||
        link != Link.online ||
        offline ||
        meteredHold) {
      return 'Connect first to join the group';
    }
    if (!c.open || !c.ready) {
      return '${c.name} cannot be reached right now';
    }
    String? problem;
    await _serial('join group', () async {
      // Asked twice, or answered meanwhile
      if (!identical(c.invites[gid], invite) ||
          conversations.any((o) => o.id == gid)) {
        return;
      }
      try {
        final desc = await _rc.createDHTRecord(
          cryptoKindVLD0,
          DHTSchema.dflt(oCnt: invite.slots),
        );
        final pair = await Veilid.instance.generateKeyPair(cryptoKindVLD0);
        final group = GroupState(title: invite.title)
          ..pair = pair.toString()
          ..roster = Roster(gid, invite.creator);
        // The list comes from them, once they have let us in
        group.members[invite.head] = GroupMember(
          head: invite.head,
          public: invite.by,
          name: group.label(c.name),
          via: c.id,
        );
        final g = Conversation(
          name: _freeName(invite.title),
          id: gid,
          record: desc.key.toString(),
          writer: desc.ownerKeyPair!.toString(),
          side: 0,
          identity: '',
          slots: invite.slots,
          group: group,
        )..open = true;
        g.created = _nowMs();
        conversations.add(g);
        c.invites.remove(gid);
        await _saveProfile();
        notifyListeners();
        // First our offer, so that whoever invited us can seal keys to it
        await _tend(g);
        await _flush(g, 'group');
        _log('${g.name}: joined the group, invited by ${c.name}');
        unawaited(
          _post(
            c,
            '',
            ctl: {
              't': 'join',
              'gid': gid,
              'head': g.record,
              'i': pair.key.toString(),
            },
          ),
        );
        await _sync(g);
      } on Object catch (e) {
        _log('${c.name}: could not join the group: $e');
        if (!conversations.any((o) => o.id == gid)) {
          problem = 'The group could not be joined. Try again.';
        }
      }
    });
    return problem;
  }

  /// Say no to an invitation to a group. Nothing was made for it, and the
  /// contact is not told: to them it stays an invitation not yet answered.
  Future<void> declineGroup(Conversation c, String gid) async {
    if (c.invites.remove(gid) == null) return;
    _log('${c.name}: an invitation to a group was declined');
    await _saveProfile();
    notifyListeners();
  }

  /// The most people a group is offered to: what fits in a member's record
  static const maxPeople = 32;

  /// Say something about the group's members, signed with our key there
  Future<void> _declare(
    Conversation c,
    String kind, {
    String public = '',
    String? head,
    String subject = '',
    int upTo = 0,
    String name = '',
  }) async {
    final g = c.group!;
    final roster = g.roster!;
    final own = KeyPair.fromString(g.pair!);
    final s = Statement(
      author: g.me,
      kind: kind,
      count: roster.nextCount(g.me, _nowMs()),
      public: public,
      head: kind == 'add' ? head ?? c.record : '',
      subject: subject,
      upTo: upTo,
      name: cleanName(name, max: maxMemberNameLength),
    );
    final sig = await _cs.sign(own.key, own.secret, utf8.encode(s.text(c.id)));
    roster.say(s.signed(base64.encode(sig.value.toBytes())));
    g.stale = true;
  }

  Future<bool> _verify(String public, String text, String signature) async {
    try {
      if (!isPublicKey(public)) return false;
      return await _cs.verify(
        PublicKey.fromString(public),
        utf8.encode(text),
        Signature(
          kind: cryptoKindVLD0,
          value: BareSignature.fromBytes(base64.decode(signature)),
        ),
      );
    } on Object catch (_) {
      return false;
    }
  }

  /// Create a group and invite [contacts] to it over their conversations.
  Future<Conversation> createGroup(
    String rawName,
    List<Conversation> contacts,
  ) async {
    final name = rawName.trim();
    if (name.isEmpty) {
      throw const FormatException('Enter a name for the group');
    }
    _checkNewName(name);
    if (phase != EnginePhase.ready) {
      throw const FormatException('Connect before creating a group');
    }
    final desc = await _rc.createDHTRecord(
      cryptoKindVLD0,
      DHTSchema.dflt(oCnt: _groupSlots),
    );
    final rng = Random.secure();
    final id = base64Url
        .encode(List.generate(12, (_) => rng.nextInt(256)))
        .replaceAll('=', '');
    final pair = await Veilid.instance.generateKeyPair(cryptoKindVLD0);
    final g = Conversation(
      name: name,
      id: id,
      record: desc.key.toString(),
      writer: desc.ownerKeyPair!.toString(),
      side: 0,
      identity: '',
      slots: _groupSlots,
      group: GroupState(title: name)
        ..pair = pair.toString()
        ..roster = Roster(id, pair.key.toString()),
    )..open = true;
    g.created = _nowMs();
    await _declare(g, 'add', public: pair.key.toString(), name: myName);
    conversations.add(g);
    await _saveProfile();
    notifyListeners();
    await _serial('publish ${g.name}', () => _tend(g));
    for (final c in contacts) {
      await inviteToGroup(g, c);
    }
    return g;
  }

  /// Admins only: invite a contact to a group. With [again], send the
  /// invitation of someone already invited once more, as the group is now,
  /// without a second notice in the conversation.
  Future<void> inviteToGroup(
    Conversation g,
    Conversation c, {
    bool again = false,
  }) async {
    final group = g.group!;
    if (!group.isAdmin || group.closed) return;
    if (phase != EnginePhase.ready) {
      throw const FormatException('Connect before inviting someone');
    }
    if (!again && group.members.length + group.invited.length >= maxPeople) {
      throw const FormatException('A group holds $maxPeople people at most');
    }
    if (!c.open || offline || meteredHold) {
      throw FormatException('${c.name} cannot be reached right now');
    }
    group.invited[c.id] = c.name;
    await _saveProfile();
    notifyListeners();
    await _post(
      c,
      '',
      ctl: {
        't': 'invite',
        'gid': g.id,
        'name': group.title,
        'creator': group.roster!.creator,
        'by': KeyPair.fromString(group.pair!).key.toString(),
        'head': g.record,
        'slots': g.slots,
      },
      shown: group.title,
      invite: g.id,
      hidden: again,
    );
  }

  Future<void> _deliverGroup(
    Conversation c,
    GroupMember m,
    WireMessage msg,
  ) async {
    final seq = msg.seq;
    if (m.seen(seq)) {
      return;
    }
    m.markSeen(seq);
    if (msg.unusable case final why?) {
      _log('${c.name}: #$seq from ${m.name} makes no sense: $why');
      await _saveProfile();
      return;
    }
    if (msg.delete case final del?) {
      _forgetTheirs(c, del, m);
      await _saveProfile();
      notifyListeners();
      return;
    }
    if (msg.reacts) {
      _reacted(c, msg.reaction, m);
      await _saveProfile();
      notifyListeners();
      return;
    }
    final ts = msg.ts;
    final lag = _nowMs() - ts;
    final text = msg.text;
    if (text.isEmpty && msg.media == null) {
      // Nothing said and nothing sent: nothing to show
      await _saveProfile();
      return;
    }
    c.messages.add(
      ChatMessage(
        mine: false,
        seq: seq,
        ts: ts,
        text: text,
        info: 'via dht, $lag ms',
        from: m.name,
        by: m.tag,
        media: msg.media,
        reply: c.readRef(msg.reply),
      ),
    );
    _autoFetch(c.messages.last);
    if (unarchiveOnMessage) {
      c.archived = false;
    }
    if (!identical(viewing, c) || !inForeground) {
      c.unread++;
    }
    if (!inForeground) {
      unawaited(
        _native
            .invokeMethod<void>('notify', {
              'id': c.notificationId,
              'title': _noticeTitle(c),
              'body': _notice('${m.name}: ${c.messages.last.summary}'),
            })
            .catchError((Object _) {}),
      );
    }
    _log('${c.name}: received #$seq from ${m.name}, $lag ms after sending');
    await _saveProfile();
    notifyListeners();
  }

  /// Read every other member's record: from each what they say of the list
  /// of members, their keys, and the messages we lack. Then see to our own.
  Future<void> _syncGroup(Conversation c) async {
    final g = c.group!;
    if (g.closed || g.roster == null) return;
    final queue = [
      for (final m in g.members.values)
        if (!m.left) m.tag,
    ];
    for (var i = 0; i < queue.length; i++) {
      final m = g.withTag(queue[i]);
      if (m == null) continue;
      final found = await _syncMember(c, m);
      if (g.closed) return;
      // Those we have just heard of, and one who goes on elsewhere
      queue.addAll(found);
      if (queue.length > 4 * maxMembers) break;
    }
    await _tend(c);
  }

  /// Read one member's record. Returns the tags of those to read next.
  Future<List<String>> _syncMember(Conversation c, GroupMember m) async {
    final g = c.group!;
    final keys = g.keys;
    if (await _ensureOpen(m.head)) {
      if (!await _rc.watchDHTValues(m.key)) {
        _log('${c.name}: a member could not be watched; relying on polling');
      }
    }
    final value = await _retry(
      'read member header',
      () => _rc.getDHTValue(m.key, 0, forceRefresh: true),
    );
    if (value == null) return const [];
    final GroupHeader header;
    try {
      header = GroupHeader.parse(
        value.data,
        per: c.ring,
        sent: c.nextSeq - 1,
        me: g.me,
        ours: _isOurs,
      );
      if (!await _headerIsBy(c, m.head, m.public!, header)) {
        throw const WireError('it is not signed with their key');
      }
      if (header.count < m.headerCount) {
        throw const WireError('it is older than one already read');
      }
      _headerProblems.remove(m.head);
    } on WireError catch (e) {
      _badHeader(c, m.head, e);
      return const [];
    }
    m
      ..headerCount = header.count
      ..got = header.got;
    if (header.gone.contains(g.me) && g.roster!.isAdmin(m.tag)) {
      await _removed(c);
      return const [];
    }
    if (header.offer case final id? when id != m.offerId) {
      final data = await _retry(
        'read group keys',
        () => _rc.getDHTValue(m.key, groupOfferSlot, forceRefresh: true),
      );
      try {
        final offer = data == null ? null : groupOfferOf(data.data);
        if (offer != null && offerId(offer) == id) {
          m
            ..offer = offer
            ..offerId = id;
        }
      } on WireError catch (e) {
        _badHeader(c, m.head, e);
      }
    }
    await _takeBoxes(c, m, header);
    final next = <String>[];
    GroupPrivate? private;
    if (header.sealed case final sealed?) {
      try {
        final plain = await _openOfMember(
          c,
          'head',
          m,
          header.epoch,
          header.nonce!,
          sealed,
        );
        if (plain != null) private = GroupPrivate.decode(plain);
        if (private != null) {
          next.addAll(await _takeList(c, m, header.epoch, private));
        }
      } on Object catch (e) {
        _log('${c.name}: the list of ${m.name} was not taken: $e');
      }
    }
    if (g.closed || g.members[m.head] != m) return next;
    if (header.over && private == null) {
      // They went on without having given us the keys to see where: another
      // member's word has to do
      final to = m.elsewhere;
      final tried = header.boxes == null || m.tried == header.boxes!.hash;
      if (to != null && tried && await _goTo(c, m, to)) next.add(m.tag);
      return next;
    }

    // A record the member moved to starts at the number they had reached
    m.raiseSeen(header.first - 1);
    if (header.ack > m.acked) {
      m.acked = header.ack;
      notifyListeners();
    }
    if (!keys.reads(m.tag)) return next;
    // What their records no longer keep is given up, by arithmetic; what is
    // left to fetch is no more than those records can hold
    var lost = m.skipLost(header, c.ring);
    var unread = 0;
    var waiting = false;
    final wanted = m.missing(header, c.ring);
    for (var b = 0; b < wanted.length; b += _fetchBatch) {
      final batch = wanted.sublist(b, min(b + _fetchBatch, wanted.length));
      final got = await _fetch(m.key, c.ringBase(0), c.ring, header, batch);
      for (var j = 0; j < batch.length; j++) {
        final v = got[j];
        if (v == null) continue;
        try {
          final sealed = GroupMessage.decode(v.data);
          switch (keys.standing(m.tag, sealed.epoch)) {
            case EpochStanding.ahead:
              // Its keys are on their way: it is read when they are here
              waiting = true;
            case EpochStanding.missed:
              m.markSeen(batch[j]);
              unread++;
            case EpochStanding.here:
              final msg = await _groupMessage(c, m, batch[j], sealed);
              if (msg.seq == batch[j]) await _deliverGroup(c, m, msg);
          }
        } on Object catch (e) {
          _log('${c.name}: unreadable message #${batch[j]}: $e');
        }
      }
    }
    if (unread > 0) {
      _log('${c.name}: no keys for $unread messages from ${m.name}');
      _unreadable(c, m);
      await _saveProfile();
      notifyListeners();
    }
    keys.tidy(m.tag, m.seenFloor);
    lost += m.skipLost(header, c.ring);
    if (lost > 0) {
      _log(
        '${c.name}: $lost older messages from ${m.name} are no longer available',
      );
      await _saveProfile();
    }
    if (header.left && !waiting && !m.left) {
      // After their last messages, which were just read
      m.left = true;
      _event(c, '${m.name} left the group');
      _log('${c.name}: ${m.name} left');
      await _saveProfile();
      notifyListeners();
    }
    if (header.over && !waiting) {
      // Only once their old record is read to its end, or what is missing
      // there has had time to turn up
      final since = m.overSince ??= _nowMs();
      final to = private?.to;
      if (to != null &&
          (m.missing(header, c.ring).isEmpty || _nowMs() - since > 600000)) {
        if (await _goTo(c, m, to)) next.add(m.tag);
      }
    }
    return next;
  }

  /// Read [m]'s further messages in the record [to]
  Future<bool> _goTo(Conversation c, GroupMember m, String to) async {
    final g = c.group!;
    if (_isOurs(to) || g.reads(to) || g.members[m.head] != m) return false;
    g.members
      ..remove(m.head)
      ..[to] = m.at(to);
    g.stale = true;
    _log('${c.name}: ${m.name} goes on in a new record');
    await _saveProfile();
    await _dropRecord(m.head);
    return true;
  }

  /// Open the boxes a member has for us, if they have newer keys than we
  Future<void> _takeBoxes(
    Conversation c,
    GroupMember m,
    GroupHeader header,
  ) async {
    final g = c.group!;
    final ref = header.boxes;
    if (ref == null ||
        (g.keys.got[m.tag] ?? 0) >= header.epoch ||
        m.tried == ref.hash) {
      return;
    }
    final data = await _readParts(m.key, groupBoxSlot, ref);
    if (data == null) return;
    int? start;
    try {
      final parcels = groupBoxesFor(g.me, data);
      start = await c.withKeys(
        () => g.keys.open(
          _ratchet,
          gid: c.id,
          me: g.me,
          writer: m.tag,
          parcels: parcels,
        ),
      );
    } on WireError catch (e) {
      _badHeader(c, m.head, e);
    }
    if (start == null) {
      m.tried = ref.hash;
      return;
    }
    if (start > m.seenFloor + 1) {
      // From before we were given keys. After a backup was restored, some
      // of it may have been for us
      if (g.keys.lost) _unreadable(c, m);
      m.raiseSeen(start - 1);
    }
    _log('${c.name}: new keys from ${m.name}');
    g.stale = true;
    await _saveProfile();
    notifyListeners();
  }

  /// Take in the list of members as [m] has it. Returns the tags of those
  /// who are new.
  Future<List<String>> _takeList(
    Conversation c,
    GroupMember m,
    int epoch,
    GroupPrivate private,
  ) async {
    final g = c.group!;
    final ref = private.list;
    final digest = private.digest;
    if (ref == null ||
        digest == null ||
        digest == m.listed ||
        digest == g.roster!.digest(g.headsWith(c.record))) {
      return const [];
    }
    final data = await _readParts(m.key, groupListSlot, ref);
    if (data == null || data.length < 24) return const [];
    final plain = await _openOfMember(
      c,
      'list',
      m,
      epoch,
      data.sublist(0, 24),
      data.sublist(24),
    );
    if (plain == null) return const [];
    final (said, heads) = groupListOf(plain);
    if (await g.roster!.merge([
      for (final s in said) ?Statement.of(s),
    ], _verify)) {
      g.stale = true;
    }
    m.listed = digest;
    return _followList(c, heads);
  }

  /// Make the members the ones the statements lead to. [heads] says where
  /// they write, as another member has it. Returns the tags of those who are
  /// new.
  Future<List<String>> _followList(
    Conversation c,
    Map<String, String> heads,
  ) async {
    final g = c.group!;
    final roster = g.roster!;
    if (roster.isGone(g.me)) {
      await _removed(c);
      return const [];
    }
    final listed = roster.members;
    final news = <String>[];
    for (final m in g.members.values.toList()) {
      if (listed.containsKey(m.tag)) {
        if (heads[m.tag] case final head? when head != m.head) {
          m.elsewhere = head;
        }
        continue;
      }
      // Whoever invited us is not on any list before we have theirs
      if (!roster.isGone(m.tag)) continue;
      g.members.remove(m.head);
      g.keys.forget(m.tag);
      if (!m.left) _event(c, '${m.name} was removed from the group');
      _log('${c.name}: ${m.name} was removed');
      await _dropRecord(m.head);
    }
    for (final MapEntry(key: tag, value: who) in listed.entries) {
      if (tag == g.me || g.withTag(tag) != null) continue;
      final head = heads[tag] ?? who.head;
      if (!isPublicKey(who.public) ||
          !isRecordKey(head) ||
          _isOurs(head) ||
          g.reads(head) ||
          g.members.length >= maxMembers) {
        continue;
      }
      g.members[head] = GroupMember(
        head: head,
        public: who.public,
        name: g.label(who.name),
      );
      news.add(tag);
      _log('${c.name}: ${who.name} is in the group');
    }
    await _saveProfile();
    notifyListeners();
    return news;
  }

  Future<void> _removed(Conversation c) async {
    c.group!.closed = true;
    _event(c, 'You were removed from the group', quiet: false);
    _log('${c.name}: we were removed from the group');
    await _saveProfile();
    notifyListeners();
  }

  /// See to our own side of a group: our keys, who has them, and whether we
  /// have to go on in a new record because somebody is gone. Publish what
  /// changed.
  Future<void> _tend(Conversation c) async {
    final g = c.group!;
    final roster = g.roster!;
    if (g.closed || g.leaving) return;
    final now = _nowMs();
    final keys = g.keys;
    final listed = roster.members;
    // Until whoever invited us has let us in, there is nobody to write to
    final isIn = listed.containsKey(g.me);
    if (g.isAdmin) await _refreshNames(c, listed);
    final readers = <String, ReaderState>{
      for (final m in g.members.values)
        if (!m.left && listed.containsKey(m.tag))
          m.tag: (offer: m.offer, got: m.got),
    };
    g.gone.addAll(keys.readers.where((t) => !readers.containsKey(t)));
    final could = keys.canWrite;
    final changed = await c.withKeys(() async {
      var changed = await keys.renewOffer(
        _ratchet,
        now,
        now - min(epochAge, _offerAge),
      );
      if (!isIn) return changed;
      if (!keys.canWrite ||
          keys.worn(now - epochAge) ||
          keys.readers.any((t) => !readers.containsKey(t))) {
        keys.begin(
          await _cs.randomBytes(64),
          now: now,
          next: c.unsealed.fold(c.nextSeq, min),
        );
        changed = true;
      }
      return await keys.share(
            _ratchet,
            gid: c.id,
            me: g.me,
            readers: readers,
          ) ||
          changed;
    });
    if (changed) await _saveProfile();
    if (g.gone.isNotEmpty) {
      await _moveOn(c);
    } else if (changed || g.stale || !hidePresence && g.acksNow != g.acksSent) {
      await _writeHeader(c);
      if (changed) await _flush(c, 'group');
      await _saveProfile();
    }
    if (!could && keys.canWrite) notifyListeners();
  }

  /// Publish the name a member we invited has chosen since
  Future<void> _refreshNames(Conversation c, Map<String, Listed> listed) async {
    final g = c.group!;
    for (final m in g.members.values.toList()) {
      final said = listed[m.tag];
      if (said == null || said.by != g.me || m.via == null) continue;
      final name = publishedName(m);
      if (name != said.name) {
        await _declare(c, 'add', public: m.public!, head: m.head, name: name);
      }
    }
  }

  /// Go on in a new record, which those who are gone never learn. The old
  /// one says where, sealed with keys they were not given. Nobody else has
  /// to be there for it: each of the others does the same.
  Future<void> _moveOn(Conversation c) async {
    final g = c.group!;
    if (link != Link.online || offline || meteredHold) {
      return;
    }
    if (g.next == null) {
      final desc = await _rc.createDHTRecord(
        cryptoKindVLD0,
        DHTSchema.dflt(oCnt: c.slots),
      );
      g.next = (
        record: desc.key.toString(),
        writer: desc.ownerKeyPair!.toString(),
      );
      await _saveProfile();
    }
    final next = g.next!;
    // What is numbered and not stored yet goes to the new record
    final cut = c.unstored.fold(c.nextSeq, min);
    await _writeGroupHeader(c, to: next.record, cut: cut);
    await _flush(c, 'group');
    // Closed after a restart, the app could not write to it otherwise
    await _retry(
      'open record',
      () => _rc.openDHTRecord(
        RecordKey.fromString(next.record),
        writer: KeyPair.fromString(next.writer),
      ),
    );
    c.moveTo(next.record, next.writer);
    g
      ..first = cut
      ..next = null
      ..gone.clear()
      ..wrote.clear();
    _event(c, 'The group moved to new keys');
    _log('${c.name}: went on in a new record');
    await _saveProfile();
    notifyListeners();
    await _writeHeader(c);
    await _flush(c, 'group');
    await _saveProfile();
    if (!g.isAdmin) return;
    // Whoever was invited and has not answered was told of the old record
    for (final id in g.invited.keys.toList()) {
      final conv = conversations
          .where((o) => o.id == id && !o.isGroup)
          .firstOrNull;
      if (conv == null) continue;
      unawaited(
        inviteToGroup(c, conv, again: true).catchError((Object e) {
          _log('${c.name}: ${conv.name} could not be invited again: $e');
        }),
      );
    }
  }

  /// Show once that messages from a member could not be read
  void _unreadable(Conversation c, GroupMember m) {
    final last = c.messages.lastOrNull;
    if (last?.extra == 'unreadable' && last?.by == m.tag) return;
    c.messages.add(
      ChatMessage(
        mine: false,
        seq: 0,
        ts: _nowMs(),
        text: '',
        extra: 'unreadable',
        from: m.name,
        by: m.tag,
      ),
    );
  }

  /// Message [seq] of member [m], decrypted
  Future<WireMessage> _groupMessage(
    Conversation c,
    GroupMember m,
    int seq,
    GroupMessage sealed,
  ) async {
    final plain = await c.withKeys(
      () => c.group!.keys.openMessage(
        _ratchet,
        gid: c.id,
        writer: m.tag,
        seq: seq,
        epoch: sealed.epoch,
        nonce: sealed.nonce,
        body: sealed.body,
      ),
    );
    return WireMessage.parse(decodeObject(plain), now: _nowMs());
  }

  /// Why a contact's header is not to be believed as far as its signature
  /// goes, or null if it is. Taking it moves [Conversation.peerHeaderCount].
  Future<String?> _headerUnsigned(Conversation c, PeerHeader header) async {
    final signature = header.signature;
    final count = header.count;
    if (signature == null || count == null) {
      // No app that makes a record of its own leaves a header unsigned
      return c.own
          ? 'it is not signed'
          : c.peerHeaderCount > 0
          ? 'it is not signed, and theirs have been'
          : null;
    }
    final ok = await _cs.verify(
      PublicKey.fromString(header.id),
      Uint8List.fromList(
        utf8.encode(header.signedText(c.id, c.peerSide, own: c.own)),
      ),
      Signature(
        kind: cryptoKindVLD0,
        value: BareSignature.fromBytes(signature),
      ),
    );
    if (!ok) return 'its signature is not their identity key\'s';
    if (count < c.peerHeaderCount) return 'it is older than one already read';
    if (count > c.peerHeaderCount) {
      c.peerHeaderCount = count;
      unawaited(_saveProfile());
    }
    return null;
  }

  /// The key the invited side's record name is sealed with in its
  /// announcement: between the two identity keys, and not the key messages
  /// are sealed with
  Future<SharedSecret> _helloKey(String identity, String peer) =>
      _cs.generateSharedSecret(
        PublicKey.fromString(peer),
        KeyPair.fromString(identity).secret,
        utf8.encode('kast-hello1'),
      );

  /// The invited side: announce, in the one subkey the invite's key
  /// writes, who we are and where we write. Left alone if it is there
  /// already; written again if someone wrote over it.
  Future<void> _sayHello(Conversation c) async {
    final to = c.inKey!;
    final own = KeyPair.fromString(c.identity);
    final id = own.key.toString();
    try {
      final there = await _rc.getDHTValue(to, c.helloSlot, forceRefresh: true);
      if (there != null && Hello.parse(there.data).id == id) return;
    } on Object catch (_) {
      // Not ours, or nothing that can be read: ours goes over it
    }
    final text = helloText(c.id, id, c.record);
    final signed = Uint8List.fromList(utf8.encode(text));
    final nonce = await _cs.randomNonce();
    final body = await _cs.encryptAead(
      Uint8List.fromList(utf8.encode(c.record)),
      nonce,
      await _helloKey(c.identity, c.peerIdentity!),
      null,
    );
    final mac = await _cs.generateHash(
      helloKeyed(base64.decode(c.inviteSecret!), text),
    );
    final sig = await _cs.sign(own.key, own.secret, signed);
    final hello = Hello.encode(
      id: id,
      nonce: nonce.toBytes(),
      body: body,
      mac: mac.value.toBytes(),
      signature: sig.value.toBytes(),
    );
    // The inviter's record is open with the invite's key to write with
    await _retry(
      'announce',
      () => _setValue(
        to,
        c.helloSlot,
        Uint8List.fromList(utf8.encode(jsonEncode(hello))),
      ),
    );
    _log('${c.name}: announced to the inviter');
  }

  /// The inviter: read the invited side's announcement. Believed only if
  /// keyed with the invite's secret, which a relay that opened the record
  /// for either phone never saw, and signed by the identity it names; the
  /// first such is the contact from then on. Whether there is one.
  Future<bool> _takeHello(Conversation c) async {
    final value = await _retry(
      'read announcement',
      () => _rc.getDHTValue(c.key, c.helloSlot, forceRefresh: true),
    );
    if (value == null) return false;
    final who = '${c.id}/hello';
    try {
      final hello = Hello.parse(value.data);
      final String record;
      try {
        record = Hello.record(
          await _cs.decryptAead(
            hello.body,
            Nonce.fromBytes(hello.nonce),
            await _helloKey(c.identity, hello.id),
            null,
          ),
        );
      } on WireError {
        rethrow;
      } on Object catch (_) {
        throw const WireError('the record it names is not sealed for us');
      }
      if (_isOurs(record) || conversations.any((o) => o.peerRecord == record)) {
        throw const WireError('the record it names is already in use');
      }
      final text = helloText(c.id, hello.id, record);
      final mac = await _cs.generateHash(
        helloKeyed(base64.decode(c.inviteSecret!), text),
      );
      if (!_sameBytes(mac.value.toBytes(), hello.mac)) {
        throw const WireError('it was not made with the invite code');
      }
      final ok = await _cs.verify(
        PublicKey.fromString(hello.id),
        Uint8List.fromList(utf8.encode(text)),
        Signature(
          kind: cryptoKindVLD0,
          value: BareSignature.fromBytes(hello.signature),
        ),
      );
      if (!ok) throw const WireError('it is not signed by whom it names');
      _headerProblems.remove(who);
      c
        ..peerIdentity = hello.id
        ..peerRecord = record;
    } on WireError catch (e) {
      _badHeader(c, who, e);
      return false;
    }
    await _updateSafetyCode(c);
    _log('${c.name}: accepted the invite');
    await _saveProfile();
    notifyListeners();
    _offerHomeRelay();
    await _ensureOpen(c.peerRecord!);
    await _rc.watchDHTValues(c.inKey!);
    // Says whom we took, so that anyone else who holds the code learns it
    // was not them
    await _writeHeader(c);
    return true;
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// Read the peer's side of the record: their route and any messages we lack.
  Future<void> _sync(Conversation c) async {
    if (!c.open) {
      return;
    }
    if (c.isGroup) {
      return _syncGroup(c);
    }
    if (c.own && c.side == 0 && c.peerRecord == null) {
      if (!await _takeHello(c)) return;
    }
    final from = c.inKey!;
    final value = await _retry(
      'read peer header',
      () => _rc.getDHTValue(from, c.headerSlot(c.peerSide), forceRefresh: true),
    );
    if (value == null) {
      // The contact has not accepted the invite yet
      return;
    }
    final PeerHeader header;
    try {
      header = PeerHeader.parse(
        value.data,
        per: c.ring,
        sent: c.nextSeq - 1,
        ours: _isOurs,
      );
      _headerProblems.remove(c.id);
    } on WireError catch (e) {
      // Nothing of it is used: not the route, not what it confirms, not
      // the messages it claims
      _badHeader(c, c.id, e);
      return;
    }
    final peerId = header.id;
    if (c.peerIdentity != null && c.peerIdentity != peerId) {
      if (!c.identityChanged) {
        c.identityChanged = true;
        _log('${c.name}: WARNING: identity changed; ignoring their side');
        notifyListeners();
      }
      return;
    }
    // Their identity key has to have signed it, once they sign at all. An
    // unsigned header is taken only from a contact who never signed one:
    // an app from before signatures.
    final problem = await _headerUnsigned(c, header);
    if (problem != null) {
      _badHeader(c, c.id, WireError(problem));
      return;
    }
    if (c.peerIdentity == null) {
      c.peerIdentity = peerId;
      await _updateSafetyCode(c);
      _log('${c.name}: accepted the invite');
      await _saveProfile();
      notifyListeners();
      _offerHomeRelay();
    }
    if (c.own && c.side == 1 && !c.joined) {
      // Whom the inviter took for the other side: us, or whoever used the
      // invite code before us
      final ours = KeyPair.fromString(c.identity).key.toString();
      if (header.pinned == null) {
        await _sayHello(c);
      } else if (header.pinned == ours) {
        c.joined = true;
        await _saveProfile();
      } else {
        if (!c.inviteTaken) {
          c.inviteTaken = true;
          _log('${c.name}: WARNING: the invite was used by somebody else');
          await _saveProfile();
          notifyListeners();
        }
        return;
      }
    }
    final route = header.route;
    if (route == null) {
      c.peerRouteB64 = null;
      c.peerRoute = null;
    } else if (route != c.peerRouteB64) {
      try {
        c.peerRoute = await _netImportRoute(base64.decode(route));
        c.peerRouteB64 = route;
        _log('${c.name}: route found; direct delivery available');
      } on Object catch (e) {
        _log('${c.name}: could not import route: $e');
      }
    }

    if (header.ack > c.ackedFloor) {
      c.ackedFloor = header.ack;
      notifyListeners();
    }
    if (c.again.isNotEmpty) {
      // What was interrupted before
      await _storeAgain(c);
      await _writeHeader(c);
    }
    await _agreeKeys(c, header);
    if (c.answer != null && c.pastSessions.isEmpty) {
      // They have yet to follow into the session: nothing they wrote so far
      // can be read, and they write it again when they do
      return;
    }
    // What their records no longer keep is given up, by arithmetic; what is
    // left to fetch is no more than those records can hold
    var lost = c.skipLost(header, c.ring);
    final wanted = c.missing(header, c.ring);
    // Fetch a batch at a time in parallel, but deliver in order
    for (var i = 0; i < wanted.length; i += _fetchBatch) {
      final batch = wanted.sublist(i, min(i + _fetchBatch, wanted.length));
      final got = await _fetch(
        from,
        c.ringBase(c.peerSide),
        c.ring,
        header,
        batch,
      );
      for (var j = 0; j < batch.length; j++) {
        await _takeStored(c, batch[j], got[j]);
      }
    }
    lost += c.skipLost(header, c.ring);
    if (lost > 0) {
      _log('${c.name}: $lost older messages are no longer available');
      c.tidyKeys();
      await _saveProfile();
    }
    if (!hidePresence && c.seenFloor != c.ackSent) {
      await _writeHeader(c);
    }
  }

  /// What was last said about a header that could not be used, by
  /// conversation or member record, so that it is said once and not at
  /// every reading
  final Map<String, String> _headerProblems = {};

  void _badHeader(Conversation c, String who, WireError e) {
    if (_headerProblems[who] == e.message) return;
    if (_headerProblems.length > 500) _headerProblems.clear();
    _headerProblems[who] = e.message;
    _log('${c.name}: a header that cannot be right was ignored: ${e.message}');
  }

  /// Open one message read from the peer's side of the record and deliver it.
  Future<void> _takeStored(Conversation c, int seq, ValueData? v) async {
    if (v == null) return;
    try {
      final env = Envelope.decode(v.data);
      // The slot can hold another message; a later sync will retry
      if (env.message.seq != seq || c.seen(seq)) return;
      await _deliver(c, await _unseal(c, env), 'dht');
    } on Object catch (e) {
      // They write it again once they follow into the session we started
      if (c.answer != null) return;
      _log('${c.name}: unreadable message #$seq: $e');
      if (!c.seen(seq)) {
        // Counted as received: a message that can never be read must not be
        // fetched again for ever, nor hold back the ones after it
        c.markSeen(seq);
        c.tidyKeys();
        _scheduleAck(c);
        final last = c.messages.lastOrNull;
        // After a restore there can be many in a row: one word for them all
        if (last == null || last.mine || last.extra != 'unreadable') {
          c.messages.add(
            ChatMessage(
              mine: false,
              seq: seq,
              ts: _nowMs(),
              text: '',
              extra: 'unreadable',
            ),
          );
        }
        await _saveProfile();
        notifyListeners();
      }
    }
  }

  /// How many bytes too long a message is for a conversation; 0 if it fits.
  /// The limit is on the stored, encrypted form, so this works that size out.
  /// With [reply], room is kept for naming the message it answers.
  int excessBytes(Conversation c, String text, {bool reply = false}) {
    final trimmed = text.trim();
    final plain =
        utf8
            .encode(
              jsonEncode({'seq': c.nextSeq, 'ts': _nowMs(), 'text': trimmed}),
            )
            .length +
        (reply ? 48 : 0);
    if (c.isGroup) {
      // Its tag, base64 and what says which key it has
      final stored = 4 * ((plain + 16 + 2) ~/ 3) + groupEnvelopeBytes;
      return max(
        max(0, stored - c.maxValue),
        max(0, utf8.encode(trimmed).length - maxTextBytes),
      );
    }
    // What the extra layer adds: its own tag and base64, a key carried by
    // ML-KEM, or an OpenPGP message with its signature
    final inner = plain + c.id.length + 12;
    final wrapped = switch (c.extraKind) {
      null => plain,
      'psk' => 4 * ((inner + 18) ~/ 3) + 110,
      'mlkem' => 4 * ((inner + 18) ~/ 3) + 110 + 1460,
      _ => 4 * ((inner + 420) ~/ 3) + 160,
    };
    // Encryption tag, base64, then the nonce, signature and JSON around them
    final stored = 4 * ((wrapped + 16 + 2) ~/ 3) + envelopeBytes;
    return max(
      max(0, stored - c.maxValue),
      max(0, utf8.encode(trimmed).length - maxTextBytes),
    );
  }

  /// One web request; the answer's body, if it succeeded.
  Future<Uint8List> _http(
    String method,
    Uri uri, {
    Uint8List? body,
    Map<String, String> headers = const {},
  }) async {
    try {
      return await _httpOnce(method, uri, body: body, headers: headers);
    } on SocketException {
      // A connection that could not be made is worth one more try
      await Future<void>.delayed(const Duration(seconds: 1));
      return _httpOnce(method, uri, body: body, headers: headers);
    }
  }

  Future<Uint8List> _httpOnce(
    String method,
    Uri uri, {
    Uint8List? body,
    Map<String, String> headers = const {},
  }) async {
    final tor = _torFor(uri);
    // Tor may still have to start, which is not the server being slow
    if (tor) await Tor.ensure();
    final client = tor
        ? torClient()
        : (HttpClient()..connectionTimeout = const Duration(seconds: 10));
    try {
      final req = await client.openUrl(method, uri);
      req.followRedirects = false;
      headers.forEach(req.headers.set);
      if (body != null) {
        req.headers.contentType = ContentType.binary;
        req.contentLength = body.length;
        req.add(body);
      }
      final res = await req.close().timeout(const Duration(seconds: 90));
      final out = BytesBuilder(copy: false);
      await for (final chunk in res.timeout(const Duration(seconds: 30))) {
        out.add(chunk);
        if (out.length > maxMediaBytes + 1024) {
          throw const HttpException('answer too large');
        }
      }
      if (res.statusCode ~/ 100 != 2) {
        throw HttpException('the server answered ${res.statusCode}');
      }
      return out.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  /// Copy a picture into the phone's own gallery, under Pictures/Kast.
  Future<bool> savePicture(String path) async {
    try {
      return (await _native.invokeMethod<bool>('saveImage', {'path': path})) ??
          false;
    } on Object catch (e) {
      _log('picture not saved: $e');
      return false;
    }
  }

  // ----------------------------------------------------------- private relay
  /// The conversation a message belongs to
  Conversation? _convOf(ChatMessage m) =>
      conversations.where((c) => c.messages.contains(m)).firstOrNull;

  /// Whether an attachment can be fetched without asking: from the DHT, which
  /// shows our address to nobody in particular, or from the relay both sides
  /// agreed on
  bool _fetchUnasked(ChatMessage m) =>
      m.overVeilid || (m.overRelay && (_convOf(m)?.relayOn ?? false));

  /// Whether requests to the conversation's relay go through our own: so
  /// that a contact's relay sees our relay's address, never this phone's
  /// Whether a contact's relay is reached through ours, so that it never
  /// sees this phone's address. Also while ours is paused: going direct
  /// would give the address away, which is for the user to decide.
  ///
  /// Not when the contact's relay is reached through Tor: Tor hides the
  /// phone's address just as well, and our relay need not be able to
  /// reach a hidden service.
  bool _viaHome(Conversation c) =>
      hasHomeRelay && c.relayUrl != homeRelayUrl && !overTor(c.relayUrl);

  Uri _relayUri(Conversation c, [String rest = '']) {
    final direct = Uri.parse(
      '${c.relayUrl}/c/${relayChannel(c.relaySecret!)}$rest',
    );
    return _viaHome(c)
        ? relayVia(homeRelayUrl!, relayChannel(homeRelaySecret!)!, direct)
        : direct;
  }

  Map<String, String> _relayAuth(Conversation c) => _viaHome(c)
      ? {
          'Authorization': 'Bearer $homeRelaySecret',
          'X-Kast-Auth': 'Bearer ${c.relaySecret}',
        }
      : {'Authorization': 'Bearer ${c.relaySecret}'};

  // -------------------------------------------------------- personal relay

  /// Why a relay that was being set up did not answer, for the user
  String _unreached(Object e, String url) =>
      e is HandshakeException || e is TlsException
      // Plain HTTP is for a relay in the same network or behind Tor. To
      // anywhere else it would send the setup key and the account's secret
      // in the clear, and a failed handshake is just what someone in the
      // middle would cause: never advised for a public address.
      ? isLocalHost(Uri.tryParse(url)?.host ?? '')
            ? 'That relay does not answer over HTTPS. If it speaks plain '
                  'HTTP, put http:// in front of the address.'
            : 'That relay could not be reached securely: its HTTPS '
                  'connection failed. Check the address, and that the '
                  'relay has a valid certificate.'
      : e is SocketException && e.message.contains('Tor')
      ? '${e.message}.'
      : 'Could not reach that relay';

  /// Start using a personal relay: open an account on it, then move this
  /// phone's network connection there. Returns what went wrong, or null.
  Future<String?> setHomeRelay(String address, String setupKey) async {
    final url = relayAddress(address);
    if (url == null) return 'That is not a valid address';
    try {
      final info = jsonDecode(
        utf8.decode(await _http('GET', Uri.parse('$url/'))),
      );
      if (info is! Map || info['kast_relay'] != 1) {
        return 'That address is not a Kast relay';
      }
      if (info['node'] != true) {
        return 'That relay does not run a Veilid node: update it';
      }
    } on Object catch (e) {
      _log('relay $url: $e');
      return _unreached(e, url);
    }
    final secret = hexOf(await _cs.randomBytes(32));
    try {
      await _http(
        'PUT',
        Uri.parse('$url/a/${relayChannel(secret)}'),
        headers: {
          'Authorization': 'Bearer $secret',
          'X-Kast-Setup': setupKey.trim(),
        },
      );
    } on Object catch (e) {
      _log('relay $url: account not opened: $e');
      return '$e'.contains('403')
          ? 'The relay refused: check its setup key'
          : '$e'.contains('507')
          ? 'That relay has no room for another account'
          : 'The relay did not open an account';
    }
    final left = hasHomeRelay ? _leaveHomeRelay() : null;
    homeRelayUrl = url;
    homeRelaySecret = secret;
    offerRelayToAll = false;
    relayPaused = false;
    await _saveProfile();
    _log('personal relay set: ${Uri.parse(url).host}; staying connected to it');
    await _applyBackground();
    await _switchNet();
    await left?.call();
    return null;
  }

  /// Stop using the personal relay and join Veilid from this phone again.
  Future<void> removeHomeRelay() async {
    if (!hasHomeRelay) return;
    final left = _leaveHomeRelay();
    homeRelayUrl = null;
    homeRelaySecret = null;
    homeRelayProblem = null;
    relayPaused = false;
    await _saveProfile();
    _log('personal relay removed');
    await _applyBackground();
    await _switchNet();
    await left();
  }

  /// What must be settled when our relay is no longer ours. Returns the part
  /// to run once the network has been switched: telling contacts needs a
  /// network, and the one we are leaving forgets us as its account goes.
  Future<void> Function() _leaveHomeRelay() {
    final url = homeRelayUrl!;
    final secret = homeRelaySecret!;
    final ours = <Conversation>[];
    final waiting = <Conversation>[];
    for (final c in List.of(conversations)) {
      if (c.relayState == null) continue;
      if (c.relayUrl == url) {
        // The channel is on the relay we are leaving
        ours.add(c);
      } else if (c.relayOn) {
        // Reached through our relay until now. Directly, that relay would
        // see this phone's address: that is for the user to decide.
        c.relayState = 'asked';
        _event(
          c,
          'Without your relay, ${c.relayHost} would see your network '
          'address. Answer in the contact details.',
          quiet: false,
        );
        waiting.add(c);
      }
    }
    return () async {
      for (final c in ours) {
        await stopRelay(c);
      }
      for (final c in waiting) {
        // Their side still shows the relay in use: it is not, until we answer
        unawaited(_post(c, '', relay: {'t': 'hold'}));
      }
      // Best effort: the relay closes what it held open for us
      unawaited(
        _http(
          'DELETE',
          Uri.parse('$url/a/${relayChannel(secret)}'),
          headers: {'Authorization': 'Bearer $secret'},
        ).then((_) {}, onError: (Object _) {}),
      );
    };
  }

  /// Leave one network and join the other, opening every conversation
  /// again there.
  Future<void> _switchNet() => _serial('switch network', () async {
    _pollTimer?.cancel();
    _routeRetry?.cancel();
    _relayRetry?.cancel();
    if (!_suspended) {
      try {
        await _detach();
      } on Object catch (e) {
        _log('leaving the network: $e');
      }
    }
    _ownRoute = null;
    _relayBoot = null;
    _relayFails = 0;
    _opened.clear();
    for (final c in conversations) {
      c
        ..open = false
        ..peerRoute = null
        ..peerRouteB64 = null
        ..peerHeld = false;
    }
    _useNet();
    _suspended = true;
    _setStatus(
      EnginePhase.starting,
      offline || meteredHold
          ? _detachedStatus
          : _wantDetached
          ? 'Disconnected in background'
          : 'Connecting…',
    );
    await _resume();
  });

  final Set<String> _offering = {};

  Future<void> setOfferRelayToAll(bool value) async {
    offerRelayToAll = value;
    await _saveProfile();
    notifyListeners();
    _offerHomeRelay();
  }

  /// If the user chose so, offer our relay to every contact who has none
  /// with us yet, for pictures, files and calls. Each is asked once; a no
  /// is remembered.
  void _offerHomeRelay() {
    final url = homeRelayUrl;
    if (url == null || !offerRelayToAll || link != Link.online) return;
    for (final c in List.of(conversations)) {
      if (c.isGroup ||
          !c.open ||
          !c.ready ||
          c.relayState != null ||
          c.relayRefused ||
          _offering.contains(c.id)) {
        continue;
      }
      _offering.add(c.id);
      unawaited(
        proposeRelay(c, url, home: true).then((problem) {
          _offering.remove(c.id);
          if (problem != null) _log('${c.name}: relay not offered: $problem');
        }),
      );
    }
  }

  /// Offer our relay to a contact who said no before, or whose relay we
  /// stopped. Returns what went wrong, or null.
  Future<String?> offerHomeRelay(Conversation c) async {
    final url = homeRelayUrl;
    if (url == null) return 'Set up a personal relay first';
    c.relayRefused = false;
    return proposeRelay(c, url, home: true);
  }

  /// Propose a relay to a contact: open a channel on it, then tell them its
  /// address and secret. Returns what went wrong, or null.
  Future<String?> proposeRelay(
    Conversation c,
    String address, {
    String setupKey = '',
    bool home = false,
  }) async {
    if (c.isGroup) return 'Relays are for one contact at a time';
    if (link != Link.online) return 'Connect first to propose a relay';
    if (c.relayState != null) return 'There is already a relay with them';
    final url = relayAddress(address);
    if (url == null) return 'That is not a valid address';
    try {
      final info = jsonDecode(
        utf8.decode(await _http('GET', Uri.parse('$url/'))),
      );
      if (info is! Map || info['kast_relay'] != 1) {
        return 'That address is not a Kast relay';
      }
    } on Object catch (e) {
      _log('relay $url: $e');
      return _unreached(e, url);
    }
    final secret = hexOf(await _cs.randomBytes(32));
    try {
      await _http(
        'PUT',
        Uri.parse('$url/c/${relayChannel(secret)}'),
        headers: {
          'Authorization': 'Bearer $secret',
          if (setupKey.trim().isNotEmpty) 'X-Kast-Setup': setupKey.trim(),
          // Our account on our own relay opens channels without its key
          if (home) 'X-Kast-Account': homeRelaySecret!,
        },
      );
    } on Object catch (e) {
      _log('relay $url: channel not opened: $e');
      return '$e'.contains('403')
          ? 'The relay refused: check its setup key'
          : 'The relay did not open a channel';
    }
    if (c.relayState != null) {
      // Their offer arrived while ours was being prepared: theirs stands
      unawaited(
        _http(
          'DELETE',
          Uri.parse('$url/c/${relayChannel(secret)}'),
          headers: {'Authorization': 'Bearer $secret'},
        ).then((_) {}, onError: (Object _) {}),
      );
      return null;
    }
    c
      ..relayUrl = url
      ..relaySecret = secret
      ..relayState = 'offered'
      ..relayHome = home;
    _event(
      c,
      home
          ? 'You offered ${c.name} your relay at ${c.relayHost}'
          : 'You proposed a private relay at ${c.relayHost}',
    );
    await _saveProfile();
    notifyListeners();
    unawaited(
      _post(
        c,
        '',
        relay: {'t': 'offer', 'u': url, 's': secret, if (home) 'h': 1},
      ),
    );
    return null;
  }

  /// Accept or decline the relay a contact proposed.
  Future<void> answerRelay(Conversation c, {required bool accept}) async {
    if (c.relayState != 'asked') return;
    if (accept) {
      c
        ..relayState = 'on'
        ..relayUnasked = false;
      _event(c, 'You accepted the private relay at ${c.relayHost}');
    } else {
      _event(c, 'You declined the private relay');
      _clearRelay(c);
      c.relayRefused = true;
    }
    await _saveProfile();
    notifyListeners();
    unawaited(_post(c, '', relay: {'t': accept ? 'accept' : 'decline'}));
    if (accept) {
      // What arrived while the question was open
      c.messages.toList().forEach(_autoFetch);
    }
  }

  /// Stop using the relay with a contact, and remove the channel from it.
  Future<void> stopRelay(Conversation c) async {
    if (c.relayState == null) return;
    final uri = _relayUri(c);
    final auth = _relayAuth(c);
    _event(c, 'You stopped using the private relay');
    _clearRelay(c);
    c.relayRefused = true;
    await _saveProfile();
    notifyListeners();
    unawaited(_post(c, '', relay: {'t': 'off'}));
    // Best effort: the channel and what it holds go with it
    unawaited(
      _http('DELETE', uri, headers: auth).then((_) {}, onError: (Object _) {}),
    );
  }

  void _clearRelay(Conversation c) {
    c
      ..relayUrl = null
      ..relaySecret = null
      ..relayState = null
      ..relayHome = false
      ..relayUnasked = false;
  }

  /// A contact said something about a private relay.
  Future<void> _takeRelay(Conversation c, RelayCtl ctl) async {
    switch (ctl.type) {
      case 'offer':
        final url = relayAddress(ctl.url ?? '');
        final secret = ctl.secret ?? '';
        if (url == null || relayChannel(secret) == null) return;
        final home = ctl.home;
        if (hasHomeRelay && c.relayState == 'offered' && c.side == 0) {
          // Both offered at once. The inviter's offer stands; they take it.
          return;
        }
        if (c.relayState != null &&
            c.relayUrl == homeRelayUrl &&
            hasHomeRelay) {
          // Ours gives way: remove the channel we opened for it
          unawaited(
            _http(
              'DELETE',
              Uri.parse('${c.relayUrl}/c/${relayChannel(c.relaySecret!)}'),
              headers: {'Authorization': 'Bearer ${c.relaySecret}'},
            ).then((_) {}, onError: (Object _) {}),
          );
        }
        c
          ..relayUrl = url
          ..relaySecret = secret
          ..relayHome = home
          ..relayUnasked = false;
        if (hasHomeRelay && overTor(url)) {
          // Reached through Tor, theirs sees no address of ours: nothing to
          // ask. Through our own relay it would see that relay's address,
          // which at home is the address of the house, and would have our
          // relay connect to a host the contact chose: that is a question.
          c
            ..relayState = 'on'
            ..relayRefused = false
            ..relayUnasked = true;
          _event(
            c,
            'Pictures, files and calls with ${c.name} now go through their '
            'relay at ${c.relayHost}, which this phone reaches over Tor',
          );
          if (_torWanted) _warmTor();
          unawaited(_post(c, '', relay: {'t': 'accept'}));
          c.messages.toList().forEach(_autoFetch);
        } else {
          c.relayState = 'asked';
          _event(
            c,
            home
                ? '${c.name} offers their relay at ${c.relayHost} for '
                      'pictures, files and calls. Answer in the contact details.'
                : '${c.name} proposes a private relay at ${c.relayHost}. '
                      'Answer in the contact details.',
            quiet: false,
          );
        }
      case 'accept' when c.relayState == 'offered':
        c.relayState = 'on';
        _event(c, '${c.name} accepted the private relay');
      case 'hold' when c.relayState == 'on':
        c.relayState = 'offered';
        _event(
          c,
          '${c.name} has to accept the relay again. Until then pictures, '
          'files and calls do not go through it.',
        );
      case 'decline' when c.relayState == 'offered':
        _clearRelay(c);
        c.relayRefused = true;
        _event(c, '${c.name} declined the private relay');
      case 'off' when c.relayState != null:
        _clearRelay(c);
        c.relayRefused = true;
        _event(c, '${c.name} stopped using the private relay');
      default:
        return;
    }
    _log('${c.name}: private relay: ${ctl.type}');
    await _saveProfile();
    notifyListeners();
  }

  /// Keep an encrypted picture in DHT records of its own, cut into values:
  /// one record per megabyte or so. Slow, but it needs no server. Returns
  /// the records' keys and the number of values.
  Future<(List<String>, int)> _dhtPutMedia(Uint8List body) async {
    final count = max(1, (body.length / mediaChunk).ceil());
    final keys = <String>[];
    for (var first = 0; first < count; first += mediaChunks) {
      final parts = min(mediaChunks, count - first);
      final desc = await _retry(
        'create picture record',
        () => _rc.createDHTRecord(cryptoKindVLD0, DHTSchema.dflt(oCnt: parts)),
      );
      final key = desc.key;
      try {
        for (var start = 0; start < parts; start += 16) {
          await Future.wait([
            for (var i = start; i < min(parts, start + 16); i++)
              _retry(
                'store picture',
                () => _rc.setDHTValue(
                  key,
                  i,
                  Uint8List.sublistView(
                    body,
                    (first + i) * mediaChunk,
                    min(body.length, (first + i + 1) * mediaChunk),
                  ),
                ),
              ),
          ]);
        }
        // A write can succeed locally and reach the network later: wait
        // for that, or a reader could find parts missing
        if (!await _rc.flushDHTRecord(
          key,
          timeout: const Duration(seconds: 120),
        )) {
          throw const FormatException('the network did not take every part');
        }
      } finally {
        try {
          await _rc.closeDHTRecord(key);
        } on Object catch (_) {}
      }
      keys.add(key.toString());
    }
    return (keys, count);
  }

  /// Read back a picture kept in DHT records.
  Future<Uint8List> _dhtGetMedia(String address, int count) async {
    final keys = address.split(',');
    if (count < 1 ||
        count > maxMediaBytes ~/ mediaChunk + 1 ||
        keys.length != (count / mediaChunks).ceil()) {
      throw const FormatException('unexpected number of parts');
    }
    final out = BytesBuilder(copy: false);
    for (var r = 0; r < keys.length; r++) {
      final parts = min(mediaChunks, count - r * mediaChunks);
      final record = RecordKey.fromString(keys[r]);
      await _retry('open picture', () => _rc.openDHTRecord(record));
      try {
        final values = await Future.wait([
          for (var i = 0; i < parts; i++)
            _retry(
              'read picture',
              () => _rc.getDHTValue(record, i, forceRefresh: true),
            ),
        ]);
        for (final value in values) {
          if (value == null) {
            throw const FormatException('a part is not on the network');
          }
          out.add(value.data);
        }
      } finally {
        try {
          await _rc.closeDHTRecord(record);
        } on Object catch (_) {}
      }
    }
    return out.takeBytes();
  }

  /// Fetch a received picture straight away only from a server we chose: a
  /// server named by the sender would learn this phone's network address.
  /// Copy a received file to the phone's Downloads, under Kast.
  Future<bool> saveFile(ChatMessage m) async {
    final path = m.file;
    if (path == null) return false;
    try {
      return (await _native.invokeMethod<bool>('saveFile', {
            'path': path,
            'name': m.fileName,
          })) ??
          false;
    } on Object catch (e) {
      _log('file not saved: $e');
      return false;
    }
  }

  /// This app's own installation file, to pass to another phone. Null when
  /// the phone would not say.
  Future<AppPackage?> appPackage() async {
    try {
      final m = await _native.invokeMapMethod<String, Object?>('appPackage');
      if (m == null) return null;
      return AppPackage(
        path: m['path']! as String,
        size: (m['size']! as num).toInt(),
        sha256: m['sha256']! as String,
        signer: m['signer'] as String?,
        single: m['single'] as bool? ?? true,
      );
    } on Object catch (e) {
      _log('the app\'s own file was not found: $e');
      return null;
    }
  }

  /// Copy the app's installation file to Downloads, under Kast, as [name]
  Future<bool> saveApp(AppPackage app, String name) async {
    try {
      return (await _native.invokeMethod<bool>('saveFile', {
            'path': app.path,
            'name': name,
          })) ??
          false;
    } on Object catch (e) {
      _log('the app was not saved: $e');
      return false;
    }
  }

  /// Hand the app's installation file to the phone's share sheet, as [name]
  Future<bool> shareApp(AppPackage app, String name) async {
    try {
      return (await _native.invokeMethod<bool>('share', {
            'path': app.path,
            'name': name,
          })) ??
          false;
    } on Object catch (e) {
      _log('the app was not shared: $e');
      return false;
    }
  }

  /// Whether a message's picture or file is on this phone, to save or share
  bool hasAttachment(ChatMessage m) =>
      m.media != null && m.file != null && !m.broken;

  /// Have the pages drawn again after a change that is theirs alone, such
  /// as a draft
  void redraw() => notifyListeners();

  /// A message as something to send to another conversation: its text, and
  /// a copy of its picture or file. Null if there is nothing to pass on.
  Future<SharedIn?> forwardCopy(ChatMessage m) async {
    final text = m.text.trim().isEmpty ? null : m.text;
    if (m.media == null) return text == null ? null : SharedIn(text: text);
    if (!hasAttachment(m) || m.isVoice) return null;
    try {
      final dir = Directory('${Directory.systemTemp.path}/forward');
      await dir.create(recursive: true);
      final copy = await File(m.file!)
          .copy('${dir.path}/fwd-${_nowMs()}${m.isFile ? '' : '.jpg'}');
      return SharedIn(
        text: text,
        files: [
          SharedFile(
            name: m.isFile ? m.fileName : 'Picture',
            path: copy.path,
            picture: !m.isFile,
          ),
        ],
      );
    } on Object catch (e) {
      _log('nothing to forward: $e');
      return null;
    }
  }

  /// Copy a message's picture to the gallery, or its file to Downloads.
  /// Returns where it went, or null if it could not be saved.
  Future<String?> saveAttachment(ChatMessage m) async {
    if (!hasAttachment(m)) return null;
    if (m.isFile) return await saveFile(m) ? 'Downloads/Kast' : null;
    return await savePicture(m.file!) ? 'Pictures/Kast' : null;
  }

  /// Open a web address in the phone's browser. False if nothing took it.
  Future<bool> openLink(String url) async {
    try {
      return (await _native.invokeMethod<bool>('openUrl', {'url': url})) ??
          false;
    } on Object catch (e) {
      _log('link not opened: $e');
      return false;
    }
  }

  /// Hand a message to the phone's own share sheet: its picture or file,
  /// with its text, or the text alone. What is shared leaves Kast as it is
  /// here, readable by the app that is chosen. False if it could not be.
  Future<bool> share(ChatMessage m) async {
    try {
      return (await _native.invokeMethod<bool>('share', {
            if (m.text.isNotEmpty && !m.broken) 'text': m.text,
            if (hasAttachment(m)) 'path': m.file,
            if (hasAttachment(m) && m.isFile) 'name': m.fileName,
          })) ??
          false;
    } on Object catch (e) {
      _log('not shared: $e');
      return false;
    }
  }

  /// The relay programs this build carries, to hand to the user: the name
  /// of each file and its platform
  static const relayPrograms = {
    'kast-relay-windows-x86_64.zip': 'Windows (x86-64)',
    'kast-relay-linux-x86_64.tar.gz': 'Linux (x86-64)',
    'kast-relay-linux-aarch64.tar.gz': 'Linux (ARM64)',
  };

  static Map<String, int?>? _relaySizes;

  /// Which of [relayPrograms] are in this build, each with its size in
  /// bytes, or null where the size could not be read
  Future<Map<String, int?>> relayProgramsHere() async {
    final known = _relaySizes;
    if (known != null) return known;
    try {
      final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      final have = manifest.listAssets().toSet();
      final sizes = <String, int?>{};
      for (final name in relayPrograms.keys) {
        if (!have.contains('assets/relay/$name')) continue;
        // The bundle gives no size without the content: read one at a time
        // and let go of it at once
        try {
          sizes[name] = (await rootBundle.load('assets/relay/$name'))
              .lengthInBytes;
          rootBundle.evict('assets/relay/$name');
        } on Object {
          sizes[name] = null;
        }
      }
      return _relaySizes = sizes;
    } on Object {
      return {};
    }
  }

  /// Copy a relay program to the phone's Downloads, under Kast
  Future<bool> saveRelayProgram(String name) async {
    final tmp = File('${_mediaDir.parent.path}/$name');
    try {
      final data = await rootBundle.load('assets/relay/$name');
      await tmp.writeAsBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        flush: true,
      );
      rootBundle.evict('assets/relay/$name');
      return (await _native.invokeMethod<bool>('saveFile', {
            'path': tmp.path,
            'name': name,
          })) ??
          false;
    } on Object catch (e) {
      _log('relay program not saved: $e');
      return false;
    } finally {
      unawaited(tmp.delete().then((_) {}, onError: (Object _) {}));
    }
  }

  /// Let the user choose a file. Returns a copy of it and its name, null if
  /// nothing was chosen, or throws when it is too large.
  Future<(String path, String name)?> pickFile() async {
    final picked = await _native.invokeMapMethod<String, dynamic>('pickFile', {
      'max': maxMediaBytes,
    });
    if (picked == null) return null;
    if (picked['error'] != null) {
      throw FormatException(picked['error'] as String);
    }
    return (picked['path'] as String, picked['name'] as String);
  }

  // ------------------------------------------------------------- own profile
  /// Change the name our contacts are told.
  Future<void> setMyName(String name) async {
    final trimmed = name.trim();
    if (trimmed == myName) return;
    myName = trimmed.length > 60 ? trimmed.substring(0, 60) : trimmed;
    profileVersion++;
    await _saveProfile();
    notifyListeners();
    _shareProfiles();
  }

  /// Change our picture, or remove it with a null [path]. Returns what went
  /// wrong, or null.
  Future<String?> setMyPicture(String? path) async {
    final old = myAvatarFile;
    if (path == null) {
      myAvatar = null;
      myAvatarFile = null;
    } else {
      if (link != Link.online || offline || meteredHold) {
        return 'Connect first: the picture is stored on the network';
      }
      final Uint8List plain;
      try {
        plain = await File(path).readAsBytes();
      } on Object {
        return 'Could not read the picture';
      }
      if (plain.length > maxAvatarBytes) {
        return 'That picture is too large';
      }
      final key = await _cs.randomSharedSecret();
      final nonce = await _cs.randomNonce();
      final body = await _cs.encryptAead(plain, nonce, key, null);
      final List<String> records;
      final int count;
      try {
        (records, count) = await _dhtPutMedia(body);
      } on Object catch (e) {
        _log('profile picture not stored: $e');
        return 'The picture could not be stored on the network';
      }
      await _mediaDir.create(recursive: true);
      final file = File('${_mediaDir.path}/me-${_nowMs()}');
      await file.writeAsBytes(plain, flush: true);
      myAvatarFile = file.path;
      myAvatar = {
        't': 'img',
        'u': '$inDht${records.join(',')}',
        'k': base64.encode(key.value.toBytes()),
        'n': base64.encode(nonce.toBytes()),
        's': plain.length,
        'c': count,
      };
    }
    _dropFiles([old]);
    profileVersion++;
    await _saveProfile();
    notifyListeners();
    _log('profile picture ${path == null ? 'removed' : 'changed'}');
    _shareProfiles();
    return null;
  }

  /// Choose the picture shown for a contact or a group on this phone, in
  /// place of the one they sent, or go back to theirs with a null [path].
  /// Nobody is told. Returns what went wrong, or null.
  Future<String?> setChosenPicture(Conversation c, String? path) async {
    final old = c.chosenAvatar;
    if (path == null) {
      c.chosenAvatar = null;
    } else {
      try {
        final plain = await File(path).readAsBytes();
        if (plain.length > 4 * maxAvatarBytes) {
          return 'That picture is too large';
        }
        await _mediaDir.create(recursive: true);
        final file = File('${_mediaDir.path}/chosen-${_nowMs()}');
        await file.writeAsBytes(plain, flush: true);
        c.chosenAvatar = file.path;
      } on Object {
        return 'Could not read the picture';
      }
    }
    _dropFiles([old]);
    await _saveProfile();
    notifyListeners();
    _log(
      '${c.name}: picture ${path == null ? 'no longer chosen here' : 'chosen here'}',
    );
    return null;
  }

  void _shareProfiles() {
    for (final c in conversations) {
      unawaited(_shareProfile(c));
    }
  }

  /// Tell a contact our name and picture, if they have not had this version.
  Future<void> _shareProfile(Conversation c) async {
    if (c.isGroup ||
        !c.open ||
        !c.ready ||
        c.profileSent >= profileVersion ||
        link != Link.online ||
        offline ||
        meteredHold) {
      return;
    }
    // Before the wait, so that it is not sent twice
    c.profileSent = profileVersion;
    await _post(c, '', profile: {'n': myName, 'm': ?myAvatar});
    _log('${c.name}: sent our profile');
  }

  /// A contact told us their name and picture.
  final Map<Conversation, int> _profileTurn = {};
  final Map<Conversation, Future<void>> _profileTaking = {};

  /// For tests: when the profiles received from [c] have been dealt with
  @visibleForTesting
  Future<void> profileTaken(Conversation c) =>
      _profileTaking[c] ?? Future.value();

  Future<void> _takeProfile(Conversation c, ProfileCard p) async {
    c.peerName = p.name.isEmpty ? null : p.name;
    final media = p.media;
    String? fetched;
    if (media != null) {
      final holder = ChatMessage(
        mine: false,
        seq: 0,
        ts: _nowMs(),
        text: '',
        media: media,
      );
      // As for pictures: fetched unasked only from where it shows nothing
      if (holder.overVeilid) {
        await fetchMedia(holder, avatar: true);
        fetched = holder.file;
      }
    }
    final old = c.avatar;
    if (media == null || fetched != null) {
      c
        ..avatar = fetched
        ..avatarChecked = fetched != null;
      _dropFiles([old]);
    }
    _log('${c.name}: received their profile');
    await _saveProfile();
    notifyListeners();
  }

  // ------------------------------------------------------------------- calls
  /// The call being made, ringing or in progress; one at a time
  Call? call;
  Timer? _callTimer;
  Timer? _callWatch;
  WebSocket? _callUp;
  WebSocket? _callDown;
  Future<void> _callSealing = Future.value();
  Future<void> _callOpening = Future.value();

  /// Why [c] cannot be called right now, or null if it can
  String? callBlocked(Conversation c) => c.isGroup
      ? 'Calls are between two people'
      : !c.relayOn
      ? 'Calls go through a private relay: set one up with ${c.name} first'
      : call != null
      ? 'You are already in a call'
      : !c.open || !c.ready || link != Link.online || offline || meteredHold
      ? 'Connect first'
      : !extraReady(c)
      ? 'Extra encryption is not fully set up'
      : null;

  Future<void> _callSay(Conversation c, Map<String, dynamic> what) =>
      _post(c, '$callPrefix${jsonEncode(what)}', hidden: true);

  /// The voice message being played, if any; the bubbles listen to it
  final voice = ValueNotifier<VoiceNow?>(null);
  Timer? _voiceTimer;

  /// Start recording a voice message. Returns what prevents it, or null.
  Future<String?> voiceStart() async {
    if (call != null) return 'Not during a call';
    if (!await _microphone()) {
      return 'Allow the microphone for Kast to record a voice message';
    }
    try {
      return await _native.invokeMethod<String>('voiceStart');
    } on Object {
      return 'The microphone could not be used';
    }
  }

  /// How long the recording has run, how loud it is from 0 to 1, and
  /// whether it reached the longest a message can be. Null once it ended.
  Future<(int ms, double level, bool full)?> voiceLevel() async {
    try {
      final now = await _native.invokeMapMethod<String, dynamic>('voiceLevel');
      if (now == null) return null;
      return (
        now['ms'] as int,
        (now['level'] as num).toDouble(),
        now['full'] as bool,
      );
    } on Object {
      return null;
    }
  }

  /// End the recording: the file and its length, or null if there is none
  Future<(String path, int ms)?> voiceStop() async {
    try {
      final done = await _native.invokeMapMethod<String, dynamic>('voiceStop');
      if (done == null) return null;
      return (done['path'] as String, done['ms'] as int);
    } on Object {
      return null;
    }
  }

  void voiceCancel() => _callSound('voiceCancel');

  /// Play a voice message, or pause and carry on the one being played
  Future<void> voiceToggle(ChatMessage m) async {
    final path = m.file;
    if (path == null) return;
    final now = voice.value;
    try {
      if (now != null && now.path == path) {
        await _native.invokeMethod<bool>('voicePause', now.playing);
      } else if (!((await _native.invokeMethod<bool>('voicePlay', {
            'path': path,
            'from': 0,
          })) ??
          false)) {
        _log('voice message could not be played');
        return;
      }
    } on Object catch (e) {
      _log('voice message: $e');
      return;
    }
    await _voiceRead();
    _voiceWatch();
  }

  /// Move within the voice message being played
  Future<void> voiceSeek(ChatMessage m, double fraction) async {
    final now = voice.value;
    final path = m.file;
    if (now == null || path == null || now.path != path) return;
    try {
      await _native.invokeMethod<bool>('voicePlay', {
        'path': path,
        'from': (fraction.clamp(0.0, 1.0) * now.durMs).round(),
      });
    } on Object catch (_) {}
    await _voiceRead();
    _voiceWatch();
  }

  Future<void> _voiceRead() async {
    try {
      final s = await _native.invokeMapMethod<String, dynamic>('voiceState');
      voice.value = s == null
          ? null
          : VoiceNow(
              s['path'] as String,
              s['pos'] as int,
              s['dur'] as int,
              s['playing'] as bool,
            );
    } on Object {
      voice.value = null;
    }
  }

  // Follow the playback while there is one
  void _voiceWatch() {
    _voiceTimer?.cancel();
    _voiceTimer = Timer.periodic(const Duration(milliseconds: 150), (
      timer,
    ) async {
      await _voiceRead();
      if (voice.value == null) timer.cancel();
    });
  }

  Future<bool> _microphone() async {
    try {
      return (await _native.invokeMethod<bool>('microphone')) ?? false;
    } on Object {
      return false;
    }
  }

  void _callSound(String method, [Object? argument]) => unawaited(
    _native.invokeMethod<void>(method, argument).catchError((Object _) {}),
  );

  /// Call a contact. Returns what prevents it, or null once it is ringing.
  Future<String?> startCall(Conversation c) async {
    final blocked = callBlocked(c);
    if (blocked != null) return blocked;
    if (!await _microphone()) return 'Kast needs the microphone for calls';
    if (call != null) return 'You are already in a call';
    final key = await _cs.randomSharedSecret();
    final id = hexOf(await _cs.randomBytes(16));
    call = Call(conv: c, id: id, key: key, phase: CallPhase.outgoing);
    notifyListeners();
    _log('${c.name}: calling');
    _callSound('callRing', false);
    _callTimer = Timer(callRings, () {
      if (call?.id == id && call?.phase == CallPhase.outgoing) {
        unawaited(_callSay(c, {'t': 'end', 'id': id}));
        _callOver('No answer');
      }
    });
    await _callSay(c, {
      't': 'ring',
      'id': id,
      'k': base64.encode(key.value.toBytes()),
    });
    return null;
  }

  /// Something about a call arrived in a conversation.
  Future<void> _takeCall(Conversation c, Map<String, dynamic> v, int ts) async {
    // Both were checked to be there by callParse
    final id = v['id'];
    final k = v['k'];
    if (id is! String) return;
    final ours = call;
    switch (v['t']) {
      case 'ring':
        final missed = _nowMs() - ts > callRings.inMilliseconds;
        if (!c.relayOn) {
          // The caller believes there is a relay between us and we do not:
          // say so, so that their call ends and their side is put right
          if (!missed) {
            unawaited(
              _callSay(c, {'t': 'norelay', 'id': id, 's': ?c.relayState}),
            );
          }
          _callNote(
            c,
            c.relayState == 'asked'
                ? 'Missed call. Accept the relay in the contact details to '
                      'take calls.'
                : 'Missed call',
            unread: true,
          );
          return;
        }
        if (missed || ours != null) {
          if (!missed && ours != null) {
            unawaited(_callSay(c, {'t': 'busy', 'id': id}));
          }
          _callNote(c, 'Missed call', unread: true);
          return;
        }
        if (k is! String) return;
        call = Call(
          conv: c,
          id: id,
          key: SharedSecret(
            kind: _cs.kind(),
            value: BareSharedSecret.fromBytes(base64.decode(k)),
          ),
          phase: CallPhase.incoming,
        );
        _log('${c.name}: is calling');
        _callSound('callRing', true);
        if (!inForeground) {
          _callSound('notify', {
            'id': c.notificationId,
            'title': c.name,
            'body': 'Incoming call',
          });
        }
        _callTimer = Timer(
          callRings - Duration(milliseconds: max(0, _nowMs() - ts)),
          () {
            if (call?.id == id && call?.phase == CallPhase.incoming) {
              _callOver('Missed call', unread: true);
            }
          },
        );
      case 'accept':
        if (ours?.id == id && ours?.phase == CallPhase.outgoing) {
          unawaited(_callConnect());
        }
      case 'decline':
        if (ours?.id == id && ours?.phase == CallPhase.outgoing) {
          _callOver('${c.name} declined the call');
        }
      case 'busy':
        if (ours?.id == id && ours?.phase == CallPhase.outgoing) {
          _callOver('${c.name} is in another call');
        }
      case 'norelay':
        if (ours?.id == id && ours?.phase == CallPhase.outgoing) {
          _callOver(
            v['s'] == 'asked'
                ? 'No call: ${c.name} has not accepted the relay yet'
                : 'No call: ${c.name} does not use the relay',
          );
        }
        if (c.relayOn) {
          if (v['s'] == 'asked') {
            c.relayState = 'offered';
          } else if (v['s'] == null) {
            _clearRelay(c);
          }
          await _saveProfile();
          notifyListeners();
        }
      case 'end':
        if (ours?.id == id) {
          ours!.phase == CallPhase.incoming
              ? _callOver('Missed call', unread: true)
              : _callOver(null);
        }
    }
  }

  /// Answer the call that is ringing. Returns what went wrong, or null.
  Future<String?> answerCall() async {
    final c = call;
    if (c == null || c.phase != CallPhase.incoming) return null;
    if (!await _microphone()) {
      return 'Kast needs the microphone to answer';
    }
    if (!identical(call, c) || c.phase != CallPhase.incoming) return null;
    c.phase = CallPhase.connecting;
    _callTimer?.cancel();
    _callSound('callSilence');
    notifyListeners();
    await _callSay(c.conv, {'t': 'accept', 'id': c.id});
    await _callConnect();
    return null;
  }

  /// Refuse the call that is ringing.
  Future<void> declineCall() async {
    final c = call;
    if (c == null || c.phase != CallPhase.incoming) return;
    unawaited(_callSay(c.conv, {'t': 'decline', 'id': c.id}));
    _callOver('You declined a call');
  }

  /// End the call, or give up one that is still ringing on the other side.
  Future<void> hangUp() async {
    final c = call;
    if (c == null) return;
    if (c.phase == CallPhase.incoming) return declineCall();
    unawaited(_callSay(c.conv, {'t': 'end', 'id': c.id}));
    _callOver(c.phase == CallPhase.outgoing ? 'Call cancelled' : null);
  }

  void setCallMuted(bool value) {
    final c = call;
    if (c == null) return;
    c.muted = value;
    _callSound('callMute', value);
    notifyListeners();
  }

  void setCallSpeaker(bool value) {
    final c = call;
    if (c == null) return;
    c.speaker = value;
    _callSound('callSpeaker', value);
    notifyListeners();
  }

  /// Open the two connections to the relay and start the sound.
  Future<void> _callConnect() async {
    final c = call;
    if (c == null) return;
    final conv = c.conv;
    c.phase = CallPhase.connecting;
    _callTimer?.cancel();
    _callSound('callSilence');
    notifyListeners();
    Future<WebSocket> open(bool up) async {
      final http = _relayUri(
        conv,
        '/call/${c.id}/${conv.side}/${up ? 'up' : 'down'}',
      );
      final uri = http.replace(scheme: http.scheme == 'https' ? 'wss' : 'ws');
      final tor = _torFor(http);
      Object? last;
      for (var i = 0; i < 4; i++) {
        try {
          if (tor) await Tor.ensure();
          return await WebSocket.connect(
            uri.toString(),
            headers: _relayAuth(conv),
            customClient: tor ? torClient() : null,
          ).timeout(tor ? torConnectTimeout : const Duration(seconds: 10));
        } on Object catch (e) {
          last = e;
          await Future<void>.delayed(const Duration(milliseconds: 700));
        }
      }
      throw StateError('$last');
    }

    try {
      final down = await open(false);
      final up = await open(true);
      if (!identical(call, c)) {
        unawaited(down.close());
        unawaited(up.close());
        return;
      }
      _callDown = down;
      _callUp = up;
      final problem = await _native.invokeMethod<String>('callStart', {
        'name': conv.name,
      });
      if (problem != null) throw StateError(problem);
      if (!identical(call, c)) {
        _callSound('callStop');
        return;
      }
      down.listen(
        (data) {
          if (data is List<int>) _callIn(c, data);
        },
        onDone: () {
          if (identical(call, c)) _callOver(null, cut: true);
        },
        onError: (Object _) {},
      );
      c
        ..phase = CallPhase.active
        ..answered = DateTime.now()
        ..heard = DateTime.now();
      _log('${conv.name}: call connected through ${conv.relayHost}');
      // Once a second: the clock on the screen, and whether sound still comes
      _callWatch = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!identical(call, c)) return;
        final silent = DateTime.now().difference(c.heard!);
        c.weak = silent > const Duration(seconds: 4);
        if (silent > const Duration(seconds: 25)) {
          unawaited(_callSay(conv, {'t': 'end', 'id': c.id}));
          _callOver(null, cut: true);
        } else {
          notifyListeners();
        }
      });
      notifyListeners();
    } on Object catch (e) {
      _log('${conv.name}: call not connected: $e');
      if (identical(call, c)) {
        unawaited(_callSay(conv, {'t': 'end', 'id': c.id}));
        _callOver('Call failed: the relay could not be reached');
      }
    }
  }

  /// A frame from our microphone: seal it and send it, in order.
  void _callOut(Uint8List frame) {
    final c = call;
    final up = _callUp;
    if (c == null || up == null || c.phase != CallPhase.active) return;
    final n = ++c.sent;
    _callSealing = _callSealing.then((_) async {
      try {
        final sealed = await _cs.encryptAead(
          frame,
          Nonce.fromBytes(callNonce(c.conv.side, n)),
          c.key,
          null,
        );
        if (identical(call, c) && up.readyState == WebSocket.open) {
          up.add(callPack(n, sealed));
        }
      } on Object catch (_) {}
    });
  }

  /// A frame from the other side: open it and play it, in order. A frame
  /// whose number is not above the last one is a replay, and is dropped.
  void _callIn(Call c, List<int> data) {
    final frame = callUnpack(data);
    if (frame == null) return;
    final (n, sealed) = frame;
    _callOpening = _callOpening.then((_) async {
      if (!identical(call, c) || n <= c.received) return;
      try {
        final plain = await _cs.decryptAead(
          sealed,
          Nonce.fromBytes(callNonce(1 - c.conv.side, n)),
          c.key,
          null,
        );
        if (!identical(call, c) || n <= c.received) return;
        c
          ..received = n
          ..heard = DateTime.now();
        _callSound('callFrame', plain);
      } on Object catch (_) {
        // Not sealed with this call's key: not ours to play
      }
    });
  }

  /// What the phone's sound side counted, for the delivery details.
  Future<Map<String, dynamic>> callStats() async {
    try {
      final stats = await _native.invokeMapMethod<String, dynamic>('callStats');
      return stats ?? const {};
    } on Object {
      return const {};
    }
  }

  void _callNote(Conversation c, String text, {bool unread = false}) {
    _event(c, text, quiet: false);
    if (unread && (!identical(viewing, c) || !inForeground)) {
      c.unread++;
      if (!inForeground) {
        _callSound('notify', {
          'id': c.notificationId,
          'title': c.name,
          'body': text,
        });
      }
    }
    unawaited(_saveProfile());
    notifyListeners();
  }

  /// The call is over: stop everything and leave a note in the conversation.
  /// Without a [note], the note says how long the call lasted.
  void _callOver(String? note, {bool unread = false, bool cut = false}) {
    final c = call;
    if (c == null) return;
    call = null;
    _callTimer?.cancel();
    _callWatch?.cancel();
    unawaited(_callUp?.close().then((_) {}, onError: (Object _) {}));
    unawaited(_callDown?.close().then((_) {}, onError: (Object _) {}));
    _callUp = null;
    _callDown = null;
    final answered = c.answered;
    if (answered != null) {
      // Counts and loudness only: what shows that sound went both ways
      unawaited(
        callStats().then((s) {
          _log(
            'call sound: ${s['sent']} frames sent, ${s['received']} '
            'received, ${s['played']} played; loudness ${s['mic']} in, '
            '${s['heard']} out${s['problem'] == null ? '' : '; ${s['problem']}'}',
          );
          _callSound('callStop');
        }),
      );
    } else {
      _callSound('callStop');
    }
    final length = answered == null
        ? null
        : callLength(DateTime.now().difference(answered));
    _log('${c.conv.name}: call over${length == null ? '' : ' after $length'}');
    _callNote(
      c.conv,
      note ??
          (length == null
              ? 'Call ended'
              : cut
              ? 'Call · $length · cut off'
              : 'Call · $length'),
      unread: unread,
    );
    if (!inForeground && !backgroundReceive) {
      // The connection was only kept for the call
      _serial('disconnect', _suspend);
    }
  }

  // ------------------------------------------------------------------ groups
  /// Note something that happened in a conversation. Most of these are
  /// bookkeeping and [quiet]; pass false for what the user should notice.
  void _event(Conversation c, String text, {bool quiet = true}) {
    c.messages.add(
      ChatMessage(
        mine: false,
        seq: 0,
        ts: _nowMs(),
        text: text,
        event: true,
        quiet: quiet,
      ),
    );
  }

  /// Admins only: take a member out of the group. The other members' apps
  /// stop showing what that member writes and go on where they cannot
  /// follow, and the member's own app stops taking part. Only the creator
  /// can take out another admin.
  Future<void> removeMember(Conversation c, String head) async {
    final g = c.group!;
    final m = g.members[head];
    if (!canRemove(c, m)) return;
    final roster = g.roster!;
    if (roster.isAdmin(m!.tag)) await _takeAdmin(c, m);
    await _declare(c, 'remove', subject: m.tag);
    g.members.remove(head);
    _event(c, 'You removed ${m.name} from the group');
    await _saveProfile();
    notifyListeners();
    _log('${c.name}: removed ${m.name}');
    await _serial('remove member', () async {
      g.keys.forget(m.tag);
      await _dropRecord(head);
      await _tend(c);
    });
  }

  /// Whether we may take [m] out of the group
  bool canRemove(Conversation c, GroupMember? m) {
    final g = c.group!;
    return m != null &&
        g.isAdmin &&
        !g.closed &&
        !g.createdBy(m) &&
        (g.isCreator || !g.roster!.isAdmin(m.tag));
  }

  Future<void> _takeAdmin(Conversation c, GroupMember m) => _declare(
    c,
    'demote',
    public: m.public!,
    upTo: c.group!.roster!.lastCount(m.tag),
  );

  /// Creator only: let a member invite and remove others, or no longer
  Future<void> setAdmin(
    Conversation c,
    GroupMember m, {
    required bool admin,
  }) async {
    final g = c.group!;
    if (!g.isCreator || g.closed || g.roster!.isAdmin(m.tag) == admin) return;
    if (admin) {
      await _declare(c, 'admin', public: m.public!);
    } else {
      await _takeAdmin(c, m);
    }
    _event(
      c,
      admin ? 'You made ${m.name} an admin' : '${m.name} is no longer an admin',
    );
    await _saveProfile();
    notifyListeners();
    await _serial('admins of ${c.name}', () => _tend(c));
  }

  // -------------------------------------------------------- deleting messages
  /// Remove a message from this phone. With [forBoth], also ask the other
  /// side to remove it: possible for our own messages only, and it is a
  /// request, which their app honours but nothing can force.
  Future<void> deleteMessage(
    Conversation c,
    ChatMessage m, {
    bool forBoth = false,
  }) async {
    _forget(c, m);
    await _saveProfile();
    notifyListeners();
    if (forBoth && m.mine) {
      final address = m._address;
      if (address.startsWith(inRelay) && c.relayOn) {
        final id = address.substring(inRelay.length);
        if (isBlobId(id)) {
          unawaited(
            _http(
              'DELETE',
              _relayUri(c, '/b/$id'),
              headers: _relayAuth(c),
            ).then((_) {}, onError: (Object _) {}),
          );
        }
      }
      await _post(c, '', del: m.seq);
    }
  }

  // ---------------------------------------------------------------- reactions
  /// Put [emoji] on a message, where the others see it; the emoji already
  /// there takes it off again. Returns what stands in the way, or null.
  Future<String?> react(Conversation c, ChatMessage m, String emoji) async {
    if (!c.open ||
        !c.ready ||
        offline ||
        meteredHold ||
        link != Link.online ||
        (c.group?.closed ?? false)) {
      return 'Connect first to react';
    }
    if (!extraReady(c)) {
      return 'Extra encryption is not fully set up';
    }
    final ref = c.wireRef(m);
    if (ref == null || !m.answerable) {
      return 'This message cannot be reacted to';
    }
    final next = m.myReaction == emoji ? null : emoji;
    m.myReaction = next;
    unawaited(_post(c, '', react: {...ref, 'e': next ?? ''}));
    return null;
  }

  /// A reaction arrived; [from] is the member's name in a group.
  void _reacted(Conversation c, Object? rx, GroupMember? member) {
    final m = c.takeReaction(rx, member);
    final emoji = Reaction.of(rx)?.emoji;
    if (m == null || emoji == null) return;
    final from = member?.name;
    _log('${c.name}: ${from ?? c.name} reacted to #${m.seq}');
    // Worth a notification only when it is about something we said
    if (!inForeground && m.mine && emoji.isNotEmpty) {
      unawaited(
        _native
            .invokeMethod<void>('notify', {
              'id': c.notificationId,
              'title': _noticeTitle(c),
              'body': _notice(
                '${from ?? c.name} reacted $emoji to “${m.summary}”',
              ),
            })
            .catchError((Object _) {}),
      );
    }
  }

  void _forget(Conversation c, ChatMessage m) {
    c.messages.remove(m);
    _dropFiles([m.onDisk]);
  }

  /// Delete files that nothing refers to any more: call it once whatever
  /// referred to them is gone. A file belongs to one message, but versions
  /// that named a fetched file after what its sender called it could give
  /// two messages one file: that file stays while either still shows it.
  void _dropFiles(Iterable<String?> paths) {
    final gone = paths.nonNulls.toSet();
    if (gone.isEmpty) return;
    final used = <String?>{
      myAvatarFile,
      for (final c in conversations) ...[
        c.avatar,
        c.chosenAvatar,
        for (final m in c.messages) m.onDisk,
      ],
    };
    for (final f in gone.difference(used)) {
      unawaited(File(f).delete().then((_) {}, onError: (Object _) {}));
    }
  }

  /// A name for a new file in the media directory, which nothing else has
  /// and nobody else chose: [kind], the time, and 64 random bits.
  @visibleForTesting
  static String newFileName(String kind) {
    final rng = Random.secure();
    final unique = [
      for (var i = 0; i < 8; i++)
        rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    return '$kind-${_nowMs()}-$unique';
  }

  /// Keep what was fetched and decrypted for [m] in a file of its own.
  ///
  /// What came as a picture is looked at first: only its header, for the
  /// size in pixels it states. One within the limit is kept to be shown.
  /// One beyond it is not kept at all, and a notice takes the message's
  /// place: decoding it would take the memory the limit is there to keep.
  /// One whose header says nothing this app can read is kept as a file,
  /// to open elsewhere, and never handed to the decoder here. With
  /// [avatar], as a profile picture: kept only if it is a picture within
  /// the smaller limit, and refused with an error otherwise.
  Future<void> _keepFetched(
    ChatMessage m,
    Uint8List plain, {
    bool avatar = false,
  }) async {
    final media = m.media;
    // What was stated is checked before anything is fetched; this is what
    // came
    if (plain.length > (avatar ? maxAvatarBytes : maxMediaBytes)) {
      throw FormatException('larger than allowed: ${plain.length} bytes');
    }
    if (media != null && !m.isFile) {
      // Not checked until it has been, whatever the message said before
      m.checked = false;
      final size = await _dimensions(plain);
      switch (pictureVerdict(size, avatar: avatar)) {
        case PictureVerdict.show:
          media['w'] = size!.$1;
          media['h'] = size.$2;
          m.checked = true;
        case PictureVerdict.asFile:
          _demote(m);
        case PictureVerdict.refuse:
          if (avatar) {
            throw FormatException(
              size == null
                  ? 'not a picture this app reads'
                  : 'too large to show: ${size.$1} × ${size.$2} pixels',
            );
          }
          _refuse(m, size!);
          return;
      }
    }
    await _mediaDir.create(recursive: true);
    // Named here, never after anything the sender wrote: a name of theirs
    // could be that of another message's file, in any conversation
    final file = File('${_mediaDir.path}/${newFileName('in')}');
    await file.create(exclusive: true);
    await file.writeAsBytes(plain, flush: true);
    m.onDisk = file.path;
  }

  /// What came as a picture is not one this app reads: from here on it is
  /// a file, which is saved or opened elsewhere but never decoded here.
  void _demote(ChatMessage m) {
    m.media!
      ..['t'] = 'file'
      ..['f'] = 'picture'
      ..remove('w')
      ..remove('h');
    _log('a picture is not one this app reads; kept as a file');
  }

  /// A picture larger than is shown is not kept: a notice stands where the
  /// message was, after its text if it had any.
  void _refuse(ChatMessage m, (int, int) size) {
    final path = m.onDisk;
    m.onDisk = null;
    final c = _convOf(m);
    final at = c == null ? -1 : c.messages.indexOf(m);
    if (c != null && at >= 0) {
      c.messages.replaceRange(at, at + 1, [
        if (m.text.isNotEmpty)
          ChatMessage(
              mine: false,
              seq: m.seq,
              ts: m.ts,
              text: m.text,
              info: m.info,
              from: m.from,
              by: m.by,
              extra: m.extra,
              reply: m.reply,
              myReaction: m.myReaction,
            )
            ..reactions.addAll(m.reactions)
            ..reactedBy.addAll(m.reactedBy),
        ChatMessage(
          mine: false,
          seq: 0,
          ts: m.ts,
          text:
              'A picture from ${m.from ?? c.name} was not kept: at '
              '${size.$1} × ${size.$2} pixels it is larger than Kast shows',
          event: true,
        ),
      ]);
    }
    _dropFiles([path]);
    _log('a picture of ${size.$1} × ${size.$2} pixels was not kept');
  }

  /// The size in pixels that the header of the file at [path] states, or
  /// null if there is none to read. The start of the file is enough for
  /// nearly every picture; the whole of it is read only when it is not.
  Future<(int, int)?> _sizeOnDisk(String path) async {
    const start = 128 * 1024;
    try {
      final file = File(path);
      final length = await file.length();
      if (length > 2 * maxMediaBytes) return null;
      final reader = await file.open();
      final Uint8List head;
      try {
        head = await reader.read(min(length, start));
      } finally {
        await reader.close();
      }
      final size = await _dimensions(head);
      if (size != null || length <= start) return size;
      return await _dimensions(await file.readAsBytes());
    } on Object {
      return null;
    }
  }

  /// Check a picture that is on this phone unchecked: see
  /// [ChatMessage.held]. Afterwards it is shown, kept as a file, or gone.
  Future<void> _checkHeld(ChatMessage m) async {
    final path = m.onDisk;
    if (path == null || !m.held || m.fetching) return;
    m.fetching = true;
    try {
      if (!File(path).existsSync()) {
        // Nothing to check, and nothing to show: it can be fetched again
        m.onDisk = null;
        return;
      }
      final size = await _sizeOnDisk(path);
      switch (pictureVerdict(size)) {
        case PictureVerdict.show:
          m.media!
            ..['w'] = size!.$1
            ..['h'] = size.$2;
          m.checked = true;
        case PictureVerdict.asFile:
          _demote(m);
        case PictureVerdict.refuse:
          _refuse(m, size!);
      }
    } finally {
      m.fetching = false;
    }
  }

  /// Look once at the pictures that a version without a limit on their
  /// size left on this phone. Profile pictures are checked before this
  /// returns: they are decoded as soon as the list is drawn, and by
  /// Android for a notification. The pictures in conversations are held
  /// back until their turn comes, which happens after this returns.
  Future<void> _checkKept() async {
    await _checkAvatars();
    unawaited(_checkHeldPictures());
  }

  Future<void> _checkAvatars() async {
    var changed = false;
    for (final c in conversations) {
      final path = c.avatar;
      if (path == null || c.avatarChecked) continue;
      changed = true;
      final size = await _sizeOnDisk(path);
      if (pictureVerdict(size, avatar: true) == PictureVerdict.show) {
        c.avatarChecked = true;
      } else {
        c.avatar = null;
        _dropFiles([path]);
        _log('${c.name}: their picture is not one this app shows; dropped');
      }
    }
    if (changed) await _saveProfile();
  }

  Future<void> _checkHeldPictures() async {
    var done = 0;
    for (final c in List.of(conversations)) {
      for (final m in c.messages.where((m) => m.held).toList()) {
        try {
          await _checkHeld(m);
        } on Object catch (e) {
          _log('a picture could not be checked: $e');
        }
        if (++done % 25 == 0) {
          await _saveProfile();
          notifyListeners();
        }
      }
    }
    if (done > 0) {
      _log('$done pictures from before were checked');
      await _saveProfile();
      notifyListeners();
    }
  }

  /// For tests: what [_loadProfile] does about pictures already kept,
  /// waiting for all of it
  @visibleForTesting
  Future<void> checkKept() async {
    await _checkAvatars();
    await _checkHeldPictures();
  }

  /// For tests: what the user is told when a relay at [url] fails with [e]
  @visibleForTesting
  String unreached(Object e, String url) => _unreached(e, url);

  /// For tests: where the profile is kept
  @visibleForTesting
  set profileDirectory(Directory dir) {
    _profileFile = File('${dir.path}/kast_profile_v3.json');
    _sealedFile = File('${dir.path}/kast_profile_v4.bin');
  }

  /// For tests: save the profile now
  @visibleForTesting
  Future<void> writeProfile() => _writeProfile();

  /// For tests: where pictures and files are kept
  @visibleForTesting
  set mediaDirectory(Directory dir) => _mediaDir = dir;

  /// For tests: keep [plain] as what was fetched for [m]
  @visibleForTesting
  Future<void> keepFetched(
    ChatMessage m,
    Uint8List plain, {
    bool avatar = false,
  }) => _keepFetched(m, plain, avatar: avatar);

  /// The other side, or in a group the member [from], asked for one of
  /// its own messages to be removed.
  void _forgetTheirs(Conversation c, int seq, GroupMember? from) {
    final m = c.written(seq, from);
    if (m != null) {
      _forget(c, m);
      _log('${c.name}: ${from?.name ?? c.name} deleted message #$seq');
    }
  }

  /// The width and height of an encoded picture, or null if it is not one
  static Future<(int, int)?> _dimensions(Uint8List bytes) async {
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final size = (descriptor.width, descriptor.height);
      descriptor.dispose();
      buffer.dispose();
      return size;
    } on Object {
      return null;
    }
  }

  /// Measure a picture whose proportions are not known yet: one from before
  /// they were recorded, or from a sender that did not state them.
  Future<void> measure(ChatMessage m) async {
    final path = m.file;
    final media = m.media;
    if (path == null || media == null || m.isFile || m.measuring) return;
    m.measuring = true;
    try {
      final size = await _dimensions(await File(path).readAsBytes());
      if (size != null) {
        media['w'] = size.$1;
        media['h'] = size.$2;
        await _saveProfile();
        notifyListeners();
      }
    } on Object catch (_) {}
  }

  void _autoFetch(ChatMessage m) {
    // One kept in the DHT shows our address to nobody in particular
    if (m.media != null && m.file == null && _fetchUnasked(m)) {
      unawaited(fetchMedia(m));
    }
  }

  /// Fetch and decrypt a picture, and keep it on the phone. One that is
  /// here but held back unchecked is checked instead.
  Future<void> fetchMedia(ChatMessage m, {bool avatar = false}) async {
    final media = m.media;
    if (media == null || m.fetching) {
      return;
    }
    if (m.held) {
      await _checkHeld(m);
      await _saveProfile();
      notifyListeners();
      return;
    }
    if (m.onDisk != null || m.legacyHeld) {
      return;
    }
    m.fetching = true;
    m.fetchFailed = false;
    notifyListeners();
    try {
      final address = m._address;
      final Uint8List body;
      final String from;
      final sw = Stopwatch()..start();
      if (m.overVeilid) {
        from = 'the DHT';
        final count = media['c'];
        body = await _dhtGetMedia(
          address.substring(inDht.length),
          count is int ? count : 0,
        );
      } else if (m.overRelay) {
        final c = _convOf(m);
        final id = address.substring(inRelay.length);
        if (c == null || !c.relayOn || !isBlobId(id)) {
          throw const FormatException(
            'held by a private relay that is no longer set up',
          );
        }
        from = _viaHome(c) ? '${c.relayHost}, through your relay' : c.relayHost;
        body = await _http(
          'GET',
          _relayUri(c, '/b/$id'),
          headers: _relayAuth(c),
        );
      } else {
        throw const FormatException('unknown kind of address');
      }
      final nonce = media['n'];
      final key = media['k'];
      if (nonce is! String || key is! String) {
        throw const FormatException('no key to open it with');
      }
      final plain = await _cs.decryptAead(
        body,
        Nonce.fromBytes(base64.decode(nonce)),
        SharedSecret(
          kind: cryptoKindVLD0,
          value: BareSharedSecret.fromBytes(base64.decode(key)),
        ),
        null,
      );
      await _keepFetched(m, plain, avatar: avatar);
      _log(
        '${m.isFile ? 'file' : 'picture'} fetched from $from: '
        '${plain.length} bytes in ${sw.elapsedMilliseconds} ms',
      );
    } on Object catch (e) {
      m.fetchFailed = true;
      _log('${m.isFile ? 'file' : 'picture'} not fetched: $e');
    } finally {
      m.fetching = false;
    }
    await _saveProfile();
    notifyListeners();
  }

  /// Encrypt a picture, leave it with the private relay or in the DHT and send the contact
  /// where it is and its key. Returns what went wrong, or null.
  Future<String?> sendPicture(
    Conversation c,
    String path, {
    void Function(String)? progress,
    String? fileName,
    int? voiceMs,
    ChatMessage? reply,
  }) async {
    final what = voiceMs != null
        ? 'voice message'
        : fileName == null
        ? 'picture'
        : 'file';
    if (!c.open || !c.ready || offline || meteredHold) {
      return 'Not connected';
    }
    if (!extraReady(c)) {
      return 'Extra encryption is not fully set up';
    }
    final Uint8List plain;
    try {
      plain = await File(path).readAsBytes();
    } on Object {
      return 'Could not read the $what';
    }
    if (plain.length > maxMediaBytes) {
      return 'That $what is too large: 8 MB at most';
    }
    final size = fileName == null ? await _dimensions(plain) : null;
    final key = await _cs.randomSharedSecret();
    final nonce = await _cs.randomNonce();
    final body = await _cs.encryptAead(plain, nonce, key, null);
    String? url;
    var count = 0;
    final sw = Stopwatch()..start();
    if (c.relayOn) {
      try {
        final id = utf8
            .decode(
              await _http(
                'POST',
                _relayUri(c, '/b'),
                body: body,
                headers: _relayAuth(c),
              ),
            )
            .trim();
        if (isBlobId(id)) {
          url = '$inRelay$id';
        } else {
          _log('${c.name}: the relay gave an unexpected answer');
        }
      } on Object catch (e) {
        _log('${c.name}: relay: $e');
      }
    }
    // Choosing the picture took the app off the screen, which may have
    // disconnected it: a relay needs no connection, the rest does
    Future<bool> connected() async {
      for (var i = 0; i < 100 && link != Link.online; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      return link == Link.online && !offline && !meteredHold;
    }

    if (url != null) {
      _log(
        '$what uploaded: ${body.length} bytes in ${sw.elapsedMilliseconds} ms',
      );
    } else {
      // No server, or none that answers: through Veilid itself
      if (!await connected()) {
        return 'Not connected: the $what was not sent';
      }
      progress?.call('Sending over Veilid, which is slow…');
      try {
        final List<String> records;
        (records, count) = await _dhtPutMedia(body);
        url = '$inDht${records.join(',')}';
      } on Object catch (e) {
        _log('$what not stored in the DHT: $e');
        return 'The $what could not be sent';
      }
      _log(
        '$what stored in the DHT: ${body.length} bytes in $count parts, '
        '${sw.elapsedMilliseconds} ms',
      );
    }
    await _mediaDir.create(recursive: true);
    final file = File('${_mediaDir.path}/${newFileName('out')}');
    await file.writeAsBytes(plain, flush: true);
    if (!await connected()) {
      unawaited(file.delete().then((_) {}, onError: (Object _) {}));
      return 'Not connected: the $what was not sent';
    }
    await _post(
      c,
      '',
      media: {
        't': fileName == null ? 'img' : 'file',
        'f': ?fileName,
        'v': ?voiceMs,
        'u': url,
        'k': base64.encode(key.value.toBytes()),
        'n': base64.encode(nonce.toBytes()),
        's': plain.length,
        if (size != null) 'w': size.$1,
        if (size != null) 'h': size.$2,
        if (count > 0) 'c': count,
      },
      file: file.path,
      reply: reply,
    );
    return null;
  }

  /// Send what was typed; with [reply], as an answer to that message.
  Future<void> send(Conversation c, String text, {ChatMessage? reply}) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      return;
    }
    if (excessBytes(c, trimmed, reply: reply != null) > 0) {
      _log('message too long for this conversation; not sent');
      return;
    }
    if (!extraReady(c)) {
      _log('${c.name}: extra encryption is not set up; not sent');
      return;
    }
    await _post(c, trimmed, reply: reply);
  }

  /// Send one of our public keys for the extra layer. It is public, and the
  /// contact needs it before the layer can work, so it travels outside it.
  Future<void> sendKey(Conversation c, String key) =>
      _post(c, key, outsideExtra: true);

  /// Send a message, or with [ctl] a group invitation or reply, which the
  /// other side does not show; [shown] is then what our own history says.
  Future<void> _post(
    Conversation c,
    String text, {
    Map<String, dynamic>? ctl,
    String? shown,
    Map<String, dynamic>? media,
    String? file,
    bool outsideExtra = false,
    int? del,
    Map<String, dynamic>? profile,
    Map<String, dynamic>? relay,
    bool hidden = false,
    ChatMessage? reply,
    Map<String, dynamic>? react,
    String? invite,
  }) async {
    if (!c.open ||
        !c.ready ||
        offline ||
        meteredHold ||
        (c.group?.closed ?? false)) {
      return;
    }
    final seq = c.nextSeq++;
    final ts = _nowMs();
    // An answer to a message that cannot be named goes out as a plain one
    final re = reply != null && reply.answerable ? c.wireRef(reply) : null;
    ChatMessage? entry;
    if (del == null &&
        profile == null &&
        relay == null &&
        react == null &&
        !hidden &&
        (ctl == null || shown != null)) {
      entry = ChatMessage(
        mine: true,
        seq: seq,
        ts: ts,
        text: shown ?? text,
        info: 'sending…',
        media: media,
        file: file,
        reply: re == null ? null : MessageRef.of(reply!),
        invite: invite,
      );
      c.messages.add(entry);
    }
    notifyListeners();
    c.unsealed.add(seq);
    c.unstored.add(seq);
    var body = <String, dynamic>{
      'seq': seq,
      'ts': ts,
      'text': text,
      'g': ?ctl,
      'm': ?media,
      'd': ?del,
      'p': ?profile,
      'r': ?relay,
      're': ?re,
      'rx': ?react,
    };
    Future<void> addLayer() async {
      // Group invitations stay outside the extra layer: they carry no text,
      // and the other side must be able to act on them. A deletion, a
      // profile and a word about the relay go inside it for a contact whose
      // version reads them there, which is one that signs its headers.
      final control = <String, dynamic>{'d': ?del, 'p': ?profile, 'r': ?relay};
      if (control.isNotEmpty &&
          ctl == null &&
          c.extraKind != null &&
          !c.isGroup &&
          !outsideExtra &&
          c.peerHeaderCount > 0 &&
          extraReady(c)) {
        try {
          final inside = {
            'seq': seq,
            'ts': ts,
            'text': '',
            'x': await _sealExtra(c, seq, '', null, control: control),
          };
          if (4 * ((utf8.encode(jsonEncode(inside)).length + 18) ~/ 3) +
                  envelopeBytes >
              c.maxValue) {
            throw StateError('too long once encrypted');
          }
          body = inside;
        } on Object catch (e) {
          // As before there was a way to: what it asks for is not lost
          _log('${c.name}: #$seq goes outside the extra encryption: $e');
        }
      } else if (ctl == null &&
          del == null &&
          profile == null &&
          relay == null &&
          c.extraKind != null &&
          !c.isGroup &&
          !outsideExtra) {
        // If the layer fails, an empty message takes this one's place in the
        // sequence: it must never go out without the layer
        final empty = <String, dynamic>{'seq': seq, 'ts': ts, 'text': ''};
        try {
          body = {
            ...empty,
            'x': await _sealExtra(c, seq, text, media, reply: re, react: react),
          };
          // The stored form: encryption tag, base64 and the envelope around it
          if (4 * ((utf8.encode(jsonEncode(body)).length + 18) ~/ 3) +
                  envelopeBytes >
              c.maxValue) {
            throw StateError('too long once encrypted');
          }
          entry?.extra = c.extraKind;
        } on Object catch (e) {
          _log('${c.name}: #$seq not sent, extra encryption failed: $e');
          entry?.extra = 'failed';
          body = empty;
        }
      }
    }

    final notes = <String>[];
    void note(String n) {
      notes.add(n);
      if (entry?.extra != 'failed') {
        entry?.info = notes.join(' · ');
      }
      _log('${c.name}: #$seq $n');
      unawaited(_saveProfile());
    }

    final Uint8List stored;
    if (c.isGroup) {
      try {
        stored = await c.withKeys(() async {
          final sealed = await c.group!.keys.seal(
            _ratchet,
            gid: c.id,
            me: c.group!.me,
            seq: seq,
            plain: utf8.encode(jsonEncode(body)),
          );
          return utf8.encode(jsonEncode(sealed));
        });
      } on Object catch (e) {
        c.unstored.remove(seq);
        note('not encrypted: $e');
        return;
      } finally {
        c.unsealed.remove(seq);
      }
      // The key is used up on this phone before the message leaves it
      await _saveProfile();
    } else {
      // In turn with every other use of the keys, which is asked for before
      // anything else can happen: messages are sealed in their order
      final Map<String, dynamic> env;
      try {
        env = await c.withKeys(() async {
          await addLayer();
          final plain = utf8.encode(jsonEncode(body));
          return (await _seal(c, seq, plain)).toJson();
        });
      } on Object catch (e) {
        c.unstored.remove(seq);
        note('not encrypted: $e');
        return;
      } finally {
        c.unsealed.remove(seq);
      }
      // The key is used up on this phone before the message leaves it
      await _saveProfile();
      stored = utf8.encode(jsonEncode(env));
      // Fast path: not queued, so a dead route cannot delay the DHT write
      final route = c.peerRoute;
      if (route != null) {
        final direct = utf8.encode(jsonEncode({'c': c.id, 'e': env}));
        final sw = Stopwatch()..start();
        unawaited(
          // Not counted as read: the peer replies before it has saved the
          // message, so only its header confirms that
          _rc.appCall(TargetRouteId(routeId: route), direct).then((answer) {
            // Their relay answers "held" while their phone is away: the
            // message waits for them, it has not reached them
            final held = utf8.decode(answer, allowMalformed: true) == 'held';
            if (c.peerHeld != held) {
              c.peerHeld = held;
              notifyListeners();
            }
            note(
              held
                  ? 'held by their relay'
                  : 'acknowledged over route in ${sw.elapsedMilliseconds} ms',
            );
          }, onError: (Object e) => note('route failed')),
        );
      }
    }

    // Reliable path: store in the record for the others to fetch
    await _serial('store message', () async {
      final sw = Stopwatch()..start();
      final g = c.group;
      // With nobody else in a group yet, nothing needs keeping
      final acked = g == null
          ? c.ackedFloor
          : g.members.values
                .where((m) => !m.left)
                .fold(1 << 62, (a, m) => min(a, m.acked));
      final (key, subkey) = await _place(c, seq, acked);
      // Encrypted again meanwhile, if new keys were agreed on
      final again = c.again[seq];
      final bytes = again == null ? stored : utf8.encode(again);
      await _retry('store message', () => _setValue(key, subkey, bytes));
      c.unstored.remove(seq);
      if (c.again.remove(seq) != null) unawaited(_saveProfile());
      await _writeHeader(c);
      if (key != c.key) {
        await _rc.flushDHTRecord(key, timeout: const Duration(seconds: 60));
      }
      await _flush(c, 'message');
      note('stored in DHT in ${sw.elapsedMilliseconds} ms');
    });
  }

  void _onUpdate(VeilidUpdate update) {
    switch (update) {
      case VeilidLog(:final logLevel, :final message):
        if (debugLog || kDebugMode) {
          debugPrint('[veilid ${logLevel.name}] $message');
        }
      case VeilidAppCall(:final callId, :final message):
        // Acknowledge first so the sender is not kept waiting
        final ok = utf8.encode('ok');
        unawaited(
          (_relay?.appCallReply(callId, ok) ??
                  Veilid.instance.appCallReply(callId, ok))
              .catchError((Object _) {}),
        );
        _serial('direct message', () async {
          final direct = Direct.decode(message);
          final envelope = direct.envelope;
          // Only asked whether we are there; the answer said so
          if (envelope == null) return;
          final c = conversations
              .where((c) => c.id == direct.conversation && !c.isGroup)
              .firstOrNull;
          if (c != null && c.ready && !c.seen(envelope.message.seq)) {
            await _deliver(c, await _unseal(c, envelope), 'route');
          }
        });
      case VeilidUpdateValueChange(:final key):
        final c = conversations
            .where(
              (c) => c.isGroup
                  ? c.group!.members.keys.any(
                      (h) => sameRecord(h, key.toString()),
                    )
                  : c.key == key || c.own && c.inKey == key,
            )
            .firstOrNull;
        if (c != null) {
          _serial('sync ${c.name}', () => _sync(c));
        }
      case VeilidUpdateRouteChange(:final deadRoutes, :final deadRemoteRoutes):
        final own = _ownRoute;
        if (own != null && deadRoutes.contains(own.routeId.toString())) {
          _log('our route died; publishing a new one');
          _serial('publish route', () async {
            await _newRoute();
            for (final c in conversations) {
              if (c.open) {
                await _writeHeader(c);
              }
            }
          });
        }
        for (final c in conversations) {
          final peer = c.peerRoute;
          if (peer != null && deadRemoteRoutes.contains(peer.toString())) {
            _log('${c.name}: route died; looking for a new one');
            c.peerRoute = null;
            c.peerRouteB64 = null;
            _serial('sync ${c.name}', () => _sync(c));
          }
        }
      default:
        break;
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    unawaited(_updates?.cancel());
    super.dispose();
  }
}
