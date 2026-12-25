import 'dart:collection';
import 'dart:convert';

import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/model/domain.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';

/// What a template covers. The UI shows one group per kind.
enum TemplateKind {
  /// Many sites on one theme: the best known ones, never all of them.
  category,

  /// One site or application.
  service;

  /// A missing or unknown kind reads as [service]: an old app must read a
  /// recent engine, and the other way round.
  static TemplateKind fromJson(String? name) =>
      name == category.name ? category : service;
}

/// A ready-made list of domains (`assets/templates/*.json`).
final class BlockTemplate {
  BlockTemplate({
    required this.id,
    required this.name,
    required Iterable<String> domains,
    this.description = '',
    this.kind = TemplateKind.service,
  }) : domains = Set.unmodifiable(
         SplayTreeSet<String>.of(domains.map(Domains.normalize)),
       ) {
    if (this.domains.isEmpty) {
      throw FormatException('Template "$id" has no domain');
    }
  }

  factory BlockTemplate.fromJson(JsonMap json) {
    checkSchemaVersion(json, supported: schemaVersion);
    return BlockTemplate(
      id: readField<String>(json, 'id'),
      name: readField<String>(json, 'name'),
      domains: readList<String>(json, 'domains'),
      description: readField<String?>(json, 'description') ?? '',
      kind: TemplateKind.fromJson(readField<String?>(json, 'kind')),
    );
  }

  /// Parses the content of a template file.
  factory BlockTemplate.parse(String source) =>
      BlockTemplate.fromJson(asJsonMap(jsonDecode(source), 'template'));

  static const schemaVersion = 1;

  final String id;
  final String name;
  final Set<String> domains;

  /// Short French description shown in the UI.
  final String description;

  final TemplateKind kind;

  /// A new block with this template's name and domains.
  Block toBlock({
    required String blockId,
    Schedule schedule = const AlwaysSchedule(),
    bool enabled = true,
  }) => Block(
    id: blockId,
    name: name,
    domains: domains,
    schedule: schedule,
    enabled: enabled,
  );

  JsonMap toJson() => {
    'schemaVersion': schemaVersion,
    'id': id,
    'kind': kind.name,
    'name': name,
    'description': description,
    'domains': domains.toList(),
  };
}
