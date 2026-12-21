import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';

/// An [HttpTransport] that can be closed, so its owner can replace it.
abstract interface class ClosableHttpTransport implements HttpTransport {
  /// Closes idle connections. In-flight requests are aborted with [force],
  /// otherwise they finish first. New requests are refused either way.
  void close({bool force = true});
}

/// `HttpTransport` backed by `dart:io`.
///
/// M2: plain [HttpClient], resolving host names with the system DNS. Only
/// for the manual NextDNS script. From M3 (spike S1) the daemon passes a
/// `connectionFactory` that connects to bootstrap IPs with SNI, so it never
/// depends on the system DNS (which points to itself).
final class IoHttpTransport implements ClosableHttpTransport {
  IoHttpTransport({
    this.timeout = const Duration(seconds: 15),
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )?
    connectionFactory,
  }) : _client = HttpClient()
         ..connectionTimeout = timeout
         ..userAgent = null
         // Straight to the bootstrap IPs, never through a proxy.
         ..findProxy = ((_) => 'DIRECT') {
    if (connectionFactory != null) {
      _client.connectionFactory = connectionFactory;
    }
  }

  final HttpClient _client;
  final Duration timeout;

  /// A request that fails or times out is aborted: otherwise it keeps
  /// waiting for an answer that never comes, and its socket stays open for
  /// good (the engine ran out of descriptors, 2026-12-21).
  @override
  Future<HttpReply> send(HttpCall call) async {
    var failed = false;
    HttpClientRequest? request;
    // A request opened after its timeout is aborted as soon as it exists.
    final opening = _client.openUrl(call.method, call.url).then((opened) {
      request = opened;
      if (failed) opened.abort();
      return opened;
    });
    try {
      final opened = await opening.timeout(timeout);
      call.headers.forEach(opened.headers.set);
      final body = call.body;
      if (body != null) {
        final bytes = utf8.encode(body);
        opened
          ..contentLength = bytes.length
          ..add(bytes);
      }
      final response = await opened.close().timeout(timeout);
      final text = await utf8.decodeStream(response).timeout(timeout);
      final headers = <String, String>{};
      response.headers.forEach((name, values) {
        headers[name] = values.join(', ');
      });
      return HttpReply(
        statusCode: response.statusCode,
        headers: headers,
        body: text,
      );
    } on Object catch (e) {
      failed = true;
      request?.abort();
      opening.ignore();
      switch (e) {
        case TimeoutException():
          throw TransportException('timeout after $timeout', e);
        case SocketException(:final message):
          throw TransportException(message, e);
        case HandshakeException(:final message):
          throw TransportException('TLS: $message', e);
        case HttpException(:final message):
          throw TransportException(message, e);
      }
      rethrow;
    }
  }

  @override
  void close({bool force = true}) => _client.close(force: force);
}
