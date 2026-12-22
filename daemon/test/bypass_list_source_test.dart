import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

/// A local HTTPS server on a random port. `dns.test.invalid` cannot resolve
/// (RFC 6761), which proves that the system DNS is never asked.
void main() {
  test('isUsableAddress refuses what a blocked name resolves to', () {
    for (final ip in [
      '0.0.0.0',
      '::',
      '127.0.0.1',
      '::1',
      'fe80::1',
      '224.0.0.1',
      'not an ip',
    ]) {
      expect(isUsableAddress(ip), isFalse, reason: ip);
    }
    expect(isUsableAddress('185.199.108.133'), isTrue);
    expect(isUsableAddress('2606:50c0:8000::154'), isTrue);
  });

  const tls = 'test/fixtures/tls';
  late HttpServer server;
  late Uri url;
  var body = '';
  var status = 200;
  List<int>? bytes;
  String? location;
  var stall = false;

  Future<void> handle(HttpRequest request) async {
    final response = request.response..statusCode = status;
    if (location case final to?) response.headers.set('location', to);
    try {
      if (bytes case final raw?) {
        response.add(raw);
      } else {
        response.write(body);
      }
      await response.flush();
      // Stalled: never closed, the client waits for the rest.
      if (!stall) await response.close();
    } on Object {
      // The client gave up.
    }
  }

  setUp(() async {
    body = 'mullvad.net\n';
    status = 200;
    bytes = null;
    location = null;
    stall = false;
    server =
        await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            SecurityContext()
              ..useCertificateChain('$tls/cert.pem')
              ..usePrivateKey('$tls/key.pem'),
          )
          ..listen(handle, onError: (Object _) {});
    url = Uri.parse('https://dns.test.invalid:${server.port}/list.txt');
  });

  tearDown(() => server.close(force: true));

  // 0.0.0.0 is what a blocked name resolves to: never an address to use.
  FakeUpstream answering(List<String> ips) =>
      FakeUpstream((q) async => answerA(q, ips));

  HttpBypassListSource build(
    List<DnsUpstream> resolvers, {
    bool trust = true,
    Duration timeout = const Duration(seconds: 5),
  }) {
    final source = HttpBypassListSource(
      resolvers: resolvers,
      url: url,
      timeout: timeout,
      securityContext: trust
          ? (SecurityContext()..setTrustedCertificates('$tls/cert.pem'))
          : null,
      usableAddress: (ip) => ip == '127.0.0.1',
    );
    addTearDown(source.close);
    return source;
  }

  Matcher fails(String text) => throwsA(
    isA<BypassListDownloadException>().having(
      (e) => e.message,
      'message',
      contains(text),
    ),
  );

  test('resolves the host by itself and downloads over TLS', () async {
    final resolver = answering(['127.0.0.1']);
    expect(await build([resolver]).fetch(), body);
    final asked = DnsQuery.parse(resolver.received.first).question.name;
    expect(asked, 'dns.test.invalid');
  });

  test('uses the second resolver when the first fails or gives a blocked '
      'address', () async {
    final down = FakeUpstream((_) => throw UpstreamException('down'));
    final blocked = answering(['0.0.0.0']);
    expect(
      await build([
        down,
        blocked,
        answering(['127.0.0.1']),
      ]).fetch(),
      body,
    );
  });

  test('no address, an HTTP error, a wrong certificate and a huge body are '
      'reported', () async {
    await expectLater(
      build([
        answering(['0.0.0.0']),
      ]).fetch(),
      fails('introuvable'),
    );
    final good = [
      answering(['127.0.0.1']),
    ];
    await expectLater(build(good, trust: false).fetch(), fails('injoignable'));
    status = 404;
    await expectLater(build(good).fetch(), fails('HTTP 404'));
    status = 200;
    body = 'x' * (kMaxBypassListBytes + 1);
    await expectLater(build(good).fetch(), fails('injoignable'));
  });

  test(
    'a redirect is refused, never followed (no fall back to HTTP)',
    () async {
      var followed = 0;
      final plain = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen((request) async {
          followed++;
          await request.response.close();
        });
      addTearDown(() => plain.close(force: true));
      status = 302;
      location = 'http://dns.test.invalid:${plain.port}/list.txt';

      await expectLater(
        build([
          answering(['127.0.0.1']),
        ]).fetch(),
        fails('HTTP 302'),
      );
      expect(followed, 0);
    },
  );

  test('a binary body is reported as a download error', () async {
    bytes = [0xFF, 0xFE, 0x00, 0x80];
    await expectLater(
      build([
        answering(['127.0.0.1']),
      ]).fetch(),
      fails('not UTF-8'),
    );
  });

  test('a server that stalls is given up after the timeout', () async {
    stall = true;
    final watch = Stopwatch()..start();
    await expectLater(
      build([
        answering(['127.0.0.1']),
      ], timeout: const Duration(seconds: 1)).fetch(),
      fails('timeout'),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('close stops the resolvers and refuses another download', () async {
    final resolver = answering(['127.0.0.1']);
    final source = build([resolver])..close();
    expect(resolver.closed, isTrue);
    await expectLater(
      source.fetch(),
      throwsA(isA<BypassListDownloadException>()),
    );
  });
}
