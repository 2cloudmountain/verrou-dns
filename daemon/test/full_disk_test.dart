import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The real program in the dry run (nothing changed on the system), with a
/// log that cannot be written. The disk was full: launchd restarted the
/// engine in a loop and nothing resolved.
void main() {
  test(
    'the engine goes on when its log cannot be written',
    () async {
      final dir = await Directory.systemTemp.createTemp('verroudns_full_');
      addTearDown(() => dir.delete(recursive: true));
      Future<int> freePort() async {
        final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = socket.port;
        await socket.close();
        return port;
      }

      const command =
          r'exec "$0" run bin/verroudns.dart --data-dir "$1" --port "$2" '
          r'run --dry-run --dns-port "$3" > /dev/full 2> /dev/full';
      final apiPort = await freePort();
      final process = await Process.start('/bin/sh', [
        '-c',
        command,
        Platform.resolvedExecutable,
        dir.path,
        '$apiPort',
        '${await freePort()}',
      ]);
      int? exitCode;
      final exited = process.exitCode.then((code) => exitCode = code);
      addTearDown(() async {
        process.kill(ProcessSignal.sigkill);
        await exited;
      });

      final http = HttpClient();
      addTearDown(() => http.close(force: true));
      Future<bool> answers() async {
        try {
          final token = File('${dir.path}/client.token').readAsStringSync();
          final request = await http.getUrl(
            Uri.parse('http://127.0.0.1:$apiPort/v1/status'),
          );
          request.headers.set('authorization', 'Bearer ${token.trim()}');
          final response = await request.close();
          await utf8.decodeStream(response);
          return response.statusCode == HttpStatus.ok;
        } on IOException {
          return false;
        }
      }

      var ready = false;
      for (var i = 0; i < 200 && !ready && exitCode == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        ready = await answers();
      }
      expect(ready, isTrue, reason: 'exit code: $exitCode');
      // Several log lines later, it still serves.
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(exitCode, isNull);
      expect(await answers(), isTrue);
    },
    testOn: 'linux',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
