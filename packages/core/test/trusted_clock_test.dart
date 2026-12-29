import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  late FakeSystemClock system;
  late FakeMonotonicClock monotonic;

  setUp(() {
    system = FakeSystemClock(monday(12));
    monotonic = FakeMonotonicClock();
  });

  TrustedClock clock({DateTime? persisted}) => TrustedClock(
    system: system,
    monotonic: monotonic,
    lastKnownTrustedTime: persisted,
  );

  group('TrustedClock', () {
    test('has no trusted time until a server time is recorded', () {
      final c = clock();
      expect(c.hasTrustedTime, isFalse);
      expect(c.trustedNow, isNull);
      expect(c.bestEffortNow, monday(12));
    });

    test('trusted time = server time + monotonic time elapsed since', () {
      final c = clock();
      monotonic.advance(const Duration(minutes: 5));
      c.recordServerTime(monday(9));
      monotonic.advance(const Duration(seconds: 90));
      expect(c.hasTrustedTime, isTrue);
      expect(c.trustedNow, monday(9, 1).add(const Duration(seconds: 30)));
      expect(c.bestEffortNow, c.trustedNow);
    });

    test('ignores the system clock moved forward or backward', () {
      final c = clock()..recordServerTime(monday(9));
      system.current = monday(9, 0, 30);
      expect(c.trustedNow, monday(9));
      system.current = monday(9, 0, -30);
      expect(c.trustedNow, monday(9));
      monotonic.advance(const Duration(hours: 1));
      expect(c.trustedNow, monday(10));
    });

    test('a new server time replaces the previous anchor', () {
      final c = clock()..recordServerTime(monday(9));
      monotonic.advance(const Duration(minutes: 10));
      c.recordServerTime(monday(9, 12));
      expect(c.trustedNow, monday(9, 12));
    });

    test('may be late once the system clock goes ahead of the monotonic one, '
        'until the next server time', () {
      final c = clock();
      expect(c.mayBeLate, isFalse, reason: 'no time to be late');
      c.recordServerTime(monday(12));
      // Awake: both clocks go on.
      system.current = monday(17);
      monotonic.advance(const Duration(hours: 5));
      expect(c.mayBeLate, isFalse);

      system.current = monday(22); // Asleep.
      expect(c.mayBeLate, isTrue);
      c.recordServerTime(monday(22));
      expect(c.mayBeLate, isFalse);

      system.current = monday(8); // Moved back by the user.
      expect(c.mayBeLate, isFalse);
    });

    test('once late, moving the system clock back does not undo the '
        'sleep', () {
      final c = clock()..recordServerTime(monday(12));
      system.current = monday(20); // Asleep for 8 hours.
      expect(c.mayBeLate, isTrue);
      system.current = monday(12);
      expect(c.mayBeLate, isTrue);
      c.recordServerTime(monday(20));
      expect(c.mayBeLate, isFalse);
    });

    test('stores server time in UTC', () {
      final c = clock()..recordServerTime(monday(9).toLocal());
      expect(c.trustedNow!.isUtc, isTrue);
      expect(c.trustedNow, monday(9));
    });

    test('without trusted time, best effort never goes before the last '
        'persisted trusted time', () {
      final c = clock(persisted: monday(14));
      expect(c.bestEffortNow, monday(14));
      system.current = monday(15);
      expect(c.bestEffortNow, monday(15));
    });

    test('lastKnownTrustedTime: trusted time, else the persisted one', () {
      final c = clock(persisted: monday(8));
      expect(c.lastKnownTrustedTime, monday(8));
      c.recordServerTime(monday(9));
      expect(c.lastKnownTrustedTime, monday(9));
      expect(clock().lastKnownTrustedTime, isNull);
    });
  });

  group('isBlockActive', () {
    final workHours = weekly([(Weekday.monday, '09:00', '17:00')]);

    Block block({bool enabled = true, bool locked = false}) => Block(
      id: 'b',
      name: 'B',
      domains: const ['x.com'],
      schedule: workHours,
      enabled: enabled,
      lock: locked
          ? Lock(
              timeZone: frozenUtc,
              until: monday(12, 0, 30),
              exitPolicy: ExitPolicy.none(),
            )
          : null,
    );

    EvaluationTime at({required DateTime system, DateTime? trusted}) =>
        EvaluationTime(
          trustedNow: trusted,
          bestEffortNow: trusted ?? system,
          zone: utc,
        );

    test('unlocked: enabled and scheduled', () {
      expect(isBlockActive(block(), at(system: monday(10))), isTrue);
      expect(isBlockActive(block(), at(system: monday(18))), isFalse);
      expect(
        isBlockActive(block(enabled: false), at(system: monday(10))),
        isFalse,
      );
    });

    test('unlocked without trusted time: uses the system clock', () {
      expect(isBlockActive(block(), at(system: monday(10))), isTrue);
    });

    test('locked without trusted time: active even outside its schedule', () {
      expect(
        isBlockActive(block(locked: true), at(system: monday(20))),
        isTrue,
      );
    });

    test('locked with trusted time: the system clock is ignored', () {
      // The user moves the system clock to the evening: still blocked.
      expect(
        isBlockActive(
          block(locked: true),
          EvaluationTime(
            trustedNow: monday(10),
            bestEffortNow: monday(20),
            zone: utc,
          ),
        ),
        isTrue,
      );
      expect(
        isBlockActive(
          block(locked: true),
          EvaluationTime(
            trustedNow: monday(20),
            bestEffortNow: monday(10),
            zone: utc,
          ),
        ),
        isFalse,
      );
    });

    test('EvaluationTime.of takes a snapshot of the trusted clock', () {
      final c = clock()..recordServerTime(monday(10));
      system.current = monday(20);
      final time = EvaluationTime.of(c, zone: utc);
      expect(time.trustedNow, monday(10));
      expect(isBlockActive(block(locked: true), time), isTrue);
    });

    test('nextBlockTransition', () {
      expect(nextBlockTransition(block(), at(system: monday(10))), monday(17));
      expect(
        nextBlockTransition(block(enabled: false), at(system: monday(10))),
        isNull,
      );
      expect(
        nextBlockTransition(block(locked: true), at(system: monday(10))),
        isNull,
      );
      expect(
        nextBlockTransition(
          block(locked: true),
          at(trusted: monday(8), system: monday(20)),
        ),
        monday(9),
      );
    });
  });
}
