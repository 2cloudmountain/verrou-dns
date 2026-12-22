import 'dart:convert';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';

/// What the local filter scenario does besides the usual host: it cuts the
/// way to the DNS servers and damages the anti-bypass list. One per platform.
abstract interface class LocalFilterOps {
  /// Refuses every connection to [addresses] (IPv4), the engine's included.
  Future<CommandOutcome> cutServers(List<String> addresses);

  /// Undoes [cutServers]. Safe when nothing is cut.
  Future<CommandOutcome> restoreServers(List<String> addresses);

  /// Content of `bypass-list.json`, `null` when it is missing.
  Future<String?> readBypassList();
  Future<CommandOutcome> deleteBypassList();

  /// Replaces the list with something unreadable.
  Future<CommandOutcome> damageBypassList();

  /// `null` when only root or SYSTEM may write the list, else what is wrong.
  Future<String?> bypassListWeakness();
}

/// `verroudns-e2e filtrage` (decision 024, M16): the real anti-bypass list,
/// « Mon VPN », a lost list, a refused installation and the switch between
/// the DNS servers. Same phases on Windows and macOS.
///
/// Disposable GitHub Actions machines only: it changes the machine's routes
/// or firewall, which the rescue does not put back.
final class LocalFilterScenario {
  LocalFilterScenario(this.base, this.ops);

  final E2eScenario base;
  final LocalFilterOps ops;

  static const listedNames = [
    'nordvpn.com',
    'tailscale.com',
    'doh.libredns.gr',
    'dns.google',
    // Under an exception, still blocked.
    'dns.google.com',
    'dns.surfshark.com',
  ];
  static const List<String> openNames = ['github.com', _surfshark];
  static const _surfshark = 'surfshark.com';
  static const _nord = 'nordvpn.com';

  /// Never asked before the cut: the cache cannot answer.
  static const _duringCut = 'wikipedia.org';
  static const _afterCut = 'debian.org';

  static const vpnLock = Duration(minutes: 8);

  /// Cloudflare is tried again every 30 s.
  static const switchTime = Duration(seconds: 75);
  static const listRepairTime = Duration(seconds: 90);

  static List<String> _ipv4(DohEndpoint server) => [
    for (final ip in server.bootstrapIps)
      if (!ip.contains(':')) ip,
  ];

  List<Phase> phases() => [
    Phase('A', 'Préparation (rien n’est modifié)', base.preparation),
    Phase('N-1', 'Installation refusée sans Internet', refusedInstall),
    Phase('B', 'Installation', base.installation),
    Phase('N-2', 'Vraie liste anti-contournement', realList),
    Phase('N-3', '« Mon VPN » sans verrou', vpnWithoutLock),
    Phase('N-4', '« Mon VPN » sous verrou', vpnUnderLock),
    Phase('N-5', 'Fichier de la liste effacé, puis abîmé', lostList),
    Phase('N-6', 'Cloudflare coupé, Google répond', serverSwitch),
    Phase('Z', 'Désinstallation forcée', base.forcedCleanup),
  ];

  // --- N-1 -----------------------------------------------------------------

  Future<void> refusedInstall(PhaseContext ctx) async {
    await _whileCut(ctx, upstreamDohAddresses(), () async {
      final r = await ctx.cli(['install']);
      ctx.check(
        !r.ok && r.text.contains('anti-contournement'),
        'install refusé : liste impossible à télécharger',
        detail: r.tail(3),
      );
    });
    await base.compareWithBefore(ctx);
  }

  // --- N-2 -----------------------------------------------------------------

  Future<void> realList(PhaseContext ctx) async {
    await base.addTestBlock(ctx);
    for (final name in listedNames) {
      await base.expectBlocked(ctx, name);
    }
    for (final name in openNames) {
      await _expectOpen(ctx, name);
    }
  }

  // --- N-3 -----------------------------------------------------------------

  Future<void> vpnWithoutLock(PhaseContext ctx) async {
    await _setVpn(ctx, 'nordvpn', pending: false);
    await _expectOpen(ctx, _nord);
    await base.expectBlocked(ctx, _surfshark);
    await _setVpn(ctx, kNoVpnId, pending: false);
    await base.expectBlocked(ctx, _nord);
    await base.expectBlocked(ctx, _surfshark);
    await _setVpn(ctx, kDefaultVpnId, pending: false);
    await _expectOpen(ctx, _surfshark);
    await base.expectBlocked(ctx, _nord);
  }

  // --- N-4 -----------------------------------------------------------------

  Future<void> vpnUnderLock(PhaseContext ctx) async {
    final lock = await ctx.cli([
      'lock',
      'add',
      'test',
      '--for',
      '${vpnLock.inMinutes}m',
    ]);
    ctx.check(
      lock.ok,
      'Verrou de ${vpnLock.inMinutes} min posé',
      detail: lock.tail(),
    );
    const delay = Duration(seconds: 15);

    await _setVpn(ctx, 'nordvpn', pending: true);
    await base.expectBlocked(ctx, _nord);
    await _expectOpen(ctx, _surfshark);
    final cancel = await ctx.cli(['vpn', 'cancel']);
    ctx.check(
      cancel.ok && !cancel.stdout.contains('en attente'),
      'Changement de VPN annulé',
      detail: cancel.tail(3),
    );
    await ctx.host.sleep(kLockedVpnChangeDelay + delay);
    await base.expectBlocked(ctx, _nord);
    await _expectOpen(ctx, _surfshark);

    await _setVpn(ctx, 'nordvpn', pending: true);
    await ctx.host.sleep(kLockedVpnChangeDelay);
    await _expectOpen(ctx, _nord);
    await base.expectBlocked(ctx, _surfshark);

    // Hardening is immediate; going back is not.
    await _setVpn(ctx, kNoVpnId, pending: false);
    await base.expectBlocked(ctx, _nord);
    await _setVpn(ctx, kDefaultVpnId, pending: true);
    await base.expectBlocked(ctx, _surfshark);
    await ctx.host.sleep(kLockedVpnChangeDelay);
    await _expectOpen(ctx, _surfshark);

    // A block wins over the chosen VPN.
    final block = await ctx.cli([
      'block',
      'add',
      '--id',
      'vpn',
      '--name',
      'VPN',
      '--domain',
      _surfshark,
    ]);
    ctx.check(block.ok, 'Bloc $_surfshark créé', detail: block.tail());
    await base.expectBlocked(ctx, _surfshark);
  }

  Future<void> _setVpn(
    PhaseContext ctx,
    String id, {
    required bool pending,
  }) async {
    final r = await ctx.cli(['vpn', 'set', id]);
    ctx.check(
      r.ok && r.stdout.contains('en attente') == pending,
      'VPN « ${vpnName(id)} » : ${pending ? 'en attente' : 'tout de suite'}',
      detail: r.tail(3),
    );
  }

  // --- N-5 -----------------------------------------------------------------

  Future<void> lostList(PhaseContext ctx) async {
    final weakness = await ops.bypassListWeakness();
    ctx.check(
      weakness == null,
      'Liste modifiable par root ou SYSTEM seulement',
      detail: weakness,
    );

    final deleted = ctx.keep('liste effacée', await ops.deleteBypassList());
    ctx.check(deleted.ok, 'Fichier de la liste effacé', detail: deleted.tail());
    await base.expectBlocked(ctx, E2eScenario.testDomain);
    await base.expectBlocked(ctx, listedNames.first);
    await _expectListRepaired(ctx, 'effacée');

    // The engine keeps its list in memory: only a restart reads the file.
    final damaged = ctx.keep('liste abîmée', await ops.damageBypassList());
    ctx
      ..check(
        damaged.ok && !_isValid(await ops.readBypassList()),
        'Fichier de la liste abîmé',
        detail: damaged.tail(),
      )
      ..keep('moteur tué', await ctx.host.killEngineProcesses());
    await base.expectBlocked(ctx, E2eScenario.testDomain);
    await _expectListRepaired(ctx, 'abîmée');
    await base.expectBypassListReady(ctx);
    await base.expectBlocked(ctx, listedNames.first);
  }

  Future<void> _expectListRepaired(PhaseContext ctx, String how) async {
    final back = await ctx.waitUntil(
      listRepairTime,
      () async => _isValid(await ops.readBypassList()),
      every: const Duration(seconds: 3),
    );
    ctx.check(back, 'Liste $how : fichier rétabli');
  }

  static bool _isValid(String? content) {
    if (content == null) return false;
    try {
      final json = jsonDecode(content);
      return json is Map<String, Object?> &&
          json['domains'] is List<Object?> &&
          (json['domains']! as List<Object?>).length >= kMinBypassListDomains;
    } on FormatException {
      return false;
    }
  }

  // --- N-6 -----------------------------------------------------------------

  Future<void> serverSwitch(PhaseContext ctx) async {
    await _expectServer(ctx, 'Cloudflare');
    await _whileCut(ctx, _ipv4(DohEndpoint.cloudflare()), () async {
      await _expectOpen(ctx, _duringCut);
      await _expectServer(ctx, 'Google');
      await base.expectBlocked(ctx, E2eScenario.testDomain);
    });
    await _expectServer(ctx, 'Cloudflare');
    await _expectOpen(ctx, _afterCut);
  }

  Future<void> _expectServer(PhaseContext ctx, String name) async {
    CommandOutcome? last;
    final used = await ctx.waitUntil(switchTime, () async {
      final status = await ctx.host.verroudns(['status']);
      last = status;
      return status.ok && status.stdout.contains('DNS : $name joignable');
    }, every: const Duration(seconds: 2));
    ctx.check(used, 'Serveur DNS utilisé : $name', detail: last?.tail(8));
  }

  // --- Shared --------------------------------------------------------------

  Future<void> _whileCut(
    PhaseContext ctx,
    List<String> addresses,
    Future<void> Function() body,
  ) async {
    final ips = [
      for (final ip in addresses)
        if (!ip.contains(':')) ip,
    ];
    try {
      final cut = ctx.keep('serveurs DNS coupes', await ops.cutServers(ips));
      final open = await ctx.host.tcpOpens(
        ips.first,
        443,
        const Duration(seconds: 3),
      );
      ctx.check(
        cut.ok && !open,
        'Serveurs DNS coupés (${ips.join(', ')})',
        detail: cut.ok ? null : cut.tail(3),
      );
      await body();
    } finally {
      ctx.keep('serveurs DNS retablis', await ops.restoreServers(ips));
    }
  }

  Future<void> _expectOpen(PhaseContext ctx, String name) async {
    var last = 'pas encore interrogé';
    final open = await ctx.waitUntil(E2eScenario.settleTime, () async {
      final p = await ctx.host.queryDns(name);
      last = p.describe();
      return p.resolved;
    });
    ctx.check(open, '$name résolu', detail: last);
  }
}
