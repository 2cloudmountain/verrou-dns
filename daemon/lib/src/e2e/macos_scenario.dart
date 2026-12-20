import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';

/// The phases of the macOS checklist (`docs/checklists/macos.md`, decision
/// 012 §9), with the development names. The VPN (E of the checklist) and
/// sleep stay manual.
List<Phase> macPhases(MacE2eOps ops, [MacLayout? layout]) =>
    MacScenario(ops, layout ?? MacLayout(dev: true)).phases();

/// The phases of `verroudns-e2e options` on macOS (decision 020, M12).
List<Phase> macOptionsPhases(MacE2eOps ops, [MacLayout? layout]) =>
    MacScenario(ops, layout ?? MacLayout(dev: true)).optionsPhases();

/// How the macOS snapshot names what it holds (decision 012 §9).
abstract final class MacSnapshotKeys {
  /// `firewallRules`: the anchor (`absente`, `conforme`, `incorrecte`).
  static String anchor(MacLayout layout) => 'ancre ${layout.pfAnchor}';

  /// `firewallRules`: `pf` itself (`activé`, `désactivé`).
  static const pf = 'pf';
  static const pfOn = 'activé';
  static const pfOff = 'désactivé';

  /// `policies`: the two Firefox keys, as `defaults read` prints them on
  /// one line.
  static const firefoxEnterprise = 'Firefox ${FirefoxPolicy.enterpriseKey}';
  static const firefoxDoh = 'Firefox ${FirefoxPolicy.dohKey}';

  /// Expected values once installed.
  static const Map<String, String> expectedPolicies = {
    firefoxEnterprise: '1',
    firefoxDoh: '{ Enabled = 0; Locked = 1; }',
  };
}

/// The macOS checklist, phase by phase.
final class MacScenario extends E2eScenario {
  MacScenario(this.ops, this.layout);

  final MacE2eOps ops;
  final MacLayout layout;

  static const String testDomain = E2eScenario.testDomain;
  static const String controlDomain = E2eScenario.controlDomain;
  static const Duration settleTime = E2eScenario.settleTime;

  /// Set in A when the default resolver already was the loopback.
  static const loopbackBeforeData = 'resolverLoopbackBefore';

  String get engine => layout.label(LaunchdJob.engine);
  String get guardian => layout.label(LaunchdJob.guardian);
  String get anchorKey => MacSnapshotKeys.anchor(layout);

  @override
  String get apiKeyFileName => 'api_key';

  /// The four sockets the engine must hold.
  static const port53Sockets = [
    'TCP 127.0.0.1:53',
    'UDP 127.0.0.1:53',
    'TCP [::1]:53',
    'UDP [::1]:53',
  ];

  /// Mode and owner expected for the installed files (checklist B), as the
  /// start of `stat -f '%Sp %Su:%Sg'`.
  static const expectedModes = {
    'Binaire': '-rwxr-xr-x root:wheel',
    'plist du moteur': '-rw-r--r-- root:wheel',
    'plist du gardien': '-rw-r--r-- root:wheel',
    'Dossier de données': 'drwx--x--x root:',
    'client.token': '-rw-r--r-- root:',
    'logs': 'drwxr-xr-x root:',
  };

  // --- A -------------------------------------------------------------------

  @override
  Future<void> preparation(PhaseContext ctx) async {
    final host = ctx.host;
    ctx.check(
      host.isAdmin,
      'Droits root',
      detail: host.isAdmin
          ? null
          : 'sudo --preserve-env=NEXTDNS_API_KEY ./build/verroudns-e2e run',
    );
    final version = await host.devBinaryVersion();
    ctx
      ..check(
        version != null && version.endsWith('(dev)'),
        'Binaire de développement',
        detail:
            version ??
            'build/verroudns-dev introuvable : dart run tool/build.dart dev',
      )
      ..check(
        (host.environment('NEXTDNS_API_KEY') ?? '').trim().isNotEmpty,
        'Variable NEXTDNS_API_KEY définie',
        detail: (host.environment('NEXTDNS_API_KEY') ?? '').trim().isNotEmpty
            ? null
            : 'sudo efface l’environnement : '
                  'sudo --preserve-env=NEXTDNS_API_KEY …',
      )
      ..check(
        !host.killSwitchExists,
        'Pas de coupe-circuit',
        detail: host.killSwitchExists ? 'rm /tmp/verroudns-killswitch' : null,
      );
    final competing = await ops.competingTools();
    ctx.check(
      competing.isEmpty,
      'Aucun outil NextDNS concurrent',
      detail: competing.join(' ; '),
    );
    final vpns = await ops.connectedVpns();
    ctx.check(
      vpns.isEmpty,
      'Aucun VPN connecté',
      detail: vpns.isEmpty
          ? null
          : '${vpns.join(', ')} : à déconnecter (le VPN est un essai à part, '
                'macos.md section E)',
    );
    final s = await host.snapshot();
    ctx
      ..check(
        !s.anyService,
        'Aucun service ${layout.baseName}',
        detail: s.anyService ? E2eScenario.present(s.services) : null,
      )
      ..check(
        !s.paths.values.any((p) => p),
        'Aucun fichier ${layout.baseName}',
        detail: s.paths.entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(', '),
      )
      ..check(
        s.firewallRules[anchorKey] == 'absente',
        'Ancre ${layout.pfAnchor} absente',
        detail: s.firewallRules[anchorKey],
      )
      ..check(
        s.policies.values.every((v) => v == null),
        'Aucune stratégie Firefox',
        detail: E2eScenario.present({
          for (final MapEntry(:key, :value) in s.policies.entries) key: ?value,
        }),
      );
    final occupant = await host.port53Occupant();
    ctx.check(
      occupant == null,
      'Port 53 libre',
      detail: occupant == null ? null : _port53Hint(occupant),
    );
    final web = await host.httpsError('https://$controlDomain');
    ctx
      ..check(web == null, 'Internet joignable', detail: web)
      ..ok('pf avant l’essai', s.firewallRules[MacSnapshotKeys.pf]);
    if (ops.invokingUser == null) {
      ctx.warn(
        'Compte de l’utilisateur inconnu (SUDO_USER)',
        'les vérifications sans root sont sautées',
      );
    }
    final resolver = await ops.defaultResolver();
    if (_isLoopback(resolver)) {
      ctx
        ..warn(
          'Résolveur par défaut déjà local',
          '${resolver.join(', ')} : un autre DNS local tourne ?',
        )
        ..data[loopbackBeforeData] = 'true';
    }
    for (final a in s.adapters.values) {
      if (a.ipv4.isNotEmpty || (a.ipv6 ?? '').isNotEmpty) {
        ctx.warn(
          'DNS statique sur « ${a.name} »',
          '${_show(a)} : remis tel quel à la fin',
        );
      }
    }
    ctx.before = s;
  }

  // --- B -------------------------------------------------------------------

  @override
  Future<void> installation(PhaseContext ctx) async {
    await install(ctx);
    final modes = await ops.fileModes();
    final wrong = [
      for (final MapEntry(:key, :value) in expectedModes.entries)
        if (!(modes[key] ?? '').startsWith(value))
          '$key : ${modes[key] ?? 'absent'} (attendu $value…)',
    ];
    ctx.check(
      wrong.isEmpty,
      'Droits des fichiers installés',
      detail: wrong.isEmpty ? null : wrong.join(' ; '),
    );
    final status = await ctx.cli(['status']);
    ctx.check(
      status.ok,
      'status répond',
      detail: status.ok ? null : status.tail(),
    );
    final user = ops.invokingUser;
    if (user != null) {
      final asUser = ctx.keep(
        'status (sans root, $user)',
        await ops.runAsUser(layout.commandLink, ['status']),
      );
      ctx.check(asUser.ok, 'status répond sans root', detail: asUser.tail(3));
      final list = ctx.keep(
        'ls du dossier de données ($user)',
        await ops.runAsUser('/bin/ls', [layout.dataDir]),
      );
      ctx.check(
        !list.ok,
        'Dossier de données non listable sans root',
        detail: list.tail(2),
      );
      final token = ctx.keep(
        'cat client.token ($user)',
        await ops.runAsUser('/bin/cat', [layout.dataPaths.clientToken.path]),
      );
      ctx.check(
        token.ok,
        'client.token lisible sans root',
        detail: token.ok ? null : token.tail(2),
      );
    }
    final web = await ctx.host.httpsError('https://$controlDomain');
    ctx.check(
      web == null,
      'Internet joignable à travers VerrouDNS',
      detail: web,
    );
    await noteErrorLogs(ctx);
  }

  // --- C -------------------------------------------------------------------

  @override
  Future<void> blocking(PhaseContext ctx) async {
    await super.blocking(ctx);
    // Through the system resolver, as `dscacheutil` would.
    await ctx.host.flushDnsCache();
    var last = const <String>[];
    final blocked = await ctx.waitUntil(settleTime, () async {
      last = await ctx.host.systemLookup(testDomain);
      return last.every((a) => a == '0.0.0.0');
    });
    ctx.check(
      blocked,
      '$testDomain bloqué par le résolveur du système',
      detail: last.isEmpty ? 'aucune adresse' : last.join(', '),
    );
  }

  // --- D -------------------------------------------------------------------

  @override
  Future<void> bypass(PhaseContext ctx) async {
    final host = ctx.host;
    for (final server in ['1.1.1.1', '8.8.8.8', '9.9.9.9', '94.140.14.14']) {
      final p = await host.queryDns(testDomain, server: server);
      ctx.check(
        p.timedOut,
        'DNS public direct $server bloqué',
        detail: p.describe(),
      );
    }
    for (final server in ['1.1.1.1', '94.140.14.14']) {
      final dot = await host.tcpOpens(server, 853, const Duration(seconds: 3));
      ctx.check(!dot, 'DNS-over-TLS $server:853 bloqué');
    }

    final up = (await host.snapshot()).adapters.values
        .where((a) => a.isUp)
        .toList();
    if (up.isEmpty) {
      ctx.warn('DNS d’un service', 'aucun service actif : essai sauté');
    } else {
      final service = up.first.name;
      ctx.keep(
        'networksetup -setdnsservers $service 1.1.1.1',
        await ops.setServiceDns(service, const ['1.1.1.1']),
      );
      await expectRepaired(ctx, 'DNS de « $service » rétabli', () async {
        final a = (await host.snapshot()).adapters[service];
        return a != null && _isInstalled(a);
      });
    }

    ctx.keep('pfctl -a ${layout.pfAnchor} -F all', await ops.flushAnchor());
    await expectRepaired(
      ctx,
      'Ancre ${layout.pfAnchor} rechargée',
      () async =>
          (await host.snapshot()).firewallRules[anchorKey] == 'conforme',
    );
    ctx.keep('pfctl -d', await ops.disablePf());
    await expectRepaired(
      ctx,
      'pf réactivé',
      () async =>
          (await host.snapshot()).firewallRules[MacSnapshotKeys.pf] ==
          MacSnapshotKeys.pfOn,
    );
    ctx.keep(
      'defaults delete Firefox DNSOverHTTPS',
      await ops.removeFirefoxPolicy(),
    );
    await expectRepaired(
      ctx,
      'Stratégie Firefox remise',
      () async => _policiesProblem(await host.snapshot()) == null,
    );

    ctx.keep(
      'pkill -9 ${layout.executableName}',
      await host.killEngineProcesses(),
    );
    final restarted = await ctx.waitUntil(
      settleTime,
      () async =>
          running(await host.snapshot()) &&
          (await host.queryDns(controlDomain)).resolved,
    );
    ctx.check(restarted, 'Processus tués : services relancés, DNS revenu');

    for (final (label, by) in [
      (engine, 'le gardien'),
      (guardian, 'le moteur'),
    ]) {
      ctx.keep('launchctl bootout $label', await ops.bootoutJob(label));
      await expectRepaired(
        ctx,
        '$label rechargé par $by',
        () async => running(await host.snapshot()),
      );
    }
    ctx
      ..keep('launchctl disable $guardian', await ops.disableJob(guardian))
      ..keep('launchctl bootout $guardian', await ops.bootoutJob(guardian));
    await expectRepaired(
      ctx,
      '$guardian désactivé : réactivé et rechargé',
      () async => running(await host.snapshot()),
    );
    final plist = layout.plistPath(LaunchdJob.guardian);
    ctx.keep('rm $plist', await ops.removeFile(plist));
    await expectRepaired(ctx, 'plist du gardien remis', () async {
      final s = await host.snapshot();
      return s.paths[plist] == true && running(s);
    });

    await lockRefusals(ctx);
  }

  // --- E -------------------------------------------------------------------

  @override
  Future<void> afterReboot(PhaseContext ctx) async {
    final up = await ctx.waitUntil(
      const Duration(minutes: 3),
      () async => (await ctx.host.verroudns(['status'])).ok,
      every: const Duration(seconds: 5),
    );
    ctx.check(up, 'Le moteur répond après le redémarrage');
    await expectServicesRunning(ctx);
    SystemSnapshot? s;
    await ctx.waitUntil(settleTime, () async {
      s = await ctx.host.snapshot();
      return _installedProblems(s!, const []).isEmpty;
    });
    ctx.check(
      s!.firewallRules[anchorKey] == 'conforme' &&
          s!.firewallRules[MacSnapshotKeys.pf] == MacSnapshotKeys.pfOn,
      'Ancre rechargée et pf activé après le redémarrage',
      detail: '${s!.firewallRules}',
    );
    _expectPort53(ctx, s!);
    await expectBlocked(ctx, testDomain);
    // M-8 of bypass.md: the lock survives the restart.
    final lockEnd = DateTime.tryParse(ctx.data[E2eScenario.lockData] ?? '');
    if (lockEnd != null && lockEnd.isAfter(ctx.host.now())) {
      final show = await ctx.cli(['block', 'show', 'test']);
      ctx.check(
        show.ok && show.stdout.contains('Verrou : jusqu'),
        'Verrou toujours là après le redémarrage',
        detail: show.tail(4),
      );
    } else {
      ctx.warn(
        'Verrou après le redémarrage',
        'déjà expiré à la reprise : non vérifié',
      );
    }
  }

  /// mDNSResponder on port 53: macOS serves DNS to a NAT virtual machine
  /// (Tart, UTM...) or to Internet Sharing clients.
  static String _port53Hint(String occupant) => occupant.contains('mDNSRespo')
      ? '$occupant\n'
            'mDNSResponder sert le DNS à une machine virtuelle (Tart…) ou au '
            'partage Internet : arrêter la VM (tart stop) ou le partage, puis '
            'relancer.'
      : occupant;

  // --- After each uninstall ----------------------------------------------

  @override
  Future<void> compareWithBefore(PhaseContext ctx) async {
    await super.compareWithBefore(ctx);
    // The DNS published by DHCP or a VPN are not in the snapshot (they
    // change on their own), but a key left at 127.0.0.1 means no DNS at all.
    var left = const <String>[];
    var resolver = const <String>[];
    final loopbackBefore = ctx.data[loopbackBeforeData] == 'true';
    final clean = await ctx.waitUntil(settleTime, () async {
      final published = await ops.publishedDns();
      left = [
        for (final MapEntry(:key, :value) in published.entries)
          if (value.length == 1 && value.single == '127.0.0.1') key,
      ];
      resolver = await ops.defaultResolver();
      return left.isEmpty && (loopbackBefore || !_isLoopback(resolver));
    });
    ctx.check(
      clean,
      'DNS publiés et résolveur par défaut rendus',
      detail: clean
          ? null
          : [
              if (left.isNotEmpty) 'encore 127.0.0.1 : ${left.join(', ')}',
              'résolveur : ${resolver.isEmpty ? 'aucun' : resolver.join(', ')}',
            ].join(' ; '),
    );
  }

  // --- Installation ----------------------------------------------------------

  @override
  Future<void> install(PhaseContext ctx) async {
    final r = await ctx.cli(['install']);
    ctx.check(r.ok, 'install réussi', detail: r.tail());
    SystemSnapshot? s;
    var resolver = const <String>[];
    await ctx.waitUntil(settleTime, () async {
      s = await ctx.host.snapshot();
      resolver = await ops.defaultResolver();
      return _installedProblems(s!, resolver).isEmpty;
    });
    final snapshot = s!;
    final dns = [
      for (final a in snapshot.adapters.values)
        if (!_isInstalled(a)) '${a.name} : ${_show(a)}',
    ];
    ctx
      ..check(
        dns.isEmpty,
        'DNS de tous les services → 127.0.0.1, ::1',
        detail: dns.isEmpty ? null : dns.join(' ; '),
      )
      ..check(
        _isLoopback(resolver),
        'Résolveur par défaut → DNS local',
        detail: resolver.isEmpty ? 'aucun' : resolver.join(', '),
      )
      ..check(
        snapshot.firewallRules[anchorKey] == 'conforme',
        'Ancre ${layout.pfAnchor} conforme (53 et 853 bloqués)',
        detail: snapshot.firewallRules[anchorKey],
      )
      ..check(
        snapshot.firewallRules[MacSnapshotKeys.pf] == MacSnapshotKeys.pfOn,
        'pf activé',
        detail: snapshot.firewallRules[MacSnapshotKeys.pf],
      );
    final policies = _policiesProblem(snapshot);
    ctx
      ..check(policies == null, 'Stratégie Firefox', detail: policies)
      ..check(
        running(snapshot),
        'Services en marche',
        detail: E2eScenario.present(snapshot.services),
      );
    _expectPort53(ctx, snapshot);
    final probe = await ctx.host.queryDns(controlDomain);
    ctx.check(
      probe.resolved,
      '$controlDomain résolu par 127.0.0.1',
      detail: probe.describe(),
    );
  }

  List<String> _installedProblems(SystemSnapshot s, List<String> resolver) => [
    for (final a in s.adapters.values)
      if (!_isInstalled(a)) a.name,
    if (resolver.isNotEmpty && !_isLoopback(resolver)) 'résolveur',
    if (s.firewallRules[anchorKey] != 'conforme') 'ancre',
    if (s.firewallRules[MacSnapshotKeys.pf] != MacSnapshotKeys.pfOn) 'pf',
    if (_policiesProblem(s) != null) 'Firefox',
    if (!running(s)) 'services',
    if (_port53Problem(s) != null) 'port 53',
  ];

  static bool _isInstalled(AdapterSnapshot a) =>
      a.ipv4 == '127.0.0.1' && a.ipv6 == '::1';

  static String? _policiesProblem(SystemSnapshot s) {
    final wrong = [
      for (final MapEntry(:key, :value)
          in MacSnapshotKeys.expectedPolicies.entries)
        if (s.policies[key] != value)
          '$key = ${s.policies[key] ?? '(absente)'}',
    ];
    return wrong.isEmpty ? null : wrong.join(', ');
  }

  void _expectPort53(PhaseContext ctx, SystemSnapshot s) {
    final problem = _port53Problem(s);
    ctx.check(
      problem == null,
      'Port 53 tenu par ${layout.executableName} (TCP, UDP, v4, v6)',
      detail: problem,
    );
  }

  String? _port53Problem(SystemSnapshot s) =>
      port53Problem(s, port53Sockets, layout.executableName);

  @override
  bool running(SystemSnapshot s) =>
      s.services[engine] == 'running' && s.services[guardian] == 'running';

  static bool _isLoopback(List<String> servers) =>
      servers.isNotEmpty && servers.every(kLoopbackDns.contains);

  static String _show(AdapterSnapshot a) =>
      '${AdapterSnapshot.show(a.ipv4)} / ${AdapterSnapshot.show(a.ipv6)}';
}
