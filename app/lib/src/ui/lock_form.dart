import 'package:meta/meta.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The lock dialog's fields, read. The rules are core's [validateLockTerms]
/// and [validateLockStart]: the dialog only checks them early, the engine
/// checks again and decides.
@immutable
final class LockForm {
  const LockForm({
    required this.useDuration,
    required this.duration,
    required this.until,
    required this.textEnabled,
    required this.textLength,
    required this.countdownEnabled,
    required this.countdownMinutes,
    this.mode = LockMode.until,
    this.freezeBefore = Duration.zero,
    this.startLater = false,
    this.startsAt,
    this.passwordEnabled = false,
    this.password = '',
    this.passwordConfirmation = '',
  });

  /// Mode B ("until …") or mode A ("during the time ranges").
  final LockMode mode;

  /// Mode B: `true` to lock for [duration], `false` until [until].
  final bool useDuration;

  /// `null` when not a valid duration.
  final Duration? duration;
  final DateTime? until;

  /// Mode A: how long before each time range the block is frozen.
  final Duration freezeBefore;

  /// `true`: the lock starts by itself at [startsAt].
  final bool startLater;
  final DateTime? startsAt;

  final bool textEnabled;

  /// As typed, `null` when not a number.
  final int? textLength;
  final bool countdownEnabled;

  /// As typed (decimals allowed), `null` when not a number.
  final double? countdownMinutes;

  /// A third party's password, typed twice.
  final bool passwordEnabled;
  final String password;
  final String passwordConfirmation;

  bool get duringSlots => mode == LockMode.duringSlots;

  /// `null` when [countdownMinutes] is not a number of minutes a [Duration]
  /// can hold.
  Duration? get countdown {
    final minutes = countdownMinutes;
    if (minutes == null || !(minutes >= 0 && minutes <= _maxMinutes)) {
      return null;
    }
    return Duration(seconds: (minutes * 60).round());
  }

  /// When the lock starts if sent at [now] (engine time), `null` when the
  /// scheduled start is not chosen yet.
  DateTime? startAt(DateTime now) => startLater ? startsAt : now;

  /// When the lock ends if sent at [now] (engine time), `null` when not
  /// chosen yet, or for a lock during the time ranges (no end: in
  /// development builds, the engine ends it after the lock limit).
  DateTime? endAt(DateTime now) {
    if (duringSlots) return null;
    if (!useDuration) return until;
    final duration = this.duration;
    final start = startAt(now);
    return duration == null || start == null ? null : start.add(duration);
  }

  /// The request, once [lockFormErrors] is empty.
  LockRequest toRequest() => LockRequest(
    mode: mode,
    duration: !duringSlots && useDuration ? duration : null,
    until: !duringSlots && !useDuration ? until : null,
    freezeBefore: duringSlots ? freezeBefore : Duration.zero,
    startsAt: startLater ? startsAt : null,
    password: passwordEnabled ? password : null,
    exitPolicy: _exitPolicy(),
  );

  ExitPolicy _exitPolicy() => ExitPolicy(
    randomTextLength: textEnabled ? textLength : null,
    countdown: countdownEnabled ? countdown : null,
  );

  /// The exit policy as the engine will keep it (the password as a marker).
  ExitPolicy get exitPolicyPreview => _exitPolicy().withPassword(
    passwordEnabled ? ExitPassword.redactedMarker() : null,
  );
}

/// About 1 900 years: far beyond any lock, far below the overflow of a
/// [Duration].
const _maxMinutes = 1e9;

/// Problems of [form] at [now] (engine time) for a block with [schedule],
/// in French. Empty: send it.
List<String> lockFormErrors(
  LockForm form, {
  required DateTime now,
  Schedule? schedule,
  LockLimits limits = LockLimits.current,
}) {
  final duration = form.duration;
  final missing = [
    if (!form.duringSlots &&
        form.useDuration &&
        (duration == null || duration <= Duration.zero))
      'Indiquez une durée.',
    if (!form.duringSlots && !form.useDuration && form.until == null)
      'Choisissez la date et l’heure de fin.',
    if (form.startLater && form.startsAt == null)
      'Choisissez la date et l’heure de début.',
    if (form.textEnabled && form.textLength == null)
      'Indiquez la longueur du texte.',
    if (form.countdownEnabled && form.countdown == null)
      'Indiquez la durée du compte à rebours.',
    if (form.passwordEnabled && form.password != form.passwordConfirmation)
      'Les deux mots de passe ne sont pas identiques.',
  ];
  if (missing.isNotEmpty) return missing;
  final ExitPolicy policy;
  try {
    policy = form._exitPolicy();
  } on RuleViolationException catch (e) {
    return [for (final v in e.violations) v.message];
  }
  final start = form.startAt(now)!;
  return [
    if (form.startLater)
      for (final v in validateLockStart(start, now: now, limits: limits))
        v.message,
    for (final v in validateLockTerms(
      mode: form.mode,
      until: form.endAt(now),
      freezeBefore: form.duringSlots ? form.freezeBefore : Duration.zero,
      schedule: schedule,
      exitPolicy: policy,
      passwordLength: form.passwordEnabled ? form.password.length : null,
      start: start,
      now: now,
      limits: limits,
    ))
      v.message,
  ];
}

/// `j`, `h`, `min` fields to a duration; `null` when one is not a number or
/// is over 999 999 (a [Duration] would overflow).
Duration? parseDurationFields(String days, String hours, String minutes) {
  int? read(String text) => text.trim().isEmpty ? 0 : int.tryParse(text.trim());
  final values = [read(days), read(hours), read(minutes)];
  if (values.any((v) => v == null || v < 0 || v > 999999)) return null;
  return Duration(days: values[0]!, hours: values[1]!, minutes: values[2]!);
}
