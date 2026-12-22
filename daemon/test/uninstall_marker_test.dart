import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';
import 'package:verroudns_daemon/src/system/uninstall_marker.dart';

void main() {
  late DataPaths paths;
  final written = DateTime.utc(2026, 12, 21, 9, 20);

  setUp(() {
    paths = DataPaths(Directory.systemTemp.createTempSync('verroudns_mark_'));
  });
  tearDown(() => paths.directory.deleteSync(recursive: true));

  void mark() => paths.uninstalling
    ..writeAsStringSync('')
    ..setLastModifiedSync(written);

  test('no file: no uninstallation', () {
    expect(uninstallInProgress(paths, now: written), isFalse);
  });

  test('a recent file suspends the guardian and is kept', () {
    mark();
    final now = written.add(const Duration(minutes: 14));
    expect(uninstallInProgress(paths, now: now), isTrue);
    expect(paths.uninstalling.existsSync(), isTrue);
  });

  test('an old file is a leftover: deleted, and said once', () {
    mark();
    final logs = <String>[];
    final now = written.add(const Duration(hours: 24));
    expect(uninstallInProgress(paths, now: now, log: logs.add), isFalse);
    expect(uninstallInProgress(paths, now: now, log: logs.add), isFalse);
    expect(paths.uninstalling.existsSync(), isFalse);
    expect(logs, hasLength(1));
  });

  test('a file dated in the future does not suspend for good', () {
    mark();
    final now = written.subtract(const Duration(days: 1));
    expect(uninstallInProgress(paths, now: now), isFalse);
  });
}
