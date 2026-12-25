import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

/// The local API carries the client token, and the transport of the daemon
/// must reach the servers directly: neither may go through a proxy named by
/// HTTP_PROXY. The environment of a process is fixed, so the clients run in a
/// child process.
void main() {
  test('the CLI client and the HTTP transport ignore HTTP_PROXY', () async {
    final proxyHits = <String>[];
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    proxy.listen((socket) {
      proxyHits.add('connection');
      socket.destroy();
    });
    final engineHits = <String>[];
    final engine = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    engine.listen((request) {
      engineHits.add(
        '${request.uri.path} '
        '${request.headers.value(HttpHeaders.authorizationHeader)}',
      );
      request.response
        ..statusCode = 500
        ..write('{}');
      unawaited(request.response.close());
    });
    final dir = await Directory.systemTemp.createTemp('verroudns-proxy-');
    addTearDown(() async {
      await proxy.close();
      await engine.close(force: true);
      await dir.delete(recursive: true);
    });

    final script = File('${dir.path}/client.dart')
      ..writeAsStringSync('''
import 'package:verroudns_daemon/src/cli/api_client.dart';
import 'package:verroudns_daemon/src/net/io_http_transport.dart';
import 'package:verroudns_core/verroudns_core.dart';

Future<void> main() async {
  final client = ApiClient(port: ${engine.port}, token: 'FAKE-TOKEN');
  try {
    await client.status();
  } on Object catch (_) {}
  client.close();
  final transport = IoHttpTransport();
  try {
    await transport.send(HttpCall(
      method: 'GET',
      url: Uri.parse('http://127.0.0.1:${engine.port}/transport'),
      headers: const {'Authorization': 'Bearer FAKE-KEY'},
    ));
  } on Object catch (_) {}
  transport.close();
}
''');
    final proxyUrl = 'http://127.0.0.1:${proxy.port}';
    final result = await Process.run(
      Platform.resolvedExecutable,
      [
        '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
        script.path,
      ],
      environment: {
        'HTTP_PROXY': proxyUrl,
        'http_proxy': proxyUrl,
        'NO_PROXY': '',
        'no_proxy': '',
      },
    );

    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(proxyHits, isEmpty);
    expect(engineHits, [
      '/v1/status Bearer FAKE-TOKEN',
      '/transport Bearer FAKE-KEY',
    ]);
  });
}
