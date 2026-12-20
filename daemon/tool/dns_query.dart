// Minimal DNS client for the manual M3 check, when `nslookup` / `dig` cannot
// reach a non-standard port (seen on Windows with a VPN active). Sends one
// query over UDP and over TCP to 127.0.0.1 and prints the answers.
// No system change.
//
//   dart run daemon/tool/dns_query.dart <name> [--port 5354] [--aaaa]
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_daemon/verroudns_daemon.dart';

Future<void> main(List<String> args) async {
  final name = args.firstWhere((a) => !a.startsWith('--'), orElse: () => '');
  final portIndex = args.indexOf('--port');
  final port = portIndex >= 0 && portIndex + 1 < args.length
      ? int.tryParse(args[portIndex + 1])
      : 5354;
  if (name.isEmpty || port == null) {
    stderr.writeln(
      'Utilisation : dart run daemon/tool/dns_query.dart <nom> '
      '[--port 5354] [--aaaa]',
    );
    exitCode = 64;
    return;
  }
  final type = args.contains('--aaaa') ? DnsType.aaaa : DnsType.a;
  final query = buildQuery(name, type, id: 0x5EED);

  final udp = await _udp(query, port);
  final tcp = await _tcp(query, port);
  stdout
    ..writeln('UDP : ${_describe(udp)}')
    ..writeln('TCP : ${_describe(tcp)}');
}

Future<Uint8List?> _udp(Uint8List query, int port) async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final reply = Completer<Uint8List>();
  socket.listen((event) {
    final datagram = event == RawSocketEvent.read ? socket.receive() : null;
    if (datagram != null && !reply.isCompleted) reply.complete(datagram.data);
  });
  socket.send(query, InternetAddress.loopbackIPv4, port);
  try {
    return await reply.future.timeout(const Duration(seconds: 5));
  } on TimeoutException {
    return null;
  } finally {
    socket.close();
  }
}

Future<Uint8List?> _tcp(Uint8List query, int port) async {
  final Socket socket;
  try {
    socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  } on SocketException {
    return null;
  }
  socket.add([query.length >> 8, query.length & 0xFF, ...query]);
  final buffer = BytesBuilder();
  try {
    await for (final data in socket.timeout(const Duration(seconds: 5))) {
      buffer.add(data);
      final bytes = buffer.toBytes();
      if (bytes.length >= 2 && bytes.length >= 2 + (bytes[0] << 8 | bytes[1])) {
        return Uint8List.sublistView(bytes, 2);
      }
    }
    return null;
  } on TimeoutException {
    return null;
  } finally {
    socket.destroy();
  }
}

String _describe(Uint8List? response) {
  if (response == null) return 'pas de réponse (délai dépassé ou refus)';
  try {
    final info = DnsResponseInfo.parse(response);
    final rcode = switch (info.rcode) {
      DnsRcode.noError => 'NOERROR',
      DnsRcode.nxDomain => 'NXDOMAIN',
      DnsRcode.servFail => 'SERVFAIL',
      final other => 'code $other',
    };
    final addresses = readAddresses(response)
        .map((raw) => InternetAddress.fromRawAddress(raw).address)
        .join(', ');
    return '$rcode${info.truncated ? ' (tronquée)' : ''}'
        '${addresses.isEmpty ? '' : ' → $addresses'}';
  } on DnsFormatException catch (e) {
    return 'réponse invalide : $e';
  }
}
