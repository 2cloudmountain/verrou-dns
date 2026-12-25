import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';

/// DNS over HTTPS client (RFC 8484, `POST application/dns-message`) that
/// connects by IP with SNI: it never uses the system DNS (decision 004).
///
/// Reports the `Date` header of every response to [onServerTime], a trusted
/// time source (PLAN §3.5).
final class DohUpstream implements ReconnectingUpstream {
  DohUpstream(
    this.endpoint, {
    this.timeout = const Duration(seconds: 5),
    Duration? timeoutPerAddress,
    this.onServerTime,
    SecurityContext? securityContext,
    this.debugLog,
    this.now = _systemNow,
  }) : connector = BootstrapConnector(
         addresses: endpoint.bootstrapIps,
         timeoutPerAddress: timeoutPerAddress ?? const Duration(seconds: 2),
         securityContext: securityContext,
         debugLog: debugLog,
       ) {
    _client = _newClient();
  }

  static const _mediaType = 'application/dns-message';
  static const _maxResponseLength = 65535;
  static const _idleTimeout = Duration(seconds: 30);

  /// HTTP/1.1 carries one query per connection. The next ones wait inside
  /// their own timeout, so a few names slow to resolve must not hold them all.
  static const _maxConnections = 32;
  static DateTime _systemNow() => const RealSystemClock().now();

  final DohEndpoint endpoint;
  final Duration timeout;
  final void Function(DateTime serverTime)? onServerTime;

  /// Optional debug sink for DoH errors, non-200 responses and bootstrap
  /// connection attempts.
  final void Function(String message)? debugLog;

  /// Exposed so the engine can see which address is in use.
  final BootstrapConnector connector;
  late HttpClient _client;
  bool _closed = false;

  /// System time, which goes on while the machine sleeps, unlike timers.
  final DateTime Function() now;
  DateTime? _lastUse;

  /// Clients replaced after a failure, force-closed once their in-flight
  /// calls had [timeout] to finish (or at [close]).
  final _retired = <HttpClient>{};

  HttpClient _newClient() => HttpClient()
    ..userAgent = null
    // Straight to the bootstrap IPs, never through a proxy.
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = timeout
    ..idleTimeout = _idleTimeout
    ..maxConnectionsPerHost = _maxConnections
    ..connectionFactory = connector.call;

  @override
  String get label => endpoint.label;

  /// Tries once more on a new connection after a transport failure (a socket
  /// dropped by a VPN or firewall change, or an idle keep-alive closed by the
  /// server), so one broken connection does not answer SERVFAIL. Both
  /// attempts share [timeout].
  @override
  Future<Uint8List> exchange(Uint8List query) async {
    _dropConnectionsAfterSleep();
    final elapsed = Stopwatch()..start();
    try {
      return await _attempt(query, timeout);
    } on _TransportFailure catch (first) {
      final left = timeout - elapsed.elapsed;
      if (_closed || left <= Duration.zero) throw first.upstream;
      debugLog?.call('${endpoint.url.host}: retrying on a new connection');
      try {
        return await _attempt(query, left);
      } on _TransportFailure catch (second) {
        throw second.upstream;
      }
    }
  }

  /// A failed or timed-out call is aborted: otherwise its request keeps
  /// waiting for an answer that never comes and its socket stays open for
  /// good (the engine ran out of descriptors, 2026-12-21).
  Future<Uint8List> _attempt(Uint8List query, Duration budget) async {
    final client = _client;
    final call = _Call();
    try {
      return await _exchange(client, query, call).timeout(budget);
    } on UpstreamException {
      call.abort();
      rethrow;
    } on TimeoutException catch (e) {
      call.abort();
      debugLog?.call('${endpoint.url.host}: timeout after $timeout');
      _resetClientIfSame(client);
      throw UpstreamException('$label: timeout after $timeout', e);
    } on Object catch (e) {
      // SocketException, HandshakeException, HttpException...
      call.abort();
      debugLog?.call('${endpoint.url.host}: ${e.runtimeType}: $e');
      _resetClientIfSame(client);
      throw _TransportFailure(UpstreamException('$label: $e', e));
    }
  }

  /// After a sleep, the pooled connections are probably dead, but their idle
  /// timers slept too: the first queries would each wait [timeout] on them.
  /// No connection may be reused after [_idleTimeout] of real time.
  void _dropConnectionsAfterSleep() {
    final time = now();
    final last = _lastUse;
    _lastUse = time;
    if (last != null && time.difference(last).abs() > _idleTimeout) {
      resetConnections();
    }
  }

  @override
  void resetConnections() => _resetClientIfSame(_client);

  /// Stops using the pooled sockets of [failed], for instance after a
  /// transport failure or a timeout, without aborting in-flight calls. It is
  /// force-closed after [timeout]: by then every call on it has ended (each
  /// has at most [timeout]), and anything still open there is a leftover.
  ///
  /// Not closed at once, even without `force`: that cancels the connections
  /// being opened, so one failed query made the others fail with it
  /// ("connection cancelled", 2026-12-22).
  void _resetClientIfSame(HttpClient failed) {
    if (_closed || !identical(_client, failed)) return;
    _client = _newClient();
    _retired.add(failed);
    Timer(timeout, () {
      if (_retired.remove(failed)) failed.close(force: true);
    });
  }

  Future<Uint8List> _exchange(
    HttpClient client,
    Uint8List query,
    _Call call,
  ) async {
    final request = await client.postUrl(endpoint.url);
    call.started(request);
    request.headers
      ..set(HttpHeaders.contentTypeHeader, _mediaType)
      ..set(HttpHeaders.acceptHeader, _mediaType)
      ..set(HttpHeaders.userAgentHeader, 'VerrouDNS/$kVerrouVersion');
    request
      ..contentLength = query.length
      ..add(query);
    final response = await request.close();

    final date = response.headers.value(HttpHeaders.dateHeader);
    final serverTime = date == null ? null : parseHttpDate(date);
    if (serverTime != null) onServerTime?.call(serverTime);

    final body = BytesBuilder(copy: false);
    await for (final chunk in response) {
      body.add(chunk);
      if (body.length > _maxResponseLength) {
        debugLog?.call('${endpoint.url.host}: response too large');
        throw UpstreamException('$label: response too large');
      }
    }
    if (response.statusCode != HttpStatus.ok) {
      debugLog?.call('${endpoint.url.host}: HTTP ${response.statusCode}');
      throw UpstreamException('$label: HTTP ${response.statusCode}');
    }
    final contentType = response.headers.contentType?.mimeType;
    if (contentType != _mediaType) {
      debugLog?.call(
        '${endpoint.url.host}: unexpected content type $contentType',
      );
      throw UpstreamException('$label: unexpected content type $contentType');
    }
    final bytes = body.takeBytes();
    if (bytes.length < dnsHeaderLength) {
      debugLog?.call('${endpoint.url.host}: response too short');
      throw UpstreamException('$label: response too short');
    }
    return bytes;
  }

  @override
  void close() {
    _closed = true;
    _client.close(force: true);
    for (final client in _retired) {
      client.close(force: true);
    }
    _retired.clear();
  }
}

/// One call's request, to abort it after a failure or a timeout, even when
/// the request only exists after the call gave up.
final class _Call {
  HttpClientRequest? _request;
  bool _aborted = false;

  void started(HttpClientRequest request) {
    _request = request;
    if (_aborted) request.abort();
  }

  void abort() {
    _aborted = true;
    _request?.abort();
  }
}

/// A transport failure of one attempt, worth one retry on a new connection.
final class _TransportFailure implements Exception {
  _TransportFailure(this.upstream);

  final UpstreamException upstream;
}

/// Resolves [host] (A and AAAA) through [upstream] itself, without the
/// system DNS (decision 004). Returns an
/// empty list when nothing could be resolved.
Future<List<InternetAddress>> resolveHostViaUpstream(
  DnsUpstream upstream,
  String host,
) async {
  final addresses = <InternetAddress>[];
  for (final type in [DnsType.a, DnsType.aaaa]) {
    try {
      final response = await upstream.exchange(buildQuery(host, type));
      final info = DnsResponseInfo.parse(response);
      if (info.question.name != host.toLowerCase()) continue;
      for (final raw in readAddresses(response)) {
        addresses.add(InternetAddress.fromRawAddress(raw));
      }
    } on UpstreamException {
      continue;
    } on DnsFormatException {
      continue;
    }
  }
  return addresses;
}
