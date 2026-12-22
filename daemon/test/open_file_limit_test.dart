@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/open_file_limit.dart';

/// Only the limit of the test process (and of its children) changes.
void main() {
  test('raises the soft limit of a process started with 256, as launchd '
      'does, and never lowers it', () async {
    final dir = Directory.systemTemp.createTempSync('verroudns_limit_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final script = File('${dir.path}/limit.dart')
      ..writeAsStringSync('''
import 'dart:io';
import '${File('lib/src/system/open_file_limit.dart').absolute.uri}';
void main() {
  final first = raiseOpenFileLimit();
  final second = raiseOpenFileLimit(100);
  final open = [for (var i = 0; i < 600; i++) File('/dev/null').openSync()];
  print('\$first \$second \${open.length}');
}
''');
    final result = await Process.run('/bin/sh', [
      '-c',
      r'ulimit -Sn 256 && exec "$0" "$1"',
      Platform.resolvedExecutable,
      script.path,
    ]);
    expect(result.stderr, isEmpty);
    expect(
      (result.stdout as String).trim(),
      '$kOpenFileLimit $kOpenFileLimit 600',
    );
  });
}
