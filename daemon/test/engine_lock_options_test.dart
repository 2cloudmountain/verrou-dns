import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

// Options de verrou in the engine (M10, decision 020). The harness starts on
// Monday 2026-12-07 10:00 UTC with trusted time and development limits
// (locks of 10 min at most, a 2 min freeze offered).

Matcher throwsCodes(List<String> codes) => throwsA(
  isA<RuleViolationException>().having((e) => e.codes, 'codes', codes),
);

/// Monday 10:05–10:08: a time range a few minutes ahead.
final soon = WeeklySchedule({
  Weekday.monday: [TimeRange.parse('10:05', '10:08')],
});

CreateBlockRequest youtube({
  Schedule? schedule,
  bool enabled = true,
  DateTime? enableAt,
}) => CreateBlockRequest(
  id: 'yt',
  name: 'YouTube',
  domains: const ['youtube.com', 'googlevideo.com'],
  schedule: schedule ?? soon,
  enabled: enabled,
  enableAt: enableAt,
);

LockRequest duringSlots({
  Duration freeze = const Duration(minutes: 2),
  DateTime? startsAt,
  String? password,
  ExitPolicy? exit,
}) => LockRequest(
  mode: LockMode.duringSlots,
  freezeBefore: freeze,
  startsAt: startsAt,
  password: password,
  exitPolicy: exit ?? ExitPolicy.none(),
);

void main() {
  late EngineHarness h;

  tearDown(() => h.dispose());

  Future<void> at(int hour, int minute) async {
    final target = monday(hour, minute);
    final now = h.clock.trustedNow!;
    h.advance(target.difference(now));
    h.engine.refresh();
    // Let the asynchronous save of settled locks and starts finish.
    await pumpEventQueue();
  }

  group('mode A (during the time ranges)', () {
    setUp(() async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
    });

    test('suspended before the freeze: anything goes, nothing is '
        'filtered', () async {
      final view = await h.engine.lockBlock('yt', duringSlots());
      expect(view.lockInForce, isFalse);
      expect(view.lockPhaseChangeAt, monday(10, 3));
      expect(view.block.lock!.until, monday(10, 10)); // implicit dev end
      expect(view.upcoming.first.kind, TransitionKind.lockEngages);

      await h.engine.updateBlock(
        'yt',
        UpdateBlockRequest(removeDomains: const ['googlevideo.com']),
      );
      expect(h.dns.filter, isNull);
      expect(h.engine.status().lockedBlockCount, 0);
    });

    test('in force from the freeze, the time range blocks, then the lock '
        'ends', () async {
      await h.engine.lockBlock('yt', duringSlots());

      await at(10, 3);
      expect(h.engine.blockView('yt').lockInForce, isTrue);
      expect(
        () => h.engine.updateBlock(
          'yt',
          UpdateBlockRequest(removeDomains: const ['youtube.com']),
        ),
        throwsCodes([ErrorCodes.lockForbidsRemoval]),
      );
      expect(
        () => h.engine.removeLock('yt'),
        throwsCodes([ErrorCodes.lockInForce]),
      );
      expect(h.events.whereType<StateChanged>(), isNotEmpty);

      await at(10, 5);
      expect(h.dns.filter, containsAll(['youtube.com', 'googlevideo.com']));

      await at(10, 8);
      expect(h.dns.filter, isNull);
      expect(h.engine.blockView('yt').lockInForce, isFalse);

      await at(10, 10);
      expect(h.engine.state.blockById('yt')!.lock, isNull);
    });

    test('a suspended lock can be removed; disabling the block removes it '
        'too', () async {
      await h.engine.lockBlock('yt', duringSlots());
      final removed = await h.engine.removeLock('yt');
      expect(removed.block.lock, isNull);

      await h.engine.lockBlock('yt', duringSlots());
      final disabled = await h.engine.updateBlock(
        'yt',
        UpdateBlockRequest(enabled: false),
      );
      expect(disabled.block.lock, isNull);
      expect(disabled.block.enabled, isFalse);
      expect(
        StateStore(h.paths).load().blockById('yt')!.lock,
        isNull,
        reason: 'saved',
      );
    });

    test('refused on an always active block (question 2)', () async {
      await h.engine.updateBlock(
        'yt',
        UpdateBlockRequest(schedule: const AlwaysSchedule()),
      );
      expect(
        () => h.engine.lockBlock('yt', duringSlots()),
        throwsCodes([ErrorCodes.lockDuringSlotsNeverSuspended]),
      );
    });

    test('the freeze can be lengthened in force, shortened only when '
        'suspended', () async {
      await h.engine.lockBlock('yt', duringSlots(freeze: Duration.zero));
      final longer = await h.engine.extendLock(
        'yt',
        ExtendLockRequest(freezeBefore: const Duration(minutes: 30)),
      );
      expect(longer.lockInForce, isTrue); // 10:00 is in the freeze now
      expect(
        () => h.engine.extendLock(
          'yt',
          ExtendLockRequest(freezeBefore: Duration.zero),
        ),
        throwsCodes([ErrorCodes.lockForbidsFreezeReduction]),
      );
      expect(
        () => h.engine.extendLock(
          'yt',
          ExtendLockRequest(extendBy: const Duration(minutes: 1)),
        ),
        throwsCodes([ErrorCodes.lockHasNoEnd]),
      );
    });

    test('a mode B lock cannot be removed', () async {
      await h.engine.lockBlock(
        'yt',
        LockRequest(
          duration: const Duration(minutes: 5),
          exitPolicy: ExitPolicy.none(),
        ),
      );
      expect(
        () => h.engine.removeLock('yt'),
        throwsCodes([ErrorCodes.lockInForce]),
      );
    });
  });

  group('scheduled starts', () {
    setUp(() async => h = await EngineHarness.create());

    test('a pending lock can be cancelled, then starts by itself', () async {
      await h.engine.createBlock(
        youtube(schedule: const AlwaysSchedule(), enabled: false),
      );
      final request = LockRequest(
        duration: const Duration(minutes: 5),
        startsAt: monday(10, 4),
        exitPolicy: ExitPolicy.none(),
      );
      var view = await h.engine.lockBlock('yt', request);
      expect(view.block.pendingLock!.lock.until, monday(10, 9));
      expect(view.block.lock, isNull);
      expect(view.upcoming.single.kind, TransitionKind.lockStarts);

      view = await h.engine.removeLock('yt');
      expect(view.block.pendingLock, isNull);

      await h.engine.lockBlock('yt', request);
      await at(10, 4);
      final started = h.engine.blockView('yt');
      expect(started.block.lock, isNotNull);
      expect(started.block.enabled, isTrue);
      expect(started.active, isTrue);
      expect(h.logs, contains('Verrou programmé démarré : yt.'));
      // Saved asynchronously by the refresh.
      for (var i = 0; i < 100; i++) {
        if (StateStore(h.paths).load().blockById('yt')!.lock != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(StateStore(h.paths).load().blockById('yt')!.lock, isNotNull);
    });

    test('development builds: a lock starts within 10 min', () async {
      await h.engine.createBlock(youtube());
      expect(
        () => h.engine.lockBlock('yt', duringSlots(startsAt: monday(10, 11))),
        throwsCodes([ErrorCodes.lockStartTooFar]),
      );
    });

    test('a disabled block enables itself at its scheduled start', () async {
      final view = await h.engine.createBlock(
        youtube(
          schedule: const AlwaysSchedule(),
          enabled: false,
          enableAt: monday(10, 2),
        ),
      );
      expect(view.active, isFalse);
      expect(h.dns.filter, isNot(contains('youtube.com')));
      await at(10, 2);
      expect(h.engine.blockView('yt').active, isTrue);
      expect(h.dns.filter, contains('youtube.com'));
      expect(h.engine.state.blockById('yt')!.enableAt, isNull);
    });

    test('enabling now replaces the scheduled start; an enabled block '
        'refuses one', () async {
      await h.engine.createBlock(
        youtube(enabled: false, enableAt: monday(10, 30)),
      );
      final enabled = await h.engine.updateBlock(
        'yt',
        UpdateBlockRequest(enabled: true),
      );
      expect(enabled.block.enableAt, isNull);
      expect(
        () => h.engine.updateBlock(
          'yt',
          UpdateBlockRequest(enableAt: monday(11)),
        ),
        throwsCodes([ErrorCodes.blockStartRequiresDisabled]),
      );
    });
  });

  group('exit by the third party password', () {
    setUp(() async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube(schedule: const AlwaysSchedule()));
    });

    Future<void> lockWithPassword({ExitPolicy? exit}) => h.engine.lockBlock(
      'yt',
      LockRequest(
        duration: const Duration(minutes: 9),
        password: 'tiers123',
        exitPolicy: exit ?? ExitPolicy.none(),
      ),
    );

    test('only a salted hash is kept; the API shows a marker', () async {
      await lockWithPassword();
      final saved = h.paths.state.readAsStringSync();
      expect(saved, isNot(contains('tiers123')));
      expect(saved, contains('pbkdf2-hmac-sha256'));
      final api = jsonEncode(h.engine.blockView('yt').toJson());
      expect(api, isNot(contains('pbkdf2')));
      expect(api, contains('"password":{"set":true}'));
      expect(h.logs.join('\n'), isNot(contains('tiers123')));
    });

    test('a short password is refused before hashing', () async {
      expect(
        () => h.engine.lockBlock(
          'yt',
          LockRequest(
            duration: const Duration(minutes: 9),
            password: 'abc',
            exitPolicy: ExitPolicy.none(),
          ),
        ),
        throwsCodes([ErrorCodes.exitPasswordTooShort]),
      );
    });

    test('missing or wrong password is refused, the right one lifts the '
        'lock', () async {
      await lockWithPassword();
      expect(
        () => h.engine.startExit('yt'),
        throwsCodes([ErrorCodes.exitPasswordRequired]),
      );
      await expectLater(
        h.engine.startExit('yt', password: 'faux'),
        throwsCodes([ErrorCodes.exitPasswordWrong]),
      );
      expect(h.engine.state.blockById('yt')!.lock!.passwordFailures, 1);
      final started = await h.engine.startExit('yt', password: 'tiers123');
      expect(started, isA<ExitLockLifted>());
      expect(h.engine.state.blockById('yt')!.lock, isNull);
    });

    test('password then countdown', () async {
      await lockWithPassword(
        exit: ExitPolicy(countdown: const Duration(minutes: 1)),
      );
      final started = await h.engine.startExit('yt', password: 'tiers123');
      expect(started, isA<ExitCountdownStarted>());
    });

    test('after 5 failures a wait starts, kept across a restart', () async {
      await lockWithPassword();
      for (var i = 0; i < 5; i++) {
        await expectLater(
          h.engine.startExit('yt', password: 'faux'),
          throwsCodes([ErrorCodes.exitPasswordWrong]),
        );
      }
      await expectLater(
        h.engine.startExit('yt', password: 'tiers123'),
        throwsCodes([ErrorCodes.exitPasswordRetryLater]),
      );
      await h.engine.stop();
      h.build(StateStore(h.paths).load());
      await expectLater(
        h.engine.startExit('yt', password: 'tiers123'),
        throwsCodes([ErrorCodes.exitPasswordRetryLater]),
      );
      h.advance(const Duration(minutes: 1));
      expect(
        await h.engine.startExit('yt', password: 'tiers123'),
        isA<ExitLockLifted>(),
      );
    });

    test('concurrent tries are counted one by one', () async {
      await lockWithPassword();
      final tries = [
        for (var i = 0; i < 6; i++)
          h.engine
              .startExit('yt', password: 'faux')
              .then<String?>((_) => null)
              .catchError(
                (Object e) => (e as RuleViolationException).codes.single,
              ),
      ];
      final codes = await Future.wait(tries);
      expect(
        codes.where((c) => c == ErrorCodes.exitPasswordWrong),
        hasLength(5),
      );
      expect(codes.last, ErrorCodes.exitPasswordRetryLater);
    });
  });

  test('a schema 1 state file is read and saved again as schema 2', () async {
    h = await EngineHarness.create();
    final v1 = jsonEncode({
      'schemaVersion': 1,
      'blocks': [
        {
          'id': 'yt',
          'name': 'YouTube',
          'domains': ['youtube.com'],
          'schedule': {'type': 'always'},
          'enabled': true,
          'lock': {
            'until': '2026-12-07T10:09:00.000Z',
            'exitPolicy': {'randomTextLength': null, 'countdownSeconds': null},
            'timeZone': FrozenTimeZone.capture(
              const FixedOffsetZone(),
              from: DateTime.utc(2026),
            ).toJson(),
            'exitState': {'type': 'none'},
          },
        },
      ],
      'lastKnownTrustedTime': null,
      'nextDnsProfileId': null,
    });
    h.paths.state.writeAsStringSync(v1);
    final loaded = StateStore(h.paths).load();
    expect(loaded.blockById('yt')!.lock!.mode, LockMode.until);
    await h.engine.stop();
    h.build(loaded);
    await h.engine.updateBlock('yt', UpdateBlockRequest(name: 'Vidéos'));
    final saved = jsonDecode(h.paths.state.readAsStringSync()) as JsonMap;
    expect(saved['schemaVersion'], 2);
  });

  group('after a sleep (the monotonic clock stopped)', () {
    /// The real time goes on, the clocks of the engine do not.
    void sleep(Duration d) =>
        h.systemClock.current = h.systemClock.current.add(d);

    test('a suspended lock is in force until the next server time', () async {
      DateTime? serverTime;
      h = await EngineHarness.create(
        trustedTimeProbe: (h) async {
          if (serverTime case final time?) h.clock.recordServerTime(time);
        },
      );
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', duringSlots());
      expect(h.engine.blockView('yt').lockInForce, isFalse);

      sleep(const Duration(minutes: 6)); // 10:06, in the time range.

      expect(h.engine.blockView('yt').lockInForce, isTrue);
      await expectLater(
        h.engine.removeLock('yt'),
        throwsCodes([ErrorCodes.lockInForce]),
      );
      await expectLater(
        h.engine.deleteBlock('yt'),
        throwsCodes([ErrorCodes.lockForbidsDeletion]),
      );

      // Back online, after the range: the engine asks for the time itself.
      serverTime = monday(10, 9);
      final view = await h.engine.removeLock('yt');
      expect(view.block.lock, isNull);
    });

    test('the network change brings the time and applies the slot at '
        'once', () async {
      h = await EngineHarness.create(
        trustedTimeProbe: (h) async =>
            h.clock.recordServerTime(h.systemClock.current),
      );
      await h.engine.createBlock(youtube());
      expect(h.dns.filter, isNull);

      sleep(const Duration(minutes: 6));
      await h.engine.networkChanged();

      expect(h.dns.filter, contains('youtube.com'));
    });

    test('a lock that has ended is not one any more, for the actions '
        'too', () async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock(
        'yt',
        LockRequest(
          duration: const Duration(minutes: 5),
          exitPolicy: ExitPolicy.none(),
        ),
      );
      sleep(const Duration(hours: 5));
      h.systemClock.current = h.systemClock.current.add(
        const Duration(minutes: 5),
      );
      h.monotonic.advance(const Duration(minutes: 5));

      expect(h.engine.blockView('yt').block.lock, isNull);
      await h.engine.deleteBlock('yt');
      expect(h.engine.state.blocks, isEmpty);
    });

    test('the wait after wrong passwords cannot be avoided', () async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', duringSlots(password: 'tiers123'));
      sleep(const Duration(minutes: 6));

      for (var i = 0; i < kFreePasswordAttempts - 1; i++) {
        await expectLater(
          h.engine.startExit('yt', password: 'faux$i'),
          throwsCodes([ErrorCodes.exitPasswordWrong]),
        );
      }
      // The next failure imposes a wait, counted on the trusted time.
      for (var i = 0; i < 2; i++) {
        await expectLater(
          h.engine.startExit('yt', password: 'encore$i'),
          throwsCodes([ErrorCodes.exitRequiresTrustedTime]),
        );
      }
    });

    test('a change of VPN does not count its delay from a late '
        'time', () async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', duringSlots());

      sleep(const Duration(hours: 24));
      final view = await h.engine.setVpn(const SetVpnRequest('mullvad'));

      expect(view.pending!.requestedAt, isNull);
      h.clock.recordServerTime(h.systemClock.current);
      h.engine.refresh();
    });
  });

  test('an exit passed for one lock never lifts the one set '
      'meanwhile', () async {
    h = await EngineHarness.create();
    await h.engine.createBlock(youtube());
    await h.engine.lockBlock('yt', duringSlots(password: 'tiers123'));
    final asked = h.engine.state.blockById('yt')!.lock!.exitPolicy;
    await h.engine.removeLock('yt');
    await h.engine.lockBlock('yt', duringSlots(password: 'tiers123'));

    final blocks = h.engine.blocks;
    final time = EvaluationTime.of(h.clock);
    for (final step in [
      () => blocks.liftLock(h.engine.state, 'yt', time, policy: asked),
      () => blocks.startCountdown(h.engine.state, 'yt', time, policy: asked),
      () => blocks.recordPasswordTry(
        h.engine.state,
        'yt',
        time,
        success: true,
        policy: asked,
      ),
    ]) {
      expect(step, throwsCodes([ErrorCodes.exitLockChanged]));
    }
  });
}
