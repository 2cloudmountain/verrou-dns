import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

/// An accepted anti-bypass list.
final class BypassList {
  BypassList({required Set<String> domains, required DateTime updatedAt})
    : domains = Set.unmodifiable(domains),
      updatedAt = updatedAt.toUtc();

  /// Normalized domains, exceptions not yet taken out.
  final Set<String> domains;

  /// When it was downloaded.
  final DateTime updatedAt;
}

/// The last accepted list on disk (`bypass-list.json`), written atomically.
/// A cache: when it is missing or damaged, the list is downloaded again.
final class BypassListStore {
  BypassListStore(this.file);

  static const schemaVersion = 1;

  final File file;

  bool get exists => file.existsSync();

  /// The saved list, `null` when there is no file. Throws when the file is
  /// damaged: wrong format, wrong count or too few domains.
  BypassList? load() {
    if (!exists) return null;
    final json = asJsonMap(jsonDecode(file.readAsStringSync()), 'bypassList');
    if (json['schemaVersion'] != schemaVersion) {
      throw const FormatException('bypassList: unknown schemaVersion');
    }
    final updatedAt = switch (json['updatedAt']) {
      final String text => DateTime.tryParse(text),
      _ => null,
    };
    if (updatedAt == null || !updatedAt.isUtc) {
      throw const FormatException('bypassList: invalid "updatedAt"');
    }
    final raw = json['domains'];
    if (raw is! List<Object?>) {
      throw const FormatException('bypassList: invalid "domains"');
    }
    final domains = {
      for (final domain in raw)
        if (domain is String)
          Domains.normalize(domain)
        else
          throw const FormatException('bypassList: invalid domain'),
    };
    if (domains.length != json['domainCount'] ||
        domains.length < kMinBypassListDomains) {
      throw FormatException('bypassList: ${domains.length} domains');
    }
    return BypassList(domains: domains, updatedAt: updatedAt);
  }

  /// Does not create the data directory: during an uninstallation, it must
  /// not come back.
  Future<void> save(BypassList list) async {
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode({
        'schemaVersion': schemaVersion,
        'updatedAt': list.updatedAt.toIso8601String(),
        'domainCount': list.domains.length,
        'domains': [...list.domains],
      }),
      flush: true,
    );
    await temp.rename(file.path);
  }
}
