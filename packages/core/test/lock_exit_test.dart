import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  final until = monday(18);
  const countdown = Duration(minutes: 60);

  Lock lockWith(ExitPolicy policy, {ExitState state = const ExitIdle()}) =>
      Lock(
        timeZone: frozenUtc,
        until: until,
        exitPolicy: policy,
        exitState: state,
      );

  group('settleLock', () {
    final lock = lockWith(ExitPolicy.none());

    test('keeps the lock before its end', () {
      expect(settleLock(lock, monday(17, 59)), same(lock));
    });

    test('removes the lock at its end and after', () {
      expect(settleLock(lock, until), isNull);
      expect(settleLock(lock, monday(18, 0, 3)), isNull);
    });

    test('without trusted time, never expires (fail-closed)', () {
      expect(settleLock(lock, null), same(lock));
    });

    test('removes the lock when its exit countdown is over', () {
      final running = lockWith(
        ExitPolicy(countdown: countdown),
        state: CountdownRunning(monday(11)),
      );
      expect(settleLock(running, monday(10, 59)), same(running));
      expect(settleLock(running, monday(11)), isNull);
    });

    test('a running countdown does not finish without trusted time', () {
      final running = lockWith(
        ExitPolicy(countdown: countdown),
        state: CountdownRunning(monday(11)),
      );
      expect(settleLock(running, null), same(running));
    });

    test('settleBlock returns the same block when nothing changes', () {
      final block = Block(
        id: 'b',
        name: 'B',
        domains: const ['x.com'],
        schedule: const AlwaysSchedule(),
        enabled: true,
        lock: lock,
      );
      expect(settleBlock(block, monday(12)), same(block));
      expect(settleBlock(block, null), same(block));
      final settled = settleBlock(block, until);
      expect(settled.lock, isNull);
      expect(settled.enabled, isTrue);
      expect(settled.domains, block.domains);
    });
  });

  group('lock expired while the machine was off', () {
    test('stays locked until trusted time confirms the expiry', () {
      // The machine restarts a week later: the system clock says the lock
      // is over, but no server time has been received yet.
      final system = FakeSystemClock(monday(18, 0, 7));
      final monotonic = FakeMonotonicClock();
      final clock = TrustedClock(
        system: system,
        monotonic: monotonic,
        lastKnownTrustedTime: monday(12),
      );
      final lock = lockWith(ExitPolicy.none());

      expect(settleLock(lock, clock.trustedNow), same(lock));

      monotonic.advance(const Duration(seconds: 3));
      clock.recordServerTime(monday(18, 0, 7));
      expect(settleLock(lock, clock.trustedNow), isNull);
    });

    test('a system clock moved forward cannot end a lock', () {
      final system = FakeSystemClock(monday(12));
      final clock = TrustedClock(
        system: system,
        monotonic: FakeMonotonicClock(),
      )..recordServerTime(monday(12));
      system.current = monday(12, 0, 365);
      expect(
        settleLock(lockWith(ExitPolicy.none()), clock.trustedNow),
        isNotNull,
      );
    });
  });

  group('beginExit', () {
    test('no exit policy: refused', () {
      expect(
        () => beginExit(lockWith(ExitPolicy.none())),
        throwsViolation(ErrorCodes.exitNotAvailable),
      );
    });

    test('text policy: starts with the text challenge', () {
      final step = beginExit(lockWith(ExitPolicy(randomTextLength: 200)));
      expect(
        step,
        isA<TextChallengeStep>().having((s) => s.length, 'len', 200),
      );
    });

    test('text + countdown: still starts with the text challenge', () {
      final step = beginExit(
        lockWith(ExitPolicy(randomTextLength: 30, countdown: countdown)),
      );
      expect(step, isA<TextChallengeStep>());
    });

    test('countdown only: starts with the countdown', () {
      expect(
        beginExit(lockWith(ExitPolicy(countdown: countdown))),
        isA<CountdownStep>(),
      );
    });

    test('refused while a countdown is running', () {
      expect(
        () => beginExit(
          lockWith(
            ExitPolicy(countdown: countdown),
            state: CountdownRunning(monday(11)),
          ),
        ),
        throwsViolation(ErrorCodes.exitCountdownAlreadyRunning),
      );
    });
  });

  group('completeTextChallenge', () {
    test('without countdown: lifts the lock', () {
      expect(
        completeTextChallenge(
          lockWith(ExitPolicy(randomTextLength: 20)),
          monday(10),
        ),
        isNull,
      );
    });

    test('with countdown: starts it from trusted time', () {
      final lock = completeTextChallenge(
        lockWith(ExitPolicy(randomTextLength: 20, countdown: countdown)),
        monday(10),
      );
      expect(lock!.exitState, CountdownRunning(monday(11)));
      expect(lock.until, until);
    });

    test('with countdown but no trusted time: refused', () {
      expect(
        () => completeTextChallenge(
          lockWith(ExitPolicy(randomTextLength: 20, countdown: countdown)),
          null,
        ),
        throwsViolation(ErrorCodes.exitRequiresTrustedTime),
      );
    });

    test('policy without text step: refused', () {
      expect(
        () => completeTextChallenge(
          lockWith(ExitPolicy(countdown: countdown)),
          monday(10),
        ),
        throwsViolation(ErrorCodes.exitNotAvailable),
      );
    });
  });

  group('startCountdown and cancelCountdown', () {
    test('countdown-only policy starts directly', () {
      final lock = startCountdown(
        lockWith(ExitPolicy(countdown: countdown)),
        monday(10),
      );
      expect(lock.exitState, CountdownRunning(monday(11)));
    });

    test('cannot skip the text step', () {
      expect(
        () => startCountdown(
          lockWith(ExitPolicy(randomTextLength: 20, countdown: countdown)),
          monday(10),
        ),
        throwsViolation(ErrorCodes.exitNotAvailable),
      );
    });

    test('cannot start twice', () {
      expect(
        () => startCountdown(
          lockWith(
            ExitPolicy(countdown: countdown),
            state: CountdownRunning(monday(11)),
          ),
          monday(10),
        ),
        throwsViolation(ErrorCodes.exitCountdownAlreadyRunning),
      );
    });

    test('cancelling resets the exit, the text must be passed again', () {
      final policy = ExitPolicy(randomTextLength: 20, countdown: countdown);
      final running = completeTextChallenge(lockWith(policy), monday(10))!;
      final cancelled = cancelCountdown(running);
      expect(cancelled.exitState, const ExitIdle());
      expect(beginExit(cancelled), isA<TextChallengeStep>());
    });

    test('cancelling without countdown is refused', () {
      expect(
        () => cancelCountdown(lockWith(ExitPolicy(countdown: countdown))),
        throwsViolation(ErrorCodes.exitNoCountdownRunning),
      );
    });
  });

  test('full exit: the block stays active and becomes editable', () {
    final block = Block(
      id: 'b',
      name: 'YouTube',
      domains: const ['youtube.com', 'youtu.be'],
      schedule: const AlwaysSchedule(),
      enabled: true,
      lock: lockWith(ExitPolicy(randomTextLength: 20, countdown: countdown)),
    );
    final step = beginExit(block.lock!);
    expect(step, isA<TextChallengeStep>());

    final running = block.withLock(
      completeTextChallenge(block.lock!, monday(10)),
    );
    final relaxed = running.copyWith(domains: ['youtube.com']);
    expect(validateBlockUpdate(running, relaxed), isNotEmpty);

    final during = settleBlock(running, monday(10, 59));
    expect(during.isLocked, isTrue);
    final time = EvaluationTime(
      trustedNow: monday(10, 59),
      bestEffortNow: monday(10, 59),
      zone: utc,
    );
    expect(isBlockActive(during, time), isTrue);

    final after = settleBlock(running, monday(11));
    expect(after.isLocked, isFalse);
    final later = EvaluationTime(
      trustedNow: monday(11),
      bestEffortNow: monday(11),
      zone: utc,
    );
    expect(isBlockActive(after, later), isTrue);
    expect(
      validateBlockUpdate(after, after.copyWith(domains: ['youtube.com'])),
      isEmpty,
    );
  });
}
