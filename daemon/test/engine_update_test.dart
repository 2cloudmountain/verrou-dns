import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/bypass_fakes.dart';
import 'support/engine_fakes.dart';

/// Migration from the version with NextDNS: the update is confirmed only
/// when the engine filters (decision 024, D9), and the key is erased only
/// after that (D10).
void main() {
  final current = ReleaseVersion.parse('0.0.2', 1);

  late EngineHarness h;
  late Directory updateDir;
  late UpdatePaths paths;
  late FakeBypassListSource source;
  late _FakeStopwatch sinceStart;
  late DateTime wallNow;

  final legacyNames = ['api_key', 'profile.json', 'bootstrap.json'];
  File legacy(String name) => File('${h.dir.path}/$name');

  Future<void> create({
    bool pending = true,
    bool degraded = false,
    Exception? listError,
  }) async {
    updateDir = await Directory.systemTemp.createTemp('verroudns_confirm_');
    paths = UpdatePaths(DataPaths(updateDir));
    paths.root.createSync(recursive: true);
    wallNow = monday(10);
    if (pending) {
      paths.pending.writeAsStringSync(
        jsonEncode({
          'from': ReleaseVersion.parse('0.0.1', 3).toJson(),
          'to': current.toJson(),
          'appliedAt': wallNow.toIso8601String(),
        }),
      );
    }
    sinceStart = _FakeStopwatch();
    source = FakeBypassListSource()
      ..text = bypassListText(10000)
      ..error = listError;
    final state = jsonDecode(EngineState.initial().encode()) as JsonMap;
    h = await EngineHarness.create(
      state: EngineState.fromJson({...state, 'nextDnsProfileId': 'abc123'}),
      degraded: degraded,
      bypassSource: source,
      timings: const EngineTimings(
        dnsProbeInterval: Duration(seconds: 10),
        updateCheckInterval: Duration(milliseconds: 5),
      ),
      updates: UpdateManager(
        paths: paths,
        installer: _NoInstaller(),
        platform: 'test-x64',
        current: current,
        wallClock: () => wallNow,
        sinceStart: sinceStart,
      ),
    );
    for (final name in legacyNames) {
      legacy(name).writeAsStringSync('secret');
    }
  }

  tearDown(() async {
    await h.dispose();
    await updateDir.delete(recursive: true);
  });

  void expectKept() {
    expect(paths.pending.existsSync(), isTrue);
    for (final name in legacyNames) {
      expect(legacy(name).existsSync(), isTrue, reason: name);
    }
    expect(h.engine.state.nextDnsProfileId, 'abc123');
  }

  void expectErased() {
    expect(paths.pending.existsSync(), isFalse);
    for (final name in legacyNames) {
      expect(legacy(name).existsSync(), isFalse, reason: name);
    }
    expect(h.engine.state.nextDnsProfileId, isNull);
    expect(StateStore(h.paths).load().nextDnsProfileId, isNull);
  }

  Future<void> waitForLoop() =>
      Future<void>.delayed(const Duration(milliseconds: 60));

  /// Waits for the background confirmation.
  Future<void> waitConfirmed() async {
    final watch = Stopwatch()..start();
    while (h.engine.state.nextDnsProfileId != null &&
        watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('confirms at once when the filter, the list and a server are there, '
      'then erases the key', () async {
    await create();
    await h.engine.healthTick();
    await h.engine.bypassList!.idle;

    final line = await h.engine.confirmUpdateStartup();

    expect(line, contains('validée'));
    expectErased();
    expect(h.logs, contains(contains('api_key')));
    expect(h.logs.join(), isNot(contains('secret')));
  });

  test('waits for the list, and keeps the key meanwhile', () async {
    await create(listError: BypassListDownloadException('hors ligne'));
    await h.engine.healthTick();
    await h.engine.bypassList!.idle;

    final line = await h.engine.confirmUpdateStartup();
    expect(line, contains('liste anti-contournement absente'));
    await waitForLoop();
    expectKept();

    source.error = null;
    h.advance(BypassListManager.retryWithoutList);
    await h.engine.healthTick();
    await waitConfirmed();
    expectErased();
  });

  test('is not confirmed while no DNS server answers', () async {
    await create();
    await h.engine.healthTick();
    await h.engine.bypassList!.idle;
    h.dns.serversAnswer = false;

    expect(
      await h.engine.confirmUpdateStartup(),
      contains('aucun serveur DNS'),
    );
    await waitForLoop();
    expectKept();

    h.dns.serversAnswer = true;
    await waitConfirmed();
    expectErased();
  });

  test('is not confirmed when the filter lets a blocked domain through, or '
      'without the DNS port', () async {
    await create();
    await h.engine.healthTick();
    await h.engine.bypassList!.idle;
    await h.engine.createBlock(
      CreateBlockRequest(id: 'b', name: 'B', domains: const ['b.example']),
    );
    h.dns.leaks.add('b.example');
    h.engine.reportListenerError('dns', 'port 53 pris');

    final line = await h.engine.confirmUpdateStartup();

    expect(line, contains('un domaine filtré passe (blocs)'));
    expect(line, isNot(contains('b.example')), reason: 'readable by all');
    expect(line, contains('port 53 pris'));
    await waitForLoop();
    expectKept();
  });

  test('never confirms once the guardian may be rolling back', () async {
    for (final late in [
      () => sinceStart.elapsed = const Duration(seconds: 90),
      () => wallNow = wallNow.add(const Duration(seconds: 105)),
    ]) {
      await create();
      await h.engine.healthTick();
      await h.engine.bypassList!.idle;
      late();

      await h.engine.confirmUpdateStartup();
      await waitForLoop();

      expectKept();
      expect(h.logs, contains(contains('non validée à temps')));
      if (wallNow == monday(10)) {
        await h.dispose();
        await updateDir.delete(recursive: true);
      }
    }
  });

  test('without a pending update, what is left of NextDNS is erased', () async {
    await create(pending: false);

    await h.engine.confirmUpdateStartup();

    expectErased();
  });

  test('a degraded engine confirms nothing and keeps the key', () async {
    await create(degraded: true);

    await h.engine.confirmUpdateStartup();
    await waitForLoop();

    expectKept();
  });

  test('an unreadable pending.json is dropped before the key is erased, or '
      'the guardian would bring the previous version back', () async {
    await create();
    paths.pending.writeAsStringSync('garbage');

    await h.engine.confirmUpdateStartup();

    expectErased();
  });
}

final class _FakeStopwatch extends Stopwatch {
  @override
  Duration elapsed = Duration.zero;
}

final class _NoInstaller implements ReleaseInstaller {
  @override
  String get executableName => 'verroudns';

  @override
  File get spareExecutable => throw UnimplementedError();

  @override
  Future<void> putInPlace(File source, void Function(String) log) =>
      throw UnimplementedError();

  @override
  Future<void> restartGuardian(void Function(String) log) async {}

  @override
  Future<void> restartEngine(void Function(String) log) async {}
}
