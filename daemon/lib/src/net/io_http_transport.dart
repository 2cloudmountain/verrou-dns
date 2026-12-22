import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
    this.maxBodyBytes,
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

  /// Largest response body read (once decompressed), `null` for no limit.
  final int? maxBodyBytes;

  /// A request that fails or times out is aborted: otherwise it keeps
  /// waiting for an answer that never comes, and its socket stays open for
  /// good (the engine ran out of descriptors, 2026-12-21).
  ///
  /// [timeout] covers the whole exchange. Redirects are not followed: the
  /// connection goes to fixed addresses, and one to `http:` would drop TLS.
  @override
  Future<HttpReply> send(HttpCall call) async {
    var failed = false;
    final watch = Stopwatch()..start();
    Duration left() {
      final rest = timeout - watch.elapsed;
      return rest.isNegative ? Duration.zero : rest;
    }

    HttpClientRequest? request;
    // A request opened after its timeout is aborted as soon as it exists.
    final opening = _client.openUrl(call.method, call.url).then((opened) {
      request = opened;
      if (failed) opened.abort();
      return opened;
    });
    try {
      final opened = await opening.timeout(left());
      opened.followRedirects = false;
      call.headers.forEach(opened.headers.set);
      final body = call.body;
      if (body != null) {
        final bytes = utf8.encode(body);
        opened
          ..contentLength = bytes.length
          ..add(bytes);
      }
      final response = await opened.close().timeout(left());
      final text = await _read(response).timeout(left());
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
        case TlsException(:final message):
          throw TransportException('TLS: $message', e);
        case HttpException(:final message):
          throw TransportException(message, e);
        case FormatException(:final message):
          throw TransportException('body is not UTF-8: $message', e);
      }
      rethrow;
    }
  }

  Future<String> _read(HttpClientResponse response) async {
    final limit = maxBodyBytes;
    if (limit == null) return await utf8.decodeStream(response);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      bytes.add(chunk);
      if (bytes.length > limit) {
        throw TransportException('response larger than $limit bytes');
      }
    }
    return utf8.decode(bytes.takeBytes());
  }

  @override
  void close({bool force = true}) => _client.close(force: force);
}
