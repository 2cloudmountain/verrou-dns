import 'package:material_ui/material_ui.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Parses what the user typed: domains separated by spaces, commas,
/// semicolons or new lines. `https://` and paths are dropped. Returns the
/// normalized domains and the entries that are not domains.
({List<String> domains, List<String> invalid}) parseDomains(String input) {
  final domains = <String>[];
  final invalid = <String>[];
  for (final raw in input.split(RegExp(r'[\s,;]+'))) {
    if (raw.isEmpty) continue;
    var entry = raw.replaceFirst(RegExp('^[a-zA-Z][a-zA-Z0-9+.-]*://'), '');
    final slash = entry.indexOf('/');
    if (slash >= 0) entry = entry.substring(0, slash);
    try {
      final domain = Domains.normalize(entry);
      if (!domains.contains(domain)) domains.add(domain);
    } on RuleViolationException {
      invalid.add(raw);
    }
  }
  return (domains: domains, invalid: invalid);
}

/// The domains of a block. [protectedDomains] cannot be removed (a locked
/// block's, PLAN §3.3): their chips have no delete button.
class DomainEditor extends StatefulWidget {
  const DomainEditor({
    required this.input,
    required this.domains,
    required this.onChanged,
    this.protectedDomains = const {},
    super.key,
  });

  /// What is being typed: owned by the page, which refuses to save while
  /// something is not added.
  final TextEditingController input;
  final List<String> domains;
  final Set<String> protectedDomains;
  final void Function(List<String> domains) onChanged;

  @override
  State<DomainEditor> createState() => _DomainEditorState();
}

class _DomainEditorState extends State<DomainEditor> {
  String? _error;

  void _add() {
    final parsed = parseDomains(widget.input.text);
    final added = [
      for (final d in parsed.domains)
        if (!widget.domains.contains(d)) d,
    ];
    setState(() {
      _error = parsed.invalid.isEmpty
          ? null
          : 'Pas un nom de domaine (exemple : youtube.com) : '
                '${parsed.invalid.join(', ')}';
      widget.input.text = parsed.invalid.join(' ');
    });
    if (added.isNotEmpty) {
      widget.onChanged([...widget.domains, ...added]..sort());
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.domains.isEmpty)
          Text(
            'Aucun domaine : ce bloc ne bloquera rien.',
            style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
          )
        else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final domain in widget.domains)
                InputChip(
                  key: ValueKey('domain-$domain'),
                  label: Text(domain),
                  avatar: widget.protectedDomains.contains(domain)
                      ? const Icon(Icons.lock, size: 16)
                      : null,
                  tooltip: widget.protectedDomains.contains(domain)
                      ? 'Bloc verrouillé : ce domaine ne peut pas être retiré'
                      : null,
                  onDeleted: widget.protectedDomains.contains(domain)
                      ? null
                      : () => widget.onChanged(
                          widget.domains.where((d) => d != domain).toList(),
                        ),
                  deleteButtonTooltipMessage: 'Retirer',
                ),
            ],
          ),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('domain-input'),
                controller: widget.input,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: 'Ajouter des domaines',
                  hintText: 'exemple.com autre.org (séparés par des espaces)',
                  errorText: widget.input.text.isEmpty ? null : _error,
                  errorMaxLines: 3,
                ),
                onSubmitted: (_) => _add(),
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: FilledButton.tonal(
                onPressed: _add,
                child: const Text('Ajouter'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
