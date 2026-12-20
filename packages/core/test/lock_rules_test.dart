import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  final now = monday(10);
  final workHours = weekly([(Weekday.monday, '09:00', '17:00')]);

  Lock lockUntil(DateTime until, {ExitPolicy? policy}) => Lock(
    timeZone: frozenUtc,
    until: until,
    exitPolicy: policy ?? ExitPolicy.none(),
  );

  Block block({
    List<String> domains = const ['youtube.com', 'youtu.be'],
    Schedule? schedule,
    bool enabled = true,
    Lock? lock,
  }) => Block(
    id: 'b1',
    name: 'YouTube',
    domains: domains,
    schedule: schedule ?? workHours,
    enabled: enabled,
    lock: lock,
  );

  group('validateBlockUpdate on an unlocked block', () {
    test('allows any change', () {
      final old = block();
      final updated = old.copyWith(
        domains: ['x.com'],
        schedule: WeeklySchedule(const {}),
        enabled: false,
      );
      expect(validateBlockUpdate(old, updated), isEmpty);
    });
  });

  group('validateBlockUpdate on a locked block', () {
    final locked = block(lock: lockUntil(monday(12, 0, 30)));

    test('allows adding domains', () {
      final updated = locked.copyWith(
        domains: [...locked.domains, 'googlevideo.com'],
      );
      expect(validateBlockUpdate(locked, updated), isEmpty);
    });

    test('allows renaming', () {
      expect(
        validateBlockUpdate(locked, locked.copyWith(name: 'Plus de YouTube')),
        isEmpty,
      );
    });

    test('allows widening the schedule, up to always', () {
      final wider = weekly([
        (Weekday.monday, '08:00', '18:00'),
        (Weekday.tuesday, '09:00', '17:00'),
      ]);
      expect(
        validateBlockUpdate(locked, locked.copyWith(schedule: wider)),
        isEmpty,
      );
      expect(
        validateBlockUpdate(
          locked,
          locked.copyWith(schedule: const AlwaysSchedule()),
        ),
        isEmpty,
      );
    });

    test('allows an identical update', () {
      expect(validateBlockUpdate(locked, locked), isEmpty);
    });

    test('treats a differently written but equal domain as unchanged', () {
      final updated = locked.copyWith(domains: ['YouTube.com.', 'YOUTU.BE']);
      expect(validateBlockUpdate(locked, updated), isEmpty);
    });

    test('refuses removing a domain and names it', () {
      final violations = validateBlockUpdate(
        locked,
        locked.copyWith(domains: ['youtube.com']),
      );
      expect(codes(violations), [ErrorCodes.lockForbidsRemoval]);
      expect(violations.single.message, contains('youtu.be'));
    });

    test('refuses replacing a domain by another', () {
      final updated = locked.copyWith(domains: ['youtube.com', 'x.com']);
      expect(codes(validateBlockUpdate(locked, updated)), [
        ErrorCodes.lockForbidsRemoval,
      ]);
    });

    for (final (description, schedule) in [
      ('narrowing a range', weekly([(Weekday.monday, '10:00', '17:00')])),
      ('moving a range', weekly([(Weekday.tuesday, '09:00', '17:00')])),
      ('removing all ranges', WeeklySchedule(const {})),
    ]) {
      test('refuses $description', () {
        expect(
          codes(
            validateBlockUpdate(locked, locked.copyWith(schedule: schedule)),
          ),
          [ErrorCodes.lockForbidsScheduleReduction],
        );
      });
    }

    test('refuses going from always to a weekly schedule', () {
      final always = block(
        schedule: const AlwaysSchedule(),
        lock: lockUntil(monday(12, 0, 30)),
      );
      expect(
        codes(
          validateBlockUpdate(always, always.copyWith(schedule: workHours)),
        ),
        [ErrorCodes.lockForbidsScheduleReduction],
      );
    });

    test('refuses disabling', () {
      expect(
        codes(validateBlockUpdate(locked, locked.copyWith(enabled: false))),
        [ErrorCodes.lockForbidsDisable],
      );
    });

    test('reports every violation at once', () {
      final updated = locked.copyWith(
        domains: ['youtube.com'],
        schedule: WeeklySchedule(const {}),
        enabled: false,
      );
      expect(codes(validateBlockUpdate(locked, updated)), [
        ErrorCodes.lockForbidsRemoval,
        ErrorCodes.lockForbidsScheduleReduction,
        ErrorCodes.lockForbidsDisable,
      ]);
    });
  });

  group('validateBlockDeletion', () {
    test('allows deleting an unlocked block', () {
      expect(validateBlockDeletion(block()), isEmpty);
    });

    test('refuses deleting a locked block', () {
      expect(
        codes(validateBlockDeletion(block(lock: lockUntil(monday(12, 0, 1))))),
        [ErrorCodes.lockForbidsDeletion],
      );
    });
  });

  group('validateNewLock', () {
    final fullPolicy = ExitPolicy(
      randomTextLength: ExitPolicyDefaults.randomTextLength,
      countdown: ExitPolicyDefaults.countdown,
    );

    test('accepts a long lock in a final build', () {
      final lock = lockUntil(now.add(const Duration(days: 365)));
      expect(
        validateNewLock(block(), lock, now: now, limits: LockLimits.release),
        isEmpty,
      );
    });

    test('accepts the default exit policy', () {
      final lock = lockUntil(monday(12, 0, 30), policy: fullPolicy);
      expect(
        validateNewLock(block(), lock, now: now, limits: LockLimits.release),
        isEmpty,
      );
    });

    test('refuses a second lock', () {
      final locked = block(lock: lockUntil(monday(12, 0, 1)));
      expect(
        codes(
          validateNewLock(
            locked,
            lockUntil(monday(12, 0, 2)),
            now: now,
            limits: LockLimits.release,
          ),
        ),
        [ErrorCodes.lockAlreadyExists],
      );
    });

    test('refuses locking a disabled block', () {
      expect(
        codes(
          validateNewLock(
            block(enabled: false),
            lockUntil(monday(12, 0, 1)),
            now: now,
            limits: LockLimits.release,
          ),
        ),
        [ErrorCodes.lockRequiresEnabledBlock],
      );
    });

    test('refuses an end in the past or right now', () {
      for (final until in [now, now.subtract(const Duration(seconds: 1))]) {
        expect(
          codes(
            validateNewLock(
              block(),
              lockUntil(until),
              now: now,
              limits: LockLimits.release,
            ),
          ),
          [ErrorCodes.lockUntilInPast],
        );
      }
    });

    test('dev build: at most 10 minutes', () {
      List<String> check(Duration d) => codes(
        validateNewLock(
          block(),
          lockUntil(now.add(d)),
          now: now,
          limits: LockLimits.dev,
        ),
      );
      expect(check(const Duration(minutes: 10)), isEmpty);
      expect(check(const Duration(minutes: 10, seconds: 1)), [
        ErrorCodes.lockTooLong,
      ]);
    });

    test('text challenge: from 20 to 500 characters', () {
      List<String> check(int length) => codes(
        validateNewLock(
          block(),
          lockUntil(
            monday(12, 0, 1),
            policy: ExitPolicy(randomTextLength: length),
          ),
          now: now,
          limits: LockLimits.release,
        ),
      );
      expect(check(20), isEmpty);
      expect(check(19), [ErrorCodes.exitTextTooShort]);
      expect(check(500), isEmpty);
      expect(check(501), [ErrorCodes.exitTextTooLong]);
    });

    test('countdown: at least 15 min in final builds, 30 s in dev', () {
      List<String> check(Duration countdown, LockLimits limits) => codes(
        validateNewLock(
          block(),
          lockUntil(
            now.add(const Duration(minutes: 5)),
            policy: ExitPolicy(countdown: countdown),
          ),
          now: now,
          limits: limits,
        ),
      );
      expect(check(const Duration(minutes: 15), LockLimits.release), isEmpty);
      expect(check(const Duration(minutes: 14), LockLimits.release), [
        ErrorCodes.exitCountdownTooShort,
      ]);
      expect(check(const Duration(seconds: 30), LockLimits.dev), isEmpty);
      expect(check(const Duration(seconds: 29), LockLimits.dev), [
        ErrorCodes.exitCountdownTooShort,
      ]);
    });

    test('refuses a new lock with an exit already in progress', () {
      final lock = Lock(
        timeZone: frozenUtc,
        until: monday(12, 0, 1),
        exitPolicy: ExitPolicy(countdown: const Duration(minutes: 15)),
        exitState: CountdownRunning(monday(11)),
      );
      expect(
        codes(
          validateNewLock(block(), lock, now: now, limits: LockLimits.release),
        ),
        [ErrorCodes.lockForbidsExitStateChange],
      );
    });

    test('LockLimits.current follows the build mode', () {
      expect(
        LockLimits.current,
        same(kVerrouDev ? LockLimits.dev : LockLimits.release),
      );
    });
  });

  group('validateLockUpdate', () {
    final old = lockUntil(
      monday(12, 0, 1),
      policy: ExitPolicy(randomTextLength: 200),
    );

    test('allows pushing the end back', () {
      expect(
        validateLockUpdate(
          old,
          old.copyWith(until: monday(12, 0, 30)),
          now: now,
          limits: LockLimits.release,
        ),
        isEmpty,
      );
    });

    test('allows an unchanged lock', () {
      expect(
        validateLockUpdate(old, old, now: now, limits: LockLimits.release),
        isEmpty,
      );
    });

    test('refuses moving the end earlier', () {
      expect(
        codes(
          validateLockUpdate(
            old,
            old.copyWith(until: monday(11, 0, 1)),
            now: now,
            limits: LockLimits.release,
          ),
        ),
        [ErrorCodes.lockForbidsShortening],
      );
    });

    test('refuses changing the exit policy, even to make it harder', () {
      final harder = Lock(
        timeZone: frozenUtc,
        until: old.until,
        exitPolicy: ExitPolicy.none(),
      );
      expect(
        codes(
          validateLockUpdate(old, harder, now: now, limits: LockLimits.release),
        ),
        [ErrorCodes.lockForbidsExitPolicyChange],
      );
    });

    test('refuses changing the exit state', () {
      expect(
        codes(
          validateLockUpdate(
            old,
            old.copyWith(exitState: CountdownRunning(monday(11))),
            now: now,
            limits: LockLimits.release,
          ),
        ),
        [ErrorCodes.lockForbidsExitStateChange],
      );
    });

    test('dev build: an extension cannot exceed now + 10 minutes', () {
      final devLock = lockUntil(now.add(const Duration(minutes: 5)));
      List<String> extendTo(Duration d) => codes(
        validateLockUpdate(
          devLock,
          devLock.copyWith(until: now.add(d)),
          now: now,
          limits: LockLimits.dev,
        ),
      );
      expect(extendTo(const Duration(minutes: 10)), isEmpty);
      expect(extendTo(const Duration(minutes: 11)), [ErrorCodes.lockTooLong]);
    });
  });
}
