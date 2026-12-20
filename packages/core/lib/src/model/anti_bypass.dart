import 'dart:collection';
import 'dart:convert';

import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/model/domain.dart';

/// Domains the local DNS server always blocks, whatever the mode
/// (`assets/anti_bypass.json`, PLAN §4.4):
/// - iCloud Private Relay (`mask.icloud.com`, `mask-h2.icloud.com`);
/// - `use-application-dns.net`, the canary that turns off Firefox's
///   automatic DoH. It must get NXDOMAIN (decision 004).
final class AntiBypassList {
  AntiBypassList(Iterable<String> domains)
    : domains = Set.unmodifiable(
        SplayTreeSet<String>.of(domains.map(Domains.normalize)),
      );

  factory AntiBypassList.fromJson(JsonMap json) {
    checkSchemaVersion(json, supported: schemaVersion);
    return AntiBypassList(readList<String>(json, 'domains'));
  }

  /// Parses the content of `assets/anti_bypass.json`.
  factory AntiBypassList.parse(String source) =>
      AntiBypassList.fromJson(asJsonMap(jsonDecode(source), 'anti_bypass'));

  static const schemaVersion = 1;

  final Set<String> domains;
}
