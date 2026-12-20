@TestOn('windows')
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/windows/windows_cli.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('verrou_cleanup_'));
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('a folder whose file is still open is deleted once it is released '
      '(CI on 2026-12-17: Access is denied right after uninstall)', () async {
    // On Windows an open file cannot be deleted, like the binary of an
    // engine that is still exiting.
    final open = File('${dir.path}\\verroudns.exe')
        .openSync(mode: FileMode.write);
    Future<void>.delayed(const Duration(seconds: 1), open.closeSync);

    await deleteDirectoryRetrying(dir, max: const Duration(seconds: 10));

    expect(dir.existsSync(), isFalse);
  });

  test('gives up with the error after the delay', () async {
    final open = File('${dir.path}\\verroudns.exe')
        .openSync(mode: FileMode.write);
    addTearDown(open.closeSync);

    await expectLater(
      deleteDirectoryRetrying(dir, max: const Duration(milliseconds: 600)),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('an absent folder is not an error', () async {
    dir.deleteSync(recursive: true);
    await deleteDirectoryRetrying(dir);
  });
}
