import 'dart:io';

import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/e2e/dns_probe.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_bypass_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/storage/bootstrap_store.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/open_file_limit.dart';

/// Phases of `verroudns-e2e coupure`, with the development names.
List<Phase> macosOutagePhases(MacosE2eOps ops, [MacLayout? layout]) =>
    MacosOutageScenario(ops, layout ?? MacLayout(dev: true)).phases();

/// The outage of 2026-12-21 (decisions 022 and 023) on the installed engine:
/// NextDNS accepts TCP and never answers, while applications keep asking.
/// The engine then leaked a socket per attempt until it had no descriptor
/// left, and every application lost DNS for hours.
///
/// Each outage must leave the engine as it was: same process, its open files
/// back to their number, DNS back within seconds. Whatever leaks, known or
/// not, shows in the number of open files.
final class MacosOutageScenario {
  MacosOutageScenario(this.ops, this.layout)
    : _base = MacScenario(ops, layout),
      _bypass = MacosBypassScenario(ops, layout);

  final MacosE2eOps ops;
  final MacLayout layout;
  final MacScenario _base;
  final MacosBypassScenario _bypass;

  static const outages = 3;
  static const wavesPerOutage = 3;

  /// Questions asked at the same time, each for another name (no cache).
  static const queriesPerWave = 100;

  /// Longer than the engine's own DoH timeout (5 s): every query ends.
  static const queryTimeout = Duration(seconds: 8);
  static const muteTime = Duration(minutes: 1);
  static const recoveryTime = Duration(seconds: 20);
  static const releaseTime = Duration(minutes: 1);

  /// Open files allowed above the reference once the network is back: the
  /// connection pool (8 per host) and the commands the engine runs. The
  /// leak left several per query slot, far more over one outage.
  static const tolerance = 20;

  static const _table = 'verrou_muet';

  var _names = 0;

  List<Phase> phases() => [
    Phase('A', 'Préparation (rien n’est modifié)', _base.preparation),
    Phase('B', 'Installation', _base.installation),
    Phase('C', 'Configuration NextDNS et blocage', _base.blocking),
    Phase('R', 'NextDNS muet, $outages fois de suite', _outages),
    Phase('F1', 'Désinstallation', _base.uninstall),
  ];

  /// Lets [addresses] accept a connection (SYN+ACK), then drops all they
  /// send. Without state, so that connections already open go silent too.
  /// Only these addresses: the rest of the machine keeps its network.
  static String muteRules(Iterable<String> addresses) =>
      'table <$_table> const { ${addresses.join(' ')} }\n'
      'pass in quick proto tcp from <$_table> port 443 to any '
      'flags SA/SA no state\n'
      'block drop in quick proto tcp from <$_table> port 443 to any\n';

  Future<void> _outages(PhaseContext ctx) async {
    final log = await ops.readTextFile(layout.jobLog(LaunchdJob.engine)) ?? '';
    ctx.check(
      log.contains('Fichiers ouverts autorisés : $kOpenFileLimit'),
      'Moteur : $kOpenFileLimit fichiers ouverts autorisés',
    );
    // Every address the engine may use, for DNS and for the API.
    final known = BootstrapStore.parse(
      await ops.readTextFile(layout.dataPaths.bootstrap.path) ?? '',
    );
    final addresses = {
      for (final list in known.values) ...list,
      ...DohEndpoint.nextDnsAnycastIps,
    };

    await _wave(ctx);
    final before = await ops.engineOpenFiles();
    if (before == null) ctx.fail('Fichiers ouverts du moteur illisibles');
    ctx.ok('Fichiers ouverts avant la coupure', '${before.count}');

    for (var i = 1; i <= outages; i++) {
      await _outage(ctx, 'coupure $i', addresses, before);
    }

    final after = await ops.readTextFile(layout.jobLog(LaunchdJob.engine));
    ctx.check(
      after != null && !after.contains('Too many open files'),
      'Aucun « Too many open files » dans le journal du moteur',
    );
    final status = await ctx.cli(['status']);
    ctx.check(
      status.ok && status.stdout.contains('NextDNS (DoH) : joignable'),
      'NextDNS joignable à la fin',
      detail: status.ok ? null : status.tail(8),
    );
    await _bypass.basicControl(ctx, 'après les coupures');
  }

  Future<void> _outage(
    PhaseContext ctx,
    String tag,
    Set<String> addresses,
    ({int pid, int count}) before,
  ) async {
    var peak = 0;
    try {
      final loaded = ctx.keep(
        'pfctl : NextDNS muet ($tag)',
        await ops.loadTestAnchor(muteRules(addresses)),
      );
      ctx.check(
        loaded.ok,
        'NextDNS rendu muet ($tag)',
        detail: loaded.ok ? null : loaded.tail(2),
      );
      final mute = await ctx.waitUntil(
        muteTime,
        () async => !_answered(await _ask(ctx)),
      );
      ctx.check(mute, 'Nom inconnu en échec : NextDNS ne répond plus ($tag)');
      // Accepting and silent is what leaked; refusing would prove nothing.
      var accepts = false;
      for (final ip in addresses.where(_isIpv4)) {
        accepts = await ctx.host.tcpOpens(ip, 443, const Duration(seconds: 3));
        if (accepts) break;
      }
      ctx.check(accepts, 'NextDNS accepte toujours les connexions ($tag)');

      for (var wave = 0; wave < wavesPerOutage; wave++) {
        final answered = await _wave(ctx);
        ctx.check(
          answered == 0,
          '$queriesPerWave requêtes sans réponse de NextDNS ($tag)',
          detail: answered == 0 ? null : '$answered réponse(s)',
        );
        final now = await ops.engineOpenFiles();
        if (now != null && now.count > peak) peak = now.count;
      }
    } finally {
      ctx.keep('pfctl : NextDNS rétabli ($tag)', await ops.flushTestAnchor());
    }

    final restored = ctx.host.now();
    final back = await ctx.waitUntil(
      recoveryTime,
      () async => _answered(await _ask(ctx)),
    );
    ctx.check(
      back,
      'DNS revenu en moins de ${recoveryTime.inSeconds} s ($tag)',
      detail: '${ctx.host.now().difference(restored).inSeconds} s',
    );

    ({int pid, int count})? now;
    final released = await ctx.waitUntil(releaseTime, () async {
      now = await ops.engineOpenFiles();
      return now != null && now!.count <= before.count + tolerance;
    }, every: const Duration(seconds: 2));
    ctx
      ..check(
        released,
        'Fichiers ouverts redescendus ($tag)',
        detail:
            '${before.count} avant, $peak au plus fort, '
            '${now?.count ?? '?'} après',
      )
      ..check(
        now?.pid == before.pid,
        'Moteur jamais relancé ($tag)',
        detail: 'PID ${before.pid} → ${now?.pid}',
      );
  }

  /// [queriesPerWave] questions at once; how many got NextDNS's answer.
  Future<int> _wave(PhaseContext ctx) async {
    final answers = await Future.wait([
      for (var i = 0; i < queriesPerWave; i++) _ask(ctx, queryTimeout),
    ]);
    return answers.where(_answered).length;
  }

  Future<DnsProbe> _ask(
    PhaseContext ctx, [
    Duration timeout = const Duration(seconds: 3),
  ]) => ctx.host.queryDns(
    'verrou-coupure-${_names++}.example.net',
    timeout: timeout,
  );

  /// NXDOMAIN is an answer too: these names do not exist.
  static bool _answered(DnsProbe p) =>
      !p.timedOut && p.rcode != DnsRcode.servFail;

  static bool _isIpv4(String ip) =>
      InternetAddress.tryParse(ip)?.type == InternetAddressType.IPv4;
}
