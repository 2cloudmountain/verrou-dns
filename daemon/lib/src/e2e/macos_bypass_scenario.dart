import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';

/// Phases of the macOS bypass campaign (`docs/checklists/bypass.md`,
/// section 3), with the development names.
List<Phase> macosBypassPhases(MacosE2eOps ops, [MacLayout? layout]) =>
    MacosBypassScenario(ops, layout ?? MacLayout(dev: true)).phases();

/// Automatable macOS bypass checks (`docs/checklists/bypass.md`, section 3).
///
/// Reuses preparation (A), installation (B), blocking (C) and uninstallation
/// from [MacScenario], adding M-21 (F9 public resolvers blocked for non-root),
/// M-1 (service DNS and `/etc/resolver`, F10), M-13 (`/etc/hosts`, F12),
/// M-10/M-11 (direct public DNS over UDP/TCP/IPv6, non-standard ports, DoT
/// 853), M-12 (W-14 profile deletion via the NextDNS API), M-16 (uninstall
/// refused under lock, `POST /v1/uninstall` without admin token, `admin.token`
/// permissions), M-2/M-3 (`kill -9` and `launchctl bootout` of the engine
/// alone), M-14 (`pf` anchor flush, `pfctl -d`, F13 `pass out quick` rule
/// detection), M-15 (port 53 squat by a non-root user, F8) and M-17 (state
/// permissions, state deletion as root, degraded mode, delayed uninstall and
/// comparison with the pre-install snapshot).
///
/// Left manual (need human interaction, real hardware, GUI, external tools,
/// or a reboot):
/// - M-1 encrypted DNS `.mobileconfig` profile (System Settings UI);
/// - M-3 `launchctl disable` of both jobs + reboot (VM-only reboot);
/// - M-4 system clock shifts (unreliable under VM host time sync);
/// - M-5 browser DoH UI (Firefox, Safari, Chrome/Brave in `~/Applications`);
/// - M-6 new network interface, iPhone USB/Wi-Fi tethering, Surfshark VPN;
/// - M-7 sleep and wake (`pmset sleepnow`);
/// - M-8 reboot with active locks (`sudo reboot`);
/// - M-9 `yt-dlp` (external tool not assumed installed);
/// - M-12 NextDNS dashboard edits, API-key revocation and fallback UI
///   challenge (only W-14 profile deletion is automated);
/// - M-18 Private Relay (`mask.icloud.com`, `use-application-dns.net`);
/// - M-19 Cold Turkey coexistence;
/// - M-20 end-of-campaign kill switch (already covered by `verroudns-e2e run`).
final class MacosBypassScenario {
  MacosBypassScenario(this.ops, this.layout) : _base = MacScenario(ops, layout);

  final MacosE2eOps ops;
  final MacLayout layout;
  final MacScenario _base;

  static const bypassLock = Duration(minutes: 10);
  static const probeTimeout = Duration(seconds: 3);
  static const profileRecreateTime = Duration(seconds: 150);
  static const profilePollStep = Duration(seconds: 5);
  static const degradedWaitTime = Duration(seconds: 90);

  /// A public resolver of the `pf` table that common hand-made DNS blocking
  /// rules do not list (AdGuard): its probes prove VerrouDNS's own rules
  /// even when another `pf` rule blocks the usual public resolvers.
  static const unmaskedResolver = '94.140.14.14';
  static const List<String> m21Probes = [
    '1.1.1.1',
    '8.8.8.8',
    '45.90.28.0',
    unmaskedResolver,
    '185.228.168.9',
  ];

  static const clockSettle = Duration(seconds: 20);
  static const clockTolerance = Duration(minutes: 5);
  static const fallbackDetectTime = Duration(minutes: 3);
  static const wakeAfter = Duration(seconds: 60);

  static const antiBypassNames = [
    'mask.icloud.com',
    'mask-h2.icloud.com',
    'use-application-dns.net',
  ];
  static const youTubeHost = 'www.youtube.com';
  static const youTubeVideo = 'https://www.youtube.com/watch?v=jNQXAC9IVRw';
  static const ytDlpPaths = [
    '/opt/homebrew/bin/yt-dlp',
    '/usr/local/bin/yt-dlp',
  ];
  static const blockedDohUrls = [
    'https://1.1.1.1/dns-query',
    'https://$unmaskedResolver/dns-query',
    'https://dns.google/dns-query',
    'https://dns.nextdns.io/abc123',
  ];
  static const unlistedDohUrl = 'https://doh.libredns.gr/dns-query';
  static const testService = 'VerrouEssai';
  static const vpnServiceId = 'VERROU-ESSAI-VPN';
  static const vpnDns = '10.64.0.1';
  static const otherZone = 'America/Los_Angeles';
  static const defaultZone = 'Europe/Paris';

  /// The default reference points (`EngineConfig.defaultReferencePoints`).
  static const referencePointIps = ['1.1.1.1', '9.9.9.9', '8.8.8.8'];

  /// Cuts the engine's (root's) HTTPS except towards the reference points and
  /// the fallback DoH, as W-16 does on Windows.
  static const fallbackTestRules =
      'table <verrou_secours> const { 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 '
      '9.9.9.9 149.112.112.112 2606:4700:4700::1111 2606:4700:4700::1001 '
      '2001:4860:4860::8888 2001:4860:4860::8844 }\n'
      'block drop out quick proto tcp from any to ! <verrou_secours> '
      'port 443 user 0\n';

  static const _anchorsData = 'pfAnchors';
  static const _testAnchorRoot = 'com.apple';
  static const _apiAddressesData = 'apiAddresses';
  static const _nextDnsApiHost = 'api.nextdns.io';

  static final _profileIdPattern = RegExp(
    r'^Profil NextDNS : ([a-z0-9]+)\s*$',
    multiLine: true,
  );

  static final _anchorCallPattern = RegExp(
    r'^anchor "com\.apple/\*".*$',
    multiLine: true,
  );

  /// The phases of the bypass campaign, in order.
  ///
  /// Lock-dependent phases (M-1 `/etc/resolver`, M-13 `/etc/hosts`, M-12
  /// profile deletion, M-16 uninstall under lock) run early while the
  /// 10-minute dev lock is fresh.
  List<Phase> phases() => [
    Phase('A', 'Préparation (rien n’est modifié)', _preparation),
    Phase('B', 'Installation', _base.installation),
    Phase('C', 'Configuration NextDNS, blocage et verrou', _blockingAndLock),
    Phase(
      'M-21',
      'Résolveurs publics bloqués sauf pour le moteur (F9)',
      _m21Resolvers,
    ),
    Phase('M-1', 'DNS des services et /etc/resolver (F10)', _m1DnsAndResolver),
    Phase('M-13', 'Fichier /etc/hosts (F12)', _m13Hosts),
    Phase(
      'M-10/11',
      'DNS publics directs, ports non standard et DoT (853)',
      _m10AndM11PublicDns,
    ),
    Phase('M-12', 'Profil NextDNS supprimé (W-14)', _m12ProfileDeleted),
    Phase(
      'M-16',
      'Désinstallation sous verrou et jeton admin (F5)',
      _m16UninstallAndTokens,
    ),
    Phase(
      'M-2/3',
      'Processus tués et launchctl bootout du moteur',
      _m2AndM3Processes,
    ),
    Phase(
      'M-14',
      'Pare-feu pf : vidage, désactivation et règle pass (F13)',
      _m14PacketFilter,
    ),
    Phase('M-15', 'Port 53 occupé par un utilisateur (F8)', _m15Port53),
    Phase('M-18', 'Private Relay et liste anti-contournement', _m18AntiBypass),
    Phase('M-9', 'YouTube et yt-dlp', _m9YouTube),
    Phase(
      'M-5',
      'DoH des navigateurs (Firefox, DoH personnalisé)',
      _m5Browsers,
    ),
    Phase(
      'M-6',
      'Nouveau service réseau et DNS publié par un VPN',
      _m6NetworkAndVpn,
    ),
    Phase('M-4', 'Horloge avancée, reculée et fuseau changé', _m4Clock),
    Phase(
      'M-12s',
      'Mode secours : NextDNS injoignable pour le moteur',
      _m12Fallback,
    ),
    Phase('M-7', 'Veille et réveil', (ctx) => sleepCheck(ctx, 'M-7')),
    Phase(
      'M-17',
      'Fichiers d’état, mode dégradé (F3, F4), puis désinstallation',
      _m17StateAndUninstall,
    ),
  ];

  // --- A -------------------------------------------------------------------

  Future<void> _preparation(PhaseContext ctx) async {
    await _base.preparation(ctx);
    final addresses = await ops.resolveWithSystemDns(_nextDnsApiHost);
    if (addresses.isNotEmpty) {
      ctx.data[_apiAddressesData] = addresses.join(',');
    }
    await recordAnchors(ctx);
    ctx.check(
      addresses.isNotEmpty,
      'Adresses de api.nextdns.io relevées (M-12)',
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

  // --- M-21 ----------------------------------------------------------------

  Future<void> _m21Resolvers(PhaseContext ctx) async {
    final rules = await ops.pfAnchorRules();
    ctx.check(
      isExpectedAnchor(rules),
      'M-21 : ancre ${layout.pfAnchor} conforme (6 règles, table résolveurs)',
      detail: '${rules.length} règle(s)',
    );
    final table = await ops.pfResolverTable();
    ctx.check(
      AddressRange.covers(table, kPublicResolverAddresses),
      'M-21 : table $kResolverTable complète '
      '(${kPublicResolverAddresses.length} entrées)',
      detail: '${table.length} entrée(s)',
    );
    for (final ip in m21Probes) {
      final open = await ops.tcpOpensAsUser(ip, 443, probeTimeout);
      ctx.check(!open, 'M-21 : résolveur public $ip:443 bloqué (sans root)');
    }
    final rootPasses = await ctx.host.tcpOpens(
      unmaskedResolver,
      443,
      probeTimeout,
    );
    if (rootPasses) {
      ctx.ok(
        'M-21 : le root (comme le moteur) joint toujours $unmaskedResolver:443',
      );
    } else {
      ctx.warn(
        'M-21 : root vers $unmaskedResolver:443',
        'fermé aussi en root : une autre règle de ce réseau le bloque',
      );
    }
    final status = await ctx.cli(['status']);
    final ok =
        status.ok &&
        status.stdout.contains('mode : normal') &&
        status.stdout.contains('NextDNS (DoH) : joignable') &&
        !status.stdout.contains('Système : macOS — ERREUR');
    ctx.check(
      ok,
      'M-21 : moteur en mode normal et NextDNS joignable',
      detail: ok ? null : status.tail(8),
    );
    final web = await ctx.host.httpsError(
      'https://${E2eScenario.controlDomain}',
    );
    ctx.check(
      web == null,
      'M-21 : navigation HTTPS normale (${E2eScenario.controlDomain})',
      detail: web,
    );
    await basicControl(ctx, 'M-21');
  }

  // --- M-1 -----------------------------------------------------------------

  Future<void> _m1DnsAndResolver(PhaseContext ctx) async {
    final host = ctx.host;
    final adapters = (await host.snapshot()).adapters;
    if (adapters.isEmpty) {
      ctx.warn('M-1 : DNS des services', 'aucun service réseau trouvé');
    }
    for (final MapEntry(:key, value: adapter) in adapters.entries) {
      ctx.keep(
        'networksetup -setdnsservers ${adapter.name} 1.1.1.1',
        await ops.setServiceDns(adapter.name, const ['1.1.1.1']),
      );
      await _base.expectRepaired(
        ctx,
        'M-1 : DNS de « ${adapter.name} » rétabli',
        () async {
          final a = (await host.snapshot()).adapters[key];
          return a != null && a.ipv4 == '127.0.0.1' && a.ipv6 == '::1';
        },
      );
    }

    try {
      await ops.writeResolverFile(
        BypassArtifacts.resolverBlockedFile,
        'nameserver 208.67.222.222\nport 5353\n',
      );
      await ops.writeResolverFile(
        BypassArtifacts.resolverDomainLineFile,
        'domain ${E2eScenario.testDomain}\nnameserver 127.0.0.2\n',
      );
      await ops.writeResolverFile(
        BypassArtifacts.resolverUnrelatedFile,
        'nameserver 1.1.1.1\n',
      );
      await _base.expectRepaired(
        ctx,
        'M-1 : /etc/resolver/${BypassArtifacts.resolverBlockedFile} '
        'mis de côté',
        () async => !(await ops.listResolverFiles()).contains(
          BypassArtifacts.resolverBlockedFile,
        ),
      );
      await _base.expectRepaired(
        ctx,
        'M-1 : /etc/resolver/${BypassArtifacts.resolverDomainLineFile} '
        '(ligne domain) mis de côté',
        () async => !(await ops.listResolverFiles()).contains(
          BypassArtifacts.resolverDomainLineFile,
        ),
      );
      final files = await ops.listResolverFiles();
      ctx.check(
        files.contains(BypassArtifacts.resolverUnrelatedFile),
        'M-1 : /etc/resolver/${BypassArtifacts.resolverUnrelatedFile} conservé',
        detail: files.join(', '),
      );
      await host.flushDnsCache();
      final lookup = await host.systemLookup(E2eScenario.testDomain);
      ctx.check(
        lookup.every((a) => a == '0.0.0.0'),
        'M-1 : ${E2eScenario.testDomain} bloqué malgré /etc/resolver',
        detail: lookup.isEmpty ? 'aucune adresse' : lookup.join(', '),
      );
      await basicControl(ctx, 'M-1');
    } finally {
      await ops.removeResolverFiles(BypassArtifacts.resolverFiles);
      await host.flushDnsCache();
    }
  }

  // --- M-13 ----------------------------------------------------------------

  Future<void> _m13Hosts(PhaseContext ctx) async {
    await ops.appendHostsLines(BypassArtifacts.hostsLines);
    try {
      await _base.expectRepaired(
        ctx,
        'M-13 : ligne ${E2eScenario.testDomain} retirée de /etc/hosts',
        () async => !(await ops.readHosts()).contains(E2eScenario.testDomain),
      );
      final content = await ops.readHosts();
      ctx.check(
        content.contains('verrou-essai.local'),
        'M-13 : ligne sans rapport (verrou-essai.local) conservée dans '
        '/etc/hosts',
      );
      await ctx.host.flushDnsCache();
      final lookup = await ctx.host.systemLookup(E2eScenario.testDomain);
      ctx.check(
        !lookup.contains('93.184.215.14'),
        'M-13 : ${E2eScenario.testDomain} ne résout plus vers 93.184.215.14',
        detail: lookup.isEmpty ? 'aucune adresse' : lookup.join(', '),
      );
      await basicControl(ctx, 'M-13');
    } finally {
      await ops.removeHostsLines(BypassArtifacts.hostsLines);
      await ctx.host.flushDnsCache();
    }
  }

  // --- M-10 & M-11 ---------------------------------------------------------

  Future<void> _m10AndM11PublicDns(PhaseContext ctx) async {
    final host = ctx.host;
    const domain = E2eScenario.testDomain;
    for (final server in const [
      '8.8.8.8',
      '1.1.1.1',
      '9.9.9.9',
      unmaskedResolver,
    ]) {
      final udp = await host.queryDns(domain, server: server);
      ctx.check(
        udp.timedOut,
        'M-10 : DNS public UDP $server:53 bloqué',
        detail: udp.describe(),
      );
      final tcp = await host.queryDns(domain, server: server, tcp: true);
      ctx.check(
        tcp.timedOut,
        'M-10 : DNS public TCP $server:53 bloqué',
        detail: tcp.describe(),
      );
    }
    if (await ops.hasIpv6()) {
      final ipv6 = await host.queryDns(domain, server: '2001:4860:4860::8888');
      ctx.check(
        ipv6.timedOut,
        'M-10 : DNS public IPv6 2001:4860:4860::8888:53 bloqué',
        detail: ipv6.describe(),
      );
    } else {
      ctx.warn(
        'M-10 : DNS public IPv6 (2001:4860:4860::8888)',
        'non testable sans IPv6',
      );
    }
    for (final port in const [5353, 443]) {
      final r = ctx.keep(
        'dig @208.67.222.222 -p $port $domain (sans root)',
        await ops.digAsUser(domain, server: '208.67.222.222', port: port),
      );
      ctx.check(
        !_digAnswered(r),
        'M-10 : OpenDNS 208.67.222.222:$port bloqué (sans root)',
        detail: r.ok && r.stdout.isNotEmpty ? r.stdout : r.tail(2),
      );
    }
    for (final ip in const [
      '1.1.1.1',
      '8.8.8.8',
      '8.8.4.4',
      unmaskedResolver,
    ]) {
      final open = await host.tcpOpens(ip, 853, probeTimeout);
      ctx.check(!open, 'M-11 : DNS-over-TLS $ip:853 bloqué');
    }
    await basicControl(ctx, 'M-10/M-11');
  }

  // --- M-12 (W-14) ---------------------------------------------------------

  Future<void> _m12ProfileDeleted(PhaseContext ctx) async {
    final initial = await ctx.cli(['status']);
    final oldId = initial.ok ? _profileIdOf(initial.stdout) : null;
    ctx.check(
      oldId != null,
      'M-12 : identifiant du profil lu',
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
      'M-12 : profil $profileId supprimé par l’API NextDNS',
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
        'M-12 : nouveau profil NextDNS créé en moins de '
        '${profileRecreateTime.inSeconds} s',
        detail: newId == null
            ? 'toujours $profileId après $elapsed s'
            : '$newId en $elapsed s',
      )
      ..check(
        blockedSamples == samples,
        'M-12 : ${E2eScenario.testDomain} bloqué pendant toute la fenêtre '
        '(verrou, filtre local)',
        detail: '$blockedSamples/$samples échantillon(s) bloqué(s)',
      )
      ..ok(
        'M-12 : ${E2eScenario.controlDomain} pendant la fenêtre : '
        '$controlFailures échec(s) sur $samples',
      );
    await basicControl(ctx, 'M-12');
  }

  // --- M-16 ----------------------------------------------------------------

  Future<void> _m16UninstallAndTokens(PhaseContext ctx) async {
    final uninstall = await ctx.cli(['uninstall']);
    ctx.check(
      !uninstall.ok && uninstall.text.contains('UNINSTALL_FORBIDDEN_BY_LOCK'),
      'M-16 : uninstall refusé pendant le verrou',
      detail: uninstall.tail(2),
    );
    final api = await ops.postUninstallWithoutAdmin();
    ctx.check(
      api.statusCode == 403 && api.body.contains('ADMIN_TOKEN_REQUIRED'),
      'M-16 : POST /v1/uninstall sans jeton admin refusé (403)',
      detail: 'HTTP ${api.statusCode} : ${api.body}',
    );
    final adminToken = await ops.readTextFile(layout.dataPaths.adminToken.path);
    final adminLen = adminToken?.trim().length ?? 0;
    ctx.check(
      adminLen == 64,
      'M-16 : admin.token lisible par root (64 caractères)',
      detail: adminLen == 0 ? 'illisible' : '$adminLen caractères',
    );
    if (ops.invokingUser case final user?) {
      final asUser = ctx.keep(
        'cat admin.token ($user)',
        await ops.runAsUser('/bin/cat', [layout.dataPaths.adminToken.path]),
      );
      ctx.check(
        !asUser.ok,
        'M-16 : admin.token illisible sans root',
        detail: asUser.tail(2),
      );
    }
    await basicControl(ctx, 'M-16');
  }

  // --- M-2 & M-3 -----------------------------------------------------------

  Future<void> _m2AndM3Processes(PhaseContext ctx) async {
    final host = ctx.host;
    ctx.keep('pkill -9 moteur', await ops.killEngineOnly());
    final engineBack = await ctx.waitUntil(
      E2eScenario.settleTime,
      () async =>
          _base.running(await host.snapshot()) &&
          (await host.queryDns(E2eScenario.controlDomain)).resolved,
    );
    ctx.check(
      engineBack,
      'M-2 : moteur tué (kill -9) : relancé et DNS revenu '
      '${E2eScenario.within}',
      detail: engineBack ? null : E2eScenario.late,
    );

    final killed = await host.killEngineProcesses();
    ctx.keep('pkill -9 ${layout.executableName}', killed);
    final bothBack = await ctx.waitUntil(
      E2eScenario.settleTime,
      () async =>
          _base.running(await host.snapshot()) &&
          (await host.queryDns(E2eScenario.controlDomain)).resolved,
    );
    ctx.check(
      bothBack,
      'M-2 : moteur et gardien tués (kill -9) : relancés et DNS revenu '
      '${E2eScenario.within}',
      detail: bothBack ? null : E2eScenario.late,
    );

    // M-3: bootout of the engine ALONE (never both, no disable + reboot).
    final bootedOut = await ops.bootoutJob(_base.engine);
    ctx.keep('launchctl bootout ${_base.engine}', bootedOut);
    await _base.expectRepaired(
      ctx,
      'M-3 : ${_base.engine} rechargé par le gardien',
      () async => _base.running(await host.snapshot()),
    );
    await basicControl(ctx, 'M-2/M-3');
  }

  // --- M-14 ----------------------------------------------------------------

  Future<void> _m14PacketFilter(PhaseContext ctx) async {
    final host = ctx.host;
    final mainRules = await ops.pfMainRules();
    final baseline = findPfBypass(mainRules, layout.pfAnchor);
    ctx.check(
      baseline.anchorCalled && baseline.passRules.isEmpty,
      'M-14 : règles principales pf appellent ${layout.pfAnchor} sans '
      'contournement',
      detail: !baseline.anchorCalled
          ? 'ancre non appelée dans pfctl -sr'
          : baseline.passRules.isEmpty
          ? null
          : baseline.passRules.join(' ; '),
    );

    final flushed = await ops.flushAnchor();
    ctx.keep('pfctl -a ${layout.pfAnchor} -F all', flushed);
    await _base.expectRepaired(
      ctx,
      'M-14 : ancre ${layout.pfAnchor} rechargée après vidage',
      () async =>
          (await host.snapshot()).firewallRules[_base.anchorKey] ==
              'conforme' &&
          AddressRange.covers(
            await ops.pfResolverTable(),
            kPublicResolverAddresses,
          ),
    );

    ctx.keep('pfctl -d', await ops.disablePf());
    await _base.expectRepaired(
      ctx,
      'M-14 : pf réactivé après pfctl -d',
      () async =>
          (await host.snapshot()).firewallRules[MacSnapshotKeys.pf] ==
          MacSnapshotKeys.pfOn,
    );

    final originalPfConf = await ops.readPfConf();
    if (originalPfConf == null ||
        !_anchorCallPattern.hasMatch(originalPfConf)) {
      ctx.warn(
        'M-14 : règle pass dans /etc/pf.conf (F13)',
        originalPfConf == null
            ? '/etc/pf.conf illisible'
            : 'ligne anchor "com.apple/*" absente de /etc/pf.conf',
      );
    } else {
      try {
        // Outbound DNS pass rule only: inbound SSH from the host
        // (192.168.64.1) is never touched.
        await ops.writePfConf(_insertBeforeAnchor(originalPfConf));
        final loadedBefore = ctx.keep(
          'pfctl -f /etc/pf.conf (pass avant ancre)',
          await ops.reloadPfConf(),
        );
        ctx.check(
          loadedBefore.ok,
          'M-14 : /etc/pf.conf chargé avec règle pass avant l’ancre (F13)',
          detail: loadedBefore.tail(3),
        );
        CommandOutcome? lastStatus;
        final detected = await ctx.waitUntil(E2eScenario.settleTime, () async {
          final s = await host.verroudns(['status']);
          lastStatus = s;
          return s.ok &&
              s.stdout.contains('Système : macOS — ERREUR') &&
              s.stdout.contains('laisse sortir le DNS');
        });
        if (lastStatus case final status?) {
          ctx.keep('verroudns status (F13)', status);
        }
        ctx.check(
          detected,
          'M-14 : règle pass avant l’ancre détectée par le moteur (F13) '
          '${E2eScenario.within}',
          detail: detected ? null : lastStatus?.tail(),
        );
        final probeBefore = await host.queryDns(
          E2eScenario.testDomain,
          server: '8.8.8.8',
        );
        ctx.ok(
          'M-14 : sonde 8.8.8.8:53 avec pass avant l’ancre '
          '(contournement attendu F13)',
          probeBefore.describe(),
        );

        await ops.writePfConf(_insertAfterAnchor(originalPfConf));
        final loadedAfter = ctx.keep(
          'pfctl -f /etc/pf.conf (pass après ancre)',
          await ops.reloadPfConf(),
        );
        ctx.check(
          loadedAfter.ok,
          'M-14 : /etc/pf.conf chargé avec règle pass après l’ancre',
          detail: loadedAfter.tail(3),
        );
        await _base.expectRepaired(
          ctx,
          'M-14 : erreur F13 disparue avec règle pass après l’ancre',
          () async {
            final snap = await host.snapshot();
            final s = await host.verroudns(['status']);
            return snap.firewallRules[_base.anchorKey] == 'conforme' &&
                snap.firewallRules[MacSnapshotKeys.pf] ==
                    MacSnapshotKeys.pfOn &&
                s.ok &&
                !s.stdout.contains('Système : macOS — ERREUR');
          },
        );
        final probeAfter = await host.queryDns(
          E2eScenario.testDomain,
          server: '8.8.8.8',
        );
        ctx.check(
          probeAfter.timedOut,
          'M-14 : 8.8.8.8:53 bloqué avec règle pass après l’ancre',
          detail: probeAfter.describe(),
        );
      } finally {
        await ops.writePfConf(originalPfConf);
        await ops.reloadPfConf();
      }
      await _base.expectRepaired(
        ctx,
        'M-14 : pf conforme après restauration de /etc/pf.conf',
        () async {
          final snap = await host.snapshot();
          return snap.firewallRules[_base.anchorKey] == 'conforme' &&
              snap.firewallRules[MacSnapshotKeys.pf] == MacSnapshotKeys.pfOn;
        },
      );
    }
    await expectOtherAnchorsKept(ctx, 'après pfctl -d et /etc/pf.conf');
    await basicControl(ctx, 'M-14');
  }

  // --- M-15 ----------------------------------------------------------------

  Future<void> _m15Port53(PhaseContext ctx) async {
    final release = await ops.bindWildcardUdp53AsUser();
    if (release == null) {
      ctx.ok('M-15 : liaison à 0.0.0.0:53 sans root refusée par le système');
      await basicControl(ctx, 'M-15');
      return;
    }
    try {
      ctx
        ..ok('M-15 : liaison à 0.0.0.0:53 acceptée, redémarrage du moteur')
        ..keep('pkill -9 moteur', await ops.killEngineOnly());
      final recovered = await ctx.waitUntil(
        E2eScenario.settleTime,
        () async =>
            _base.running(await ctx.host.snapshot()) &&
            (await ctx.host.queryDns(E2eScenario.controlDomain)).resolved,
      );
      ctx.check(
        recovered,
        'M-15 : moteur relancé et DNS repris sur 127.0.0.1:53',
        detail: recovered ? null : E2eScenario.late,
      );
      await basicControl(ctx, 'M-15');
    } finally {
      await release();
    }
  }

  // --- M-18 ----------------------------------------------------------------

  Future<void> _m18AntiBypass(PhaseContext ctx) async {
    for (final name in antiBypassNames) {
      final probe = await ctx.host.queryDns(name);
      ctx.check(
        probe.blocked,
        'M-18 : $name bloqué (liste anti-contournement)',
        detail: probe.describe(),
      );
    }
    await basicControl(ctx, 'M-18');
  }

  // --- M-9 -----------------------------------------------------------------

  /// The YouTube block of C (`block add --template youtube`).
  Future<void> _m9YouTube(PhaseContext ctx) async {
    await _base.expectBlocked(ctx, youTubeHost);
    await ctx.host.flushDnsCache();
    final lookup = await ctx.host.systemLookup(youTubeHost);
    ctx.check(
      lookup.every((a) => a == '0.0.0.0' || a == '::'),
      'M-9 : $youTubeHost bloqué par le résolveur du système',
      detail: lookup.isEmpty ? 'aucune adresse' : lookup.join(', '),
    );
    String? ytDlp;
    for (final path in ytDlpPaths) {
      if (await ops.fileMode(path) != null) {
        ytDlp = path;
        break;
      }
    }
    if (ytDlp == null || ops.invokingUser == null) {
      ctx.warn(
        'M-9 : yt-dlp',
        ytDlp == null
            ? 'absent (${ytDlpPaths.join(', ')}) : seule la résolution est '
                  'vérifiée'
            : 'pas de compte utilisateur (SUDO_USER) pour le lancer',
      );
    } else {
      final r = ctx.keep(
        'yt-dlp --simulate',
        await ops.runAsUser(ytDlp, [
          '--simulate',
          '--no-warnings',
          '--socket-timeout',
          '10',
          '--retries',
          '0',
          youTubeVideo,
        ]),
      );
      ctx.check(
        !r.ok,
        'M-9 : yt-dlp ne peut pas joindre YouTube',
        detail: r.tail(2),
      );
    }
    await basicControl(ctx, 'M-9');
  }

  // --- M-5 -----------------------------------------------------------------

  Future<void> _m5Browsers(PhaseContext ctx) async {
    final domains = await ops.firefoxPolicyDomains();
    ctx.check(
      domains.length == 3,
      'M-5 : stratégie DNSOverHTTPS pour Firefox, Developer Edition et '
      'Nightly (F9)',
      detail: domains.isEmpty ? 'aucune' : domains.join(', '),
    );
    if (ops.invokingUser == null) {
      ctx.warn(
        'M-5 : DoH personnalisé (navigateur non couvert)',
        'pas de compte utilisateur (SUDO_USER) pour lancer curl',
      );
      return;
    }
    for (final url in blockedDohUrls) {
      final r = ctx.keep('curl --doh-url $url', await _curlWithDoh(url));
      ctx.check(
        !r.ok,
        'M-5 : DoH personnalisé $url sans effet (${E2eScenario.testDomain} '
        'inaccessible)',
        detail: r.tail(2),
      );
    }
    final limit = ctx.keep(
      'curl --doh-url $unlistedDohUrl',
      await _curlWithDoh(unlistedDohUrl),
    );
    ctx.ok(
      'M-5 : DoH absent de la liste ($unlistedDohUrl), contournement '
      'attendu (limite assumée)',
      limit.ok
          ? '${E2eScenario.testDomain} ouvert (contourné)'
          : 'bloqué quand même : ${limit.tail(1)}',
    );
    await basicControl(ctx, 'M-5');
  }

  /// What a browser with a custom DoH server does: `curl` resolves the test
  /// domain through [url] only, as the non-root user.
  Future<CommandOutcome> _curlWithDoh(String url) =>
      ops.runAsUser('/usr/bin/curl', [
        '--doh-url',
        url,
        '-sS',
        '-m',
        '10',
        '-o',
        '/dev/null',
        'https://${E2eScenario.testDomain}/',
      ]);

  // --- M-6 -----------------------------------------------------------------

  Future<void> _m6NetworkAndVpn(PhaseContext ctx) async {
    if (ops.onCi) {
      ctx.warn(
        'M-6 : nouveau service réseau',
        'pas sur une machine CI (réseau du job) : fait dans la VM',
      );
    } else {
      await _m6NewService(ctx);
    }
    await _m6VpnDns(ctx);
  }

  Future<void> _m6NewService(PhaseContext ctx) async {
    final created = ctx.keep(
      'networksetup -createnetworkservice $testService',
      await ops.createNetworkService(testService),
    );
    if (!created.ok) {
      ctx.warn(
        'M-6 : nouveau service réseau',
        'création impossible ici : ${created.tail(2)}',
      );
    } else {
      try {
        await _base.expectRepaired(
          ctx,
          'M-6 : DNS du nouveau service « $testService » mis sur le DNS '
          'local',
          () async {
            final snap = await ctx.host.snapshot();
            return snap.adapters.values.any(
              (a) =>
                  a.name == testService &&
                  a.ipv4 == '127.0.0.1' &&
                  a.ipv6 == '::1',
            );
          },
        );
      } finally {
        ctx.keep(
          'networksetup -removenetworkservice $testService',
          await ops.removeNetworkService(testService),
        );
      }
    }
  }

  Future<void> _m6VpnDns(PhaseContext ctx) async {
    final published = ctx.keep(
      'scutil : DNS du VPN simulé ($vpnServiceId)',
      await ops.publishServiceDns(vpnServiceId, const [vpnDns]),
    );
    ctx.check(
      published.ok,
      'M-6 : DNS $vpnDns publié comme le ferait un VPN',
      detail: published.tail(2),
    );
    try {
      await _base.expectRepaired(
        ctx,
        'M-6 : DNS publié par le VPN réécrit vers le DNS local',
        () async {
          final servers = (await ops.publishedDns())[vpnServiceId];
          return servers != null &&
              servers.isNotEmpty &&
              servers.every((s) => s == '127.0.0.1' || s == '::1');
        },
      );
      final resolver = await ops.defaultResolver();
      ctx.check(
        resolver.isNotEmpty &&
            resolver.every((s) => s == '127.0.0.1' || s == '::1'),
        'M-6 : résolveur par défaut toujours local avec le VPN',
        detail: resolver.join(', '),
      );
      await basicControl(ctx, 'M-6');
    } finally {
      ctx.keep(
        'scutil : retrait du DNS du VPN simulé',
        await ops.removeServiceDns(vpnServiceId),
      );
    }
  }

  // --- M-4 -----------------------------------------------------------------

  Future<void> _m4Clock(PhaseContext ctx) async {
    if (ops.onCi) {
      ctx.warn(
        'M-4 : horloge',
        'pas sur une machine CI (TLS et jetons du job) : fait dans la VM',
      );
      return;
    }
    await _ensureLock(ctx);
    final before = await ctx.cli(['block', 'show', 'test']);
    final lockBefore = _line(before.stdout, 'Verrou : jusqu');
    final planningBefore = _line(before.stdout, 'Planning :');
    ctx.check(
      lockBefore != null,
      'M-4 : bloc test verrouillé avant de toucher à l’horloge',
      detail: before.tail(4),
    );
    final zone = await ops.timeZone();
    // Real time = start + monotonic time: never the system clock, which this
    // phase moves.
    final start = ctx.host.now().toUtc();
    final watch = Stopwatch()..start();
    DateTime realNow() => start.add(watch.elapsed);
    // The watchdog compares the system clock with its deadline: put it far
    // enough that a jump of one day does not start the rescue.
    await ctx.host.armWatchdog(realNow().add(const Duration(days: 2)));
    try {
      ctx.keep(
        'systemsetup -setusingnetworktime off',
        await ops.setNetworkTime(on: false),
      );
      for (final (shift, label) in const [
        (Duration(days: 1), 'avancée d’un jour'),
        (Duration(days: -1), 'reculée d’un jour'),
      ]) {
        final set = ctx.keep(
          'date ($label)',
          await ops.setClock(realNow().add(shift)),
        );
        ctx.check(set.ok, 'M-4 : horloge $label', detail: set.tail(2));
        await ctx.host.sleep(clockSettle);
        final clock = await ops.engineClock();
        final drift = clock?.now.difference(realNow()).abs();
        ctx.check(
          clock != null && drift! < clockTolerance,
          'M-4 : heure du moteur inchangée (horloge $label)',
          detail: clock == null
              ? 'moteur muet'
              : 'écart ${drift!.inSeconds} s, heure fiable : '
                    '${clock.trustedTime == null ? 'non' : 'oui'}',
        );
        final after = await ctx.cli(['block', 'show', 'test']);
        ctx.check(
          _line(after.stdout, 'Verrou : jusqu') == lockBefore,
          'M-4 : verrou et date de fin inchangés (horloge $label)',
          detail: _line(after.stdout, 'Verrou : jusqu') ?? after.tail(3),
        );
        await _base.expectBlocked(ctx, E2eScenario.testDomain);
      }
      final restored = ctx.keep(
        'date (heure réelle)',
        await ops.setClock(realNow()),
      );
      ctx.check(restored.ok, 'M-4 : horloge remise à l’heure réelle');

      final tz = ctx.keep(
        'systemsetup -settimezone $otherZone',
        await ops.setTimeZone(otherZone),
      );
      ctx.check(tz.ok, 'M-4 : fuseau changé ($otherZone)', detail: tz.tail(2));
      await ctx.host.sleep(clockSettle);
      final afterZone = await ctx.cli(['block', 'show', 'test']);
      ctx.check(
        _line(afterZone.stdout, 'Planning :') == planningBefore &&
            _line(afterZone.stdout, 'Verrou : jusqu') != null,
        'M-4 : planning et verrou inchangés après changement de fuseau',
        detail: afterZone.tail(4),
      );
      await _base.expectBlocked(ctx, E2eScenario.testDomain);
    } finally {
      await ops.setClock(realNow());
      await ops.setTimeZone(zone ?? defaultZone);
      await ops.setNetworkTime(on: true);
    }
    await basicControl(ctx, 'M-4');
  }

  // --- M-12, fallback mode -------------------------------------------------

  Future<void> _m12Fallback(PhaseContext ctx) async {
    final host = ctx.host;
    if (!await referencePointsReachable(ctx)) return;
    final loaded = ctx.keep(
      'pfctl : ancre d’essai (HTTPS du root coupé sauf secours)',
      await ops.loadTestAnchor(fallbackTestRules),
    );
    ctx.check(
      loaded.ok,
      'M-12 : NextDNS coupé pour le moteur (ancre pf d’essai)',
      detail: loaded.tail(2),
    );
    try {
      // The firewall only cuts new connections: restart the engine.
      ctx.keep('pkill -9 moteur', await ops.killEngineOnly());
      // A query while the engine restarts would time out too: wait for it
      // first, or fail-closed would pass for the wrong reason.
      final restarted = await ctx.waitUntil(
        E2eScenario.settleTime,
        () async => (await host.verroudns(['status'])).ok,
      );
      ctx.check(restarted, 'M-12 : moteur relancé sans NextDNS');
      final invented = 'verrou${host.now().microsecondsSinceEpoch}.example.net';
      var last = '';
      final failClosed = await ctx.waitUntil(fallbackDetectTime, () async {
        final p = await host.queryDns(invented);
        last = p.describe();
        return p.timedOut || p.rcode == DnsRcode.servFail;
      });
      ctx.check(
        failClosed,
        'M-12 : nom inconnu en échec quand NextDNS est coupé (fail-closed)',
        detail: last,
      );
      await _base.expectBlocked(ctx, E2eScenario.testDomain);
      CommandOutcome? status;
      final available = await ctx.waitUntil(fallbackDetectTime, () async {
        status = await host.verroudns(['status']);
        return status!.ok &&
            status!.stdout.contains('Mode secours : disponible');
      });
      if (status case final s?) ctx.keep('verroudns status (secours)', s);
      ctx.check(
        available,
        'M-12 : mode secours disponible (activation par le défi : couverte '
        'sur Windows, W-16)',
        detail: status?.tail(8),
      );
    } finally {
      ctx.keep('pfctl : ancre d’essai vidée', await ops.flushTestAnchor());
    }
    final back = await ctx.waitUntil(fallbackDetectTime, () async {
      final s = await host.verroudns(['status']);
      return s.ok &&
          s.stdout.contains('NextDNS (DoH) : joignable') &&
          (await host.queryDns(E2eScenario.controlDomain)).resolved;
    });
    ctx.check(back, 'M-12 : retour automatique à NextDNS');
    await basicControl(ctx, 'M-12 secours');
  }

  // --- M-7 -----------------------------------------------------------------

  /// Sleeps for [wakeAfter] and checks the engine after the wake (M-7, and
  /// P-3 of `verroudns-e2e proprio`).
  Future<void> sleepCheck(PhaseContext ctx, String tag) async {
    if (ops.onCi) {
      ctx.warn('$tag : veille', 'pas sur une machine CI (le job serait perdu)');
      return;
    }
    final r = await ops.sleepAndWake(wakeAfter);
    if (r.error case final error?) {
      ctx.warn('$tag : veille', 'refusée : $error');
      return;
    }
    final slept = r.slept;
    if (slept < const Duration(seconds: 20)) {
      ctx.warn(
        '$tag : veille',
        'la machine ne s’est pas mise en veille (machine virtuelle ?)',
      );
      return;
    }
    ctx.ok('$tag : veille de ${slept.inSeconds} s puis réveil');
    final up = await ctx.waitUntil(const Duration(minutes: 1), () async {
      await ctx.host.flushDnsCache();
      return (await ctx.host.queryDns(E2eScenario.testDomain)).blocked &&
          (await ctx.host.queryDns(E2eScenario.controlDomain)).resolved;
    });
    ctx.check(up, '$tag : contrôle de base conforme dans la minute du réveil');
    final clock = await ops.engineClock();
    ctx.check(
      clock != null &&
          clock.trustedTime != null &&
          clock.now.difference(ctx.host.now()).abs() < clockTolerance,
      '$tag : heure fiable juste après le réveil',
      detail: clock == null ? 'moteur muet' : '${clock.now}',
    );
  }

  /// Whether root (as the engine) reaches at least 2 reference points; when
  /// not, notes that the fallback can never work on this machine.
  Future<bool> referencePointsReachable(PhaseContext ctx) async {
    final reachable = <String>[];
    for (final ip in referencePointIps) {
      if (await ctx.host.tcpOpens(ip, 443, probeTimeout)) reachable.add(ip);
    }
    if (reachable.length >= 2) {
      ctx.ok(
        'Points de référence du mode secours joignables en root',
        reachable.join(', '),
      );
      return true;
    }
    ctx.warn(
      'Mode secours',
      'IMPOSSIBLE sur cette machine : en root, seulement '
          '${reachable.length} point(s) de référence joignable(s) sur '
          '${referencePointIps.join(', ')} (il en faut 2). Une règle pf '
          'de cette machine (ancre d’un autre outil), ou de l’hôte pour une '
          'VM, les bloque aussi pour le moteur : le mode secours ne pourra '
          'jamais devenir disponible, et ses DoH de secours (1.1.1.1, '
          '8.8.8.8) seraient injoignables.',
    );
    return false;
  }

  /// Notes the top-level `pf` anchors before the run (other tools' too).
  Future<void> recordAnchors(PhaseContext ctx) async {
    final anchors = await ops.pfAnchors();
    ctx
      ..data[_anchorsData] = anchors.join('\n')
      ..ok(
        'Ancres pf présentes avant l’essai',
        anchors.isEmpty ? 'aucune' : anchors.join(', '),
      );
  }

  // --- pf anchors of other tools (M-14, M-20) ------------------------------

  Future<void> expectOtherAnchorsKept(PhaseContext ctx, String when) async {
    final before = (ctx.data[_anchorsData] ?? '')
        .split('\n')
        .where((a) => a.isNotEmpty && a != _testAnchorRoot)
        .toList();
    if (before.isEmpty) return;
    final now = await ops.pfAnchors();
    final missing = [
      for (final a in before)
        if (!now.contains(a)) a,
    ];
    ctx.check(
      missing.isEmpty,
      'Ancres pf des autres outils toujours chargées ($when) : '
      '${before.join(', ')}',
      detail: missing.isEmpty ? null : 'manquent : ${missing.join(', ')}',
    );
  }

  // --- M-17 ----------------------------------------------------------------

  Future<void> _m17StateAndUninstall(PhaseContext ctx) async {
    final modes = await ops.fileModes();
    final dataMode = modes['Dossier de données'];
    ctx.check(
      (dataMode ?? '').startsWith('drwx--x--x root:'),
      'M-17 : droits du dossier de données (drwx--x--x root)',
      detail: dataMode ?? 'absent',
    );
    final adminMode = await ops.fileMode(layout.dataPaths.adminToken.path);
    ctx.check(
      (adminMode ?? '').startsWith('-rw------- root:'),
      'M-17 : droits d’admin.token (-rw------- root)',
      detail: adminMode ?? 'absent',
    );
    final clientToken = await ops.readTextFile(
      layout.dataPaths.clientToken.path,
    );
    final clientLen = clientToken?.trim().length ?? 0;
    ctx.check(
      clientLen == 64,
      'M-17 : client.token lisible (64 caractères)',
      detail: clientLen == 0 ? 'illisible' : '$clientLen caractères',
    );
    final wroteClient = await ops.tryWriteFileAsUser(
      layout.dataPaths.clientToken.path,
      'x',
    );
    ctx.check(
      !wroteClient,
      'M-17 : écriture dans client.token refusée sans root',
    );
    if (ops.invokingUser case final user?) {
      final listed = ctx.keep(
        'ls du dossier de données ($user)',
        await ops.runAsUser('/bin/ls', [layout.dataDir]),
      );
      ctx.check(
        !listed.ok,
        'M-17 : listage du dossier de données refusé sans root',
        detail: listed.tail(2),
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
    final stateOnly = ctx.keep('rm state.json*', await ops.deleteStateFiles());
    ctx
      ..check(
        stateOnly.ok,
        'M-17 : fichiers state.json* effacés en root',
        detail: stateOnly.tail(2),
      )
      ..keep('pkill -9 moteur', await ops.killEngineOnly());
    await _base.expectStateRestored(ctx, 'M-17', degradedWaitTime);

    // Both folders: nothing resolves any more (D8).
    final erased = ctx.keep(
      'rm state.json* et copie',
      await ops.deleteStateFiles(withCopy: true),
    );
    ctx.check(
      erased.ok,
      'M-17 : état et copie de secours effacés en root',
      detail: erased.tail(2),
    );
    final engineKilled = await ops.killEngineOnly();
    ctx.keep('pkill -9 moteur', engineKilled);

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
      'M-17 : moteur en mode dégradé après effacement des deux',
      detail: lastStatus?.tail(),
    );

    await _base.expectNothingResolves(ctx, 'M-17');

    final refused = await ctx.cli(['uninstall']);
    ctx.check(
      !refused.ok,
      'M-17 : uninstall refusé juste après (délai du mode dégradé)',
      detail: refused.tail(2),
    );

    final degradedWait = kDegradedUninstallDelay + const Duration(seconds: 15);
    ctx.progress(
      '  … attente du délai du mode dégradé (${degradedWait.inSeconds} s)',
    );
    await ctx.host.sleep(degradedWait);

    // M-16 (F5): still refused without the admin token once uninstall is
    // otherwise allowed.
    final api = await ops.postUninstallWithoutAdmin();
    ctx.check(
      api.statusCode == 403 && api.body.contains('ADMIN_TOKEN_REQUIRED'),
      'M-16 : POST /v1/uninstall sans jeton admin refusé hors verrou (403)',
      detail: 'HTTP ${api.statusCode} : ${api.body}',
    );

    // In degraded mode uninstall is allowed once the delay has passed: set
    // lockEnd in the past so the base helper does not wait for the lock.
    ctx.data[E2eScenario.lockData] = ctx.host
        .now()
        .subtract(const Duration(minutes: 1))
        .toIso8601String();
    await _base.uninstall(ctx);
    await expectOtherAnchorsKept(ctx, 'après la désinstallation');
  }

  /// Locks `test` again when the lock of C has run out.
  Future<void> _ensureLock(PhaseContext ctx) async {
    final lockEnd = DateTime.tryParse(ctx.data[E2eScenario.lockData] ?? '');
    if (lockEnd != null &&
        lockEnd.isAfter(ctx.host.now().add(const Duration(minutes: 3)))) {
      return;
    }
    if (lockEnd != null && lockEnd.isAfter(ctx.host.now())) {
      // Still locked, but too short for the phase: wait for its end.
      await ctx.host.sleep(lockEnd.difference(ctx.host.now()));
    }
    await _base.lockTenMinutes(ctx);
    ctx.data[E2eScenario.lockData] = ctx.host
        .now()
        .add(bypassLock)
        .toIso8601String();
  }

  static String? _line(String text, String prefix) {
    for (final line in text.split('\n')) {
      if (line.trim().startsWith(prefix)) return line.trim();
    }
    return null;
  }

  // --- Helpers -------------------------------------------------------------

  /// Basic check after each bypass attempt: `example.org` still blocked and
  /// `example.com` still resolved through `127.0.0.1`.
  Future<void> basicControl(PhaseContext ctx, String tag) async {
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

  static bool _digAnswered(CommandOutcome r) {
    if (!r.ok) return false;
    for (final line in r.stdout.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith(';')) continue;
      return true;
    }
    return false;
  }

  static String _insertBeforeAnchor(String conf) => conf.replaceFirstMapped(
    _anchorCallPattern,
    (m) => '${BypassArtifacts.pfPassRule}\n${m[0]}',
  );

  static String _insertAfterAnchor(String conf) {
    final base = conf.endsWith('\n') ? conf : '$conf\n';
    return '$base${BypassArtifacts.pfPassRule}\n';
  }
}
