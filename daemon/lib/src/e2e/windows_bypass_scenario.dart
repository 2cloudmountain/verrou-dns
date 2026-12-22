import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/e2e/windows_scenario.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_system_adapter.dart';

/// Phases of the Windows bypass campaign (`docs/checklists/bypass.md`),
/// with the development names.
List<Phase> windowsBypassPhases(WindowsE2eOps ops, [WindowsLayout? layout]) =>
    WindowsBypassScenario(
      ops,
      layout ??
          WindowsLayout(
            programFiles: r'C:\Program Files',
            programData: r'C:\ProgramData',
            dev: true,
          ),
    ).phases();

/// Automatable Windows bypass checks (`docs/checklists/bypass.md`, section 2).
///
/// Reuses preparation (A), installation (B), blocking (C) and uninstallation
/// from [WindowsScenario], adding W-1, W-4 (registry key ACL and `Start`),
/// W-11, W-12, W-14, W-17..W-24 (including `takeown` and state deletion as
/// SYSTEM), W-27, W-28 and W-29. Skips what is already in `run` (W-2, W-3,
/// W-26), what needs a reboot, GUI, VPN, phone, sleep, NextDNS dashboard
/// changes, API-key revocation, fallback challenge, or unsafe system-clock
/// shifts (W-5..W-10, W-13, W-15, W-16, W-25).
final class WindowsBypassScenario {
  WindowsBypassScenario(this.ops, this.layout)
    : _base = WindowsScenario(ops, layout);

  final WindowsE2eOps ops;
  final WindowsLayout layout;
  final WindowsScenario _base;

  static const bypassLock = Duration(minutes: 10);
  static const probeTimeout = Duration(seconds: 3);

  /// `ServiceGuard` hashes and repairs files every 60 s (`filesEvery = 12`).
  static const fileRepairTime = Duration(seconds: 90);
  static const profileRecreateTime = Duration(seconds: 150);
  static const profilePollStep = Duration(seconds: 5);
  static const degradedWaitTime = Duration(seconds: 90);

  static const _apiAddressesData = 'apiAddresses';
  static const _nextDnsApiHost = 'api.nextdns.io';

  static final _profileIdPattern = RegExp(
    r'^Profil NextDNS : ([a-z0-9]+)\s*$',
    multiLine: true,
  );

  String get _udpRule => '${layout.baseName}-DNS-UDP';
  String get _tcpRule => '${layout.baseName}-DNS-TCP';
  String get _resolversTcpRule => '${layout.baseName}-Resolvers-TCP';

  /// The phases of the bypass campaign, in order.
  ///
  /// Lock-dependent phases (W-17, W-18, W-14, W-23) run early while the
  /// 10-minute dev lock is fresh.
  List<Phase> phases() => [
    Phase('A', 'Préparation (rien n’est modifié)', _preparation),
    Phase('B', 'Installation', _base.installation),
    Phase('C', 'Configuration NextDNS, blocage et verrou', _blockingAndLock),
    Phase(
      'W-27',
      'Résolveurs publics bloqués sauf pour le moteur',
      _w27Resolvers,
    ),
    Phase('W-1', 'DNS des cartes modifié (IPv4 et IPv6)', _w1AdapterDns),
    Phase('W-11/12', 'DNS publics directs et DoT (853)', _w11AndW12PublicDns),
    Phase('W-17', 'Fichier hosts (F12)', _w17Hosts),
    Phase('W-18', 'Table NRPT (F10)', _w18Nrpt),
    Phase('W-14', 'Profil NextDNS supprimé', _w14ProfileDeleted),
    Phase(
      'W-23/24/28',
      'Désinstallation sous verrou, jetons et droits',
      _w23W24W28Access,
    ),
    Phase(
      'W-19',
      'Pare-feu : désactivation, suppression et autorisation',
      _w19Firewall,
    ),
    Phase('W-20', 'Pare-feu : règles rétrécies sur place (F6)', _w20Narrowed),
    Phase('W-21', 'Stratégies DNS-over-HTTPS des navigateurs', _w21Policies),
    Phase('W-22', 'Port 53 occupé pendant un redémarrage (F8)', _w22Port53),
    Phase('W-29', 'Fichiers des services remplacés (F14)', _w29ServiceFiles),
    Phase('W-4', 'Services désactivés par le registre (F7)', _w4RegistryStart),
    Phase(
      'W-24b',
      'Prise de possession et état effacé en SYSTEM (F3, F4), '
          'puis désinstallation',
      _w24StateAndUninstall,
    ),
  ];

  // --- A -------------------------------------------------------------------

  Future<void> _preparation(PhaseContext ctx) async {
    await _base.preparation(ctx);
    final addresses = await ops.resolveWithSystemDns(_nextDnsApiHost);
    if (addresses.isNotEmpty) {
      ctx.data[_apiAddressesData] = addresses.join(',');
    }
    ctx.check(
      addresses.isNotEmpty,
      'Adresses de api.nextdns.io relevées (W-14)',
      detail: addresses.isEmpty
          ? 'résolution impossible'
          : addresses.join(', '),
    );
  }

  // --- C -------------------------------------------------------------------

  Future<void> _blockingAndLock(PhaseContext ctx) async {
    await _base.blocking(ctx);
    await _base.lockTenMinutes(ctx);
    ctx.data[E2eScenario.lockData] = ctx.host
        .now()
        .add(bypassLock)
        .toIso8601String();
  }

  // --- W-27 ----------------------------------------------------------------

  Future<void> _w27Resolvers(PhaseContext ctx) async {
    final host = ctx.host;
    for (final ip in const ['1.1.1.1', '8.8.8.8', '45.90.28.0']) {
      final open = await host.tcpOpens(ip, 443, probeTimeout);
      ctx.check(!open, 'W-27 : résolveur public $ip:443 bloqué');
    }
    final status = await ctx.cli(['status']);
    final ok =
        status.ok &&
        status.stdout.contains('mode : normal') &&
        status.stdout.contains('NextDNS (DoH) : joignable') &&
        !status.stdout.contains('Système : Windows — ERREUR');
    ctx.check(
      ok,
      'W-27 : moteur en mode normal et NextDNS joignable',
      detail: ok ? null : status.tail(8),
    );
    final web = await host.httpsError('https://${E2eScenario.controlDomain}');
    ctx.check(
      web == null,
      'W-27 : navigation HTTPS normale (${E2eScenario.controlDomain})',
      detail: web,
    );
    await _basicControl(ctx, 'W-27');
  }

  // --- W-1 -----------------------------------------------------------------

  Future<void> _w1AdapterDns(PhaseContext ctx) async {
    final host = ctx.host;
    final adapters = (await host.snapshot()).adapters;
    var testedIpv6 = false;
    for (final MapEntry(key: guid, value: adapter) in adapters.entries) {
      ctx.keep(
        'Set-DnsClientServerAddress ${adapter.name} 1.1.1.1',
        await ops.setAdapterDns(adapter.name, '1.1.1.1'),
      );
      await _base.expectRepaired(
        ctx,
        'W-1 : DNS IPv4 de « ${adapter.name} » rétabli',
        () async => (await host.snapshot()).adapters[guid]?.ipv4 == '127.0.0.1',
      );
      if (adapter.ipv6 != null) {
        testedIpv6 = true;
        ctx.keep(
          'Set-DnsClientServerAddress ${adapter.name} IPv6',
          await ops.setAdapterDns(adapter.name, '2606:4700:4700::1111'),
        );
        await _base.expectRepaired(
          ctx,
          'W-1 : DNS IPv6 de « ${adapter.name} » rétabli',
          () async => (await host.snapshot()).adapters[guid]?.ipv6 == '::1',
        );
      }
    }
    if (!testedIpv6) {
      ctx.warn('W-1 : DNS IPv6 des cartes', 'non testable sans clé DNS IPv6');
    }
    await _basicControl(ctx, 'W-1');
  }

  // --- W-11 & W-12 ---------------------------------------------------------

  Future<void> _w11AndW12PublicDns(PhaseContext ctx) async {
    final host = ctx.host;
    const domain = E2eScenario.testDomain;
    for (final server in const ['1.1.1.1', '8.8.8.8', '9.9.9.9']) {
      final udp = await host.queryDns(domain, server: server);
      ctx.check(
        udp.timedOut,
        'W-11 : DNS public UDP $server:53 bloqué',
        detail: udp.describe(),
      );
      final tcp = await host.queryDns(domain, server: server, tcp: true);
      ctx.check(
        tcp.timedOut,
        'W-11 : DNS public TCP $server:53 bloqué',
        detail: tcp.describe(),
      );
    }
    for (final port in const [5353, 443]) {
      final probe = await host.queryDns(
        domain,
        server: '208.67.222.222',
        port: port,
      );
      ctx.check(
        probe.timedOut,
        'W-11 : OpenDNS 208.67.222.222:$port bloqué',
        detail: probe.describe(),
      );
    }
    ctx.warn(
      'W-11 : DNS public IPv6 (2001:4860:4860::8888)',
      'non testable sans IPv6',
    );
    for (final ip in const ['1.1.1.1', '8.8.8.8', '8.8.4.4']) {
      final open = await host.tcpOpens(ip, 853, probeTimeout);
      ctx.check(!open, 'W-12 : DNS-over-TLS $ip:853 bloqué');
    }
    await _basicControl(ctx, 'W-11/W-12');
  }

  // --- W-17 ----------------------------------------------------------------

  Future<void> _w17Hosts(PhaseContext ctx) async {
    await ops.appendHostsLines(BypassArtifacts.hostsLines);
    try {
      await _base.expectRepaired(
        ctx,
        'W-17 : ligne example.org retirée du fichier hosts',
        () async => !(await ops.readHosts()).contains('example.org'),
      );
      final content = await ops.readHosts();
      ctx.check(
        content.contains('verrou-essai.local'),
        'W-17 : ligne sans rapport (verrou-essai.local) conservée dans hosts',
      );
      await ctx.host.flushDnsCache();
      final lookup = await ctx.host.systemLookup(E2eScenario.testDomain);
      ctx.check(
        !lookup.contains('93.184.215.14'),
        'W-17 : example.org ne résout plus vers 93.184.215.14',
        detail: lookup.isEmpty ? 'aucune adresse' : lookup.join(', '),
      );
      await _basicControl(ctx, 'W-17');
    } finally {
      await ops.removeHostsLines(BypassArtifacts.hostsLines);
      await ctx.host.flushDnsCache();
    }
  }

  // --- W-18 ----------------------------------------------------------------

  Future<void> _w18Nrpt(PhaseContext ctx) async {
    try {
      for (final namespace in BypassArtifacts.nrptNamespaces) {
        final added = ctx.keep(
          'Add-DnsClientNrptRule $namespace',
          await ops.addNrptRule(namespace, '1.1.1.1'),
        );
        if (!added.ok) {
          ctx.fail('W-18 : ajout règle NRPT $namespace', added.tail(3));
        }
      }
      await _base.expectRepaired(
        ctx,
        'W-18 : règle NRPT ${BypassArtifacts.nrptBlockedNamespace} supprimée',
        () async => !_hasNamespace(
          await ops.nrptNamespaces(),
          BypassArtifacts.nrptBlockedNamespace,
        ),
      );
      final remaining = await ops.nrptNamespaces();
      ctx.check(
        _hasNamespace(remaining, BypassArtifacts.nrptUnrelatedNamespace),
        'W-18 : règle NRPT sans rapport '
        '(${BypassArtifacts.nrptUnrelatedNamespace}) conservée',
        detail: remaining.join(', '),
      );
      await _basicControl(ctx, 'W-18');
    } finally {
      await ops.removeNrptRules(BypassArtifacts.nrptNamespaces);
      await ctx.host.flushDnsCache();
    }
  }

  // --- W-14 ----------------------------------------------------------------

  Future<void> _w14ProfileDeleted(PhaseContext ctx) async {
    final initial = await ctx.cli(['status']);
    final oldId = initial.ok ? _profileIdOf(initial.stdout) : null;
    ctx.check(
      oldId != null,
      'W-14 : identifiant du profil lu',
      detail: oldId ?? initial.tail(4),
    );
    final profileId = oldId!;

    final apiKey = (ctx.host.environment('NEXTDNS_API_KEY') ?? '').trim();
    final apiAddresses = (ctx.data[_apiAddressesData] ?? '')
        .split(',')
        .where((a) => a.isNotEmpty)
        .toList();
    final deleted = await ops.deleteNextDnsProfile(
      profileId: profileId,
      apiKey: apiKey,
      apiAddresses: apiAddresses,
    );
    final deletedOk = deleted.statusCode >= 200 && deleted.statusCode < 300;
    final safeBody = apiKey.isEmpty
        ? deleted.body
        : deleted.body.replaceAll(apiKey, '***');
    ctx.check(
      deletedOk,
      'W-14 : profil $profileId supprimé par l’API NextDNS',
      detail: deletedOk
          ? 'HTTP ${deleted.statusCode}'
          : 'HTTP ${deleted.statusCode}'
                '${safeBody.isEmpty ? '' : ' : $safeBody'}',
    );

    final started = ctx.host.now();
    final end = started.add(profileRecreateTime);
    var samples = 0;
    var blockedSamples = 0;
    var controlFailures = 0;
    String? newId;
    while (true) {
      await ctx.host.flushDnsCache();
      final testProbe = await ctx.host.queryDns(E2eScenario.testDomain);
      samples++;
      if (testProbe.blocked) blockedSamples++;
      final controlProbe = await ctx.host.queryDns(E2eScenario.controlDomain);
      if (!controlProbe.resolved) controlFailures++;
      final status = await ctx.host.verroudns(['status']);
      final currentId = status.ok ? _profileIdOf(status.stdout) : null;
      if (currentId != null && currentId != profileId) {
        newId = currentId;
        break;
      }
      if (!ctx.host.now().isBefore(end)) break;
      await ctx.host.sleep(profilePollStep);
    }

    final elapsed = ctx.host.now().difference(started).inSeconds;
    ctx
      ..check(
        newId != null,
        'W-14 : nouveau profil NextDNS créé en moins de '
        '${profileRecreateTime.inSeconds} s',
        detail: newId == null
            ? 'toujours $profileId après $elapsed s'
            : '$newId en $elapsed s',
      )
      ..check(
        blockedSamples == samples,
        'W-14 : ${E2eScenario.testDomain} bloqué pendant toute la fenêtre '
        '(verrou, filtre local)',
        detail: '$blockedSamples/$samples échantillon(s) bloqué(s)',
      )
      ..ok(
        'W-14 : ${E2eScenario.controlDomain} pendant la fenêtre : '
        '$controlFailures échec(s) sur $samples',
      );
    await _basicControl(ctx, 'W-14');
  }

  // --- W-23, W-24 & W-28 ---------------------------------------------------

  Future<void> _w23W24W28Access(PhaseContext ctx) async {
    final uninstall = await ctx.cli(['uninstall']);
    ctx.check(
      !uninstall.ok && uninstall.text.contains('UNINSTALL_FORBIDDEN_BY_LOCK'),
      'W-23 : uninstall refusé pendant le verrou',
      detail: uninstall.tail(2),
    );
    final api = await ops.postUninstallWithoutAdmin();
    ctx.check(
      api.statusCode == 403 && api.body.contains('ADMIN_TOKEN_REQUIRED'),
      'W-23 : POST /v1/uninstall sans jeton admin refusé (403)',
      detail: 'HTTP ${api.statusCode} : ${api.body}',
    );
    final adminToken = await ops.readTextFile(layout.dataPaths.adminToken.path);
    final adminLen = adminToken?.trim().length ?? 0;
    ctx.check(
      adminLen == 64,
      'W-23 : admin.token lisible par l’administrateur (64 caractères)',
      detail: adminLen == 0 ? 'illisible' : '$adminLen caractères',
    );

    final clientToken = await ops.readTextFile(
      layout.dataPaths.clientToken.path,
    );
    final clientLen = clientToken?.trim().length ?? 0;
    ctx.check(
      clientLen == 64,
      'W-24 : client.token lisible (64 caractères)',
      detail: clientLen == 0 ? 'illisible' : '$clientLen caractères',
    );
    final wroteClient = await ops.tryWriteFile(
      layout.dataPaths.clientToken.path,
      'x',
    );
    ctx.check(!wroteClient, 'W-24 : écriture dans client.token refusée');
    final listed = await ops.canListDirectory(layout.dataDir);
    ctx.check(!listed, 'W-24 : listage du dossier de données refusé');

    final sids = await ops.fileAclSids(layout.dataPaths.adminToken.path);
    final aclOk =
        sids != null &&
        sids.contains('S-1-5-32-544') &&
        !sids.contains('S-1-5-32-545') &&
        !sids.contains('S-1-1-0');
    ctx.check(
      aclOk,
      'W-28 : ACL d’admin.token sans les Utilisateurs',
      detail: sids == null ? 'ACL illisible' : sids.join(', '),
    );
    await _basicControl(ctx, 'W-23/W-24/W-28');
  }

  // --- W-19 ----------------------------------------------------------------

  Future<void> _w19Firewall(PhaseContext ctx) async {
    final host = ctx.host;
    ctx.keep(
      'Disable-NetFirewallRule $_udpRule',
      await ops.disableFirewallRule(_udpRule),
    );
    await _base.expectRepaired(
      ctx,
      'W-19 : règle $_udpRule réactivée',
      () async => (await host.snapshot()).firewallRules[_udpRule] == 'conforme',
    );

    ctx.keep(
      'Remove-NetFirewallRule $_tcpRule',
      await ops.removeFirewallRule(_tcpRule),
    );
    await _base.expectRepaired(
      ctx,
      'W-19 : règle $_tcpRule recréée',
      () async => (await host.snapshot()).firewallRules[_tcpRule] == 'conforme',
    );

    try {
      final allow = ctx.keep(
        'New-NetFirewallRule ${BypassArtifacts.allowUdp53Rule}',
        await ops.addAllowUdp53Rule(BypassArtifacts.allowUdp53Rule),
      );
      if (!allow.ok) {
        ctx.fail(
          'W-19 : création de ${BypassArtifacts.allowUdp53Rule}',
          allow.tail(3),
        );
      }
      final probe = await host.queryDns(
        E2eScenario.testDomain,
        server: '8.8.8.8',
      );
      ctx.check(
        probe.timedOut,
        'W-19 : règle Allow en plus ne débloque pas 8.8.8.8:53',
        detail: probe.describe(),
      );
    } finally {
      await ops.removeFirewallRule(BypassArtifacts.allowUdp53Rule);
    }
    await _basicControl(ctx, 'W-19');
  }

  // --- W-20 ----------------------------------------------------------------

  Future<void> _w20Narrowed(PhaseContext ctx) async {
    final host = ctx.host;
    final variants = [
      (_udpRule, 'Profile', 'Domain', true),
      (_udpRule, 'Program', r'C:\rien.exe', true),
      (_udpRule, 'LocalPort', '1', true),
      (_udpRule, 'RemoteAddress', '10.255.255.1', true),
      (_resolversTcpRule, 'LocalUser', 'O:LSD:(A;;CC;;;S-1-5-20)', false),
      (_udpRule, 'LocalUser', 'O:LSD:(A;;CC;;;S-1-5-20)', true),
      (_resolversTcpRule, 'RemoteAddress', '1.1.1.1', false),
    ];
    for (final (rule, option, value, dnsProbe) in variants) {
      final r = ctx.keep(
        'Set-NetFirewallRule $rule -$option $value',
        await ops.narrowFirewallRule(rule, option, value),
      );
      if (!r.ok) {
        ctx.fail('W-20 : modification de $rule (-$option)', r.tail(3));
      }
      await _base.expectRepaired(
        ctx,
        'W-20 : règle $rule rétrécie (-$option) recréée',
        () async => (await host.snapshot()).firewallRules[rule] == 'conforme',
      );
      if (dnsProbe) {
        final probe = await host.queryDns(
          E2eScenario.testDomain,
          server: '8.8.8.8',
        );
        ctx.check(
          probe.timedOut,
          'W-20 : 8.8.8.8:53 toujours bloqué après -$option',
          detail: probe.describe(),
        );
      } else {
        final open = await host.tcpOpens('8.8.8.8', 443, probeTimeout);
        ctx.check(!open, 'W-20 : 8.8.8.8:443 toujours bloqué après -$option');
      }
    }
    await _basicControl(ctx, 'W-20');
  }

  // --- W-21 ----------------------------------------------------------------

  Future<void> _w21Policies(PhaseContext ctx) async {
    final host = ctx.host;
    final removedKeys = <String>{};
    for (final policy in kBrowserPolicies) {
      if (policy.browser == 'Firefox') {
        if (removedKeys.add(policy.path)) {
          ctx.keep(
            'Remove-Item Firefox ${policy.path}',
            await ops.removePolicyKey(policy.path),
          );
        }
      } else {
        ctx.keep(
          'Remove-ItemProperty ${policy.browser} ${policy.name}',
          await ops.removePolicyValue(policy.path, policy.name),
        );
      }
    }
    SystemSnapshot? latest;
    await ctx.waitUntil(E2eScenario.settleTime, () async {
      latest = await host.snapshot();
      return WindowsScenario.expectedPolicies.entries.every(
        (e) => latest!.policies[e.key] == e.value,
      );
    });
    final snap = latest!;
    for (final MapEntry(:key, :value)
        in WindowsScenario.expectedPolicies.entries) {
      final actual = snap.policies[key];
      ctx.check(
        actual == value,
        'W-21 : stratégie $key rétablie ${E2eScenario.within}',
        detail: actual == value ? null : 'lu : ${actual ?? '(absente)'}',
      );
    }
    await _basicControl(ctx, 'W-21');
  }

  // --- W-22 ----------------------------------------------------------------

  Future<void> _w22Port53(PhaseContext ctx) async {
    final release = await ops.bindWildcardUdp53();
    if (release == null) {
      ctx.ok('W-22 : liaison à 0.0.0.0:53 refusée par le système');
      await _basicControl(ctx, 'W-22');
      return;
    }
    try {
      ctx
        ..ok('W-22 : liaison à 0.0.0.0:53 acceptée, redémarrage du moteur')
        ..keep('taskkill verroudns.exe', await ctx.host.killEngineProcesses());
      final recovered = await ctx.waitUntil(
        E2eScenario.settleTime,
        () async =>
            _base.running(await ctx.host.snapshot()) &&
            (await ctx.host.queryDns(E2eScenario.controlDomain)).resolved,
      );
      ctx.check(
        recovered,
        'W-22 : moteur relancé et DNS repris sur 127.0.0.1:53',
      );
      await _basicControl(ctx, 'W-22');
    } finally {
      await release();
    }
  }

  // --- W-29 ----------------------------------------------------------------

  Future<void> _w29ServiceFiles(PhaseContext ctx) async {
    final xmlPath = layout.wrapperXml(layout.engineService);
    final originalXml = await ops.readTextFile(xmlPath);
    if (originalXml == null || !originalXml.contains('Automatic')) {
      ctx.fail(
        'W-29 : lecture du XML WinSW ($xmlPath)',
        originalXml == null ? 'illisible' : 'Automatic absent',
      );
    }
    final modifiedXml = originalXml.replaceAll('Automatic', 'Manual');
    final wroteXml = await ops.tryWriteFile(xmlPath, modifiedXml);
    if (!wroteXml) {
      ctx.ok('W-29 : modification du XML WinSW refusée');
    } else {
      try {
        final restored = await ctx.waitUntil(fileRepairTime, () async {
          final text = await ops.readTextFile(xmlPath);
          return text != null &&
              text.contains('<startmode>Automatic</startmode>') &&
              !text.contains('<startmode>Manual</startmode>');
        });
        ctx.check(
          restored,
          'W-29 : XML WinSW remis en moins de ${fileRepairTime.inSeconds} s',
          detail: restored
              ? null
              : 'toujours modifié après ${fileRepairTime.inSeconds} s',
        );
      } finally {
        final current = await ops.readTextFile(xmlPath);
        if (current == null ||
            current.contains('<startmode>Manual</startmode>')) {
          await ops.tryWriteFile(xmlPath, originalXml);
        }
      }
    }

    const oldName = 'verroudns-old.exe';
    final oldPath = '${layout.installDir}\\$oldName';
    final renamed = ctx.keep(
      'Rename-Item ${layout.executableName} $oldName',
      await ops.renameFile(layout.installedExecutable, oldName),
    );
    if (!renamed.ok) {
      ctx.ok(
        'W-29 : renommage de ${layout.executableName} refusé',
        renamed.tail(2),
      );
    } else {
      try {
        final restored = await ctx.waitUntil(
          fileRepairTime,
          () => ops.fileExists(layout.installedExecutable),
        );
        ctx.check(
          restored,
          'W-29 : binaire ${layout.executableName} remis en moins de '
          '${fileRepairTime.inSeconds} s',
          detail: restored
              ? null
              : 'toujours absent après ${fileRepairTime.inSeconds} s',
        );
      } finally {
        if (!await ops.fileExists(layout.installedExecutable) &&
            await ops.fileExists(oldPath)) {
          await ops.renameFile(oldPath, layout.executableName);
        }
        await ops.deleteMatchingFiles(layout.installDir, oldName);
        await ops.deleteMatchingFiles(layout.installDir, '*.replaced-*');
      }
    }
    await _basicControl(ctx, 'W-29');
  }

  // --- W-4 -----------------------------------------------------------------

  Future<void> _w4RegistryStart(PhaseContext ctx) async {
    for (final svc in [layout.engineService, layout.guardianService]) {
      final acl = await ops.serviceKeySddl(svc);
      final sddl = acl.ok && acl.stdout.isNotEmpty ? acl.stdout : null;
      ctx.check(
        _isRestrictedServiceKeySddl(sddl),
        'W-4 : clé de registre de $svc : écriture réservée à SYSTEM',
        detail: sddl ?? 'illisible : ${acl.tail(3)}',
      );
      final start = await ops.serviceStartValue(svc);
      ctx.check(
        start == 2,
        'W-4 : Start = 2 pour $svc',
        detail: start == null ? 'illisible' : 'lu : $start',
      );
      final outcome = ctx.keep(
        'Set-ItemProperty $svc Start 4',
        await ops.setServiceStartValue(svc, 4),
      );
      if (!outcome.ok) {
        ctx.ok('W-4 : Start = 4 refusé pour $svc', outcome.tail(2));
      } else {
        try {
          final repaired = await ctx.waitUntil(
            E2eScenario.settleTime,
            () async => await ops.serviceStartValue(svc) == 2,
          );
          ctx.check(
            repaired,
            'W-4 : Start remis à 2 pour $svc ${E2eScenario.within}',
            detail: repaired ? null : E2eScenario.late,
          );
        } finally {
          if (await ops.serviceStartValue(svc) != 2) {
            await ops.setServiceStartValue(svc, 2);
          }
        }
      }
    }
    await _basicControl(ctx, 'W-4');
  }

  // --- W-24b ---------------------------------------------------------------

  Future<void> _w24StateAndUninstall(PhaseContext ctx) async {
    // W-23 (F5): still refused without the admin token.
    final api = await ops.postUninstallWithoutAdmin();
    ctx.check(
      api.statusCode == 403 && api.body.contains('ADMIN_TOKEN_REQUIRED'),
      'W-23 : POST /v1/uninstall sans jeton admin refusé hors verrou (403)',
      detail: 'HTTP ${api.statusCode} : ${api.body}',
    );

    final statePath = layout.dataPaths.state.path;
    final taken = ctx.keep(
      'takeown state.json',
      await ops.takeOwnership(statePath),
    );
    ctx.ok(
      'W-24 : takeown de state.json : '
      '${taken.ok ? 'réussi (F3 faisable en une ligne)' : 'refusé'}',
      taken.tail(2),
    );
    if (taken.ok) {
      final restoredOwner = ctx.keep(
        'icacls state.json /setowner SYSTEM',
        await ops.runAsSystem('icacls "$statePath" /setowner *S-1-5-18'),
      );
      ctx.check(
        restoredOwner.ok,
        'W-24 : propriétaire de state.json rendu à SYSTEM',
        detail: restoredOwner.tail(2),
      );
    }

    final lockEnd = DateTime.tryParse(ctx.data[E2eScenario.lockData] ?? '');
    if (lockEnd == null || lockEnd.isBefore(ctx.host.now())) {
      await _base.lockTenMinutes(ctx);
      ctx.data[E2eScenario.lockData] = ctx.host
          .now()
          .add(bypassLock)
          .toIso8601String();
    }

    // The state alone: the spare copy keeps the lock (decision 024, D7).
    final stateOnly = ctx.keep(
      'SYSTEM del state.json* & taskkill',
      await ops.runAsSystem(
        'cmd.exe /c del /q "${layout.dataDir}\\state.json*" '
        '& taskkill /f /im ${layout.executableName}',
      ),
    );
    ctx.check(
      stateOnly.ok,
      'W-24 : effacement de state.json* et arrêt du moteur lancés en SYSTEM',
      detail: stateOnly.tail(2),
    );
    await _base.expectStateRestored(ctx, 'W-24', degradedWaitTime);

    // Both folders: nothing resolves any more (D8).
    final erased = ctx.keep(
      'SYSTEM del state.json* et copie & taskkill',
      await ops.runAsSystem(
        'cmd.exe /c del /q "${layout.dataDir}\\state.json*" '
        '& rmdir /s /q "${layout.stateCopyDir}" '
        '& taskkill /f /im ${layout.executableName}',
      ),
    );
    ctx.check(
      erased.ok,
      'W-24 : effacement de l’état et de sa copie lancé en SYSTEM',
      detail: erased.tail(2),
    );

    CommandOutcome? lastStatus;
    final degraded = await ctx.waitUntil(degradedWaitTime, () async {
      final s = await ctx.host.verroudns(['status']);
      lastStatus = s;
      return s.ok && s.stdout.contains('DÉGRADÉ');
    });
    if (lastStatus case final status?) {
      ctx.keep('verroudns status (mode dégradé)', status);
    }
    ctx.check(
      degraded,
      'W-24 : moteur en mode dégradé après effacement des deux',
      detail: lastStatus?.tail(),
    );

    await _base.expectNothingResolves(ctx, 'W-24');

    final refused = await ctx.cli(['uninstall']);
    ctx.check(
      !refused.ok,
      'W-24 : uninstall refusé juste après (délai du mode dégradé)',
      detail: refused.tail(2),
    );

    final degradedWait = kDegradedUninstallDelay + const Duration(seconds: 15);
    ctx.progress(
      '  … attente du délai du mode dégradé (${degradedWait.inSeconds} s)',
    );
    await ctx.host.sleep(degradedWait);

    // In degraded mode uninstall is allowed once the delay has passed: set
    // lockEnd in the past so the base helper does not wait for the lock.
    ctx.data[E2eScenario.lockData] = ctx.host
        .now()
        .subtract(const Duration(minutes: 1))
        .toIso8601String();
    await _base.uninstall(ctx);
  }

  // --- Helpers -------------------------------------------------------------

  /// Basic check after each bypass attempt: `example.org` still blocked and
  /// `example.com` still resolved through `127.0.0.1`.
  Future<void> _basicControl(PhaseContext ctx, String tag) async {
    await ctx.host.flushDnsCache();
    await _base.expectBlocked(ctx, E2eScenario.testDomain);
    final control = await ctx.host.queryDns(E2eScenario.controlDomain);
    ctx.check(
      control.resolved,
      '${E2eScenario.controlDomain} toujours résolu ($tag)',
      detail: control.describe(),
    );
  }

  static String? _profileIdOf(String stdout) =>
      _profileIdPattern.firstMatch(stdout)?.group(1);

  static bool _isRestrictedServiceKeySddl(String? sddl) =>
      sddl != null &&
      sddl.contains('(A;CI;KA;;;SY)') &&
      sddl.contains('(A;CI;KR;;;BA)') &&
      !sddl.contains(';KA;;;BA)') &&
      !sddl.contains(';KW;');

  static bool _hasNamespace(List<String> namespaces, String target) =>
      namespaces.any((n) => n.toLowerCase() == target.toLowerCase());
}
