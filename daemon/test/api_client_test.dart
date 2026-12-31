import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

/// The client of the CLI against another program on the port of the engine.
void main() {
  for (final body in ['', '<html>', '[]', '{}']) {
    test('the reply "$body" is an ApiException', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.write(body);
        await request.response.close();
      });
      final client = ApiClient(port: server.port, token: 'FAKE-TOKEN');
      addTearDown(client.close);

      await expectLater(client.status(), throwsA(isA<ApiException>()));
      await expectLater(client.blocks(), throwsA(isA<ApiException>()));
    });
  }
}
