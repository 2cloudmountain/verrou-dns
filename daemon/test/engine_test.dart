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

  group('NextDNS setup and reconciliation', () {
    setUp(() async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
    });

    test('before setup the local DNS filters active blocks itself', () {
      h.engine.refresh();

      expect(h.engine.mode, EngineMode.notConfigured);
      expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});
    });

    test('a refused key is reported and not stored', () async {
      expect(
        () => h.engine.setup('bad-key'),
        throwsCodes([ErrorCodes.setupInvalidApiKey]),
      );
      expect(h.secrets.apiKey, isNull);
    });

    test('an unreachable API during setup is a 503', () async {
      h.gateway.failure = NextDnsNetworkError('down');

      expect(
        () => h.setUpNextDns(),
        throwsA(isA<EngineUnavailableException>()),
      );
    });

    test('setup stores the key and creates the profile; the local DNS still '
        'filters the active blocks', () async {
      await h.setUpNextDns();

      expect(h.secrets.apiKey, 'good-key');
      expect(h.gateway.syncs.single, {
        'googlevideo.com': true,
        'youtube.com': true,
      });
      expect(h.engine.state.nextDnsProfileId, 'prof1');
      expect(StateStore(h.paths).load().nextDnsProfileId, 'prof1');
      expect(h.dns.profileId, 'prof1');
      expect(h.engine.mode, EngineMode.normal);
      expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});
    });

    test('a schedule transition clears the cache and reconciles', () async {
      await h.engine.updateBlock(
        'yt',
        UpdateBlockRequest(
          schedule: WeeklySchedule({
            Weekday.monday: [TimeRange.parse('10:00', '11:00')],
          }),
        ),
      );
      await h.setUpNextDns();
      final clears = h.dns.cacheClears;

      h.advance(const Duration(hours: 1));
      h.engine.refresh();
      await h.engine.reconcile();

      expect(h.dns.cacheClears, clears + 1);
      expect(h.gateway.syncs.last, {
        'googlevideo.com': false,
        'youtube.com': false,
      });
    });

    test(
      '10 min of refused access: every active block filtered locally',
      () async {
        // Final-build limits: the lock must outlast the 10 minutes.
        await h.dispose();
        h = await EngineHarness.create(limits: LockLimits.release);
        await h.engine.createBlock(youtube());
        await h.engine.createBlock(
          CreateBlockRequest(id: 'news', name: 'Actu', domains: const ['a.fr']),
        );
        await h.engine.lockBlock('yt', lockFor(const Duration(hours: 1)));
        await h.setUpNextDns();
        h.gateway.failure = NextDnsAccessDenied('revoked');

        await h.engine.reconcile();
        expect(h.engine.mode, EngineMode.normal);
        h.advance(const Duration(minutes: 10));
        await h.engine.reconcile();

        expect(h.engine.mode, EngineMode.apiAccessLost);
        expect(h.dns.filter, {'a.fr', 'googlevideo.com', 'youtube.com'});
        expect(h.engine.status().lastSyncError, contains('refuse'));

        h.gateway.failure = null;
        await h.engine.reconcile();
        expect(h.engine.mode, EngineMode.normal);
        // Still filtered in the normal mode: no block depends on the
        // profile (decisions 015, F2, and 024).
        expect(h.dns.filter, {'a.fr', 'googlevideo.com', 'youtube.com'});
      },
    );

    test('another API key is refused while a block is locked, unless the '
        'current one is refused (decision 015, F17)', () async {
      await h.dispose();
      h = await EngineHarness.create(limits: LockLimits.release);
      await h.engine.createBlock(youtube());
      await h.setUpNextDns();
      await h.engine.lockBlock('yt', lockFor(const Duration(hours: 1)));

      await expectLater(
        h.engine.setup(h.gateway.validKey),
        throwsCodes([ErrorCodes.setupForbiddenByLock]),
      );

      h.gateway.failure = NextDnsAccessDenied('revoked');
      await h.engine.reconcile();
      h.advance(const Duration(minutes: 10));
      await h.engine.reconcile();
      expect(h.engine.mode, EngineMode.apiAccessLost);
      h.gateway.failure = null;

      await h.engine.setup(h.gateway.validKey);
      expect(h.engine.mode, EngineMode.normal);
    });

    test('normal mode: every active block is filtered locally, locked or '
        'not (decision 024)', () async {
      await h.engine.createBlock(
        CreateBlockRequest(id: 'news', name: 'Actu', domains: const ['a.fr']),
      );
      await h.setUpNextDns();
      expect(h.engine.mode, EngineMode.normal);
      const all = {'a.fr', 'googlevideo.com', 'youtube.com'};
      expect(h.dns.filter, all, reason: 'nothing is locked');

      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));
      expect(h.dns.filter, all);

      // The dashboard (or a deleted profile, a revoked key, a blocked API)
      // changes nothing.
      h.gateway.failure = NextDnsNetworkError('API blocked');
      await h.engine.reconcile();
      expect(h.dns.filter, all);

      // An inactive block is not filtered.
      await h.engine.updateBlock('news', UpdateBlockRequest(enabled: false));
      expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});

      // The end of a lock leaves its block active, hence filtered.
      h.advance(const Duration(minutes: 6));
      h.engine.refresh();
      expect(h.engine.state.blockById('yt')!.isLocked, isFalse);
      expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});
    });
  });

  group('fallback mode', () {
    setUp(() async {
      h = await EngineHarness.create();
      await h.engine.createBlock(youtube());
      await h.setUpNextDns();
    });

    Future<void> nextDnsDownFor(Duration d) async {
      h.dns.nextDnsAnswers = false;
      await h.engine.healthTick();
      h.advance(d);
      await h.engine.healthTick();
    }

    test('is not available while NextDNS answers', () {
      expect(
        () => h.engine.startFallback(),
        throwsCodes([ErrorCodes.fallbackNotAvailable]),
      );
    });

    test('needs Internet: no reference point and no API answer', () async {
      h.gateway.probeResult = false;
      // The last API answer (setup) is older than 2 min.
      await nextDnsDownFor(const Duration(minutes: 3));

      expect(h.engine.status().fallbackAvailable, isFalse);
      expect(h.engine.status().nextDnsReachable, isFalse);
    });

    test('2 reference points make it available', () async {
      h
        ..gateway.probeResult = false
        ..dns.referencePointsReachable = 2;
      await nextDnsDownFor(const Duration(seconds: 30));

      expect(h.engine.status().fallbackAvailable, isTrue);
    });

    test('an API answer alone makes it available (option 3)', () async {
      await nextDnsDownFor(const Duration(seconds: 30));

      expect(h.engine.status().fallbackAvailable, isTrue);
    });

    test(
      'activation filters all active blocks and ends when NextDNS is back',
      () async {
        await nextDnsDownFor(const Duration(seconds: 30));

        final started = await h.engine.startFallback() as ExitChallengeStarted;
        expect(started.challenge.length, 500);
        final passed =
            (await typeChallenge(h, started.challenge.sessionId)).single
                as ChallengePassedEvent;

        expect(passed.result, ChallengeResult.fallbackActivated);
        expect(h.engine.mode, EngineMode.fallback);
        expect(h.dns.fallbackLabel, 'Cloudflare');
        expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});
        expect(h.engine.status().fallbackUpstream, 'Cloudflare');

        h.dns.nextDnsAnswers = true;
        h.advance(const Duration(seconds: 10));
        await h.engine.healthTick();

        expect(h.engine.mode, EngineMode.normal);
        expect(h.dns.fallbackLabel, isNull);
        expect(h.dns.filter, {'googlevideo.com', 'youtube.com'});
      },
    );

    test('ends by itself after its duration', () async {
      await nextDnsDownFor(const Duration(seconds: 30));
      final started = await h.engine.startFallback() as ExitChallengeStarted;
      await typeChallenge(h, started.challenge.sessionId);

      h.monotonic.advance(EngineTimings.dev.fallbackDuration);
      h.engine.refresh();

      expect(h.engine.mode, EngineMode.normal);
      expect(h.dns.fallbackLabel, isNull);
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

    test('refreshes and saves the NextDNS addresses', () async {
      h = await EngineHarness.create();

      await h.engine.healthTick();

      expect(h.gateway.apiAddresses, ['192.0.2.2']);
      expect(h.dns.nextDnsAddresses, ['192.0.2.1']);
      expect(BootstrapStore(h.paths.bootstrap).load(), {
        'dns.nextdns.io': ['192.0.2.1'],
        'api.nextdns.io': ['192.0.2.2'],
      });
    });

    test(
      'keeps working NextDNS addresses when the refresh answers a block',
      () async {
        h = await EngineHarness.create();
        await h.engine.healthTick();
        // `api.nextdns.io` put in a block: NextDNS answers 0.0.0.0 / ::, or
        // a block page address when the dashboard enables one.
        h.dns.resolved = {
          'dns.nextdns.io': ['198.51.100.7'],
          'api.nextdns.io': ['0.0.0.0', '::'],
        };
        h.monotonic.advance(h.timings.bootstrapRefreshInterval);
        await h.engine.healthTick();
        h.dns.resolved = {
          'api.nextdns.io': ['203.0.113.80'],
        };
        h.monotonic.advance(h.timings.bootstrapRefreshInterval);
        await h.engine.healthTick();

        expect(h.gateway.apiAddresses, ['203.0.113.80', '192.0.2.2']);
        expect(h.dns.nextDnsAddresses, ['198.51.100.7', '192.0.2.1']);
        expect(BootstrapStore(h.paths.bootstrap).load(), {
          'dns.nextdns.io': ['198.51.100.7', '192.0.2.1'],
          'api.nextdns.io': ['203.0.113.80', '192.0.2.2'],
        });
      },
    );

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

    test('start enforces, reconciles with a stored key, stop closes', () async {
      h = await EngineHarness.create(apiKey: 'good-key');

      await h.engine.start();
      // The reconciliation runs in the background and writes the state: wait
      // for its result, a fixed delay is too short on a busy machine.
      final watch = Stopwatch()..start();
      while (h.engine.state.nextDnsProfileId == null &&
          watch.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      expect(h.system.actions, isNotEmpty);
      expect(h.gateway.syncs, isNotEmpty);
      expect(h.engine.state.nextDnsProfileId, 'prof1');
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
}
