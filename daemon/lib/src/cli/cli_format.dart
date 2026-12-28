import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/cli/update_command.dart';

// French text output of the CLI, and parsing of its schedule and duration
// arguments (decision 006 §7).

const Map<Weekday, String> _dayNames = {
  Weekday.monday: 'lun',
  Weekday.tuesday: 'mar',
  Weekday.wednesday: 'mer',
  Weekday.thursday: 'jeu',
  Weekday.friday: 'ven',
  Weekday.saturday: 'sam',
  Weekday.sunday: 'dim',
};

/// `02/12 15:04:05`, in the machine's local time (display only).
String formatInstant(DateTime instant) {
  final local = instant.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.day)}/${two(local.month)}/${local.year} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

String formatDuration(Duration d) {
  if (d.inSeconds < 60) return '${d.inSeconds} s';
  if (d.inMinutes < 120 || d.inSeconds % 3600 != 0) {
    return d.inSeconds % 60 == 0
        ? '${d.inMinutes} min'
        : '${d.inMinutes} min ${d.inSeconds % 60} s';
  }
  return '${d.inHours} h';
}

String formatSchedule(Schedule schedule) => switch (schedule) {
  AlwaysSchedule() => 'toujours',
  WeeklySchedule(:final days) =>
    days.isEmpty
        ? 'jamais'
        : [
            for (final day in Weekday.values)
              if (days[day] case final ranges? when ranges.isNotEmpty)
                '${_dayNames[day]} ${ranges.join(', ')}',
          ].join(' ; '),
};

const Map<EngineMode, String> _modeLabels = {
  EngineMode.normal: 'normal',
  EngineMode.degraded:
      'DÉGRADÉ (état et copie perdus : Internet coupé, lecture seule)',
  EngineMode.unknown: 'inconnu (moteur d’une autre version que cette commande)',
};

String formatStatus(EngineStatus s) {
  final trusted = s.trustedTime == null
      ? 'pas d’heure fiable : les verrous ne peuvent pas expirer'
      : 'heure fiable';
  final dns = [
    ?s.dnsServer,
    if (s.dnsReachable)
      'joignable'
    else
      'INJOIGNABLE depuis ${formatInstant(s.dnsFailingSince ?? s.now)}',
  ].join(' ');
  final systemError = s.systemError == null
      ? ''
      : ' — ERREUR : ${s.systemError}';
  final degradedSince = s.degradedSince == null
      ? 'heure fiable pas encore reçue'
      : formatInstant(s.degradedSince!);
  final blocks =
      '${s.blockCount} (${s.activeBlockCount} actif(s), '
      '${s.lockedBlockCount} verrouillé(s))';
  final version = s.build > 0 ? '${s.version}+${s.build}' : s.version;
  return [
    'VerrouDNS $version (${s.buildMode}) — mode : ${_modeLabels[s.mode]}',
    'Heure : ${formatInstant(s.now)} ($trusted)',
    'Serveur DNS : $dns',
    if (s.bypassList case final list?)
      'Liste anti-contournement : ${formatBypassList(list)}',
    'Système : ${s.systemAdapter}$systemError',
    'Blocs : $blocks',
    if (s.mode == EngineMode.degraded) 'Mode dégradé depuis : $degradedSince',
    if (s.uninstalling) 'DÉSINSTALLATION EN COURS',
    if (s.pendingUpdate case final pending?)
      formatPendingUpdate(pending, s.lockedBlockCount > 0),
  ].join('\n');
}

/// `15458 domaines, du 22/12/2026 10:00:00`, and the warning if any.
String formatBypassList(BypassListStatus list) => [
  if (list.updatedAt case final updatedAt?)
    '${list.domainCount} domaines, du ${formatInstant(updatedAt)}'
  else
    'absente',
  if (list.warning case final warning?) 'ATTENTION : $warning',
].join(' — ');

String formatVpn(VpnView view) => [
  'VPN autorisé : ${view.current.name}',
  if (view.pending case final pending?) _formatPendingVpn(pending),
  'Choix : ${[for (final c in view.choices) '${c.id} (${c.name})'].join(', ')}',
].join('\n');

String _formatPendingVpn(PendingVpnView pending) {
  final when = switch (pending.readyAt) {
    null => 'délai lancé dès l’heure fiable',
    final at => 'effet au plus tard le ${formatInstant(at)}',
  };
  return 'Changement en attente : ${pending.vpn.name}, $when '
      '(« verroudns vpn cancel » pour l’annuler)';
}

/// « verrouillé jusqu’au … » (mode B) or « verrouillé pendant les créneaux »
/// (mode A).
String formatLockTerm(Lock lock) {
  final until = lock.until;
  if (!lock.isDuringSlots) {
    return 'verrouillé jusqu’au ${formatInstant(until!)}';
  }
  return [
    'verrouillé pendant les créneaux',
    if (lock.freezeBefore > Duration.zero)
      'gel ${formatLockDuration(lock.freezeBefore)} avant',
    if (until != null) 'fin le ${formatInstant(until)}',
  ].join(', ');
}

String formatBlockLine(BlockView view) {
  final b = view.block;
  final lock = b.lock;
  return [
    b.id,
    '« ${b.name} »',
    if (!b.enabled)
      '[désactivé]'
    else if (view.active)
      '[actif]'
    else
      '[inactif]',
    if (lock != null) '[${formatLockTerm(lock)}]',
    '${b.domains.length} domaine(s)',
    formatSchedule(b.schedule),
  ].join('  ');
}

String formatBlock(BlockView view) {
  final b = view.block;
  final lock = b.lock;
  final lines = <String>[
    'Bloc ${b.id} — « ${b.name} »',
    'État : ${!b.enabled
        ? 'désactivé'
        : view.active
        ? 'actif maintenant'
        : 'inactif maintenant'}',
    'Planning : ${formatSchedule(b.schedule)}',
    if (view.nextTransitionAt != null)
      'Prochain changement : ${formatInstant(view.nextTransitionAt!)}',
    if (b.enableAt case final at?) 'Démarrage programmé : ${formatInstant(at)}',
    if (b.pendingLock case final pending?) ...[
      'Verrou programmé : à partir du ${formatInstant(pending.startsAt)}',
      '  ${formatLockTerm(pending.lock)}',
      '  Sortie de secours : ${_formatExit(pending.lock.exitPolicy)}',
    ] else if (lock == null)
      'Verrou : aucun'
    else ...[
      'Verrou : ${formatLockTerm(lock)}',
      if (lock.isDuringSlots) _formatPhase(view),
      '  Sortie de secours : ${_formatExit(lock.exitPolicy)}',
      if (lock.exitState case CountdownRunning(:final endsAt))
        '  Compte à rebours de sortie en cours : fin ${formatInstant(endsAt)}',
    ],
    'Domaines (${b.domains.length}) :',
    for (final domain in b.domains) '  $domain',
  ];
  return lines.join('\n');
}

String _formatPhase(BlockView view) {
  final state = view.lockInForce ? 'En vigueur' : 'Suspendu (modifiable)';
  final change = view.lockPhaseChangeAt;
  return change == null
      ? '  $state'
      : '  $state jusqu’au ${formatInstant(change)}';
}

String _formatExit(ExitPolicy policy) {
  final parts = [
    if (policy.password != null) 'mot de passe du tiers',
    if (policy.randomTextLength case final length?)
      'texte de $length caractères',
    if (policy.countdown case final countdown?)
      'compte à rebours de ${formatDuration(countdown)}',
  ];
  return parts.isEmpty ? 'aucune (attendre la fin)' : parts.join(' puis ');
}

/// The templates, one group per kind.
String formatTemplates(List<BlockTemplate> templates) {
  final out = StringBuffer();
  for (final (kind, title) in const [
    (TemplateKind.category, 'Catégories (sites les plus connus) :'),
    (TemplateKind.service, 'Sites et applications :'),
  ]) {
    final group = templates.where((t) => t.kind == kind);
    if (group.isEmpty) continue;
    out.writeln(title);
    for (final template in group) {
      out.writeln('  ${formatTemplate(template)}');
    }
  }
  return out.toString();
}

String formatTemplate(BlockTemplate t) =>
    '${t.id}  « ${t.name} »  ${t.domains.length} domaine(s)'
    '${t.description.isEmpty ? '' : ' — ${t.description}'}';

/// `10m`, `2h`, `1d`, `30s`.
Duration parseDuration(String raw) {
  final match = RegExp(r'^(\d+)\s*([smhdj])$').firstMatch(raw.trim());
  if (match == null) {
    throw FormatException(
      'durée invalide « $raw » (exemples : 30s, 10m, 2h, 1d)',
    );
  }
  final value = int.parse(match.group(1)!);
  return switch (match.group(2)!) {
    's' => Duration(seconds: value),
    'm' => Duration(minutes: value),
    'h' => Duration(hours: value),
    _ => Duration(days: value),
  };
}

/// An ISO 8601 instant with an explicit offset or `Z`.
DateTime parseInstant(String raw) {
  final parsed = DateTime.tryParse(raw.trim());
  final explicit = RegExp(r'(Z|[+-]\d{2}:?\d{2})$').hasMatch(raw.trim());
  if (parsed == null || !explicit) {
    throw FormatException(
      'date invalide « $raw » : format ISO 8601 avec fuseau attendu, '
      'par exemple 2026-12-02T18:30:00+01:00',
    );
  }
  return parsed.toUtc();
}

/// Builds a weekly schedule from `--range` values such as
/// `mon-fri=09:00-17:00` or `sat,sun=22:00-02:00`.
WeeklySchedule parseRanges(Iterable<String> values) {
  final days = <Weekday, List<TimeRange>>{};
  for (final value in values) {
    final parts = value.split('=');
    if (parts.length != 2) {
      throw FormatException(
        'plage invalide « $value » (exemple : mon-fri=09:00-17:00)',
      );
    }
    final times = parts[1].split('-');
    if (times.length != 2) {
      throw FormatException(
        'horaires invalides « ${parts[1]} » (exemple : 09:00-17:00)',
      );
    }
    final range = TimeRange.parse(times[0].trim(), times[1].trim());
    for (final day in _parseDays(parts[0])) {
      (days[day] ??= []).add(range);
    }
  }
  return WeeklySchedule(days);
}

List<Weekday> _parseDays(String spec) {
  Weekday day(String key) {
    for (final d in Weekday.values) {
      if (d.jsonKey == key.trim().toLowerCase()) return d;
    }
    throw FormatException(
      'jour invalide « $key » (mon, tue, wed, thu, fri, sat, sun)',
    );
  }

  List<Weekday> interval(String item) {
    final bounds = item.split('-');
    if (bounds.length != 2) {
      throw FormatException('intervalle de jours invalide « $item »');
    }
    final from = day(bounds[0]);
    final to = day(bounds[1]);
    if (to.index < from.index) {
      throw FormatException('intervalle de jours inversé « $item »');
    }
    return Weekday.values.sublist(from.index, to.index + 1);
  }

  return [
    for (final item in spec.split(','))
      if (item.contains('-')) ...interval(item) else day(item),
  ];
}

/// What an import did, or would do, for each block of [bundle].
String formatImport(BlockExportBundle bundle, BlockImportResult result) {
  final (added, skipped) = (result.addedCount, result.skippedCount);
  return [
    if (result.dryRun) 'Simulation : rien n’est modifié.',
    if (result.items.isEmpty) 'Aucun bloc dans cet export.',
    for (final (i, item) in result.items.indexed)
      _formatImportItem(item, bundle.blocks.elementAtOrNull(i)),
    if (result.items.isNotEmpty)
      '$added bloc(s) ajouté(s), $skipped déjà présent(s).',
    if (added > 0) _importReminder,
  ].join('\n');
}

const _importReminder =
    'Un bloc importé n’est jamais verrouillé ; les blocs existants ne '
    'changent pas.';

String _formatImportItem(BlockImportItem item, ExportedBlock? block) {
  final name = '« ${item.name} »';
  final content = [
    if (block != null) ...[
      '${block.domains.length} domaine(s)',
      formatSchedule(block.schedule),
      if (!block.enabled) 'désactivé',
    ],
  ].join(', ');
  return switch (item.action) {
    BlockImportAction.added => '  + $name : ajouté (${item.blockId}), $content',
    BlockImportAction.renamed =>
      '  + $name : ajouté sous le nom « ${item.blockName} » '
          '(${item.blockId}), un autre bloc porte déjà ce nom ; $content',
    BlockImportAction.skipped =>
      '  = $name : déjà présent (${item.blockId}), rien à ajouter',
    BlockImportAction.unknown =>
      '  ? $name : voir « verroudns block show ${item.blockId} »',
  };
}
