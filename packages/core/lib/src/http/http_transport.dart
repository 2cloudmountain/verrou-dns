/// Minimal HTTP abstraction so `core` stays free of `dart:io`.
///
/// The daemon implements it with `dart:io` (and, from M3, connects by IP with
/// SNI so it never uses the system DNS). Tests use in-memory fakes.
library;

/// An HTTP request with a text body.
final class HttpCall {
  HttpCall({
    required this.method,
    required this.url,
    Map<String, String> headers = const {},
    this.body,
  }) : headers = Map.unmodifiable(headers);

  final String method;
  final Uri url;
  final Map<String, String> headers;
  final String? body;

  @override
  String toString() => '$method $url';
}

/// An HTTP response with a text body. Header names are lowercase.
final class HttpReply {
  HttpReply({
    required this.statusCode,
    Map<String, String> headers = const {},
    this.body = '',
  }) : headers = Map.unmodifiable({
         for (final MapEntry(:key, :value) in headers.entries)
           key.toLowerCase(): value,
       });

  final int statusCode;
  final Map<String, String> headers;
  final String body;
}

/// Sends HTTP requests. Implementations throw [TransportException] when no
/// response could be obtained (DNS, connection, TLS, timeout...).
abstract interface class HttpTransport {
  Future<HttpReply> send(HttpCall call);
}

/// No HTTP response could be obtained.
final class TransportException implements Exception {
  TransportException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => 'TransportException: $message';
}
