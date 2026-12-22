import 'package:flutter_test/flutter_test.dart';
import 'package:kast_app/usage.dart';

void main() {
  final day1 = DateTime(2026, 12, 22, 10);

  test('the first reading counts nothing, later ones the difference', () {
    final u = Usage();
    expect(u.sample(5000, 3000, day1, metered: false, relay: false), isFalse);
    expect(u.sample(6000, 3500, day1, metered: false, relay: false), isTrue);
    final d = u.last(1, day1);
    expect((d.received, d.sent, d.total), (1000, 500, 1500));
    expect(u.since, '2026-12-22');
  });

  test('a restart of the phone starts the counters from zero', () {
    final u = Usage()
      ..sample(5000, 3000, day1, metered: false, relay: false)
      ..sample(6000, 3500, day1, metered: false, relay: false)
      ..sample(200, 100, day1, metered: false, relay: false);
    expect(u.last(1, day1).total, 1500 + 300);
  });

  test('metered and relay parts are kept apart from the total', () {
    final u = Usage()
      ..sample(0, 0, day1, metered: false, relay: false)
      ..sample(100, 0, day1, metered: true, relay: false)
      ..sample(100, 50, day1, metered: false, relay: true);
    final d = u.last(1, day1);
    expect((d.total, d.metered, d.relay), (150, 100, 50));
  });

  test('days add up over periods and survive saving', () {
    final u = Usage()..sample(0, 0, day1, metered: false, relay: false);
    for (var i = 0; i < 10; i++) {
      u.sample(
        (i + 1) * 1000,
        0,
        day1.add(Duration(days: i)),
        metered: false,
        relay: false,
      );
    }
    final now = day1.add(const Duration(days: 9));
    final back = Usage.fromJson(u.toJson());
    expect(back.last(1, now).total, 1000);
    expect(back.last(7, now).total, 7000);
    expect(back.last(30, now).total, 10000);
    expect(back.all.total, 10000);
    expect(back.daily(7, now).length, 7);
    // The counters carry on from where they were
    back.sample(10500, 0, now, metered: false, relay: false);
    expect(back.last(1, now).total, 1500);
  });

  test('old days are dropped, and a reset forgets all', () {
    final u = Usage()..sample(0, 0, day1, metered: false, relay: false);
    for (var i = 0; i < 120; i++) {
      u.sample(
        (i + 1) * 10,
        0,
        day1.add(Duration(days: i)),
        metered: false,
        relay: false,
      );
    }
    expect(u.days.length, lessThanOrEqualTo(Usage.keepDays + 1));
    u.reset(day1);
    expect(u.all.total, 0);
  });

  test('sizes read like Android’s', () {
    expect(usageBytes(512), '512 B');
    expect(usageBytes(340000), '340 kB');
    expect(usageBytes(1234567), '1.2 MB');
    expect(usageBytes(2500000000), '2.50 GB');
  });
}
