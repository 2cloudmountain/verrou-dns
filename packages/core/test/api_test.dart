import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

/// Encodes to a JSON string and back, as over the wire.
JsonMap wire(JsonMap json) =>
    jsonDecode(jsonEncode(json)) as Map<String, Object?>;

void main() {
  group('ApiError', () {
    test('round-trips with its violations', () {
      final error = ApiError.fromViolations(const [
        RuleViolation(ErrorCodes.lockForbidsRemoval, 'Pas de retrait.'),
        RuleViolation(ErrorCodes.lockForbidsDisable, 'Pas de désactivation.'),
      ]);

      final back = ApiError.fromJson(wire(error.toJson()));

      expect(back.code, ErrorCodes.lockForbidsRemoval);
      expect(back.message, 'Pas de retrait. Pas de désactivation.');
      expect(back.codes, [
        ErrorCodes.lockForbidsRemoval,
        ErrorCodes.lockForbidsDisable,
      ]);
    });

    test('codes falls back to the main code without violations', () {
      final error = ApiError(ErrorCodes.notFound, 'Introuvable.');

      expect(ApiError.fromJson(wire(error.toJson())).codes, [
        ErrorCodes.notFound,
      ]);
    });
  });

  group('EngineStatus', () {
    test('round-trips, nullable fields included', () {
      final status = EngineStatus(
        version: kVerrouVersion,
        buildMode: kBuildModeLabel,
        mode: EngineMode.normal,
        now: monday(10),
        trustedTime: null,
        dnsReachable: false,
        dnsFailingSince: monday(9, 55),
        systemAdapter: 'DryRun',
        systemError: null,
        blockCount: 3,
        activeBlockCount: 2,
        lockedBlockCount: 1,
        dnsServer: 'Google',
      );

      final back = EngineStatus.fromJson(wire(status.toJson()));

      expect(back.toJson(), status.toJson());
      expect(back.mode, EngineMode.normal);
      expect(back.dnsReachable, isFalse);
      expect(back.dnsFailingSince, monday(9, 55));
      expect(back.dnsServer, 'Google');
      expect(back.trustedTime, isNull);
    });

    test('round-trips the degraded mode and the uninstall flag', () {
      final status = EngineStatus(
        version: kVerrouVersion,
        buildMode: kBuildModeLabel,
        mode: EngineMode.degraded,
        now: monday(10),
        trustedTime: monday(10),
        dnsReachable: true,
        dnsFailingSince: null,
        systemAdapter: 'Windows',
        systemError: null,
        blockCount: 0,
        activeBlockCount: 0,
        lockedBlockCount: 0,
        degradedSince: monday(9),
        uninstalling: true,
      );

      final back = EngineStatus.fromJson(wire(status.toJson()));

      expect(back.mode, EngineMode.degraded);
      expect(back.degradedSince, monday(9));
      expect(back.uninstalling, isTrue);
    });

    test('still sends the fields the older clients require', () {
      final json = EngineStatus(
        version: kVerrouVersion,
        buildMode: kBuildModeLabel,
        mode: EngineMode.normal,
        now: monday(10),
        trustedTime: null,
        dnsReachable: true,
        dnsFailingSince: null,
        systemAdapter: 'DryRun',
        systemError: null,
        blockCount: 0,
        activeBlockCount: 0,
        lockedBlockCount: 0,
      ).toJson();

      expect(json['nextDnsReachable'], isTrue);
      expect(json['fallbackAvailable'], isFalse);
      for (final key in [
        'profileId',
        'nextDnsFailingSince',
        'lastSyncAt',
        'lastSyncError',
        'fallbackActiveUntil',
        'fallbackUpstream',
      ]) {
        expect(json, containsPair(key, isNull));
      }
    });

    test('a mode of an engine with NextDNS reads as unknown', () {
      expect(EngineMode.fromJson('apiAccessLost'), EngineMode.unknown);
      expect(EngineMode.fromJson('fallback'), EngineMode.unknown);
    });

    test('reads a status without the M5 fields', () {
      final json =
          wire(
              EngineStatus(
                version: kVerrouVersion,
                buildMode: kBuildModeLabel,
                mode: EngineMode.normal,
                now: monday(10),
                trustedTime: null,
                dnsReachable: true,
                dnsFailingSince: null,
                systemAdapter: 'DryRun',
                systemError: null,
                blockCount: 0,
                activeBlockCount: 0,
                lockedBlockCount: 0,
              ).toJson(),
            )
            ..remove('degradedSince')
            ..remove('uninstalling');

      final back = EngineStatus.fromJson(json);

      expect(back.degradedSince, isNull);
      expect(back.uninstalling, isFalse);
    });

    test('UninstallRequest defaults to no force', () {
      expect(UninstallRequest.fromJson(const {}).force, isFalse);
      expect(
        UninstallRequest.fromJson(
          wire(const UninstallRequest(force: true).toJson()),
        ).force,
        isTrue,
      );
    });

    test('reads a mode it does not know as unknown (newer engine)', () {
      expect(EngineMode.fromJson('off'), EngineMode.unknown);
    });
  });

  group('BlockView', () {
    test('round-trips the block and its current state', () {
      final block = Block(
        id: 'yt',
        name: 'YouTube',
        domains: const ['youtube.com'],
        schedule: weekly(const [(Weekday.monday, '09:00', '17:00')]),
        enabled: true,
        lock: Lock(
          until: monday(12),
          exitPolicy: ExitPolicy(randomTextLength: 20),
          timeZone: frozenUtc,
        ),
      );
      final view = BlockView(
        block: block,
        active: true,
        nextTransitionAt: monday(17),
      );

      final back = blockListFromJson(wire(blockListToJson([view]))).single;

      expect(back.block, block);
      expect(back.active, isTrue);
      expect(back.nextTransitionAt, monday(17));
    });
  });

  group('requests', () {
    test('CreateBlockRequest uses defaults for missing fields', () {
      final request = CreateBlockRequest.fromJson(const {
        'templateId': 'youtube',
      });

      expect(request.templateId, 'youtube');
      expect(request.domains, isEmpty);
      expect(request.schedule, const AlwaysSchedule());
      expect(request.enabled, isTrue);
    });

    test('CreateBlockRequest round-trips', () {
      final request = CreateBlockRequest(
        id: 'news',
        name: 'Actu',
        domains: const ['lemonde.fr'],
        schedule: weekly(const [(Weekday.friday, '22:00', '02:00')]),
        enabled: false,
      );

      final back = CreateBlockRequest.fromJson(wire(request.toJson()));

      expect(back.id, 'news');
      expect(back.name, 'Actu');
      expect(back.domains, ['lemonde.fr']);
      expect(back.schedule, request.schedule);
      expect(back.enabled, isFalse);
    });

    test('UpdateBlockRequest only sends the given fields', () {
      final request = UpdateBlockRequest(addDomains: const ['a.com']);

      expect(request.toJson(), {
        'addDomains': ['a.com'],
      });
      final back = UpdateBlockRequest.fromJson(wire(request.toJson()));
      expect(back.addDomains, ['a.com']);
      expect(back.domains, isNull);
      expect(back.enabled, isNull);
      expect(back.isEmpty, isFalse);
      expect(UpdateBlockRequest().isEmpty, isTrue);
    });

    test('LockRequest needs exactly one of until and duration', () {
      expect(
        () => LockRequest(exitPolicy: ExitPolicy.none()),
        throwsFormatException,
      );
      expect(
        () => LockRequest(
          exitPolicy: ExitPolicy.none(),
          until: monday(12),
          duration: const Duration(minutes: 5),
        ),
        throwsFormatException,
      );

      final request = LockRequest(
        exitPolicy: ExitPolicy(countdown: const Duration(minutes: 15)),
        duration: const Duration(minutes: 10),
      );
      final back = LockRequest.fromJson(wire(request.toJson()));
      expect(back.duration, const Duration(minutes: 10));
      expect(back.until, isNull);
      expect(back.exitPolicy, request.exitPolicy);
    });

    test('ExtendLockRequest needs exactly one of until and extendBy', () {
      expect(ExtendLockRequest.new, throwsFormatException);

      final back = ExtendLockRequest.fromJson(
        wire(ExtendLockRequest(until: monday(13)).toJson()),
      );
      expect(back.until, monday(13));
      expect(back.extendBy, isNull);
    });

    test('durations beyond 10,000 years are format errors', () {
      // Regression (robustness tests, 2026-12-13): a huge number of seconds
      // made DateTime.add throw a RangeError in the engine (a 500).
      const huge = 8640000000001;
      final policy = {'randomTextLength': null, 'countdownSeconds': null};
      expect(
        () => LockRequest.fromJson({
          'durationSeconds': huge,
          'exitPolicy': policy,
        }),
        throwsFormatException,
      );
      expect(
        () => ExtendLockRequest.fromJson(const {'extendBySeconds': -huge}),
        throwsFormatException,
      );
      expect(
        () => ExitPolicy.fromJson(const {'countdownSeconds': huge}),
        throwsFormatException,
      );
      const max = 10000 * 366 * 24 * 3600;
      expect(
        ExtendLockRequest.fromJson(const {'extendBySeconds': max}).extendBy,
        const Duration(seconds: max),
      );
    });

    test('an exit policy with an unknown field is a format error', () {
      // Decision 015: a stricter step written by a newer version must never
      // be read as an easier exit.
      expect(
        () => ExitPolicy.fromJson(const {
          'randomTextLength': 200,
          'countdownSeconds': 3600,
          'cooldownSeconds': 86400,
        }),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('cooldownSeconds'),
          ),
        ),
      );
      expect(
        () => LockRequest.fromJson(const {
          'durationSeconds': 3600,
          'exitPolicy': {'randomTextLength': 200, 'extra': null},
        }),
        throwsFormatException,
      );
    });

    test('an exit policy may omit its fields', () {
      expect(ExitPolicy.fromJson(const {}), ExitPolicy.none());
      expect(
        ExitPolicy.fromJson(const {'randomTextLength': 200}),
        ExitPolicy(randomTextLength: 200),
      );
    });
  });

  group('ExitStarted', () {
    test('a challenge carries the image, not the text', () {
      final started = ExitChallengeStarted(
        ChallengeImage(
          sessionId: 's1',
          length: 20,
          generation: 0,
          png: Uint8List.fromList([1, 2, 3]),
        ),
      );

      final back = ExitStarted.fromJson(wire(started.toJson()));

      expect(back, isA<ExitChallengeStarted>());
      final challenge = (back as ExitChallengeStarted).challenge;
      expect(challenge.sessionId, 's1');
      expect(challenge.png, [1, 2, 3]);
    });

    test('a countdown carries its end', () {
      final back = ExitStarted.fromJson(
        wire(ExitCountdownStarted(monday(11)).toJson()),
      );

      expect((back as ExitCountdownStarted).endsAt, monday(11));
    });
  });

  group('WebSocket messages', () {
    test('every challenge command round-trips', () {
      final commands = <ChallengeCommand>[
        const ChallengeKey('s1', 'a'),
        const ChallengeBackspace('s1'),
        const ChallengePaste('s1'),
        const ChallengeSubmit('s1'),
      ];

      for (final command in commands) {
        final back = ChallengeCommand.fromJson(wire(command.toJson()));
        expect(back.runtimeType, command.runtimeType);
        expect(back.sessionId, 's1');
      }
      expect(
        (ChallengeCommand.fromJson(
          wire(commands.first.toJson()),
        ) as ChallengeKey).character,
        'a',
      );
    });

    test('rejects an unknown client message', () {
      expect(
        () => ChallengeCommand.fromJson(const {'type': 'x', 'sessionId': 's'}),
        throwsFormatException,
      );
    });

    test('every engine event round-trips', () {
      final image = ChallengeImage(
        sessionId: 's1',
        length: 20,
        generation: 2,
        png: Uint8List.fromList([9]),
      );
      final events = <EngineEvent>[
        ChallengeResetEvent(
          reason: ChallengeResetReason.pasted,
          challenge: image,
        ),
        ChallengePassedEvent(
          sessionId: 's1',
          result: ChallengeResult.countdownStarted,
          countdownEndsAt: monday(11),
        ),
        CountdownTick(blockId: 'yt', endsAt: monday(11), remainingSeconds: 42),
        ErrorEvent(ApiError(ErrorCodes.challengeNotFound, 'Défi inconnu.')),
      ];

      for (final event in events) {
        final back = EngineEvent.fromJson(wire(event.toJson()));
        expect(back.toJson(), event.toJson());
      }
    });
  });

  test('the API port depends on the build mode', () {
    expect(kApiPort, kVerrouDev ? 47854 : 47853);
  });
}
