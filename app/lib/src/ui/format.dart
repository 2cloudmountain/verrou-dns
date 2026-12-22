import 'package:verroudns_core/verroudns_core.dart';

// French texts shared by the screens and the tray.

String plural(int count, String one, String many) => count <= 1 ? one : many;

String modeLabel(EngineMode mode) => switch (mode) {
  EngineMode.notConfigured => 'Non configuré',
  EngineMode.normal => 'Normal',
  EngineMode.apiAccessLost => 'Accès à NextDNS perdu',
  EngineMode.fallback => 'Mode secours',
  EngineMode.degraded => 'Mode dégradé',
  EngineMode.unknown => 'Inconnu',
};

String modeExplanation(EngineMode mode) => switch (mode) {
  EngineMode.notConfigured =>
    'Aucune clé API NextDNS : le DNS local filtre lui-même les blocs actifs. '
        'Ajoutez la clé dans les réglages.',
  EngineMode.normal => 'NextDNS applique les blocs actifs.',
  EngineMode.apiAccessLost =>
    'L’API NextDNS refuse l’accès depuis au moins 10 min (clé révoquée ?). '
        'Le DNS local filtre lui-même les blocs verrouillés actifs.',
  EngineMode.fallback =>
    'NextDNS est en panne : un DoH de secours répond, et le DNS local filtre '
        'lui-même tous les blocs actifs.',
  EngineMode.degraded =>
    'L’état du moteur et sa copie de secours sont illisibles : Internet est '
        'coupé et rien ne peut être modifié. La désinstallation devient '
        'possible après le délai de sécurité (24 h).',
  EngineMode.unknown =>
    'Le moteur est plus récent que l’application : '
        'mettez l’application à jour.',
};

const _weekdays = [
  'lundi',
  'mardi',
  'mercredi',
  'jeudi',
  'vendredi',
  'samedi',
  'dimanche',
];

const _months = [
  'janvier',
  'février',
  'mars',
  'avril',
  'mai',
  'juin',
  'juillet',
  'août',
  'septembre',
  'octobre',
  'novembre',
  'décembre',
];

String weekdayLabel(Weekday day) => _weekdays[day.index];

String _two(int n) => n.toString().padLeft(2, '0');

/// `18:05` in local time.
String formatTime(DateTime instant) {
  final local = instant.toLocal();
  return '${_two(local.hour)}:${_two(local.minute)}';
}

/// `jeudi 11 décembre 2026 à 18:05` in local time.
String formatDateTime(DateTime instant) {
  final local = instant.toLocal();
  return '${_weekdays[local.weekday - 1]} ${local.day} '
      '${_months[local.month - 1]} ${local.year} à ${formatTime(local)}';
}

/// `2 j 3 h`, `1 h 05 min`, `12 min`, `45 s`.
String formatDuration(Duration duration) {
  final d = duration.isNegative ? Duration.zero : duration;
  if (d.inDays > 0) {
    final hours = d.inHours % 24;
    return '${d.inDays} j${hours > 0 ? ' $hours h' : ''}';
  }
  if (d.inHours > 0) {
    return '${d.inHours} h ${_two(d.inMinutes % 60)} min';
  }
  if (d.inMinutes > 0) {
    final seconds = d.inSeconds % 60;
    return d.inMinutes < 10 && seconds > 0
        ? '${d.inMinutes} min ${_two(seconds)} s'
        : '${d.inMinutes} min';
  }
  return '${d.inSeconds} s';
}

/// ` (encore 12 min)`, empty when the engine's time is unknown.
String remaining(DateTime end, DateTime? now) =>
    now == null ? '' : ' (encore ${formatDuration(end.difference(now))})';

/// `Toujours actif`, or the ranges day by day.
String scheduleSummary(Schedule schedule) => switch (schedule) {
  AlwaysSchedule() => 'Toujours actif',
  WeeklySchedule(:final days) when days.isEmpty => 'Jamais actif',
  WeeklySchedule(:final days) => [
    for (final MapEntry(key: day, value: ranges) in days.entries)
      '${weekdayLabel(day)} ${ranges.join(', ')}',
  ].join(' · '),
};

String exitPolicySummary(ExitPolicy policy) {
  if (!policy.allowsExit) return 'Aucune sortie avant la fin du verrou';
  return [
    if (policy.password != null) 'mot de passe du tiers',
    if (policy.randomTextLength case final length?)
      'défi texte de $length caractères',
    if (policy.countdown case final countdown?)
      'compte à rebours de ${formatDuration(countdown)}',
  ].join(', puis ');
}

/// The message of an API failure, for a snackbar or a dialog.
String errorMessage(Object error) => switch (error) {
  ApiException(:final error) when error.violations.length > 1 =>
    error.violations.map((v) => v.message).join('\n'),
  ApiException(:final error) => error.message,
  RuleViolationException(:final violations) =>
    violations.map((v) => v.message).join('\n'),
  _ => 'Erreur inattendue : $error',
};

/// `Aucun`, `30 min`, `1 h`, `La veille (24 h avant)`.
String freezeLabel(Duration freeze) {
  if (freeze == Duration.zero) return 'Aucun';
  if (freeze == const Duration(hours: 24)) return 'La veille (24 h avant)';
  return formatLockDuration(freeze);
}

/// What a lock of [mode] means, in one line.
String lockModeLabel(LockMode mode) => switch (mode) {
  LockMode.until => 'Jusqu’à une date',
  LockMode.duringSlots => 'Pendant les créneaux',
};

/// The kind of an upcoming change, as a notification says it.
String transitionLabel(TransitionKind kind) => switch (kind) {
  TransitionKind.lockEnds => 'Fin du verrou',
  TransitionKind.lockEngages => 'Le verrou entre en vigueur',
  TransitionKind.lockSuspends => 'Le verrou est suspendu (modifiable)',
  TransitionKind.lockStarts => 'Début du verrou programmé',
  TransitionKind.blockStarts => 'Démarrage programmé du bloc',
  TransitionKind.countdownEnds => 'Fin du compte à rebours de sortie',
  TransitionKind.unknown => 'Changement',
};
