import 'dart:async';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';
import 'package:verroudns_daemon/src/dns/doh_upstream.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';
import 'package:verroudns_daemon/src/net/io_http_transport.dart';
import 'package:verroudns_daemon/src/storage/engine_config.dart';

/// HaGeZi « Encrypted DNS/VPN/Tor/Proxy Bypass », one domain per line,
/// subdomains left out (GPL-3.0: downloaded, never embedded).
final Uri kBypassListUrl = Uri.parse(
  'https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/'
  'doh-vpn-proxy-bypass-onlydomains.txt',
);

/// Largest download accepted (the list was 274 KB on 2026-12-22).
const int kMaxBypassListBytes = 8 * 1024 * 1024;

/// Where the list comes from (injectable for tests).
abstract interface class BypassListSource {
  /// The text of the list. Throws when it cannot be downloaded.
  Future<String> fetch();

  /// Aborts a download in progress; no other one may start.
  void close();
}

/// Whether [ip], found by resolving a host, may be used to reach it: a
/// blocked name can resolve to `0.0.0.0` or to a local block page.
bool isUsableAddress(String ip) {
  final address = InternetAddress.tryParse(ip);
  if (address == null) return false;
  final unspecified = address.rawAddress.every((byte) => byte == 0);
  return !unspecified &&
      !address.isLoopback &&
      !address.isLinkLocal &&
      !address.isMulticast;
}

/// Downloads and checks the list for `install` (decision 024, D12), before
/// anything is changed on the system. Throws when it cannot be used.
Future<BypassList> downloadBypassListForInstall() async {
  final source = HttpBypassListSource(
    resolvers: [
      for (final server in EngineConfig.defaults().dnsServers)
        DohUpstream(server),
    ],
  );
  try {
    return BypassList(
      domains: acceptBypassList(await source.fetch(), previousCount: null),
      updatedAt: DateTime.now(),
    );
  } finally {
    source.close();
  }
}

/// The list could not be downloaded.
final class BypassListDownloadException implements Exception {
  BypassListDownloadException(this.message);

  /// User-facing explanation, in French.
  final String message;

  @override
  String toString() => 'BypassListDownloadException($message)';
}

/// Downloads the list over HTTPS without the system DNS nor the local one:
/// the host is resolved by [resolvers] (public DoH servers reached by IP), so
/// a block on `github.com` does not stop the updates.
final class HttpBypassListSource implements BypassListSource {
  HttpBypassListSource({
    required Iterable<DnsUpstream> resolvers,
    Uri? url,
    this.timeout = const Duration(seconds: 60),
    this.securityContext,
    this.usableAddress = isUsableAddress,
  }) : resolvers = List.unmodifiable(resolvers),
       url = url ?? kBypassListUrl;

  /// Tried in order, until one gives an address. Closed with this source.
  final List<DnsUpstream> resolvers;
  final Uri url;
  final Duration timeout;

  /// Certificates to trust instead of the system's (tests).
  final SecurityContext? securityContext;

  /// Which resolved addresses to use (tests connect to the loopback).
  final bool Function(String ip) usableAddress;

  ClosableHttpTransport? _transport;
  bool _closed = false;

  @override
  Future<String> fetch() async {
    final addresses = await _resolve();
    if (_closed) throw BypassListDownloadException('arrêt du moteur');
    final transport = IoHttpTransport(
      timeout: timeout,
      maxBodyBytes: kMaxBypassListBytes,
      connectionFactory: BootstrapConnector(
        addresses: addresses,
        securityContext: securityContext,
      ).call,
    );
    _transport = transport;
    try {
      final reply = await transport.send(HttpCall(method: 'GET', url: url));
      if (reply.statusCode != HttpStatus.ok) {
        throw BypassListDownloadException(
          '${url.host} répond HTTP ${reply.statusCode}',
        );
      }
      return reply.body;
    } on TransportException catch (e) {
      throw BypassListDownloadException(
        '${url.host} injoignable (${e.message})',
      );
    } finally {
      _transport = null;
      transport.close();
    }
  }

  Future<List<String>> _resolve() async {
    for (final resolver in resolvers) {
      if (_closed) break;
      final addresses = [
        for (final address in await resolveHostViaUpstream(resolver, url.host))
          if (usableAddress(address.address)) address.address,
      ];
      if (addresses.isNotEmpty) return addresses;
    }
    throw BypassListDownloadException('adresse de ${url.host} introuvable');
  }

  @override
  void close() {
    _closed = true;
    _transport?.close();
    for (final resolver in resolvers) {
      resolver.close();
    }
  }
}
