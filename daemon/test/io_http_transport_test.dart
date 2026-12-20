import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

void main() {
  // A local HTTP server on a random high port: no admin rights, no network.
  late HttpServer server;
  late Uri base;
  late List<HttpRequest> received;
  late List<String> bodies;

  setUp(() async {
    received = [];
    bodies = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      received.add(request);
      bodies.add(await utf8.decodeStream(request));
      final response = request.response
        ..headers.set('Date', 'Mon, 07 Dec 2026 10:00:00 GMT');
      if (request.uri.path == '/slow') {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      response
        ..statusCode = request.uri.path == '/missing' ? 404 : 200
        ..write('{"data":"é"}');
      await response.close();
    });
  });

  tearDown(() => server.close(force: true));

  test('a gentle close lets the request in flight finish (2026-12-16: '
      'setup failed when the API addresses were refreshed)', () async {
    final transport = IoHttpTransport();
    final reply = transport.send(
      HttpCall(
        method: 'GET',
        url: base.replace(path: '/slow'),
        headers: {},
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    transport.close(force: false);

    expect((await reply).statusCode, 200);
  });

  test('a forced close aborts the request in flight', () async {
    final transport = IoHttpTransport();
    final reply = transport.send(
      HttpCall(
        method: 'GET',
        url: base.replace(path: '/slow'),
        headers: {},
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    transport.close();

    await expectLater(reply, throwsA(isA<TransportException>()));
  });

  test('sends method, headers and body, and returns the reply', () async {
    final transport = IoHttpTransport();
    final reply = await transport.send(
      HttpCall(
        method: 'POST',
        url: base.replace(path: '/profiles'),
        headers: {
          'User-Agent': 'VerrouDNS/test',
          'X-Api-Key': 'k',
          'Content-Type': 'application/json',
        },
        body: '{"name":"VerrouDNS"}',
      ),
    );
    transport.close();

    expect(reply.statusCode, 200);
    expect(reply.body, '{"data":"é"}');
    expect(reply.headers['date'], 'Mon, 07 Dec 2026 10:00:00 GMT');
    final request = received.single;
    expect(request.method, 'POST');
    expect(request.headers.value('user-agent'), 'VerrouDNS/test');
    expect(request.headers.value('x-api-key'), 'k');
    expect(bodies.single, '{"name":"VerrouDNS"}');
  });

  test('does not add the default Dart user agent', () async {
    final transport = IoHttpTransport();
    await transport.send(HttpCall(method: 'GET', url: base));
    transport.close();
    expect(received.single.headers.value('user-agent'), isNull);
  });

  test('returns error statuses as replies', () async {
    final transport = IoHttpTransport();
    final reply = await transport.send(
      HttpCall(
        method: 'GET',
        url: base.replace(path: '/missing'),
      ),
    );
    transport.close();
    expect(reply.statusCode, 404);
  });

  test('a refused connection is a TransportException', () async {
    final port = server.port;
    await server.close(force: true);
    final transport = IoHttpTransport(timeout: const Duration(seconds: 2));
    await expectLater(
      transport.send(
        HttpCall(method: 'GET', url: Uri.parse('http://127.0.0.1:$port/')),
      ),
      throwsA(isA<TransportException>()),
    );
    transport.close();
  });

  test('a slow server is a TransportException (timeout)', () async {
    final transport = IoHttpTransport(
      timeout: const Duration(milliseconds: 300),
    );
    await expectLater(
      transport.send(
        HttpCall(
          method: 'GET',
          url: base.replace(path: '/slow'),
        ),
      ),
      throwsA(isA<TransportException>()),
    );
    transport.close();
  });
}
