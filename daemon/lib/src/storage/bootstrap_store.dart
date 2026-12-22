import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

/// Known IP addresses of the NextDNS hosts (`dns.nextdns.io`,
/// `api.nextdns.io`), refreshed through the DoH tunnel (decision 004). A
/// cache: an unreadable file is ignored, the built-in addresses still work.
final class BootstrapStore {
  BootstrapStore(this.file);

  static const schemaVersion = 1;

  final File file;

  Map<String, List<String>> load() {
    if (!file.existsSync()) return {};
    try {
      return parse(file.readAsStringSync());
    } on Object {
      return {};
    }
  }

  /// The addresses in [text], the content of the file (empty: unreadable).
  static Map<String, List<String>> parse(String text) {
    try {
      final json = asJsonMap(jsonDecode(text), 'bootstrap');
      if (json['schemaVersion'] != schemaVersion) return {};
      final hosts = asJsonMap(json['hosts'], 'hosts');
      return {
        for (final MapEntry(:key, :value) in hosts.entries)
          if (value is List<Object?>) key: [...value.whereType<String>()],
      };
    } on Object {
      return {};
    }
  }

  Future<void> save(Map<String, List<String>> hosts) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ')
          .convert({'schemaVersion': schemaVersion, 'hosts': hosts}),
      flush: true,
    );
    await temp.rename(file.path);
  }
}

/// Most addresses kept per host by [mergeBootstrapAddresses].
const int kMaxBootstrapAddresses = 8;

/// Whether [ip], found by resolving a NextDNS host, may be used to reach it.
///
/// A blocked name resolves to `0.0.0.0` / `::` (or to a block page): if the
/// owner, or anyone with the client token, puts `api.nextdns.io` in a block,
/// NextDNS itself answers the refresh with such addresses. They must never
/// replace working ones, or the engine loses the API for good and stops
/// reconciling (bypass review 2026-12-13).
bool isUsableBootstrapAddress(String ip) {
  final address = InternetAddress.tryParse(ip);
  if (address == null) return false;
  final unspecified = address.rawAddress.every((byte) => byte == 0);
  return !unspecified &&
      !address.isLoopback &&
      !address.isLinkLocal &&
      !address.isMulticast;
}

/// The addresses to keep for a host after a refresh: the usable [fresh]
/// ones first, then the [previous] ones (which may still work if the fresh
/// ones are a block page), at most [kMaxBootstrapAddresses].
List<String> mergeBootstrapAddresses(
  Iterable<String> fresh,
  Iterable<String> previous,
) => {
  ...fresh.where(isUsableBootstrapAddress),
  ...previous.where(isUsableBootstrapAddress),
}.take(kMaxBootstrapAddresses).toList();
