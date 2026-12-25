import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// "Always active", or time ranges day by day (several per day, across
/// midnight allowed: 22:00–02:00).
class ScheduleEditor extends StatefulWidget {
  const ScheduleEditor({
    required this.schedule,
    required this.onChanged,
    super.key,
  });

  final Schedule schedule;
  final void Function(Schedule schedule) onChanged;

  @override
  State<ScheduleEditor> createState() => _ScheduleEditorState();
}

class _ScheduleEditorState extends State<ScheduleEditor> {
  /// The ranges before « Toujours bloqué », given back when returning.
  WeeklySchedule? _ranges;

  Schedule get schedule => widget.schedule;
  void Function(Schedule schedule) get onChanged => widget.onChanged;

  void _setAlways(bool always) {
    if (!always) return onChanged(_ranges ?? WeeklySchedule(const {}));
    if (schedule case final WeeklySchedule ranges) _ranges = ranges;
    onChanged(const AlwaysSchedule());
  }

  Map<Weekday, List<TimeRange>> get _days => switch (schedule) {
    WeeklySchedule(:final days) => {
      for (final day in Weekday.values) day: [...?days[day]],
    },
    AlwaysSchedule() => {for (final day in Weekday.values) day: <TimeRange>[]},
  };

  void _setDay(Weekday day, List<TimeRange> ranges) {
    final days = _days..[day] = ranges;
    onChanged(WeeklySchedule(days));
  }

  void _copyToAll(Weekday from) {
    final ranges = _days[from]!;
    onChanged(WeeklySchedule({for (final day in Weekday.values) day: ranges}));
  }

  Future<void> _addRange(BuildContext context, Weekday day) async {
    final range = await showDialog<TimeRange>(
      context: context,
      builder: (_) => _RangeDialog(day: day),
    );
    if (range == null) return;
    final ranges = _days[day]!;
    if (!ranges.contains(range)) _setDay(day, [...ranges, range]);
  }

  @override
  Widget build(BuildContext context) {
    final always = schedule is AlwaysSchedule;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(
              value: true,
              label: Text('Toujours bloqué'),
              icon: Icon(Icons.all_inclusive),
            ),
            ButtonSegment(
              value: false,
              label: Text('Selon un planning'),
              icon: Icon(Icons.calendar_view_week),
            ),
          ],
          selected: {always},
          onSelectionChanged: (s) => _setAlways(s.single),
        ),
        const SizedBox(height: 8),
        Text(
          always
              ? 'Le bloc bloque ses domaines en permanence (tant qu’il est '
                    'activé).'
              : 'Le bloc ne bloque que pendant les plages choisies '
                    'ci-dessous ; le reste du temps, les domaines sont '
                    'accessibles.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (!always) ...[
          const SizedBox(height: 12),
          for (final MapEntry(key: day, value: ranges) in _days.entries)
            _DayRow(
              day: day,
              ranges: ranges,
              onRemove: (range) =>
                  _setDay(day, ranges.where((r) => r != range).toList()),
              onAdd: () => _addRange(context, day),
              onCopyToAll: () => _copyToAll(day),
            ),
          const SizedBox(height: 4),
          Text(
            'Une plage dont la fin est avant le début passe minuit '
            '(22:00–02:00 : de 22 h au lendemain 2 h).',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ],
    );
  }
}

class _DayRow extends StatelessWidget {
  const _DayRow({
    required this.day,
    required this.ranges,
    required this.onRemove,
    required this.onAdd,
    required this.onCopyToAll,
  });

  final Weekday day;
  final List<TimeRange> ranges;
  final void Function(TimeRange range) onRemove;
  final VoidCallback onAdd;
  final VoidCallback onCopyToAll;

  @override
  Widget build(BuildContext context) {
    final label = weekdayLabel(day);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 96,
            child: Text(label[0].toUpperCase() + label.substring(1)),
          ),
          Expanded(
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final range in ranges)
                  InputChip(
                    label: Text('$range'),
                    onDeleted: () => onRemove(range),
                    deleteButtonTooltipMessage: 'Retirer',
                  ),
                if (ranges.isEmpty)
                  Text(
                    'Inactif',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Ajouter une plage le $label',
            onPressed: onAdd,
            icon: const Icon(Icons.add),
          ),
          IconButton(
            tooltip: 'Copier les plages du $label sur tous les jours',
            onPressed: onCopyToAll,
            icon: const Icon(Icons.copy_all),
          ),
        ],
      ),
    );
  }
}

class _RangeDialog extends StatefulWidget {
  const _RangeDialog({required this.day});

  final Weekday day;

  @override
  State<_RangeDialog> createState() => _RangeDialogState();
}

class _RangeDialogState extends State<_RangeDialog> {
  final _start = TextEditingController(text: '09:00');
  final _end = TextEditingController(text: '18:00');
  String? _error;

  @override
  void dispose() {
    _start.dispose();
    _end.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      Navigator.of(context)
          .pop(TimeRange.parse(_start.text.trim(), _end.text.trim()));
    } on RuleViolationException catch (e) {
      setState(() => _error = e.violations.first.message);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Nouvelle plage, ${weekdayLabel(widget.day)}'),
    content: SizedBox(
      width: 360,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('range-start'),
                  controller: _start,
                  decoration: const InputDecoration(labelText: 'Début (HH:MM)'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  key: const ValueKey('range-end'),
                  controller: _end,
                  decoration: const InputDecoration(labelText: 'Fin (HH:MM)'),
                  onSubmitted: (_) => _submit(),
                ),
              ),
            ],
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Annuler'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Ajouter')),
    ],
  );
}
