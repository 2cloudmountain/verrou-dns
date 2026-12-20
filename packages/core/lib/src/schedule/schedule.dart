import 'package:meta/meta.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/schedule/time_range.dart';
import 'package:verroudns_core/src/schedule/week_coverage.dart';
import 'package:verroudns_core/src/time/time_zone.dart';

/// When a block applies: always, or on weekly time ranges.
///
/// Schedules are evaluated on the machine's wall-clock time (via an injected
/// [TimeZoneResolver]) at an instant that comes from the trusted clock.
@immutable
sealed class Schedule {
  const Schedule();

  factory Schedule.fromJson(JsonMap json) {
    final type = readField<String>(json, 'type');
    return switch (type) {
      'always' => const AlwaysSchedule(),
      'weekly' => WeeklySchedule.fromJson(json),
      _ => throw FormatException('Unknown schedule type "$type"'),
    };
  }

  /// The covered part of the week, normalized (sorted, merged).
  WeekCoverage get coverage;

  /// Whether the schedule covers [instant] in [zone].
  bool isActiveAt(DateTime instant, TimeZoneResolver zone) =>
      coverage.coversWallTime(wallTimeAt(instant, zone));

  /// First instant strictly after [instant] at which [isActiveAt] changes,
  /// or `null` if it never changes within [horizon].
  ///
  /// Handles midnight crossing, week wrap-around and daylight saving
  /// transitions (a range starting in a skipped hour starts when the clock
  /// jumps; a range in a repeated hour applies twice).
  DateTime? nextTransitionAfter(
    DateTime instant,
    TimeZoneResolver zone, {
    Duration horizon = const Duration(days: 8),
  }) => nextCoverageTransition(coverage, instant.toUtc(), zone, horizon);

  /// Whether this schedule covers at least all the time [other] covers,
  /// day by day. Used by the hardening rules.
  bool isSupersetOf(Schedule other) => coverage.contains(other.coverage);

  JsonMap toJson();
}

/// Always active.
@immutable
final class AlwaysSchedule extends Schedule {
  const AlwaysSchedule();

  @override
  WeekCoverage get coverage => WeekCoverage.full;

  @override
  JsonMap toJson() => {'type': 'always'};

  @override
  bool operator ==(Object other) => other is AlwaysSchedule;

  @override
  int get hashCode => (AlwaysSchedule).hashCode;

  @override
  String toString() => 'AlwaysSchedule';
}

/// Active on the given time ranges of each weekday. Several ranges per day
/// are allowed, overlapping or not. A day without ranges is never active
/// (except for the end of a previous day's range crossing midnight).
@immutable
final class WeeklySchedule extends Schedule {
  WeeklySchedule(Map<Weekday, Iterable<TimeRange>> days)
    : days = Map.unmodifiable({
        for (final day in Weekday.values)
          if (days[day] case final ranges? when ranges.isNotEmpty)
            day: List<TimeRange>.unmodifiable(
              ranges.toList()..sort(_compareRanges),
            ),
      });

  factory WeeklySchedule.fromJson(JsonMap json) {
    final rawDays = asJsonMap(json['days'], 'schedule.days');
    return WeeklySchedule({
      for (final MapEntry(:key, :value) in rawDays.entries)
        Weekday.fromJsonKey(key): [
          for (final item in asJsonList(value, 'schedule.days.$key'))
            TimeRange.fromJson(asJsonMap(item, 'schedule.days.$key')),
        ],
    });
  }

  /// Ranges per day, sorted by start. Days without ranges are absent.
  final Map<Weekday, List<TimeRange>> days;

  late final WeekCoverage _coverage = WeekCoverage.fromRanges([
    for (final MapEntry(key: day, value: ranges) in days.entries)
      for (final range in ranges) (day, range),
  ]);

  @override
  WeekCoverage get coverage => _coverage;

  @override
  JsonMap toJson() => {
    'type': 'weekly',
    'days': {
      for (final MapEntry(key: day, value: ranges) in days.entries)
        day.jsonKey: [for (final r in ranges) r.toJson()],
    },
  };

  @override
  bool operator ==(Object other) {
    if (other is! WeeklySchedule || other.days.length != days.length) {
      return false;
    }
    for (final MapEntry(key: day, value: ranges) in days.entries) {
      final otherRanges = other.days[day];
      if (otherRanges == null || otherRanges.length != ranges.length) {
        return false;
      }
      for (var i = 0; i < ranges.length; i++) {
        if (ranges[i] != otherRanges[i]) return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll([
    for (final MapEntry(key: day, value: ranges) in days.entries) ...[
      day,
      ...ranges,
    ],
  ]);

  @override
  String toString() => 'WeeklySchedule($days)';

  static int _compareRanges(TimeRange a, TimeRange b) {
    final byStart = a.startMinute.compareTo(b.startMinute);
    return byStart != 0 ? byStart : a.endMinute.compareTo(b.endMinute);
  }
}
