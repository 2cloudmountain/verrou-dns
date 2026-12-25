import 'dart:async';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/api/api_client.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/challenge_page.dart';
import 'package:verroudns_app/src/ui/domain_editor.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/lock_dialogs.dart';
import 'package:verroudns_app/src/ui/schedule_editor.dart';
import 'package:verroudns_app/src/ui/week_timeline.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Creates a block, or edits one (PLAN §2.2): name, domains, schedule,
/// enabled, and its lock. While locked, the fields mirror the hardening
/// rules of `core` (PLAN §3.3); the engine checks again and decides.
class BlockEditorPage extends ConsumerStatefulWidget {
  /// Edits [initial].
  const BlockEditorPage({required BlockView this.initial, super.key})
    : template = null;

  /// Creates a block, from [template] when given.
  const BlockEditorPage.create({this.template, super.key}) : initial = null;

  final BlockView? initial;
  final BlockTemplate? template;

  @override
  ConsumerState<BlockEditorPage> createState() => _BlockEditorPageState();
}

class _BlockEditorPageState extends ConsumerState<BlockEditorPage> {
  final _name = TextEditingController();

  /// A domain typed, not added yet: kept here, so that scrolling the field
  /// away does not lose it.
  final _domainInput = TextEditingController();
  List<String> _domains = const [];
  Schedule _schedule = const AlwaysSchedule();
  bool _enabled = true;

  /// A disabled block enables itself then (`null`: no scheduled start).
  DateTime? _enableAt;
  var _busy = false;

  /// The block as the engine has it now (`null` while creating). Only a
  /// field that differs from it was changed by the user: see [_follow].
  BlockView? _saved;

  @override
  void initState() {
    super.initState();
    _saved = widget.initial;
    _resetFrom(widget.initial?.block);
    _domainInput.addListener(() => setState(() {}));
    // Not while a list is being fetched again: the old one is older than
    // what a save has just returned.
    ref.listenManual(blocksProvider, fireImmediately: true, (_, blocks) {
      if (blocks.isLoading || blocks.hasError) return;
      _follow(blocks.value ?? const []);
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _domainInput.dispose();
    super.dispose();
  }

  bool get _creating => _saved == null;

  /// Takes the block from a fresh list. The fields the user did not touch
  /// follow the engine (another client, a scheduled start…): otherwise the
  /// next save would undo that change. The touched ones stay.
  void _follow(List<BlockView> blocks) {
    final base = _saved?.block;
    if (base == null) return;
    for (final view in blocks) {
      if (view.block.id != base.id) continue;
      final live = view.block;
      setState(() {
        if (_name.text.trim() == base.name && live.name != base.name) {
          _name.text = live.name;
        }
        if (!setEquals(base.domains, live.domains)) {
          final added = _domains.toSet().difference(base.domains);
          final removed = base.domains.difference(_domains.toSet());
          _domains = {...live.domains.difference(removed), ...added}.toList()
            ..sort();
        }
        if (_schedule == base.schedule) _schedule = live.schedule;
        if (_enabled == base.enabled) _enabled = live.enabled;
        if (_enableAt == base.enableAt) _enableAt = live.enableAt;
        _saved = view;
      });
      return;
    }
  }

  /// Whether leaving the page would lose something the user did.
  bool get _hasEdits {
    if (_domainInput.text.trim().isNotEmpty) return true;
    final saved = _saved?.block;
    if (saved != null) return _isDirty(saved);
    final template = widget.template;
    return _name.text.trim() != (template?.name ?? '') ||
        !setEquals(_domains.toSet(), {...?template?.domains}) ||
        _schedule != const AlwaysSchedule() ||
        !_enabled;
  }

  bool _isDirty(Block saved) =>
      _name.text.trim() != saved.name ||
      _schedule != saved.schedule ||
      _enabled != saved.enabled ||
      _effectiveEnableAt != saved.enableAt ||
      !setEquals(_domains.toSet(), saved.domains);

  /// The scheduled start to save: only a disabled block has one.
  DateTime? get _effectiveEnableAt => _enabled ? null : _enableAt;

  /// Problems before saving: invalid name, and the hardening rules when
  /// [saved] is locked. [trustedNow] is the engine's trusted time, `null`
  /// when unknown (every lock then counts as in force).
  List<String> _problems(Block? saved, DateTime? trustedNow) {
    final name = _name.text.trim();
    if (name.isEmpty) return const ['Donnez un nom au bloc.'];
    if (_domainInput.text.trim().isNotEmpty) {
      return const [
        'Domaine saisi mais pas ajouté : « Ajouter », ou videz le champ.',
      ];
    }
    if (saved == null) return const [];
    try {
      final candidate = saved.copyWith(
        name: name,
        domains: _domains,
        schedule: _schedule,
        enabled: _enabled,
      );
      return [
        for (final v in validateBlockUpdate(
          saved,
          candidate,
          trustedNow: trustedNow,
        ))
          v.message,
      ];
    } on RuleViolationException catch (e) {
      return [for (final v in e.violations) v.message];
    }
  }

  /// What the timeline shows of a lock during the time ranges (or of the
  /// scheduled one), with the schedule being edited.
  WeekCoverage? _timelineCoverage(Block? saved) {
    final lock = saved?.lock ?? saved?.pendingLock?.lock;
    if (lock == null || !lock.isDuringSlots) return null;
    return lockedCoverage(lock, _schedule);
  }

  /// Runs [call] on the API with the page busy, shows a refusal, then
  /// refreshes the blocks. After an `await`, [call] must check [mounted]
  /// before touching the page: it may be gone (Riverpod refuses `ref` then).
  Future<void> _run(Future<void> Function(VerrouApi api) call) async {
    setState(() => _busy = true);
    try {
      await call(ref.read(apiProvider));
      if (mounted) ref.invalidate(blocksProvider);
    } on ApiException catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save(Block? saved) => _run((api) async {
    final name = _name.text.trim();
    final view = saved == null
        ? await api.createBlock(
            CreateBlockRequest(
              name: name,
              domains: _domains,
              schedule: _schedule,
              enabled: _enabled,
              enableAt: _effectiveEnableAt,
            ),
          )
        : await api.updateBlock(
            saved.id,
            UpdateBlockRequest(
              name: name != saved.name ? name : null,
              addDomains: _domains.toSet().difference(saved.domains),
              removeDomains: saved.domains.difference(_domains.toSet()),
              schedule: _schedule != saved.schedule ? _schedule : null,
              enabled: _enabled != saved.enabled ? _enabled : null,
              enableAt: _effectiveEnableAt != saved.enableAt
                  ? _effectiveEnableAt
                  : null,
              clearEnableAt:
                  saved.enableAt != null &&
                  _effectiveEnableAt == null &&
                  !_enabled,
            ),
          );
    if (!mounted) return;
    _saved = view;
    _resetFrom(view.block);
    showInfo(
      context,
      saved == null
          ? 'Bloc « ${view.block.name} » créé.'
          : 'Modifications enregistrées.',
    );
  });

  /// Fills the fields from [block], or from the template (`null`).
  void _resetFrom(Block? block) {
    _name.text = block?.name ?? widget.template?.name ?? '';
    _domains = [...?(block?.domains ?? widget.template?.domains)];
    _schedule = block?.schedule ?? const AlwaysSchedule();
    _enabled = block?.enabled ?? true;
    _enableAt = block?.enableAt;
    _domainInput.clear();
  }

  Future<void> _confirmLeave() async {
    final ok = await confirm(
      context,
      title: 'Quitter sans enregistrer ?',
      message: 'Vos modifications de ce bloc seront perdues.',
      confirmLabel: 'Quitter',
      destructive: true,
    );
    if (ok && mounted) Navigator.of(context).pop();
  }

  Future<void> _pickEnableAt() async {
    final now = _engineNow();
    if (now == null) return;
    final chosen = _enableAt ?? now.add(const Duration(hours: 1));
    final start = (chosen.isBefore(now) ? now : chosen).toLocal();
    final date = await showDatePicker(
      context: context,
      initialDate: start,
      firstDate: now.toLocal(),
      lastDate: now.toLocal().add(const Duration(days: 3660)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(start),
    );
    if (time == null) return;
    setState(
      () => _enableAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      ).toUtc(),
    );
  }

  Future<void> _delete(Block block) async {
    final ok = await confirm(
      context,
      title: 'Supprimer « ${block.name} » ?',
      message: 'Ses domaines ne seront plus bloqués.',
      confirmLabel: 'Supprimer',
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _run((api) async {
      await api.deleteBlock(block.id);
      if (!mounted) return;
      showInfo(context, 'Bloc « ${block.name} » supprimé.');
      Navigator.of(context).pop();
    });
  }

  /// The engine's time, never the system clock (it may be changed).
  /// `null`, with a message, when the engine does not answer now: a lock
  /// dialog would only end in a failure (the last known status may be old).
  DateTime? _engineNow() {
    if (ref.read(statusProvider).isReachable) return _readEngineNow();
    showInfo(context, 'Moteur injoignable : réessayez dans un instant.');
    return null;
  }

  DateTime? _readEngineNow() =>
      ref.read(statusProvider).engineNow(ref.read(monotonicClockProvider)());

  // The lock actions keep the fields: they never change the content, and
  // unsaved edits stay. The refreshed list brings the new lock.

  Future<void> _lock(Block block) async {
    final now = _engineNow();
    if (now == null) return;
    final request = await showLockDialog(
      context,
      blockName: block.name,
      schedule: block.schedule,
      now: () => mounted ? _readEngineNow() ?? now : now,
      hasTrustedTime: ref.read(statusProvider).status?.trustedTime != null,
      startLaterOnly: !block.enabled,
    );
    if (request == null) return;
    await _run((api) => api.lock(block.id, request));
  }

  Future<void> _extend(Block block, Lock lock) async {
    final until = lock.until;
    if (_engineNow() == null || until == null) return;
    final request = await showExtendLockDialog(
      context,
      currentEnd: until,
      allowsExit: lock.exitPolicy.allowsExit,
    );
    if (request == null) return;
    await _run((api) => api.extendLock(block.id, request));
  }

  Future<void> _changeFreeze(
    Block block,
    Lock lock, {
    required bool inForce,
  }) async {
    if (_engineNow() == null) return;
    final request = await showFreezeDialog(
      context,
      current: lock.freezeBefore,
      inForce: inForce,
    );
    if (request == null) return;
    await _run((api) => api.extendLock(block.id, request));
  }

  Future<void> _removeLock(Block block) async {
    final pending = block.lock == null && block.pendingLock != null;
    final ok = await confirm(
      context,
      title: pending ? 'Annuler le verrou programmé ?' : 'Retirer le verrou ?',
      message: pending
          ? 'Le verrou ne démarrera pas. Le bloc reste tel quel.'
          : 'Le bloc reste actif selon son planning, mais redevient '
                'modifiable à tout moment.',
      confirmLabel: pending ? 'Annuler le verrou' : 'Retirer le verrou',
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _run((api) async {
      await api.removeLock(block.id);
      if (!mounted) return;
      showInfo(
        context,
        pending ? 'Verrou programmé annulé.' : 'Verrou retiré.',
      );
    });
  }

  Future<void> _startExit(Block block, Lock lock) async {
    final ok = await confirm(
      context,
      title: 'Sortie de secours',
      message:
          'Étapes : ${exitPolicySummary(lock.exitPolicy)}. Le blocage '
          'continue jusqu’au bout. Une sortie réussie lève seulement le '
          'verrou : le bloc reste actif et redevient modifiable.',
      confirmLabel: 'Commencer',
    );
    if (!ok || !mounted) return;
    String? password;
    if (lock.exitPolicy.password != null) {
      password = await showExitPasswordDialog(context);
      if (password == null || !mounted) return;
    }
    await _run((api) async {
      final started = await api.startExit(block.id, password: password);
      if (!mounted) return;
      switch (started) {
        case ExitChallengeStarted(:final challenge):
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => ChallengePage(
                title: 'Sortie de secours',
                explanation: 'Bloc « ${block.name} »',
                challenge: challenge,
              ),
            ),
          );
        case ExitCountdownStarted(:final endsAt):
          showInfo(
            context,
            'Compte à rebours démarré : fin le ${formatDateTime(endsAt)}.',
          );
        case ExitLockLifted():
          showInfo(context, 'Verrou levé.');
      }
    });
  }

  Future<void> _cancelExit(Block block) async {
    final ok = await confirm(
      context,
      title: 'Annuler la sortie ?',
      message:
          'Le compte à rebours s’arrête et le verrou reste en place. Pour '
          'sortir plus tard, il faudra tout recommencer.',
      confirmLabel: 'Annuler la sortie',
    );
    if (!ok) return;
    await _run((api) => api.cancelExit(block.id));
  }

  @override
  Widget build(BuildContext context) {
    final live = _saved;
    final saved = live?.block;
    final lock = saved?.lock;
    // In force: the hardening rules apply now (a lock during the time ranges
    // may be suspended). The engine says it; without its answer, any lock
    // counts (fail-closed).
    final locked = lock != null && (live?.lockInForce ?? true);
    final edited = _hasEdits;
    final snapshot = ref.watch(statusProvider);
    final trustedNow = snapshot.status?.trustedTime == null
        ? null
        : snapshot.engineNow(ref.watch(monotonicClockProvider)());
    final problems = _problems(saved, trustedNow);
    final readOnly = ref.watch(engineReadOnlyProvider);
    return PopScope(
      canPop: !edited,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_confirmLeave());
      },
      child: _page(
        context,
        live: live,
        locked: locked,
        edited: edited,
        problems: problems,
        readOnly: readOnly,
      ),
    );
  }

  Widget _page(
    BuildContext context, {
    required BlockView? live,
    required bool locked,
    required bool edited,
    required List<String> problems,
    required bool readOnly,
  }) {
    final saved = live?.block;
    final lock = saved?.lock;
    final snapshot = ref.watch(statusProvider);
    return Scaffold(
      appBar: AppBar(
        title: Text(_creating ? 'Nouveau bloc' : 'Bloc « ${saved!.name} »'),
        actions: [
          if (saved != null)
            Tooltip(
              message: locked
                  ? 'Bloc verrouillé : impossible de le supprimer'
                  : 'Supprimer le bloc',
              child: IconButton(
                icon: const Icon(Icons.delete_outline),
                onPressed: locked || _busy || readOnly
                    ? null
                    : () => _delete(saved),
              ),
            ),
          const SizedBox(width: 8),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          if (readOnly)
            Notice(
              snapshot.status?.mode == EngineMode.degraded
                  ? 'Mode dégradé : le moteur n’accepte aucune modification.'
                  : 'Le moteur et l’application n’ont pas la même version : '
                        'aucune modification possible avant la mise à jour.',
              kind: NoticeKind.warning,
            ),
          if (live != null) _ActivityLine(live),
          SectionCard(
            title: 'Bloc',
            icon: Icons.block,
            children: [
              TextField(
                key: const ValueKey('block-name'),
                controller: _name,
                maxLength: Block.maxNameLength,
                decoration: const InputDecoration(labelText: 'Nom'),
                onChanged: (_) => setState(() {}),
              ),
              Tooltip(
                message: locked
                    ? 'Bloc verrouillé : impossible de le désactiver'
                    : '',
                child: SwitchListTile(
                  key: const ValueKey('block-enabled'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Activé'),
                  subtitle: const Text(
                    'Un bloc désactivé ne bloque rien, quel que soit son '
                    'planning.',
                  ),
                  value: _enabled,
                  onChanged: locked
                      ? null
                      : (v) => setState(() => _enabled = v),
                ),
              ),
              if (lock != null && !locked)
                Text(
                  _enabled
                      ? 'Verrou suspendu : désactiver le bloc retire son '
                            'verrou.'
                      : 'Enregistrer ce bloc désactivé retirera son verrou.',
                  style: _enabled
                      ? null
                      : TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (!_enabled)
                _EnableAtRow(
                  enableAt: _enableAt,
                  onPick: _pickEnableAt,
                  onClear: () => setState(() => _enableAt = null),
                ),
            ],
          ),
          SectionCard(
            title: 'Domaines (${_domains.length})',
            icon: Icons.language,
            children: [
              if (locked)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text(
                    'Verrouillé : on peut ajouter des domaines, pas en '
                    'retirer.',
                  ),
                ),
              DomainEditor(
                input: _domainInput,
                domains: _domains,
                protectedDomains: locked ? saved!.domains : const {},
                onChanged: (d) => setState(() => _domains = d),
              ),
              const SizedBox(height: 8),
              Text(
                'Un domaine couvre ses sous-domaines (youtube.com couvre '
                'www.youtube.com).',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          SectionCard(
            title: 'Planning',
            icon: Icons.schedule,
            children: [
              if (locked)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text(
                    'Verrouillé : le planning peut seulement être élargi.',
                  ),
                ),
              ScheduleEditor(
                schedule: _schedule,
                onChanged: (s) => setState(() => _schedule = s),
              ),
              const SizedBox(height: 16),
              Ticking(
                builder: (_) => WeekTimeline(
                  key: const ValueKey('block-timeline'),
                  schedule: _schedule,
                  locked: _timelineCoverage(saved),
                  lockedAlways: saved?.lock?.isDuringSlots == false,
                  now: snapshot.engineNow(ref.read(monotonicClockProvider)()),
                ),
              ),
            ],
          ),
          for (final problem in problems)
            Notice(problem, kind: NoticeKind.error),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const ValueKey('block-save'),
                icon: const Icon(Icons.save),
                onPressed:
                    (_creating || edited) &&
                        problems.isEmpty &&
                        !_busy &&
                        !readOnly
                    ? () => _save(saved)
                    : null,
                label: Text(_creating ? 'Créer le bloc' : 'Enregistrer'),
              ),
              if (!_creating && edited)
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() => _resetFrom(saved)),
                  child: const Text('Annuler les modifications'),
                ),
            ],
          ),
          const SizedBox(height: 16),
          if (saved != null)
            _LockSection(
              block: saved,
              busy: _busy || readOnly,
              dirty: edited,
              onLock: () => _lock(saved),
              view: live!,
              onExtend: (lock) => _extend(saved, lock),
              onChangeFreeze: (lock, {required inForce}) =>
                  _changeFreeze(saved, lock, inForce: inForce),
              onRemove: () => _removeLock(saved),
              onExit: (lock) => _startExit(saved, lock),
              onCancelExit: () => _cancelExit(saved),
            ),
        ],
      ),
    );
  }
}

/// Active now or not, and the next change.
class _ActivityLine extends StatelessWidget {
  const _ActivityLine(this.view);

  final BlockView view;

  @override
  Widget build(BuildContext context) {
    final next = view.nextTransitionAt;
    final nextText = next == null
        ? ''
        : ' · prochain changement le ${formatDateTime(next)}';
    return Notice(
      '${view.active ? 'Actif maintenant' : 'Inactif maintenant'}$nextText',
    );
  }
}

/// "Start by itself on …" for a disabled block.
class _EnableAtRow extends StatelessWidget {
  const _EnableAtRow({
    required this.enableAt,
    required this.onPick,
    required this.onClear,
  });

  final DateTime? enableAt;
  final VoidCallback onPick;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final at = enableAt;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            at == null
                ? 'Pas de démarrage programmé.'
                : 'Démarrage programmé : ${formatDateTime(at)}.',
          ),
          OutlinedButton.icon(
            key: const ValueKey('enable-at-button'),
            icon: const Icon(Icons.schedule),
            onPressed: onPick,
            label: Text(at == null ? 'Activer plus tard…' : 'Changer la date…'),
          ),
          if (at != null)
            TextButton(
              key: const ValueKey('enable-at-clear'),
              onPressed: onClear,
              child: const Text('Annuler le démarrage'),
            ),
        ],
      ),
    );
  }
}

class _LockSection extends ConsumerWidget {
  const _LockSection({
    required this.block,
    required this.view,
    required this.busy,
    required this.dirty,
    required this.onLock,
    required this.onExtend,
    required this.onChangeFreeze,
    required this.onRemove,
    required this.onExit,
    required this.onCancelExit,
  });

  final Block block;
  final BlockView view;
  final bool busy;
  final bool dirty;
  final VoidCallback onLock;
  final void Function(Lock lock) onExtend;
  final void Function(Lock lock, {required bool inForce}) onChangeFreeze;
  final VoidCallback onRemove;
  final void Function(Lock lock) onExit;
  final VoidCallback onCancelExit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lock = block.lock;
    final snapshot = ref.watch(statusProvider);
    final monotonic = ref.watch(monotonicClockProvider);
    if (lock == null) {
      if (block.pendingLock case final pending?) {
        return _pendingSection(context, pending, snapshot, monotonic);
      }
      final reason = dirty ? 'Enregistrez d’abord les modifications.' : null;
      return SectionCard(
        title: 'Verrou',
        icon: Icons.lock_open,
        children: [
          const Text(
            'Ce bloc n’est pas verrouillé : il peut être modifié, désactivé '
            'ou supprimé à tout moment.',
          ),
          if (!block.enabled)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Bloc désactivé : seul un verrou programmé est possible (il '
                'activera le bloc à son début).',
              ),
            ),
          if (reason != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(reason),
            ),
          const SizedBox(height: 12),
          FilledButton.icon(
            key: const ValueKey('lock-button'),
            icon: const Icon(Icons.lock),
            onPressed: busy || reason != null ? null : onLock,
            label: const Text('Verrouiller…'),
          ),
        ],
      );
    }
    final exitState = lock.exitState;
    final inForce = view.lockInForce;
    final phaseChange = view.lockPhaseChangeAt;
    return SectionCard(
      title: inForce ? 'Verrouillé' : 'Verrou suspendu',
      icon: inForce ? Icons.lock : Icons.lock_clock,
      children: [
        Ticking(
          builder: (_) {
            final now = snapshot.engineNow(monotonic());
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InfoRow('Type', lockModeLabel(lock.mode)),
                if (lock.isDuringSlots) ...[
                  InfoRow(
                    'État',
                    inForce
                        ? 'En vigueur (créneau ou gel) : le bloc ne peut '
                              'qu’être durci'
                        : 'Suspendu : le bloc est modifiable, et le verrou '
                              'peut être retiré',
                  ),
                  if (phaseChange != null)
                    InfoRow(
                      inForce
                          ? 'Suspendu à partir du'
                          : 'En vigueur à partir du',
                      '${formatDateTime(phaseChange)}'
                      '${remaining(phaseChange, now)}',
                    ),
                  InfoRow(
                    'Gel avant un créneau',
                    freezeLabel(lock.freezeBefore),
                  ),
                ],
                if (lock.until case final until?)
                  InfoRow(
                    lock.isDuringSlots ? 'Fin (build de dév.)' : 'Jusqu’au',
                    '${formatDateTime(until)}${remaining(until, now)}',
                  ),
                InfoRow(
                  'Sortie de secours',
                  exitPolicySummary(lock.exitPolicy),
                ),
                if (lock.passwordRetryAt case final retryAt?
                    when now != null && retryAt.isAfter(now))
                  InfoRow(
                    'Mot de passe',
                    'trop d’erreurs : nouvel essai possible à '
                        '${formatTime(retryAt)}${remaining(retryAt, now)}',
                  ),
                if (exitState case CountdownRunning(:final endsAt))
                  InfoRow(
                    'Sortie en cours',
                    'compte à rebours jusqu’au ${formatDateTime(endsAt)}'
                        '${remaining(endsAt, now)}. Le blocage continue '
                        'pendant ce temps.',
                  ),
              ],
            );
          },
        ),
        if (snapshot.status?.trustedTime == null)
          Notice(
            lock.isDuringSlots
                ? 'Heure fiable pas encore reçue : le verrou est considéré '
                      'comme en vigueur tant qu’elle manque.'
                : 'Heure fiable pas encore reçue : le verrou ne peut pas '
                      'expirer tant qu’elle manque.',
            kind: NoticeKind.warning,
          ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            if (lock.isDuringSlots)
              FilledButton.tonalIcon(
                key: const ValueKey('freeze-button'),
                icon: const Icon(Icons.ac_unit),
                onPressed: busy
                    ? null
                    : () => onChangeFreeze(lock, inForce: inForce),
                label: const Text('Changer le gel…'),
              )
            else
              FilledButton.tonalIcon(
                icon: const Icon(Icons.more_time),
                onPressed: busy ? null : () => onExtend(lock),
                label: const Text('Repousser la fin…'),
              ),
            if (lock.isDuringSlots && !inForce)
              OutlinedButton.icon(
                key: const ValueKey('remove-lock-button'),
                icon: const Icon(Icons.lock_open),
                onPressed: busy ? null : onRemove,
                label: const Text('Retirer le verrou'),
              ),
            if (exitState is CountdownRunning)
              OutlinedButton(
                onPressed: busy ? null : onCancelExit,
                child: const Text('Annuler la sortie'),
              )
            else if (lock.exitPolicy.allowsExit && inForce)
              OutlinedButton.icon(
                key: const ValueKey('exit-button'),
                icon: const Icon(Icons.exit_to_app),
                onPressed: busy ? null : () => onExit(lock),
                label: const Text('Sortie de secours…'),
              ),
          ],
        ),
      ],
    );
  }

  Widget _pendingSection(
    BuildContext context,
    PendingLock pending,
    StatusSnapshot snapshot,
    Duration Function() monotonic,
  ) {
    final lock = pending.lock;
    return SectionCard(
      title: 'Verrou programmé',
      icon: Icons.schedule,
      children: [
        Ticking(
          builder: (_) {
            final now = snapshot.engineNow(monotonic());
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InfoRow(
                  'Début',
                  '${formatDateTime(pending.startsAt)}'
                      '${remaining(pending.startsAt, now)}',
                ),
                InfoRow('Type', lockModeLabel(lock.mode)),
                if (lock.isDuringSlots)
                  InfoRow(
                    'Gel avant un créneau',
                    freezeLabel(lock.freezeBefore),
                  )
                else if (lock.until case final until?)
                  InfoRow('Jusqu’au', formatDateTime(until)),
                InfoRow(
                  'Sortie de secours',
                  exitPolicySummary(lock.exitPolicy),
                ),
              ],
            );
          },
        ),
        const Text(
          'Jusqu’à son début, le bloc reste modifiable et le verrou peut être '
          'annulé.',
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          key: const ValueKey('cancel-pending-lock-button'),
          icon: const Icon(Icons.cancel_outlined),
          onPressed: busy ? null : onRemove,
          label: const Text('Annuler le verrou programmé'),
        ),
      ],
    );
  }
}
