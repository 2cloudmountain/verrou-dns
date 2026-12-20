import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// How one stretch of a day looks on the timeline.
enum TimelineKind {
  /// The block blocks (a time range of its schedule).
  blocking,

  /// The block does not block, but its lock is in force (the freeze before
  /// a time range of a lock during the time ranges): it cannot be changed.
  frozen,
}

/// A stretch of one day, in minutes from midnight (`end` up to 1440).
@immutable
final class TimelineSegment {
  const TimelineSegment(this.kind, this.start, this.end);

  final TimelineKind kind;
  final int start;
  final int end;

  String get _range => '${_hhmm(start)}–${_hhmm(end)}';

  static String _hhmm(int minutes) =>
      '${(minutes ~/ 60).toString().padLeft(2, '0')}:'
      '${(minutes % 60).toString().padLeft(2, '0')}';

  @override
  bool operator ==(Object other) =>
      other is TimelineSegment &&
      other.kind == kind &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(kind, start, end);

  @override
  String toString() => '${kind.name} $_range';
}

/// The segments of each day of the week, Monday first: the time ranges of
/// [schedule], and the parts of [locked] (the lock's coverage, see core's
/// `lockedCoverage`) outside them.
List<List<TimelineSegment>> weekTimelineRows(
  Schedule schedule, {
  WeekCoverage? locked,
}) {
  final blocking = schedule.coverage;
  final rows = [for (var i = 0; i < 7; i++) <TimelineSegment>[]];
  void add(TimelineKind kind, int start, int end) {
    var s = start;
    while (s < end) {
      final day = s ~/ TimeRange.minutesPerDay;
      final dayEnd = (day + 1) * TimeRange.minutesPerDay;
      final e = end < dayEnd ? end : dayEnd;
      final base = day * TimeRange.minutesPerDay;
      rows[day % 7].add(TimelineSegment(kind, s - base, e - base));
      s = e;
    }
  }

  for (final i in blocking.intervals) {
    add(TimelineKind.blocking, i.start, i.end);
  }
  if (locked != null) {
    for (final i in locked.intervals) {
      // The parts of the locked interval outside every blocking one.
      var cursor = i.start;
      for (final b in blocking.intervals) {
        if (b.end <= cursor || b.start >= i.end) continue;
        if (b.start > cursor) add(TimelineKind.frozen, cursor, b.start);
        cursor = b.end > cursor ? b.end : cursor;
      }
      if (cursor < i.end) add(TimelineKind.frozen, cursor, i.end);
    }
  }
  for (final row in rows) {
    row.sort((a, b) => a.start.compareTo(b.start));
  }
  return rows;
}

/// The same, read aloud: `lundi : bloqué 08:00–12:00, gelé 07:00–08:00`.
List<String> weekTimelineDescription(List<List<TimelineSegment>> rows) => [
  for (final (i, row) in rows.indexed)
    '${weekdayLabel(Weekday.values[i])} : ${_describeDay(row)}',
];

String _describeDay(List<TimelineSegment> row) {
  if (row.isEmpty) return 'libre';
  return [
    for (final s in row)
      '${s.kind == TimelineKind.blocking ? 'bloqué' : 'gelé'} ${s._range}',
  ].join(', ');
}

/// The week at a glance: one row per day, the time ranges in color and,
/// for a lock during the time ranges, the freeze before them (PLAN §3,
/// proposal §3.1). [now] (local wall time) draws a marker.
class WeekTimeline extends StatelessWidget {
  const WeekTimeline({
    required this.schedule,
    this.locked,
    this.now,
    this.lockedAlways = false,
    super.key,
  });

  final Schedule schedule;

  /// The coverage of a lock during the time ranges (`null`: none).
  final WeekCoverage? locked;

  /// A lock "until …": the whole week is locked, whatever the schedule.
  final bool lockedAlways;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final rows = weekTimelineRows(schedule, locked: locked);
    final scheme = Theme.of(context).colorScheme;
    final small = Theme.of(context).textTheme.bodySmall;
    final description = weekTimelineDescription(rows);
    final wall = now?.toLocal();
    return Semantics(
      label: description.join(' ; '),
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(width: 40),
                for (final hour in const ['0 h', '6 h', '12 h', '18 h'])
                  Expanded(child: Text(hour, style: small)),
                Text('24 h', style: small),
              ],
            ),
            const SizedBox(height: 4),
            for (final (i, row) in rows.indexed)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    SizedBox(
                      width: 40,
                      child: Text(
                        weekdayLabel(Weekday.values[i]).substring(0, 3),
                        style: small,
                      ),
                    ),
                    Expanded(
                      child: SizedBox(
                        height: 18,
                        child: CustomPaint(
                          painter: _DayPainter(
                            segments: row,
                            blockingColor: scheme.primary,
                            frozenColor: scheme.tertiary.withValues(
                              alpha: 0.45,
                            ),
                            backgroundColor: scheme.surfaceContainerHighest,
                            lockedAlways: lockedAlways,
                            lockedColor: scheme.error,
                            nowMinute: wall != null && wall.weekday - 1 == i
                                ? wall.hour * 60 + wall.minute
                                : null,
                            nowColor: scheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 16,
              runSpacing: 4,
              children: [
                _Legend(color: scheme.primary, label: 'Bloqué'),
                if (locked != null)
                  _Legend(
                    color: scheme.tertiary.withValues(alpha: 0.45),
                    label: 'Gel : verrouillé, sans bloquer',
                  ),
                if (lockedAlways)
                  _Legend(
                    color: scheme.error,
                    label: 'Verrouillé en permanence jusqu’à la fin',
                    outline: true,
                  ),
                if (locked != null)
                  _Legend(
                    color: scheme.surfaceContainerHighest,
                    label: 'Modifiable',
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Legend extends StatelessWidget {
  const _Legend({
    required this.color,
    required this.label,
    this.outline = false,
  });

  final Color color;
  final String label;
  final bool outline;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 14,
        height: 14,
        decoration: BoxDecoration(
          color: outline ? null : color,
          border: outline ? Border.all(color: color, width: 2) : null,
          borderRadius: BorderRadius.circular(3),
        ),
      ),
      const SizedBox(width: 6),
      Text(label, style: Theme.of(context).textTheme.bodySmall),
    ],
  );
}

class _DayPainter extends CustomPainter {
  _DayPainter({
    required this.segments,
    required this.blockingColor,
    required this.frozenColor,
    required this.backgroundColor,
    required this.lockedAlways,
    required this.lockedColor,
    required this.nowMinute,
    required this.nowColor,
  });

  final List<TimelineSegment> segments;
  final Color blockingColor;
  final Color frozenColor;
  final Color backgroundColor;
  final bool lockedAlways;
  final Color lockedColor;
  final int? nowMinute;
  final Color nowColor;

  @override
  void paint(Canvas canvas, Size size) {
    const day = TimeRange.minutesPerDay;
    final radius = Radius.circular(size.height / 4);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, radius),
      Paint()..color = backgroundColor,
    );
    for (final s in segments) {
      final left = size.width * s.start / day;
      final right = size.width * s.end / day;
      canvas.drawRect(
        Rect.fromLTRB(left, 0, right, size.height),
        Paint()
          ..color = s.kind == TimelineKind.blocking
              ? blockingColor
              : frozenColor,
      );
    }
    final grid = Paint()
      ..color = nowColor.withValues(alpha: 0.12)
      ..strokeWidth = 1;
    for (var h = 6; h < 24; h += 6) {
      final x = size.width * h / 24;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    if (lockedAlways) {
      canvas.drawRRect(
        RRect.fromRectAndRadius((Offset.zero & size).deflate(1), radius),
        Paint()
          ..color = lockedColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
    if (nowMinute case final minute?) {
      final x = size.width * minute / day;
      canvas.drawLine(
        Offset(x, -2),
        Offset(x, size.height + 2),
        Paint()
          ..color = nowColor
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(_DayPainter old) =>
      old.segments != segments ||
      old.nowMinute != nowMinute ||
      old.lockedAlways != lockedAlways ||
      old.blockingColor != blockingColor;
}
