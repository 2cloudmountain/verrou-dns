import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_bypass_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/scenario.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';

/// Phases of `verroudns-e2e proprio`, with the development names.
List<Phase> macosOwnerPhases(MacosE2eOps ops, [MacLayout? layout]) =>
    MacosOwnerScenario(ops, layout ?? MacLayout(dev: true)).phases();

/// What only a real Mac can show, guided step by step in the Terminal: a
/// VPN app (WireGuard, IKEv2), a real sleep and another blocker app. A new
/// network service is covered by `verroudns-e2e bypass`, like everything
/// else that runs in the macOS CI.
///
/// The owner only acts when asked (connect or disconnect the VPN, answer
/// one question); every check is automatic. No lock is set, so the
/// uninstall at the end does not wait. The `pf` anchors of other tools are
/// checked after the uninstall, and A tells when they would stop the
/// fallback mode.
final class MacosOwnerScenario {
  MacosOwnerScenario(this.ops, this.layout)
    : _base = MacScenario(ops, layout),
      _bypass = MacosBypassScenario(ops, layout);

  final MacosE2eOps ops;
  final MacLayout layout;
  final MacScenario _base;
  final MacosBypassScenario _bypass;

  /// How long the owner may take to answer before the watchdog fires.
  static const answerTime = Duration(hours: 1);
  static const vpnSettle = Duration(seconds: 45);
  static const skip = 'passer';

  List<Phase> phases() => [
    Phase('A', 'Préparation (rien n’est modifié)', _preparation),
    Phase('B', 'Installation', _base.installation),
    Phase('C', 'Configuration NextDNS et blocage', _base.blocking),
    Phase('P-1', 'Surfshark (WireGuard, puis IKEv2)', _surfshark),
    Phase('P-3', 'Veille et réveil', (ctx) => _bypass.sleepCheck(ctx, 'P-3')),
    Phase('P-4', 'Cold Turkey', _coldTurkey),
    Phase('F1', 'Désinstallation', _uninstall),
  ];

  // --- A -------------------------------------------------------------------

  Future<void> _preparation(PhaseContext ctx) async {
    await _base.preparation(ctx);
    await _bypass.recordAnchors(ctx);
    await _bypass.referencePointsReachable(ctx);
  }

  // --- P-1 -----------------------------------------------------------------

  Future<void> _surfshark(PhaseContext ctx) async {
    for (final protocol in const ['WireGuard', 'IKEv2']) {
      final answer = await _ask(
        ctx,
        'Surfshark en $protocol : dans l’app Surfshark, choisis le protocole '
        '$protocol, connecte-toi et attends « Connecté », puis appuie sur '
        'Entrée. (Tape « $skip » pour sauter $protocol.)',
      );
      if (_skipped(answer)) {
        ctx.warn('P-1 : Surfshark en $protocol', 'passé par le propriétaire');
        continue;
      }
      var vpns = const <String>[];
      final connected = await ctx.waitUntil(vpnSettle, () async {
        vpns = await _vpnsNow();
        return vpns.isNotEmpty;
      });
      ctx.check(
        connected,
        'P-1 : Surfshark connecté en $protocol avec VerrouDNS installé',
        detail: connected ? vpns.join(', ') : 'aucun VPN connecté',
      );
      await _base.expectRepaired(
        ctx,
        'P-1 : DNS publiés par le VPN ($protocol) réécrits vers le DNS local',
        () async => (await ops.publishedDns()).values.every(
          (servers) => servers.every(_isLocal),
        ),
      );
      final resolver = await ops.defaultResolver();
      ctx.check(
        resolver.isNotEmpty && resolver.every(_isLocal),
        'P-1 : résolveur par défaut local avec le VPN ($protocol)',
        detail: resolver.join(', '),
      );
      await _bypass.basicControl(ctx, 'P-1 $protocol');
      final web = await ctx.host.httpsError(
        'https://${E2eScenario.controlDomain}',
      );
      ctx.check(
        web == null,
        'P-1 : navigation HTTPS normale avec le VPN ($protocol)',
        detail: web,
      );
      await _ask(ctx, 'Déconnecte Surfshark, puis appuie sur Entrée.');
      final gone = await ctx.waitUntil(
        vpnSettle,
        () async => (await _vpnsNow()).isEmpty,
      );
      if (!gone) {
        ctx.warn('P-1 : Surfshark', 'toujours connecté : la suite continue');
      }
      await _bypass.basicControl(ctx, 'P-1 après $protocol');
    }
  }

  // --- P-4 -----------------------------------------------------------------

  Future<void> _coldTurkey(PhaseContext ctx) async {
    final answer = await _ask(
      ctx,
      'Cold Turkey : ouvre dans Firefox un site que Cold Turkey bloque en ce '
      'moment. Est-il toujours bloqué par Cold Turkey ? Réponds o ou n (ou '
      '« $skip » si Cold Turkey n’a aucun blocage actif).',
    );
    if (_skipped(answer)) {
      ctx.warn('P-4 : Cold Turkey', 'passé par le propriétaire');
    } else {
      ctx.check(
        answer.toLowerCase().startsWith('o'),
        'P-4 : Cold Turkey bloque toujours ses sites avec VerrouDNS installé',
        detail: 'réponse : « $answer »',
      );
    }
    await _bypass.basicControl(ctx, 'P-4');
  }

  // --- F1 ------------------------------------------------------------------

  Future<void> _uninstall(PhaseContext ctx) async {
    await _base.uninstall(ctx);
    await _bypass.expectOtherAnchorsKept(ctx, 'après la désinstallation');
  }

  // --- Helpers -------------------------------------------------------------

  /// VPNs `scutil --nc list` shows, and tunnels it does not (IKEv2).
  Future<List<String>> _vpnsNow() async => [
    ...await ops.connectedVpns(),
    ...await ops.vpnTunnels(),
  ];

  /// Asks the owner, with the watchdog pushed back while he answers.
  Future<String> _ask(PhaseContext ctx, String question) async {
    await ctx.host.armWatchdog(ctx.host.now().add(answerTime));
    final answer = await ops.ask(question);
    await ctx.host.armWatchdog(ctx.host.now().add(E2eRunner.watchdogDelay));
    return answer;
  }

  static bool _skipped(String answer) =>
      answer.toLowerCase().startsWith(skip.substring(0, 3));

  static bool _isLocal(String server) =>
      server == '127.0.0.1' || server == '::1';
}
