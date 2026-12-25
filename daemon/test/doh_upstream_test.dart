import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

/// A local DoH server on a random port. The endpoint host names end in
/// `.invalid` (RFC 6761): they cannot resolve, which proves the client
/// connects by IP and never asks the system DNS.
void main() {
  late HttpServer server;
  late List<HttpRequest> requests;
  late List<Uint8List> bodies;
  var status = 200;
  var contentType = 'application/dns-message';
  var delay = Duration.zero;
  // Requests whose connection is closed before any response header.
  var drops = 0;

  Future<void> handle(HttpRequest request) async {
    requests.add(request);
    final body = BytesBuilder();
    await request.forEach(body.add);
    final query = body.takeBytes();
    bodies.add(query);
    if (drops > 0) {
      drops--;
      (await request.response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    await Future<void>.delayed(delay);
    final response = request.response
      ..statusCode = status
      ..headers.set('date', 'Tue, 01 Dec 2026 17:48:51 GMT')
      ..headers.set('content-type', contentType);
    if (status == 200) response.add(answerA(query, ['192.0.2.53']));
    await response.close();
  }

  setUp(() {
    requests = [];
    bodies = [];
    status = 200;
    contentType = 'application/dns-message';
    delay = Duration.zero;
    drops = 0;
  });

  group('over plain HTTP (transport logic)', () {
    late DohEndpoint endpoint;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen(handle);
      endpoint = DohEndpoint(
        label: 'Test',
        url: Uri.parse('http://doh.test.invalid:${server.port}/abc123/PC'),
        bootstrapIps: ['127.0.0.1'],
      );
    });

    tearDown(() => server.close(force: true));

    test('POSTs the query as application/dns-message', () async {
      final times = <DateTime>[];
      final upstream = DohUpstream(endpoint, onServerTime: times.add);
      addTearDown(upstream.close);
      final query = buildQuery('example.com', DnsType.a);

      final response = await upstream.exchange(query);

      expect(readAddresses(response), [
        [192, 0, 2, 53],
      ]);
      final request = requests.single;
      expect(request.method, 'POST');
      expect(request.uri.path, '/abc123/PC');
      expect(request.headers.contentType?.mimeType, 'application/dns-message');
      expect(request.headers.value('accept'), 'application/dns-message');
      expect(request.headers.value('user-agent'), startsWith('VerrouDNS/'));
      expect(request.headers.host, 'doh.test.invalid');
      expect(bodies.single, query);
      expect(times, [DateTime.utc(2026, 12, 1, 17, 48, 51)]);
    });

    test('reuses the connection for the next queries', () async {
      final upstream = DohUpstream(endpoint);
      addTearDown(upstream.close);
      for (var i = 0; i < 3; i++) {
        await upstream.exchange(buildQuery('example.com', DnsType.a));
        // The connection goes back to the pool asynchronously.
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final ports = requests.map((r) => r.connectionInfo!.remotePort).toSet();
      expect(ports, hasLength(1));
    });

    test('uses a new connection after a sleep (real time went on, timers did '
        'not) and after resetConnections', () async {
      var now = DateTime.utc(2026, 12, 22, 1);
      final upstream = DohUpstream(endpoint, now: () => now);
      addTearDown(upstream.close);
      Future<int> port() async {
        await upstream.exchange(buildQuery('example.com', DnsType.a));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return requests.last.connectionInfo!.remotePort;
      }

      final first = await port();
      expect(await port(), first);
      now = now.add(const Duration(minutes: 17));
      final second = await port();
      expect(second, isNot(first));
      upstream.resetConnections();
      expect(await port(), isNot(second));
    });

    test('a reset leaves the calls in flight alone', () async {
      delay = const Duration(milliseconds: 200);
      final logs = <String>[];
      final upstream = DohUpstream(endpoint, debugLog: logs.add);
      addTearDown(upstream.close);
      final calls = [
        for (var i = 0; i < 4; i++)
          upstream.exchange(buildQuery('example.com', DnsType.a)),
      ];
      upstream.resetConnections();
      await Future.wait(calls);
      // None was cancelled, then tried again.
      expect(logs, isNot(contains(contains('retrying'))));
      expect(requests, hasLength(4));
    });

    test('an HTTP error is an UpstreamException', () async {
      status = 503;
      final upstream = DohUpstream(endpoint);
      addTearDown(upstream.close);
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
    });

    test('a wrong content type is an UpstreamException', () async {
      contentType = 'text/html';
      final upstream = DohUpstream(endpoint);
      addTearDown(upstream.close);
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
    });

    test('a slow server is an UpstreamException after the timeout', () async {
      delay = const Duration(seconds: 2);
      final upstream = DohUpstream(
        endpoint,
        timeout: const Duration(milliseconds: 200),
      );
      addTearDown(upstream.close);
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
    });

    test('names without an answer do not hold the others', () async {
      final silent = Completer<void>();
      addTearDown(silent.complete);
      final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => slow.close(force: true));
      slow.listen((request) async {
        final query = await request.fold(
          BytesBuilder(),
          (all, part) => all..add(part),
        );
        final bytes = query.takeBytes();
        if (DnsQuery.parse(bytes).question.name.startsWith('silent')) {
          await silent.future;
        }
        request.response
          ..headers.set('content-type', 'application/dns-message')
          ..add(answerA(bytes, ['192.0.2.53']));
        await request.response.close();
      });
      final upstream = DohUpstream(
        DohEndpoint(
          label: 'Test',
          url: Uri.parse('http://doh.test.invalid:${slow.port}/dns-query'),
          bootstrapIps: ['127.0.0.1'],
        ),
        timeout: const Duration(seconds: 3),
      );
      addTearDown(upstream.close);
      for (var i = 0; i < 8; i++) {
        upstream.exchange(buildQuery('silent$i.example', DnsType.a)).ignore();
      }

      await upstream
          .exchange(buildQuery('example.org', DnsType.a))
          .timeout(const Duration(seconds: 1));
    });

    test('resets the HTTP client pool after a timeout so stale sockets are '
        'dropped', () async {
      final upstream = DohUpstream(
        endpoint,
        timeout: const Duration(milliseconds: 200),
      );
      addTearDown(upstream.close);

      await upstream.exchange(buildQuery('example.com', DnsType.a));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final firstPort = requests.last.connectionInfo!.remotePort;

      delay = const Duration(milliseconds: 400);
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );

      delay = Duration.zero;
      await upstream.exchange(buildQuery('example.com', DnsType.a));
      final afterResetPort = requests.last.connectionInfo!.remotePort;
      expect(afterResetPort, isNot(firstPort));
    });

    test('retries once on a new connection when the connection is closed '
        'before the response', () async {
      drops = 1;
      final logs = <String>[];
      final upstream = DohUpstream(endpoint, debugLog: logs.add);
      addTearDown(upstream.close);

      final response = await upstream.exchange(
        buildQuery('example.com', DnsType.a),
      );

      expect(readAddresses(response), [
        [192, 0, 2, 53],
      ]);
      expect(requests, hasLength(2));
      expect(logs, contains(contains('retrying on a new connection')));
    });

    test('a connection closed twice is an UpstreamException after a single '
        'retry', () async {
      drops = 3;
      final upstream = DohUpstream(endpoint);
      addTearDown(upstream.close);
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
      expect(requests, hasLength(2));
    });

    test('demotes a failed address to the back so later addresses are not '
        'starved', () async {
      final port = server.port;
      await server.close(force: true);
      final connector = BootstrapConnector(
        addresses: ['127.0.0.1', '127.0.0.2', '127.0.0.3'],
        timeoutPerAddress: const Duration(milliseconds: 150),
      );
      // Cancel right after the first failure or let it fail: the first
      // tried address rotates away from index 0.
      final task = await connector.call(
        Uri.parse('http://doh.test.invalid:$port/'),
        null,
        null,
      );
      await expectLater(task.socket, throwsA(isA<SocketException>()));
      // All 3 failed in order 1 -> 2 -> 3, each demoted in turn; now verify
      // partial failure (cancel after 1st) moves only the failed one to back.
      final partial = BootstrapConnector(
        addresses: ['::1', '127.0.0.1'],
        timeoutPerAddress: const Duration(milliseconds: 150),
      );
      final server2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen(handle);
      addTearDown(() => server2.close(force: true));
      final partialTask = await partial.call(
        Uri.parse('http://doh.test.invalid:${server2.port}/'),
        null,
        null,
      );
      (await partialTask.socket).destroy();
      expect(partial.addresses.first, InternetAddress.loopbackIPv4);
      expect(partial.addresses.last, InternetAddress.loopbackIPv6);
      // Restart main server for tearDown.
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen(handle);
    });

    test('tries the next bootstrap address when one fails', () async {
      // Nothing listens on [::1] (the server is IPv4 only): refused.
      final upstream = DohUpstream(
        DohEndpoint(
          label: 'Test',
          url: endpoint.url,
          bootstrapIps: ['::1', '127.0.0.1'],
        ),
      );
      addTearDown(upstream.close);
      await upstream.exchange(buildQuery('example.com', DnsType.a));
      expect(upstream.connector.addresses.first, InternetAddress.loopbackIPv4);
    });

    test('no reachable address is an UpstreamException', () async {
      final port = server.port;
      await server.close(force: true);
      final upstream = DohUpstream(
        DohEndpoint(
          label: 'Test',
          url: Uri.parse('http://doh.test.invalid:$port/'),
          bootstrapIps: ['127.0.0.1'],
        ),
      );
      addTearDown(upstream.close);
      await expectLater(
        upstream.exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
      // Restart for tearDown.
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen(handle);
    });
  });

  group('over TLS with SNI', () {
    // Self-signed test certificate for `dns.test.invalid` (test only, not a
    // secret): daemon/test/fixtures/tls/. Expires (macOS caps validity at
    // 825 days): rerun regenerate.sh there.
    const certPath = 'test/fixtures/tls/cert.pem';
    const keyPath = 'test/fixtures/tls/key.pem';
    late SecurityContext clientContext;

    setUp(() async {
      final serverContext = SecurityContext()
        ..useCertificateChain(certPath)
        ..usePrivateKey(keyPath);
      server =
          await HttpServer.bindSecure(
              InternetAddress.loopbackIPv4,
              0,
              serverContext,
            )
            ..listen(handle);
      // Default SecurityContext(): no system roots, only the test certificate.
      clientContext = SecurityContext()..setTrustedCertificates(certPath);
    });

    tearDown(() => server.close(force: true));

    DohUpstream upstreamFor(String host) {
      final upstream = DohUpstream(
        DohEndpoint(
          label: 'TLS',
          url: Uri.parse('https://$host:${server.port}/abc123/PC'),
          bootstrapIps: ['127.0.0.1'],
        ),
        securityContext: clientContext,
      );
      addTearDown(upstream.close);
      return upstream;
    }

    test('connects to the IP and checks the certificate on the host', () async {
      final response = await upstreamFor('dns.test.invalid')
          .exchange(buildQuery('example.com', DnsType.a));
      expect(readAddresses(response), isNotEmpty);
      expect(requests.single.uri.path, '/abc123/PC');
    });

    test('moves on when TCP connects but TLS never answers, then prefers '
        'the address that worked', () async {
      // Seen on the owner's network (decision 006 §8): the anycast IPs
      // accept TCP and stay silent. A silent listener on [::1], same port.
      final ServerSocket silent;
      try {
        silent = await ServerSocket.bind(
          InternetAddress.loopbackIPv6,
          server.port,
          v6Only: true,
        );
      } on SocketException {
        markTestSkipped('no IPv6 loopback on this machine');
        return;
      }
      final held = <Socket>[];
      silent.listen(held.add);
      addTearDown(() async {
        for (final s in held) {
          s.destroy();
        }
        await silent.close();
      });
      final connector = BootstrapConnector(
        addresses: ['::1', '127.0.0.1'],
        timeoutPerAddress: const Duration(milliseconds: 300),
        securityContext: clientContext,
      );
      final url = Uri.parse('https://dns.test.invalid:${server.port}/');

      final watch = Stopwatch()..start();
      final task = await connector.call(url, null, null);
      (await task.socket).destroy();

      expect(held, hasLength(1), reason: 'the silent address was tried');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(connector.addresses.first, InternetAddress.loopbackIPv4);
    });

    test('refuses a certificate issued for another name', () async {
      await expectLater(
        upstreamFor('other.test.invalid')
            .exchange(buildQuery('example.com', DnsType.a)),
        throwsA(isA<UpstreamException>()),
      );
      expect(requests, isEmpty);
    });
  });

  group('resolveHostViaUpstream', () {
    test(
      'returns the A and AAAA addresses found through the upstream',
      () async {
        final upstream = FakeUpstream((q) async {
          final query = DnsQuery.parse(q);
          return query.question.type == DnsType.a
              ? answerA(q, ['178.255.153.47', '185.234.213.131'])
              : query.emptyResponse(DnsRcode.noError);
        });
        final addresses = await resolveHostViaUpstream(
          upstream,
          'dns.nextdns.io',
        );
        expect(addresses.map((a) => a.address), [
          '178.255.153.47',
          '185.234.213.131',
        ]);
        expect(upstream.received, hasLength(2));
      },
    );

    test('returns nothing when the upstream fails', () async {
      final upstream = FakeUpstream(
        (_) async => throw UpstreamException('down'),
      );
      expect(await resolveHostViaUpstream(upstream, 'dns.nextdns.io'), isEmpty);
    });
  });
}
