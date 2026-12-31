import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';
import 'package:verroudns_daemon/src/net/http_call_guard.dart';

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
    _turns.use(_client);
  }

  static const _mediaType = 'application/dns-message';
  static const _maxResponseLength = 65535;
  static const _idleTimeout = Duration(seconds: 30);

  /// Same margin as `TrustedClock`.
  static const _maxAnswerSleep = Duration(minutes: 1);

  /// Calls at once on one client: HTTP/1.1 carries one query per connection.
  /// The next ones wait inside their own timeout, so a few names slow to
  /// resolve must not hold them all.
  static const _maxCallsPerClient = 32;

  /// Calls at once in all, those of the replaced clients included: each one
  /// may hold a socket.
  static const _maxCalls = 128;

  /// Too little time to open a connection and get an answer.
  static const _leastUseful = Duration(milliseconds: 100);

  /// Not the queue of `HttpClient`: a call that gave up would stay in it, and
  /// later open a connection for nothing. An outage made hundreds of them.
  final _turns = _Turns(perClient: _maxCallsPerClient, total: _maxCalls);

  static DateTime _systemNow() => const RealSystemClock().now();

  final DohEndpoint endpoint;
  final Duration timeout;
  final void Function(DateTime serverTime)? onServerTime;

  /// Optional debug sink for DoH errors, non-200 responses and bootstrap
  /// connection attempts.
  final void Function(String message)? debugLog;

  /// Exposed so the engine can see which address is in use.
  final BootstrapConnector connector;
  late _Client _client;
  bool _closed = false;

  /// System time, which goes on while the machine sleeps, unlike timers.
  final DateTime Function() now;
  DateTime? _lastUse;

  /// Clients replaced after a failure, force-closed once their in-flight
  /// calls had [timeout] to finish (or at [close]).
  final _retired = <_Client, Timer>{};

  _Client _newClient() {
    late final _Client client;
    return client = _Client(
      _newHttpClient(),
      HttpErrorZone((error) {
        debugLog?.call('${endpoint.url.host}: stray error: $error');
        _resetClientIfSame(client);
      }),
    );
  }

  HttpClient _newHttpClient() => HttpClient()
    ..userAgent = null
    // A DNS message is not compressed (see [_exchange]): a small answer must
    // not be able to grow into gigabytes.
    ..autoUncompress = false
    // Straight to the bootstrap IPs, never through a proxy.
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = timeout
    ..idleTimeout = _idleTimeout
    // Never reached: [_turns] sets the limits.
    ..maxConnectionsPerHost = _maxCalls
    ..connectionFactory = connector.call;

  @override
  String get label => endpoint.label;

  /// Tries once more on a new connection after a transport failure (a socket
  /// dropped by a VPN or firewall change, or an idle keep-alive closed by the
  /// server), so one broken connection does not answer SERVFAIL. Both
  /// attempts share [timeout].
  @override
  Future<Uint8List> exchange(Uint8List query) async {
    final DnsQuestion question;
    try {
      question = DnsQuery.parse(query).question;
    } on DnsFormatException catch (e) {
      throw UpstreamException('$label: invalid query', e);
    }
    _dropConnectionsAfterSleep();
    final elapsed = Stopwatch()..start();
    final _Turn turn;
    try {
      turn = await _turns.take(timeout);
    } on TimeoutException catch (e) {
      debugLog?.call('${endpoint.url.host}: timeout after $timeout (waiting)');
      throw UpstreamException('$label: timeout after $timeout', e);
    }
    try {
      if (timeout - elapsed.elapsed < _leastUseful) {
        throw UpstreamException('$label: timeout after $timeout');
      }
      return await _tryTwice(query, question, turn, elapsed);
    } finally {
      _turns.release(turn);
    }
  }

  Future<Uint8List> _tryTwice(
    Uint8List query,
    DnsQuestion question,
    _Turn turn,
    Stopwatch elapsed,
  ) async {
    if (_closed) throw UpstreamException('$label: closed');
    try {
      return await _attempt(query, question, turn, timeout - elapsed.elapsed);
    } on _TransportFailure catch (first) {
      final left = timeout - elapsed.elapsed;
      if (_closed || left <= Duration.zero) throw first.upstream;
      debugLog?.call('${endpoint.url.host}: retrying on a new connection');
      try {
        return await _attempt(query, question, turn, left);
      } on _TransportFailure catch (second) {
        throw second.upstream;
      }
    }
  }

  /// A failed or timed-out call is aborted: otherwise its request keeps
  /// waiting for an answer that never comes and its socket stays open for
  /// good (the engine ran out of descriptors, 2026-12-21).
  Future<Uint8List> _attempt(
    Uint8List query,
    DnsQuestion question,
    _Turn turn,
    Duration budget,
  ) async {
    final client = _client;
    turn.moveTo(client);
    final call = AbortableHttpCall();
    try {
      return await client.zone
          .run(() => _exchange(client.http, query, question, call))
          .timeout(budget);
    } on UpstreamException {
      call.abort();
      rethrow;
    } on _OutOfStep catch (e) {
      call.abort();
      debugLog?.call('${endpoint.url.host}: ${e.message}');
      _resetClientIfSame(client);
      throw _TransportFailure(UpstreamException('$label: ${e.message}'));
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
  void _resetClientIfSame(_Client failed) {
    if (_closed || !identical(_client, failed)) return;
    _client = _newClient();
    _retired[failed] = Timer(timeout, () {
      _retired.remove(failed);
      failed.http.close(force: true);
    });
    // The queries waiting behind stuck calls leave at once on the new client.
    _turns.use(_client);
  }

  Future<Uint8List> _exchange(
    HttpClient client,
    Uint8List query,
    DnsQuestion question,
    AbortableHttpCall call,
  ) async {
    final sentAt = now();
    final request = await client.postUrl(endpoint.url);
    call.started(request);
    // A redirect would leave the known addresses, or even TLS, and bring back
    // a `Date` that is not to be trusted.
    request.followRedirects = false;
    request.headers
      ..removeAll(HttpHeaders.acceptEncodingHeader)
      ..set(HttpHeaders.contentTypeHeader, _mediaType)
      ..set(HttpHeaders.acceptHeader, _mediaType)
      ..set(HttpHeaders.userAgentHeader, 'VerrouDNS/$kVerrouVersion');
    request
      ..contentLength = query.length
      ..add(query);
    final response = await request.close();

    final date = response.headers.value(HttpHeaders.dateHeader);
    final serverTime = date == null ? null : parseHttpDate(date);
    // The machine may have slept with the answer on its way: its time is then
    // long past, and must not pass for the present one. Only the system clock
    // tells on every system: the monotonic one stops meanwhile on macOS, not
    // on Windows. A call never lasts that long otherwise (see [timeout]).
    final took = now().difference(sentAt);
    if (serverTime != null && took.abs() < _maxAnswerSleep) {
      onServerTime?.call(serverTime);
    }

    final bytes = await call.readBody(
      response,
      maxBytes: _maxResponseLength,
      tooLarge: () {
        debugLog?.call('${endpoint.url.host}: response too large');
        return UpstreamException('$label: response too large');
      },
    );
    if (response.statusCode < HttpStatus.ok) {
      // Interim (103...): the real answer follows, on a connection that
      // `HttpClient` takes for free.
      throw _OutOfStep('interim HTTP ${response.statusCode}');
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
    final DnsQuestion answered;
    try {
      answered = DnsResponseInfo.parse(bytes).question;
    } on DnsFormatException catch (e) {
      debugLog?.call('${endpoint.url.host}: malformed response: ${e.message}');
      throw UpstreamException('$label: malformed response', e);
    }
    if (answered != question) {
      // Perhaps the late answer to the previous query of this connection: the
      // next ones would all be shifted.
      throw _OutOfStep('response for another question ($answered)');
    }
    return bytes;
  }

  @override
  void close() {
    _closed = true;
    _turns.close();
    _client.http.close(force: true);
    for (final MapEntry(key: client, value: timer) in _retired.entries) {
      timer.cancel();
      client.http.close(force: true);
    }
    _retired.clear();
  }
}

/// At most [perClient] calls at once on the client in use, and [total] with
/// those still running on the previous ones. First come, first served; one
/// that waits too long leaves the queue.
final class _Turns {
  _Turns({required this.perClient, required this.total});

  final int perClient;
  final int total;

  late _Client _client;

  /// Changes the client in use: a new one has all its turns free.
  void use(_Client client) {
    _client = client;
    _serve();
  }

  int _running = 0;
  bool _closed = false;
  final _waiting = <Completer<_Turn>>{};

  bool get _free => _closed || (_running < total && _client.calls < perClient);

  /// Waits for a turn, to give back with [release]. Throws a
  /// [TimeoutException], without a turn, after [limit].
  Future<_Turn> take(Duration limit) async {
    if (_free) return _give();
    final turn = Completer<_Turn>();
    _waiting.add(turn);
    try {
      return await turn.future.timeout(limit);
    } on TimeoutException {
      _waiting.remove(turn);
      rethrow;
    }
  }

  void release(_Turn turn) {
    _running--;
    turn._client.calls--;
    _serve();
  }

  /// Nobody waits any more: the calls find the upstream closed.
  void close() {
    _closed = true;
    _serve();
  }

  _Turn _give() {
    _running++;
    return _Turn(_client);
  }

  void _serve() {
    while (_waiting.isNotEmpty && _free) {
      final next = _waiting.first;
      _waiting.remove(next);
      next.complete(_give());
    }
  }
}

/// The right to run one call, counted on the client that runs it.
final class _Turn {
  _Turn(this._client) {
    _client.calls++;
  }

  _Client _client;

  /// The call goes on with [client], replaced meanwhile or after a failure.
  /// It does not wait again, even if [client] is full.
  void moveTo(_Client client) {
    _client.calls--;
    _client = client;
    _client.calls++;
  }
}

/// An [HttpClient] and the zone all its calls run in.
final class _Client {
  _Client(this.http, this.zone);

  final HttpClient http;
  final HttpErrorZone zone;

  /// Calls running on it.
  int calls = 0;
}

/// The connection no longer pairs answers with queries: worth one retry on a
/// new one.
final class _OutOfStep implements Exception {
  _OutOfStep(this.message);

  final String message;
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
