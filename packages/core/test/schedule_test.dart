import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  test('helper monday() is a Monday', () {
    expect(monday(0).weekday, DateTime.monday);
  });

  group('TimeRange', () {
    test('parses HH:MM and accepts 24:00 as an end', () {
      final range = TimeRange.parse('09:30', '24:00');
      expect(range.startMinute, 570);
      expect(range.endMinute, 1440);
      expect(range.crossesMidnight, isFalse);
      expect(range.duration, const Duration(hours: 14, minutes: 30));
    });

    test('a range ending before its start crosses midnight', () {
      final range = TimeRange.parse('22:00', '02:00');
      expect(range.crossesMidnight, isTrue);
      expect(range.duration, const Duration(hours: 4));
    });

    test('22:00–00:00 crosses midnight with an empty next-day part', () {
      final range = TimeRange.parse('22:00', '00:00');
      expect(range.crossesMidnight, isTrue);
      expect(range.duration, const Duration(hours: 2));
    });

    for (final (start, end) in [
      ('24:00', '02:00'),
      ('10:00', '10:00'),
      ('25:00', '26:00'),
      ('7:00', '08:00'),
      ('07:60', '08:00'),
      ('07:00', '24:01'),
      ('ab:cd', '08:00'),
    ]) {
      test('rejects $start–$end', () {
        expect(
          () => TimeRange.parse(start, end),
          throwsA(
            isA<RuleViolationException>().having((e) => e.codes, 'codes', [
              ErrorCodes.invalidTimeRange,
            ]),
          ),
        );
      });
    }

    test('round-trips through JSON', () {
      final range = TimeRange.parse('22:15', '01:45');
      expect(TimeRange.fromJson(range.toJson()), range);
      expect(range.toJson(), {'start': '22:15', 'end': '01:45'});
    });
  });

  group('isActiveAt', () {
    test('AlwaysSchedule is active at any time', () {
      for (final t in [monday(0), monday(12, 34, 3), monday(23, 59, 6)]) {
        expect(const AlwaysSchedule().isActiveAt(t, utc), isTrue);
      }
    });

    test('an empty weekly schedule is never active', () {
      final schedule = WeeklySchedule(const {});
      expect(schedule.isActiveAt(monday(12), utc), isFalse);
      expect(schedule.coverage.isEmpty, isTrue);
    });

    test('a range is half-open: active at start, inactive at end', () {
      final schedule = weekly([(Weekday.monday, '09:00', '17:00')]);
      expect(schedule.isActiveAt(monday(9), utc), isTrue);
      expect(
        schedule.isActiveAt(
          monday(17).subtract(const Duration(milliseconds: 1)),
          utc,
        ),
        isTrue,
      );
      expect(schedule.isActiveAt(monday(17), utc), isFalse);
      expect(schedule.isActiveAt(monday(8, 59), utc), isFalse);
      expect(schedule.isActiveAt(monday(10, 0, 1), utc), isFalse);
    });

    test('several ranges on the same day', () {
      final schedule = weekly([
        (Weekday.monday, '08:00', '10:00'),
        (Weekday.monday, '14:00', '16:00'),
      ]);
      expect(schedule.isActiveAt(monday(9), utc), isTrue);
      expect(schedule.isActiveAt(monday(12), utc), isFalse);
      expect(schedule.isActiveAt(monday(15), utc), isTrue);
    });

    test('a range crossing midnight spills into the next day', () {
      final schedule = weekly([(Weekday.monday, '22:00', '02:00')]);
      expect(schedule.isActiveAt(monday(21, 59), utc), isFalse);
      expect(schedule.isActiveAt(monday(22), utc), isTrue);
      expect(schedule.isActiveAt(monday(0, 0, 1), utc), isTrue); // Tue 00:00
      expect(schedule.isActiveAt(monday(1, 59, 1), utc), isTrue);
      expect(schedule.isActiveAt(monday(2, 0, 1), utc), isFalse);
      // Monday early morning is not covered (no Sunday range).
      expect(schedule.isActiveAt(monday(1), utc), isFalse);
    });

    test('a Sunday range crossing midnight spills into Monday', () {
      final schedule = weekly([(Weekday.sunday, '23:00', '01:00')]);
      expect(schedule.isActiveAt(monday(23, 30, 6), utc), isTrue); // Sun
      expect(schedule.isActiveAt(monday(0, 30), utc), isTrue); // Mon
      expect(schedule.isActiveAt(monday(1), utc), isFalse);
    });

    test('00:00–24:00 covers the whole day', () {
      final schedule = weekly([(Weekday.monday, '00:00', '24:00')]);
      expect(schedule.isActiveAt(monday(0), utc), isTrue);
      expect(schedule.isActiveAt(monday(23, 59), utc), isTrue);
      expect(schedule.isActiveAt(monday(0, 0, 1), utc), isFalse);
    });

    test('overlapping ranges are merged', () {
      final schedule = weekly([
        (Weekday.monday, '08:00', '12:00'),
        (Weekday.monday, '10:00', '14:00'),
      ]);
      expect(schedule.coverage.intervals, [(start: 480, end: 840)]);
    });

    test('uses the wall-clock time of the zone', () {
      final schedule = weekly([(Weekday.monday, '09:00', '10:00')]);
      const plusOne = FixedOffsetZone(Duration(hours: 1));
      // 08:30 UTC is 09:30 at UTC+1.
      expect(schedule.isActiveAt(monday(8, 30), plusOne), isTrue);
      expect(schedule.isActiveAt(monday(8, 30), utc), isFalse);
    });

    test('follows summer time (CEST) in the Paris zone', () {
      final schedule = weekly([(Weekday.wednesday, '09:00', '17:00')]);
      // 2026-07-01 is a Wednesday; 07:30 UTC = 09:30 CEST.
      final t = DateTime.utc(2026, 7, 1, 7, 30);
      expect(t.weekday, DateTime.wednesday);
      expect(schedule.isActiveAt(t, const Paris2026Zone()), isTrue);
      expect(schedule.isActiveAt(t, utc), isFalse);
    });
  });

  group('isSupersetOf', () {
    final workHours = weekly([(Weekday.monday, '09:00', '17:00')]);

    test('always covers everything', () {
      expect(const AlwaysSchedule().isSupersetOf(workHours), isTrue);
      expect(workHours.isSupersetOf(const AlwaysSchedule()), isFalse);
    });

    test('a weekly schedule covering the whole week equals always', () {
      final allWeek = weekly([
        for (final day in Weekday.values) (day, '00:00', '24:00'),
      ]);
      expect(allWeek.coverage.isFull, isTrue);
      expect(allWeek.isSupersetOf(const AlwaysSchedule()), isTrue);
    });

    test('a wider range is a superset, a narrower one is not', () {
      final wider = weekly([(Weekday.monday, '08:00', '18:00')]);
      final narrower = weekly([(Weekday.monday, '10:00', '17:00')]);
      expect(wider.isSupersetOf(workHours), isTrue);
      expect(narrower.isSupersetOf(workHours), isFalse);
      expect(workHours.isSupersetOf(workHours), isTrue);
    });

    test('moving a range to another day is not a superset', () {
      final tuesday = weekly([(Weekday.tuesday, '09:00', '17:00')]);
      expect(tuesday.isSupersetOf(workHours), isFalse);
    });

    test('adding a day is a superset', () {
      final more = weekly([
        (Weekday.monday, '09:00', '17:00'),
        (Weekday.saturday, '10:00', '12:00'),
      ]);
      expect(more.isSupersetOf(workHours), isTrue);
    });

    test('splitting a range in two pieces covering the same time is fine', () {
      final split = weekly([
        (Weekday.monday, '09:00', '13:00'),
        (Weekday.monday, '13:00', '17:00'),
      ]);
      expect(split.isSupersetOf(workHours), isTrue);
    });

    test('a gap in the middle is a reduction', () {
      final gap = weekly([
        (Weekday.monday, '09:00', '12:00'),
        (Weekday.monday, '13:00', '17:00'),
      ]);
      expect(gap.isSupersetOf(workHours), isFalse);
    });

    test('midnight crossing equals two same-day ranges', () {
      final crossing = weekly([(Weekday.monday, '22:00', '02:00')]);
      final split = weekly([
        (Weekday.monday, '22:00', '24:00'),
        (Weekday.tuesday, '00:00', '02:00'),
      ]);
      expect(split.isSupersetOf(crossing), isTrue);
      expect(crossing.isSupersetOf(split), isTrue);
    });

    test('Sunday→Monday crossing equals its two halves', () {
      final crossing = weekly([(Weekday.sunday, '23:00', '01:00')]);
      final split = weekly([
        (Weekday.sunday, '23:00', '24:00'),
        (Weekday.monday, '00:00', '01:00'),
      ]);
      expect(split.isSupersetOf(crossing), isTrue);
      expect(crossing.isSupersetOf(split), isTrue);
    });

    test('anything is a superset of an empty schedule', () {
      expect(workHours.isSupersetOf(WeeklySchedule(const {})), isTrue);
      expect(WeeklySchedule(const {}).isSupersetOf(workHours), isFalse);
    });
  });

  group('JSON', () {
    test('weekly schedule round-trips', () {
      final schedule = weekly([
        (Weekday.monday, '09:00', '17:00'),
        (Weekday.monday, '20:00', '22:00'),
        (Weekday.sunday, '23:00', '01:00'),
      ]);
      final decoded = Schedule.fromJson(
        jsonDecode(jsonEncode(schedule.toJson())) as JsonMap,
      );
      expect(decoded, schedule);
      expect(decoded.toJson(), {
        'type': 'weekly',
        'days': {
          'mon': [
            {'start': '09:00', 'end': '17:00'},
            {'start': '20:00', 'end': '22:00'},
          ],
          'sun': [
            {'start': '23:00', 'end': '01:00'},
          ],
        },
      });
    });

    test('always schedule round-trips', () {
      expect(
        Schedule.fromJson(const AlwaysSchedule().toJson()),
        const AlwaysSchedule(),
      );
    });

    test('ranges are sorted, so equality does not depend on input order', () {
      final a = weekly([
        (Weekday.monday, '14:00', '16:00'),
        (Weekday.monday, '08:00', '10:00'),
      ]);
      final b = weekly([
        (Weekday.monday, '08:00', '10:00'),
        (Weekday.monday, '14:00', '16:00'),
      ]);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('unknown type or weekday is a FormatException', () {
      expect(
        () => Schedule.fromJson(const {'type': 'monthly'}),
        throwsFormatException,
      );
      expect(
        () => Schedule.fromJson(const {
          'type': 'weekly',
          'days': {'lun': <Object?>[]},
        }),
        throwsFormatException,
      );
      expect(
        () => Schedule.fromJson(const {'type': 'weekly', 'days': 'mon'}),
        throwsFormatException,
      );
    });
  });
}
