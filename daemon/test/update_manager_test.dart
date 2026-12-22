import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

import 'support/engine_fakes.dart';

final class FakeInstaller implements ReleaseInstaller {
  FakeInstaller({required this.spareExecutable, required this.installed});

  @override
  final File spareExecutable;

  final File installed;
  final List<String> putCalls = [];
  bool failNextPut = false;
  int guardianRestarts = 0;
  int engineRestarts = 0;

  @override
  String get executableName => 'verroudns.exe';

  /// Holds [putInPlace] until it completes.
  Future<void>? gate;

  @override
  Future<void> putInPlace(File source, void Function(String) log) async {
    await gate;
    if (failNextPut) {
      failNextPut = false;
      throw StateError('simulated install failure');
    }
    final content = await source.readAsString();
    await spareExecutable.parent.create(recursive: true);
    await source.copy(spareExecutable.path);
    await installed.parent.create(recursive: true);
    await source.copy(installed.path);
    putCalls.add(content);
  }

  @override
  Future<void> restartGuardian(void Function(String) log) async {
    guardianRestarts++;
  }

  @override
  Future<void> restartEngine(void Function(String) log) async {
    engineRestarts++;
  }
}

void main() {
  final wallNow = DateTime.utc(2026, 12, 16, 12);

  late SimpleKeyPair kp;
  late List<int> pub;
  late Directory tmp;
  late DataPaths data;
  late UpdatePaths paths;
  late FakeInstaller installer;

  setUpAll(() async {
    kp = await Ed25519().newKeyPair();
    pub = (await kp.extractPublicKey()).bytes;
  });

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('verroudns_update_test_');
    data = DataPaths(Directory('${tmp.path}/data')..createSync());
    paths = UpdatePaths(data);
    final spare = File('${tmp.path}/spare/verroudns.exe')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('old-binary');
    final installed = File('${tmp.path}/installed/verroudns.exe')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('old-binary');
    installer = FakeInstaller(spareExecutable: spare, installed: installed);
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<Directory> makeRelease({
    String version = '0.0.2',
    int build = 1,
    String mode = 'dev',
    String platform = 'test-x64',
    String content = 'new-binary',
    bool badSignature = false,
    bool tamperAfterSigning = false,
    Map<String, String>? extraFiles,
  }) async {
    final dir = tmp.createTempSync('release_');
    final exeFile = File('${dir.path}/verroudns.exe');
    await exeFile.writeAsString(content);
    final files = <String, String>{
      'verroudns.exe': sha256.convert(utf8.encode(content)).toString(),
    };
    if (extraFiles != null) {
      for (final MapEntry(:key, :value) in extraFiles.entries) {
        await File('${dir.path}/$key').writeAsString(value);
        files[key] = sha256.convert(utf8.encode(value)).toString();
      }
    }
    final manifest = ReleaseManifest(
      version: ReleaseVersion.parse(version, build),
      buildMode: mode,
      platform: platform,
      stateSchemaReads: const [EngineState.schemaVersion],
      stateSchemaWrites: EngineState.schemaVersion,
      apiVersion: 1,
      files: files,
    );
    final bytes = manifest.encode();
    await File('${dir.path}/$kReleaseManifestFileName').writeAsBytes(bytes);
    final signingKey = badSignature ? await Ed25519().newKeyPair() : kp;
    final signature = await Ed25519().sign(bytes, keyPair: signingKey);
    await File('${dir.path}/$kReleaseSignatureFileName')
        .writeAsString('${base64.encode(signature.bytes)}\n');
    if (tamperAfterSigning) {
      await exeFile.writeAsString('$content-tampered');
    }
    return dir;
  }

  UpdateManager manager({
    Duration delay = const Duration(hours: 24),
    ReleaseVersion? current,
    List<List<int>>? publicKeys,
  }) => UpdateManager(
    paths: paths,
    installer: installer,
    platform: 'test-x64',
    current: current ?? ReleaseVersion.parse('0.0.1', 5),
    wallClock: () => wallNow,
    publicKeys: publicKeys ?? [pub],
    delay: delay,
    devBuild: true,
  );

  UpdateContext ctx({
    bool locked = false,
    DateTime? trusted,
    bool degraded = false,
    bool uninstalling = false,
  }) => (
    degraded: degraded,
    uninstalling: uninstalling,
    anyLocked: locked,
    trustedNow: trusted,
  );

  Future<void> expectViolation(Future<Object?> f, String code) => expectLater(
    f,
    throwsA(
      isA<RuleViolationException>().having(
        (e) => e.codes,
        'codes',
        contains(code),
      ),
    ),
  );

  void writePending({required ReleaseVersion to, ReleaseVersion? from}) {
    paths.pending
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'from': (from ?? ReleaseVersion.parse('0.0.1', 5)).toJson(),
          'to': to.toJson(),
          'appliedAt': wallNow.toIso8601String(),
        }),
      );
  }

  ReleaseVersion readHighest() => ReleaseVersion.fromJson(
    asJsonMap(jsonDecode(paths.highest.readAsStringSync()), 'highest.json'),
  );

  void ignoreLog(String _) {}

  group('request()', () {
    test('queues a valid release immediately when no lock is active', () async {
      final dir = await makeRelease();
      final trusted = DateTime.utc(2026, 12, 16, 14);
      final m = manager();

      final view = await m.request(
        UpdateRequest(source: dir.path),
        ctx(trusted: trusted),
      );

      expect(view.version, '0.0.2');
      expect(view.build, 1);
      expect(view.readyAt, trusted);
      expect(paths.request.existsSync(), isTrue);
      expect(paths.staging.existsSync(), isTrue);
      expect(paths.incoming.existsSync(), isFalse);
      expect(paths.log.readAsStringSync(), contains('vérifiée'));
    });

    test(
      'sets requestedAt and readyAt when locked with trusted time',
      () async {
        final dir = await makeRelease();
        final t = DateTime.utc(2026, 12, 16, 14);
        final m = manager();

        final view = await m.request(
          UpdateRequest(source: dir.path),
          ctx(locked: true, trusted: t),
        );

        expect(view.requestedAt, t);
        expect(view.readyAt, t.add(const Duration(hours: 24)));
      },
    );

    test(
      'leaves requestedAt and readyAt null when locked without trusted time',
      () async {
        final dir = await makeRelease();
        final m = manager();

        final view = await m.request(
          UpdateRequest(source: dir.path),
          ctx(locked: true),
        );

        expect(view.requestedAt, isNull);
        expect(view.readyAt, isNull);
      },
    );

    test('rejects a bad signature and queues nothing', () async {
      final dir = await makeRelease(badSignature: true);
      final m = manager();

      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx()),
        ErrorCodes.updateBadSignature,
      );

      expect(paths.request.existsSync(), isFalse);
      expect(paths.staging.existsSync(), isFalse);
      expect(paths.incoming.existsSync(), isFalse);
    });

    test(
      'rejects a binary tampered after signing and queues nothing',
      () async {
        final dir = await makeRelease(tamperAfterSigning: true);
        final m = manager();

        await expectViolation(
          m.request(UpdateRequest(source: dir.path), ctx()),
          ErrorCodes.updateFileMismatch,
        );

        expect(paths.request.existsSync(), isFalse);
        expect(paths.staging.existsSync(), isFalse);
        expect(paths.incoming.existsSync(), isFalse);
      },
    );

    test('rejects a final manifest on a dev manager', () async {
      final dir = await makeRelease(mode: 'final');
      final m = manager();

      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx()),
        ErrorCodes.updateWrongBuildMode,
      );
    });

    test('rejects a manifest for another platform', () async {
      final dir = await makeRelease(platform: 'windows-x64');
      final m = manager();

      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx()),
        ErrorCodes.updateWrongPlatform,
      );
    });

    test('rejects the same or an older version than current', () async {
      final same = await makeRelease(version: '0.0.1', build: 5);
      final older = await makeRelease(version: '0.0.1', build: 4);
      final m = manager();

      await expectViolation(
        m.request(UpdateRequest(source: same.path), ctx()),
        ErrorCodes.updateNotNewer,
      );
      await expectViolation(
        m.request(UpdateRequest(source: older.path), ctx()),
        ErrorCodes.updateNotNewer,
      );
    });

    test('rejects a release not newer than highest.json', () async {
      paths.highest
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode(ReleaseVersion.parse('0.0.3', 0).toJson()),
        );
      final dir = await makeRelease();
      final m = manager();

      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx()),
        ErrorCodes.updateNotNewer,
      );
    });

    test('rejects a manifest listing an extra file', () async {
      final dir = await makeRelease(extraFiles: const {'other.dll': 'extra'});
      final m = manager();

      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx()),
        ErrorCodes.updateBadManifest,
      );
    });

    test(
      'rejects a missing folder, a relative path or a missing signature file',
      () async {
        final noSig = await makeRelease();
        File('${noSig.path}/$kReleaseSignatureFileName').deleteSync();
        final m = manager();

        await expectViolation(
          m.request(UpdateRequest(source: '${tmp.path}/missing'), ctx()),
          ErrorCodes.updateBadManifest,
        );
        await expectViolation(
          m.request(const UpdateRequest(source: 'relative/release'), ctx()),
          ErrorCodes.updateBadManifest,
        );
        await expectViolation(
          m.request(UpdateRequest(source: noSig.path), ctx()),
          ErrorCodes.updateBadManifest,
        );
      },
    );

    test('rejects any release when publicKeys is empty', () async {
      final dir = await makeRelease();
      final m = manager(publicKeys: const []);

      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx()),
        ErrorCodes.updateBadSignature,
      );
    });

    test('rejects requests when degraded or uninstalling', () async {
      final dir = await makeRelease();
      final m = manager();

      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx(degraded: true)),
        ErrorCodes.updateUnavailable,
      );
      await expectViolation(
        m.request(UpdateRequest(source: dir.path), ctx(uninstalling: true)),
        ErrorCodes.updateUnavailable,
      );
    });

    test(
      'replaces a queued request with a second valid one and restarts delay',
      () async {
        final firstDir = await makeRelease();
        final secondDir = await makeRelease(version: '0.0.3', build: 2);
        final t1 = DateTime.utc(2026, 12, 16, 12);
        final t2 = DateTime.utc(2026, 12, 16, 15);
        final m = manager();

        await m.request(
          UpdateRequest(source: firstDir.path),
          ctx(locked: true, trusted: t1),
        );
        final second = await m.request(
          UpdateRequest(source: secondDir.path),
          ctx(locked: true, trusted: t2),
        );

        expect(second.version, '0.0.3');
        expect(second.build, 2);
        expect(second.requestedAt, t2);
        expect(second.readyAt, t2.add(const Duration(hours: 24)));
        final viewed = m.view(ctx(locked: true, trusted: t2))!;
        expect(viewed.version, '0.0.3');
        expect(viewed.requestedAt, t2);
      },
    );

    test('keeps the first request queued when a second one fails', () async {
      final firstDir = await makeRelease();
      final badDir = await makeRelease(version: '0.0.3', badSignature: true);
      final t1 = DateTime.utc(2026, 12, 16, 12);
      final m = manager();

      await m.request(
        UpdateRequest(source: firstDir.path),
        ctx(locked: true, trusted: t1),
      );
      await expectViolation(
        m.request(
          UpdateRequest(source: badDir.path),
          ctx(locked: true, trusted: t1),
        ),
        ErrorCodes.updateBadSignature,
      );

      final viewed = m.view(ctx(locked: true, trusted: t1));
      expect(viewed, isNotNull);
      expect(viewed!.version, '0.0.2');
      expect(viewed.requestedAt, t1);
      expect(paths.staging.existsSync(), isTrue);
      expect(paths.incoming.existsSync(), isFalse);
    });
  });

  group('cancel()', () {
    test(
      'clears a queued update, logs it and refuses when none queued',
      () async {
        final dir = await makeRelease();
        final m = manager();
        await m.request(UpdateRequest(source: dir.path), ctx());

        await m.cancel();

        expect(paths.request.existsSync(), isFalse);
        expect(paths.staging.existsSync(), isFalse);
        expect(m.view(ctx()), isNull);
        expect(paths.log.readAsStringSync(), contains('annulée'));

        await expectViolation(m.cancel(), ErrorCodes.updateNothingPending);
      },
    );
  });

  group('due()', () {
    test(
      'checks lock state, trusted time and delay before allowing apply',
      () async {
        final dir = await makeRelease();
        final t = DateTime.utc(2026, 12, 16, 12);
        final m = manager();
        await m.request(
          UpdateRequest(source: dir.path),
          ctx(locked: true, trusted: t),
        );

        expect(await m.due(ctx(trusted: t)), isTrue);
        expect(
          await m.due(
            ctx(
              locked: true,
              trusted: t.add(const Duration(hours: 23, minutes: 59)),
            ),
          ),
          isFalse,
        );
        expect(
          await m.due(
            ctx(locked: true, trusted: t.add(const Duration(hours: 24))),
          ),
          isTrue,
        );
        expect(await m.due(ctx(locked: true)), isFalse);
      },
    );

    test(
      'starts the delay on the first trusted time when queued without one',
      () async {
        final dir = await makeRelease();
        final t = DateTime.utc(2026, 12, 16, 14);
        final m = manager();
        await m.request(UpdateRequest(source: dir.path), ctx(locked: true));

        expect(m.view(ctx(locked: true))!.requestedAt, isNull);
        expect(await m.due(ctx(locked: true, trusted: t)), isFalse);
        expect(m.view(ctx(locked: true, trusted: t))!.requestedAt, t);
        expect(
          await m.due(
            ctx(locked: true, trusted: t.add(const Duration(hours: 24))),
          ),
          isTrue,
        );
      },
    );

    test('returns false when degraded or uninstalling', () async {
      final dir = await makeRelease();
      final m = manager();
      await m.request(UpdateRequest(source: dir.path), ctx());

      expect(await m.due(ctx(degraded: true)), isFalse);
      expect(await m.due(ctx(uninstalling: true)), isFalse);
    });
  });

  group('apply()', () {
    test(
      'installs the binary, saves the previous one and writes pending.json',
      () async {
        final dir = await makeRelease();
        final m = manager();
        await m.request(UpdateRequest(source: dir.path), ctx());

        final applied = await m.apply(ctx());

        expect(applied, ReleaseVersion.parse('0.0.2', 1));
        expect(installer.putCalls, ['new-binary']);
        expect(
          File('${paths.previous.path}/verroudns.exe').readAsStringSync(),
          'old-binary',
        );
        expect(paths.pending.existsSync(), isTrue);
        final pending = asJsonMap(
          jsonDecode(paths.pending.readAsStringSync()),
          'pending.json',
        );
        final to = asJsonMap(pending['to'], 'to');
        expect(to['version'], '0.0.2');
        expect(to['build'], 1);
        expect(paths.request.existsSync(), isFalse);
        expect(paths.staging.existsSync(), isFalse);
        expect(m.inProgress, isTrue);
      },
    );

    test('copies data.state to stateBefore when it exists', () async {
      data.state.writeAsStringSync('{}');
      final dir = await makeRelease();
      final m = manager();
      await m.request(UpdateRequest(source: dir.path), ctx());

      await m.apply(ctx());

      expect(paths.stateBefore.existsSync(), isTrue);
      expect(paths.stateBefore.readAsStringSync(), '{}');
    });

    test(
      'rolls back and clears pending and queue on install failure',
      () async {
        final dir = await makeRelease();
        final m = manager();
        await m.request(UpdateRequest(source: dir.path), ctx());
        installer.failNextPut = true;

        await expectLater(m.apply(ctx()), throwsStateError);

        expect(installer.putCalls, isNotEmpty);
        expect(installer.putCalls.last, 'old-binary');
        expect(paths.pending.existsSync(), isFalse);
        expect(paths.request.existsSync(), isFalse);
      },
    );

    test('refuses a new request while pending.json exists', () async {
      final first = await makeRelease();
      final second = await makeRelease(version: '0.0.3');
      final m = manager();
      await m.request(UpdateRequest(source: first.path), ctx());
      await m.apply(ctx());

      await expectViolation(
        m.request(UpdateRequest(source: second.path), ctx()),
        ErrorCodes.updateInProgress,
      );
    });
  });

  group('confirmStartup()', () {
    test(
      'returns null and writes highest.json when nothing is pending',
      () async {
        final m = manager();

        final result = await m.confirmStartup(degraded: false);

        expect(result, isNull);
        expect(readHighest(), ReleaseVersion.parse('0.0.1', 5));
      },
    );

    test(
      'confirms update when pending.to matches current and restarts guardian',
      () async {
        final target = ReleaseVersion.parse('0.0.2', 1);
        writePending(to: target);
        final m = manager(current: target);

        final result = await m.confirmStartup(degraded: false);

        expect(result, contains('validée'));
        expect(paths.pending.existsSync(), isFalse);
        expect(readHighest(), target);
        expect(installer.guardianRestarts, 1);
      },
    );

    test(
      'reports unconfirmed update and leaves highest unchanged on mismatch',
      () async {
        final initialHighest = ReleaseVersion.parse('0.0.1', 5);
        paths.highest
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(jsonEncode(initialHighest.toJson()));
        writePending(to: ReleaseVersion.parse('0.0.2', 1));
        final m = manager();

        final result = await m.confirmStartup(degraded: false);

        expect(result, contains('non validée'));
        expect(paths.pending.existsSync(), isFalse);
        expect(readHighest(), initialHighest);
      },
    );

    test('an installation cut before the installed binary is undone', () async {
      // The spare copy is the new version already, the installed one is not.
      writePending(to: ReleaseVersion.parse('0.0.2', 1));
      File('${paths.previous.path}/verroudns.exe')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('old-binary');
      installer.spareExecutable.writeAsStringSync('new-binary');

      await manager().confirmStartup(degraded: false);

      expect(installer.spareExecutable.readAsStringSync(), 'old-binary');
      expect(paths.pending.existsSync(), isFalse);
    });

    test('a version installed by hand since is not replaced', () async {
      writePending(to: ReleaseVersion.parse('0.0.2', 1));
      File('${paths.previous.path}/verroudns.exe')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('old-binary');
      installer.spareExecutable.writeAsStringSync('by-hand');

      await manager(current: ReleaseVersion.parse('0.0.3', 1))
          .confirmStartup(degraded: false);

      expect(installer.putCalls, isEmpty);
    });

    test('an update taken back during the start is not confirmed', () async {
      final target = ReleaseVersion.parse('0.0.2', 1);
      writePending(to: target);
      final m = manager(current: target);
      paths.pending.deleteSync(); // By the guardian.

      expect(m.rolledBack, isTrue);
      expect(await m.confirmStartup(degraded: false), contains('gardien'));
      expect(paths.highest.existsSync(), isFalse);
    });

    test('keeps pending and does not restart guardian when degraded', () async {
      final target = ReleaseVersion.parse('0.0.2', 1);
      writePending(to: target);
      final m = manager(current: target);

      await m.confirmStartup(degraded: true);

      expect(paths.pending.existsSync(), isTrue);
      expect(installer.guardianRestarts, 0);
    });
  });

  group('UpdateWatch', () {
    test(
      'starts watching on first check and rolls back on second after window',
      () async {
        final watch = UpdateWatch(
          paths: paths,
          installer: installer,
          wallClock: () => wallNow,
          window: Duration.zero,
        );

        await watch.check(ignoreLog);
        expect(installer.putCalls, isEmpty);
        expect(installer.engineRestarts, 0);

        writePending(to: ReleaseVersion.parse('0.0.2', 1));
        File('${paths.previous.path}/verroudns.exe')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('old-binary');
        paths.stateBefore
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('{"old":1}');

        await watch.check(ignoreLog);
        expect(installer.putCalls, isEmpty);
        expect(paths.pending.existsSync(), isTrue);

        await watch.check(ignoreLog);
        expect(installer.putCalls, ['old-binary']);
        expect(data.state.readAsStringSync(), '{"old":1}');
        expect(paths.pending.existsSync(), isFalse);
        expect(installer.engineRestarts, 1);
        expect(paths.log.readAsStringSync(), contains('non validée'));
      },
    );

    test('a rollback keeps the lock set since the update', () async {
      final watch = UpdateWatch(
        paths: paths,
        installer: installer,
        wallClock: () => wallNow,
        window: Duration.zero,
      );
      Block block(DateTime? until) => Block(
        id: 'a',
        name: 'A',
        domains: const ['a.example'],
        enabled: true,
        schedule: const AlwaysSchedule(),
        lock: until == null
            ? null
            : Lock(
                until: until,
                exitPolicy: ExitPolicy.none(),
                timeZone: frozenUtc,
              ),
      );
      writePending(to: ReleaseVersion.parse('0.0.2', 1));
      File('${paths.previous.path}/verroudns.exe')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('old-binary');
      paths.stateBefore.writeAsStringSync(
        EngineState(blocks: [block(null)]).encode(),
      );
      final until = wallNow.add(const Duration(days: 30));
      data.state.writeAsStringSync(
        EngineState(blocks: [block(until)]).encode(),
      );

      await watch.rollBack(ignoreLog);

      final state = EngineState.parse(data.state.readAsStringSync());
      expect(state.blockById('a')!.lock!.until, until);
      expect(paths.stateBefore.existsSync(), isFalse);
    });

    test('does nothing on two checks within a one-hour window', () async {
      writePending(to: ReleaseVersion.parse('0.0.2', 1));
      File('${paths.previous.path}/verroudns.exe')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('old-binary');
      final watch = UpdateWatch(
        paths: paths,
        installer: installer,
        wallClock: () => wallNow,
        window: const Duration(hours: 1),
      );

      await watch.check(ignoreLog);
      await watch.check(ignoreLog);

      expect(installer.putCalls, isEmpty);
      expect(paths.pending.existsSync(), isTrue);
      expect(installer.engineRestarts, 0);
    });

    test(
      'deletes pending without calling putInPlace when previous is missing',
      () async {
        writePending(to: ReleaseVersion.parse('0.0.2', 1));
        final watch = UpdateWatch(
          paths: paths,
          installer: installer,
          wallClock: () => wallNow,
          window: Duration.zero,
        );

        await watch.check(ignoreLog);
        expect(paths.pending.existsSync(), isTrue);

        await watch.check(ignoreLog);
        expect(paths.pending.existsSync(), isFalse);
        expect(installer.putCalls, isEmpty);
        expect(installer.engineRestarts, 0);
      },
    );
  });
  group('Engine', () {
    test('applies no update before its startup is confirmed', () async {
      final h = await EngineHarness.create(updates: manager());
      addTearDown(h.dispose);
      final release = await makeRelease();
      await h.engine.requestUpdate(UpdateRequest(source: release.path));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(installer.putCalls, isEmpty);
      expect(h.engine.restartRequested, isFalse);
      expect(paths.pending.existsSync(), isFalse);

      expect(await h.engine.confirmUpdateStartup(), isNull);
      // The engine stops once the binaries are replaced.
      await h.engine.done.timeout(const Duration(seconds: 20));
      expect(installer.putCalls, ['new-binary']);
      expect(h.engine.restartRequested, isTrue);
      expect(paths.pending.existsSync(), isTrue);
    });

    test('no uninstallation while the binaries are being replaced', () async {
      final h = await EngineHarness.create(
        updates: manager(),
        uninstaller: (_) async {},
      );
      addTearDown(h.dispose);
      await h.engine.confirmUpdateStartup();
      final gate = Completer<void>();
      installer.gate = gate.future;
      final release = await makeRelease();
      await h.engine.requestUpdate(UpdateRequest(source: release.path));
      for (var i = 0; i < 200 && !h.engine.updates!.isApplying; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      await expectViolation(
        h.engine.uninstall(const UninstallRequest()),
        ErrorCodes.updateInProgress,
      );
      gate.complete();
      await h.engine.done.timeout(const Duration(seconds: 20));
      expect(h.engine.restartRequested, isTrue);
    });
  });
}
