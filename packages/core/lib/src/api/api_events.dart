import 'package:meta/meta.dart';
import 'package:verroudns_core/src/api/api_dtos.dart';
import 'package:verroudns_core/src/api/api_error.dart';
import 'package:verroudns_core/src/challenge/challenge.dart';
import 'package:verroudns_core/src/json.dart';

// Messages of the WebSocket `/v1/events` (PLAN §6, decision 006).

/// Path of the WebSocket.
const String kEventsPath = '$kApiPrefix/events';

/// Client → engine: one challenge event. The engine timestamps it on
/// reception (PLAN §3.4.1).
@immutable
sealed class ChallengeCommand {
  const ChallengeCommand(this.sessionId);

  factory ChallengeCommand.fromJson(JsonMap json) {
    final type = readField<String>(json, 'type');
    final sessionId = readField<String>(json, 'sessionId');
    return switch (type) {
      'challenge.key' => ChallengeKey(
        sessionId,
        readField<String>(json, 'char'),
      ),
      'challenge.backspace' => ChallengeBackspace(sessionId),
      'challenge.paste' => ChallengePaste(sessionId),
      'challenge.submit' => ChallengeSubmit(sessionId),
      _ => throw FormatException('Unknown client message "$type"'),
    };
  }

  final String sessionId;

  String get type;

  JsonMap toJson() => {'type': type, 'sessionId': sessionId};
}

/// One typed character. More than one character resets the challenge.
final class ChallengeKey extends ChallengeCommand {
  const ChallengeKey(super.sessionId, this.character);

  final String character;

  @override
  String get type => 'challenge.key';

  @override
  JsonMap toJson() => {...super.toJson(), 'char': character};
}

final class ChallengeBackspace extends ChallengeCommand {
  const ChallengeBackspace(super.sessionId);

  @override
  String get type => 'challenge.backspace';
}

/// A paste was intercepted by the UI: the engine generates a new challenge.
final class ChallengePaste extends ChallengeCommand {
  const ChallengePaste(super.sessionId);

  @override
  String get type => 'challenge.paste';
}

final class ChallengeSubmit extends ChallengeCommand {
  const ChallengeSubmit(super.sessionId);

  @override
  String get type => 'challenge.submit';
}

/// Engine → client.
@immutable
sealed class EngineEvent {
  const EngineEvent();

  factory EngineEvent.fromJson(JsonMap json) {
    final type = readField<String>(json, 'type');
    return switch (type) {
      'state.changed' => StateChanged(
        EngineStatus.fromJson(asJsonMap(json['status'], 'status')),
      ),
      'challenge.reset' => ChallengeResetEvent(
        reason: _reasonFromJson(readField<String>(json, 'reason')),
        challenge: ChallengeImage.fromJson(
          asJsonMap(json['challenge'], 'challenge'),
        ),
      ),
      'challenge.passed' => ChallengePassedEvent(
        sessionId: readField<String>(json, 'sessionId'),
        result: ChallengeResult.fromJson(readField<String>(json, 'result')),
        countdownEndsAt: readOptionalInstant(json, 'countdownEndsAt'),
      ),
      'countdown.tick' => CountdownTick(
        blockId: readField<String>(json, 'blockId'),
        endsAt: readInstant(json, 'endsAt'),
        remainingSeconds: readField<int>(json, 'remainingSeconds'),
      ),
      'error' => ErrorEvent(ApiError.fromJson(json)),
      _ => throw FormatException('Unknown engine event "$type"'),
    };
  }

  JsonMap toJson();
}

/// Something changed: the new status. Clients refetch what they display.
final class StateChanged extends EngineEvent {
  const StateChanged(this.status);

  final EngineStatus status;

  @override
  JsonMap toJson() => {'type': 'state.changed', 'status': status.toJson()};
}

/// The challenge was replaced: show the new image, clear the input.
final class ChallengeResetEvent extends EngineEvent {
  const ChallengeResetEvent({required this.reason, required this.challenge});

  final ChallengeResetReason reason;
  final ChallengeImage challenge;

  @override
  JsonMap toJson() => {
    'type': 'challenge.reset',
    'reason': reason.name,
    'challenge': challenge.toJson(),
  };
}

/// What a passed challenge did.
enum ChallengeResult {
  /// The lock is lifted (no countdown in the exit policy).
  lockLifted,

  /// The exit countdown started.
  countdownStarted,

  /// The fallback mode is active.
  fallbackActivated;

  static ChallengeResult fromJson(String name) => values.firstWhere(
    (r) => r.name == name,
    orElse: () => throw FormatException('Unknown challenge result "$name"'),
  );
}

final class ChallengePassedEvent extends EngineEvent {
  const ChallengePassedEvent({
    required this.sessionId,
    required this.result,
    this.countdownEndsAt,
  });

  final String sessionId;
  final ChallengeResult result;
  final DateTime? countdownEndsAt;

  @override
  JsonMap toJson() => {
    'type': 'challenge.passed',
    'sessionId': sessionId,
    'result': result.name,
    'countdownEndsAt': countdownEndsAt == null
        ? null
        : writeInstant(countdownEndsAt!),
  };
}

/// Sent every second while an exit countdown runs.
final class CountdownTick extends EngineEvent {
  const CountdownTick({
    required this.blockId,
    required this.endsAt,
    required this.remainingSeconds,
  });

  final String blockId;
  final DateTime endsAt;
  final int remainingSeconds;

  @override
  JsonMap toJson() => {
    'type': 'countdown.tick',
    'blockId': blockId,
    'endsAt': writeInstant(endsAt),
    'remainingSeconds': remainingSeconds,
  };
}

/// A client message was refused.
final class ErrorEvent extends EngineEvent {
  const ErrorEvent(this.error);

  final ApiError error;

  @override
  JsonMap toJson() => {'type': 'error', ...error.toJson()};
}

ChallengeResetReason _reasonFromJson(String name) =>
    ChallengeResetReason.values.firstWhere(
      (r) => r.name == name,
      orElse: () => throw FormatException('Unknown reset reason "$name"'),
    );
