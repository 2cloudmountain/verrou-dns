import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/winsw.dart';

/// The phases of the Windows checklist (`docs/checklists/windows.md`,
/// decision 012 §3), with the development names.
List<Phase> windowsPhases(WindowsE2eOps ops, [WindowsLayout? layout]) =>
    WindowsScenario(
      ops,
      layout ??
          WindowsLayout(
            programFiles: r'C:\Program Files',
            programData: r'C:\ProgramData',
            dev: true,
          ),
    ).phases();

/// The phases of `verroudns-e2e options` on Windows (decision 020, M12).
List<Phase> windowsOptionsPhases(WindowsE2eOps ops, [WindowsLayout? layout]) =>
    WindowsScenario(
      ops,
      layout ??
          WindowsLayout(
            programFiles: r'C:\Program Files',
            programData: r'C:\ProgramData',
            dev: true,
          ),
    ).optionsPhases();

/// Names of the development installation, and the phases that check them.
final class WindowsScenario extends E2eScenario {
  WindowsScenario(this.ops, this.layout);

  final WindowsE2eOps ops;
  final WindowsLayout layout;

  static const String testDomain = E2eScenario.testDomain;
  static const String controlDomain = E2eScenario.controlDomain;
  static const Duration settleTime = E2eScenario.settleTime;

  String get engine => layout.engineService;
  String get guardian => layout.guardianService;
  String get udpRule => '${layout.baseName}-DNS-UDP';

  @override
  String get apiKeyFileName => 'api_key.dpapi';

  /// Expected policy values, as the snapshot shows them.
  static const expectedPolicies = {
    'Chrome DnsOverHttpsMode': 'off',
    'Edge DnsOverHttpsMode': 'off',
    'Brave DnsOverHttpsMode': 'off',
    'Firefox Enabled': '0',
    'Firefox Locked': '1',
  };

  /// The four sockets the engine must hold (decision 008).
  static const port53Sockets = [
    'TCP 127.0.0.1:53',
    'UDP 127.0.0.1:53',
    'TCP [::1]:53',
    'UDP [::1]:53',
  ];

  // --- A -------------------------------------------------------------------

  @override
  Future<void> preparation(PhaseContext ctx) async {
    final host = ctx.host;
    ctx.check(
      host.isAdmin,
      'Droits administrateur',
      detail: host.isAdmin
          ? null
          : 'PowerShell « Exécuter en tant qu’administrateur »',
    );
    final version = await host.devBinaryVersion();
    ctx
      ..check(
        version != null && version.endsWith('(dev)'),
        'Binaire de développement',
        detail:
            version ??
            r'build\verroudns-dev.exe introuvable : '
                'dart run tool/build.dart dev',
      )
      ..check(
        host.companionFilesPresent,
        'WinSW à côté du binaire',
        detail: host.companionFilesPresent
            ? null
            : r'build\WinSW-x64.exe absent (third_party/winsw/README.md)',
      )
      ..check(
        (host.environment('NEXTDNS_API_KEY') ?? '').trim().isNotEmpty,
        'Variable NEXTDNS_API_KEY définie',
      )
      ..check(
        !host.killSwitchExists,
        'Pas de coupe-circuit',
        detail: host.killSwitchExists
            ? r'supprimer C:\VerrouDNS-dev-killswitch'
            : null,
      );
    final s = await host.snapshot();
    ctx
      ..check(
        !s.anyService,
        'Aucun service VerrouDNS-dev',
        detail: s.anyService ? E2eScenario.present(s.services) : null,
      )
      ..check(
        !s.paths.values.any((p) => p),
        'Aucun dossier VerrouDNS-dev',
        detail: s.paths.entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(', '),
      )
      ..check(
        s.firewallRules.values.every((r) => r == 'absente'),
        'Aucune règle du pare-feu VerrouDNS-dev',
      )
      ..check(
        s.policies.values.every((v) => v == null),
        'Aucune stratégie DNS-over-HTTPS des navigateurs',
        detail: E2eScenario.present({
          for (final MapEntry(:key, :value) in s.policies.entries) key: ?value,
        }),
      );
    final occupant = await host.port53Occupant();
    ctx.check(occupant == null, 'Port 53 libre', detail: occupant);
    final web = await host.httpsError('https://$controlDomain');
    ctx.check(web == null, 'Internet joignable', detail: web);
    for (final a in s.adapters.values) {
      if (a.ipv4.isNotEmpty || (a.ipv6 ?? '').isNotEmpty) {
        ctx.warn(
          'DNS statique sur « ${a.name} »',
          'IPv4 ${AdapterSnapshot.show(a.ipv4)}, '
              'IPv6 ${AdapterSnapshot.show(a.ipv6)} : remis tel quel à la fin',
        );
      }
    }
    ctx.before = s;
  }

  // --- B -------------------------------------------------------------------

  @override
  Future<void> installation(PhaseContext ctx) async {
    await install(ctx);
    for (final service in [engine, guardian]) {
      final sddl = await ops.serviceSecurity(service);
      final dacl = sddl == null ? null : _dacl(sddl);
      ctx.check(
        dacl == kServiceSddl,
        'Droits du service $service (SDDL)',
        detail: dacl == kServiceSddl ? null : 'lu : ${sddl ?? 'illisible'}',
      );
    }
    final status = await ctx.cli(['status']);
    ctx.check(
      status.ok,
      'status répond',
      detail: status.ok ? null : status.tail(),
    );
    final web = await ctx.host.httpsError('https://$controlDomain');
    ctx.check(
      web == null,
      'Internet joignable à travers VerrouDNS',
      detail: web,
    );
    await noteErrorLogs(ctx);
  }

  // --- D -------------------------------------------------------------------

  @override
  Future<void> bypass(PhaseContext ctx) async {
    final host = ctx.host;
    for (final server in ['1.1.1.1', '8.8.8.8', '9.9.9.9']) {
      final p = await host.queryDns(testDomain, server: server);
      ctx.check(
        p.timedOut,
        'DNS public direct $server bloqué',
        detail: p.describe(),
      );
    }
    final dot = await host.tcpOpens('1.1.1.1', 853, const Duration(seconds: 3));
    ctx.check(!dot, 'DNS-over-TLS 1.1.1.1:853 bloqué');

    final up = (await host.snapshot()).adapters.entries
        .where((e) => e.value.isUp)
        .toList();
    if (up.isEmpty) {
      ctx.warn('DNS d’une carte', 'aucune carte active : essai sauté');
    } else {
      final MapEntry(key: guid, value: adapter) = up.first;
      ctx.keep(
        'Set-DnsClientServerAddress ${adapter.name}',
        await ops.setAdapterDns(adapter.name, '1.1.1.1'),
      );
      await expectRepaired(
        ctx,
        'DNS de « ${adapter.name} » rétabli',
        () async => (await host.snapshot()).adapters[guid]?.ipv4 == '127.0.0.1',
      );
    }

    ctx.keep(
      'Disable-NetFirewallRule $udpRule',
      await ops.disableFirewallRule(udpRule),
    );
    await expectRepaired(
      ctx,
      'Règle $udpRule rétablie',
      () async => (await host.snapshot()).firewallRules[udpRule] == 'conforme',
    );
    ctx.keep('Remove-ItemProperty Chrome', await ops.removeChromePolicy());
    await expectRepaired(
      ctx,
      'Stratégie Chrome rétablie',
      () async =>
          (await host.snapshot()).policies['Chrome DnsOverHttpsMode'] == 'off',
    );

    for (final args in [
      ['stop', engine],
      ['stop', guardian],
      ['delete', engine],
      ['config', engine, 'start=', 'disabled'],
    ]) {
      final r = ctx.keep(
        'sc ${args.join(' ')}',
        await ops.serviceControl(args),
      );
      ctx.check(!r.ok, 'sc ${args.join(' ')} refusé', detail: r.tail(2));
    }
    await expectServicesRunning(ctx);

    ctx.keep('taskkill verroudns.exe', await host.killEngineProcesses());
    final restarted = await ctx.waitUntil(
      settleTime,
      () async =>
          running(await host.snapshot()) &&
          (await host.queryDns(controlDomain)).resolved,
    );
    ctx.check(restarted, 'Processus tués : services relancés, DNS revenu');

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
    _expectPort53(ctx, await ctx.host.snapshot());
    await expectBlocked(ctx, testDomain);
  }

  // --- Installation ----------------------------------------------------------

  @override
  Future<void> install(PhaseContext ctx) async {
    final r = await ctx.cli(['install']);
    ctx.check(r.ok, 'install réussi', detail: r.tail());
    SystemSnapshot? s;
    await ctx.waitUntil(settleTime, () async {
      s = await ctx.host.snapshot();
      return _installedProblems(s!).isEmpty;
    });
    final snapshot = s!;
    final dns = [
      for (final a in snapshot.adapters.values)
        if (a.ipv4 != '127.0.0.1' || (a.ipv6 != null && a.ipv6 != '::1'))
          '${a.name} : ${_show(a)}',
    ];
    ctx.check(
      dns.isEmpty,
      'DNS de toutes les cartes → 127.0.0.1 / ::1',
      detail: dns.isEmpty ? null : dns.join(' ; '),
    );
    final rules = snapshot.firewallRules.entries.where(
      (e) => e.value != 'conforme',
    );
    ctx.check(
      rules.isEmpty,
      'Règles du pare-feu conformes',
      detail: rules.map((e) => '${e.key} ${e.value}').join(', '),
    );
    final policies = [
      for (final MapEntry(:key, :value) in expectedPolicies.entries)
        if (snapshot.policies[key] != value)
          '$key = ${snapshot.policies[key] ?? '(absente)'}',
    ];
    ctx
      ..check(
        policies.isEmpty,
        'Stratégies des navigateurs',
        detail: policies.isEmpty ? null : policies.join(', '),
      )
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

  List<String> _installedProblems(SystemSnapshot s) => [
    for (final a in s.adapters.values)
      if (a.ipv4 != '127.0.0.1' || (a.ipv6 != null && a.ipv6 != '::1')) a.name,
    for (final MapEntry(:key, :value) in s.firewallRules.entries)
      if (value != 'conforme') key,
    for (final MapEntry(:key, :value) in expectedPolicies.entries)
      if (s.policies[key] != value) key,
    if (!running(s)) 'services',
    if (_port53Problem(s) != null) 'port 53',
  ];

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

  static String _show(AdapterSnapshot a) =>
      '${AdapterSnapshot.show(a.ipv4)} / ${AdapterSnapshot.show(a.ipv6)}';

  static String _dacl(String sddl) {
    final start = sddl.indexOf('D:');
    if (start < 0) return sddl.trim();
    final end = sddl.indexOf('S:', start);
    return (end < 0 ? sddl.substring(start) : sddl.substring(start, end))
        .trim();
  }
}
