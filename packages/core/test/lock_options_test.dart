import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

// Options de verrou (docs/propositions/options-de-verrou.md, M9): modes A
// and B, freeze, scheduled starts, third party's password, upcoming
// transitions.

void main() {
  // Monday to Friday, 08:00–12:00 (UTC).
  final mornings = weekly([
    for (final day in Weekday.values.take(5)) (day, '08:00', '12:00'),
  ]);

  Lock duringSlots({
    Duration freeze = Duration.zero,
    DateTime? until,
    ExitPolicy? policy,
    FrozenTimeZone? zone,
  }) => Lock(
    until: until,
    mode: LockMode.duringSlots,
    freezeBefore: freeze,
    exitPolicy: policy ?? ExitPolicy(countdown: const Duration(hours: 1)),
    timeZone: zone ?? frozenUtc,
  );

  Lock untilLock(DateTime until) =>
      Lock(until: until, exitPolicy: ExitPolicy.none(), timeZone: frozenUtc);

  Block block({
    Schedule? schedule,
    Lock? lock,
    PendingLock? pending,
    bool enabled = true,
    DateTime? enableAt,
    List<String> domains = const ['youtube.com', 'youtu.be'],
  }) => Block(
    id: 'yt',
    name: 'YouTube',
    domains: domains,
    schedule: schedule ?? mornings,
    enabled: enabled,
    lock: lock,
    pendingLock: pending,
    enableAt: enableAt,
  );

  group('WeekCoverage', () {
    test('expandedBefore adds the minutes before each interval', () {
      final c = weekly([(Weekday.tuesday, '08:00', '12:00')]).coverage;
      final expanded = c.expandedBefore(30);
      const tuesday = 1440;
      expect(expanded.intervals, [
        (start: tuesday + 7 * 60 + 30, end: tuesday + 12 * 60),
      ]);
    });

    test('expandedBefore wraps from Monday to the previous Sunday', () {
      final c = weekly([(Weekday.monday, '00:30', '02:00')]).coverage;
      final expanded = c.expandedBefore(60);
      expect(expanded.intervals, [
        (start: 0, end: 120),
        (start: minutesPerWeek - 30, end: minutesPerWeek),
      ]);
    });

    test('expandedBefore merges what overlaps, union adds coverages', () {
      final c = weekly([
        (Weekday.monday, '08:00', '09:00'),
        (Weekday.monday, '09:20', '10:00'),
      ]).coverage;
      expect(c.expandedBefore(30).intervals, [(start: 450, end: 600)]);
      final other = weekly([(Weekday.monday, '11:00', '12:00')]).coverage;
      expect(c.union(other).totalMinutes, 60 + 40 + 60);
    });
  });

  group('isLockInForce', () {
    test('a mode B lock is always in force, a block without lock never', () {
      final locked = block(lock: untilLock(monday(20)));
      expect(isLockInForce(locked, monday(14)), isTrue);
      expect(isLockInForce(block(), monday(9)), isFalse);
    });

    test('mode A: in force in a time range, suspended outside', () {
      final b = block(lock: duringSlots());
      expect(isLockInForce(b, monday(9)), isTrue);
      expect(isLockInForce(b, monday(12)), isFalse);
      expect(isLockInForce(b, monday(7, 59)), isFalse);
      expect(isLockInForce(b, monday(8)), isTrue);
    });

    test('mode A: in force during the freeze before a time range', () {
      final b = block(lock: duringSlots(freeze: const Duration(minutes: 30)));
      expect(isLockInForce(b, monday(7, 29)), isFalse);
      expect(isLockInForce(b, monday(7, 30)), isTrue);
      expect(isLockInForce(b, monday(7, 59)), isTrue);
    });

    test('mode A: "the day before" freezes 24 h ahead, across midnight', () {
      final saturdayOnly = weekly([(Weekday.saturday, '10:00', '11:00')]);
      final b = block(
        schedule: saturdayOnly,
        lock: duringSlots(freeze: const Duration(hours: 24)),
      );
      // Saturday 2026-12-12; Friday 10:00 starts the freeze.
      expect(isLockInForce(b, monday(9, 59, 4)), isFalse);
      expect(isLockInForce(b, monday(10, 0, 4)), isTrue);
      expect(isLockInForce(b, monday(23, 59, 4)), isTrue);
      expect(isLockInForce(b, monday(10, 30, 5)), isTrue);
      expect(isLockInForce(b, monday(11, 0, 5)), isFalse);
    });

    test('mode A: a freeze overlapping the previous time range chains '
        'them', () {
      final twoRanges = weekly([
        (Weekday.monday, '08:00', '10:00'),
        (Weekday.monday, '10:30', '12:00'),
      ]);
      final b = block(
        schedule: twoRanges,
        lock: duringSlots(freeze: const Duration(hours: 1)),
      );
      expect(isLockInForce(b, monday(10, 10)), isTrue);
      expect(isLockInForce(b, monday(12, 1)), isFalse);
    });

    test('mode A fails closed without trusted time or beyond the frozen '
        'zone', () {
      final b = block(lock: duringSlots());
      expect(isLockInForce(b, null), isTrue);
      expect(isLockInForce(b, DateTime.utc(2040)), isTrue);
    });

    test('mode A follows the frozen zone across daylight saving', () {
      final paris = FrozenTimeZone.capture(
        const Paris2026Zone(),
        from: DateTime.utc(2026),
      );
      final sunday = weekly([(Weekday.sunday, '02:30', '04:00')]);
      final b = block(
        schedule: sunday,
        lock: duringSlots(zone: paris, freeze: const Duration(minutes: 30)),
      );
      // 2026-10-25 (Sunday), 03:00 CEST → 02:00 CET at 01:00 UTC. 02:00
      // local happens twice: the freeze (02:00–02:30) is in force both
      // times.
      expect(isLockInForce(b, DateTime.utc(2026, 10, 25, 0, 10)), isTrue);
      expect(isLockInForce(b, DateTime.utc(2026, 10, 25, 1, 10)), isTrue);
      expect(isLockInForce(b, DateTime.utc(2026, 10, 24, 23, 50)), isFalse);
      expect(isLockInForce(b, DateTime.utc(2026, 10, 25, 3, 1)), isFalse);
    });
  });

  group('nextLockPhaseChange', () {
    final b = block(lock: duringSlots(freeze: const Duration(minutes: 30)));

    test('when suspended: the start of the next freeze', () {
      expect(nextLockPhaseChange(b, monday(13)), monday(7, 30, 1));
    });

    test('when in force: the end of the time range', () {
      expect(nextLockPhaseChange(b, monday(9)), monday(12));
    });

    test('none for mode B or without trusted time', () {
      expect(
        nextLockPhaseChange(block(lock: untilLock(monday(20))), monday(9)),
        isNull,
      );
      expect(nextLockPhaseChange(b, null), isNull);
    });
  });

  group('mode A must keep some suspended time (question 2)', () {
    test('never suspended on an always active block', () {
      expect(
        duringSlotsNeverSuspended(const AlwaysSchedule(), Duration.zero),
        isTrue,
      );
    });

    test('never suspended when the freeze covers every gap', () {
      final daily = weekly([
        for (final day in Weekday.values) (day, '00:00', '23:00'),
      ]);
      expect(
        duringSlotsNeverSuspended(daily, const Duration(hours: 1)),
        isTrue,
      );
      expect(
        duringSlotsNeverSuspended(daily, const Duration(minutes: 30)),
        isFalse,
      );
      expect(
        duringSlotsNeverSuspended(mornings, const Duration(hours: 24)),
        isFalse,
      );
    });
  });

  group('validateNewLock in mode A', () {
    const limits = LockLimits.release;

    List<String> check(Block b, Lock lock) =>
        codes(validateNewLock(b, lock, now: monday(13), limits: limits));

    test('accepts a lock with an offered freeze', () {
      for (final freeze in limits.freezeChoices) {
        expect(check(block(), duringSlots(freeze: freeze)), isEmpty);
      }
    });

    test('refuses an always active block, or no time range', () {
      expect(check(block(schedule: const AlwaysSchedule()), duringSlots()), [
        ErrorCodes.lockDuringSlotsNeverSuspended,
      ]);
      expect(check(block(schedule: WeeklySchedule(const {})), duringSlots()), [
        ErrorCodes.lockDuringSlotsNoSlot,
      ]);
    });

    test('refuses a freeze outside the offered choices', () {
      expect(check(block(), duringSlots(freeze: const Duration(minutes: 2))), [
        ErrorCodes.invalidFreeze,
      ]);
    });

    test('development builds: 2 min freeze offered, implicit end within '
        '10 min', () {
      final lock = duringSlots(
        freeze: const Duration(minutes: 2),
        until: monday(13, 10),
      );
      expect(
        validateNewLock(block(), lock, now: monday(13), limits: LockLimits.dev),
        isEmpty,
      );
      final tooLong = duringSlots(until: monday(13, 11));
      expect(
        codes(
          validateNewLock(
            block(),
            tooLong,
            now: monday(13),
            limits: LockLimits.dev,
          ),
        ),
        [ErrorCodes.lockTooLong],
      );
    });

    test('a freeze is refused in mode B', () {
      expect(
        codes(
          validateLockTerms(
            until: monday(20),
            freezeBefore: const Duration(minutes: 30),
            exitPolicy: ExitPolicy.none(),
            now: monday(13),
            limits: limits,
          ),
        ),
        [ErrorCodes.lockFreezeOnlyDuringSlots],
      );
    });

    test('checks the password length (8 characters, 4 in development)', () {
      List<String> withPassword(int length, LockLimits limits) => codes(
        validateNewLock(
          block(),
          duringSlots(),
          now: monday(13),
          limits: limits,
          passwordLength: length,
        ),
      );
      expect(withPassword(7, LockLimits.release), [
        ErrorCodes.exitPasswordTooShort,
      ]);
      expect(withPassword(8, LockLimits.release), isEmpty);
      expect(withPassword(4, LockLimits.dev), isEmpty);
      expect(withPassword(129, LockLimits.release), [
        ErrorCodes.exitPasswordTooLong,
      ]);
    });

    test('refuses a lock when one is already scheduled', () {
      final pending = PendingLock(startsAt: monday(20), lock: duringSlots());
      expect(check(block(pending: pending), duringSlots()), [
        ErrorCodes.lockAlreadyScheduled,
      ]);
    });
  });

  group('validatePendingLock', () {
    List<String> check(
      Block b,
      PendingLock pending, {
      LockLimits limits = LockLimits.release,
    }) =>
        codes(validatePendingLock(b, pending, now: monday(13), limits: limits));

    test('accepts a later start, even on a disabled block', () {
      final pending = PendingLock(
        startsAt: monday(9, 0, 1),
        lock: untilLock(monday(18, 0, 1)),
      );
      expect(check(block(enabled: false), pending), isEmpty);
    });

    test('the end of a mode B lock counts from its start', () {
      final pending = PendingLock(
        startsAt: monday(9, 0, 1),
        lock: untilLock(monday(8, 0, 1)),
      );
      expect(check(block(), pending), [ErrorCodes.lockUntilInPast]);
    });

    test('refuses a start in the past, or an existing lock', () {
      final past = PendingLock(startsAt: monday(12), lock: duringSlots());
      expect(check(block(), past), [ErrorCodes.lockStartInPast]);
      final later = PendingLock(startsAt: monday(14), lock: duringSlots());
      expect(check(block(lock: untilLock(monday(20))), later), [
        ErrorCodes.lockAlreadyExists,
      ]);
    });

    test('development builds: starts within 10 min', () {
      final far = PendingLock(
        startsAt: monday(13, 11),
        lock: duringSlots(until: monday(13, 21)),
      );
      expect(check(block(), far, limits: LockLimits.dev), [
        ErrorCodes.lockStartTooFar,
      ]);
      final near = PendingLock(
        startsAt: monday(13, 5),
        lock: duringSlots(until: monday(13, 15)),
      );
      expect(check(block(), near, limits: LockLimits.dev), isEmpty);
    });

    test('a mode A pending lock needs a schedule with suspended time', () {
      final pending = PendingLock(startsAt: monday(14), lock: duringSlots());
      expect(check(block(schedule: const AlwaysSchedule()), pending), [
        ErrorCodes.lockDuringSlotsNeverSuspended,
      ]);
    });
  });

  group('block changes under a mode A lock', () {
    final locked = block(
      lock: duringSlots(freeze: const Duration(minutes: 30)),
    );

    test('suspended: anything goes, disabling removes the lock', () {
      final updated = locked.copyWith(
        domains: ['x.com'],
        schedule: weekly([(Weekday.monday, '20:00', '21:00')]),
        enabled: false,
      );
      expect(
        validateBlockUpdate(locked, updated, trustedNow: monday(14)),
        isEmpty,
      );
      expect(settleUpdatedLock(updated).lock, isNull);
      expect(settleUpdatedLock(locked).lock, isNotNull);
      expect(validateBlockDeletion(locked, trustedNow: monday(14)), isEmpty);
    });

    test('in force (time range or freeze): only hardening', () {
      for (final now in [monday(9), monday(7, 40)]) {
        final updated = locked.copyWith(domains: ['youtube.com']);
        expect(codes(validateBlockUpdate(locked, updated, trustedNow: now)), [
          ErrorCodes.lockForbidsRemoval,
        ]);
        expect(codes(validateBlockDeletion(locked, trustedNow: now)), [
          ErrorCodes.lockForbidsDeletion,
        ]);
      }
    });

    test('without trusted time: in force (fail-closed)', () {
      final updated = locked.copyWith(enabled: false);
      expect(codes(validateBlockUpdate(locked, updated)), [
        ErrorCodes.lockForbidsDisable,
      ]);
    });

    test('widening the schedule to always is refused, even when '
        'suspended', () {
      final updated = locked.copyWith(schedule: const AlwaysSchedule());
      expect(
        codes(validateBlockUpdate(locked, updated, trustedNow: monday(14))),
        [ErrorCodes.lockDuringSlotsNeverSuspended],
      );
      expect(
        codes(validateBlockUpdate(locked, updated, trustedNow: monday(9))),
        [ErrorCodes.lockDuringSlotsNeverSuspended],
      );
    });

    test('a pending mode A lock keeps its schedule check', () {
      final pending = block(
        pending: PendingLock(startsAt: monday(20), lock: duringSlots()),
      );
      final updated = pending.copyWith(schedule: const AlwaysSchedule());
      expect(codes(validateBlockUpdate(pending, updated)), [
        ErrorCodes.lockDuringSlotsNeverSuspended,
      ]);
    });
  });

  group('validateLockRemoval', () {
    test('cancels a pending lock (question 3)', () {
      final b = block(
        pending: PendingLock(startsAt: monday(20), lock: duringSlots()),
      );
      expect(validateLockRemoval(b, trustedNow: monday(13)), isEmpty);
    });

    test('removes a suspended mode A lock only', () {
      final b = block(lock: duringSlots());
      expect(validateLockRemoval(b, trustedNow: monday(13)), isEmpty);
      expect(codes(validateLockRemoval(b, trustedNow: monday(9))), [
        ErrorCodes.lockInForce,
      ]);
      expect(codes(validateLockRemoval(b, trustedNow: null)), [
        ErrorCodes.lockInForce,
      ]);
    });

    test('never removes a mode B lock, reports a missing lock', () {
      expect(
        codes(
          validateLockRemoval(
            block(lock: untilLock(monday(20))),
            trustedNow: monday(13),
          ),
        ),
        [ErrorCodes.lockInForce],
      );
      expect(codes(validateLockRemoval(block(), trustedNow: monday(13))), [
        ErrorCodes.blockNotLocked,
      ]);
    });
  });

  group('validateFreezeChange', () {
    final b = block(lock: duringSlots(freeze: const Duration(minutes: 30)));
    const limits = LockLimits.release;

    List<String> check(Duration freeze, DateTime now, [Block? target]) => codes(
      validateFreezeChange(
        target ?? b,
        freeze,
        trustedNow: now,
        limits: limits,
      ),
    );

    test('lengthening is always allowed', () {
      expect(check(const Duration(hours: 1), monday(9)), isEmpty);
    });

    test('shortening only while suspended', () {
      expect(check(Duration.zero, monday(9)), [
        ErrorCodes.lockForbidsFreezeReduction,
      ]);
      expect(check(Duration.zero, monday(14)), isEmpty);
    });

    test('refused in mode B, outside the choices, or when never '
        'suspended', () {
      expect(
        check(Duration.zero, monday(14), block(lock: untilLock(monday(20)))),
        [ErrorCodes.lockFreezeOnlyDuringSlots],
      );
      expect(check(const Duration(minutes: 45), monday(14)), [
        ErrorCodes.invalidFreeze,
      ]);
      final nearlyAlways = block(
        schedule: weekly([
          for (final day in Weekday.values) (day, '00:00', '23:30'),
        ]),
        lock: duringSlots(),
      );
      expect(check(const Duration(hours: 1), monday(23, 40), nearlyAlways), [
        ErrorCodes.lockDuringSlotsNeverSuspended,
      ]);
    });
  });

  test('validateLockUpdate refuses an end for a mode A lock', () {
    final lock = duringSlots();
    expect(
      codes(
        validateLockUpdate(
          lock,
          lock.copyWith(until: monday(20)),
          now: monday(13),
          limits: LockLimits.release,
        ),
      ),
      [ErrorCodes.lockHasNoEnd],
    );
  });

  group('settleLock and scheduled starts', () {
    test('a mode A lock without end never expires; with one it does', () {
      expect(settleLock(duringSlots(), DateTime.utc(2035)), isNotNull);
      expect(settleLock(duringSlots(until: monday(13)), monday(13)), isNull);
    });

    test('enableAt enables the block once due', () {
      final b = block(enabled: false, enableAt: monday(9));
      expect(identical(applyScheduledStarts(b, monday(8)), b), isTrue);
      final started = applyScheduledStarts(b, monday(9));
      expect(started.enabled, isTrue);
      expect(started.enableAt, isNull);
    });

    test('a pending lock becomes the lock and enables the block', () {
      final lock = duringSlots();
      final b = block(
        enabled: false,
        pending: PendingLock(startsAt: monday(9), lock: lock),
      );
      expect(identical(applyScheduledStarts(b, monday(8, 59)), b), isTrue);
      final started = applyScheduledStarts(b, monday(9, 1));
      expect(started.lock, lock);
      expect(started.pendingLock, isNull);
      expect(started.enabled, isTrue);
    });
  });

  group('exit password', () {
    test('verifies the right password only, keeps no clear text', () async {
      final hash = await ExitPassword.create('secret du tiers', iterations: 10);
      expect(await hash.verify('secret du tiers'), isTrue);
      expect(await hash.verify('Secret du tiers'), isFalse);
      expect(jsonEncode(hash.toJson()), isNot(contains('secret')));
      expect(hash.toString(), isNot(contains('secret')));
    });

    test('round-trips through the state JSON, refuses what it does not '
        'know', () async {
      final hash = await ExitPassword.create('abcdefgh', iterations: 10);
      final decoded = ExitPassword.fromJson(
        jsonDecode(jsonEncode(hash.toJson())) as JsonMap,
      );
      expect(decoded, hash);
      expect(await decoded.verify('abcdefgh'), isTrue);
      expect(
        () => ExitPassword.fromJson({...hash.toJson(), 'extra': 1}),
        throwsFormatException,
      );
      expect(
        () => ExitPassword.fromJson({...hash.toJson(), 'algorithm': 'md5'}),
        throwsFormatException,
      );
    });

    test('API answers carry a marker, never the hash', () async {
      final hash = await ExitPassword.create('abcdefgh', iterations: 10);
      final locked = block(
        lock: duringSlots(policy: ExitPolicy(password: hash)),
      );
      final api = locked.toJson(redactSecrets: true);
      expect(jsonEncode(api), isNot(contains(base64Encode(hash.hash))));
      expect(jsonEncode(api), isNot(contains(base64Encode(hash.salt))));
      final read = Block.fromJson(jsonDecode(jsonEncode(api)) as JsonMap);
      expect(read.lock!.exitPolicy.password!.redacted, isTrue);
      expect(read.lock!.exitPolicy.allowsExit, isTrue);
      expect(
        () => read.lock!.exitPolicy.password!.verify('x'),
        throwsStateError,
      );
    });

    test('a password-only policy lifts the lock after the password', () {
      final lock = duringSlots(
        policy: ExitPolicy(password: ExitPassword.redactedMarker()),
      );
      expect(beginExit(lock), isA<LiftStep>());
    });
  });

  group('password attempts (question 5)', () {
    late Lock lock;
    setUpAll(() async {
      lock = duringSlots(
        policy: ExitPolicy(
          password: await ExitPassword.create('abcdefgh', iterations: 10),
        ),
      );
    });

    test('5 free tries, then a wait that doubles from 1 min', () {
      expect(
        [for (var i = 1; i <= 4; i++) passwordWaitAfter(i)],
        [Duration.zero, Duration.zero, Duration.zero, Duration.zero],
      );
      expect(passwordWaitAfter(5), const Duration(minutes: 1));
      expect(passwordWaitAfter(6), const Duration(minutes: 2));
      expect(passwordWaitAfter(7), const Duration(minutes: 4));
      expect(passwordWaitAfter(40), kMaxPasswordWait);
    });

    test('the 5th failure starts the wait, counted on trusted time', () {
      var current = lock;
      for (var i = 0; i < 4; i++) {
        expect(validatePasswordAttempt(current, monday(13)), isEmpty);
        current = recordPasswordFailure(current, monday(13));
      }
      expect(wrongPasswordMessage(current), contains('Encore 1 essai'));
      current = recordPasswordFailure(current, monday(13));
      expect(current.passwordRetryAt, monday(13, 1));
      expect(codes(validatePasswordAttempt(current, monday(13))), [
        ErrorCodes.exitPasswordRetryLater,
      ]);
      expect(validatePasswordAttempt(current, monday(13, 1)), isEmpty);
      expect(codes(validatePasswordAttempt(current, null)), [
        ErrorCodes.exitPasswordRetryLater,
      ]);
      final reset = recordPasswordSuccess(current);
      expect(reset.passwordFailures, 0);
      expect(reset.passwordRetryAt, isNull);
    });

    test('after 4 failures, trying needs the trusted time', () {
      var current = lock;
      for (var i = 0; i < 4; i++) {
        current = recordPasswordFailure(current, null);
      }
      expect(codes(validatePasswordAttempt(current, null)), [
        ErrorCodes.exitRequiresTrustedTime,
      ]);
    });

    test('a lock without password refuses any try', () {
      expect(codes(validatePasswordAttempt(duringSlots(), monday(13))), [
        ErrorCodes.exitNotAvailable,
      ]);
    });
  });

  group('upcomingTransitions', () {
    EvaluationTime at(DateTime? trusted, [DateTime? bestEffort]) =>
        EvaluationTime(
          trustedNow: trusted,
          bestEffortNow: bestEffort ?? trusted ?? monday(13),
          zone: utc,
        );

    test('mode A suspended: the lock engages at the freeze', () {
      final b = block(lock: duringSlots(freeze: const Duration(hours: 1)));
      expect(upcomingTransitions(b, at(monday(13))), [
        UpcomingTransition(TransitionKind.lockEngages, monday(7, 0, 1)),
      ]);
      expect(upcomingTransitions(b, at(monday(9))), [
        UpcomingTransition(TransitionKind.lockSuspends, monday(12)),
      ]);
    });

    test('mode B: its end and the exit countdown', () {
      final lock = untilLock(monday(20))
          .copyWith(exitState: CountdownRunning(monday(14)));
      expect(upcomingTransitions(block(lock: lock), at(monday(13))), [
        UpcomingTransition(TransitionKind.countdownEnds, monday(14)),
        UpcomingTransition(TransitionKind.lockEnds, monday(20)),
      ]);
    });

    test('scheduled starts, even without trusted time', () {
      final b = block(
        enabled: false,
        enableAt: monday(15),
        pending: PendingLock(startsAt: monday(16), lock: duringSlots()),
      );
      expect(upcomingTransitions(b, at(null, monday(13))), [
        UpcomingTransition(TransitionKind.blockStarts, monday(15)),
        UpcomingTransition(TransitionKind.lockStarts, monday(16)),
      ]);
    });

    test('no lock transition without trusted time', () {
      expect(
        upcomingTransitions(block(lock: duringSlots()), at(null)),
        isEmpty,
      );
    });

    test('a newer kind reads as unknown', () {
      expect(
        UpcomingTransition.fromJson(const {
          'kind': 'sessionEnds',
          'at': '2026-12-07T10:00:00.000Z',
        }).kind,
        TransitionKind.unknown,
      );
    });
  });

  group('JSON and state schema 2', () {
    test('a schema 1 lock (no mode) reads as mode B', () {
      final v1 = untilLock(monday(20)).toJson()
        ..remove('mode')
        ..remove('freezeBeforeSeconds')
        ..remove('passwordFailures')
        ..remove('passwordRetryAt');
      final read = Lock.fromJson(v1);
      expect(read.mode, LockMode.until);
      expect(read, untilLock(monday(20)));
    });

    test('mode A, pending lock and enableAt round-trip', () async {
      final hash = await ExitPassword.create('abcdefgh', iterations: 10);
      final b = block(
        enabled: false,
        enableAt: monday(15),
        pending: PendingLock(
          startsAt: monday(16),
          lock: duringSlots(
            freeze: const Duration(hours: 24),
            policy: ExitPolicy(password: hash, randomTextLength: 30),
          ),
        ),
      );
      final read = Block.fromJson(
        jsonDecode(jsonEncode(b.toJson())) as JsonMap,
      );
      expect(read, b);
      expect(read.hashCode, b.hashCode);
    });

    test('a lock refuses inconsistent terms', () {
      expect(
        () => Lock(
          until: null,
          exitPolicy: ExitPolicy.none(),
          timeZone: frozenUtc,
        ),
        throwsFormatException,
      );
      expect(
        () => Lock(
          until: monday(20),
          freezeBefore: const Duration(minutes: 30),
          exitPolicy: ExitPolicy.none(),
          timeZone: frozenUtc,
        ),
        throwsFormatException,
      );
    });

    test('a schema 1 state file is migrated: read, then written as 2', () {
      final v1 = {
        'schemaVersion': 1,
        'blocks': [
          {
            'id': 'yt',
            'name': 'YouTube',
            'domains': ['youtube.com'],
            'schedule': {'type': 'always'},
            'enabled': true,
            'lock': {
              'until': '2026-12-07T20:00:00.000Z',
              'exitPolicy': {'randomTextLength': 200, 'countdownSeconds': null},
              'timeZone': frozenUtc.toJson(),
              'exitState': {'type': 'none'},
            },
          },
        ],
        'lastKnownTrustedTime': '2026-12-07T10:00:00.000Z',
        'nextDnsProfileId': 'abc123',
      };
      final state = EngineState.parse(jsonEncode(v1));
      final lock = state.blocks.single.lock!;
      expect(lock.mode, LockMode.until);
      expect(lock.until, monday(20));
      final written = jsonDecode(state.encode()) as JsonMap;
      expect(written['schemaVersion'], 2);
      final reread = EngineState.parse(state.encode());
      expect(reread.blocks, state.blocks);
      expect(EngineState.readableSchemaVersions, containsAll([1, 2]));
    });
  });

  group('API DTOs', () {
    test('LockRequest: modes, scheduled start, hidden password', () {
      final a = LockRequest(
        mode: LockMode.duringSlots,
        freezeBefore: const Duration(hours: 1),
        startsAt: monday(9, 0, 1),
        password: 'motdepasse',
        exitPolicy: ExitPolicy(countdown: const Duration(minutes: 15)),
      );
      final read = LockRequest.fromJson(
        jsonDecode(jsonEncode(a.toJson())) as JsonMap,
      );
      expect(read.mode, LockMode.duringSlots);
      expect(read.freezeBefore, const Duration(hours: 1));
      expect(read.startsAt, monday(9, 0, 1));
      expect(read.password, 'motdepasse');
      expect(a.toString(), isNot(contains('motdepasse')));
      expect(
        () => LockRequest(
          mode: LockMode.duringSlots,
          until: monday(20),
          exitPolicy: ExitPolicy.none(),
        ),
        throwsFormatException,
      );
      // Version 1 clients send no mode: mode B.
      final old = LockRequest.fromJson(const {
        'until': '2026-12-07T20:00:00.000Z',
        'exitPolicy': {'randomTextLength': null, 'countdownSeconds': null},
      });
      expect(old.mode, LockMode.until);
    });

    test('ExtendLockRequest takes exactly one change', () {
      final freeze = ExtendLockRequest.fromJson(
        ExtendLockRequest(freezeBefore: const Duration(hours: 24)).toJson(),
      );
      expect(freeze.freezeBefore, const Duration(hours: 24));
      expect(
        () => ExtendLockRequest(
          extendBy: const Duration(hours: 1),
          freezeBefore: Duration.zero,
        ),
        throwsFormatException,
      );
    });

    test('ExitRequest hides the password', () {
      const request = ExitRequest(password: 'motdepasse');
      expect(ExitRequest.fromJson(request.toJson()).password, 'motdepasse');
      expect(request.toString(), isNot(contains('motdepasse')));
      expect(ExitRequest.fromJson(const {}).password, isNull);
    });

    test('UpdateBlockRequest schedules and cancels a start', () {
      final schedule = UpdateBlockRequest.fromJson(
        UpdateBlockRequest(enableAt: monday(9)).toJson(),
      );
      expect(schedule.enableAt, monday(9));
      expect(schedule.isEmpty, isFalse);
      final cancel = UpdateBlockRequest.fromJson(
        UpdateBlockRequest(clearEnableAt: true).toJson(),
      );
      expect(cancel.clearEnableAt, isTrue);
      expect(cancel.isEmpty, isFalse);
    });

    test('BlockView carries the lock phase and the next transitions, never '
        'the hash', () async {
      final hash = await ExitPassword.create('abcdefgh', iterations: 10);
      final view = BlockView(
        block: block(
          lock: duringSlots(policy: ExitPolicy(password: hash)),
        ),
        active: false,
        nextTransitionAt: monday(8, 0, 1),
        lockInForce: false,
        lockPhaseChangeAt: monday(8, 0, 1),
        upcoming: [
          UpcomingTransition(TransitionKind.lockEngages, monday(8, 0, 1)),
        ],
      );
      final encoded = jsonEncode(view.toJson());
      expect(encoded, isNot(contains(base64Encode(hash.hash))));
      final read = BlockView.fromJson(jsonDecode(encoded) as JsonMap);
      expect(read.lockInForce, isFalse);
      expect(read.lockPhaseChangeAt, monday(8, 0, 1));
      expect(read.upcoming.single.kind, TransitionKind.lockEngages);
    });

    test('a BlockView built without the phase: a lock is in force', () {
      final locked = block(lock: duringSlots());
      expect(
        BlockView(
          block: locked,
          active: false,
          nextTransitionAt: null,
        ).lockInForce,
        isTrue,
      );
      expect(
        BlockView(
          block: block(),
          active: false,
          nextTransitionAt: null,
        ).lockInForce,
        isFalse,
      );
    });

    test('a BlockView from an older engine: a lock is in force', () {
      final json =
          BlockView(
              block: block(lock: untilLock(monday(20))),
              active: true,
              nextTransitionAt: null,
            ).toJson()
            ..remove('lockInForce')
            ..remove('upcoming');
      final read = BlockView.fromJson(json);
      expect(read.lockInForce, isTrue);
      expect(read.upcoming, isEmpty);
    });
  });

  test('a suspended mode A lock does not forbid uninstalling', () {
    List<String> check(DateTime now) => codes(
      validateUninstall(
        blocks: [block(lock: duringSlots())],
        force: false,
        degraded: false,
        degradedSince: null,
        trustedNow: now,
      ),
    );
    expect(check(monday(14)), isEmpty);
    expect(check(monday(9)), [ErrorCodes.uninstallForbiddenByLock]);
  });
}
