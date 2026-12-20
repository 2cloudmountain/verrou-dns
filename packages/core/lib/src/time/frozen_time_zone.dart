import 'package:meta/meta.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/time/time_zone.dart';

/// One UTC offset change of a [FrozenTimeZone].
typedef OffsetTransition = ({DateTime at, Duration offset});

/// The machine's time zone as it was when a lock was created: its UTC
/// offsets (daylight saving changes included) from [validFrom] to
/// [validUntil].
///
/// Locked blocks are evaluated with this zone, so changing the system time
/// zone during a lock has no effect (it would otherwise shift the ranges of
/// scheduled blocks). Beyond [validUntil] the zone is unknown and locked
/// blocks are considered active (fail-closed).
@immutable
final class FrozenTimeZone implements TimeZoneResolver {
  FrozenTimeZone({
    required DateTime validFrom,
    required DateTime validUntil,
    required this.initialOffset,
    required Iterable<OffsetTransition> transitions,
  }) : validFrom = validFrom.toUtc(),
       validUntil = validUntil.toUtc(),
       transitions = List.unmodifiable([
         for (final t in transitions) (at: t.at.toUtc(), offset: t.offset),
       ]) {
    final problem = _inconsistency(
      this.validFrom,
      this.validUntil,
      this.transitions,
    );
    if (problem != null) throw ArgumentError(problem);
  }

  /// Records the offsets of [zone] from [from] for [horizon].
  ///
  /// Samples every 6 hours (offsets never change twice within 6 hours) and
  /// pins each change to the millisecond.
  factory FrozenTimeZone.capture(
    TimeZoneResolver zone, {
    required DateTime from,
    Duration horizon = defaultHorizon,
  }) {
    final start = from.toUtc();
    final limit = start.add(horizon);
    final initial = zone.offsetAt(start);
    final transitions = <OffsetTransition>[];
    var cursor = start;
    var offset = initial;
    while (true) {
      final change = nextOffsetChange(
        zone,
        cursor,
        offset,
        limit,
        step: const Duration(hours: 6),
      );
      if (change == null) break;
      offset = zone.offsetAt(change);
      transitions.add((at: change, offset: offset));
      cursor = change;
    }
    return FrozenTimeZone(
      validFrom: start,
      validUntil: limit,
      initialOffset: initial,
      transitions: transitions,
    );
  }

  /// Throws a [FormatException] for inconsistent data too (the constructor
  /// would throw an [ArgumentError]), so a damaged file or message only
  /// gives the defined error.
  factory FrozenTimeZone.fromJson(JsonMap json) {
    final validFrom = readInstant(json, 'validFrom');
    final validUntil = readInstant(json, 'validUntil');
    final initialOffset = Duration(
      seconds: readField<int>(json, 'offsetSeconds'),
    );
    final transitions = [
      for (final (i, raw) in readList<Object?>(json, 'transitions').indexed)
        _transitionFromJson(asJsonMap(raw, 'timeZone.transitions[$i]')),
    ];
    final problem = _inconsistency(validFrom, validUntil, transitions);
    if (problem != null) throw FormatException('timeZone: $problem');
    return FrozenTimeZone(
      validFrom: validFrom,
      validUntil: validUntil,
      initialOffset: initialOffset,
      transitions: transitions,
    );
  }

  /// About 10 years: far beyond any sensible lock.
  static const defaultHorizon = Duration(days: 3653);

  final DateTime validFrom;
  final DateTime validUntil;

  /// Offset at [validFrom].
  final Duration initialOffset;

  /// Offset changes after [validFrom], in order.
  final List<OffsetTransition> transitions;

  /// Whether the zone is known at [instant].
  bool covers(DateTime instant) => instant.isBefore(validUntil);

  /// Offset at [instant]. Outside the frozen period, the nearest known
  /// offset; callers must check [covers] first.
  @override
  Duration offsetAt(DateTime instant) {
    var offset = initialOffset;
    for (final t in transitions) {
      if (instant.isBefore(t.at)) break;
      offset = t.offset;
    }
    return offset;
  }

  JsonMap toJson() => {
    'validFrom': writeInstant(validFrom),
    'validUntil': writeInstant(validUntil),
    'offsetSeconds': initialOffset.inSeconds,
    'transitions': [
      for (final t in transitions)
        {'at': writeInstant(t.at), 'offsetSeconds': t.offset.inSeconds},
    ],
  };

  @override
  bool operator ==(Object other) {
    if (other is! FrozenTimeZone ||
        other.validFrom != validFrom ||
        other.validUntil != validUntil ||
        other.initialOffset != initialOffset ||
        other.transitions.length != transitions.length) {
      return false;
    }
    for (var i = 0; i < transitions.length; i++) {
      if (other.transitions[i] != transitions[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    validFrom,
    validUntil,
    initialOffset,
    Object.hashAll(transitions),
  );

  @override
  String toString() =>
      'FrozenTimeZone($initialOffset, ${transitions.length} changes, '
      'until $validUntil)';

  /// Why these values cannot make a zone, or null if they can.
  static String? _inconsistency(
    DateTime validFrom,
    DateTime validUntil,
    List<OffsetTransition> transitions,
  ) {
    if (!validUntil.isAfter(validFrom)) {
      return 'validUntil must be after validFrom';
    }
    for (var i = 1; i < transitions.length; i++) {
      if (!transitions[i].at.isAfter(transitions[i - 1].at)) {
        return 'transitions must be strictly increasing';
      }
    }
    return null;
  }

  static OffsetTransition _transitionFromJson(JsonMap json) => (
    at: readInstant(json, 'at'),
    offset: Duration(seconds: readField<int>(json, 'offsetSeconds')),
  );
}
