import 'package:meta/meta.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/json.dart';

/// Error body of the local API: `{"error": {"code", "message",
/// "violations"}}`. [message] is French, for the user.
@immutable
final class ApiError {
  ApiError(
    this.code,
    this.message, {
    Iterable<RuleViolation> violations = const [],
  }) : violations = List.unmodifiable(violations);

  /// One error per broken rule; the first one gives [code] and [message].
  factory ApiError.fromViolations(List<RuleViolation> violations) {
    if (violations.isEmpty) {
      throw ArgumentError.value(violations, 'violations', 'is empty');
    }
    return ApiError(
      violations.first.code,
      violations.length == 1
          ? violations.first.message
          : [for (final v in violations) v.message].join(' '),
      violations: violations,
    );
  }

  factory ApiError.fromJson(JsonMap json) {
    final error = asJsonMap(json['error'], 'error');
    return ApiError(
      readField<String>(error, 'code'),
      readField<String>(error, 'message'),
      violations: [
        for (final (i, raw)
            in (readField<List<Object?>?>(error, 'violations') ?? const [])
                .indexed)
          _violationFromJson(asJsonMap(raw, 'violations[$i]')),
      ],
    );
  }

  final String code;
  final String message;
  final List<RuleViolation> violations;

  /// Codes of every violation, or [code] alone.
  List<String> get codes =>
      violations.isEmpty ? [code] : [for (final v in violations) v.code];

  JsonMap toJson() => {
    'error': {
      'code': code,
      'message': message,
      'violations': [for (final v in violations) v.toJson()],
    },
  };

  @override
  String toString() => '$code: $message';

  static RuleViolation _violationFromJson(JsonMap json) => RuleViolation(
    readField<String>(json, 'code'),
    readField<String>(json, 'message'),
  );
}

/// An API call failed with [statusCode] (0 when the daemon could not be
/// reached at all) and [error].
final class ApiException implements Exception {
  ApiException(this.statusCode, this.error);

  final int statusCode;
  final ApiError error;

  @override
  String toString() => 'ApiException($statusCode, $error)';
}
