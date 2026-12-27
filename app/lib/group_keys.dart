// The keys of a group's messages: a new one for every message.
//
// Members of a group often have no conversation with each other, only with its
// creator. So the creator makes a secret now and then, and sends it to each
// member in their one-to-one conversation, which has a ratchet of its own.
// What is written while one secret is in use is an epoch. From the secret every
// member works out a chain for each writer, and deletes it. A chain gives each
// message its key and only goes forward: whoever takes a phone later finds no
// key of a message that phone has read.
//
// The Linux client has the same in src/group_keys.rs, and both have the same
// test of the values.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'ratchet.dart';

/// Separates these keys and texts from any other use
const groupKeysDomain = 'kast-g2';

/// Epochs kept for messages that may still come: more than two months of
/// daily ones, for a phone that was away
const maxEpochs = 64;

/// Secrets of epochs that cannot be divided yet
const maxFresh = 64;

/// A writer's chain at the start of an epoch
Uint8List groupChain(Uint8List secret, String gid, int epoch, String tag) =>
    hkdf(Uint8List(32), secret, '$groupKeysDomain|chain|$gid|$epoch|$tag', 32);

/// What a group message is bound to: the group, the record it is stored in,
/// by its tag, and its place in the keys
Uint8List groupMessageAad({
  required String gid,
  required String head,
  required int epoch,
  required String writer,
  required int first,
  required int seq,
}) => utf8.encode('$groupKeysDomain|msg|$gid|$head|$epoch|$writer|$first|$seq');

/// One writer's keys in an epoch
class GroupChain {
  GroupChain(this._chain, {this.first, this._next, Map<int, Uint8List>? kept})
    : _kept = kept ?? {};

  factory GroupChain.fromJson(Map<String, dynamic> j) => GroupChain(
    base64.decode(j['c'] as String),
    first: j['f'] as int?,
    next: j['n'] as int?,
    kept: {
      for (final e in ((j['kept'] as Map?) ?? const {}).entries)
        int.parse(e.key as String): base64.decode(e.value as String),
    },
  );

  Map<String, dynamic> toJson() => {
    'c': base64.encode(_chain),
    'f': ?first,
    'n': ?_next,
    if (_kept.isNotEmpty)
      'kept': {
        for (final e in _kept.entries) '${e.key}': base64.encode(e.value),
      },
  };

  Uint8List _chain;

  /// The number of the first message in this chain; null while it is unused
  int? first;

  /// The number the chain stands at
  int? _next;

  /// Keys of messages passed over
  final Map<int, Uint8List> _kept;

  /// The key of message [seq], and what makes it used up. Nothing changes
  /// before that is called.
  (Uint8List, void Function()) at(int seq, int from) {
    if (from > seq || first != null && first != from) {
      throw const RatchetError('its chain does not begin where it says');
    }
    if (_kept[seq] case final key?) {
      return (key, () => _kept.remove(seq));
    }
    var n = _next ?? from;
    if (seq < n) throw RatchetError('the key of #$seq is gone');
    if (seq - n > maxChainSteps) throw RatchetError('#$seq is too far ahead');
    var chain = _chain;
    final passed = <int, Uint8List>{};
    for (; n < seq; n++) {
      final (key, next) = advanceChain(chain);
      if (seq - n <= maxKeptKeys) passed[n] = key;
      chain = next;
    }
    final (key, next) = advanceChain(chain);
    return (
      key,
      () {
        first = from;
        _chain = next;
        _next = seq + 1;
        _kept.addAll(passed);
        while (_kept.length > maxKeptKeys) {
          _kept.remove(_kept.keys.reduce(min));
        }
      },
    );
  }

  void _forget(int floor) => _kept.removeWhere((seq, _) => seq <= floor);
}

/// The chains made from one secret
class GroupEpoch {
  GroupEpoch(this.epoch, this.mine, this.chains);

  factory GroupEpoch.fromJson(Map<String, dynamic> j) =>
      GroupEpoch(j['e'] as int, j['mine'] as String?, {
        for (final e in (j['chains'] as Map).entries)
          e.key as String: GroupChain.fromJson(e.value as Map<String, dynamic>),
      });

  Map<String, dynamic> toJson() => {
    'e': epoch,
    'mine': ?mine,
    'chains': {for (final e in chains.entries) e.key: e.value.toJson()},
  };

  /// Which epoch this is: a time in milliseconds that only grows
  final int epoch;

  /// The tag our own chain goes by; null if the creator does not list us
  String? mine;

  /// By the tag of the record each writer had when the epoch was made
  final Map<String, GroupChain> chains;

  /// Whether anything was written with it
  bool get used => chains.values.any((c) => c.first != null);
}

/// Creator only: a secret some members have still to be sent
class OwedSecret {
  OwedSecret(this.epoch, this.secret, this.to);

  factory OwedSecret.fromJson(Map<String, dynamic> j) => OwedSecret(
    j['e'] as int,
    j['s'] as String,
    (j['to'] as List).cast<String>().toSet(),
  );

  Map<String, dynamic> toJson() => {
    'e': epoch,
    's': secret,
    'to': [...to],
  };

  final int epoch;

  /// Base64
  final String secret;

  /// The conversations with those members, by id
  final Set<String> to;
}

/// How a message's epoch stands to the ones we have
enum EpochStanding {
  /// We have its keys
  here,

  /// Its secret has not reached us, or we cannot use it yet
  ahead,

  /// From before we were given any: before we joined, or before a backup
  before,

  /// It passed us by
  missed,
}

/// Everything one phone keeps of a group's message keys. A backup has none
/// of it.
class GroupKeys {
  GroupKeys();

  factory GroupKeys.fromJson(Map<String, dynamic>? j) {
    // Nothing kept: this comes from a backup
    if (j == null) return GroupKeys()..lost = true;
    final keys = GroupKeys()
      ..since = (j['since'] as int?) ?? 0
      ..lost = j['lost'] == true
      ..due = j['due'] == true
      ..asked = (j['asked'] as int?) ?? -1
      ..told = (j['told'] as int?) ?? 0;
    for (final e in (j['epochs'] as List?) ?? const []) {
      keys.epochs.add(GroupEpoch.fromJson(e as Map<String, dynamic>));
    }
    for (final e in ((j['fresh'] as Map?) ?? const {}).entries) {
      keys._fresh[int.parse(e.key as String)] = base64.decode(
        e.value as String,
      );
    }
    for (final o in (j['owed'] as List?) ?? const []) {
      keys.owed.add(OwedSecret.fromJson(o as Map<String, dynamic>));
    }
    return keys;
  }

  Map<String, dynamic> toJson() => {
    'epochs': [for (final e in epochs) e.toJson()],
    if (_fresh.isNotEmpty)
      'fresh': {
        for (final e in _fresh.entries) '${e.key}': base64.encode(e.value),
      },
    if (owed.isNotEmpty) 'owed': [for (final o in owed) o.toJson()],
    'since': since,
    if (lost) 'lost': true,
    if (due) 'due': true,
    if (asked >= 0) 'asked': asked,
    'told': told,
  };

  /// Newest first
  final List<GroupEpoch> epochs = [];

  /// Secrets not divided into chains yet, by epoch
  final Map<int, Uint8List> _fresh = {};

  /// Creator only: what members have still to be sent
  final List<OwedSecret> owed = [];

  /// The first epoch we were given; 0 before that
  int since = 0;

  /// We had keys before, which a backup did not bring back
  bool lost = false;

  /// Creator only: a new epoch has to be made
  bool due = false;

  /// The epoch the creator's header named when we last asked for keys
  int asked = -1;

  /// The newest epoch the creator's header has named
  int told = 0;

  int get newest => epochs.isEmpty ? 0 : epochs.first.epoch;

  /// The epoch we write in: the newest that is known to have us in it
  GroupEpoch? get _current => epochs.where((e) => e.mine != null).firstOrNull;

  /// Whether there are keys to write with
  bool get canWrite => _current != null;

  /// The tags the newest epoch was made for: what the creator's header says
  Iterable<String> get writers =>
      epochs.isEmpty ? const [] : epochs.first.chains.keys;

  /// Whether the newest epoch began before [time] and was written in
  bool worn(int time) =>
      epochs.isNotEmpty && epochs.first.epoch < time && epochs.first.used;

  /// Write in none of the epochs so far: the group moved
  void stopWriting() {
    for (final e in epochs) {
      e.mine = null;
    }
  }

  /// Whether a secret waits for the creator's header
  bool get waiting => _fresh.isNotEmpty;

  /// Whether the creator has made keys that did not reach us
  bool get behind => _fresh.isEmpty && (!canWrite || told > newest);

  /// A number for a new epoch, above every one known
  int nextEpoch(int now) =>
      [now, newest + 1, told + 1, ..._fresh.keys.map((e) => e + 1)].reduce(max);

  /// The creator sent a secret. Whether it is news.
  bool take(int epoch, Uint8List secret) {
    if (epoch <= newest || _fresh.containsKey(epoch)) return false;
    if (_fresh.length >= maxFresh) _fresh.remove(_fresh.keys.reduce(min));
    _fresh[epoch] = secret;
    if (since == 0 || epoch < since && epochs.isEmpty) since = epoch;
    return true;
  }

  /// The creator's header names epoch [told] and the tags it was made for,
  /// [listed]: work out the chains of every secret up to there, for them
  /// and for the writers in [known] besides, and delete the secrets. [own]
  /// are the tags we may go by. Only of [told] is it known which of them
  /// the others take ours to be, so an epoch before it is not written in.
  /// Whether anything changed.
  bool divide({
    required String gid,
    required int told,
    required Set<String> listed,
    required Set<String> known,
    required List<String> own,
  }) {
    if (told > this.told) this.told = told;
    final ready = _fresh.keys.where((e) => e <= told).toList()..sort();
    for (final epoch in ready) {
      final secret = _fresh.remove(epoch)!;
      if (epoch <= newest) continue;
      epochs.insert(
        0,
        GroupEpoch(
          epoch,
          epoch == told ? own.where(listed.contains).firstOrNull : null,
          {
            for (final tag in {...listed, ...known, ...own})
              tag: GroupChain(groupChain(secret, gid, epoch, tag)),
          },
        ),
      );
      secret.fillRange(0, secret.length, 0);
    }
    if (epochs.length > maxEpochs) epochs.length = maxEpochs;
    return ready.isNotEmpty;
  }

  EpochStanding standing(int epoch) {
    if (epochs.any((e) => e.epoch == epoch)) return EpochStanding.here;
    if (_fresh.containsKey(epoch) || since == 0) return EpochStanding.ahead;
    if (epoch < since) return EpochStanding.before;
    return epoch > newest ? EpochStanding.ahead : EpochStanding.missed;
  }

  /// Encrypt our message [seq] for the record with the tag [head]. The keys
  /// have to be saved before it leaves.
  Future<Map<String, dynamic>> seal(
    RatchetCrypto crypto, {
    required String gid,
    required String head,
    required int seq,
    required Uint8List plain,
  }) async {
    final epoch = _current;
    final mine = epoch?.mine;
    if (epoch == null || mine == null) {
      throw const RatchetError('there are no keys to write with yet');
    }
    final chain = epoch.chains[mine]!;
    final first = chain.first ?? seq;
    final (key, use) = chain.at(seq, first);
    use();
    final (nonce, body) = await crypto.seal(
      key,
      plain,
      groupMessageAad(
        gid: gid,
        head: head,
        epoch: epoch.epoch,
        writer: mine,
        first: first,
        seq: seq,
      ),
    );
    return {
      'gk': 2,
      'e': epoch.epoch,
      'w': mine,
      'f': first,
      'n': base64.encode(nonce),
      'c': base64.encode(body),
    };
  }

  /// Decrypt message [seq] as stored in the record with the tag [head].
  /// Whether its writer may go by the tag it names is the caller's to check.
  Future<Uint8List> open(
    RatchetCrypto crypto, {
    required String gid,
    required String head,
    required int seq,
    required int epoch,
    required String writer,
    required int first,
    required Uint8List nonce,
    required Uint8List body,
  }) async {
    final chain = epochs
        .where((e) => e.epoch == epoch)
        .firstOrNull
        ?.chains[writer];
    if (chain == null) {
      throw const RatchetError('its writer was not in the group then');
    }
    final (key, use) = chain.at(seq, first);
    final plain = await crypto.open(
      key,
      nonce,
      body,
      groupMessageAad(
        gid: gid,
        head: head,
        epoch: epoch,
        writer: writer,
        first: first,
        seq: seq,
      ),
    );
    use();
    return plain;
  }

  /// Everything up to [floor] of the writer who goes by [tags] was read:
  /// drop the keys that nothing can come for any more
  void tidy(Iterable<String> tags, int floor) {
    var past = false;
    for (final e in epochs) {
      for (final tag in tags) {
        final chain = e.chains[tag];
        if (chain == null) continue;
        if (past) {
          e.chains.remove(tag);
          continue;
        }
        chain._forget(floor);
      }
      // They turned to this epoch, and nothing from before it is missing
      past |= tags.any((t) {
        final first = e.chains[t]?.first;
        return first != null && floor >= first - 1;
      });
    }
    epochs.removeWhere((e) => e.chains.isEmpty);
  }
}
