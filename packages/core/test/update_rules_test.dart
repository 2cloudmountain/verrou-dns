import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

void main() {
  const sampleHash =
      '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

  ReleaseManifest manifest({
    String version = '1.0.4',
    int build = 1,
    String mode = 'final',
    String platform = 'windows-x64',
    List<int> reads = const [1],
  }) => ReleaseManifest(
    version: ReleaseVersion.parse(version, build),
    buildMode: mode,
    platform: platform,
    stateSchemaReads: reads,
    stateSchemaWrites: 1,
    apiVersion: kApiVersion,
    files: const {'verroudns.exe': sampleHash},
  );

  List<RuleViolation> check(
    ReleaseManifest candidate, {
    ReleaseVersion current = const ReleaseVersion(1, 0, 3, 7),
    ReleaseVersion? highestInstalled,
    String platform = 'windows-x64',
    int stateSchemaVersion = 1,
    bool degraded = false,
    bool uninstalling = false,
    bool updateInProgress = false,
    bool devBuild = false,
  }) => validateUpdate(
    manifest: candidate,
    current: current,
    highestInstalled: highestInstalled,
    platform: platform,
    stateSchemaVersion: stateSchemaVersion,
    degraded: degraded,
    uninstalling: uninstalling,
    updateInProgress: updateInProgress,
    devBuild: devBuild,
  );

  List<String> codes(List<RuleViolation> violations) => [
    for (final v in violations) v.code,
  ];

  group('validateUpdate', () {
    test('accepts a newer final manifest on a final engine', () {
      expect(check(manifest()), isEmpty);
    });

    group('build mode', () {
      test('rejects a dev manifest on a final engine', () {
        final violations = check(manifest(mode: 'dev'));

        expect(codes(violations), [ErrorCodes.updateWrongBuildMode]);
        expect(violations.single.message, isNotEmpty);
      });

      test('rejects a final manifest on a dev engine', () {
        final violations = check(manifest(), devBuild: true);

        expect(codes(violations), [ErrorCodes.updateWrongBuildMode]);
        expect(violations.single.message, isNotEmpty);
      });

      test('accepts a dev manifest on a dev engine', () {
        expect(check(manifest(mode: 'dev'), devBuild: true), isEmpty);
      });
    });

    group('platform', () {
      test('rejects a manifest for another platform', () {
        final violations = check(manifest(platform: 'macos-arm64'));

        expect(codes(violations), [ErrorCodes.updateWrongPlatform]);
        expect(violations.single.message, isNotEmpty);
      });
    });

    group('monotonicity', () {
      test('rejects the same version and build', () {
        final violations = check(manifest(version: '1.0.3', build: 7));

        expect(codes(violations), [ErrorCodes.updateNotNewer]);
        expect(violations.single.message, isNotEmpty);
      });

      test('rejects an older version', () {
        final violations = check(manifest(version: '1.0.2', build: 99));

        expect(codes(violations), [ErrorCodes.updateNotNewer]);
      });

      test('accepts the same version with a newer build', () {
        expect(check(manifest(version: '1.0.3', build: 8)), isEmpty);
      });

      test('rejects a downgrade below highestInstalled', () {
        final violations = check(
          manifest(),
          highestInstalled: const ReleaseVersion(1, 0, 5, 0),
        );

        expect(codes(violations), [ErrorCodes.updateNotNewer]);
      });

      test('accepts a release newer than highestInstalled', () {
        expect(
          check(
            manifest(version: '1.0.5'),
            highestInstalled: const ReleaseVersion(1, 0, 5, 0),
          ),
          isEmpty,
        );
      });

      test('uses current when highestInstalled is lower than current', () {
        const lowerHistory = ReleaseVersion(1, 0, 0, 0);

        expect(
          codes(
            check(
              manifest(version: '1.0.3', build: 7),
              highestInstalled: lowerHistory,
            ),
          ),
          [ErrorCodes.updateNotNewer],
        );
        expect(
          check(
            manifest(version: '1.0.3', build: 8),
            highestInstalled: lowerHistory,
          ),
          isEmpty,
        );
      });
    });

    group('state schema', () {
      test('rejects a release that cannot read the current schema', () {
        final violations = check(manifest(reads: const [2]));

        expect(codes(violations), [ErrorCodes.updateSchemaUnsupported]);
        expect(violations.single.message, isNotEmpty);
      });

      test('accepts a release that can read the current schema', () {
        expect(check(manifest(reads: const [1, 2])), isEmpty);
      });
    });

    test('reports multiple manifest violations in deterministic order', () {
      final violations = check(
        manifest(
          version: '1.0.3',
          build: 7,
          mode: 'dev',
          platform: 'macos-arm64',
        ),
      );

      expect(codes(violations), [
        ErrorCodes.updateWrongBuildMode,
        ErrorCodes.updateWrongPlatform,
        ErrorCodes.updateNotNewer,
      ]);
      for (final violation in violations) {
        expect(violation.message, isNotEmpty);
      }
    });

    group('blocking engine states', () {
      final wrongManifest = manifest(
        version: '1.0.0',
        build: 0,
        mode: 'dev',
        platform: 'macos-arm64',
        reads: const [2],
      );

      test('returns a single updateUnavailable when uninstalling', () {
        final violations = check(wrongManifest, uninstalling: true);

        expect(codes(violations), [ErrorCodes.updateUnavailable]);
        expect(violations.single.message, isNotEmpty);
      });

      test('returns a single updateUnavailable when degraded', () {
        final violations = check(wrongManifest, degraded: true);

        expect(codes(violations), [ErrorCodes.updateUnavailable]);
        expect(violations.single.message, isNotEmpty);
      });

      test('returns a single updateInProgress when an update is running', () {
        final violations = check(wrongManifest, updateInProgress: true);

        expect(codes(violations), [ErrorCodes.updateInProgress]);
        expect(violations.single.message, isNotEmpty);
      });

      test('prioritises uninstalling over degraded', () {
        final uninstallOnly = check(manifest(), uninstalling: true);
        final both = check(manifest(), uninstalling: true, degraded: true);

        expect(codes(both), [ErrorCodes.updateUnavailable]);
        expect(both.single.message, equals(uninstallOnly.single.message));
      });
    });
  });

  group('updateReadyAt', () {
    final now = DateTime.utc(2026, 12, 16, 12);
    final requested = DateTime.utc(2026, 12, 16, 10);

    test('returns now immediately when no block is locked', () {
      expect(
        updateReadyAt(anyLocked: false, requestedAt: null, now: now),
        equals(now),
      );
    });

    test('returns null when locked and requestedAt is null', () {
      expect(
        updateReadyAt(anyLocked: true, requestedAt: null, now: now),
        isNull,
      );
    });

    test('returns requestedAt plus delay when locked with trusted time', () {
      expect(
        updateReadyAt(
          anyLocked: true,
          requestedAt: requested,
          now: now,
          // Explicit: the default follows the build mode of the test run.
          // ignore: avoid_redundant_argument_values
          delay: const Duration(hours: 24),
        ),
        equals(DateTime.utc(2026, 12, 17, 10)),
      );
    });

    test('uses 24 h delay in final builds and 30 s in dev builds', () {
      expect(
        kLockedUpdateDelay,
        kVerrouDev ? const Duration(seconds: 30) : const Duration(hours: 24),
      );
    });

    test('sets the update validation window to 2 minutes', () {
      expect(kUpdateValidationWindow, const Duration(minutes: 2));
    });
  });

  group('api dtos', () {
    test('EngineMode.fromJson handles known and unknown values', () {
      expect(EngineMode.fromJson('normal'), EngineMode.normal);
      expect(EngineMode.fromJson('somethingNew'), EngineMode.unknown);
    });

    test('PendingUpdateView round-trips with null and non-null instants', () {
      const withoutTimes = PendingUpdateView(
        version: '1.0.4',
        build: 1,
        requestedAt: null,
        readyAt: null,
      );
      final decodedWithoutTimes = PendingUpdateView.fromJson(
        withoutTimes.toJson(),
      );

      expect(decodedWithoutTimes.version, '1.0.4');
      expect(decodedWithoutTimes.build, 1);
      expect(decodedWithoutTimes.requestedAt, isNull);
      expect(decodedWithoutTimes.readyAt, isNull);

      final withTimes = PendingUpdateView(
        version: '1.0.4',
        build: 2,
        requestedAt: DateTime.utc(2026, 12, 16, 10),
        readyAt: DateTime.utc(2026, 12, 17, 10),
      );
      final decodedWithTimes = PendingUpdateView.fromJson(withTimes.toJson());

      expect(decodedWithTimes.version, '1.0.4');
      expect(decodedWithTimes.build, 2);
      expect(decodedWithTimes.requestedAt, equals(withTimes.requestedAt));
      expect(decodedWithTimes.readyAt, equals(withTimes.readyAt));
    });

    test('UpdateRequest round-trips through toJson and fromJson', () {
      const request = UpdateRequest(source: r'C:\updates\verroudns-1.0.4');
      final decoded = UpdateRequest.fromJson(request.toJson());

      expect(decoded.source, request.source);
    });

    test('EngineStatus.fromJson defaults missing update fields', () {
      final base = EngineStatus(
        version: '1.0.3',
        buildMode: 'final',
        mode: EngineMode.normal,
        now: DateTime.utc(2026, 12, 16, 12),
        trustedTime: DateTime.utc(2026, 12, 16, 12),
        profileId: 'abc123',
        nextDnsReachable: true,
        nextDnsFailingSince: null,
        lastSyncAt: DateTime.utc(2026, 12, 16, 11, 55),
        lastSyncError: null,
        fallbackAvailable: false,
        fallbackActiveUntil: null,
        fallbackUpstream: null,
        systemAdapter: 'DryRun',
        systemError: null,
        blockCount: 2,
        activeBlockCount: 1,
        lockedBlockCount: 1,
      );
      final json = base.toJson()
        ..remove('build')
        ..remove('apiVersion')
        ..remove('pendingUpdate');

      final decoded = EngineStatus.fromJson(json);

      expect(decoded.build, 0);
      expect(decoded.apiVersion, 1);
      expect(decoded.apiVersion, kApiVersion);
      expect(decoded.pendingUpdate, isNull);
    });

    test('EngineStatus round-trips build, apiVersion and pendingUpdate', () {
      final readyAt = DateTime.utc(2026, 12, 17, 10);
      final status = EngineStatus(
        version: '1.0.3',
        buildMode: 'final',
        mode: EngineMode.normal,
        now: DateTime.utc(2026, 12, 16, 12),
        trustedTime: DateTime.utc(2026, 12, 16, 12),
        profileId: 'abc123',
        nextDnsReachable: true,
        nextDnsFailingSince: null,
        lastSyncAt: DateTime.utc(2026, 12, 16, 11, 55),
        lastSyncError: null,
        fallbackAvailable: false,
        fallbackActiveUntil: null,
        fallbackUpstream: null,
        systemAdapter: 'DryRun',
        systemError: null,
        blockCount: 2,
        activeBlockCount: 1,
        lockedBlockCount: 1,
        build: 7,
        apiVersion: 2,
        pendingUpdate: PendingUpdateView(
          version: '1.0.4',
          build: 1,
          requestedAt: DateTime.utc(2026, 12, 16, 10),
          readyAt: readyAt,
        ),
      );

      final decoded = EngineStatus.fromJson(status.toJson());

      expect(decoded.build, 7);
      expect(decoded.apiVersion, 2);
      expect(decoded.pendingUpdate, isNotNull);
      expect(decoded.pendingUpdate!.version, '1.0.4');
      expect(decoded.pendingUpdate!.build, 1);
      expect(decoded.pendingUpdate!.readyAt, equals(readyAt));
    });
  });
}
