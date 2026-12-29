/// Robustness targets of the local DNS: message parsing, resolver, and the
/// real UDP/TCP server on a random high port (never 53).
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_daemon/verroudns_daemon.dart';

import '../support/dns_fixtures.dart' show FakeMonotonicClock, FakeUpstream;
import 'dns_gen.dart';
import 'fuzz_harness.dart';

final dnsTargets = <FuzzTarget>[
  const FuzzTarget(
    'dns-query-parse',
    'any byte string parses as a query or throws DnsFormatException only',
    _queryParse,
    testIterations: 3000,
  ),
  const FuzzTarget(
    'dns-response-parse',
    'response parsing, TTL rewriting and truncation never crash',
    _responseParse,
    testIterations: 2000,
  ),
  const FuzzTarget(
    'dns-resolver',
    'the resolver never throws, answers with the right id and fails closed',
    _resolver,
    testIterations: 300,
  ),
  const FuzzTarget(
    'dns-server',
    'the UDP/TCP server survives garbage and keeps answering',
    _server,
    testIterations: 4,
  ),
];

bool _isLowerAsciiFree(String name) =>
    !name.codeUnits.any((c) => c >= 0x41 && c <= 0x5A);

Future<void> _queryParse(Random r) async {
  final message = anyQueryMessage(r);
  final DnsQuery query;
  try {
    query = DnsQuery.parse(message);
  } on DnsFormatException {
    return;
  }
  final name = query.question.name;
  if (!_isLowerAsciiFree(name)) fuzzFail('name not lowercased: $name');
  if (name.length > 255) fuzzFail('name too long: ${name.length}');
  if (query.questionEnd > message.length) fuzzFail('questionEnd past end');
  if (query.udpPayloadSize < dnsClassicUdpSize ||
      query.udpPayloadSize > 65535) {
    fuzzFail('udpPayloadSize ${query.udpPayloadSize}');
  }
  for (final rcode in [DnsRcode.nxDomain, DnsRcode.servFail]) {
    final response = query.emptyResponse(rcode);
    if (response.length != query.questionEnd) fuzzFail('response length');
    if (response[0] != message[0] || response[1] != message[1]) {
      fuzzFail('response id differs');
    }
    if (response[2] & 0x80 == 0) fuzzFail('QR not set');
    if (response[3] & 0xF != rcode) fuzzFail('rcode not kept');
    // The answer must itself be well formed, for the same question.
    if (DnsResponseInfo.parse(response).question != query.question) {
      fuzzFail('answer for another question');
    }
  }
}

Future<void> _responseParse(Random r) async {
  final query = validQuery(r);
  final message = anyResponseMessage(r, query);
  final DnsResponseInfo info;
  try {
    info = DnsResponseInfo.parse(message);
  } on DnsFormatException {
    return;
  }
  final zeroed = withTtls(message, info, (_) => 0);
  final reparsed = DnsResponseInfo.parse(zeroed);
  final data = ByteData.sublistView(zeroed);
  for (final offset in reparsed.ttlOffsets) {
    if (data.getUint32(offset) != 0) fuzzFail('TTL not rewritten');
  }
  final capped = withTtls(message, info, (ttl) => ttl * 2);
  for (final offset in info.ttlOffsets) {
    if (ByteData.sublistView(capped).getUint32(offset) > 0x7FFFFFFF) {
      fuzzFail('TTL above 2^31-1');
    }
  }
  final truncated = truncatedResponse(message, info);
  final t = DnsResponseInfo.parse(truncated);
  if (!t.truncated || t.question != info.question) fuzzFail('bad truncation');
  try {
    for (final address in readAddresses(message)) {
      if (address.length != 4 && address.length != 16) {
        fuzzFail('address of ${address.length} bytes');
      }
    }
  } on DnsFormatException {
    // Allowed.
  }
}

/// What the fake upstream does with one question in a case.
enum _UpstreamMode { answer, garbage, otherQuestion, throwUpstream, throwOther }

Future<void> _resolver(Random r) async {
  final clock = FakeMonotonicClock();
  final modes = <String, _UpstreamMode>{};
  final validlyAnswered = <String>{};
  final sentUpstream = <String>{};
  final upstream = FakeUpstream((query) async {
    final parsed = DnsQuery.parse(query); // The resolver sends what it parsed.
    if (parsed.id != 0) fuzzFail('upstream query id not 0');
    sentUpstream.add(parsed.question.name);
    final key = '${parsed.question}';
    final mode = modes.putIfAbsent(key, () => r.pick(_UpstreamMode.values));
    if (r.chance(0.3)) await Future<void>.delayed(Duration.zero);
    switch (mode) {
      case _UpstreamMode.answer:
        validlyAnswered.add(key);
        return validResponse(r, query, rcode: 0);
      case _UpstreamMode.garbage:
        final garbage = r.chance(0.5)
            ? mutate(r, validResponse(r, query))
            : Uint8List.fromList(r.bytes(r.range(0, 50)));
        // A damaged answer can still be a well-formed one for this question:
        // then the resolver may rightly use it.
        try {
          if (DnsResponseInfo.parse(garbage).question == parsed.question) {
            validlyAnswered.add(key);
          }
        } on DnsFormatException {
          // Really garbage.
        }
        return garbage;
      case _UpstreamMode.otherQuestion:
        return validResponse(r, validQuery(r, name: 'other.invalid'));
      case _UpstreamMode.throwUpstream:
        throw UpstreamException('fuzz');
      case _UpstreamMode.throwOther:
        throw StateError('unexpected upstream bug');
    }
  });
  final blocked = ['blocked.test', 'dns.google'];
  final resolver = DnsResolver(
    upstream: upstream,
    cache: DnsCache(
      clock: clock,
      maxEntries: r.range(1, 20),
      maxBytes: r.pick(const [100, 2000, 1 << 24]),
    ),
    antiBypass: DomainSetFilter(['dns.google']),
    localFilter: r.chance(0.5) ? DomainSetFilter(blocked) : null,
  );
  final filterOn = resolver.localFilter != null;

  Future<void> one() async {
    final message = r.chance(0.6) ? validQuery(r) : anyQueryMessage(r);
    final transport = r.pick(DnsTransport.values);
    final response = await resolver.resolve(message, transport);
    DnsQuery? query;
    try {
      query = DnsQuery.parse(message);
    } on DnsFormatException {
      query = null;
    }
    if (query == null) {
      if (response == null) return;
      if (response.length != dnsHeaderLength ||
          response[3] & 0xF != DnsRcode.formErr ||
          response[0] != message[0] ||
          response[1] != message[1]) {
        fuzzFail('unparsable query must get FORMERR with its id or nothing');
      }
      return;
    }
    if (response == null) fuzzFail('no answer to a valid query');
    if (response[0] != message[0] || response[1] != message[1]) {
      fuzzFail('answer id differs from the query id');
    }
    final rcode = response[3] & 0xF;
    final name = query.question.name;
    final isBlocked =
        DomainSetFilter(['dns.google']).blocks(name) ||
        (filterOn && DomainSetFilter(blocked).blocks(name));
    if (isBlocked) {
      if (rcode != DnsRcode.nxDomain) fuzzFail('blocked name not NXDOMAIN');
      if (sentUpstream.contains(name)) fuzzFail('blocked name sent upstream');
      return;
    }
    final DnsResponseInfo info;
    try {
      info = DnsResponseInfo.parse(response);
    } on DnsFormatException catch (e) {
      // No tolerance since decision 015 (§5.8): a pointer can no longer aim
      // at the ID or a TTL, which the server rewrites.
      fuzzFail('malformed answer: $e');
    }
    if (info.question != query.question) fuzzFail('answer for another name');
    if (transport == DnsTransport.udp) {
      final limit = min(query.udpPayloadSize, resolver.maxUdpPayload);
      if (response.length > limit && !info.truncated) {
        fuzzFail('UDP answer of ${response.length} > $limit without TC');
      }
    }
    // Fail-closed: an answer with records only comes from a valid upstream
    // answer to this very question.
    if (info.answerCount > 0 &&
        !validlyAnswered.contains('${query.question}')) {
      fuzzFail('records returned without a valid upstream answer');
    }
    if (rcode == DnsRcode.noError &&
        !validlyAnswered.contains('${query.question}')) {
      fuzzFail('NOERROR after an upstream failure');
    }
    for (final offset in info.ttlOffsets) {
      final ttl = ByteData.sublistView(response).getUint32(offset);
      if (ttl > resolver.maxTtl.inSeconds) fuzzFail('TTL $ttl above max');
    }
  }

  final rounds = r.range(1, 12);
  for (var i = 0; i < rounds; i++) {
    if (r.chance(0.2)) clock.advance(Duration(seconds: r.range(0, 900)));
    if (r.chance(0.05)) resolver.clearCache();
    // Some concurrent queries, to exercise the in-flight sharing.
    await Future.wait([for (var j = 0, n = r.range(1, 4); j < n; j++) one()]);
  }
}

// --- Real server ----------------------------------------------------------

Future<void> _server(Random r) async {
  final upstream = FakeUpstream.fixed();
  final server = await DnsServer.bind(
    resolver: DnsResolver(
      upstream: upstream,
      cache: DnsCache(clock: FakeMonotonicClock()),
      localFilter: DomainSetFilter(['blocked.test']),
    ),
    addresses: [InternetAddress.loopbackIPv4],
    port: 0,
    tcpIdleTimeout: const Duration(milliseconds: 200),
    maxTcpConnections: 8,
  );
  try {
    if (server.port == 53) fuzzFail('bound on port 53');
    final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    try {
      for (var i = 0; i < 300; i++) {
        final datagram = r.chance(0.05)
            ? Uint8List.fromList(r.bytes(r.range(1000, 9000)))
            : anyQueryMessage(r);
        udp.send(datagram, InternetAddress.loopbackIPv4, server.port);
      }
    } finally {
      udp.close();
    }
    await Future.wait([for (var i = 0; i < 12; i++) _tcpGarbage(r, server)]);
    // The server still answers, over both transports, and still filters.
    await _expectAnswer(server.port, 'example.com', DnsRcode.noError);
    await _expectAnswer(server.port, 'x.blocked.test', DnsRcode.nxDomain);
    await _expectTcpAnswer(server.port, 'example.com');
  } finally {
    await server.close();
  }
}

/// One TCP client misbehaving in a random way.
Future<void> _tcpGarbage(Random r, DnsServer server) async {
  final socket = await Socket.connect(
    InternetAddress.loopbackIPv4,
    server.port,
  );
  // Ignore what the server sends back; errors when it hangs up are fine.
  final drained = socket.listen((_) {}, onError: (Object _) {});
  try {
    switch (r.nextInt(7)) {
      case 0: // Valid frames split at random places.
        final frames = <int>[
          for (var i = 0, n = r.range(1, 5); i < n; i++)
            ...() {
              final q = validQuery(r);
              return [...u16(q.length), ...q];
            }(),
        ];
        var at = 0;
        while (at < frames.length) {
          final end = min(frames.length, at + r.range(1, 7));
          socket.add(frames.sublist(at, end));
          await socket.flush();
          at = end;
        }
      case 1: // Garbage frames with a correct length prefix.
        for (var i = 0, n = r.range(1, 10); i < n; i++) {
          final m = anyQueryMessage(r);
          socket.add([...u16(m.length), ...m]);
        }
      case 2: // A length prefix bigger than what follows, then hang up.
        socket.add([0xFF, 0xFF, ...r.bytes(r.range(0, 200))]);
      case 3: // Pure noise.
        socket.add(r.bytes(r.range(1, 3000)));
      case 4: // A 64 KiB frame of noise.
        socket.add([0xFF, 0xFF, ...r.bytes(65535)]);
      case 5: // Asks a lot and never reads.
        drained.pause();
        final q = validQuery(r, name: 'example.com');
        for (var i = 0; i < 2000; i++) {
          socket.add([...u16(q.length), ...q]);
        }
      default: // Connects and says nothing (idle timeout).
        break;
    }
    await socket.flush();
    if (r.chance(0.5)) {
      await Future<void>.delayed(Duration(milliseconds: r.range(0, 50)));
    }
  } on SocketException {
    // The server may hang up first (too many connections): fine.
  } finally {
    socket.destroy();
    await drained.cancel();
  }
}

Future<void> _expectAnswer(int port, String name, int rcode) async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  try {
    final query = buildQuery(name, DnsType.a, id: 0x4242);
    final reply = Completer<Uint8List>();
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = socket.receive();
      if (d != null && !reply.isCompleted) reply.complete(d.data);
    });
    // UDP may drop: retry a few times.
    for (var attempt = 0; attempt < 5 && !reply.isCompleted; attempt++) {
      socket.send(query, InternetAddress.loopbackIPv4, port);
      await Future.any([reply.future, Future<void>.delayed(_retry)]);
    }
    if (!reply.isCompleted) fuzzFail('no UDP answer for $name after garbage');
    final response = await reply.future;
    if (response[3] & 0xF != rcode) fuzzFail('rcode for $name');
  } finally {
    socket.close();
  }
}

const _retry = Duration(milliseconds: 500);

Future<void> _expectTcpAnswer(int port, String name) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  try {
    final query = buildQuery(name, DnsType.a, id: 0x4343);
    socket.add([...u16(query.length), ...query]);
    final buffer = BytesBuilder();
    await for (final chunk in socket.timeout(const Duration(seconds: 5))) {
      buffer.add(chunk);
      final bytes = buffer.toBytes();
      if (bytes.length >= 2 && bytes.length >= 2 + (bytes[0] << 8 | bytes[1])) {
        final response = bytes.sublist(2);
        if (response[0] != 0x43 || response[1] != 0x43) fuzzFail('TCP id');
        return;
      }
    }
    fuzzFail('TCP connection closed without an answer');
  } on TimeoutException {
    fuzzFail('no TCP answer after garbage');
  } finally {
    socket.destroy();
  }
}
