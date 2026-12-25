import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/state/navigation.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The engine's status (PLAN §2.2): mode, DNS server,
/// anti-bypass list, trusted time.
class StatusPage extends ConsumerWidget {
  const StatusPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(statusProvider);
    final status = snapshot.status;
    if (status == null) {
      return Center(
        child: snapshot.isLoading
            ? const Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 16),
                  Text('Connexion au moteur…'),
                ],
              )
            : const _NeverReached(),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text('Statut', style: Theme.of(context).textTheme.headlineSmall),
        const SizedBox(height: 16),
        if (!kSupportedApiVersions.contains(status.apiVersion))
          const Notice(
            'Cette application est trop ancienne pour ce moteur : '
            'mettez-la à jour. Elle reste en lecture seule.',
            kind: NoticeKind.warning,
          ),
        if (status.pendingUpdate case final update?)
          Notice(_pendingUpdateLine(update)),
        _ModeCard(status),
        _BlocksCard(status),
        _EngineCard(snapshot),
      ],
    );
  }
}

class _NeverReached extends StatelessWidget {
  const _NeverReached();

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 560),
    child: const Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.cloud_off, size: 48),
        SizedBox(height: 16),
        Text(
          'L’app n’a pas encore pu joindre le moteur VerrouDNS. Elle réessaie '
          'toute seule. Le moteur doit être installé (service système), ou '
          'lancé à la main avec « verroudns run --dry-run ».',
          textAlign: TextAlign.center,
        ),
      ],
    ),
  );
}

class _ModeCard extends StatelessWidget {
  const _ModeCard(this.status);

  final EngineStatus status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, color) = switch (status.mode) {
      EngineMode.normal => (Icons.verified_user, scheme.primary),
      EngineMode.degraded ||
      EngineMode.unknown => (Icons.gpp_maybe, scheme.error),
    };
    return SectionCard(
      title: 'Mode : ${modeLabel(status.mode)}',
      icon: icon,
      iconColor: color,
      children: [
        Text(modeExplanation(status.mode)),
        if (status.degradedSince case final since?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('Mode dégradé depuis le ${formatDateTime(since)}.'),
          ),
        if (!status.dnsReachable && status.mode != EngineMode.degraded) ...[
          const SizedBox(height: 12),
          const Notice(
            'Aucun serveur DNS ne répond : plus aucun site ne s’ouvre '
            '(blocage par défaut). Le moteur réessaie tout seul.',
            kind: NoticeKind.warning,
          ),
        ],
        if (status.bypassList?.warning case final warning?) ...[
          const SizedBox(height: 12),
          Notice(warning, kind: NoticeKind.warning),
        ],
        if (status.systemError case final error?) ...[
          const SizedBox(height: 12),
          Notice('Application au système : $error', kind: NoticeKind.error),
        ],
      ],
    );
  }
}

class _BlocksCard extends ConsumerWidget {
  const _BlocksCard(this.status);

  final EngineStatus status;

  @override
  Widget build(BuildContext context, WidgetRef ref) => SectionCard(
    title: 'Blocs',
    icon: Icons.block,
    trailing: TextButton(
      onPressed: () =>
          ref.read(homeTabProvider.notifier).select(HomeTab.blocks),
      child: const Text('Voir les blocs'),
    ),
    children: [
      InfoRow('Blocs', '${status.blockCount}'),
      InfoRow('Actifs maintenant', '${status.activeBlockCount}'),
      InfoRow('Verrouillés', '${status.lockedBlockCount}'),
    ],
  );
}

class _EngineCard extends ConsumerWidget {
  const _EngineCard(this.snapshot);

  final StatusSnapshot snapshot;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = snapshot.status!;
    final monotonic = ref.watch(monotonicClockProvider);
    final failingSince = status.dnsFailingSince;
    final since = failingSince == null
        ? ''
        : ' depuis ${formatTime(failingSince)}';
    return SectionCard(
      title: 'Moteur',
      icon: Icons.dns_outlined,
      children: [
        InfoRow('Version', _engineVersion(status)),
        InfoRow('Application au système', status.systemAdapter),
        Ticking(
          builder: (_) => InfoRow(
            'Heure fiable',
            status.trustedTime == null
                ? 'Pas encore reçue : les verrous ne peuvent pas expirer et '
                      'les plannings verrouillés sont considérés comme actifs.'
                : formatDateTime(snapshot.engineNow(monotonic())!),
            isError: status.trustedTime == null,
          ),
        ),
        InfoRow(
          'Serveur DNS',
          status.dnsReachable
              ? status.dnsServer ?? 'Joignable'
              : 'Aucun ne répond$since',
          isError: !status.dnsReachable,
        ),
        if (status.bypassList case final list?)
          InfoRow(
            'Liste anti-contournement',
            _bypassListLine(list),
            isError: list.updatedAt == null,
          ),
      ],
    );
  }
}

String _engineVersion(EngineStatus status) {
  final build = status.build > 0 ? '+${status.build}' : '';
  return '${status.version}$build (${status.buildMode})';
}

String _pendingUpdateLine(PendingUpdateView update) {
  final readyAt = update.readyAt;
  final tail = readyAt != null
      ? ' : installée le ${formatDateTime(readyAt)}'
      : ' (le délai commencera dès que l’heure fiable sera connue)';
  return 'Mise à jour ${update.version}+${update.build} en attente$tail';
}

String _bypassListLine(BypassListStatus list) => switch (list.updatedAt) {
  null => 'Absente',
  final at => '${list.domainCount} domaines, du ${formatDateTime(at)}',
};
