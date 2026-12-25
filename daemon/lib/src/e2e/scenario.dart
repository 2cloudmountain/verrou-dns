import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';

/// What the Windows and macOS checklists share (decision 012 §3): blocking
/// (C), the three uninstalls (F1–F3), the emergency procedure (G), and the
/// checks they are made of. Each platform adds preparation, installation,
/// bypass attempts and the check after a restart.
abstract base class E2eScenario {
  static const testDomain = 'example.org';
  static const controlDomain = 'example.com';
  static const settleTime = Duration(seconds: 30);
  static const bypassListWait = Duration(seconds: 60);
  static const minBypassListDomains = 10000;
  static const shortLock = Duration(minutes: 3);
  static const lockData = 'lockEnd';

  static final within = 'en moins de ${settleTime.inSeconds} s';
  static final late = 'toujours pas rétabli après ${settleTime.inSeconds} s';

  static final _bypassListLine = RegExp(
    r'^Liste anti-contournement : (\d+) domaines\b(.*)$',
    multiLine: true,
  );

  /// Installs, waits until everything is in place and checks it (B).
  Future<void> install(PhaseContext ctx);

  /// Both services (engine and guardian) are running.
  bool running(SystemSnapshot s);

  Future<void> preparation(PhaseContext ctx);
  Future<void> installation(PhaseContext ctx);
  Future<void> bypass(PhaseContext ctx);
  Future<void> afterReboot(PhaseContext ctx);

  /// The phases of the checklist, in order.
  List<Phase> phases() => [
    Phase('A', 'Préparation (rien n’est modifié)', preparation),
    Phase('B', 'Installation', installation),
    Phase('C', 'Blocage', blocking),
    Phase('D', 'Tentatives de contournement', bypass),
    Phase('E', 'Après redémarrage', afterReboot, rebootBefore: true),
    Phase('F1', 'Désinstallation normale', uninstall),
    Phase('F2', 'Désinstallation forcée avec un verrou', forcedUninstall),
    Phase('F3', 'Coupe-circuit avec un verrou', killSwitch),
    Phase('G', 'Procédure de secours', emergency),
  ];

  /// The phases of `verroudns-e2e options` (decision 020, M12): the lock
  /// options on the real system, then a forced uninstall.
  List<Phase> optionsPhases() => [
    Phase('A', 'Préparation (rien n’est modifié)', preparation),
    Phase('B', 'Installation', installation),
    Phase('L1', 'Verrou « pendant les créneaux » suspendu', slotsSuspended),
    Phase('L2', 'Verrou « pendant les créneaux » en vigueur', slotsInForce),
    Phase('L3', 'Démarrages programmés', scheduledStarts),
    Phase('Z', 'Désinstallation forcée', forcedCleanup),
  ];

  // --- Lock options (decision 020) -----------------------------------------

  static const slotsDomain = 'example.net';
  static const extraDomain = 'example.edu';
  static const scheduledDomain = 'iana.org';
  static const _slotLater = 'slotLater';
  static const _weekdays = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];

  /// `--range` for [length] from [start], in the machine's local time (the
  /// engine's schedule): `fri=18:30-19:30`.
  static String rangeArgument(DateTime start, Duration length) {
    String two(int n) => n.toString().padLeft(2, '0');
    String hhmm(DateTime t) => '${two(t.hour)}:${two(t.minute)}';
    final local = start.toLocal();
    return '${_weekdays[local.weekday - 1]}='
        '${hhmm(local)}-${hhmm(local.add(length))}';
  }

  Future<void> expectResolved(PhaseContext ctx, String name) async {
    await ctx.host.sleep(const Duration(seconds: 5));
    final p = await ctx.host.queryDns(name);
    ctx.check(p.resolved, '$name résolu (pas bloqué)', detail: p.describe());
  }

  Future<String> _show(PhaseContext ctx, String id) async =>
      (await ctx.cli(['block', 'show', id])).stdout;

  void _expectRefused(
    PhaseContext ctx,
    CommandOutcome r,
    String code,
    String label,
  ) => ctx.check(!r.ok && r.text.contains(code), label, detail: r.tail(2));

  /// L1: a lock during the time ranges whose range starts in 3 h is
  /// suspended: the domains stay reachable, the block can be changed, the
  /// lock removed.
  Future<void> slotsSuspended(PhaseContext ctx) async {
    await addTestBlock(ctx);
    final later = rangeArgument(
      ctx.host.now().add(const Duration(hours: 3)),
      const Duration(hours: 1),
    );
    ctx.data[_slotLater] = later;
    final add = await ctx.cli([
      'block',
      'add',
      '--id',
      'creneaux',
      '--name',
      'Créneaux',
      '--domain',
      slotsDomain,
      '--range',
      later,
    ]);
    ctx.check(add.ok, 'Bloc « Créneaux » créé ($later)', detail: add.tail());
    await expectResolved(ctx, slotsDomain);

    final lock = await ctx.cli([
      'lock',
      'add',
      'creneaux',
      '--during-slots',
      '--freeze',
      '2m',
    ]);
    ctx.check(
      lock.ok,
      'Verrou « pendant les créneaux » posé (gel 2 min)',
      detail: lock.tail(),
    );
    final shown = await _show(ctx, 'creneaux');
    ctx.check(
      shown.contains('Suspendu'),
      'Verrou suspendu hors créneau',
      detail: shown,
    );
    await expectResolved(ctx, slotsDomain);

    final added = await ctx.cli([
      'block',
      'update',
      'creneaux',
      '--add-domain',
      extraDomain,
    ]);
    final removed = await ctx.cli([
      'block',
      'update',
      'creneaux',
      '--remove-domain',
      extraDomain,
    ]);
    ctx.check(
      added.ok && removed.ok,
      'Suspendu : domaine ajouté puis retiré',
      detail: '${added.tail(2)} | ${removed.tail(2)}',
    );
    final freeze = await ctx.cli([
      'lock',
      'extend',
      'creneaux',
      '--freeze',
      '0',
    ]);
    ctx.check(freeze.ok, 'Suspendu : gel raccourci', detail: freeze.tail(2));
    final remove = await ctx.cli(['lock', 'remove', 'creneaux']);
    ctx.check(remove.ok, 'Suspendu : verrou retiré', detail: remove.tail(2));
    final after = await _show(ctx, 'creneaux');
    ctx.check(
      after.contains('Verrou : aucun'),
      'Plus de verrou sur « Créneaux »',
      detail: after,
    );
  }

  /// L2: the same lock, then a time range now: the lock is in force, the
  /// block blocked, and only hardening is allowed.
  Future<void> slotsInForce(PhaseContext ctx) async {
    final lock = await ctx.cli([
      'lock',
      'add',
      'creneaux',
      '--during-slots',
      '--freeze',
      '2m',
    ]);
    ctx.check(
      lock.ok,
      'Verrou « pendant les créneaux » reposé',
      detail: lock.tail(),
    );
    final now = ctx.host.now();
    // A dev lock during the time ranges ends 10 min after it starts.
    ctx.data[E2eScenario.lockData] = now
        .add(const Duration(minutes: 10))
        .toIso8601String();
    final widen = await ctx.cli([
      'block',
      'update',
      'creneaux',
      '--range',
      ctx.data[_slotLater] ??
          rangeArgument(
            now.add(const Duration(hours: 3)),
            const Duration(hours: 1),
          ),
      '--range',
      rangeArgument(
        now.subtract(const Duration(minutes: 30)),
        const Duration(hours: 1),
      ),
    ]);
    ctx.check(widen.ok, 'Planning élargi à maintenant', detail: widen.tail());
    await expectBlocked(ctx, slotsDomain);
    final shown = await _show(ctx, 'creneaux');
    ctx.check(
      shown.contains('En vigueur'),
      'Verrou en vigueur pendant le créneau',
      detail: shown,
    );
    _expectRefused(
      ctx,
      await ctx.cli([
        'block',
        'update',
        'creneaux',
        '--remove-domain',
        slotsDomain,
      ]),
      'LOCK_FORBIDS_REMOVAL',
      'En vigueur : retrait d’un domaine refusé',
    );
    _expectRefused(
      ctx,
      await ctx.cli(['lock', 'remove', 'creneaux']),
      'LOCK_IN_FORCE',
      'En vigueur : retrait du verrou refusé',
    );
    _expectRefused(
      ctx,
      await ctx.cli(['lock', 'extend', 'creneaux', '--freeze', '0']),
      'LOCK_FORBIDS_FREEZE_REDUCTION',
      'En vigueur : gel raccourci refusé',
    );
    final longer = await ctx.cli([
      'lock',
      'extend',
      'creneaux',
      '--freeze',
      '1h',
    ]);
    ctx.check(longer.ok, 'En vigueur : gel allongé', detail: longer.tail(2));
    final uninstall = await ctx.cli(['uninstall']);
    ctx.check(
      !uninstall.ok,
      'uninstall refusé pendant le verrou en vigueur',
      detail: uninstall.tail(2),
    );
    await expectServicesRunning(ctx);
  }

  /// L3: a disabled block that enables itself, with a lock that starts at
  /// the same time; a scheduled lock cancelled before its start.
  Future<void> scheduledStarts(PhaseContext ctx) async {
    final at = ctx.host
        .now()
        .add(const Duration(seconds: 70))
        .toUtc()
        .toIso8601String();
    final add = await ctx.cli([
      'block',
      'add',
      '--id',
      'prog',
      '--name',
      'Programmé',
      '--domain',
      scheduledDomain,
      '--disabled',
      '--enable-at',
      at,
    ]);
    ctx.check(
      add.ok,
      'Bloc désactivé, démarrage programmé',
      detail: add.tail(),
    );
    final lock = await ctx.cli([
      'lock',
      'add',
      'prog',
      '--for',
      '3m',
      '--at',
      at,
    ]);
    ctx.check(lock.ok, 'Verrou programmé (3 min)', detail: lock.tail());
    final shown = await _show(ctx, 'prog');
    ctx.check(
      shown.contains('Démarrage programmé') &&
          shown.contains('Verrou programmé'),
      'Démarrage et verrou programmés affichés',
      detail: shown,
    );
    await expectResolved(ctx, scheduledDomain);

    final cancel = await ctx.cli([
      'block',
      'add',
      '--id',
      'annule',
      '--name',
      'Annulé',
      '--domain',
      extraDomain,
    ]);
    final pending = await ctx.cli([
      'lock',
      'add',
      'annule',
      '--for',
      '2m',
      '--at',
      ctx.host.now().add(const Duration(minutes: 5)).toUtc().toIso8601String(),
    ]);
    final cancelled = await ctx.cli(['lock', 'remove', 'annule']);
    ctx.check(
      cancel.ok && pending.ok && cancelled.ok,
      'Verrou programmé annulé avant son début',
      detail: '${pending.tail(2)} | ${cancelled.tail(2)}',
    );

    var last = '';
    final started = await ctx.waitUntil(const Duration(minutes: 3), () async {
      last = await _show(ctx, 'prog');
      return !last.contains('Verrou programmé') &&
          last.contains('Verrou : verrouillé jusqu’au') &&
          !last.contains('État : désactivé');
    }, every: const Duration(seconds: 5));
    ctx.check(
      started,
      'Bloc activé et verrou démarré à l’heure',
      detail: started ? null : last,
    );
    await expectBlocked(ctx, scheduledDomain);
    _expectRefused(
      ctx,
      await ctx.cli(['block', 'update', 'prog', '--disable']),
      'LOCK_FORBIDS_DISABLE',
      'Verrou démarré : désactivation refusée',
    );
  }

  /// Z: forced uninstall (development builds), back to the state before.
  Future<void> forcedCleanup(PhaseContext ctx) async {
    final forced = await ctx.cli(['uninstall', '--force']);
    ctx.check(
      forced.ok && forced.stdout.contains('Désinstallation terminée.'),
      'uninstall --force réussi',
      detail: forced.tail(),
    );
    await compareWithBefore(ctx);
  }

  // --- C -------------------------------------------------------------------

  Future<void> blocking(PhaseContext ctx) async {
    await addTestBlock(ctx);
    final template = await ctx.cli(['block', 'add', '--template', 'youtube']);
    ctx.check(template.ok, 'Bloc YouTube créé', detail: template.tail());
    for (final name in ['youtube.com', 'www.youtube.com']) {
      await expectBlocked(ctx, name);
    }
    final control = await ctx.host.queryDns(controlDomain);
    ctx.check(
      control.resolved,
      '$controlDomain toujours résolu',
      detail: control.describe(),
    );
  }

  // --- End of D: the lock --------------------------------------------------

  /// Short lock, removal refused, `uninstall` refused (end of checklist D).
  Future<void> lockRefusals(PhaseContext ctx) async {
    final lock = await ctx.cli([
      'lock',
      'add',
      'test',
      '--for',
      '${shortLock.inMinutes}m',
      '--text',
      '20',
    ]);
    ctx.check(
      lock.ok,
      'Verrou de ${shortLock.inMinutes} min posé',
      detail: lock.tail(),
    );
    ctx.data[lockData] = ctx.host.now().add(shortLock).toIso8601String();
    final removal = await ctx.cli([
      'block',
      'update',
      'test',
      '--remove-domain',
      testDomain,
    ]);
    ctx.check(
      !removal.ok && removal.text.contains('LOCK_FORBIDS_REMOVAL'),
      'Retrait d’un domaine verrouillé refusé',
      detail: removal.tail(2),
    );
    final uninstall = await ctx.cli(['uninstall']);
    ctx.check(
      !uninstall.ok,
      'uninstall refusé pendant le verrou',
      detail: uninstall.tail(2),
    );
    await expectServicesRunning(ctx);
  }

  // --- F1 ------------------------------------------------------------------

  Future<void> uninstall(PhaseContext ctx) async {
    final end = DateTime.tryParse(ctx.data[lockData] ?? '');
    if (end != null) {
      final wait = end
          .add(const Duration(seconds: 15))
          .difference(ctx.host.now());
      if (wait > Duration.zero) {
        ctx.progress('  … attente de la fin du verrou (${wait.inSeconds} s)');
        await ctx.host.sleep(wait);
      }
    }
    final r = await ctx.cli(['uninstall']);
    ctx
      ..check(
        r.ok && r.stdout.contains('Désinstallation terminée.'),
        'uninstall réussi',
        detail: r.tail(),
      )
      ..check(
        r.stdout.contains('Aucun problème.'),
        'Rapport du moteur : « Aucun problème. »',
        detail: r.stdout.contains('Aucun problème.') ? null : r.tail(10),
      );
    // The archive of this uninstall, as `uninstall` prints it.
    final path = RegExp('Archive des données : (.+)')
        .firstMatch(r.stdout)
        ?.group(1)
        ?.trim();
    final archive = path == null ? null : await ctx.host.archiveEntries(path);
    ctx.check(
      archive != null &&
          archive.isNotEmpty &&
          !archive.contains('api_key') &&
          !archive.contains('api_key.dpapi'),
      'Archive créée, sans clé API',
      detail: archive == null
          ? 'aucune archive annoncée par uninstall (${path ?? '-'})'
          : archive.join(', '),
    );
    await compareWithBefore(ctx);
    await ctx.host.flushDnsCache();
    final lookup = await ctx.host.systemLookup(testDomain);
    ctx.check(
      lookup.any((a) => a != '0.0.0.0'),
      '$testDomain résolu normalement',
      detail: lookup.isEmpty ? 'aucune adresse' : lookup.join(', '),
    );
  }

  // --- F2 ------------------------------------------------------------------

  Future<void> forcedUninstall(PhaseContext ctx) async {
    await install(ctx);
    await addTestBlock(ctx);
    await lockTenMinutes(ctx);
    final refused = await ctx.cli(['uninstall']);
    ctx.check(
      !refused.ok,
      'uninstall refusé (verrou)',
      detail: refused.tail(2),
    );
    final forced = await ctx.cli(['uninstall', '--force']);
    ctx.check(
      forced.ok && forced.stdout.contains('Désinstallation terminée.'),
      'uninstall --force réussi',
      detail: forced.tail(),
    );
    await compareWithBefore(ctx);
  }

  // --- F3 ------------------------------------------------------------------

  Future<void> killSwitch(PhaseContext ctx) async {
    await install(ctx);
    await addTestBlock(ctx);
    await lockTenMinutes(ctx);
    await ctx.host.createKillSwitch();
    try {
      final gone = await ctx.waitUntil(
        settleTime,
        () async => !(await ctx.host.snapshot()).anyService,
      );
      ctx.check(gone, 'Coupe-circuit : services retirés $within');
    } finally {
      await ctx.host.removeKillSwitch();
    }
    final r = await ctx.cli(['uninstall']);
    ctx.check(
      r.ok && r.stdout.contains('Aucun service VerrouDNS'),
      'uninstall ne fait plus que le nettoyage',
      detail: r.tail(),
    );
    await compareWithBefore(ctx);
  }

  // --- G -------------------------------------------------------------------

  Future<void> emergency(PhaseContext ctx) async {
    await install(ctx);
    final rescue = await ctx.host.runRescue(emergencyOnly: true);
    ctx.evidence.save('procedure de secours', rescue.report);
    ctx.check(
      rescue.complete,
      'Procédure de secours complète',
      detail: rescue.complete ? null : firstLines(rescue.report, 12),
    );
    await compareWithBefore(ctx);
  }

  // --- Shared steps --------------------------------------------------------

  Future<void> expectServicesRunning(PhaseContext ctx) async {
    final s = await ctx.host.snapshot();
    ctx.check(
      running(s),
      'Services toujours en marche',
      detail: present(s.services),
    );
  }

  Future<void> addTestBlock(PhaseContext ctx) async {
    final block = await ctx.cli([
      'block',
      'add',
      '--id',
      'test',
      '--name',
      'Essai',
      '--domain',
      testDomain,
    ]);
    ctx.check(block.ok, 'Bloc $testDomain créé', detail: block.tail());
    await expectBlocked(ctx, testDomain);
  }

  /// Waits up to [bypassListWait] for the anti-bypass list to appear in
  /// `verroudns status` with at least [minBypassListDomains] domains and no
  /// `ATTENTION` warning.
  Future<void> expectBypassListReady(
    PhaseContext ctx, {
    CommandOutcome? initial,
  }) async {
    var last = initial;
    final ready = await ctx.waitUntil(bypassListWait, () async {
      if (last != null && last!.ok && hasHealthyBypassList(last!.stdout)) {
        return true;
      }
      last = await ctx.host.verroudns(['status']);
      return last!.ok && hasHealthyBypassList(last!.stdout);
    }, every: const Duration(seconds: 2));
    if (last != null && !identical(last, initial)) {
      ctx.keep('verroudns status (liste)', last!);
    }
    final line = last == null ? null : bypassListStatusLine(last!.stdout);
    ctx.check(
      ready,
      'Liste anti-contournement chargée (≥ $minBypassListDomains domaines)',
      detail: line ?? last?.tail(8),
    );
  }

  /// Extracts the `Liste anti-contournement : …` line from `verroudns status`.
  static String? bypassListStatusLine(String statusStdout) {
    for (final line in statusStdout.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.startsWith('Liste anti-contournement : ')) return trimmed;
    }
    return null;
  }

  /// Whether `verroudns status` reports a loaded anti-bypass list with at
  /// least [minBypassListDomains] domains and no `ATTENTION` warning.
  static bool hasHealthyBypassList(String statusStdout) {
    final match = _bypassListLine.firstMatch(statusStdout);
    if (match == null) return false;
    final count = int.tryParse(match.group(1)!) ?? 0;
    final rest = match.group(2)!;
    return count >= minBypassListDomains && !rest.contains('ATTENTION');
  }

  /// Checks that [name] does not resolve through the system lookup (empty
  /// list) while [controlDomain] still resolves (ruling out an outage).
  Future<void> expectSystemBlocked(
    PhaseContext ctx,
    String name,
    String label, {
    Duration? wait,
  }) async {
    await ctx.host.flushDnsCache();
    var blockedLookup = const <String>[];
    var controlLookup = const <String>[];
    Future<bool> checkOnce() async {
      blockedLookup = await ctx.host.systemLookup(name);
      controlLookup = await ctx.host.systemLookup(controlDomain);
      return blockedLookup.isEmpty && controlLookup.isNotEmpty;
    }

    final ok = wait == null
        ? await checkOnce()
        : await ctx.waitUntil(wait, checkOnce);
    String show(List<String> ips) =>
        ips.isEmpty ? 'aucune adresse' : ips.join(', ');
    ctx.check(
      ok,
      label,
      detail:
          '$name : ${show(blockedLookup)} ; '
          '$controlDomain : ${show(controlLookup)}',
    );
  }

  Future<void> lockTenMinutes(PhaseContext ctx) async {
    final lock = await ctx.cli([
      'lock',
      'add',
      'test',
      '--for',
      '10m',
      '--text',
      '20',
    ]);
    ctx.check(lock.ok, 'Verrou de 10 min posé', detail: lock.tail());
  }

  Future<void> expectBlocked(PhaseContext ctx, String name) async {
    var last = 'pas encore interrogé';
    final blocked = await ctx.waitUntil(settleTime, () async {
      final p = await ctx.host.queryDns(name);
      last = p.describe();
      return p.blocked;
    });
    ctx.check(blocked, '$name bloqué', detail: last);
  }

  /// `state.json*` were deleted and the engine killed: it must come back on
  /// the spare copy, with the lock (decision 024, D7).
  Future<void> expectStateRestored(
    PhaseContext ctx,
    String tag,
    Duration max,
  ) async {
    // Time for the killed engine to be started again: the status of the
    // previous one proves nothing.
    await ctx.host.sleep(const Duration(seconds: 15));
    CommandOutcome? last;
    final back = await ctx.waitUntil(max, () async {
      final status = await ctx.host.verroudns(['status']);
      last = status;
      return status.ok && !status.stdout.contains('DÉGRADÉ');
    });
    ctx.check(
      back,
      '$tag : état repris de la copie de secours',
      detail: last?.tail(),
    );
    await expectBlocked(ctx, testDomain);
    _expectRefused(
      ctx,
      await ctx.cli(['uninstall']),
      'UNINSTALL_FORBIDDEN_BY_LOCK',
      '$tag : verrou toujours en vigueur, uninstall refusé',
    );
  }

  /// The state and its copy are lost: every name gets SERVFAIL (decision
  /// 024, D8).
  Future<void> expectNothingResolves(PhaseContext ctx, String tag) async {
    await ctx.host.flushDnsCache();
    for (final name in [testDomain, controlDomain]) {
      var last = 'pas encore interrogé';
      final cut = await ctx.waitUntil(settleTime, () async {
        final probe = await ctx.host.queryDns(name);
        last = probe.describe();
        return probe.rcode == DnsRcode.servFail;
      });
      ctx.check(cut, '$tag : $name sans réponse (SERVFAIL)', detail: last);
    }
  }

  /// Waits for [repaired] after a bypass attempt, and records the check.
  Future<void> expectRepaired(
    PhaseContext ctx,
    String label,
    Future<bool> Function() repaired,
  ) async {
    final back = await ctx.waitUntil(settleTime, repaired);
    ctx.check(back, '$label $within', detail: back ? null : late);
  }

  Future<void> compareWithBefore(PhaseContext ctx) async {
    final before = ctx.before!;
    var diffs = const <SnapshotDifference>[];
    // The engine needs a moment to restore after the services are gone.
    await ctx.waitUntil(settleTime, () async {
      diffs = diffSnapshots(before, await ctx.host.snapshot());
      return !diffs.any((d) => !d.known);
    });
    for (final d in diffs.where((d) => d.known)) {
      ctx.warn('Écart connu', d.description);
    }
    final fresh = diffs.where((d) => !d.known).map((d) => d.description);
    ctx.check(
      fresh.isEmpty,
      'État identique à la photo d’avant',
      detail: fresh.isEmpty ? null : fresh.join('\n'),
    );
  }

  /// Notes the error logs of the engine (B): shown, never a failure.
  Future<void> noteErrorLogs(PhaseContext ctx) async {
    final logs = await ctx.host.errorLogs();
    if (logs.isEmpty) {
      ctx.ok('Journaux d’erreurs vides');
    } else {
      for (final MapEntry(:key, :value) in logs.entries) {
        ctx
          ..warn('Journal d’erreurs non vide : $key', firstLines(value))
          ..evidence.save('journal $key', value);
      }
    }
  }

  static String present(Map<String, Object?> values) =>
      values.entries.map((e) => '${e.key} : ${e.value ?? 'absent'}').join(', ');

  static String firstLines(String text, [int count = 5]) {
    final lines = text.trim().split('\n');
    return lines.take(count).join(' / ') + (lines.length > count ? ' / …' : '');
  }
}

/// `null` when [s] shows [program] alone on every one of [sockets] (lines
/// `UDP 127.0.0.1:53 : <program> (PID n)`), else what is wrong.
String? port53Problem(SystemSnapshot s, List<String> sockets, String program) {
  final missing = [
    for (final socket in sockets)
      if (!s.port53.any(
        (l) => l.startsWith(socket) && l.contains(': $program '),
      ))
        socket,
  ];
  final others = s.port53.where((l) => !l.contains(': $program '));
  if (missing.isEmpty && others.isEmpty) return null;
  return [
    if (missing.isNotEmpty) 'manquant : ${missing.join(', ')}',
    if (others.isNotEmpty) 'autre programme : ${others.join(', ')}',
  ].join(' ; ');
}

/// Whether `verroudns status` reports a reachable upstream DNS server.
bool isDnsServerReachable(String statusStdout) {
  for (final line in statusStdout.split('\n')) {
    if (!line.contains('Serveur DNS : ')) continue;
    return line.contains('joignable') && !line.contains('INJOIGNABLE');
  }
  return false;
}

/// Every IP address of the upstream DoH servers (Cloudflare and Google).
List<String> upstreamDohAddresses() => [
  ...DohEndpoint.cloudflare().bootstrapIps,
  ...DohEndpoint.google().bootstrapIps,
];
