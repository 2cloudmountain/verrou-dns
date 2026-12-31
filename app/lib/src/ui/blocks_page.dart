import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/block_editor_page.dart';
import 'package:verroudns_app/src/ui/block_transfer.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The blocks (PLAN §2.2): active now, locked, and a way to add one.
class BlocksPage extends ConsumerWidget {
  const BlocksPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final blocks = ref.watch(blocksProvider);
    final readOnly = ref.watch(engineReadOnlyProvider);
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        // Wraps: the buttons go below the title in a narrow window.
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 16,
          runSpacing: 8,
          children: [
            Text('Blocs', style: Theme.of(context).textTheme.headlineSmall),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton(
                  key: const ValueKey('export-blocks'),
                  // The degraded engine does not know the blocks: it refuses.
                  onPressed: readOnly
                      ? null
                      : () => showExportBlocksDialog(context),
                  child: const Text('Exporter'),
                ),
                OutlinedButton(
                  key: const ValueKey('import-blocks'),
                  onPressed: readOnly
                      ? null
                      : () => showImportBlocksDialog(context),
                  child: const Text('Importer'),
                ),
                FilledButton.icon(
                  key: const ValueKey('new-block'),
                  icon: const Icon(Icons.add),
                  onPressed: readOnly ? null : () => _newBlock(context, ref),
                  label: const Text('Nouveau bloc'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (blocks.value case final list?)
          if (list.isEmpty)
            const Notice(
              'Aucun bloc. Créez-en un, par exemple à partir d’un modèle '
              '(YouTube, Reddit…).',
            )
          else
            for (final view in list) _BlockCard(view)
        else if (blocks.error case final error?)
          Notice(errorMessage(error), kind: NoticeKind.error)
        else
          const Center(child: CircularProgressIndicator()),
      ],
    );
  }

  Future<void> _newBlock(BuildContext context, WidgetRef ref) async {
    final choice = await showDialog<_NewBlockChoice>(
      context: context,
      builder: (_) => const _NewBlockDialog(),
    );
    if (choice == null || !context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => BlockEditorPage.create(template: choice.template),
      ),
    );
  }
}

class _BlockCard extends StatelessWidget {
  const _BlockCard(this.view);

  final BlockView view;

  @override
  Widget build(BuildContext context) {
    final block = view.block;
    final scheme = Theme.of(context).colorScheme;
    final lock = block.lock;
    final count = block.domains.length;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: Icon(
          lock == null
              ? (block.pendingLock != null ? Icons.schedule : Icons.block)
              : view.lockInForce
              ? Icons.lock
              : Icons.lock_clock,
          color: view.active ? scheme.primary : scheme.onSurfaceVariant,
        ),
        title: Text(block.name),
        subtitle: Text(
          [
            '$count ${plural(count, 'domaine', 'domaines')}',
            if (!block.enabled)
              'désactivé'
            else
              scheduleSummary(block.schedule),
            if (block.enableAt case final at?)
              'démarre le ${formatDateTime(at)}',
            if (lock != null && lock.isDuringSlots)
              'verrouillé pendant les créneaux '
                  '(${view.lockInForce ? 'en vigueur' : 'suspendu'})'
            else if (lock?.until case final until?)
              'verrouillé jusqu’au ${formatDateTime(until)}',
            if (block.pendingLock case final pending?)
              'verrou programmé le ${formatDateTime(pending.startsAt)}',
            if (lock?.exitState case CountdownRunning(:final endsAt))
              'sortie en cours (fin le ${formatDateTime(endsAt)})',
          ].join(' · '),
        ),
        trailing: Chip(
          label: Text(view.active ? 'Actif' : 'Inactif'),
          backgroundColor: view.active ? scheme.primaryContainer : null,
        ),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => BlockEditorPage(initial: view),
          ),
        ),
      ),
    );
  }
}

/// A template, or an empty block (`template == null`).
final class _NewBlockChoice {
  const _NewBlockChoice(this.template);

  final BlockTemplate? template;
}

class _NewBlockDialog extends ConsumerWidget {
  const _NewBlockDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final templates = ref.watch(templatesProvider);
    void choose(BlockTemplate? t) =>
        Navigator.of(context).pop(_NewBlockChoice(t));
    return SimpleDialog(
      title: const Text('Nouveau bloc'),
      children: [
        SimpleDialogOption(
          onPressed: () => choose(null),
          child: const ListTile(
            leading: Icon(Icons.edit_note),
            title: Text('Bloc vide'),
            subtitle: Text('Choisir soi-même les domaines.'),
          ),
        ),
        const Divider(),
        if (templates.value case final list?)
          for (final (kind, title, icon) in const [
            (TemplateKind.category, 'Catégories', Icons.category_outlined),
            (TemplateKind.service, 'Sites et applications', Icons.copy_all),
          ])
            if (list.where((t) => t.kind == kind).toList() case final group
                when group.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (kind == TemplateKind.category)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 24),
                  child: Text(
                    'Les sites les plus connus, pas tous. La liste se '
                    'complète ensuite.',
                  ),
                ),
              for (final template in group)
                SimpleDialogOption(
                  onPressed: () => choose(template),
                  child: ListTile(
                    leading: Icon(icon),
                    title: Text(template.name),
                    subtitle: Text(
                      template.description.isNotEmpty
                          ? template.description
                          : '${template.domains.length} domaines',
                    ),
                  ),
                ),
            ] else if (templates.error case final error?)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(errorMessage(error)),
              )
            else
              const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              ),
      ],
    );
  }
}
