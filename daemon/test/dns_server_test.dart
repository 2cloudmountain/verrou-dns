import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

/// Real sockets on 127.0.0.1 and a random high port: no admin rights, never
/// port 53 (CLAUDE.md, safety rule 4).
void main() {
  late FakeUpstream upstream;
  late DnsServer server;

  setUp(() async {
    upstream = FakeUpstream.fixed();
    server = await DnsServer.bind(
      resolver: DnsResolver(
        upstream: upstream,
        cache: DnsCache(clock: FakeMonotonicClock()),
        localFilter: DomainSetFilter(['blocked.test']),
      ),
      addresses: [InternetAddress.loopbackIPv4],
      port: 0,
      tcpIdleTimeout: const Duration(milliseconds: 300),
    );
  });

  tearDown(() => server.close());

  test('binds a random high port, never 53', () {
    expect(server.port, greaterThan(1024));
  });

  Future<Uint8List> udpExchange(Uint8List query) async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final reply = Completer<Uint8List>();
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket.receive();
      if (datagram != null && !reply.isCompleted) {
        reply.complete(datagram.data);
      }
    });
    socket.send(query, InternetAddress.loopbackIPv4, server.port);
    try {
      return await reply.future.timeout(const Duration(seconds: 5));
    } finally {
      socket.close();
    }
  }

  test('answers over UDP', () async {
    final response = await udpExchange(
      buildQuery('example.com', DnsType.a, id: 0x1001),
    );
    expect(response[0] << 8 | response[1], 0x1001);
    expect(readAddresses(response), [
      [192, 0, 2, 1],
    ]);
  });

  test('answers NXDOMAIN over UDP for a filtered domain', () async {
    final response = await udpExchange(buildQuery('www.blocked.test', 1));
    expect(DnsResponseInfo.parse(response).rcode, DnsRcode.nxDomain);
    expect(upstream.received, isEmpty);
  });

  test('answers again after the system closed its sockets', () async {
    await server.loseSockets();
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(readAddresses(await udpExchange(buildQuery('example.com', 1))), [
      [192, 0, 2, 1],
    ]);
    final tcp = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    tcp.destroy();
  });

  test('a client that ends its side after a TCP query gets its answer, and '
      'is then disconnected', () async {
    upstream = FakeUpstream((q) async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return answerA(q, ['192.0.2.1']);
    });
    server.resolver.switchUpstream(upstream);
    final query = buildQuery('example.com', DnsType.a);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    socket
      ..add([query.length >> 8, query.length & 0xFF])
      ..add(query);
    await socket.close();

    final received = await socket
        .expand((bytes) => bytes)
        .toList()
        .timeout(const Duration(seconds: 5));

    expect(readAddresses(Uint8List.fromList(received.sublist(2))), [
      [192, 0, 2, 1],
    ]);
  });

  test('keeps running after garbage on UDP', () async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    socket
      ..send([1, 2, 3], InternetAddress.loopbackIPv4, server.port)
      ..close();
    final response = await udpExchange(buildQuery('example.com', 1));
    expect(DnsResponseInfo.parse(response).rcode, DnsRcode.noError);
  });

  /// Sends [queries] on one TCP connection, in a single write split at
  /// arbitrary points, and returns the responses by ID.
  Future<Map<int, Uint8List>> tcpExchange(List<Uint8List> queries) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    final framed = BytesBuilder();
    for (final q in queries) {
      framed
        ..add([q.length >> 8, q.length & 0xFF])
        ..add(q);
    }
    final bytes = framed.toBytes();
    // Split mid-frame to check reassembly.
    socket.add(bytes.sublist(0, 5));
    await socket.flush();
    socket.add(bytes.sublist(5));

    final responses = <int, Uint8List>{};
    final buffer = BytesBuilder();
    final done = Completer<void>();
    socket.listen((data) {
      buffer.add(data);
      var all = buffer.takeBytes();
      while (all.length >= 2) {
        final length = all[0] << 8 | all[1];
        if (all.length < 2 + length) break;
        final message = Uint8List.fromList(all.sublist(2, 2 + length));
        responses[message[0] << 8 | message[1]] = message;
        all = Uint8List.sublistView(all, 2 + length);
      }
      buffer.add(all);
      if (responses.length == queries.length && !done.isCompleted) {
        done.complete();
      }
    });
    try {
      await done.future.timeout(const Duration(seconds: 5));
      return responses;
    } finally {
      socket.destroy();
    }
  }

  test('answers several pipelined queries on one TCP connection', () async {
    final responses = await tcpExchange([
      buildQuery('example.com', DnsType.a, id: 1),
      buildQuery('blocked.test', DnsType.a, id: 2),
      buildQuery('example.org', DnsType.a, id: 3),
    ]);
    expect(DnsResponseInfo.parse(responses[1]!).rcode, DnsRcode.noError);
    expect(DnsResponseInfo.parse(responses[2]!).rcode, DnsRcode.nxDomain);
    expect(DnsResponseInfo.parse(responses[3]!).rcode, DnsRcode.noError);
  });

  test('a large answer is truncated on UDP and complete on TCP', () async {
    await server.close();
    final ips = [for (var i = 0; i < 40; i++) '192.0.2.$i'];
    server = await DnsServer.bind(
      resolver: DnsResolver(
        upstream: FakeUpstream((q) async => answerA(q, ips)),
        cache: DnsCache(clock: FakeMonotonicClock()),
      ),
      addresses: [InternetAddress.loopbackIPv4],
      port: 0,
    );
    final query = buildQuery('big.example', DnsType.a, id: 9);
    final udp = DnsResponseInfo.parse(await udpExchange(query));
    expect(udp.truncated, isTrue);
    final tcp = DnsResponseInfo.parse((await tcpExchange([query]))[9]!);
    expect(tcp.answerCount, 40);
  });

  test(
    'survives TCP clients that hang up before their answers (broken pipe)',
    () async {
      // Regression (robustness tests, 2026-12-13): the write error of an
      // answer to a client already gone escaped as an unhandled error and
      // stopped the whole daemon.
      for (var i = 0; i < 100; i++) {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          server.port,
        );
        for (var j = 0; j < 50; j++) {
          final q = buildQuery('e$j.example.com', DnsType.a, id: j);
          socket.add([q.length >> 8, q.length & 0xFF, ...q]);
        }
        await socket.flush();
        socket.destroy();
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final response = await udpExchange(buildQuery('example.com', 1));
      expect(DnsResponseInfo.parse(response).rcode, DnsRcode.noError);
    },
  );

  test('answers SERVFAIL at once beyond the pending queries limit, UDP and TCP '
      'together', () async {
    expect(DnsServer.defaultMaxPendingQueries, 1000);
    await server.close();
    final gated = GatedUpstream();
    server = await DnsServer.bind(
      resolver: DnsResolver(
        upstream: gated,
        cache: DnsCache(clock: FakeMonotonicClock()),
      ),
      addresses: [InternetAddress.loopbackIPv4],
      port: 0,
      maxPendingQueries: 2,
    );
    // Two queries wait for the upstream: one over UDP, one over TCP.
    final udpWaiting = udpExchange(buildQuery('a.example', 1, id: 1));
    final tcpWaiting = tcpExchange([buildQuery('b.example', 1, id: 2)]);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (gated.calls < 2 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(gated.calls, 2);

    final udpRefused = await udpExchange(buildQuery('c.example', 1, id: 3));
    final tcpRefused = (await tcpExchange([
      buildQuery('d.example', 1, id: 4),
    ]))[4]!;
    expect(udpRefused[0] << 8 | udpRefused[1], 3);
    expect(DnsResponseInfo.parse(udpRefused).rcode, DnsRcode.servFail);
    expect(DnsResponseInfo.parse(tcpRefused).rcode, DnsRcode.servFail);
    expect(gated.calls, 2, reason: 'not sent upstream');

    gated.release();
    expect(readAddresses(await udpWaiting), [
      [192, 0, 2, 7],
    ]);
    final tcpAnswer = (await tcpWaiting)[2]!;
    expect(DnsResponseInfo.parse(tcpAnswer).rcode, DnsRcode.noError);
    // Room again: answered normally.
    final after = await udpExchange(buildQuery('e.example', 1, id: 5));
    expect(DnsResponseInfo.parse(after).rcode, DnsRcode.noError);
  });

  test('macOS: binds the loopback even when a program holds the wildcard '
      'address on the same UDP port (decision 015, F8)', () async {
    await server.close();
    final squatter = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    addTearDown(squatter.close);
    server = await DnsServer.bind(
      resolver: DnsResolver(
        upstream: upstream,
        cache: DnsCache(clock: FakeMonotonicClock()),
      ),
      addresses: [InternetAddress.loopbackIPv4],
      port: squatter.port,
    );
    final response = await udpExchange(buildQuery('example.com', 1));
    expect(DnsResponseInfo.parse(response).rcode, DnsRcode.noError);
  }, testOn: 'mac-os');

  test('closes an idle TCP connection', () async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    final closed = Completer<void>();
    socket.listen((_) {}, onDone: closed.complete);
    await closed.future.timeout(const Duration(seconds: 5));
    socket.destroy();
  });

  test('refuses to bind a port already in use', () async {
    await expectLater(
      DnsServer.bind(
        resolver: server.resolver,
        addresses: [InternetAddress.loopbackIPv4],
        port: server.port,
      ),
      throwsA(isA<SocketException>()),
    );
  });

  test('stops answering once closed', () async {
    final port = server.port;
    await server.close();
    await expectLater(
      Socket.connect(InternetAddress.loopbackIPv4, port),
      throwsA(isA<SocketException>()),
    );
  });
}
