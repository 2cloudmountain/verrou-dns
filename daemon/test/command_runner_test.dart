@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/binary_files.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/orphan_restore.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';

void main() {
  group('ProcessCommandRunner', () {
    final runner = ProcessCommandRunner();

    test('returns the output, the errors and the exit code', () async {
      final result = await runner.run('/bin/sh', [
        '-c',
        'echo out; echo err >&2; exit 3',
      ]);
      expect(
        (result.exitCode, result.stdout, result.stderr),
        (3, 'out', 'err'),
      );
    });

    test('writes the standard input', () async {
      final result = await runner.run('/bin/cat', [], stdin: 'a\nb');
      expect(result.stdout, 'a\nb');
    });

    test('a command that does not read its input is no error', () async {
      final result = await runner.run('/bin/sh', [
        '-c',
        'exit 0',
      ], stdin: 'x' * 1000000);
      expect(result.ok, isTrue);
    });

    test('a command that never ends is killed and fails', () async {
      final short = ProcessCommandRunner(
        timeout: const Duration(milliseconds: 200),
      );
      // The grandchild keeps the output open after the kill.
      final result = await short
          .run('/bin/sh', ['-c', 'sleep 5; echo done'])
          .timeout(const Duration(seconds: 3));
      expect(result.exitCode, ProcessCommandRunner.timedOut);
      expect(result.stderr, contains('interrompue'));
    });
  });

  group('binaries', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('verroudns_bin_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('a failed replacement leaves the binary in place', () async {
      final target = File('${dir.path}/exe')..writeAsStringSync('old');
      final source = File('${dir.path}/spare')..writeAsStringSync('new');
      await expectLater(
        replaceBinary(
          source,
          target,
          keepAside: true,
          finish: (_) async => throw StateError('disk full'),
        ),
        throwsStateError,
      );
      expect(target.readAsStringSync(), 'old');

      await replaceBinary(source, target, keepAside: true);
      expect(target.readAsStringSync(), 'new');
    });

    test('only the binaries put aside are deleted', () {
      for (final name in ['exe', 'exe.old-1', 'exe.replaced-2', 'exe.txt']) {
        File('${dir.path}/$name').writeAsStringSync('');
      }
      deleteAsideBinaries(File('${dir.path}/exe'));
      final left = [for (final f in dir.listSync()) f.uri.pathSegments.last];
      expect(left..sort(), ['exe', 'exe.txt']);
      deleteAsideBinaries(File('${dir.path}/missing/exe'));
    });
  });

  group('restoreWithoutEngine', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('verroudns_orphan_'));
    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('restores the system before the data folder goes', () async {
      final system = _Restorable();
      final ok = await restoreWithoutEngine(
        system: system,
        dataDir: dir,
        log: (_) {},
      );
      expect((ok, system.restored), (true, 1));
    });

    test('says when something is left, so the backups are kept', () async {
      final log = <String>[];
      final ok = await restoreWithoutEngine(
        system: _Restorable(error: SystemAdapterException(['pf : refusé'])),
        dataDir: dir,
        log: log.add,
      );
      expect(ok, isFalse);
      expect(log.single, contains('pf : refusé'));
    });

    test('touches nothing when VerrouDNS is not installed', () async {
      dir.deleteSync();
      final system = _Restorable();
      final ok = await restoreWithoutEngine(
        system: system,
        dataDir: dir,
        log: (_) {},
      );
      expect((ok, system.restored), (true, 0));
    });
  });
}

final class _Restorable implements SystemAdapter {
  _Restorable({this.error});

  final Exception? error;
  int restored = 0;

  @override
  Future<void> restore() async {
    restored++;
    if (error case final error?) throw error;
  }

  @override
  Future<List<String>> enforce() async => const [];

  @override
  String get label => 'test';

  @override
  String? get warning => null;

  @override
  Set<String> protectedDomains = const {};
}
