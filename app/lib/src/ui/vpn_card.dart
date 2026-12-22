import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// « Mon VPN » (decision 024, D15): the only VPN the engine lets through.
/// The engine applies the rules; this card explains them.
class VpnCard extends ConsumerStatefulWidget {
  const VpnCard({super.key});

  @override
  ConsumerState<VpnCard> createState() => _VpnCardState();
}

class _VpnCardState extends ConsumerState<VpnCard> {
  var _busy = false;

  Future<void> _run(Future<VpnView> Function() call) async {
    setState(() => _busy = true);
    try {
      await call();
      // The page may be gone (Riverpod refuses `ref` then).
      if (mounted) ref.invalidate(vpnProvider);
    } on ApiException catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _choose(VpnView view, VpnChoice choice) async {
    // Without a lock, a wrong choice is undone at once: nothing to confirm.
    final locked = ref.read(statusProvider).status?.lockedBlockCount ?? 0;
    if (locked > 0 && !await _confirm(view, choice)) return;
    if (!mounted) return;
    final api = ref.read(apiProvider);
    await _run(() => api.setVpn(SetVpnRequest(choice.id)));
  }

  Future<bool> _confirm(VpnView view, VpnChoice choice) async {
    final delay = formatDuration(kLockedVpnChangeDelay);
    final text = choice.id == kNoVpnId
        ? 'Plus aucun VPN ne sera autorisé, tout de suite. Un bloc est '
              'verrouillé : en autoriser un de nouveau prendra $delay.'
        : 'Un bloc est verrouillé : ${choice.name} sera autorisé dans $delay. '
              'En attendant, rien ne change (${view.current.name}). Vous '
              'pourrez annuler.';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          choice.id == kNoVpnId
              ? 'Bloquer tous les VPN ?'
              : 'Autoriser ${choice.name} ?',
        ),
        content: Text(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Retour'),
          ),
          FilledButton(
            key: const ValueKey('vpn-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Confirmer'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final vpn = ref.watch(vpnProvider);
    final enabled = !_busy && !ref.watch(engineReadOnlyProvider);
    return SectionCard(
      title: 'Mon VPN',
      icon: Icons.vpn_lock_outlined,
      children: [
        const Text(
          'Le seul VPN autorisé : les sites des autres sont bloqués. Un bloc '
          'qui contient ses domaines l’emporte toujours.',
        ),
        const SizedBox(height: 12),
        ...switch (vpn) {
          AsyncValue(:final value?) => _content(value, enabled: enabled),
          AsyncValue(:final error?) => [
            Notice(
              error is ApiException ? error.error.message : '$error',
              kind: NoticeKind.warning,
            ),
          ],
          _ => const [Text('Lecture du réglage…')],
        },
      ],
    );
  }

  List<Widget> _content(VpnView view, {required bool enabled}) => [
    Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        for (final choice in view.choices)
          ChoiceChip(
            key: ValueKey('vpn-${choice.id}'),
            label: Text(choice.name),
            selected: choice.id == view.current.id,
            onSelected: !enabled || choice.id == view.current.id
                ? null
                : (_) => _choose(view, choice),
          ),
      ],
    ),
    if (view.pending case final pending?) ...[
      const SizedBox(height: 12),
      Notice(_pendingLine(pending)),
      OutlinedButton(
        key: const ValueKey('vpn-cancel'),
        onPressed: enabled
            ? () => _run(ref.read(apiProvider).cancelVpnChange)
            : null,
        child: const Text('Annuler le changement'),
      ),
    ],
  ];

  static String _pendingLine(PendingVpnView pending) {
    final readyAt = pending.readyAt;
    return readyAt == null
        ? '${pending.vpn.name} en attente : le délai commencera dès que '
              'l’heure fiable sera connue.'
        : '${pending.vpn.name} sera autorisé le ${formatDateTime(readyAt)}, '
              'ou plus tôt si le dernier verrou se termine avant.';
  }
}
