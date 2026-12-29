import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/net/http_call_guard.dart';

/// An [HttpTransport] that can be closed, so its owner can replace it.
abstract interface class ClosableHttpTransport implements HttpTransport {
  /// Closes idle connections. In-flight requests are aborted with [force],
  /// otherwise they finish first. New requests are refused either way.
  void close({bool force = true});
}

/// `HttpTransport` backed by `dart:io`.
///
/// The daemon passes a `connectionFactory` that connects to known IPs with
/// SNI (spike S1), so it never depends on the system DNS (which points to
/// itself). Without one, host names go through the system DNS.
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
         // Plain bodies (see [_exchange]): `HttpClient` does not notice that
         // a compressed one stops short.
         ..autoUncompress = false
         ..userAgent = null
         // Straight to the bootstrap IPs, never through a proxy.
         ..findProxy = ((_) => 'DIRECT') {
    if (connectionFactory != null) {
      _client.connectionFactory = connectionFactory;
    }
  }

  final HttpClient _client;
  final Duration timeout;

  /// Largest response body read, `null` for no limit.
  final int? maxBodyBytes;

  /// Nothing to do about a stray error: no connection serves twice.
  final _zone = HttpErrorZone((_) {});

  bool _closed = false;

  /// A request that fails or times out is aborted: otherwise it keeps
  /// waiting for an answer that never comes, and its socket stays open for
  /// good (the engine ran out of descriptors, 2026-12-21).
  ///
  /// [timeout] covers the whole exchange. Redirects are not followed: the
  /// connection goes to fixed addresses, and one to `http:` would drop TLS.
  @override
  Future<HttpReply> send(HttpCall call) async {
    if (_closed) throw TransportException('transport closed');
    final running = AbortableHttpCall();
    try {
      return await _zone.run(() => _exchange(call, running)).timeout(timeout);
    } on Object catch (e) {
      running.abort();
      switch (e) {
        // Closed before the request was opened.
        case StateError(:final message) when _closed:
          throw TransportException(message, e);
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

  Future<HttpReply> _exchange(HttpCall call, AbortableHttpCall running) async {
    final request = await _client.openUrl(call.method, call.url);
    running.started(request);
    // One call per connection: these are rare, and the leftovers of an answer
    // must not pass for the next one.
    request
      ..followRedirects = false
      ..persistentConnection = false;
    request.headers.removeAll(HttpHeaders.acceptEncodingHeader);
    call.headers.forEach(request.headers.set);
    final body = call.body;
    if (body != null) {
      final bytes = utf8.encode(body);
      request
        ..contentLength = bytes.length
        ..add(bytes);
    }
    final response = await request.close();
    final text = utf8.decode(
      await running.readBody(
        response,
        maxBytes: maxBodyBytes,
        tooLarge: () =>
            TransportException('response larger than $maxBodyBytes bytes'),
      ),
    );
    final headers = <String, String>{};
    response.headers.forEach((name, values) {
      headers[name] = values.join(', ');
    });
    return HttpReply(
      statusCode: response.statusCode,
      headers: headers,
      body: text,
    );
  }

  @override
  void close({bool force = true}) {
    _closed = true;
    _client.close(force: force);
  }
}
