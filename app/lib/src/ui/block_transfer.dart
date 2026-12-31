import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

// Export and import of the blocks, without their locks. The engine decides
// what an import does; these dialogs show its answer before anything changes.

/// Name offered for the export file.
const kExportFileName = 'verroudns-blocs.json';

const double _dialogWidth = 560;

/// Exports the blocks to the clipboard or to a file.
Future<void> showExportBlocksDialog(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const _ExportDialog());

/// Imports blocks from a file or a pasted text. A click outside does not
/// close it: the pasted text would be lost, or the outcome of a running
/// import never shown.
Future<void> showImportBlocksDialog(BuildContext context) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => const _ImportDialog(),
);

String _blockCount(int count) => '$count ${plural(count, 'bloc', 'blocs')}';

class _ExportDialog extends ConsumerStatefulWidget {
  const _ExportDialog();

  @override
  ConsumerState<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends ConsumerState<_ExportDialog> {
  /// `null` until the engine answers.
  BlockExportBundle? _bundle;

  /// Why the export could not be imported back, `null` when it could.
  String? _refusal;
  Object? _error;

  /// What the last action did.
  String? _done;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_fetch());
  }

  Future<void> _fetch() async {
    try {
      final bundle = await ref.read(apiProvider).exportBlocks();
      final refusal = BlockExportBundle.importRefusal(bundle.encode());
      if (!mounted) return;
      setState(() {
        _bundle = bundle;
        _refusal = refusal;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  /// Runs [action], then shows the message it returns (`null`: nothing was
  /// done).
  Future<void> _run(Future<String?> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _done = null;
    });
    try {
      final done = await action();
      if (mounted) setState(() => _done = done);
    } on Object catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copy(BlockExportBundle bundle) => _run(() async {
    // May fail: on Windows, another program can hold the clipboard.
    await Clipboard.setData(ClipboardData(text: bundle.encode()));
    return 'Copié dans le presse-papiers.';
  });

  Future<void> _save(BlockExportBundle bundle) => _run(() async {
    final path = await ref
        .read(blockFilesProvider)
        .save(kExportFileName, bundle.encode());
    return path == null ? null : 'Enregistré : $path';
  });

  @override
  Widget build(BuildContext context) {
    final bundle = _bundle;
    final count = bundle?.blocks.length ?? 0;
    return AlertDialog(
      scrollable: true,
      title: const Text('Exporter les blocs'),
      content: SizedBox(
        width: _dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_error case final error?)
              Notice(errorMessage(error), kind: NoticeKind.error)
            else if (_done case final done?)
              Notice(done),
            if (bundle == null) ...[
              if (_error == null)
                const Center(child: CircularProgressIndicator()),
            ] else if (count == 0)
              const Text('Aucun bloc : il n’y a rien à exporter.')
            else ...[
              Text(
                '${_blockCount(count)} à exporter, avec '
                '${plural(count, 'ses', 'leurs')} domaines et '
                '${plural(count, 'son', 'leur')} planning.',
              ),
              const SizedBox(height: 12),
              const Text(
                'Les verrous, leurs mots de passe et les démarrages '
                'programmés ne sont pas exportés.',
              ),
              if (_refusal case final refusal?) ...[
                const SizedBox(height: 12),
                Notice(
                  'Cet export ne pourra pas être importé tel quel. $refusal',
                  kind: NoticeKind.warning,
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Fermer'),
        ),
        if (bundle != null && count > 0) ...[
          OutlinedButton.icon(
            key: const ValueKey('export-copy'),
            icon: const Icon(Icons.copy),
            onPressed: _busy ? null : () => _copy(bundle),
            label: const Text('Copier'),
          ),
          FilledButton.icon(
            key: const ValueKey('export-save'),
            icon: const Icon(Icons.save_alt),
            onPressed: _busy ? null : () => _save(bundle),
            label: const Text('Enregistrer…'),
          ),
        ],
      ],
    );
  }
}

/// What the engine would do with the bundle. Only this very bundle can
/// then be imported.
typedef _Preview = ({BlockExportBundle bundle, BlockImportResult result});

/// Three steps: the source, the preview, the outcome. The text can only be
/// edited in the first one, and going back to it drops the preview: what is
/// imported is always what was previewed.
class _ImportDialog extends ConsumerStatefulWidget {
  const _ImportDialog();

  @override
  ConsumerState<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends ConsumerState<_ImportDialog> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  _Preview? _preview;

  /// Blocks of the preview whose domains show, by index: the lazy list
  /// forgets the ones scrolled away.
  final _expanded = <int>{};

  /// The outcome of the import, once done.
  BlockImportResult? _imported;
  Object? _error;
  var _busy = false;

  @override
  void dispose() {
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on Object catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _scrollToTop();
      }
    }
  }

  /// Errors and new steps start at the top.
  void _scrollToTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _openFile() => _run(() async {
    final bytes = await ref.read(blockFilesProvider).open();
    if (bytes == null || !mounted) return;
    await _showPreview(bytes);
  });

  Future<void> _readText() => _run(() async {
    final text = _text.text;
    // At least one byte per code unit: no need to encode it to know.
    if (text.length > kMaxImportBytes) throw importTooLarge();
    await _showPreview(utf8.encode(text));
  });

  Future<void> _showPreview(List<int> bytes) async {
    final bundle = BlockExportBundle.parseBytes(bytes);
    final result = await ref
        .read(apiProvider)
        .importBlocks(BlockImportRequest(bundle, dryRun: true));
    if (mounted) setState(() => _preview = (bundle: bundle, result: result));
  }

  Future<void> _import(BlockExportBundle bundle) => _run(() async {
    final result = await ref
        .read(apiProvider)
        .importBlocks(BlockImportRequest(bundle));
    if (!mounted) return;
    ref.invalidate(blocksProvider);
    setState(() => _imported = result);
  });

  void _back() {
    setState(() {
      _preview = null;
      _expanded.clear();
      _error = null;
    });
    _scrollToTop();
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final imported = _imported;
    final header = [
      if (_busy)
        const Padding(
          padding: EdgeInsets.only(bottom: 12),
          child: LinearProgressIndicator(),
        ),
      if (_error case final error?)
        Notice(errorMessage(error), kind: NoticeKind.error),
      if (imported != null)
        ..._outcome(imported)
      else if (preview != null)
        ..._previewSummary(preview)
      else
        ..._source(),
    ];
    final blocks = imported == null && preview != null
        ? preview.bundle.blocks
        : const <ExportedBlock>[];
    return AlertDialog(
      title: Text(imported == null ? 'Importer des blocs' : 'Import terminé'),
      content: SizedBox(
        width: _dialogWidth,
        // Lazy: a file may hold hundreds of blocks.
        child: ListView.builder(
          controller: _scroll,
          shrinkWrap: true,
          itemCount: header.length + blocks.length,
          itemBuilder: (_, i) {
            if (i < header.length) return header[i];
            final index = i - header.length;
            return _PreviewTile(
              key: ValueKey('import-block-$index'),
              block: blocks[index],
              // One item per block; missing only from another version.
              item: preview!.result.items.elementAtOrNull(index),
              expanded: _expanded.contains(index),
              onExpansionChanged: (open) =>
                  open ? _expanded.add(index) : _expanded.remove(index),
            );
          },
        ),
      ),
      actions: [
        if (imported != null)
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Fermer'),
          )
        else ...[
          TextButton(
            // Not during the import: its outcome must be shown.
            onPressed: _busy && preview != null
                ? null
                : () => Navigator.of(context).pop(),
            child: const Text('Annuler'),
          ),
          if (preview == null)
            FilledButton(
              key: const ValueKey('import-preview'),
              onPressed: _busy || _text.text.isEmpty ? null : _readText,
              child: const Text('Aperçu'),
            )
          else ...[
            TextButton(
              key: const ValueKey('import-back'),
              onPressed: _busy ? null : _back,
              child: const Text('Retour'),
            ),
            FilledButton(
              key: const ValueKey('import-confirm'),
              onPressed: _busy || preview.result.addedCount == 0
                  ? null
                  : () => _import(preview.bundle),
              child: Text(
                preview.result.addedCount == 0
                    ? 'Importer'
                    : 'Importer ${_blockCount(preview.result.addedCount)}',
              ),
            ),
          ],
        ],
      ],
    );
  }

  List<Widget> _source() => [
    const Text(
      'Choisissez un fichier exporté par VerrouDNS, ou collez son contenu. '
      'Un aperçu s’affiche avant tout changement.',
    ),
    const SizedBox(height: 12),
    Align(
      alignment: Alignment.centerLeft,
      child: OutlinedButton.icon(
        key: const ValueKey('import-file'),
        icon: const Icon(Icons.folder_open),
        onPressed: _busy ? null : _openFile,
        label: const Text('Choisir un fichier…'),
      ),
    ),
    const SizedBox(height: 16),
    TextField(
      key: const ValueKey('import-text'),
      controller: _text,
      enabled: !_busy,
      minLines: 6,
      maxLines: 6,
      autocorrect: false,
      enableSuggestions: false,
      // Curly quotes would break the JSON.
      smartQuotesType: SmartQuotesType.disabled,
      smartDashesType: SmartDashesType.disabled,
      decoration: const InputDecoration(
        labelText: 'Contenu de l’export',
        alignLabelWithHint: true,
        border: OutlineInputBorder(),
      ),
      // Only the button and the last error depend on the text: it is parsed
      // on « Aperçu », never at each key.
      onChanged: (_) => setState(() => _error = null),
    ),
  ];

  List<Widget> _previewSummary(_Preview preview) {
    final total = preview.bundle.blocks.length;
    final added = preview.result.addedCount;
    final skipped = preview.result.skippedCount;
    return [
      Text(
        total == 0
            ? 'Cet export ne contient aucun bloc.'
            : added == 0
            ? skipped == total
                  ? 'Rien à ajouter : tout est déjà présent.'
                  : 'Rien à ajouter.'
            : [
                '${_blockCount(added)} à ajouter',
                if (skipped > 0)
                  '$skipped déjà ${plural(skipped, 'présent', 'présents')}',
              ].join(', '),
        style: Theme.of(context).textTheme.titleSmall,
      ),
      const SizedBox(height: 12),
      const Notice(
        'Vos blocs actuels et leurs verrous ne changent pas. Les blocs '
        'importés ne sont pas verrouillés.',
      ),
    ];
  }

  List<Widget> _outcome(BlockImportResult result) {
    final added = result.addedCount;
    final skipped = result.skippedCount;
    return [
      Text(
        added == 0
            ? 'Aucun bloc ajouté.'
            : '${_blockCount(added)} ${plural(added, 'ajouté', 'ajoutés')}, '
                  'sans verrou :',
      ),
      const SizedBox(height: 8),
      for (final item in result.items)
        if (item.action
            case BlockImportAction.added || BlockImportAction.renamed)
          Padding(
            padding: const EdgeInsets.only(left: 8, bottom: 4),
            child: Text('• ${item.blockName}'),
          ),
      if (skipped > 0)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            '${_blockCount(skipped)} déjà '
            '${plural(skipped, 'présent, ignoré', 'présents, ignorés')}.',
          ),
        ),
    ];
  }
}

/// A block of the file: what the import does with it, and what it blocks.
class _PreviewTile extends StatelessWidget {
  const _PreviewTile({
    required this.block,
    required this.item,
    required this.expanded,
    required this.onExpansionChanged,
    super.key,
  });

  final ExportedBlock block;
  final BlockImportItem? item;

  /// Whether the domains show when the tile is built.
  final bool expanded;
  final ValueChanged<bool> onExpansionChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final count = block.domains.length;
    final content = [
      '$count ${plural(count, 'domaine', 'domaines')}',
      scheduleSummary(block.schedule),
      if (!block.enabled) 'désactivé',
    ].join(' · ');
    final (icon, outcome) = switch (item) {
      BlockImportItem(action: BlockImportAction.added) => (
        Icons.add_circle_outline,
        'Ajouté',
      ),
      BlockImportItem(action: BlockImportAction.renamed, :final blockName) => (
        Icons.add_circle_outline,
        'Ajouté sous le nom « $blockName » car un autre bloc porte ce nom',
      ),
      BlockImportItem(action: BlockImportAction.skipped) => (
        Icons.check_circle_outline,
        'Déjà présent, ignoré',
      ),
      BlockImportItem(action: BlockImportAction.unknown) || null => (
        Icons.help_outline,
        'Résultat non reconnu par cette version de l’application',
      ),
    };
    return ExpansionTile(
      leading: Icon(
        icon,
        color: icon == Icons.add_circle_outline
            ? scheme.primary
            : scheme.onSurfaceVariant,
      ),
      title: Text(block.name),
      subtitle: Text('$outcome\n$content'),
      initiallyExpanded: expanded,
      onExpansionChanged: onExpansionChanged,
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.fromLTRB(40, 0, 0, 12),
      expandedAlignment: Alignment.centerLeft,
      shape: const Border(),
      children: [
        SelectableText(
          count == 0 ? 'Aucun domaine.' : block.domains.join('\n'),
        ),
      ],
    );
  }
}
