import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';

/// The answer to one DNS query sent by the system test (decision 012).
@immutable
final class DnsProbe {
  const DnsProbe({required this.rcode, required this.addresses})
    : timedOut = false;

  const DnsProbe.timeout() : rcode = -1, addresses = const [], timedOut = true;

  /// `DnsRcode` value, `-1` without an answer.
  final int rcode;

  /// IPv4 addresses of the A records.
  final List<String> addresses;

  /// No answer before the deadline (or the socket refused).
  final bool timedOut;

  /// NXDOMAIN (local filter), or only `0.0.0.0` (NextDNS).
  bool get blocked =>
      !timedOut &&
      (rcode == DnsRcode.nxDomain ||
          (rcode == DnsRcode.noError &&
              addresses.isNotEmpty &&
              addresses.every((a) => a == '0.0.0.0')));

  /// At least one real address.
  bool get resolved =>
      !timedOut &&
      rcode == DnsRcode.noError &&
      addresses.any((a) => a != '0.0.0.0');

  String describe() {
    if (timedOut) return 'pas de réponse';
    final code = switch (rcode) {
      DnsRcode.noError => 'NOERROR',
      DnsRcode.servFail => 'SERVFAIL',
      DnsRcode.nxDomain => 'NXDOMAIN',
      DnsRcode.refused => 'REFUSED',
      _ => 'code $rcode',
    };
    return addresses.isEmpty ? code : '$code ${addresses.join(', ')}';
  }

  @override
  String toString() => describe();
}

/// The IPv4 addresses of the A records in [response].
List<String> parseARecords(Uint8List response) {
  final info = DnsResponseInfo.parse(response);
  final data = ByteData.sublistView(response);
  var offset = info.questionEnd;
  final addresses = <String>[];
  for (var i = 0; i < info.answerCount; i++) {
    offset = _skipName(response, offset);
    if (offset + 10 > response.length) {
      throw DnsFormatException('truncated answer');
    }
    final type = data.getUint16(offset);
    final length = data.getUint16(offset + 8);
    final rdata = offset + 10;
    if (rdata + length > response.length) {
      throw DnsFormatException('truncated rdata');
    }
    if (type == DnsType.a && length == 4) {
      addresses.add(response.sublist(rdata, rdata + 4).join('.'));
    }
    offset = rdata + length;
  }
  return addresses;
}

int _skipName(Uint8List bytes, int offset) {
  var at = offset;
  while (at < bytes.length) {
    final length = bytes[at];
    if (length == 0) return at + 1;
    if (length & 0xC0 == 0xC0) return at + 2;
    at += length + 1;
  }
  throw DnsFormatException('name out of bounds');
}

/// Sends one A query for [name] over UDP to [server]:[port].
Future<DnsProbe> udpDnsQuery(
  String name, {
  required InternetAddress server,
  int port = 53,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final socket = await RawDatagramSocket.bind(
    server.type == InternetAddressType.IPv6
        ? InternetAddress.anyIPv6
        : InternetAddress.anyIPv4,
    0,
  );
  final reply = Completer<Uint8List>();
  socket.listen((event) {
    final datagram = event == RawSocketEvent.read ? socket.receive() : null;
    if (datagram != null && !reply.isCompleted) reply.complete(datagram.data);
  });
  try {
    socket.send(buildQuery(name, DnsType.a, id: 0xE2E0), server, port);
    final bytes = await reply.future.timeout(timeout);
    final info = DnsResponseInfo.parse(bytes);
    return DnsProbe(rcode: info.rcode, addresses: parseARecords(bytes));
  } on TimeoutException {
    return const DnsProbe.timeout();
  } on SocketException {
    return const DnsProbe.timeout();
  } finally {
    socket.close();
  }
}

/// Sends one A query for [name] over TCP to [server]:[port] (RFC 1035
/// 2-byte length prefix).
Future<DnsProbe> tcpDnsQuery(
  String name, {
  required InternetAddress server,
  int port = 53,
  Duration timeout = const Duration(seconds: 3),
}) async {
  Socket? socket;
  try {
    socket = await Socket.connect(server, port, timeout: timeout);
    final query = buildQuery(name, DnsType.a, id: 0xE2E1);
    final frame = Uint8List(2 + query.length)
      ..[0] = (query.length >> 8) & 0xFF
      ..[1] = query.length & 0xFF
      ..setRange(2, 2 + query.length, query);
    socket.add(frame);
    await socket.flush();
    final chunks = BytesBuilder(copy: false);
    var expected = -1;
    await for (final chunk in socket.timeout(timeout)) {
      chunks.add(chunk);
      if (chunks.length < 2) continue;
      final data = chunks.toBytes();
      if (expected < 0) expected = (data[0] << 8) | data[1];
      if (data.length >= 2 + expected) {
        final bytes = Uint8List.sublistView(data, 2, 2 + expected);
        final info = DnsResponseInfo.parse(bytes);
        return DnsProbe(rcode: info.rcode, addresses: parseARecords(bytes));
      }
    }
    return const DnsProbe.timeout();
  } on TimeoutException {
    return const DnsProbe.timeout();
  } on SocketException {
    return const DnsProbe.timeout();
  } on DnsFormatException {
    return const DnsProbe.timeout();
  } finally {
    socket?.destroy();
  }
}
