import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

/// Builds a response to [query] (same ID and question) with one A record per
/// IPv4 address in [ips], each with [ttl]. Answer names use a compression
/// pointer to the question (offset 12).
Uint8List answerA(Uint8List query, List<String> ips, {int ttl = 300}) {
  final parsed = DnsQuery.parse(query);
  final out = BytesBuilder()
    ..add(query.sublist(0, 2))
    ..add([0x81, 0x80]) // QR, RD, RA, NOERROR.
    ..add([0, 1, 0, ips.length, 0, 0, 0, 0])
    ..add(query.sublist(dnsHeaderLength, parsed.questionEnd));
  for (final ip in ips) {
    out
      ..add([0xC0, 0x0C, 0, DnsType.a, 0, 1])
      ..add(_u32(ttl))
      ..add([0, 4])
      ..add(InternetAddress(ip).rawAddress);
  }
  return out.toBytes();
}

/// NXDOMAIN for [query] with a SOA in the authority section.
Uint8List nxDomainWithSoa(
  Uint8List query, {
  required int soaTtl,
  required int minimum,
}) {
  final parsed = DnsQuery.parse(query);
  // SOA rdata: mname (root), rname (root), serial, refresh, retry, expire,
  // minimum.
  final rdata = <int>[
    0,
    0,
    for (final v in [1, 2, 3, 4, minimum]) ..._u32(v),
  ];
  return (BytesBuilder()
        ..add(query.sublist(0, 2))
        ..add([0x81, 0x83]) // QR, RD, RA, NXDOMAIN.
        ..add([0, 1, 0, 0, 0, 1, 0, 0])
        ..add(query.sublist(dnsHeaderLength, parsed.questionEnd))
        ..add([0xC0, 0x0C, 0, DnsType.soa, 0, 1])
        ..add(_u32(soaTtl))
        ..add([0, rdata.length])
        ..add(rdata))
      .toBytes();
}

/// Appends an EDNS OPT record to [query] (UDP size, optional DO bit).
Uint8List withOpt(
  Uint8List query, {
  int udpSize = 4096,
  bool dnssecOk = false,
}) {
  final flags = dnssecOk ? 0x80 : 0;
  final out = Uint8List.fromList([
    ...query,
    0, // Root name.
    0, DnsType.opt,
    (udpSize >> 8) & 0xFF, udpSize & 0xFF,
    0, 0, flags, 0, // Extended RCODE, version, flags.
    0, 0, // No options.
  ]);
  out[11] += 1; // ARCOUNT.
  return out;
}

/// TTL of the first answer record of a response built by [answerA].
int firstAnswerTtl(Uint8List response) {
  final info = DnsResponseInfo.parse(response);
  return ByteData.sublistView(response).getUint32(info.ttlOffsets.first);
}

List<int> _u32(int v) => [
  (v >> 24) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 8) & 0xFF,
  v & 0xFF,
];

/// Monotonic clock moved by hand.
final class FakeMonotonicClock implements MonotonicClock {
  @override
  Duration elapsed = Duration.zero;

  void advance(Duration d) => elapsed += d;
}

/// Upstream answering with [handler]; records the queries it received.
final class FakeUpstream implements DnsUpstream {
  FakeUpstream(this.handler, {this.label = 'Fake'});

  /// Answers every A query with `192.0.2.1` and the given TTL.
  factory FakeUpstream.fixed({String label = 'Fake', int ttl = 300}) =>
      FakeUpstream(
        (q) async => answerA(q, ['192.0.2.1'], ttl: ttl),
        label: label,
      );

  final Future<Uint8List> Function(Uint8List query) handler;
  final received = <Uint8List>[];
  bool closed = false;

  @override
  final String label;

  @override
  Future<Uint8List> exchange(Uint8List query) {
    received.add(query);
    return handler(query);
  }

  @override
  void close() => closed = true;
}

/// Upstream that never answers until [release] is called.
final class GatedUpstream implements DnsUpstream {
  final _gate = Completer<void>();
  int calls = 0;

  void release() => _gate.complete();

  @override
  String get label => 'Gated';

  @override
  Future<Uint8List> exchange(Uint8List query) async {
    calls++;
    await _gate.future;
    return answerA(query, ['192.0.2.7']);
  }

  @override
  void close() {}
}
