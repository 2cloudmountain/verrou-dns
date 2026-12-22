import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

Matcher throwsCodes(List<String> codes) => throwsA(
  isA<RuleViolationException>().having((e) => e.codes, 'codes', codes),
);

CreateBlockRequest youtube({Schedule schedule = const AlwaysSchedule()}) =>
    CreateBlockRequest(
      id: 'yt',
      name: 'YouTube',
      domains: const ['youtube.com', 'googlevideo.com'],
      schedule: schedule,
    );

LockRequest lockFor(Duration d, {ExitPolicy? exit}) =>
    LockRequest(duration: d, exitPolicy: exit ?? ExitPolicy.none());

/// Types the current challenge text of [sessionId] and submits it.
Future<List<EngineEvent>> typeChallenge(
  EngineHarness h,
  String sessionId,
) async {
  final target = h.engine.challenges.find(sessionId)!.session.target;
  for (final char in target.split('')) {
    h.monotonic.advance(const Duration(milliseconds: 150));
    await h.engine.handleChallenge(ChallengeKey(sessionId, char));
  }
  return await h.engine.handleChallenge(ChallengeSubmit(sessionId));
}

void main() {
  late EngineHarness h;

  tearDown(() => h.dispose());

  group('blocks', () {
    setUp(() async => h = await EngineHarness.create());

    test('a created block is saved and reported active', () async {
      final view = await h.engine.createBlock(youtube());

      expect(view.active, isTrue);
      expect(view.block.domains, {'googlevideo.com', 'youtube.com'});
      expect(StateStore(h.paths).load().blockById('yt'), view.block);
    });

    test('a block from a template gets its name, domains and an id', () async {
      final view = await h.engine.createBlock(
        CreateBlockRequest(templateId: 'youtube', domains: const ['yt.be']),
      );

      expect(view.block.id, 'youtube');
      expect(view.block.name, 'YouTube');
      expect(view.block.domains, {'youtube.com', 'ytimg.com', 'yt.be'});

      final second = await h.engine.createBlock(
        CreateBlockRequest(templateId: 'youtube'),
      );
      expect(second.block.id, 'youtube-2');
    });

    test('refuses an unknown template and a duplicate id', () async {
      await h.engine.createBlock(youtube());

      expect(
        () => h.engine.createBlock(CreateBlockRequest(templateId: 'nope')),
        throwsCodes([ErrorCodes.templateNotFound]),
      );
      expect(
        () => h.engine.createBlock(youtube()),
        throwsCodes([ErrorCodes.duplicateBlockId]),
      );
    });

    test('refuses more than 5000 distinct domains', () async {
      final domains = [for (var i = 0; i < 5001; i++) 'd$i.example.com'];

      expect(
        () => h.engine.createBlock(
          CreateBlockRequest(name: 'Gros', domains: domains),
        ),
        throwsCodes([ErrorCodes.tooManyDomains]),
      );
      expect(h.engine.state.blocks, isEmpty);
    });

    test('updates an unlocked block freely', () async {
      await h.engine.createBlock(youtube());

      final view = await h.engine.updateBlock(
        'yt',
        UpdateBlockRequest(
          removeDomains: const ['googlevideo.com'],
          addDomains: const ['youtu.be'],
          enabled: false,
        ),
      );

      expect(view.block.domains, {'youtu.be', 'youtube.com'});
      expect(view.block.enabled, isFalse);
      expect(view.active, isFalse);
    });

    test('refuses an empty update and an unknown block', () async {
      await h.engine.createBlock(youtube());

      expect(
        () => h.engine.updateBlock('yt', UpdateBlockRequest()),
        throwsCodes([ErrorCodes.emptyUpdate]),
      );
      expect(
        () => h.engine.deleteBlock('nope'),
        throwsCodes([ErrorCodes.blockNotFound]),
      );
    });

    test('deletes an unlocked block', () async {
      await h.engine.createBlock(youtube());

      await h.engine.deleteBlock('yt');

      expect(h.engine.state.blocks, isEmpty);
      expect(StateStore(h.paths).load().blocks, isEmpty);
    });
  });

  group('locks', () {
    setUp(() async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));
    });

    test('a lock is counted from the engine time and saved', () {
      final lock = h.engine.state.blockById('yt')!.lock!;

      expect(lock.until, monday(10, 5));
      expect(StateStore(h.paths).load().blockById('yt')!.lock, lock);
    });

    test('every softening is refused, the state is unchanged', () async {
      final before = h.engine.state;

      expect(
        () => h.engine.updateBlock(
          'yt',
          UpdateBlockRequest(removeDomains: const ['youtube.com']),
        ),
        throwsCodes([ErrorCodes.lockForbidsRemoval]),
      );
      expect(
        () => h.engine.updateBlock('yt', UpdateBlockRequest(enabled: false)),
        throwsCodes([ErrorCodes.lockForbidsDisable]),
      );
      expect(
        () => h.engine.updateBlock(
          'yt',
          UpdateBlockRequest(
            schedule: WeeklySchedule({
              Weekday.monday: [TimeRange.parse('09:00', '17:00')],
            }),
          ),
        ),
        throwsCodes([ErrorCodes.lockForbidsScheduleReduction]),
      );
      expect(
        () => h.engine.deleteBlock('yt'),
        throwsCodes([ErrorCodes.lockForbidsDeletion]),
      );
      expect(
        () => h.engine.extendLock('yt', ExtendLockRequest(until: monday(10))),
        throwsCodes([ErrorCodes.lockForbidsShortening]),
      );
      expect(
        () => h.engine.lockBlock('yt', lockFor(const Duration(minutes: 1))),
        throwsCodes([ErrorCodes.lockAlreadyExists]),
      );
      expect(h.engine.state.blocks, before.blocks);
    });

    test('hardening is allowed while locked', () async {
      final view = await h.engine.updateBlock(
        'yt',
        UpdateBlockRequest(addDomains: const ['ytimg.com'], name: 'YT'),
      );
      final extended = await h.engine.extendLock(
        'yt',
        ExtendLockRequest(extendBy: const Duration(minutes: 3)),
      );

      expect(view.block.domains, contains('ytimg.com'));
      expect(extended.block.lock!.until, monday(10, 8));
    });

    test('development builds refuse locks longer than 10 min', () {
      expect(
        () => h.engine.extendLock(
          'yt',
          ExtendLockRequest(extendBy: const Duration(minutes: 30)),
        ),
        throwsCodes([ErrorCodes.lockTooLong]),
      );
    });

    test('the lock is removed once its end has passed', () async {
      h.advance(const Duration(minutes: 5));
      h.engine
        ..refresh()
        ..refresh();
      await Future<void>.delayed(Duration.zero);
      expect(h.logs.where((l) => l == 'Verrou terminé : yt.'), hasLength(1));

      expect(h.engine.state.blockById('yt')!.isLocked, isFalse);
      await h.engine.deleteBlock('yt');
      expect(h.logs, contains('Verrou terminé : yt.'));
    });

    test('without trusted time a lock never expires', () async {
      final restarted = TrustedClock(
        system: h.systemClock,
        monotonic: h.monotonic,
      );
      h
        ..clock = restarted
        ..build(StateStore(h.paths).load())
        ..systemClock.current = monday(23);

      h.engine.refresh();

      expect(h.engine.state.blockById('yt')!.isLocked, isTrue);
      expect(
        () => h.engine.deleteBlock('yt'),
        throwsCodes([ErrorCodes.lockForbidsDeletion]),
      );
    });
  });

  test('a lock end past the last possible date is refused', () async {
    // Regression (robustness tests, 2026-12-13): DateTime.add threw a
    // RangeError (an internal error for the API).
    h = await EngineHarness.create(limits: LockLimits.release);
    await h.engine.createBlock(youtube());
    await h.engine.lockBlock(
      'yt',
      LockRequest(until: DateTime.utc(275000), exitPolicy: ExitPolicy.none()),
    );

    expect(
      () => h.engine.extendLock(
        'yt',
        ExtendLockRequest(extendBy: const Duration(days: 10000 * 366)),
      ),
      throwsCodes([ErrorCodes.lockTooLong]),
    );
    expect(h.engine.state.blockById('yt')!.lock!.until, DateTime.utc(275000));
  });

  group('early exit', () {
    setUp(() async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
    });

    test('is refused without exit policy or without lock', () async {
      expect(
        () => h.engine.startExit('yt'),
        throwsCodes([ErrorCodes.blockNotLocked]),
      );
      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));
      expect(
        () => h.engine.startExit('yt'),
        throwsCodes([ErrorCodes.exitNotAvailable]),
      );
    });

    test('a passed text challenge lifts the lock', () async {
      await h.engine.lockBlock(
        'yt',
        lockFor(
          const Duration(minutes: 5),
          exit: ExitPolicy(randomTextLength: 20),
        ),
      );

      final started = await h.engine.startExit('yt') as ExitChallengeStarted;
      expect(started.challenge.length, 20);
      expect(started.challenge.png, isNotEmpty);

      final events = await typeChallenge(h, started.challenge.sessionId);

      expect(
        events.single,
        isA<ChallengePassedEvent>().having(
          (e) => e.result,
          'result',
          ChallengeResult.lockLifted,
        ),
      );
      expect(h.engine.state.blockById('yt')!.isLocked, isFalse);
      expect(h.engine.challenges.count, 0);
    });

    test('a challenge of an ended lock cannot exit the next lock', () async {
      // Regression (model-based tests, 2026-12-13): the challenge was kept
      // by block, so a short text started for an expired lock lifted a new,
      // stronger lock on the same block.
      await h.engine.lockBlock(
        'yt',
        lockFor(
          const Duration(minutes: 1),
          exit: ExitPolicy(randomTextLength: 20),
        ),
      );
      final old = await h.engine.startExit('yt') as ExitChallengeStarted;
      h.advance(const Duration(minutes: 2)); // The first lock ends.
      await h.engine.lockBlock(
        'yt',
        lockFor(
          const Duration(minutes: 5),
          exit: ExitPolicy(randomTextLength: 200),
        ),
      );

      expect(h.engine.challenges.find(old.challenge.sessionId), isNull);
      final events = await h.engine.handleChallenge(
        ChallengeSubmit(old.challenge.sessionId),
      );
      expect(
        (events.single as ErrorEvent).error.code,
        ErrorCodes.challengeNotFound,
      );
      expect(h.engine.state.blockById('yt')!.isLocked, isTrue);
    });

    test('a paste gives a new image, a wrong text too', () async {
      await h.engine.lockBlock(
        'yt',
        lockFor(
          const Duration(minutes: 5),
          exit: ExitPolicy(randomTextLength: 20),
        ),
      );
      final started = await h.engine.startExit('yt') as ExitChallengeStarted;
      final id = started.challenge.sessionId;

      final pasted = await h.engine.handleChallenge(ChallengePaste(id));
      final wrong = await h.engine.handleChallenge(ChallengeSubmit(id));

      expect(
        (pasted.single as ChallengeResetEvent).reason,
        ChallengeResetReason.pasted,
      );
      expect((pasted.single as ChallengeResetEvent).challenge.generation, 1);
      expect(
        (wrong.single as ChallengeResetEvent).reason,
        ChallengeResetReason.typedTooFast,
      );
      expect(h.engine.state.blockById('yt')!.isLocked, isTrue);
    });

    test('an unknown session gets an error event', () async {
      final events = await h.engine.handleChallenge(const ChallengeSubmit('x'));

      expect(
        (events.single as ErrorEvent).error.code,
        ErrorCodes.challengeNotFound,
      );
    });

    test('text then countdown: the lock ends with the countdown', () async {
      await h.engine.lockBlock(
        'yt',
        lockFor(
          const Duration(minutes: 9),
          exit: ExitPolicy(
            randomTextLength: 20,
            countdown: const Duration(seconds: 30),
          ),
        ),
      );
      final started = await h.engine.startExit('yt') as ExitChallengeStarted;

      final passed =
          (await typeChallenge(h, started.challenge.sessionId)).single
              as ChallengePassedEvent;

      expect(passed.result, ChallengeResult.countdownStarted);
      expect(h.engine.state.blockById('yt')!.isLocked, isTrue);
      h.advance(const Duration(seconds: 31));
      h.engine.refresh();
      expect(h.engine.state.blockById('yt')!.isLocked, isFalse);
    });

    test('a countdown alone starts at once and can be cancelled', () async {
      await h.engine.lockBlock(
        'yt',
        lockFor(
          const Duration(minutes: 5),
          exit: ExitPolicy(countdown: const Duration(seconds: 30)),
        ),
      );

      final started = await h.engine.startExit('yt') as ExitCountdownStarted;
      expect(started.endsAt, monday(10).add(const Duration(seconds: 30)));
      expect(
        () => h.engine.startExit('yt'),
        throwsCodes([ErrorCodes.exitCountdownAlreadyRunning]),
      );

      await h.engine.cancelExit('yt');
      expect(h.engine.state.blockById('yt')!.lock!.exitState, const ExitIdle());
    });

    test(
      'a countdown needs trusted time, checked before any challenge',
      () async {
        h = await EngineHarness.create(trustedTime: false);
        await h.engine.createBlock(youtube());
        await h.engine.lockBlock(
          'yt',
          lockFor(
            const Duration(minutes: 5),
            exit: ExitPolicy(
              randomTextLength: 20,
              countdown: const Duration(seconds: 30),
            ),
          ),
        );

        expect(
          () => h.engine.startExit('yt'),
          throwsCodes([ErrorCodes.exitRequiresTrustedTime]),
        );
        expect(h.engine.challenges.count, 0);
      },
    );
  });

  group('filtering', () {
    setUp(() async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
    });

    test(
      'a schedule transition changes the filter and clears the cache',
      () async {
        await h.engine.updateBlock(
          'yt',
          UpdateBlockRequest(
            schedule: WeeklySchedule({
              Weekday.monday: [TimeRange.parse('10:00', '11:00')],
            }),
          ),
        );
        expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});
        final clears = h.dns.cacheClears;

        h.advance(const Duration(hours: 1));
        h.engine
          ..refresh()
          ..refresh();

        expect(h.dns.filter, isNull);
        expect(h.dns.cacheClears, clears + 1);
      },
    );

    test(
      'every active block is filtered, locked or not (decision 024)',
      () async {
        await h.engine.createBlock(
          CreateBlockRequest(id: 'news', name: 'Actu', domains: const ['a.fr']),
        );
        expect(h.engine.mode, EngineMode.normal);
        const all = {'a.fr', 'googlevideo.com', 'youtube.com'};
        expect(h.dns.filter, all, reason: 'nothing is locked');

        await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));
        expect(h.dns.filter, all);

        // An inactive block is not filtered.
        await h.engine.updateBlock('news', UpdateBlockRequest(enabled: false));
        expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});

        // The end of a lock leaves its block active, hence filtered.
        h.advance(const Duration(minutes: 6));
        h.engine.refresh();
        expect(h.engine.state.blockById('yt')!.isLocked, isFalse);
        expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});
      },
    );
  });

  group('DNS servers', () {
    test(
      'an outage is reported with its start, blocks stay filtered',
      () async {
        h = await EngineHarness.create();
        await h.engine.createBlock(youtube());
        h.dns.serversAnswer = false;
        await h.engine.healthTick();
        h.advance(const Duration(minutes: 3));
        await h.engine.healthTick();

        var status = h.engine.status();
        expect(status.mode, EngineMode.normal);
        expect(status.dnsReachable, isFalse);
        expect(status.dnsFailingSince, monday(10));
        expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});

        h.dns.serversAnswer = true;
        h.advance(const Duration(seconds: 10));
        await h.engine.healthTick();
        status = h.engine.status();
        expect(status.dnsReachable, isTrue);
        expect(status.dnsFailingSince, isNull);
      },
    );

    test('a change of server is shown and sent to the clients', () async {
      h = await EngineHarness.create();
      await h.engine.healthTick();
      await pumpEventQueue();
      h.events.clear();
      expect(h.engine.status().dnsServer, 'Cloudflare');

      h.dns.upstreamLabel = 'Google';
      await h.engine.healthTick();
      await pumpEventQueue();

      expect(
        h.events.whereType<StateChanged>().last.status.dnsServer,
        'Google',
      );
    });
  });

  group('health loop', () {
    test('applies the system settings through the adapter', () async {
      h = await EngineHarness.create();

      await h.engine.healthTick();
      await h.engine.healthTick();

      expect(h.system.actions, hasLength(3));
      expect(h.engine.status().systemAdapter, 'DryRun');
    });

    test('gives the adapter the domains of the locked active blocks only '
        '(decision 015, F10, F12)', () async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());

      await h.engine.enforceSystem();
      expect(h.system.protectedDomains, isEmpty);

      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));
      await h.engine.enforceSystem();
      expect(h.system.protectedDomains, {'youtube.com', 'googlevideo.com'});
      expect(h.system.actions.last, contains('youtube.com'));
    });

    test('saves the trusted time', () async {
      h = await EngineHarness.create();

      await h.engine.healthTick();

      expect(StateStore(h.paths).load().lastKnownTrustedTime, monday(10));
    });

    test('the development kill switch restores the system and stops', () async {
      final dir = await Directory.systemTemp.createTemp('verroudns_ks_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/killswitch');
      h = await EngineHarness.create(killSwitch: KillSwitch(file));
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));

      await h.engine.healthTick();
      expect(h.system.actions.last, isNot(contains('restaurerait')));
      file.writeAsStringSync('');
      await h.engine.healthTick();

      expect(h.system.actions.last, contains('restaurerait'));
      await h.engine.done;
    });

    test('start enforces, stop closes', () async {
      h = await EngineHarness.create();

      await h.engine.start();

      expect(h.system.actions, isNotEmpty);
      await h.engine.stop();
      expect(h.engine.done, completes);
    });
  });

  test('state.changed events follow the changes', () async {
    h = await EngineHarness.create();

    await h.engine.createBlock(youtube());
    await Future<void>.delayed(Duration.zero);

    expect(h.events.whereType<StateChanged>(), isNotEmpty);
    expect(h.events.whereType<StateChanged>().last.status.blockCount, 1);
  });

  group('limits on what a request can add', () {
    WeeklySchedule ranges(int count) => WeeklySchedule({
      Weekday.monday: [
        for (var i = 0; i < count; i++) TimeRange(10 * i, 10 * i + 5),
      ],
    });

    test('at most $kMaxRangesPerDay time ranges a day', () async {
      await h.engine.createBlock(
        CreateBlockRequest(
          id: 'a',
          name: 'A',
          schedule: ranges(kMaxRangesPerDay),
        ),
      );
      final tooMany = ranges(kMaxRangesPerDay + 1);
      await expectLater(
        h.engine.updateBlock('a', UpdateBlockRequest(schedule: tooMany)),
        throwsCodes([ErrorCodes.tooManyTimeRanges]),
      );
      await expectLater(
        h.engine.createBlock(
          CreateBlockRequest(id: 'b', name: 'B', schedule: tooMany),
        ),
        throwsCodes([ErrorCodes.tooManyTimeRanges]),
      );
    });

    test('at most $kMaxBlocks blocks; more in a saved state still '
        'work', () async {
      final blocks = [
        for (var i = 0; i <= kMaxBlocks; i++)
          Block(
            id: 'b$i',
            name: 'B$i',
            domains: const ['example.com'],
            enabled: false,
            schedule: const AlwaysSchedule(),
          ),
      ];
      h.build(EngineState.parse(EngineState(blocks: blocks).encode()));
      await h.engine.updateBlock('b0', UpdateBlockRequest(name: 'Autre'));
      await expectLater(
        h.engine.createBlock(CreateBlockRequest(id: 'z', name: 'Z')),
        throwsCodes([ErrorCodes.tooManyBlocks]),
      );
    });
  });
}
