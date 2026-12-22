import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

/// Storage added in M5 (decision 009 §7): rotation of the state backups,
/// `profile.json`, the degraded mode files, DPAPI secret store.
void main() {
  late Directory dir;
  late DataPaths paths;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('verroudns_storage_m5_');
    paths = DataPaths(dir);
  });

  tearDown(() => dir.delete(recursive: true));

  EngineState stateWith(String id) => EngineState(
    blocks: [
      Block(
        id: id,
        name: id,
        domains: const ['example.com'],
        schedule: const AlwaysSchedule(),
        enabled: true,
      ),
    ],
  );

  String idIn(File file) =>
      EngineState.parse(file.readAsStringSync()).blocks.single.id;

  group('state backups', () {
    test('rotate over three files, most recent first', () async {
      final store = StateStore(paths);

      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        await store.save(stateWith(id));
      }

      expect(idIn(paths.state), 'e');
      expect([for (final f in paths.stateBackups) idIn(f)], ['d', 'c', 'b']);
    });

    test('the most recent readable file wins', () async {
      final store = StateStore(paths);
      for (final id in ['a', 'b', 'c', 'd']) {
        await store.save(stateWith(id));
      }
      paths.state.writeAsStringSync('{ broken');
      paths.stateBackups.first.writeAsStringSync('');

      final loaded = store.loadWithSource();

      expect(loaded.state.blocks.single.id, 'b');
      expect(loaded.source!.path, paths.stateBackups[1].path);
    });

    test('the M4 backup is still read as a last resort', () {
      paths.state.writeAsStringSync('{ broken');
      paths.legacyStateBackup.writeAsStringSync(stateWith('old').encode());

      expect(StateStore(paths).load().blocks.single.id, 'old');
    });

    test('no file at all is a first start by default (dry run)', () {
      final loaded = StateStore(paths).loadWithSource();

      expect(loaded.state.blocks, isEmpty);
      expect(loaded.source, isNull);
    });

    test('no file at all is unreadable for an installed engine '
        '(decision 015, F3)', () {
      expect(
        () => StateStore(paths).loadWithSource(allowFirstStart: false),
        throwsA(
          isA<StateUnreadableException>()
              .having((e) => e.attempts, 'attempts', hasLength(5))
              .having((e) => e.existingFiles, 'existingFiles', isEmpty),
        ),
      );
    });

    test('an installed engine still reads a remaining backup', () async {
      await StateStore(paths).save(stateWith('a'));
      await StateStore(paths).save(stateWith('b'));
      paths.state.deleteSync();

      final loaded = StateStore(paths).loadWithSource(allowFirstStart: false);

      expect(loaded.state.blocks.single.id, 'a');
    });

    test('none readable: the error lists every attempt and the files '
        'that exist', () {
      paths.state.writeAsStringSync('{ broken');
      paths.stateBackups[1].writeAsStringSync('nope');

      final error = unreadable(StateStore(paths));

      expect(error.attempts, hasLength(5));
      expect(
        [for (final f in error.existingFiles) f.path],
        [paths.state.path, paths.stateBackups[1].path],
      );
    });
  });

  group('fallback never shortens a lock (decision 015, §5.2)', () {
    Lock lockUntil(DateTime until, {ExitState exitState = const ExitIdle()}) =>
        Lock(
          until: until,
          exitPolicy: ExitPolicy(randomTextLength: 200),
          timeZone: frozenUtc,
          exitState: exitState,
        );

    Block block(
      String id, {
      Lock? lock,
      List<String> domains = const ['example.com'],
    }) => Block(
      id: id,
      name: id,
      domains: domains,
      schedule: const AlwaysSchedule(),
      enabled: true,
      lock: lock,
    );

    void write(File file, List<Block> blocks, {DateTime? trusted}) =>
        file.writeAsStringSync(
          EngineState(blocks: blocks, lastKnownTrustedTime: trusted).encode(),
        );

    test('the latest lock end among the readable backups is kept', () {
      paths.state.writeAsStringSync('{ broken');
      write(paths.stateBackups[0], [
        block('a', lock: lockUntil(monday(12)), domains: ['a.com', 'b.com']),
      ]);
      write(paths.stateBackups[1], [
        block('a', lock: lockUntil(monday(18)), domains: ['a.com']),
      ]);
      write(paths.stateBackups[2], [block('a', lock: lockUntil(monday(15)))]);

      final loaded = StateStore(paths).loadWithSource();

      expect(loaded.source!.path, paths.stateBackups[0].path);
      final a = loaded.state.blockById('a')!;
      expect(a.lock!.until, monday(18));
      // The newer content hardens the locked one: it is kept.
      expect(a.domains, {'a.com', 'b.com'});
      expect(loaded.restoredLocks, ['a']);
    });

    test('a lock missing from the chosen backup is put back', () {
      // The early exit or a rolled-back file removed the lock: it returns.
      // state.json was deleted (not written here).
      write(paths.stateBackups[0], [block('a')]);
      write(paths.stateBackups[1], [block('a', lock: lockUntil(monday(18)))]);

      final loaded = StateStore(paths).loadWithSource(allowFirstStart: false);

      expect(loaded.state.blockById('a')!.lock!.until, monday(18));
    });

    test('a restored lock brings back its VPN, without a waiting change', () {
      void save(File file, String vpn, {Lock? lock, VpnChange? change}) =>
          file.writeAsStringSync(
            EngineState(
              blocks: [block('a', lock: lock)],
              vpnId: vpn,
              vpnChange: change,
            ).encode(),
          );
      EngineState load() => StateStore(paths).loadWithSource().state;
      final backups = paths.stateBackups;
      final waiting = VpnChange(vpnId: 'mullvad', requestedAt: monday(1));

      // Early exit, then a VPN chosen freely: both are undone.
      save(backups[0], 'nordvpn', change: waiting);
      save(backups[1], kNoVpnId, lock: lockUntil(monday(18)));
      expect(load().vpnId, kNoVpnId);
      expect(load().vpnChange, isNull);

      // Two files each restore a longer lock and disagree: none is allowed.
      save(backups[1], 'nordvpn', lock: lockUntil(monday(18)));
      save(backups[2], 'mullvad', lock: lockUntil(monday(20)));
      expect(load().vpnId, kNoVpnId);

      // No lock restored: the most recent file is right.
      save(backups[0], 'nordvpn', lock: lockUntil(monday(20)), change: waiting);
      expect(load().vpnId, 'nordvpn');
      expect(load().vpnChange, waiting);
    });

    test('a locked block missing from the chosen backup is added', () {
      paths.state.writeAsStringSync('{ broken');
      write(paths.stateBackups[0], [block('a')]);
      write(paths.legacyStateBackup, [
        block('gone', lock: lockUntil(monday(18))),
      ]);

      final loaded = StateStore(paths).loadWithSource();

      expect([for (final b in loaded.state.blocks) b.id], ['a', 'gone']);
      expect(loaded.state.blockById('gone')!.isLocked, isTrue);
      expect(loaded.restoredLocks, ['gone']);
    });

    test('a weakened block gets back the content it was locked with', () {
      paths.state.writeAsStringSync('{ broken');
      write(paths.stateBackups[0], [
        block('a', domains: ['b.com']),
      ]);
      write(paths.stateBackups[1], [
        block('a', lock: lockUntil(monday(18)), domains: ['a.com', 'b.com']),
      ]);

      final a = StateStore(paths).load().blockById('a')!;

      expect(a.domains, {'a.com', 'b.com'});
      expect(a.lock!.until, monday(18));
    });

    test('a running exit countdown does not beat an older idle lock', () {
      paths.state.writeAsStringSync('{ broken');
      write(paths.stateBackups[0], [
        block(
          'a',
          lock: lockUntil(monday(18), exitState: CountdownRunning(monday(11))),
        ),
      ]);
      write(paths.stateBackups[1], [block('a', lock: lockUntil(monday(18)))]);

      final lock = StateStore(paths).load().blockById('a')!.lock!;

      expect(lock.exitState, const ExitIdle());
    });

    test('the chosen lock stays when no backup holds a later end', () {
      paths.state.writeAsStringSync('{ broken');
      final chosen = [block('a', lock: lockUntil(monday(18)))];
      write(paths.stateBackups[0], chosen);
      write(paths.stateBackups[1], [block('a', lock: lockUntil(monday(12)))]);
      write(paths.stateBackups[2], [block('b')]);

      final loaded = StateStore(paths).loadWithSource();

      expect(loaded.state.blocks, chosen);
      expect(loaded.restoredLocks, isEmpty);
    });

    test('locks over at the last known trusted time are not put back', () {
      paths.state.writeAsStringSync('{ broken');
      write(paths.stateBackups[0], [block('a')], trusted: monday(12));
      write(paths.stateBackups[1], [
        block('a', lock: lockUntil(monday(11))),
        block(
          'b',
          lock: lockUntil(monday(15), exitState: CountdownRunning(monday(10))),
        ),
      ]);

      final loaded = StateStore(paths).loadWithSource();

      expect(loaded.state.blocks, [block('a')]);
      expect(loaded.restoredLocks, isEmpty);
    });

    test('a readable state.json is used as is: an early exit stays done', () {
      write(paths.state, [block('a')]);
      write(paths.stateBackups[0], [block('a', lock: lockUntil(monday(18)))]);

      final loaded = StateStore(paths).loadWithSource();

      expect(loaded.state.blockById('a')!.isLocked, isFalse);
      expect(loaded.restoredLocks, isEmpty);
    });
  });

  group('degraded mode files', () {
    test('recordDegradedEntry copies the files and appends a log line', () {
      paths.state.writeAsStringSync('{ broken');
      final error = unreadable(StateStore(paths));

      final where = recordDegradedEntry(
        paths,
        error,
        DateTime.utc(2026, 12, 3),
      );

      final copy = File('$where${Platform.pathSeparator}state.json');
      expect(copy.readAsStringSync(), '{ broken');
      final log = paths.degradedLog.readAsStringSync();
      expect(log, startsWith('2026-12-03T00:00:00.000Z | mode dégradé'));
      expect(log, contains('state.json → '));
      expect(paths.state.readAsStringSync(), '{ broken', reason: 'kept');

      recordDegradedEntry(paths, error, DateTime.utc(2026, 12, 4));
      expect(paths.degradedLog.readAsLinesSync(), hasLength(2));
    });

    test('ProfileStore round-trips and ignores an unreadable file', () async {
      final store = ProfileStore(paths.profile);

      expect(store.read(), isNull);
      await store.write('abc123');
      expect(store.read(), 'abc123');

      paths.profile.writeAsStringSync('garbage');
      expect(store.read(), isNull);
      // Valid JSON, invalid id: the DoH address could not be built.
      paths.profile.writeAsStringSync('{"profileId": "abc/x"}');
      expect(store.read(), isNull);
    });

    test('DegradedSinceStore keeps the earliest date', () async {
      final store = DegradedSinceStore(paths.degradedSince);

      expect(await store.record(DateTime.utc(2026, 12, 3, 10)), isNotNull);
      expect(
        await store.record(DateTime.utc(2026, 12, 3, 12)),
        DateTime.utc(2026, 12, 3, 10),
      );
      expect(
        await store.record(DateTime.utc(2026, 12, 3, 8)),
        DateTime.utc(2026, 12, 3, 8),
      );
      await store.clear();
      expect(store.read(), isNull);
    });
  });

  group('DpapiSecretStore', () {
    test('stores only the encrypted key', () async {
      final store = DpapiSecretStore(paths.apiKeyDpapi, _XorCipher());

      expect(await store.readApiKey(), isNull);
      await store.writeApiKey('  secret-key \n');

      expect(await store.readApiKey(), 'secret-key');
      expect(
        String.fromCharCodes(paths.apiKeyDpapi.readAsBytesSync()),
        isNot(contains('secret-key')),
      );
      expect(store.toString(), isNot(contains('secret')));
    });
  });
}

/// A reversible stand-in for DPAPI (the real one is tested on Windows).
final class _XorCipher implements SecretCipher {
  @override
  Uint8List protect(Uint8List data) =>
      Uint8List.fromList([for (final b in data) b ^ 0x5a]);

  @override
  Uint8List unprotect(Uint8List blob) => protect(blob);
}

StateUnreadableException unreadable(StateStore store) {
  try {
    store.load();
  } on StateUnreadableException catch (e) {
    return e;
  }
  fail('StateUnreadableException expected');
}
