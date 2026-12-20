/// Failure of a NextDNS API call, classified so the daemon can react
/// (back off, switch to "API access lost" mode, recreate the profile...).
sealed class NextDnsException implements Exception {
  NextDnsException(this.message, {this.statusCode, this.codes = const []});

  final String message;
  final int? statusCode;

  /// `errors[].code` values from the response body, if any.
  final List<String> codes;

  /// Whether retrying later may succeed (rate limit, server, network).
  bool get isTransient => false;

  @override
  String toString() =>
      'NextDnsException($message, status: $statusCode, codes: $codes)';
}

/// 401/403: the API key is invalid, revoked, or lacks the required role.
final class NextDnsAccessDenied extends NextDnsException {
  NextDnsAccessDenied(super.message, {super.statusCode, super.codes});
}

/// 404: the profile (or a list entry) does not exist or is not accessible.
final class NextDnsNotFound extends NextDnsException {
  NextDnsNotFound(super.message, {super.statusCode, super.codes});
}

/// 200 with an `errors` array: the request was valid but NextDNS declined
/// the change (e.g. `duplicate`).
final class NextDnsDeclined extends NextDnsException {
  NextDnsDeclined(super.message, {super.statusCode, super.codes});
}

/// 400/413: the request failed validation (e.g. `listLimitExceeded`).
final class NextDnsInvalidRequest extends NextDnsException {
  NextDnsInvalidRequest(super.message, {super.statusCode, super.codes});
}

/// 429: request limit exceeded.
final class NextDnsRateLimited extends NextDnsException {
  NextDnsRateLimited(super.message, {super.statusCode, super.codes});

  @override
  bool get isTransient => true;
}

/// 5xx: server-side failure or timeout.
final class NextDnsServerError extends NextDnsException {
  NextDnsServerError(super.message, {super.statusCode, super.codes});

  @override
  bool get isTransient => true;
}

/// No response (DNS, connection, TLS, timeout...).
final class NextDnsNetworkError extends NextDnsException {
  NextDnsNetworkError(super.message);

  @override
  bool get isTransient => true;
}

/// A response that does not follow the documented format.
final class NextDnsProtocolError extends NextDnsException {
  NextDnsProtocolError(super.message, {super.statusCode});
}
