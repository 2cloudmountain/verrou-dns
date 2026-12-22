import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

/// A local HTTPS server on a random port. `dns.test.invalid` cannot resolve
/// (RFC 6761), which proves that the system DNS is never asked.
void main() {
  const tls = 'test/fixtures/tls';
  late HttpServer server;
  late Uri url;
  var body = '';
  var status = 200;

  setUp(() async {
    body = 'mullvad.net\n';
    status = 200;
    server =
        await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            SecurityContext()
              ..useCertificateChain('$tls/cert.pem')
              ..usePrivateKey('$tls/key.pem'),
          )
          ..listen((request) async {
            request.response
              ..statusCode = status
              ..write(body);
            try {
              await request.response.close();
            } on Object {
              // The client gave up.
            }
          }, onError: (Object _) {});
    url = Uri.parse('https://dns.test.invalid:${server.port}/list.txt');
  });

  tearDown(() => server.close(force: true));

  // 0.0.0.0 is what a blocked name resolves to: never an address to use.
  FakeUpstream answering(List<String> ips) =>
      FakeUpstream((q) async => answerA(q, ips));

  HttpBypassListSource build(List<DnsUpstream> resolvers, {bool trust = true}) {
    final source = HttpBypassListSource(
      resolvers: resolvers,
      url: url,
      timeout: const Duration(seconds: 5),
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
