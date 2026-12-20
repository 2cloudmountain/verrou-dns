import 'package:meta/meta.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';

/// Days of the week, Monday first (same numbering as [DateTime.weekday]).
enum Weekday {
  monday('mon'),
  tuesday('tue'),
  wednesday('wed'),
  thursday('thu'),
  friday('fri'),
  saturday('sat'),
  sunday('sun');

  Weekday(this.jsonKey);

  /// Key used in JSON (`mon` ... `sun`).
  final String jsonKey;

  /// Matches [DateTime.weekday] (1 = Monday ... 7 = Sunday).
  int get isoNumber => index + 1;

  static Weekday fromJsonKey(String key) => values.firstWhere(
    (d) => d.jsonKey == key,
    orElse: () => throw FormatException('Unknown weekday "$key"'),
  );
}

/// A daily time range `start`–`end`, in minutes since midnight.
///
/// - `start` is in 00:00..23:59, `end` in 00:00..24:00, and they differ.
/// - If `end > start`, the range covers `[start, end)` of its day.
/// - Otherwise it crosses midnight: 22:00–02:00 covers day D 22:00 to
///   day D+1 02:00 (22:00–00:00 simply ends at midnight).
@immutable
final class TimeRange {
  TimeRange(this.startMinute, this.endMinute) {
    final valid =
        startMinute >= 0 &&
        startMinute < minutesPerDay &&
        endMinute >= 0 &&
        endMinute <= minutesPerDay &&
        startMinute != endMinute;
    if (!valid) {
      throw RuleViolationException.single(
        ErrorCodes.invalidTimeRange,
        'Plage horaire invalide : ${_format(startMinute)}–'
        '${_format(endMinute)} (début et fin doivent différer, '
        'entre 00:00 et 24:00).',
      );
    }
  }

  /// Parses `HH:MM` strings, e.g. `TimeRange.parse('22:00', '02:00')`.
  factory TimeRange.parse(String start, String end) =>
      TimeRange(_parse(start, allow24: false), _parse(end, allow24: true));

  factory TimeRange.fromJson(JsonMap json) => TimeRange.parse(
    readField<String>(json, 'start'),
    readField<String>(json, 'end'),
  );

  static const int minutesPerDay = 24 * 60;

  final int startMinute;
  final int endMinute;

  /// Whether the range ends on the next day.
  bool get crossesMidnight => endMinute < startMinute;

  /// Length of the range.
  Duration get duration => Duration(
    minutes: crossesMidnight
        ? endMinute + minutesPerDay - startMinute
        : endMinute - startMinute,
  );

  JsonMap toJson() => {
    'start': _format(startMinute),
    'end': _format(endMinute),
  };

  @override
  bool operator ==(Object other) =>
      other is TimeRange &&
      other.startMinute == startMinute &&
      other.endMinute == endMinute;

  @override
  int get hashCode => Object.hash(startMinute, endMinute);

  @override
  String toString() => '${_format(startMinute)}–${_format(endMinute)}';

  static final RegExp _pattern = RegExp(r'^(\d{2}):(\d{2})$');

  static int _parse(String raw, {required bool allow24}) {
    final match = _pattern.firstMatch(raw);
    final hours = match == null ? -1 : int.parse(match.group(1)!);
    final minutes = match == null ? -1 : int.parse(match.group(2)!);
    final ok =
        match != null &&
        minutes < 60 &&
        (hours < 24 || (allow24 && hours == 24 && minutes == 0));
    if (!ok) {
      throw RuleViolationException.single(
        ErrorCodes.invalidTimeRange,
        'Heure invalide : « $raw » (format attendu HH:MM, de 00:00 à 24:00).',
      );
    }
    return hours * 60 + minutes;
  }

  static String _format(int minute) {
    final h = (minute ~/ 60).toString().padLeft(2, '0');
    final m = (minute % 60).toString().padLeft(2, '0');
    return '$h:$m';
  }
}
