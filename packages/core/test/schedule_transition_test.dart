import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  const paris = Paris2026Zone();

  group('nextTransitionAfter (UTC)', () {
    final workHours = weekly([(Weekday.monday, '09:00', '17:00')]);

    test('always and empty schedules have no transition', () {
      expect(const AlwaysSchedule().nextTransitionAfter(monday(8), utc), null);
      expect(
        WeeklySchedule(const {}).nextTransitionAfter(monday(8), utc),
        null,
      );
    });

    test('before a range: its start', () {
      expect(workHours.nextTransitionAfter(monday(8), utc), monday(9));
    });

    test('inside a range: its end', () {
      expect(workHours.nextTransitionAfter(monday(10), utc), monday(17));
    });

    test('exactly at a start: the end (strictly after)', () {
      expect(workHours.nextTransitionAfter(monday(9), utc), monday(17));
    });

    test('after the last range of the week: next week', () {
      expect(workHours.nextTransitionAfter(monday(17), utc), monday(9, 0, 7));
    });

    test('a range crossing midnight ends the next day', () {
      final night = weekly([(Weekday.monday, '22:00', '02:00')]);
      expect(night.nextTransitionAfter(monday(23), utc), monday(2, 0, 1));
    });

    test('adjacent ranges do not produce a transition at midnight', () {
      final split = weekly([
        (Weekday.monday, '22:00', '24:00'),
        (Weekday.tuesday, '00:00', '02:00'),
      ]);
      expect(split.nextTransitionAfter(monday(23), utc), monday(2, 0, 1));
    });

    test('no spurious transition at the Sunday→Monday wrap', () {
      final wrap = weekly([
        (Weekday.sunday, '22:00', '24:00'),
        (Weekday.monday, '00:00', '02:00'),
      ]);
      // Sunday 23:00 → Monday 02:00 of the following week.
      expect(wrap.nextTransitionAfter(monday(23, 0, 6), utc), monday(2, 0, 7));
    });

    test('a whole week built from daily ranges never transitions', () {
      final allWeek = weekly([
        for (final day in Weekday.values) (day, '00:00', '24:00'),
      ]);
      expect(allWeek.nextTransitionAfter(monday(12), utc), null);
    });

    test('accepts a non-UTC instant and returns UTC', () {
      final local = monday(8).toLocal();
      final next = workHours.nextTransitionAfter(local, utc);
      expect(next, monday(9));
      expect(next!.isUtc, isTrue);
    });
  });

  group('nextTransitionAfter across daylight saving (Paris 2026)', () {
    test('spring forward: a range starting in the skipped hour starts at '
        'the jump', () {
      // Sunday 2026-03-29: local 02:00 CET jumps to 03:00 CEST at 01:00 UTC.
      final schedule = weekly([(Weekday.sunday, '02:30', '04:00')]);
      final saturday = DateTime.utc(2026, 3, 28, 12);
      final start = schedule.nextTransitionAfter(saturday, paris);
      expect(start, Paris2026Zone.dstStart);
      expect(schedule.isActiveAt(start!, paris), isTrue);
      // Ends at 04:00 CEST = 02:00 UTC.
      expect(
        schedule.nextTransitionAfter(start, paris),
        DateTime.utc(2026, 3, 29, 2),
      );
    });

    test('spring forward: a range entirely in the skipped hour is skipped', () {
      final schedule = weekly([(Weekday.sunday, '02:00', '02:30')]);
      final saturday = DateTime.utc(2026, 3, 28, 12);
      // Next occurrence: Sunday 2026-04-05 02:00 CEST = 00:00 UTC.
      expect(
        schedule.nextTransitionAfter(saturday, paris),
        DateTime.utc(2026, 4, 5),
      );
    });

    test('fall back: a range in the repeated hour applies twice', () {
      // Sunday 2026-10-25: local 03:00 CEST goes back to 02:00 CET at
      // 01:00 UTC, so 02:00–02:30 local happens twice.
      final schedule = weekly([(Weekday.sunday, '02:00', '02:30')]);
      var t = DateTime.utc(2026, 10, 24, 12);
      final transitions = <DateTime>[];
      for (var i = 0; i < 4; i++) {
        t = schedule.nextTransitionAfter(t, paris)!;
        transitions.add(t);
      }
      expect(transitions, [
        DateTime.utc(2026, 10, 25), // 02:00 CEST, on
        DateTime.utc(2026, 10, 25, 0, 30), // 02:30 CEST, off
        DateTime.utc(2026, 10, 25, 1), // 02:00 CET, on again
        DateTime.utc(2026, 10, 25, 1, 30), // 02:30 CET, off
      ]);
    });

    test('daily ranges shift by one hour in UTC after the change', () {
      final schedule = weekly([
        (Weekday.friday, '09:00', '17:00'),
        (Weekday.monday, '09:00', '17:00'),
      ]);
      // Friday 2026-03-27 18:00 UTC (CET) → Monday 30 09:00 CEST = 07:00 UTC.
      expect(
        schedule.nextTransitionAfter(DateTime.utc(2026, 3, 27, 18), paris),
        DateTime.utc(2026, 3, 30, 7),
      );
      // The previous Monday it was 08:00 UTC (CET).
      expect(
        schedule.nextTransitionAfter(DateTime.utc(2026, 3, 22, 18), paris),
        DateTime.utc(2026, 3, 23, 8),
      );
    });

    test('fall back: a range ending after the repeated hour lasts longer', () {
      // 00:00–03:00 local. At 01:00 UTC the wall clock goes from 03:00 CEST
      // back to 02:00 CET, which is still inside the range: it stays active
      // until 03:00 CET (4 real hours instead of 3).
      final schedule = weekly([(Weekday.sunday, '00:00', '03:00')]);
      final start = DateTime.utc(2026, 10, 24, 22, 30); // Sun 00:30 CEST
      expect(schedule.isActiveAt(start, paris), isTrue);
      expect(
        schedule.nextTransitionAfter(start, paris),
        DateTime.utc(2026, 10, 25, 2), // 03:00 CET
      );
    });
  });

  group('nextTransitionAfter agrees with isActiveAt (brute force)', () {
    // For random schedules and start instants: the state is constant every
    // minute until the returned transition, and differs right at it.
    final random = Random(42);

    Schedule randomSchedule() {
      final ranges = <(Weekday, String, String)>[];
      final count = random.nextInt(5);
      for (var i = 0; i < count; i++) {
        final start = random.nextInt(24 * 4) * 15;
        var end = random.nextInt(24 * 4 + 1) * 15;
        if (end == start) end = (start + 15) % (24 * 60);
        String fmt(int m) =>
            '${(m ~/ 60).toString().padLeft(2, '0')}:'
            '${(m % 60).toString().padLeft(2, '0')}';
        ranges.add((Weekday.values[random.nextInt(7)], fmt(start), fmt(end)));
      }
      return weekly(ranges);
    }

    for (final (zoneName, zone, base) in [
      ('UTC', utc, DateTime.utc(2026, 12, 3)),
      ('Paris spring', paris, DateTime.utc(2026, 3, 25)),
      ('Paris autumn', paris, DateTime.utc(2026, 10, 21)),
    ]) {
      test('in $zoneName', () {
        for (var i = 0; i < 40; i++) {
          final schedule = randomSchedule();
          final start = base.add(
            Duration(minutes: random.nextInt(7 * 24 * 60)),
          );
          final initial = schedule.isActiveAt(start, zone);
          final next = schedule.nextTransitionAfter(start, zone);
          final end = next ?? start.add(const Duration(days: 8));

          for (
            var t = start.add(const Duration(minutes: 1));
            t.isBefore(end);
            t = t.add(const Duration(minutes: 1))
          ) {
            expect(
              schedule.isActiveAt(t, zone),
              initial,
              reason: '$schedule changed at $t before $next',
            );
          }
          if (next != null) {
            expect(next.isAfter(start), isTrue);
            expect(schedule.isActiveAt(next, zone), isNot(initial));
            expect(
              schedule.isActiveAt(
                next.subtract(const Duration(milliseconds: 1)),
                zone,
              ),
              initial,
            );
          }
        }
      });
    }
  });
}
