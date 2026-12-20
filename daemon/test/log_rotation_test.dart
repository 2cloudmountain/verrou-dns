import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/logging/log_rotation.dart';

void main() {
  late Directory logs;

  setUp(() => logs = Directory.systemTemp.createTempSync('verroudns_logs_'));
  tearDown(() => logs.deleteSync(recursive: true));

  File log(String name, String content) =>
      File('${logs.path}/$name')..writeAsStringSync(content);

  String read(String name) => File('${logs.path}/$name').readAsStringSync();

  bool exists(String name) => File('${logs.path}/$name').existsSync();

  test('leaves the logs under the limit alone', () {
    log('engine.out.log', 'small');
    expect(rotateLogs(logs, maxBytes: 10), isEmpty);
    expect(read('engine.out.log'), 'small');
    expect(exists('engine.out.log.1'), isFalse);
  });

  test('copies a large log to .1 and empties it in place', () {
    log('engine.out.log', 'x' * 20);
    expect(rotateLogs(logs, maxBytes: 10), ['engine.out.log']);
    expect(read('engine.out.log'), isEmpty);
    expect(read('engine.out.log.1'), 'x' * 20);
  });

  test('shifts the older copies and drops the oldest', () {
    log('engine.out.log', 'new' * 10);
    log('engine.out.log.1', 'one');
    log('engine.out.log.2', 'two');
    log('engine.out.log.3', 'three');
    rotateLogs(logs, maxBytes: 10);
    expect(read('engine.out.log.1'), 'new' * 10);
    expect(read('engine.out.log.2'), 'one');
    expect(read('engine.out.log.3'), 'two');
    expect(exists('engine.out.log.4'), isFalse);
  });

  test('rotates only *.log files, not the copies or other files', () {
    log('engine.out.log.1', 'x' * 20);
    log('state.json', 'x' * 20);
    expect(rotateLogs(logs, maxBytes: 10), isEmpty);
    expect(exists('engine.out.log.1.1'), isFalse);
  });

  test('a missing folder rotates nothing', () {
    expect(rotateLogs(Directory('${logs.path}/none')), isEmpty);
  });

  test('a writer that keeps the log open in append mode (launchd) goes on at '
      'the start of the emptied log', () async {
    final path = '${logs.path}/engine.out.log';
    // Like launchd: one O_APPEND descriptor kept open by the writer.
    final writer = await Process.start('sh', [
      '-c',
      r'exec 3>>"$1"; printf "%020d" 0 >&3; read x; printf after >&3',
      'sh',
      path,
    ]);
    while (!File(path).existsSync() || File(path).lengthSync() < 20) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(rotateLogs(logs, maxBytes: 10), ['engine.out.log']);
    writer.stdin.writeln();
    await writer.stdin.close();
    expect(await writer.exitCode, 0);
    expect(read('engine.out.log'), 'after');
    expect(read('engine.out.log.1'), '0' * 20);
  }, testOn: 'mac-os || linux');
}
