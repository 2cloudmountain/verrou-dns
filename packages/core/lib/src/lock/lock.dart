import 'package:meta/meta.dart';
import 'package:verroudns_core/src/build_mode.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';
import 'package:verroudns_core/src/lock/exit_password.dart';
import 'package:verroudns_core/src/time/frozen_time_zone.dart';

/// How a lock can be lifted before its end. Frozen when the lock is created.
///
/// Every step is optional. When several are set they come in this order:
/// the third party's password, the text challenge, then the countdown. When
/// none is set, there is no way out before the lock ends.
@immutable
final class ExitPolicy {
  ExitPolicy({this.randomTextLength, this.countdown, this.password}) {
    if ((randomTextLength != null && randomTextLength! <= 0) ||
        (countdown != null && countdown! <= Duration.zero)) {
      throw RuleViolationException.single(
        ErrorCodes.invalidExitPolicy,
        'Sortie de secours invalide : la longueur du texte et la durée du '
        'compte à rebours doivent être positives.',
      );
    }
  }

  /// No early exit at all.
  factory ExitPolicy.none() => ExitPolicy();

  /// Refuses unknown fields: a policy written by a newer version may hold a
  /// stricter step, and must never be read as an easier one (decision 015).
  /// Such a state file is unreadable, so the engine fails closed.
  factory ExitPolicy.fromJson(JsonMap json) {
    checkKnownFields(json, _jsonFields, 'exitPolicy');
    final password = json['password'];
    return ExitPolicy(
      randomTextLength: readField<int?>(json, 'randomTextLength'),
      countdown: readOptionalSeconds(json, 'countdownSeconds'),
      password: password == null
          ? null
          : ExitPassword.fromJson(asJsonMap(password, 'exitPolicy.password')),
    );
  }

  static const _jsonFields = {
    'randomTextLength',
    'countdownSeconds',
    'password',
  };

  /// Length of the random text challenge, or `null` for no text step.
  final int? randomTextLength;

  /// Countdown duration, or `null` for no countdown step.
  final Duration? countdown;

  /// Salted hash of the password a third party typed when locking, or `null`
  /// for no password step. The password itself is never kept.
  final ExitPassword? password;

  /// Whether an early exit is possible at all.
  bool get allowsExit =>
      randomTextLength != null || countdown != null || password != null;

  /// Copy with [password] set.
  ExitPolicy withPassword(ExitPassword? password) => ExitPolicy(
    randomTextLength: randomTextLength,
    countdown: countdown,
    password: password,
  );

  /// With [redactSecrets] (API answers), the password hash is replaced by a
  /// marker: the salt and the hash never leave the engine.
  JsonMap toJson({bool redactSecrets = false}) => {
    'randomTextLength': randomTextLength,
    'countdownSeconds': countdown?.inSeconds,
    if (password case final password?)
      'password': redactSecrets ? ExitPassword.redactedJson : password.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is ExitPolicy &&
      other.randomTextLength == randomTextLength &&
      other.countdown == countdown &&
      other.password == password;

  @override
  int get hashCode => Object.hash(randomTextLength, countdown, password);

  @override
  String toString() =>
      'ExitPolicy(text: $randomTextLength, countdown: $countdown, '
      'password: ${password != null})';
}

/// Progress of an early exit.
@immutable
sealed class ExitState {
  const ExitState();

  factory ExitState.fromJson(JsonMap json) {
    final type = readField<String>(json, 'type');
    return switch (type) {
      'none' => const ExitIdle(),
      'countdownRunning' => CountdownRunning(readInstant(json, 'endsAt')),
      _ => throw FormatException('Unknown exit state "$type"'),
    };
  }

  JsonMap toJson();
}

/// No exit in progress.
@immutable
final class ExitIdle extends ExitState {
  const ExitIdle();

  @override
  JsonMap toJson() => {'type': 'none'};

  @override
  bool operator ==(Object other) => other is ExitIdle;

  @override
  int get hashCode => (ExitIdle).hashCode;

  @override
  String toString() => 'ExitIdle';
}

/// The exit countdown runs until [endsAt] (trusted time, UTC). The block
/// stays enforced meanwhile.
@immutable
final class CountdownRunning extends ExitState {
  CountdownRunning(DateTime endsAt) : endsAt = endsAt.toUtc();

  final DateTime endsAt;

  @override
  JsonMap toJson() => {
    'type': 'countdownRunning',
    'endsAt': writeInstant(endsAt),
  };

  @override
  bool operator ==(Object other) =>
      other is CountdownRunning && other.endsAt == endsAt;

  @override
  int get hashCode => endsAt.hashCode;

  @override
  String toString() => 'CountdownRunning(until $endsAt)';
}

/// What a lock covers (docs/propositions/options-de-verrou.md §3.2).
enum LockMode {
  /// Mode B, « verrouillé jusqu'au … »: until [Lock.until], the block can
  /// only be hardened, inside and outside its time ranges.
  until('until'),

  /// Mode A, « verrouillé pendant les créneaux »: the lock is in force only
  /// while the block is active, and [Lock.freezeBefore] before each of its
  /// time ranges. Outside, the block can be changed freely.
  duringSlots('duringSlots');

  LockMode(this.jsonName);

  final String jsonName;

  static LockMode fromJson(String name) => values.firstWhere(
    (m) => m.jsonName == name,
    orElse: () => throw FormatException('Unknown lock mode "$name"'),
  );
}

/// A lock on a block. While it is in force (see `isLockInForce`), the block
/// can only be hardened.
@immutable
final class Lock {
  /// [until] is required in mode B. In mode A it is `null` (no end), except
  /// in development builds, where every lock ends within 10 min.
  Lock({
    required DateTime? until,
    required this.exitPolicy,
    required this.timeZone,
    this.mode = LockMode.until,
    this.freezeBefore = Duration.zero,
    this.exitState = const ExitIdle(),
    this.passwordFailures = 0,
    DateTime? passwordRetryAt,
  }) : until = until?.toUtc(),
       passwordRetryAt = passwordRetryAt?.toUtc() {
    if (mode == LockMode.until && this.until == null) {
      throw const FormatException('A lock "until" needs an end');
    }
    if (freezeBefore.isNegative ||
        (mode == LockMode.until && freezeBefore != Duration.zero)) {
      throw const FormatException('Invalid lock freeze');
    }
    if (passwordFailures < 0) {
      throw const FormatException('Invalid password failure count');
    }
  }

  /// Reads both schema 1 (mode B only, no password fields) and schema 2.
  factory Lock.fromJson(JsonMap json) => Lock(
    until: readOptionalInstant(json, 'until'),
    mode: LockMode.fromJson(readField<String?>(json, 'mode') ?? 'until'),
    freezeBefore:
        readOptionalSeconds(json, 'freezeBeforeSeconds') ?? Duration.zero,
    exitPolicy: ExitPolicy.fromJson(
      asJsonMap(json['exitPolicy'], 'lock.exitPolicy'),
    ),
    timeZone: FrozenTimeZone.fromJson(
      asJsonMap(json['timeZone'], 'lock.timeZone'),
    ),
    exitState: ExitState.fromJson(
      asJsonMap(json['exitState'], 'lock.exitState'),
    ),
    passwordFailures: readField<int?>(json, 'passwordFailures') ?? 0,
    passwordRetryAt: readOptionalInstant(json, 'passwordRetryAt'),
  );

  /// End of the lock (UTC), compared against the trusted clock only. `null`
  /// for a mode A lock without end.
  final DateTime? until;
  final LockMode mode;

  /// Mode A: the lock comes back into force this long before each time range
  /// of the block. Always zero in mode B.
  final Duration freezeBefore;
  final ExitPolicy exitPolicy;

  /// The machine's time zone captured when the lock was created
  /// (`FrozenTimeZone.capture`). The block's schedule is evaluated in it for
  /// the whole lock, whatever the current system time zone.
  final FrozenTimeZone timeZone;
  final ExitState exitState;

  /// Wrong passwords typed in a row (see `exit_password.dart`).
  final int passwordFailures;

  /// Trusted time before which no password may be tried again.
  final DateTime? passwordRetryAt;

  bool get isDuringSlots => mode == LockMode.duringSlots;

  Lock copyWith({
    DateTime? until,
    Duration? freezeBefore,
    ExitState? exitState,
    int? passwordFailures,
    DateTime? passwordRetryAt,
    bool clearPasswordRetryAt = false,
  }) => Lock(
    until: until ?? this.until,
    mode: mode,
    freezeBefore: freezeBefore ?? this.freezeBefore,
    exitPolicy: exitPolicy,
    timeZone: timeZone,
    exitState: exitState ?? this.exitState,
    passwordFailures: passwordFailures ?? this.passwordFailures,
    passwordRetryAt: clearPasswordRetryAt
        ? null
        : passwordRetryAt ?? this.passwordRetryAt,
  );

  /// See [ExitPolicy.toJson] for [redactSecrets].
  JsonMap toJson({bool redactSecrets = false}) => {
    'until': until == null ? null : writeInstant(until!),
    'mode': mode.jsonName,
    'freezeBeforeSeconds': freezeBefore.inSeconds,
    'exitPolicy': exitPolicy.toJson(redactSecrets: redactSecrets),
    'timeZone': timeZone.toJson(),
    'exitState': exitState.toJson(),
    'passwordFailures': passwordFailures,
    'passwordRetryAt': passwordRetryAt == null
        ? null
        : writeInstant(passwordRetryAt!),
  };

  @override
  bool operator ==(Object other) =>
      other is Lock &&
      other.until == until &&
      other.mode == mode &&
      other.freezeBefore == freezeBefore &&
      other.exitPolicy == exitPolicy &&
      other.timeZone == timeZone &&
      other.exitState == exitState &&
      other.passwordFailures == passwordFailures &&
      other.passwordRetryAt == passwordRetryAt;

  @override
  int get hashCode => Object.hash(
    until,
    mode,
    freezeBefore,
    exitPolicy,
    timeZone,
    exitState,
    passwordFailures,
    passwordRetryAt,
  );

  @override
  String toString() =>
      'Lock(${mode.jsonName}, until: $until, freeze: $freezeBefore, '
      '$exitPolicy, $exitState)';
}

/// A lock that starts by itself at [startsAt] (best-effort time), once
/// (docs/propositions/options-de-verrou.md §3.3). Until then the block is
/// not locked and the start can be cancelled.
@immutable
final class PendingLock {
  PendingLock({required DateTime startsAt, required this.lock})
    : startsAt = startsAt.toUtc();

  factory PendingLock.fromJson(JsonMap json) => PendingLock(
    startsAt: readInstant(json, 'startsAt'),
    lock: Lock.fromJson(asJsonMap(json['lock'], 'pendingLock.lock')),
  );

  final DateTime startsAt;
  final Lock lock;

  JsonMap toJson({bool redactSecrets = false}) => {
    'startsAt': writeInstant(startsAt),
    'lock': lock.toJson(redactSecrets: redactSecrets),
  };

  @override
  bool operator ==(Object other) =>
      other is PendingLock && other.startsAt == startsAt && other.lock == lock;

  @override
  int get hashCode => Object.hash(startsAt, lock);

  @override
  String toString() => 'PendingLock(at $startsAt, $lock)';
}

/// Limits that differ between development and final builds (PLAN §7).
final class LockLimits {
  const LockLimits({
    required this.maxLockDuration,
    required this.minCountdown,
    required this.freezeChoices,
    required this.minPasswordLength,
    this.minRandomTextLength = 20,
    this.maxRandomTextLength = ExitPolicyDefaults.maxChallengeLength,
    this.maxPasswordLength = 128,
  });

  /// Development builds: locks of 10 min at most (a mode A lock ends 10 min
  /// after it starts, a scheduled lock starts within 10 min), 30 s
  /// countdowns, a 2 min freeze to test mode A, 4-character passwords.
  static const dev = LockLimits(
    maxLockDuration: Duration(minutes: 10),
    minCountdown: Duration(seconds: 30),
    freezeChoices: [
      Duration.zero,
      Duration(minutes: 2),
      Duration(minutes: 30),
      Duration(hours: 1),
      Duration(hours: 24),
    ],
    minPasswordLength: 4,
  );

  /// Final builds: no maximum, countdowns of 15 min at least, passwords of
  /// 8 characters at least.
  static const release = LockLimits(
    maxLockDuration: null,
    minCountdown: Duration(minutes: 15),
    freezeChoices: [
      Duration.zero,
      Duration(minutes: 30),
      Duration(hours: 1),
      Duration(hours: 24),
    ],
    minPasswordLength: 8,
  );

  /// Limits of the current build.
  static const LockLimits current = kVerrouDev ? dev : release;

  /// Maximum time between now and [Lock.until], or `null` for no limit.
  /// Also bounds how far ahead a lock may be scheduled, and gives mode A
  /// locks an implicit end.
  final Duration? maxLockDuration;

  /// Freeze durations offered for a mode A lock: none, 30 min, 1 h, or the
  /// day before (24 h, question 1 of the proposal).
  final List<Duration> freezeChoices;

  /// Bounds of the third party's password (question 5 of the proposal).
  final int minPasswordLength;
  final int maxPasswordLength;

  final Duration minCountdown;
  final int minRandomTextLength;

  /// The longest challenge whose image was checked readable (spike S7): a
  /// typo of one more digit must not make the early exit out of reach.
  final int maxRandomTextLength;
}

/// Default values suggested by the UI when locking (PLAN §3.3).
abstract final class ExitPolicyDefaults {
  static const randomTextLength = 200;
  static const countdown = Duration(minutes: 60);

  /// Longest challenge whose image was checked readable (spike S7).
  static const maxChallengeLength = 500;

  /// Length of the "NextDNS is down" fallback challenge (PLAN §3.6): 500
  /// characters, 20 in development builds so the owner's tests stay short.
  static const int fallbackChallengeLength = kVerrouDev
      ? 20
      : maxChallengeLength;
}

/// Delays of the "NextDNS is down" fallback mode (PLAN §3.6), shared by the
/// engine that applies them and the app that explains them. Development
/// builds use shorter delays (PLAN §7).
abstract final class FallbackDelays {
  static const releaseAvailableAfter = Duration(minutes: 5);
  static const releaseDuration = Duration(minutes: 30);
  static const devAvailableAfter = Duration(seconds: 30);
  static const devDuration = Duration(minutes: 5);

  /// Continuous NextDNS DoH failure before the fallback mode is available.
  static const Duration availableAfter = kVerrouDev
      ? devAvailableAfter
      : releaseAvailableAfter;

  /// How long the fallback mode lasts once activated.
  static const Duration duration = kVerrouDev ? devDuration : releaseDuration;
}

/// Number of 5-character groups per line, in the challenge image and in the
/// app's input field, so both show the same lines.
const int kChallengeGroupsPerLine = 6;
