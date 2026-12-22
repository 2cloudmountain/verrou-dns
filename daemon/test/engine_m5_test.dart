import 'dart:async';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

Matcher throwsCodes(List<String> codes) => throwsA(
  isA<RuleViolationException>().having((e) => e.codes, 'codes', codes),
);

CreateBlockRequest youtube() => CreateBlockRequest(
  id: 'yt',
  name: 'YouTube',
  domains: const ['youtube.com'],
);

LockRequest lockFor(Duration d) =>
    LockRequest(duration: d, exitPolicy: ExitPolicy.none());

/// Engine behaviour added in M5: `profile.json`, the degraded mode and the
/// uninstallation (decision 009 §6, §7).
void main() {
  late EngineHarness h;

  tearDown(() => h.dispose());

  group('profile.json', () {
    test('follows the profile created by the reconciliation', () async {
      h = await EngineHarness.create();

      await h.setUpNextDns();

      expect(ProfileStore(h.paths.profile).read(), 'prof1');
    });

    test('is written at start from the state', () async {
      h = await EngineHarness.create(
        state: EngineState(blocks: const [], nextDnsProfileId: 'abc'),
      );

      await h.engine.start();

      expect(ProfileStore(h.paths.profile).read(), 'abc');
    });
  });

  group('degraded mode', () {
    Future<EngineHarness> degraded({bool trustedTime = true}) =>
        EngineHarness.create(
          state: EngineState(blocks: const [], nextDnsProfileId: 'abc'),
          apiKey: 'good-key',
          degraded: true,
          trustedTime: trustedTime,
        );

    test('reports the degraded mode', () async {
      h = await degraded();

      expect(h.engine.mode, EngineMode.degraded);
      expect(h.engine.status().mode, EngineMode.degraded);
      expect(h.engine.status().fallbackAvailable, isFalse);
    });

    test('never reconciles: the frozen denylist stays as it is', () async {
      h = await degraded();

      await h.engine.start();
      await h.engine.reconcile();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(h.gateway.syncs, isEmpty);
      expect(h.dns.filter, isNull, reason: 'nothing resolves anyway');
    });

    test('refuses every change with STATE_UNREADABLE', () async {
      h = await degraded();

      await expectLater(
        h.engine.createBlock(youtube()),
        throwsCodes([ErrorCodes.stateUnreadable]),
      );
      await expectLater(
        h.engine.setup('good-key'),
        throwsCodes([ErrorCodes.stateUnreadable]),
      );
      await expectLater(
        h.engine.startFallback(),
        throwsCodes([ErrorCodes.stateUnreadable]),
      );
      await expectLater(
        h.engine.startExit('yt'),
        throwsCodes([ErrorCodes.stateUnreadable]),
      );
    });

    test('never writes the state files', () async {
      h = await degraded();

      await h.engine.healthTick();

      expect(h.paths.state.existsSync(), isFalse);
      expect(h.stateCopy.file.existsSync(), isFalse);
    });

    test('records its start with the first trusted time, and keeps the '
        'earliest one', () async {
      h = await degraded(trustedTime: false);

      await h.engine.healthTick();
      expect(h.engine.status().degradedSince, isNull);
      expect(h.paths.degradedSince.existsSync(), isFalse);

      h.clock.recordServerTime(monday(11));
      await h.engine.healthTick();
      expect(h.engine.status().degradedSince, monday(11));

      expect(
        await DegradedSinceStore(h.paths.degradedSince).record(monday(12)),
        monday(11),
      );
    });

    test('the time probe brings the trusted time all along, so the delay can '
        'elapse', () async {
      var probes = 0;
      h = await EngineHarness.create(
        degraded: true,
        trustedTime: false,
        trustedTimeProbe: (h) async {
          probes++;
          h.clock.recordServerTime(monday(10));
        },
      );

      await h.engine.healthTick();
      expect(h.engine.status().degradedSince, monday(10));

      await h.engine.healthTick();
      expect(probes, 2, reason: 'the monotonic clock may stop in sleep');
    });

    test('a failing time probe is logged, the health tick goes on', () async {
      h = await EngineHarness.create(
        degraded: true,
        trustedTime: false,
        trustedTimeProbe: (_) async => throw StateError('no network'),
      );

      await h.engine.healthTick();

      expect(h.engine.status().degradedSince, isNull);
      expect(h.logs, contains(contains('Sonde de l’heure fiable')));
    });

    test('uninstalling is refused without trusted time', () async {
      h = await EngineHarness.create(
        degraded: true,
        trustedTime: false,
        uninstaller: (_) async {},
      );
      await h.engine.healthTick();

      await expectLater(
        h.engine.uninstall(const UninstallRequest()),
        throwsCodes([ErrorCodes.uninstallForbiddenDegraded]),
      );
    });

    test('uninstalling is refused before the delay, accepted after', () async {
      final calls = <String>[];
      h = await EngineHarness.create(
        degraded: true,
        uninstaller: (_) async => calls.add('uninstall'),
      );
      await h.engine.healthTick(); // records the start (trusted time)

      h.advance(kDegradedUninstallDelay - const Duration(seconds: 1));
      await expectLater(
        h.engine.uninstall(const UninstallRequest()),
        throwsCodes([ErrorCodes.uninstallForbiddenDegraded]),
      );
      expect(calls, isEmpty);

      h.advance(const Duration(seconds: 1));
      await h.engine.uninstall(const UninstallRequest());
      await h.engine.done;
      expect(calls, ['uninstall']);
    });
  });

  group('uninstall', () {
    test('is unavailable without an installation (dry run)', () async {
      h = await EngineHarness.create();

      await expectLater(
        h.engine.uninstall(const UninstallRequest()),
        throwsCodes([ErrorCodes.uninstallUnavailable]),
      );
    });

    test('is refused while a block is locked', () async {
      final calls = <String>[];
      h = await EngineHarness.create(
        uninstaller: (_) async => calls.add('uninstall'),
      );
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));

      await expectLater(
        h.engine.uninstall(const UninstallRequest()),
        throwsCodes([ErrorCodes.uninstallForbiddenByLock]),
      );
      expect(calls, isEmpty);
      expect(h.engine.isUninstalling, isFalse);
    });

    test('runs after the answer, then stops the engine', () async {
      final calls = <String>[];
      h = await EngineHarness.create(
        uninstaller: (_) async => calls.add('uninstall'),
      );
      await h.engine.createBlock(youtube());

      await h.engine.uninstall(const UninstallRequest());
      expect(calls, isEmpty, reason: 'the API answers first');
      expect(h.engine.status().uninstalling, isTrue);
      await expectLater(
        h.engine.createBlock(
          CreateBlockRequest(id: 'x', domains: const ['x.com']),
        ),
        throwsCodes([ErrorCodes.uninstallInProgress]),
      );
      await expectLater(
        h.engine.uninstall(const UninstallRequest()),
        throwsCodes([ErrorCodes.uninstallInProgress]),
      );

      await h.engine.done;
      expect(calls, ['uninstall']);
    });

    test('a failed uninstallation leaves the engine running', () async {
      h = await EngineHarness.create(
        uninstaller: (_) async => throw StateError('boom'),
      );

      await h.engine.uninstall(const UninstallRequest());
      await Future<void>.delayed(const Duration(milliseconds: 500));

      expect(h.engine.isUninstalling, isFalse);
      expect(h.logs.last, contains('en échec'));
      await h.engine.createBlock(youtube());
    });

    test('--force ignores the locks in a development build', () async {
      final calls = <String>[];
      h = await EngineHarness.create(
        uninstaller: (_) async => calls.add('uninstall'),
      );
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));

      if (kVerrouDev) {
        await h.engine.uninstall(const UninstallRequest(force: true));
        await h.engine.done;
        expect(calls, ['uninstall']);
      } else {
        await expectLater(
          h.engine.uninstall(const UninstallRequest(force: true)),
          throwsCodes([ErrorCodes.uninstallForceUnavailable]),
        );
      }
    });

    test('the kill switch of an installed engine uninstalls', () async {
      final calls = <String>[];
      final ks = await KillSwitchFixture.create();
      addTearDown(ks.dispose);
      h = await EngineHarness.create(
        killSwitch: ks.killSwitch,
        uninstaller: (_) async => calls.add('uninstall'),
      );
      await h.engine.createBlock(youtube());
      await h.engine.lockBlock('yt', lockFor(const Duration(minutes: 5)));

      ks.trigger();
      await h.engine.healthTick();

      expect(calls, ['uninstall']);
      await h.engine.done;
    });

    test('no system enforcement while uninstalling', () async {
      final gate = Completer<void>();
      h = await EngineHarness.create(uninstaller: (_) => gate.future);
      await h.engine.healthTick();
      final before = h.system.actions.length;

      await h.engine.uninstall(const UninstallRequest());
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await h.engine.healthTick();

      expect(h.system.actions.length, before);
      gate.complete();
      await h.engine.done;
    });
  });
}
