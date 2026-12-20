import 'dart:collection';

import 'package:meta/meta.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/lock/lock.dart';
import 'package:verroudns_core/src/model/domain.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';

/// A set of domains blocked on a schedule, optionally locked.
///
/// A block is *active* at an instant when it is enabled and its schedule
/// covers that instant (see `isBlockActive` for the trusted-time rules).
@immutable
final class Block {
  /// Validates and normalizes its inputs; throws a [RuleViolationException]
  /// on invalid id, name or domain.
  Block({
    required String id,
    required String name,
    required Iterable<String> domains,
    required this.schedule,
    required this.enabled,
    this.lock,
    this.pendingLock,
    DateTime? enableAt,
  }) : enableAt = enableAt?.toUtc(),
       id = _validateId(id),
       name = _validateName(name),
       domains = Set.unmodifiable(
         SplayTreeSet<String>.of(domains.map(Domains.normalize)),
       );

  factory Block.fromJson(JsonMap json) {
    final lockJson = json['lock'];
    final pendingJson = json['pendingLock'];
    return Block(
      id: readField<String>(json, 'id'),
      name: readField<String>(json, 'name'),
      domains: readList<String>(json, 'domains'),
      schedule: Schedule.fromJson(asJsonMap(json['schedule'], 'schedule')),
      enabled: readField<bool>(json, 'enabled'),
      lock: lockJson == null
          ? null
          : Lock.fromJson(asJsonMap(lockJson, 'block.lock')),
      pendingLock: pendingJson == null
          ? null
          : PendingLock.fromJson(asJsonMap(pendingJson, 'block.pendingLock')),
      enableAt: readOptionalInstant(json, 'enableAt'),
    );
  }

  static const maxNameLength = 80;
  static final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  final String id;
  final String name;

  /// Normalized domains, sorted alphabetically.
  final Set<String> domains;
  final Schedule schedule;
  final bool enabled;

  /// The lock, if any. A block holding a lock is considered locked: expired
  /// locks are removed by `settleLock` before rules are evaluated.
  final Lock? lock;

  /// A lock that starts by itself later, `null` when none. A block has a
  /// lock or a pending lock, never both.
  final PendingLock? pendingLock;

  /// Instant (best-effort time) at which a disabled block enables itself,
  /// once (docs/propositions/options-de-verrou.md §3.3).
  final DateTime? enableAt;

  /// Whether the block holds a lock, in force or not (a mode A lock may be
  /// suspended: see `isLockInForce`).
  bool get isLocked => lock != null;

  /// Copy with some fields replaced. The lock is changed with [withLock],
  /// the pending lock with [withPendingLock]. [enableAt] replaces the
  /// scheduled start; [clearEnableAt] removes it.
  Block copyWith({
    String? name,
    Iterable<String>? domains,
    Schedule? schedule,
    bool? enabled,
    DateTime? enableAt,
    bool clearEnableAt = false,
  }) => Block(
    id: id,
    name: name ?? this.name,
    domains: domains ?? this.domains,
    schedule: schedule ?? this.schedule,
    enabled: enabled ?? this.enabled,
    lock: lock,
    pendingLock: pendingLock,
    enableAt: clearEnableAt ? null : enableAt ?? this.enableAt,
  );

  /// Copy with [lock] set or removed (`null`).
  Block withLock(Lock? lock) => Block(
    id: id,
    name: name,
    domains: domains,
    schedule: schedule,
    enabled: enabled,
    lock: lock,
    pendingLock: pendingLock,
    enableAt: enableAt,
  );

  /// Copy with [pendingLock] set or removed (`null`).
  Block withPendingLock(PendingLock? pendingLock) => Block(
    id: id,
    name: name,
    domains: domains,
    schedule: schedule,
    enabled: enabled,
    lock: lock,
    pendingLock: pendingLock,
    enableAt: enableAt,
  );

  /// With [redactSecrets] (API answers), the exit password hash is replaced
  /// by a marker (see `ExitPolicy.toJson`).
  JsonMap toJson({bool redactSecrets = false}) => {
    'id': id,
    'name': name,
    'domains': domains.toList(),
    'schedule': schedule.toJson(),
    'enabled': enabled,
    'lock': lock?.toJson(redactSecrets: redactSecrets),
    'pendingLock': pendingLock?.toJson(redactSecrets: redactSecrets),
    'enableAt': enableAt == null ? null : writeInstant(enableAt!),
  };

  @override
  bool operator ==(Object other) =>
      other is Block &&
      other.id == id &&
      other.name == name &&
      other.domains.length == domains.length &&
      other.domains.containsAll(domains) &&
      other.schedule == schedule &&
      other.enabled == enabled &&
      other.lock == lock &&
      other.pendingLock == pendingLock &&
      other.enableAt == enableAt;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    Object.hashAll(domains),
    schedule,
    enabled,
    lock,
    pendingLock,
    enableAt,
  );

  @override
  String toString() => 'Block($id, "$name", ${domains.length} domains)';

  static String _validateId(String id) {
    if (!_idPattern.hasMatch(id)) {
      throw RuleViolationException.single(
        ErrorCodes.invalidBlockId,
        'Identifiant de bloc invalide : « $id ».',
      );
    }
    return id;
  }

  static String _validateName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > maxNameLength) {
      throw RuleViolationException.single(
        ErrorCodes.invalidBlockName,
        'Le nom du bloc doit faire entre 1 et $maxNameLength caractères.',
      );
    }
    return trimmed;
  }
}
