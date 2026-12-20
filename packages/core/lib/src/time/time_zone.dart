/// Maps instants to the machine's wall-clock time.
///
/// Injected everywhere a schedule is evaluated, so tests can simulate any
/// time zone and daylight saving transitions without touching the machine.
abstract interface class TimeZoneResolver {
  /// Offset of local time from UTC at [instant].
  Duration offsetAt(DateTime instant);
}

/// The machine's own time zone, as reported by the Dart runtime.
final class SystemTimeZone implements TimeZoneResolver {
  const SystemTimeZone();

  @override
  Duration offsetAt(DateTime instant) => instant.toLocal().timeZoneOffset;
}

/// A zone with a constant offset (UTC by default).
final class FixedOffsetZone implements TimeZoneResolver {
  const FixedOffsetZone([this.offset = Duration.zero]);

  final Duration offset;

  @override
  Duration offsetAt(DateTime instant) => offset;
}

/// Wall-clock time at [instant] in [zone].
///
/// The result is a `DateTime` flagged UTC whose fields (weekday, hour, ...)
/// are the local wall-clock fields. It must not be used as an instant.
DateTime wallTimeAt(DateTime instant, TimeZoneResolver zone) =>
    DateTime.fromMillisecondsSinceEpoch(
      instant.millisecondsSinceEpoch + zone.offsetAt(instant).inMilliseconds,
      isUtc: true,
    );

/// First instant after [from] (and before [limit]) whose UTC offset in
/// [zone] differs from [offset], or `null`.
///
/// Samples every [step], then binary-searches to the millisecond. Assumes
/// the offset does not change twice within one [step].
DateTime? nextOffsetChange(
  TimeZoneResolver zone,
  DateTime from,
  Duration offset,
  DateTime limit, {
  Duration step = const Duration(hours: 1),
}) {
  var low = from;
  while (low.isBefore(limit)) {
    var high = low.add(step);
    if (high.isAfter(limit)) high = limit;
    if (zone.offsetAt(high) != offset) {
      var lo = low.millisecondsSinceEpoch;
      var hi = high.millisecondsSinceEpoch;
      while (hi - lo > 1) {
        final mid = lo + (hi - lo) ~/ 2;
        final midTime = DateTime.fromMillisecondsSinceEpoch(mid, isUtc: true);
        if (zone.offsetAt(midTime) == offset) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
      return DateTime.fromMillisecondsSinceEpoch(hi, isUtc: true);
    }
    low = high;
  }
  return null;
}
