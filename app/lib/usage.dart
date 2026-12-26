// What Kast has sent and received, per day, from Android's own counters.
//
// Android counts an app's bytes since the phone started and forgets them at a
// restart. This keeps the difference between two readings in the day it was
// read, so the totals survive restarts of the phone and of the app.

import 'l10n.dart';

/// One day's bytes, or the sum of several days
class UsageDay {
  UsageDay({
    this.received = 0,
    this.sent = 0,
    this.metered = 0,
    this.relay = 0,
  });

  factory UsageDay.fromJson(Object? j) {
    final l = j is List ? j : const <Object?>[];
    int at(int i) => i < l.length && l[i] is num ? (l[i]! as num).toInt() : 0;
    return UsageDay(received: at(0), sent: at(1), metered: at(2), relay: at(3));
  }

  int received;
  int sent;

  /// Of the total, what went over a network Android calls metered
  int metered;

  /// Of the total, what went while a personal relay was in use
  int relay;

  int get total => received + sent;

  void add(UsageDay other) {
    received += other.received;
    sent += other.sent;
    metered += other.metered;
    relay += other.relay;
  }

  List<int> toJson() => [received, sent, metered, relay];
}

/// The day a moment falls in, in local time, as 2026-12-22
String usageDayOf(DateTime t) =>
    '${t.year.toString().padLeft(4, '0')}-'
    '${t.month.toString().padLeft(2, '0')}-'
    '${t.day.toString().padLeft(2, '0')}';

class Usage {
  Usage();

  factory Usage.fromJson(Map<String, dynamic> j) {
    final u = Usage()
      ..since = j['since'] as String?
      .._lastReceived = (j['rx'] as num?)?.toInt()
      .._lastSent = (j['tx'] as num?)?.toInt();
    final days = j['days'];
    if (days is Map) {
      for (final e in days.entries) {
        u.days['${e.key}'] = UsageDay.fromJson(e.value);
      }
    }
    return u;
  }

  /// Days are kept this long
  static const keepDays = 90;

  final Map<String, UsageDay> days = {};

  /// The first day counted
  String? since;

  int? _lastReceived;
  int? _lastSent;

  /// Take a reading of Android's counters. Returns whether anything was added.
  bool sample(
    int received,
    int sent,
    DateTime now, {
    required bool metered,
    required bool relay,
  }) {
    final day = usageDayOf(now);
    since ??= day;
    final lastReceived = _lastReceived;
    final lastSent = _lastSent;
    _lastReceived = received;
    _lastSent = sent;
    if (lastReceived == null || lastSent == null) {
      // The first reading: what came before it is not ours to count
      return false;
    }
    // A counter that went down means the phone restarted, and counts from
    // zero again: everything in it is new.
    final restarted = received < lastReceived || sent < lastSent;
    final dr = restarted ? received : received - lastReceived;
    final ds = restarted ? sent : sent - lastSent;
    if (dr == 0 && ds == 0) return false;
    final d = days.putIfAbsent(day, UsageDay.new)
      ..received += dr
      ..sent += ds;
    if (metered) d.metered += dr + ds;
    if (relay) d.relay += dr + ds;
    _prune(now);
    return true;
  }

  void _prune(DateTime now) {
    if (days.length <= keepDays) return;
    final oldest = usageDayOf(now.subtract(const Duration(days: keepDays)));
    days.removeWhere((day, _) => day.compareTo(oldest) < 0);
  }

  /// The last [count] days, today included, summed
  UsageDay last(int count, DateTime now) {
    final sum = UsageDay();
    for (final (_, d) in daily(count, now)) {
      sum.add(d);
    }
    return sum;
  }

  /// The last [count] days one by one, oldest first, empty days included
  List<(DateTime, UsageDay)> daily(int count, DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    return [
      for (var i = count - 1; i >= 0; i--)
        () {
          // Noon, so that a change of clocks does not skip or repeat a day
          final t = DateTime(today.year, today.month, today.day - i, 12);
          return (t, days[usageDayOf(t)] ?? UsageDay());
        }(),
    ];
  }

  /// Everything kept
  UsageDay get all {
    final sum = UsageDay();
    days.values.forEach(sum.add);
    return sum;
  }

  /// Forget the totals, and count from [now]
  void reset(DateTime now) {
    days.clear();
    since = usageDayOf(now);
  }

  Map<String, dynamic> toJson() => {
    'since': since,
    'rx': _lastReceived,
    'tx': _lastSent,
    'days': {for (final e in days.entries) e.key: e.value.toJson()},
  };
}

/// 1.2 MB, 340 kB: decimal units, as Android's own data usage screen shows
String usageBytes(int bytes) => bytes >= 999500000
    ? tr.pgGigabytes((bytes / 1e9).toStringAsFixed(2))
    : bytes >= 999500
    ? tr.pgMegabytes((bytes / 1e6).toStringAsFixed(1))
    : bytes >= 1000
    ? tr.pgKilobytes('${(bytes / 1000).round()}')
    : tr.pgBytes('$bytes');
