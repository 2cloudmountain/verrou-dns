import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  const paris = Paris2026Zone();
  final newYear = DateTime.utc(2026);

  group('FrozenTimeZone.capture', () {
    test('records both 2026 daylight saving changes exactly', () {
      final zone = FrozenTimeZone.capture(
        paris,
        from: newYear,
        horizon: const Duration(days: 365),
      );
      expect(zone.initialOffset, const Duration(hours: 1));
      expect(zone.transitions, [
        (at: Paris2026Zone.dstStart, offset: const Duration(hours: 2)),
        (at: Paris2026Zone.dstEnd, offset: const Duration(hours: 1)),
      ]);
      expect(zone.validUntil, newYear.add(const Duration(days: 365)));
    });

    test('gives the same offsets as the captured zone', () {
      final zone = FrozenTimeZone.capture(paris, from: newYear);
      for (
        var t = newYear;
        t.isBefore(DateTime.utc(2027));
        t = t.add(const Duration(minutes: 37))
      ) {
        expect(zone.offsetAt(t), paris.offsetAt(t), reason: '$t');
      }
    });

    test('a fixed zone has no transitions', () {
      expect(frozenUtc.transitions, isEmpty);
      expect(frozenUtc.offsetAt(monday(12)), Duration.zero);
    });

    test('covers its horizon only', () {
      final zone = FrozenTimeZone.capture(
        paris,
        from: newYear,
        horizon: const Duration(days: 30),
      );
      expect(zone.covers(DateTime.utc(2026, 1, 30, 23)), isTrue);
      expect(zone.covers(DateTime.utc(2026, 1, 31)), isFalse);
    });

    test('captures the real system zone without error', () {
      final zone = FrozenTimeZone.capture(
        const SystemTimeZone(),
        from: newYear,
      );
      final probe = DateTime.utc(2026, 7, 1, 12);
      expect(zone.offsetAt(probe), probe.toLocal().timeZoneOffset);
    });
  });

  test('round-trips through JSON', () {
    final zone = FrozenTimeZone.capture(paris, from: newYear);
    final decoded = FrozenTimeZone.fromJson(
      jsonDecode(jsonEncode(zone.toJson())) as JsonMap,
    );
    expect(decoded, zone);
    expect(decoded.hashCode, zone.hashCode);
  });

  test('rejects inconsistent data', () {
    expect(
      () => FrozenTimeZone(
        validFrom: newYear,
        validUntil: newYear,
        initialOffset: Duration.zero,
        transitions: const [],
      ),
      throwsArgumentError,
    );
    expect(
      () => FrozenTimeZone(
        validFrom: newYear,
        validUntil: DateTime.utc(2027),
        initialOffset: Duration.zero,
        transitions: [
          (at: DateTime.utc(2026, 6), offset: Duration.zero),
          (at: DateTime.utc(2026, 3), offset: Duration.zero),
        ],
      ),
      throwsArgumentError,
    );
  });

  group('fromJson rejects inconsistent data with a FormatException', () {
    JsonMap json({
      String validFrom = '2026-01-01T00:00:00.000Z',
      String validUntil = '2027-01-01T00:00:00.000Z',
      List<String> transitions = const [],
    }) => {
      'validFrom': validFrom,
      'validUntil': validUntil,
      'offsetSeconds': 3600,
      'transitions': [
        for (final at in transitions) {'at': at, 'offsetSeconds': 7200},
      ],
    };

    test('accepts consistent data', () {
      expect(
        FrozenTimeZone.fromJson(json(transitions: ['2026-03-29T01:00:00.000Z']))
            .transitions,
        hasLength(1),
      );
    });

    test('validUntil equal to validFrom', () {
      expect(
        () => FrozenTimeZone.fromJson(
          json(validUntil: '2026-01-01T00:00:00.000Z'),
        ),
        throwsFormatException,
      );
    });

    test('validUntil before validFrom', () {
      expect(
        () => FrozenTimeZone.fromJson(
          json(validUntil: '2025-06-01T00:00:00.000Z'),
        ),
        throwsFormatException,
      );
    });

    test('transitions out of order or repeated', () {
      for (final transitions in [
        ['2026-06-01T00:00:00.000Z', '2026-03-01T00:00:00.000Z'],
        ['2026-03-01T00:00:00.000Z', '2026-03-01T00:00:00.000Z'],
      ]) {
        expect(
          () => FrozenTimeZone.fromJson(json(transitions: transitions)),
          throwsFormatException,
        );
      }
    });

    test('inside a lock, as read from the state file', () {
      final lock = Lock(
        until: DateTime.utc(2026, 6),
        exitPolicy: ExitPolicy.none(),
        timeZone: FrozenTimeZone.capture(paris, from: newYear),
      ).toJson();
      (lock['timeZone']! as JsonMap)['validUntil'] = '2025-01-01T00:00:00.000Z';
      expect(() => Lock.fromJson(lock), throwsFormatException);
    });
  });

  group('locked blocks and time zone changes', () {
    final workHours = weekly([(Weekday.monday, '09:00', '17:00')]);
    // Monday 2026-12-07 08:30 UTC = 09:30 in Paris (CET).
    final t = monday(8, 30);

    Block block({FrozenTimeZone? lockZone}) => Block(
      id: 'b',
      name: 'B',
      domains: const ['x.com'],
      schedule: workHours,
      enabled: true,
      lock: lockZone == null
          ? null
          : Lock(
              until: monday(12, 0, 30),
              exitPolicy: ExitPolicy.none(),
              timeZone: lockZone,
            ),
    );

    EvaluationTime at(DateTime trusted, TimeZoneResolver systemZone) =>
        EvaluationTime(
          trustedNow: trusted,
          bestEffortNow: trusted,
          zone: systemZone,
        );

    final frozenParis = FrozenTimeZone.capture(paris, from: newYear);

    test('a locked block ignores a change of the system time zone', () {
      final locked = block(lockZone: frozenParis);
      expect(isBlockActive(locked, at(t, paris)), isTrue);
      // The user switches the machine to UTC, where it is only 08:30.
      expect(isBlockActive(locked, at(t, utc)), isTrue);
      // ...or to UTC+10, where the working day is over.
      expect(
        isBlockActive(
          locked,
          at(t, const FixedOffsetZone(Duration(hours: 10))),
        ),
        isTrue,
      );
    });

    test('an unlocked block follows the system time zone', () {
      final unlocked = block();
      expect(isBlockActive(unlocked, at(t, paris)), isTrue);
      expect(isBlockActive(unlocked, at(t, utc)), isFalse);
    });

    test('next transition of a locked block uses the frozen zone', () {
      final locked = block(lockZone: frozenParis);
      // 17:00 CET = 16:00 UTC, whatever the system zone.
      expect(nextBlockTransition(locked, at(t, utc)), monday(16));
    });

    test(
      'beyond the frozen horizon a locked block is active (fail-closed)',
      () {
        final shortZone = FrozenTimeZone.capture(
          paris,
          from: newYear,
          horizon: const Duration(days: 30),
        );
        final locked = block(lockZone: shortZone);
        // Monday 20:00 UTC: outside the schedule, but the zone is unknown.
        expect(isBlockActive(locked, at(monday(20), paris)), isTrue);
        expect(nextBlockTransition(locked, at(monday(20), paris)), isNull);
      },
    );

    test('the frozen time zone of a lock cannot be changed', () {
      final old = Lock(
        until: monday(12, 0, 30),
        exitPolicy: ExitPolicy.none(),
        timeZone: frozenParis,
      );
      final moved = Lock(
        until: old.until,
        exitPolicy: old.exitPolicy,
        timeZone: frozenUtc,
      );
      expect(
        codes(
          validateLockUpdate(
            old,
            moved,
            now: monday(10),
            limits: LockLimits.release,
          ),
        ),
        [ErrorCodes.lockForbidsTimeZoneChange],
      );
    });

    test('extending a lock keeps its frozen time zone', () {
      final old = Lock(
        until: monday(12, 0, 30),
        exitPolicy: ExitPolicy.none(),
        timeZone: frozenParis,
      );
      expect(old.copyWith(until: monday(12, 0, 60)).timeZone, frozenParis);
    });
  });
}
