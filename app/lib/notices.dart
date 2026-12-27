// What a conversation notes between the messages: a missed call, a relay
// offered, a member who left. Kept as which notice it is and what it is
// about, and put into words when shown, so that it reads in the language in
// use now and not in the one it was written in.
import 'dart:ui';

import 'call.dart';
import 'l10n.dart';

typedef _Words = String Function(AppLocalizations t, List<String> about);

/// Every notice, under the name it is saved with, how many things it is
/// about, and its words. A name saved once must go on meaning the same.
final Map<String, (int, _Words)> _notices = {
  'callMissed': (0, (t, a) => t.enMissedCall),
  'callMissedAcceptRelay': (0, (t, a) => t.enMissedCallAcceptRelay),
  'callNoAnswer': (0, (t, a) => t.enNoAnswer),
  'callDeclinedBy': (1, (t, a) => t.enCallDeclinedBy(a[0])),
  'callInAnother': (1, (t, a) => t.enInAnotherCall(a[0])),
  'callNotAccepted': (1, (t, a) => t.enNoCallNotAccepted(a[0])),
  'callNoRelay': (1, (t, a) => t.enNoCallNoRelay(a[0])),
  'callYouDeclined': (0, (t, a) => t.enYouDeclinedCall),
  'callCancelled': (0, (t, a) => t.enCallCancelled),
  'callFailedRelay': (0, (t, a) => t.enCallFailedRelay),
  'callEnded': (0, (t, a) => t.enCallEnded),
  _cutOff: (1, (t, a) => t.enCallCutOff(a[0])),
  _lasted: (1, (t, a) => t.enCallLasted(a[0])),
  'relayYouOffered': (2, (t, a) => t.enYouOfferedRelay(a[0], a[1])),
  'relayYouProposed': (1, (t, a) => t.enYouProposedRelay(a[0])),
  'relayYouAccepted': (1, (t, a) => t.enYouAcceptedRelay(a[0])),
  'relayYouDeclined': (0, (t, a) => t.enYouDeclinedRelay),
  'relayYouStopped': (0, (t, a) => t.enYouStoppedRelay),
  'relayOverTor': (2, (t, a) => t.enRelayUsedOverTor(a[0], a[1])),
  'relayTheyOffer': (2, (t, a) => t.enTheyOfferRelay(a[0], a[1])),
  'relayTheyPropose': (2, (t, a) => t.enTheyProposeRelay(a[0], a[1])),
  'relayTheyAccepted': (1, (t, a) => t.enTheyAcceptedRelay(a[0])),
  'relayAcceptAgain': (1, (t, a) => t.enRelayAcceptAgain(a[0])),
  'relayTheyDeclined': (1, (t, a) => t.enTheyDeclinedRelay(a[0])),
  'relayTheyStopped': (1, (t, a) => t.enTheyStoppedRelay(a[0])),
  'relayWithoutOurs': (1, (t, a) => t.enWithoutYourRelay(a[0])),
  'torOffOwnRelay': (1, (t, a) => t.enWithoutTorOwnRelay(a[0])),
  'torOffNetwork': (1, (t, a) => t.enWithoutTorNetwork(a[0])),
  'groupChangedSinceBackup': (0, (t, a) => t.enGroupChangedSinceBackup),
  'groupYouWereRemoved': (0, (t, a) => t.enYouWereRemoved),
  'groupMemberRemoved': (1, (t, a) => t.enMemberWasRemoved(a[0])),
  'groupMemberLeft': (1, (t, a) => t.enMemberLeft(a[0])),
  'groupNewKeys': (0, (t, a) => t.enGroupMovedKeys),
  'groupYouRemoved': (1, (t, a) => t.enYouRemovedMember(a[0])),
  'groupYouMadeAdmin': (1, (t, a) => t.enYouMadeAdmin(a[0])),
  'groupNoLongerAdmin': (1, (t, a) => t.enNoLongerAdmin(a[0])),
  'pictureNotKept': (
    3,
    (t, a) => t.enPictureNotKept(a[0], int.parse(a[1]), int.parse(a[2])),
  ),
};

/// These two are about a time, kept in seconds
const _lasted = 'callLasted';
const _cutOff = 'callCutOff';

class Notice {
  Notice(this.name, [this.about = const []])
    : assert(_notices[name]?.$1 == about.length, name);

  /// A call that lasted [d], and was [cut] off or ended by someone
  Notice.call(Duration d, {bool cut = false})
    : this(cut ? _cutOff : _lasted, ['${d.inSeconds}']);

  final String name;
  final List<String> about;

  /// The names of all there are
  static Iterable<String> get names => _notices.keys;

  /// How many things the notice of that name is about
  static int count(String name) => _notices[name]!.$1;

  /// One as [toJson] made it; null if it is none this version knows
  static Notice? fromJson(Object? j) {
    if (j is! List || j.isEmpty || j.any((e) => e is! String)) return null;
    final [name, ...about] = j.cast<String>();
    if (_notices[name]?.$1 != about.length) return null;
    final numbers = switch (name) {
      _lasted || _cutOff => about,
      'pictureNotKept' => about.skip(1),
      _ => const <String>[],
    };
    if (numbers.any((n) => int.tryParse(n) == null)) return null;
    return Notice(name, about);
  }

  List<String> toJson() => [name, ...about];

  /// The notice in the language in use
  String get text => _notices[name]!.$2(tr, [
    for (final a in about)
      name == _lasted || name == _cutOff
          ? callLength(Duration(seconds: int.parse(a)))
          : a,
  ]);

  /// The notice that an earlier version kept as the sentence [text], in
  /// whatever language it wrote it; null if it is none of these.
  static Notice? recognise(String text) {
    // English first: for long there was nothing else
    for (final language in {'en', ...languages}) {
      final patterns = _patterns[language] ??= _patternsOf(language);
      for (final (name, pattern) in patterns) {
        final match = pattern.firstMatch(text);
        if (match == null) continue;
        final about = [
          for (var i = 0; i < _notices[name]!.$1; i++) match.namedGroup('a$i')!,
        ];
        if (name == _lasted || name == _cutOff) {
          final seconds = _secondsOf(about.single, language);
          if (seconds == null) continue;
          about[0] = '$seconds';
        }
        final notice = fromJson([name, ...about]);
        if (notice != null) return notice;
      }
    }
    return null;
  }

  static final _patterns = <String, List<(String, RegExp)>>{};

  /// What the notices look like in a language, those with the most words of
  /// their own first: "Call · 5 min · cut off" is also a call of a length.
  static List<(String, RegExp)> _patternsOf(String language) {
    final t = lookupAppLocalizations(Locale(language));
    final all = [
      for (final MapEntry(key: name, value: (count, words)) in _notices.entries)
        (name, words(t, _marks.sublist(0, count))),
    ];
    int own(String s) => _marks.fold(s, (r, m) => r.replaceAll(m, '')).length;
    all.sort((a, b) => own(b.$2).compareTo(own(a.$2)));
    return [for (final (name, words) in all) (name, _pattern(words))];
  }

  /// Stand in for what a notice is about; numbers, since some have to be
  static const _marks = ['7700101', '7700202', '7700303'];

  static RegExp _pattern(String words) {
    var s = RegExp.escape(words);
    for (final (i, mark) in _marks.indexed) {
      s = s
          .replaceFirst(mark, '(?<a$i>.+)')
          // Named twice in a sentence, it is the same both times
          .replaceAll(mark, '\\k<a$i>');
    }
    return RegExp('^$s\$', dotAll: true);
  }

  static int? _secondsOf(String length, String language) {
    final t = lookupAppLocalizations(Locale(language));
    final (h, m) = (int.parse(_marks[0]), int.parse(_marks[1]));
    for (final (words, unit) in [
      (t.pgHoursMinutes(h, m), 3600),
      (t.pgMinutes(h), 60),
      (t.pgSeconds(h), 1),
    ]) {
      final match = _pattern(words).firstMatch(length);
      final first = int.tryParse(match?.namedGroup('a0') ?? '');
      if (match == null || first == null) continue;
      if (unit != 3600) return first * unit;
      final minutes = int.tryParse(match.namedGroup('a1') ?? '');
      if (minutes != null) return first * unit + minutes * 60;
    }
    return null;
  }
}
