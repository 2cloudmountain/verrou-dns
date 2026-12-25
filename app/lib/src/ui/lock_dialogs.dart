import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/lock_form.dart';
import 'package:verroudns_app/src/ui/week_timeline.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Asks how to lock a block (PLAN §3.3, decision 020): mode B "until …"
/// or mode A "during the time ranges" with a freeze, now or at a set time,
/// and the early exit, frozen once locked. Returns the request, `null` when
/// cancelled.
Future<LockRequest?> showLockDialog(
  BuildContext context, {
  required String blockName,
  required DateTime Function() now,
  required bool hasTrustedTime,
  Schedule schedule = const AlwaysSchedule(),
  bool startLaterOnly = false,
}) => showDialog<LockRequest>(
  context: context,
  builder: (_) => LockDialog(
    blockName: blockName,
    schedule: schedule,
    now: now,
    hasTrustedTime: hasTrustedTime,
    startLaterOnly: startLaterOnly,
  ),
);

class LockDialog extends StatefulWidget {
  const LockDialog({
    required this.blockName,
    required this.now,
    required this.hasTrustedTime,
    this.schedule = const AlwaysSchedule(),
    this.startLaterOnly = false,
    super.key,
  });

  final String blockName;

  /// The block is disabled: only a scheduled lock (it enables the block
  /// when it starts).
  final bool startLaterOnly;

  /// The block's saved schedule: a lock during the time ranges follows it.
  final Schedule schedule;

  /// The engine's time now, for "until" and the checks.
  final DateTime Function() now;

  /// Whether the engine has a trusted time. Without it, the end of the lock
  /// is counted from the computer's clock (decision 015, §5.3).
  final bool hasTrustedTime;

  @override
  State<LockDialog> createState() => _LockDialogState();
}

class _LockDialogState extends State<LockDialog> {
  static const bool _dev = kVerrouDev;
  static const LockLimits _limits = LockLimits.current;

  LockMode _mode = LockMode.until;
  var _useDuration = true;
  final _duration = _DurationFields(
    const Duration(hours: 1),
    dev: const Duration(minutes: 5),
  );
  DateTime? _until;
  Duration _freeze = Duration.zero;
  late bool _startLater = widget.startLaterOnly;
  DateTime? _startsAt;
  var _textEnabled = true;
  final _textLength = TextEditingController(
    text: '${_dev ? 20 : ExitPolicyDefaults.randomTextLength}',
  );
  var _countdownEnabled = true;
  final _countdownMinutes = TextEditingController(
    text: _dev ? '1' : '${ExitPolicyDefaults.countdown.inMinutes}',
  );
  var _passwordEnabled = false;
  final _password = TextEditingController();
  final _passwordConfirmation = TextEditingController();
  var _understood = false;

  @override
  void dispose() {
    _duration.dispose();
    _textLength.dispose();
    _countdownMinutes.dispose();
    _password.dispose();
    _passwordConfirmation.dispose();
    super.dispose();
  }

  LockForm get _form => LockForm(
    mode: _mode,
    useDuration: _useDuration,
    duration: _duration.value,
    until: _until,
    freezeBefore: _freeze,
    startLater: _startLater,
    startsAt: _startsAt,
    textEnabled: _textEnabled,
    textLength: int.tryParse(_textLength.text.trim()),
    countdownEnabled: _countdownEnabled,
    countdownMinutes: double.tryParse(
      _countdownMinutes.text.trim().replaceAll(',', '.'),
    ),
    passwordEnabled: _passwordEnabled,
    password: _password.text,
    passwordConfirmation: _passwordConfirmation.text,
  );

  Future<DateTime?> _pickDateTime(DateTime? current) async {
    final now = widget.now();
    final start = (current == null || current.isBefore(now) ? now : current)
        .toLocal();
    final date = await showDatePicker(
      context: context,
      initialDate: start,
      firstDate: now.toLocal(),
      lastDate: now.toLocal().add(const Duration(days: 3660)),
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(start),
    );
    if (time == null) return null;
    return DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    ).toUtc();
  }

  Future<void> _pickUntil() async {
    final picked = await _pickDateTime(_until);
    if (picked != null) _change(() => _until = picked);
  }

  Future<void> _pickStart() async {
    final picked = await _pickDateTime(_startsAt);
    if (picked != null) _change(() => _startsAt = picked);
  }

  // The end shown follows the time: a duration counts from the click.
  @override
  Widget build(BuildContext context) => Ticking(builder: _dialog);

  Widget _dialog(BuildContext context) {
    final now = widget.now();
    final form = _form;
    final errors = lockFormErrors(form, now: now, schedule: widget.schedule);
    final request = errors.isEmpty ? form.toRequest() : null;
    final start = form.startAt(now);
    final end = request == null ? null : form.endAt(now);
    final duringSlots = _mode == LockMode.duringSlots;
    final titleSmall = Theme.of(context).textTheme.titleSmall;
    return AlertDialog(
      title: Text('Verrouiller « ${widget.blockName} »'),
      content: SizedBox(
        width: 600,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_dev)
                const Notice(
                  'Build de développement : un verrou dure au plus 10 min '
                  '(même « pendant les créneaux »), démarre dans 10 min au '
                  'plus, et le compte à rebours peut descendre à 30 s.',
                ),
              if (!widget.hasTrustedTime)
                const Notice(
                  'Heure fiable indisponible : la fin du verrou est calculée '
                  'sur l’horloge de cet ordinateur. Si elle retarde, le '
                  'verrou peut se terminer plus tôt que prévu, dès le retour '
                  'de l’heure fiable.',
                  kind: NoticeKind.warning,
                  key: ValueKey('no-trusted-time-warning'),
                ),
              Text('Type de verrou', style: titleSmall),
              const SizedBox(height: 8),
              SegmentedButton<LockMode>(
                key: const ValueKey('lock-mode'),
                segments: const [
                  ButtonSegment(
                    value: LockMode.until,
                    label: Text('Jusqu’à une date'),
                    icon: Icon(Icons.event_busy),
                  ),
                  ButtonSegment(
                    value: LockMode.duringSlots,
                    label: Text('Pendant les créneaux'),
                    icon: Icon(Icons.calendar_view_week),
                  ),
                ],
                selected: {_mode},
                onSelectionChanged: (s) => _change(() => _mode = s.single),
              ),
              const SizedBox(height: 8),
              Text(
                duringSlots
                    ? 'Le bloc ne peut pas être assoupli pendant ses créneaux '
                          'et le gel qui les précède. Le reste du temps, il '
                          'est modifiable, et le verrou peut être retiré. Pas '
                          'de date de fin.'
                    : 'Jusqu’à la date de fin, le bloc suit son planning et '
                          'ne peut jamais être assoupli, même quand il ne '
                          'bloque pas.',
              ),
              const SizedBox(height: 12),
              if (duringSlots) ...[
                Text('Gel avant chaque créneau', style: titleSmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final choice in _limits.freezeChoices)
                      ChoiceChip(
                        key: ValueKey('freeze-${choice.inMinutes}'),
                        label: Text(freezeLabel(choice)),
                        selected: _freeze == choice,
                        onSelected: (_) => _change(() => _freeze = choice),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                WeekTimeline(
                  key: const ValueKey('lock-dialog-timeline'),
                  schedule: widget.schedule,
                  locked: widget.schedule.coverage.expandedBefore(
                    _freeze.inMinutes,
                  ),
                ),
              ] else ...[
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: true, label: Text('Pendant')),
                    ButtonSegment(value: false, label: Text('Jusqu’à')),
                  ],
                  selected: {_useDuration},
                  onSelectionChanged: (s) =>
                      _change(() => _useDuration = s.single),
                ),
                const SizedBox(height: 12),
                if (_useDuration)
                  _duration.fields(onChanged: _refresh)
                else
                  OutlinedButton.icon(
                    icon: const Icon(Icons.event),
                    label: Text(
                      _until == null
                          ? 'Choisir la date et l’heure de fin'
                          : formatDateTime(_until!),
                    ),
                    onPressed: _pickUntil,
                  ),
              ],
              CheckboxListTile(
                key: const ValueKey('lock-start-later'),
                contentPadding: EdgeInsets.zero,
                value: _startLater,
                onChanged: widget.startLaterOnly
                    ? null
                    : (v) => _change(() => _startLater = v ?? false),
                title: const Text('Démarrer plus tard'),
                subtitle: _startLater
                    ? Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.schedule),
                          label: Text(
                            _startsAt == null
                                ? 'Choisir la date et l’heure de début'
                                : formatDateTime(_startsAt!),
                          ),
                          onPressed: _pickStart,
                        ),
                      )
                    : const Text(
                        'Le verrou démarre seul à l’heure choisie (et active '
                        'le bloc s’il est désactivé). On peut l’annuler '
                        'avant.',
                      ),
              ),
              const SizedBox(height: 8),
              Text(
                'Sortie de secours (figée une fois verrouillé)',
                style: titleSmall,
              ),
              CheckboxListTile(
                key: const ValueKey('lock-password'),
                contentPadding: EdgeInsets.zero,
                value: _passwordEnabled,
                onChanged: (v) => _change(() => _passwordEnabled = v ?? false),
                title: const Text('Mot de passe d’un tiers'),
                subtitle: _passwordEnabled
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'À faire saisir par une personne de confiance. '
                            'VerrouDNS n’en garde qu’une empreinte : il ne '
                            'peut pas le retrouver.',
                          ),
                          TextField(
                            key: const ValueKey('lock-password-1'),
                            controller: _password,
                            obscureText: true,
                            enableSuggestions: false,
                            autocorrect: false,
                            maxLength: _limits.maxPasswordLength,
                            decoration: InputDecoration(
                              labelText:
                                  'Mot de passe (${_limits.minPasswordLength} '
                                  'caractères au moins)',
                            ),
                            onChanged: (_) => _refresh(),
                          ),
                          TextField(
                            key: const ValueKey('lock-password-2'),
                            controller: _passwordConfirmation,
                            obscureText: true,
                            enableSuggestions: false,
                            autocorrect: false,
                            maxLength: _limits.maxPasswordLength,
                            decoration: const InputDecoration(
                              labelText: 'Encore une fois',
                            ),
                            onChanged: (_) => _refresh(),
                          ),
                        ],
                      )
                    : null,
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _textEnabled,
                onChanged: (v) => _change(() => _textEnabled = v ?? false),
                title: Text(
                  _passwordEnabled
                      ? 'Puis recopier un texte aléatoire'
                      : 'Recopier un texte aléatoire',
                ),
                subtitle: _textEnabled
                    ? Row(
                        children: [
                          _NumberField(
                            _textLength,
                            'Caractères (${_limits.minRandomTextLength} à '
                            '${_limits.maxRandomTextLength})',
                            onChanged: _refresh,
                          ),
                        ],
                      )
                    : null,
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _countdownEnabled,
                onChanged: (v) => _change(() => _countdownEnabled = v ?? false),
                title: const Text('Puis attendre un compte à rebours'),
                subtitle: _countdownEnabled
                    ? Row(
                        children: [
                          _NumberField(
                            _countdownMinutes,
                            'Minutes',
                            decimals: true,
                            onChanged: _refresh,
                          ),
                        ],
                      )
                    : null,
              ),
              if (request != null && !form.exitPolicyPreview.allowsExit)
                Notice(
                  duringSlots
                      ? 'Sans sortie de secours, ce verrou ne pourra être '
                            'retiré que pendant un moment où il est suspendu.'
                      : 'Sans sortie de secours, rien ne lèvera ce verrou '
                            'avant sa fin.',
                  kind: NoticeKind.warning,
                ),
              for (final error in errors)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (request != null && _startLater && start != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Début du verrou : ${formatDateTime(start)}.',
                    style: titleSmall,
                  ),
                ),
              if (end != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Fin du verrou : ${formatDateTime(end)}.',
                    style: titleSmall,
                  ),
                ),
              if (request != null && duringSlots)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Sans date de fin : il se retire quand il est suspendu.',
                    style: titleSmall,
                  ),
                ),
              const SizedBox(height: 12),
              Notice(
                duringSlots
                    ? 'Pendant les créneaux et le gel, le bloc ne peut plus '
                          'qu’être durci : ajouter des domaines, élargir le '
                          'planning, allonger le gel. Retirer un domaine, '
                          'réduire le planning, le désactiver ou le supprimer '
                          'sera refusé.'
                    : 'Une fois verrouillé, le bloc ne peut plus qu’être '
                          'durci jusqu’à la fin : ajouter des domaines, '
                          'élargir le planning, repousser la fin, le renommer. '
                          'Retirer un domaine, réduire le planning, le '
                          'désactiver ou le supprimer sera refusé.',
                kind: NoticeKind.warning,
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _understood,
                onChanged: (v) => setState(() => _understood = v ?? false),
                title: const Text('J’ai compris'),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Annuler'),
        ),
        FilledButton.icon(
          icon: Icon(_startLater ? Icons.schedule : Icons.lock),
          onPressed: request != null && _understood
              ? () => Navigator.of(context).pop(request)
              : null,
          label: Text(_startLater ? 'Programmer' : 'Verrouiller'),
        ),
      ],
    );
  }

  void _refresh() => _change(() {});

  /// Every change of the terms asks for « J’ai compris » again.
  void _change(void Function() change) => setState(() {
    change();
    _understood = false;
  });
}

/// Asks for the new freeze of a lock during the time ranges. While the lock
/// is in force ([inForce]), only a longer freeze is offered (hardening).
/// Returns the request, `null` when cancelled.
Future<ExtendLockRequest?> showFreezeDialog(
  BuildContext context, {
  required Duration current,
  required bool inForce,
}) => showDialog<ExtendLockRequest>(
  context: context,
  builder: (_) => _FreezeDialog(current: current, inForce: inForce),
);

class _FreezeDialog extends StatefulWidget {
  const _FreezeDialog({required this.current, required this.inForce});

  final Duration current;
  final bool inForce;

  @override
  State<_FreezeDialog> createState() => _FreezeDialogState();
}

class _FreezeDialogState extends State<_FreezeDialog> {
  late Duration _choice = widget.current;

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Gel avant chaque créneau'),
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Gel actuel : ${freezeLabel(widget.current)}.'),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final choice in LockLimits.current.freezeChoices)
                ChoiceChip(
                  key: ValueKey('freeze-change-${choice.inMinutes}'),
                  label: Text(freezeLabel(choice)),
                  selected: _choice == choice,
                  onSelected: widget.inForce && choice < widget.current
                      ? null
                      : (_) => setState(() => _choice = choice),
                ),
            ],
          ),
          if (widget.inForce)
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: Text(
                'Verrou en vigueur : le gel peut seulement être allongé. '
                'On pourra le raccourcir quand le verrou sera suspendu.',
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
      FilledButton(
        onPressed: _choice == widget.current
            ? null
            : () =>
                  Navigator.of(context)
                      .pop(ExtendLockRequest(freezeBefore: _choice)),
        child: const Text('Changer le gel'),
      ),
    ],
  );
}

/// Asks the third party's password, to start the early exit. Returns it,
/// `null` when cancelled. Never kept by the app.
Future<String?> showExitPasswordDialog(BuildContext context) =>
    showDialog<String>(
      context: context,
      builder: (_) => const _ExitPasswordDialog(),
    );

class _ExitPasswordDialog extends StatefulWidget {
  const _ExitPasswordDialog();

  @override
  State<_ExitPasswordDialog> createState() => _ExitPasswordDialogState();
}

class _ExitPasswordDialogState extends State<_ExitPasswordDialog> {
  final _password = TextEditingController();

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _submit() {
    if (_password.text.isEmpty) return;
    Navigator.of(context).pop(_password.text);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Mot de passe du tiers'),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Ce verrou demande le mot de passe choisi par une personne de '
            'confiance. Après 5 erreurs, il faut attendre avant de '
            'réessayer.',
          ),
          TextField(
            key: const ValueKey('exit-password'),
            controller: _password,
            autofocus: true,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            maxLength: LockLimits.current.maxPasswordLength,
            decoration: const InputDecoration(labelText: 'Mot de passe'),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Annuler'),
      ),
      FilledButton(
        key: const ValueKey('exit-password-submit'),
        onPressed: _password.text.isEmpty ? null : _submit,
        child: const Text('Valider'),
      ),
    ],
  );
}

/// Asks how long to push back the end of a lock. Returns the request,
/// `null` when cancelled.
Future<ExtendLockRequest?> showExtendLockDialog(
  BuildContext context, {
  required DateTime currentEnd,
  required bool allowsExit,
}) => showDialog<ExtendLockRequest>(
  context: context,
  builder: (_) =>
      ExtendLockDialog(currentEnd: currentEnd, allowsExit: allowsExit),
);

class ExtendLockDialog extends StatefulWidget {
  const ExtendLockDialog({
    required this.currentEnd,
    required this.allowsExit,
    super.key,
  });

  final DateTime currentEnd;

  /// Whether the lock has an early exit: without one, it is said again.
  final bool allowsExit;

  @override
  State<ExtendLockDialog> createState() => _ExtendLockDialogState();
}

class _ExtendLockDialogState extends State<ExtendLockDialog> {
  final _extendBy = _DurationFields(
    const Duration(hours: 1),
    dev: const Duration(minutes: 2),
  );

  @override
  void dispose() {
    _extendBy.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final extendBy = _extendBy.value;
    final valid = extendBy != null && extendBy > Duration.zero;
    return AlertDialog(
      scrollable: true,
      title: const Text('Repousser la fin du verrou'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Fin actuelle : ${formatDateTime(widget.currentEnd)}.'),
            const SizedBox(height: 12),
            _extendBy.fields(onChanged: _refresh),
            const SizedBox(height: 12),
            if (valid)
              Text(
                'Nouvelle fin : '
                '${formatDateTime(widget.currentEnd.add(extendBy))}.',
              ),
            const SizedBox(height: 8),
            const Text('On ne pourra pas l’avancer ensuite.'),
            if (!widget.allowsExit) ...[
              const SizedBox(height: 12),
              const Notice(
                'Sans sortie de secours, rien ne lèvera ce verrou avant sa '
                'nouvelle fin.',
                kind: NoticeKind.warning,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Annuler'),
        ),
        FilledButton(
          onPressed: valid
              ? () =>
                    Navigator.of(context)
                        .pop(ExtendLockRequest(extendBy: extendBy))
              : null,
          child: const Text('Repousser'),
        ),
      ],
    );
  }

  void _refresh() => setState(() {});
}

/// Days, hours and minutes fields, filled with the initial duration (the
/// `dev` one in development builds).
final class _DurationFields {
  _DurationFields(Duration initial, {required Duration dev}) {
    final d = kVerrouDev ? dev : initial;
    _days.text = '${d.inDays}';
    _hours.text = '${d.inHours % 24}';
    _minutes.text = '${d.inMinutes % 60}';
  }

  final _days = TextEditingController();
  final _hours = TextEditingController();
  final _minutes = TextEditingController();

  /// `null` when a field is not a valid number.
  Duration? get value =>
      parseDurationFields(_days.text, _hours.text, _minutes.text);

  Widget fields({required VoidCallback onChanged}) => Row(
    children: [
      _NumberField(_days, 'Jours', onChanged: onChanged),
      const SizedBox(width: 8),
      _NumberField(_hours, 'Heures', onChanged: onChanged),
      const SizedBox(width: 8),
      _NumberField(_minutes, 'Minutes', onChanged: onChanged),
    ],
  );

  void dispose() {
    _days.dispose();
    _hours.dispose();
    _minutes.dispose();
  }
}

class _NumberField extends StatelessWidget {
  const _NumberField(
    this.controller,
    this.label, {
    required this.onChanged,
    this.decimals = false,
  });

  final TextEditingController controller;
  final String label;
  final VoidCallback onChanged;
  final bool decimals;

  @override
  Widget build(BuildContext context) => Expanded(
    child: TextField(
      controller: controller,
      decoration: InputDecoration(labelText: label),
      keyboardType: TextInputType.numberWithOptions(decimal: decimals),
      inputFormatters: [
        FilteringTextInputFormatter.allow(
          decimals ? RegExp('[0-9.,]') : RegExp('[0-9]'),
        ),
      ],
      onChanged: (_) => onChanged(),
    ),
  );
}
