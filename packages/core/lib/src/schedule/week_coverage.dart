import 'package:meta/meta.dart';
import 'package:verroudns_core/src/schedule/time_range.dart';
import 'package:verroudns_core/src/time/time_zone.dart';

/// Minutes in a week.
const int minutesPerWeek = 7 * TimeRange.minutesPerDay;

const int _msPerMinute = 60 * 1000;
const int _msPerWeek = minutesPerWeek * _msPerMinute;

/// A half-open interval `[start, end)` of minutes since Monday 00:00.
typedef WeekInterval = ({int start, int end});

/// The part of a week covered by a schedule, in wall-clock time.
///
/// Stored as sorted, disjoint, non-adjacent intervals within
/// `[0, minutesPerWeek]`. Intervals are not merged across the Sunday→Monday
/// wrap, which keeps the representation canonical.
@immutable
final class WeekCoverage {
  WeekCoverage._(List<WeekInterval> intervals)
    : intervals = List.unmodifiable(intervals);

  /// Builds the coverage of weekly ranges. A range crossing midnight spills
  /// into the next day; Sunday spills into Monday.
  factory WeekCoverage.fromRanges(Iterable<(Weekday, TimeRange)> ranges) {
    final raw = <WeekInterval>[];
    for (final (day, range) in ranges) {
      final base = day.index * TimeRange.minutesPerDay;
      final start = base + range.startMinute;
      final end =
          base +
          range.endMinute +
          (range.crossesMidnight ? TimeRange.minutesPerDay : 0);
      if (end <= minutesPerWeek) {
        raw.add((start: start, end: end));
      } else {
        raw
          ..add((start: start, end: minutesPerWeek))
          ..add((start: 0, end: end - minutesPerWeek));
      }
    }
    return WeekCoverage._(_normalize(raw));
  }

  /// The whole week.
  static final full = WeekCoverage._(const [(start: 0, end: minutesPerWeek)]);

  /// Nothing.
  static final empty = WeekCoverage._(const []);

  final List<WeekInterval> intervals;

  bool get isEmpty => intervals.isEmpty;

  bool get isFull =>
      intervals.length == 1 &&
      intervals.single.start == 0 &&
      intervals.single.end == minutesPerWeek;

  /// The union of this coverage and [other].
  WeekCoverage union(WeekCoverage other) =>
      WeekCoverage._(_normalize([...intervals, ...other.intervals]));

  /// This coverage plus, before the start of each interval, [minutes]
  /// minutes (wrapping from Monday to the previous Sunday). Used for the
  /// freeze of a mode A lock.
  ///
  /// An interval starting at Monday 00:00 may only continue one that ends
  /// on Sunday at midnight: the extra minutes it adds are then covered
  /// already by the real start's own, so the result stays exact.
  WeekCoverage expandedBefore(int minutes) {
    if (minutes <= 0 || isEmpty) return this;
    if (minutes >= minutesPerWeek) return full;
    final raw = [...intervals];
    for (final i in intervals) {
      final start = i.start - minutes;
      if (start >= 0) {
        raw.add((start: start, end: i.start));
      } else {
        raw
          ..add((start: 0, end: i.start))
          ..add((start: minutesPerWeek + start, end: minutesPerWeek));
      }
    }
    return WeekCoverage._(_normalize(raw));
  }

  /// Total covered minutes.
  int get totalMinutes =>
      intervals.fold(0, (sum, i) => sum + (i.end - i.start));

  /// Whether the wall-clock time [wall] (see [wallTimeAt]) is covered.
  bool coversWallTime(DateTime wall) => coversMs(msOfWeek(wall));

  /// Whether the millisecond [ms] since Monday 00:00 is covered.
  bool coversMs(int ms) => intervals.any(
    (i) => i.start * _msPerMinute <= ms && ms < i.end * _msPerMinute,
  );

  /// Whether every covered minute of [other] is covered by this one.
  bool contains(WeekCoverage other) => other.intervals.every(
    (o) => intervals.any((i) => i.start <= o.start && o.end <= i.end),
  );

  /// Milliseconds since Monday 00:00 of the boundaries (in `[0, week)`),
  /// sorted. A boundary may be spurious at the week wrap: callers must
  /// re-check coverage around it.
  late final List<int> boundariesMs = () {
    final set = <int>{
      for (final i in intervals) ...[
        i.start * _msPerMinute % _msPerWeek,
        i.end * _msPerMinute % _msPerWeek,
      ],
    };
    return set.toList()..sort();
  }();

  @override
  bool operator ==(Object other) {
    if (other is! WeekCoverage || other.intervals.length != intervals.length) {
      return false;
    }
    for (var i = 0; i < intervals.length; i++) {
      if (intervals[i] != other.intervals[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(intervals);

  @override
  String toString() => 'WeekCoverage($intervals)';

  static List<WeekInterval> _normalize(List<WeekInterval> raw) {
    final sorted = raw.where((i) => i.end > i.start).toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    final merged = <WeekInterval>[];
    for (final interval in sorted) {
      if (merged.isNotEmpty && interval.start <= merged.last.end) {
        final last = merged.removeLast();
        merged.add((
          start: last.start,
          end: interval.end > last.end ? interval.end : last.end,
        ));
      } else {
        merged.add(interval);
      }
    }
    return merged;
  }
}

/// Milliseconds since Monday 00:00 of a wall-clock time (see [wallTimeAt]).
int msOfWeek(DateTime wall) =>
    (wall.weekday - 1) * TimeRange.minutesPerDay * _msPerMinute +
    wall.hour * 60 * _msPerMinute +
    wall.minute * _msPerMinute +
    wall.second * 1000 +
    wall.millisecond;

/// See `Schedule.nextTransitionAfter`. [start] must be UTC.
DateTime? nextCoverageTransition(
  WeekCoverage coverage,
  DateTime start,
  TimeZoneResolver zone,
  Duration horizon,
) {
  if (coverage.isEmpty || coverage.isFull) return null;

  bool activeAt(DateTime t) => coverage.coversWallTime(wallTimeAt(t, zone));

  final initial = activeAt(start);
  final limit = start.add(horizon);
  var segmentStart = start;

  while (segmentStart.isBefore(limit)) {
    // Within a segment the UTC offset is constant, so wall time advances
    // exactly like the instant and boundaries can be computed directly.
    final offset = zone.offsetAt(segmentStart);
    final offsetChange = nextOffsetChange(zone, segmentStart, offset, limit);
    final segmentEnd = offsetChange ?? limit;

    var cursor = segmentStart;
    while (true) {
      final wallMs = msOfWeek(
        DateTime.fromMillisecondsSinceEpoch(
          cursor.millisecondsSinceEpoch + offset.inMilliseconds,
          isUtc: true,
        ),
      );
      final candidate = cursor.add(
        Duration(milliseconds: _nextBoundaryDelta(coverage, wallMs)),
      );
      if (!candidate.isBefore(segmentEnd)) break;
      if (activeAt(candidate) != initial) return candidate;
      cursor = candidate;
    }

    if (offsetChange == null) return null;
    // The wall clock jumps at a DST change: the state may flip right there.
    if (activeAt(offsetChange) != initial) return offsetChange;
    segmentStart = offsetChange;
  }
  return null;
}

/// Smallest strictly positive delay from [wallMs] to the next boundary.
int _nextBoundaryDelta(WeekCoverage coverage, int wallMs) {
  var best = _msPerWeek;
  for (final boundary in coverage.boundariesMs) {
    var delta = (boundary - wallMs) % _msPerWeek;
    if (delta == 0) delta = _msPerWeek;
    if (delta < best) best = delta;
  }
  return best;
}
