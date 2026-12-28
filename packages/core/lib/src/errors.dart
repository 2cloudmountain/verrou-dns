import 'package:meta/meta.dart';

/// A broken business rule, with a stable machine code and a French message
/// meant for the user (CLI and Flutter display `message` as is).
@immutable
final class RuleViolation {
  const RuleViolation(this.code, this.message);

  /// Stable identifier, e.g. `LOCK_FORBIDS_REMOVAL`. Never translated.
  final String code;

  /// User-facing explanation, in French.
  final String message;

  Map<String, Object?> toJson() => {'code': code, 'message': message};

  @override
  bool operator ==(Object other) =>
      other is RuleViolation && other.code == code && other.message == message;

  @override
  int get hashCode => Object.hash(code, message);

  @override
  String toString() => '$code: $message';
}

/// Thrown when an operation is refused by one or more [RuleViolation]s.
final class RuleViolationException implements Exception {
  RuleViolationException(Iterable<RuleViolation> violations)
    : violations = List.unmodifiable(violations) {
    if (this.violations.isEmpty) {
      throw ArgumentError.value(violations, 'violations', 'must not be empty');
    }
  }

  RuleViolationException.single(String code, String message)
    : this([RuleViolation(code, message)]);

  final List<RuleViolation> violations;

  /// Codes of all violations, handy for tests and logs.
  List<String> get codes => [for (final v in violations) v.code];

  @override
  String toString() => 'RuleViolationException(${violations.join('; ')})';
}

/// Stable error codes. Grouped here so the API, the CLI and the app share them.
abstract final class ErrorCodes {
  // Input validation.
  static const invalidDomain = 'INVALID_DOMAIN';
  static const invalidBlockId = 'INVALID_BLOCK_ID';
  static const invalidBlockName = 'INVALID_BLOCK_NAME';
  static const invalidTimeRange = 'INVALID_TIME_RANGE';
  static const invalidExitPolicy = 'INVALID_EXIT_POLICY';
  static const duplicateBlockId = 'DUPLICATE_BLOCK_ID';
  static const invalidVpn = 'INVALID_VPN';

  // Hardening rules while a lock is active.
  static const lockForbidsRemoval = 'LOCK_FORBIDS_REMOVAL';
  static const lockForbidsScheduleReduction = 'LOCK_FORBIDS_SCHEDULE_REDUCTION';
  static const lockForbidsDisable = 'LOCK_FORBIDS_DISABLE';
  static const lockForbidsDeletion = 'LOCK_FORBIDS_DELETION';
  static const lockForbidsShortening = 'LOCK_FORBIDS_SHORTENING';
  static const lockForbidsExitPolicyChange = 'LOCK_FORBIDS_EXIT_POLICY_CHANGE';
  static const lockForbidsExitStateChange = 'LOCK_FORBIDS_EXIT_STATE_CHANGE';
  static const lockForbidsTimeZoneChange = 'LOCK_FORBIDS_TIME_ZONE_CHANGE';
  static const lockForbidsModeChange = 'LOCK_FORBIDS_MODE_CHANGE';
  static const lockForbidsFreezeReduction = 'LOCK_FORBIDS_FREEZE_REDUCTION';
  static const lockInForce = 'LOCK_IN_FORCE';
  static const lockHasNoEnd = 'LOCK_HAS_NO_END';

  // Lock creation.
  static const lockAlreadyExists = 'LOCK_ALREADY_EXISTS';
  static const lockRequiresEnabledBlock = 'LOCK_REQUIRES_ENABLED_BLOCK';
  static const lockUntilInPast = 'LOCK_UNTIL_IN_PAST';
  static const lockTooLong = 'LOCK_TOO_LONG';
  static const exitTextTooShort = 'EXIT_TEXT_TOO_SHORT';
  static const exitTextTooLong = 'EXIT_TEXT_TOO_LONG';
  static const exitCountdownTooShort = 'EXIT_COUNTDOWN_TOO_SHORT';
  static const exitPasswordTooShort = 'EXIT_PASSWORD_TOO_SHORT';
  static const exitPasswordTooLong = 'EXIT_PASSWORD_TOO_LONG';
  static const invalidFreeze = 'INVALID_FREEZE';
  static const lockFreezeOnlyDuringSlots = 'LOCK_FREEZE_ONLY_DURING_SLOTS';
  static const lockDuringSlotsNoSlot = 'LOCK_DURING_SLOTS_NO_SLOT';
  static const lockDuringSlotsNeverSuspended =
      'LOCK_DURING_SLOTS_NEVER_SUSPENDED';

  // Scheduled starts.
  static const lockAlreadyScheduled = 'LOCK_ALREADY_SCHEDULED';
  static const lockStartInPast = 'LOCK_START_IN_PAST';
  static const lockStartTooFar = 'LOCK_START_TOO_FAR';
  static const blockStartInPast = 'BLOCK_START_IN_PAST';
  static const blockStartRequiresDisabled =
      'BLOCK_START_REQUIRES_DISABLED_BLOCK';

  // Exit flow.
  static const exitNotAvailable = 'EXIT_NOT_AVAILABLE';
  static const exitCountdownAlreadyRunning = 'EXIT_COUNTDOWN_ALREADY_RUNNING';
  static const exitNoCountdownRunning = 'EXIT_NO_COUNTDOWN_RUNNING';
  static const exitRequiresTrustedTime = 'EXIT_REQUIRES_TRUSTED_TIME';
  static const exitPasswordRequired = 'EXIT_PASSWORD_REQUIRED';
  static const exitPasswordWrong = 'EXIT_PASSWORD_WRONG';
  static const exitPasswordRetryLater = 'EXIT_PASSWORD_RETRY_LATER';
  static const exitLockChanged = 'EXIT_LOCK_CHANGED';

  // Engine.
  static const blockNotFound = 'BLOCK_NOT_FOUND';
  static const blockNotLocked = 'BLOCK_NOT_LOCKED';
  static const templateNotFound = 'TEMPLATE_NOT_FOUND';
  static const tooManyDomains = 'TOO_MANY_DOMAINS';
  static const tooManyBlocks = 'TOO_MANY_BLOCKS';
  static const tooManyTimeRanges = 'TOO_MANY_TIME_RANGES';
  static const emptyUpdate = 'EMPTY_UPDATE';
  static const challengeNotFound = 'CHALLENGE_NOT_FOUND';
  static const featureRemoved = 'FEATURE_REMOVED';
  static const stateUnreadable = 'STATE_UNREADABLE';
  static const vpnNothingPending = 'VPN_NOTHING_PENDING';

  // Import of blocks.
  static const invalidImportFile = 'INVALID_IMPORT_FILE';
  static const invalidImportVersion = 'INVALID_IMPORT_VERSION';
  static const invalidImportLock = 'INVALID_IMPORT_LOCK';

  // Uninstallation.
  static const uninstallForbiddenByLock = 'UNINSTALL_FORBIDDEN_BY_LOCK';
  static const uninstallForbiddenDegraded = 'UNINSTALL_FORBIDDEN_DEGRADED';
  static const uninstallForceUnavailable = 'UNINSTALL_FORCE_UNAVAILABLE';
  static const uninstallUnavailable = 'UNINSTALL_UNAVAILABLE';
  static const uninstallInProgress = 'UNINSTALL_IN_PROGRESS';
  static const adminTokenRequired = 'ADMIN_TOKEN_REQUIRED';

  // Locked update (decision 018).
  static const updateBadManifest = 'UPDATE_BAD_MANIFEST';
  static const updateBadSignature = 'UPDATE_BAD_SIGNATURE';
  static const updateFileMismatch = 'UPDATE_FILE_MISMATCH';
  static const updateWrongBuildMode = 'UPDATE_WRONG_BUILD_MODE';
  static const updateWrongPlatform = 'UPDATE_WRONG_PLATFORM';
  static const updateNotNewer = 'UPDATE_NOT_NEWER';
  static const updateSchemaUnsupported = 'UPDATE_SCHEMA_UNSUPPORTED';
  static const updateUnavailable = 'UPDATE_UNAVAILABLE';
  static const updateInProgress = 'UPDATE_IN_PROGRESS';
  static const updateNothingPending = 'UPDATE_NOTHING_PENDING';

  // Local API transport.
  static const badRequest = 'BAD_REQUEST';
  static const unauthorized = 'UNAUTHORIZED';
  static const forbiddenRequest = 'FORBIDDEN_REQUEST';
  static const notFound = 'NOT_FOUND';
  static const methodNotAllowed = 'METHOD_NOT_ALLOWED';
  static const internalError = 'INTERNAL_ERROR';
  static const tooManyConnections = 'TOO_MANY_CONNECTIONS';
  static const daemonUnreachable = 'DAEMON_UNREACHABLE';
}
