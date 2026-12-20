import 'dart:io';

import 'package:verroudns_daemon/src/e2e/dns_probe.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';

/// The network probes of a real machine, the same on Windows and macOS.
mixin RealProbes implements E2eHost {
  @override
  Future<DnsProbe> queryDns(
    String name, {
    String server = '127.0.0.1',
    int port = 53,
    bool tcp = false,
    Duration timeout = const Duration(seconds: 3),
  }) => tcp
      ? tcpDnsQuery(
          name,
          server: InternetAddress(server),
          port: port,
          timeout: timeout,
        )
      : udpDnsQuery(
          name,
          server: InternetAddress(server),
          port: port,
          timeout: timeout,
        );

  @override
  Future<bool> tcpOpens(String address, int port, Duration timeout) async {
    try {
      final socket = await Socket.connect(address, port, timeout: timeout);
      socket.destroy();
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<String?> httpsError(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      await response.drain<void>();
      return response.statusCode < 400 ? null : 'HTTP ${response.statusCode}';
    } on Object catch (e) {
      return '$e';
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<List<String>> systemLookup(String name) async {
    try {
      final addresses = await InternetAddress.lookup(
        name,
        type: InternetAddressType.IPv4,
      );
      return [for (final a in addresses) a.address];
    } on Object {
      return const [];
    }
  }

  @override
  DateTime now() => DateTime.now();

  @override
  Future<void> sleep(Duration duration) => Future<void>.delayed(duration);
}
