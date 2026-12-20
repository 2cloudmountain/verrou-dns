import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// A system clock the test can set (and jump) at will.
final class FakeSystemClock implements SystemClock {
  FakeSystemClock(this.current);

  DateTime current;

  @override
  DateTime now() => current;
}

/// A monotonic clock the test advances manually.
final class FakeMonotonicClock implements MonotonicClock {
  Duration current = Duration.zero;

  void advance(Duration d) => current += d;

  @override
  Duration get elapsed => current;
}

/// Europe/Paris rules for 2026: CET (+1) and CEST (+2) from
/// 2026-03-29 01:00 UTC (02:00 → 03:00 local) to
/// 2026-10-25 01:00 UTC (03:00 → 02:00 local).
final class Paris2026Zone implements TimeZoneResolver {
  const Paris2026Zone();

  static final dstStart = DateTime.utc(2026, 3, 29, 1);
  static final dstEnd = DateTime.utc(2026, 10, 25, 1);

  @override
  Duration offsetAt(DateTime instant) =>
      !instant.isBefore(dstStart) && instant.isBefore(dstEnd)
      ? const Duration(hours: 2)
      : const Duration(hours: 1);
}

const utc = FixedOffsetZone();

/// Monday 2026-12-07 at [hour]:[minute] UTC (+ [days]).
DateTime monday(int hour, [int minute = 0, int days = 0]) =>
    DateTime.utc(2026, 12, 7 + days, hour, minute);

/// A weekly schedule built from `(day, 'HH:MM', 'HH:MM')` triples.
WeeklySchedule weekly(List<(Weekday, String, String)> ranges) {
  final days = <Weekday, List<TimeRange>>{};
  for (final (day, start, end) in ranges) {
    (days[day] ??= []).add(TimeRange.parse(start, end));
  }
  return WeeklySchedule(days);
}

/// Codes of the violations, for concise assertions.
List<String> codes(List<RuleViolation> violations) => [
  for (final v in violations) v.code,
];

/// Expects a [RuleViolationException] with exactly the given [code].
Matcher throwsViolation(String code) => throwsA(
  isA<RuleViolationException>().having((e) => e.codes, 'codes', [code]),
);

/// UTC frozen for 10 years from 2026-01-01: the default zone of test locks.
final frozenUtc = FrozenTimeZone.capture(utc, from: DateTime.utc(2026));
