import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_state_copy.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_state_copy.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

/// The spare copy of the state (decision 024, D7 and D8).
void main() {
  late Directory root;
  late DataPaths paths;
  late StateCopy copy;
  late StateStore store;
  var protections = 0;

  setUp(() {
    root = Directory.systemTemp.createTempSync('verroudns_copy_');
    paths = DataPaths(Directory('${root.path}/data'));
    protections = 0;
    copy = StateCopy(
      Directory('${root.path}/copy'),
      protect: (_) async => protections++,
    );
    store = StateStore(paths, copy: copy);
  });
  tearDown(() => root.deleteSync(recursive: true));

  Lock lockUntil(DateTime end) => Lock(
    until: end,
    exitPolicy: ExitPolicy(randomTextLength: 200),
    timeZone: frozenUtc,
  );
  Block block({Lock? lock}) => Block(
    id: 'yt',
    name: 'YouTube',
    domains: const ['youtube.com'],
    enabled: true,
    schedule: const AlwaysSchedule(),
    lock: lock,
  );
  EngineState state({
    Lock? lock,
    DateTime? trusted,
    String vpnId = kDefaultVpnId,
    VpnChange? vpnChange,
  }) => EngineState(
    blocks: [block(lock: lock)],
    lastKnownTrustedTime: trusted,
    vpnId: vpnId,
    vpnChange: vpnChange,
  );
  LoadedState load() => store.loadWithSource(allowFirstStart: false);

  test('every write also goes to the copy, in a protected folder', () async {
    await store.save(state());
    await store.save(state(lock: lockUntil(monday(18))));

    expect(copy.file.readAsStringSync(), paths.state.readAsStringSync());
    expect(protections, 1);
    expect(store.copyError, isNull);
  });

  test('data folder lost: the state comes from the copy, locks and waiting '
      'VPN change included', () async {
    final saved = state(
      lock: lockUntil(monday(18)),
      vpnId: 'nordvpn',
      vpnChange: VpnChange(vpnId: 'mullvad', requestedAt: monday(9)),
    );
    await store.save(saved);
    paths.directory.deleteSync(recursive: true);

    final loaded = load();

    expect(loaded.source!.path, copy.file.path);
    expect(loaded.state.encode(), saved.encode());
    expect(loaded.restoredLocks, isEmpty);
  });

  test('copy lost: state.json is enough, and the copy is written '
      'again', () async {
    await store.save(state(lock: lockUntil(monday(18))));
    copy.directory.deleteSync(recursive: true);

    final loaded = load();
    expect(loaded.source!.path, paths.state.path);

    await store.syncCopy(loaded.state);
    expect(copy.file.readAsStringSync(), paths.state.readAsStringSync());
    expect(protections, 2, reason: 'the new folder is protected too');
  });

  test('both lost: unreadable, never an empty state', () async {
    await store.save(state(lock: lockUntil(monday(18))));
    paths.directory.deleteSync(recursive: true);
    copy.directory.deleteSync(recursive: true);

    expect(load, throwsA(isA<StateUnreadableException>()));
  });

  test('a readable state.json wins over the copy', () async {
    await store.save(state(lock: lockUntil(monday(18))));
    paths.state.writeAsStringSync(state().encode());

    expect(load().state.blockById('yt')!.lock, isNull);
  });

  test('a lock found only in a backup is merged into the copy, with the VPN '
      'of that backup', () async {
    await store.save(state(lock: lockUntil(monday(18))));
    await store.save(
      state(
        vpnId: 'nordvpn',
        vpnChange: VpnChange(vpnId: 'mullvad', requestedAt: monday(9)),
      ),
    );
    paths.state.writeAsStringSync('{ broken');

    final loaded = load();

    expect(loaded.source!.path, copy.file.path);
    expect(loaded.restoredLocks, ['yt']);
    expect(loaded.state.blockById('yt')!.lock!.until, monday(18));
    expect(loaded.state.vpnId, kDefaultVpnId);
    expect(loaded.state.vpnChange, isNull);
  });

  test('a copy older than the last backup comes after it, without shortening '
      'a lock', () async {
    await store.save(state(trusted: monday(8), lock: lockUntil(monday(20))));
    final old = copy.file.readAsStringSync();
    await store.save(state(trusted: monday(9), lock: lockUntil(monday(18))));
    await store.save(state(trusted: monday(10), lock: lockUntil(monday(18))));
    copy.file.writeAsStringSync(old);
    for (final file in paths.stateBackups.skip(1)) {
      if (file.existsSync()) file.deleteSync();
    }
    paths.state.deleteSync();

    final loaded = load();

    expect(loaded.source!.path, paths.stateBackups.first.path);
    expect(loaded.state.blockById('yt')!.lock!.until, monday(20));
  });

  test('a folder that cannot be protected gets no copy: the write succeeds '
      'and the error is reported until fixed', () async {
    var refused = true;
    store = StateStore(
      paths,
      copy: copy = StateCopy(
        copy.directory,
        protect: (_) async {
          if (refused) throw const FileSystemException('refusé');
        },
      ),
    );

    await store.save(state());
    expect(paths.state.existsSync(), isTrue);
    expect(copy.file.existsSync(), isFalse);
    expect(store.copyError, contains('refusé'));

    refused = false;
    await store.syncCopy(state());
    expect(copy.file.existsSync(), isTrue);
    expect(store.copyError, isNull);
  });

  test('a planted link is replaced, never followed', () async {
    final elsewhere = Directory('${root.path}/elsewhere')..createSync();
    Link(copy.directory.path).createSync(elsewhere.path);

    await store.save(state());

    expect(elsewhere.listSync(), isEmpty);
    expect(
      FileSystemEntity.typeSync(copy.directory.path, followLinks: false),
      FileSystemEntityType.directory,
    );
  });

  test('files planted in the folder are removed before it is used', () async {
    final target = File('${root.path}/target')..writeAsStringSync('intact');
    copy.directory.createSync();
    Link('${copy.file.path}.tmp').createSync(target.path);
    File('${copy.directory.path}/other').writeAsStringSync('x');

    await store.save(state());

    expect(target.readAsStringSync(), 'intact');
    expect(copy.directory.listSync().single.path, copy.file.path);
  });

  test('a planted folder that refuses to be listed is moved away', () async {
    final planted = _RefusingDirectory(Directory('${root.path}/copy'))
      ..createSync();
    copy = StateCopy(planted, protect: (_) async => protections++);

    await copy.write('state');

    expect(copy.file.readAsStringSync(), 'state');
    expect(protections, 1);
    final aside = root.listSync().map((e) => e.uri.pathSegments);
    expect(
      aside.where((s) => s.any((name) => name.startsWith('copy.ecarte-'))),
      hasLength(1),
    );
  });

  test('an unreadable copy is kept aside next to state.json', () async {
    await store.save(state());
    paths.state.writeAsStringSync('{ state');
    copy.file.writeAsStringSync('{ copy');
    for (final file in paths.stateBackups) {
      if (file.existsSync()) file.deleteSync();
    }

    try {
      load();
      fail('must throw');
    } on StateUnreadableException catch (e) {
      recordDegradedEntry(paths, e, monday(10));
    }

    final kept = paths.corrupt.listSync().single.path;
    expect(File('$kept/state.json').readAsStringSync(), '{ state');
    expect(File('$kept/state-copy.json').readAsStringSync(), '{ copy');
  });

  group('engine', () {
    late EngineHarness h;
    tearDown(() => h.dispose());

    test('writes the copy at start, and again when it disappears', () async {
      h = await EngineHarness.create(state: state());
      await h.engine.start();
      expect(h.stateCopy.file.existsSync(), isTrue);

      h.stateCopy.directory.deleteSync(recursive: true);
      await h.engine.healthTick();
      expect(h.stateCopy.file.existsSync(), isTrue);

      h.stateCopy.file.writeAsStringSync('{ broken');
      await h.engine.healthTick();
      expect(EngineState.parse(h.stateCopy.file.readAsStringSync()).blocks, [
        block(),
      ]);
    });

    test('a failing copy is logged once and shown in the status', () async {
      h = await EngineHarness.create(state: state())
        ..copyFails = true;
      for (var i = 0; i < 2; i++) {
        await h.engine.healthTick();
      }

      expect(h.engine.status().systemError, contains('Copie de secours'));
      expect(h.logs.where((l) => l.contains('Copie de secours')), hasLength(1));
    });

    test(
      'the uninstallation stops the copy, a failed one resumes it',
      () async {
        var fail = true;
        final during = <bool>[];
        h = await EngineHarness.create(
          state: state(),
          uninstaller: (_) async {
            h.stateCopy.directory.deleteSync(recursive: true);
            await h.store.syncCopy(h.engine.state);
            during.add(h.stateCopy.file.existsSync());
            if (fail) throw StateError('échec');
          },
        );
        await h.engine.healthTick();

        await h.engine.uninstall(const UninstallRequest());
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(during, [false]);
        await h.engine.healthTick();
        expect(h.stateCopy.file.existsSync(), isTrue);

        fail = false;
        await h.engine.uninstall(const UninstallRequest());
        await h.engine.done;
        expect(during, [false, false]);
        expect(h.stateCopy.file.existsSync(), isFalse);
      },
    );
  });

  test('macOS: /var/db, root alone', () async {
    final commands = _Commands();
    final layout = MacLayout(root: root.path, dev: true);
    await macStateCopy(layout, commands).write('{}');

    final dir = '${root.path}/private/var/db/VerrouDNS-dev';
    expect(File('$dir/state-copy.json').readAsStringSync(), '{}');
    expect(commands.calls, ['chown root:wheel $dir', 'chmod 700 $dir']);
  });

  test('Windows: SYSTEM alone, whatever rights the folder had', () async {
    final commands = _Commands();
    final layout = WindowsLayout(
      programFiles: r'C:\Program Files',
      programData: root.path,
    );
    final windows = windowsStateCopy(layout, commands);
    expect(windows.directory.path, '${root.path}\\VerrouDNS-secours');
    await windows.write('{}');

    expect(commands.calls, [
      contains('/setowner *S-1-5-18'),
      contains('/reset'),
      contains('/inheritance:r /grant:r *S-1-5-18:(OI)(CI)F'),
    ]);

    commands.ok = false;
    await expectLater(
      windowsStateCopy(layout, commands).write('{"new": 1}'),
      throwsA(isA<FileSystemException>()),
    );
  });
}

final class _Commands implements CommandRunner {
  final calls = <String>[];
  bool ok = true;

  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  }) async {
    calls.add([executable.split('/').last, ...arguments].join(' '));
    return CommandResult(ok ? 0 : 5, '', '');
  }
}

/// A folder whose listing is refused until it is moved away, as with the
/// access rules another account can set on Windows.
final class _RefusingDirectory implements Directory {
  _RefusingDirectory(this._real);

  final Directory _real;
  bool _refuses = true;

  @override
  String get path => _real.path;

  @override
  void createSync({bool recursive = false}) =>
      _real.createSync(recursive: recursive);

  @override
  Future<Directory> create({bool recursive = false}) =>
      _real.create(recursive: recursive);

  @override
  bool existsSync() => _real.existsSync();

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => _refuses
      ? Stream.error(FileSystemException('refusé', path))
      : _real.list(recursive: recursive, followLinks: followLinks);

  @override
  Future<Directory> rename(String newPath) {
    _refuses = false;
    return _real.rename(newPath);
  }

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}
