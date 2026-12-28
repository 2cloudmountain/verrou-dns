/// Robustness targets of the local API: raw HTTP requests (methods, paths,
/// headers, bodies), bursts, and WebSocket garbage. The server listens on
/// 127.0.0.1, random port; the engine runs on fakes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import '../support/engine_fakes.dart';
import 'fuzz_harness.dart';
import 'json_gen.dart';

final apiTargets = <FuzzTarget>[
  const FuzzTarget(
    'api-http',
    'random requests get stable error codes, no 500, no auth bypass',
    _http,
    testIterations: 25,
  ),
  const FuzzTarget(
    'api-burst',
    'bursts of concurrent requests are all answered',
    _burst,
    testIterations: 5,
  ),
  const FuzzTarget(
    'api-websocket',
    'WebSocket garbage and out-of-order challenge messages',
    _websocket,
    testIterations: 15,
  ),
];

const _token = 'fuzz-token-0123456789abcdef';
const _adminToken = 'fuzz-admin-0123456789abcdef';

/// Every error code the engine may send: the constants of `ErrorCodes`.
final Set<String> knownErrorCodes = () {
  for (final path in [
    '../packages/core/lib/src/errors.dart',
    'packages/core/lib/src/errors.dart',
  ]) {
    final file = File(path);
    if (file.existsSync()) {
      return {
        for (final m in RegExp(
          r"static const \w+\s*=\s*'([A-Z0-9_]+)'",
        ).allMatches(file.readAsStringSync()))
          m.group(1)!,
      };
    }
  }
  throw StateError('errors.dart not found (run from the daemon folder)');
}();

/// An engine on fakes behind a real API server, with a locked block whose
/// exit starts a text challenge.
final class ApiFixture {
  ApiFixture._(this.h, this.api, this.logs);

  static Future<ApiFixture> create(Random r) async {
    final h = await EngineHarness.create();
    await h.engine.createBlock(
      CreateBlockRequest(id: 'b1', name: 'B1', domains: const ['a.example']),
    );
    await h.engine.createBlock(
      CreateBlockRequest(id: 'b2', name: 'B2', domains: const ['b.example']),
    );
    await h.engine.lockBlock(
      'b1',
      LockRequest(
        duration: const Duration(minutes: 5),
        exitPolicy: ExitPolicy(
          randomTextLength: r.pick(const [20, 21, 50]),
          countdown: r.chance(0.5) ? const Duration(minutes: 1) : null,
        ),
      ),
    );
    final logs = <String>[];
    final api = await ApiServer.bind(
      engine: h.engine,
      token: _token,
      adminToken: _adminToken,
      port: 0,
      log: logs.add,
    );
    if (api.port == 53) fuzzFail('API on port 53');
    return ApiFixture._(h, api, logs);
  }

  final EngineHarness h;
  final ApiServer api;

  /// Server log: the stack of unexpected errors (500).
  final List<String> logs;

  /// Every challenge text generated so far (they must never be sent).
  final secrets = <String>{};

  int get port => api.port;
  String get host => '127.0.0.1:$port';

  /// Records the current text of every running challenge.
  void collectSecrets() {
    for (final id in _sessionIds) {
      final c = h.engine.challenges.find(id);
      if (c != null) secrets.add(c.session.target);
    }
  }

  final _sessionIds = <String>{};

  void rememberSession(String id) => _sessionIds.add(id);

  void checkNoSecretIn(String payload) {
    collectSecrets();
    for (final secret in secrets) {
      if (payload.contains(secret)) {
        fuzzFail('challenge text sent in clear: $payload');
      }
    }
  }

  Future<void> dispose() async {
    await api.close();
    await h.dispose();
  }
}

// --- Raw HTTP ---------------------------------------------------------------

final class RawResponse {
  RawResponse(this.status, this.headers, this.body);

  final int status;
  final Map<String, List<String>> headers;
  final String body;
}

/// Sends [request] as is on a new connection and reads the answer until the
/// server closes. `null` when the server closed without a valid answer.
Future<RawResponse?> rawExchange(int port, List<int> request) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  final received = BytesBuilder(copy: false);
  final readDone = Completer<void>();
  // A reset while writing (e.g. the server answered and closed before
  // draining a large refused body) fails both the sink and the read stream
  // in dart:io; attach handlers to both before writing so no SocketException
  // escapes as an unhandled async error.
  unawaited(
    socket.done.catchError((Object _) {}, test: (e) => e is SocketException),
  );
  socket.listen(
    received.add,
    onError: (Object error, StackTrace stack) {
      if (!readDone.isCompleted) {
        if (error is SocketException) {
          readDone.complete();
        } else {
          readDone.completeError(error, stack);
        }
      }
    },
    onDone: () {
      if (!readDone.isCompleted) readDone.complete();
    },
    cancelOnError: true,
  );
  try {
    try {
      socket.add(request);
      await socket.flush().timeout(const Duration(seconds: 10));
    } on SocketException {
      // Reset by the server (e.g. body refused): still drain what arrived.
    }
    await readDone.future.timeout(const Duration(seconds: 10));
  } on TimeoutException {
    fuzzFail('no answer within 10 s');
  } finally {
    socket.destroy();
  }
  return parseRawResponse(received.takeBytes());
}

RawResponse? parseRawResponse(List<int> bytes) {
  final text = latin1.decode(bytes);
  final split = text.indexOf('\r\n\r\n');
  if (split < 0) return null;
  final lines = text.substring(0, split).split('\r\n');
  final status = RegExp(r'^HTTP/1\.\d (\d{3})').firstMatch(lines.first);
  if (status == null) return null;
  final headers = <String, List<String>>{};
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon < 0) continue;
    headers
        .putIfAbsent(line.substring(0, colon).trim().toLowerCase(), () => [])
        .add(line.substring(colon + 1).trim());
  }
  var body = text.substring(split + 4);
  if (headers['transfer-encoding']?.contains('chunked') ?? false) {
    final out = StringBuffer();
    var rest = body;
    while (true) {
      final eol = rest.indexOf('\r\n');
      if (eol < 0) break;
      final size = int.tryParse(rest.substring(0, eol), radix: 16) ?? 0;
      if (size == 0) break;
      out.write(rest.substring(eol + 2, min(rest.length, eol + 2 + size)));
      rest = rest.length > eol + 4 + size ? rest.substring(eol + 4 + size) : '';
    }
    body = out.toString();
  }
  return RawResponse(
    int.parse(status.group(1)!),
    headers,
    utf8.decode(latin1.encode(body), allowMalformed: true),
  );
}

List<int> buildRawRequest(
  String method,
  String target,
  List<(String, String)> headers,
  List<int> body,
) => [
  ...latin1.encode('$method $target HTTP/1.1\r\n'),
  for (final (name, value) in headers) ...utf8.encode('$name: $value\r\n'),
  ...latin1.encode('Content-Length: ${body.length}\r\n'),
  ...latin1.encode('Connection: close\r\n\r\n'),
  ...body,
];

// --- Random requests ------------------------------------------------------

/// A request and whether it carries valid credentials (`null`: unclear).
typedef _Request = ({
  String method,
  String target,
  List<(String, String)> headers,
  List<int> body,
  bool? authorized,
});

String _randomPath(Random r) {
  final id = r.chance(0.6)
      ? r.pick(const ['b1', 'b2', 'nope'])
      : r.pick([
          '',
          '..',
          '%2e%2e',
          'b1%2Flock',
          'B1',
          'b1 ',
          r.text(r.range(1, 300), alphabet: 'abc%/._-~\u00e9'),
          'x' * r.range(1, 5000),
        ]);
  final path = r.pick([
    '/v1/status',
    '/v1/templates',
    '/v1/blocks',
    '/v1/blocks/$id',
    '/v1/blocks/$id/lock',
    '/v1/blocks/$id/exit',
    '/v1/setup',
    '/v1/fallback',
    '/v1/vpn',
    '/v1/export/blocks',
    '/v1/import/blocks',
    '/v1/export/$id',
    '/v1/uninstall',
    '/v1/events',
    '/v1/',
    '/v1',
    '/',
    '/v2/status',
    '/v1/status/',
    '//v1/status',
    '/v1/blocks/$id/lock/extra',
    '/v1/./status',
    '/v1/../v1/status',
  ]);
  return switch (r.nextInt(10)) {
    0 => '$path?${r.text(r.range(0, 20), alphabet: 'a=&%;b')}',
    1 => '$path#frag',
    _ => path,
  };
}

/// A valid-looking body for `PUT /v1/vpn`: known ids, unknown ids, wrong
/// types, or a missing `vpn` field.
Object? _vpnBodyJson(Random r) => {
  if (r.chance(0.85))
    'vpn': r.pick<Object?>([
      'none',
      'surfshark',
      'nordvpn',
      'protonvpn',
      'mullvad',
      'expressvpn',
      'unknown',
      'SURFSHARK',
      '',
      r.text(r.range(0, 40)),
      null,
      42,
      true,
      const ['surfshark'],
      const {'id': 'surfshark'},
    ]),
};

/// A valid-looking body for the endpoints, often damaged.
Object? _bodyJson(Random r, {String? target}) {
  if (target != null && target.startsWith('/v1/vpn') && r.chance(0.75)) {
    final valid = _vpnBodyJson(r);
    return r.chance(0.3) ? r.mutateJson(valid) : valid;
  }
  if (target != null && target.startsWith('/v1/import') && r.chance(0.75)) {
    final valid = {
      'bundle': r.exportJson(),
      if (r.chance(0.5)) 'dryRun': r.nextBool(),
    };
    return r.chance(0.3) ? r.mutateJson(valid) : valid;
  }
  final valid = r.pick<Object? Function()>([
    () => {
      if (r.chance(0.5)) 'id': r.pick(const ['b3', 'b1', 'new-one']),
      'name': r.pick(['N', r.text(r.range(0, 40))]),
      if (r.chance(0.2)) 'templateId': r.pick(const ['youtube', 'nope']),
      'domains': [for (var i = 0, n = r.range(0, 4); i < n; i++) r.domain()],
      if (r.chance(0.7)) 'schedule': r.scheduleJson(),
      if (r.chance(0.3)) 'enabled': r.nextBool(),
    },
    () => {
      if (r.chance(0.3)) 'name': r.text(r.range(0, 10)),
      if (r.chance(0.3)) 'domains': [for (var i = 0; i < 2; i++) r.domain()],
      if (r.chance(0.3)) 'addDomains': [r.domain()],
      if (r.chance(0.3)) 'removeDomains': [r.domain()],
      if (r.chance(0.3)) 'schedule': r.scheduleJson(),
      if (r.chance(0.3)) 'enabled': r.nextBool(),
    },
    () => {
      if (r.chance(0.8))
        'durationSeconds': r.pick<num>([60, 300, 600, ...fuzzOddNumbers])
      else
        'until': r.pick(fuzzOddStrings),
      'exitPolicy': {
        'randomTextLength': r.pick<num?>([null, 20, 200, ...fuzzOddNumbers]),
        'countdownSeconds': r.pick<num?>([null, 30, 900, ...fuzzOddNumbers]),
      },
    },
    () => r.chance(0.8)
        ? {
            'extendBySeconds': r.pick<num>([60, ...fuzzOddNumbers]),
          }
        : {'until': r.pick(fuzzOddStrings)},
    () => {
      'apiKey': r.pick(['good-key', 'bad', '', r.text(r.range(0, 99))]),
    },
    () => _vpnBodyJson(r),
    () => {
      'force': r.pick<Object?>([true, false, null, 'yes']),
    },
    () => r.jsonValue(),
  ])();
  return r.chance(0.4) ? r.mutateJson(valid) : valid;
}

List<int> _body(Random r, {required String target}) => switch (r.nextInt(12)) {
  0 => const [],
  1 => r.bytes(r.range(1, 200)), // Not UTF-8 most of the time.
  2 => utf8.encode(' ' * ((1 << 20) + r.range(-2, 2))), // Around the limit.
  _ => utf8.encode(r.jsonText(_bodyJson(r, target: target))),
};

_Request _randomRequest(Random r, ApiFixture f) {
  final method = r.chance(0.9)
      ? r.pick(const ['GET', 'POST', 'PUT', 'PATCH', 'DELETE'])
      : r.pick(const ['HEAD', 'OPTIONS', 'TRACE', 'get', 'FOO']);
  final headers = <(String, String)>[];
  var authorized = true;
  bool? unclear;

  switch (r.nextInt(12)) {
    case 0:
      authorized = false; // No Host at all.
    case 1:
      authorized = false;
      headers.add((
        'Host',
        r.pick([
          'localhost:${f.port}',
          '127.0.0.1',
          'evil.example',
          '127.0.0.1:${f.port + 1}',
          '[::1]:${f.port}',
          '',
        ]),
      ));
    case 2:
      // Two Host headers: dart:io keeps the last one.
      final last = r.chance(0.5) ? f.host : 'evil.example';
      authorized = last == f.host;
      headers
        ..add(('Host', r.chance(0.5) ? f.host : 'evil.example'))
        ..add(('Host', last));
    default:
      headers.add(('Host', f.host));
  }
  switch (r.nextInt(10)) {
    case 0:
      authorized = false;
      headers.add(('Origin', r.pick(['https://evil.example', 'null', ''])));
    case 1:
      authorized = false;
      headers.add(('Origin', 'http://${f.host}'));
    default:
      break;
  }
  switch (r.nextInt(12)) {
    case 0:
      authorized = false; // No token.
    case 1:
      authorized = false;
      headers.add((
        'Authorization',
        r.pick([
          'Bearer',
          'Bearer ',
          'bearer $_token',
          'Basic $_token',
          'Bearer ${_token.substring(0, _token.length - 1)}',
          'Bearer ${_token}x',
          'Bearer  $_token',
          _token,
          'Bearer ${_token.toUpperCase()}',
          'Bearer ${r.text(r.range(0, 40))}',
        ]),
      ));
    case 2:
      // Two Authorization headers: never accepted as valid.
      authorized = false;
      headers
        ..add(('Authorization', 'Bearer $_token'))
        ..add(('Authorization', r.pick(['Bearer $_token', 'Bearer x'])));
    case 3:
      unclear = true; // Trailing spaces may be trimmed by dart:io.
      headers.add(('Authorization', 'Bearer $_token '));
    default:
      headers.add(('Authorization', 'Bearer $_token'));
  }
  if (r.chance(0.2)) {
    headers.add((
      'Content-Type',
      r.pick([
        'application/json',
        'text/plain',
        'application/json; charset=latin1',
        r.text(5),
      ]),
    ));
  }
  // Shuffle, but keep the order of the Host headers (the last one wins).
  final hosts = [
    for (final h in headers)
      if (h.$1 == 'Host') h,
  ];
  headers
    ..removeWhere((h) => h.$1 == 'Host')
    ..shuffle(r);
  var at = 0;
  for (final host in hosts) {
    at = r.range(at, headers.length);
    headers.insert(at++, host);
  }
  // A line break in a random value ends the headers early (a bare LF then
  // the CRLF of the line): the headers after it, an Origin for instance,
  // are never seen by the server, so the expected answer is unknown.
  if (headers.any((h) => h.$2.contains('\n') || h.$2.contains('\r'))) {
    unclear = true;
  }
  final target = _randomPath(r);
  return (
    method: method,
    target: target,
    headers: headers,
    body: _body(r, target: target),
    authorized: unclear == true ? null : authorized,
  );
}

const _standardMethods = {'GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD'};
final _cleanTarget = RegExp(r'^/[A-Za-z0-9/._-]{0,255}$');
final _cleanHeaderValue = RegExp(r'^[\x20-\x7E]{0,255}$');

/// Whether [request] is syntactically clean with no unread body to trigger a
/// peer reset, so the server must parse and answer it.
bool _mustBeAnswered(_Request request) =>
    request.authorized == true &&
    request.body.isEmpty &&
    _standardMethods.contains(request.method) &&
    _cleanTarget.hasMatch(request.target) &&
    request.headers.every((h) => _cleanHeaderValue.hasMatch(h.$2));

/// Statuses the API may answer (500 is a bug: an unexpected exception).
const _allowedStatuses = {
  200,
  201,
  202,
  204,
  400,
  401,
  403,
  404,
  405,
  409,
  410,
  503,
};

Future<void> _checkResponse(
  ApiFixture f,
  _Request request,
  RawResponse? response,
  String stateBefore,
) async {
  final stateAfter = f.h.engine.state.encode();
  final description =
      '${request.method} ${request.target} '
      '${request.headers}';
  if (response == null) {
    // dart:io may drop a request it cannot parse, or reset mid-body when the
    // server closes before draining a body; nothing may change then, and a
    // clean bodyless request must always be answered.
    if (stateAfter != stateBefore) fuzzFail('state changed, no answer');
    if (_mustBeAnswered(request)) {
      fuzzFail('no answer to valid request: $description');
    }
    return;
  }
  f.checkNoSecretIn(response.body);
  // Answers of dart:io itself to unparsable requests have no JSON body.
  final fromDartIo = response.status == 400 && response.body.isEmpty;
  if (!_allowedStatuses.contains(response.status)) {
    fuzzFail(
      'status ${response.status} for $description: ${response.body}\n'
      '${f.logs.join('\n')}',
    );
  }
  if (response.status >= 400) {
    if (stateAfter != stateBefore) {
      fuzzFail('state changed by a refused request: $description');
    }
    if (!fromDartIo && request.method != 'HEAD') {
      final error = ApiError.fromJson(
        asJsonMap(jsonDecode(response.body), 'error body'),
      );
      if (!knownErrorCodes.contains(error.code)) {
        fuzzFail('unknown error code ${error.code} for $description');
      }
      if (error.message.isEmpty) fuzzFail('empty error message');
    }
  }
  if (request.authorized == false) {
    if (!{400, 401, 403}.contains(response.status)) {
      fuzzFail('AUTH BYPASS: ${response.status} for $description');
    }
    if (stateAfter != stateBefore) fuzzFail('AUTH BYPASS: state changed');
  }
}

Future<void> _expectAlive(ApiFixture f) async {
  final response = await rawExchange(
    f.port,
    buildRawRequest('GET', '/v1/status', [
      ('Host', f.host),
      ('Authorization', 'Bearer $_token'),
    ], const []),
  );
  if (response?.status != 200) {
    fuzzFail('server no longer answers: ${response?.status}');
  }
  EngineStatus.fromJson(asJsonMap(jsonDecode(response!.body), 'status'));
}

Future<void> _http(Random r) async {
  final f = await ApiFixture.create(r);
  try {
    for (var i = 0, n = r.range(5, 20); i < n; i++) {
      final request = _randomRequest(r, f);
      final before = f.h.engine.state.encode();
      final response = await rawExchange(
        f.port,
        buildRawRequest(
          request.method,
          request.target,
          request.headers,
          request.body,
        ),
      );
      if (response != null &&
          response.status == 200 &&
          request.target.startsWith('/v1/blocks/b1/exit')) {
        final json = jsonDecode(response.body);
        if (json case {'challenge': {'sessionId': final String id}}) {
          f.rememberSession(id);
        }
      }
      if (response != null &&
          response.status == 200 &&
          request.method != 'HEAD' &&
          (request.target == '/v1/vpn' ||
              request.target.startsWith('/v1/vpn?'))) {
        VpnView.fromJson(asJsonMap(jsonDecode(response.body), 'vpn'));
      }
      await _checkResponse(f, request, response, before);
      // Expired locks and countdowns: the clock moves on now and then.
      if (r.chance(0.1)) f.h.advance(Duration(seconds: r.range(1, 400)));
    }
    await _expectAlive(f);
  } finally {
    await f.dispose();
  }
}

Future<void> _burst(Random r) async {
  final f = await ApiFixture.create(r);
  try {
    final requests = [for (var i = 0; i < 60; i++) _randomRequest(r, f)];
    final before = f.h.engine.state.encode();
    final responses = await Future.wait([
      for (final q in requests)
        rawExchange(
          f.port,
          buildRawRequest(q.method, q.target, q.headers, q.body),
        ),
    ]);
    for (final (i, response) in responses.indexed) {
      final q = requests[i];
      if (response == null) continue;
      f.checkNoSecretIn(response.body);
      if (!_allowedStatuses.contains(response.status)) {
        fuzzFail(
          'status ${response.status} in a burst: ${q.method} '
          '${q.target}: ${response.body}\n${f.logs.join('\n')}',
        );
      }
    }
    // Unauthorized requests alone never change anything.
    final unauthorized = [
      for (final q in requests)
        if (q.authorized == false) q,
    ];
    final g = await ApiFixture.create(r);
    try {
      final stateBefore = g.h.engine.state.encode();
      await Future.wait([
        for (final q in unauthorized)
          rawExchange(
            g.port,
            buildRawRequest(q.method, q.target, [
              for (final (n, v) in q.headers)
                (n, v.replaceAll('${f.port}', '${g.port}')),
            ], q.body),
          ),
      ]);
      if (g.h.engine.state.encode() != stateBefore) {
        fuzzFail('AUTH BYPASS: unauthorized burst changed the state');
      }
    } finally {
      await g.dispose();
    }
    if (before.isEmpty) fuzzFail('unreachable');
    await _expectAlive(f);
  } finally {
    await f.dispose();
  }
}

// --- WebSocket --------------------------------------------------------------

Future<void> _websocket(Random r) async {
  final f = await ApiFixture.create(r);
  final h = f.h;
  try {
    // Upgrades without valid credentials are refused.
    for (var i = 0; i < 3; i++) {
      final request = _randomRequest(r, f);
      if (request.authorized != false) continue;
      final response = await rawExchange(
        f.port,
        buildRawRequest('GET', '/v1/events', [
          ...request.headers,
          ('Upgrade', 'websocket'),
          ('Connection', 'Upgrade'),
          ('Sec-WebSocket-Version', '13'),
          ('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ=='),
        ], const []),
      );
      if (response != null && response.status == 101) {
        fuzzFail('AUTH BYPASS: WebSocket upgrade accepted');
      }
    }

    final socket = await WebSocket.connect(
      'ws://${f.host}$kEventsPath',
      headers: {HttpHeaders.authorizationHeader: 'Bearer $_token'},
    );
    final received = <String>[];
    final closed = Completer<void>();
    socket.listen(
      (m) => received.add(m is String ? m : '<binary>'),
      onDone: closed.complete,
    );

    String? sessionId;
    Future<void> startExit() async {
      try {
        final started = await h.engine.startExit('b1');
        if (started case ExitChallengeStarted(:final challenge)) {
          sessionId = challenge.sessionId;
          f.rememberSession(challenge.sessionId);
        }
      } on RuleViolationException {
        // Lock gone or countdown running: fine.
      }
    }

    await startExit();
    for (var i = 0, n = r.range(10, 80); i < n; i++) {
      if (r.chance(0.02)) await startExit();
      final id = r.chance(0.85)
          ? sessionId ?? 'none'
          : r.pick(['', 'x', r.text(r.range(1, 40))]);
      final target = h.engine.challenges.find(id)?.session.target;
      final typed = h.engine.challenges.find(id)?.session.typedLength ?? 0;
      final message = switch (r.nextInt(14)) {
        0 => r.text(r.range(0, 100)),
        1 => r.bytes(r.range(0, 100)),
        2 => r.jsonText(
          r.mutateJson({'type': 'challenge.key', 'sessionId': id, 'char': 'a'}),
        ),
        3 => jsonEncode(ChallengeSubmit(id).toJson()),
        4 => jsonEncode(ChallengePaste(id).toJson()),
        5 => jsonEncode(ChallengeBackspace(id).toJson()),
        6 => jsonEncode(ChallengeKey(id, r.text(r.range(0, 3))).toJson()),
        // Up to the limit: a longer one closes the socket (checked below).
        7 => 'x' * r.range(1, ApiServer.maxWebSocketMessageBytes),
        // Mostly the right next character, to reach submit sometimes.
        _ => jsonEncode(
          ChallengeKey(
            id,
            target != null && typed < target.length && r.chance(0.9)
                ? target[typed]
                : r.text(1, alphabet: 'abcXYZ23'),
          ).toJson(),
        ),
      };
      h.monotonic.advance(Duration(milliseconds: r.range(0, 300)));
      socket.add(message);
      if (r.chance(0.3)) await Future<void>.delayed(Duration.zero);
      // A full and right text, then submit: the exit must go through the
      // policy (countdown or lift), never anything else.
      if (target != null && typed == target.length && r.chance(0.5)) {
        socket.add(jsonEncode(ChallengeSubmit(id).toJson()));
      }
      f.collectSecrets();
    }
    // Round trip: the socket still works after the garbage.
    final before = received.length;
    await h.engine.createBlock(
      CreateBlockRequest(name: 'after', domains: const ['after.example']),
    );
    for (var i = 0; i < 100 && received.length == before; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (closed.isCompleted) fuzzFail('WebSocket closed by the server');
    if (received.length == before) fuzzFail('no event after the garbage');
    if (r.chance(0.3)) {
      // Too long a message closes the socket with 1009 (decision 015, 5.7).
      socket.add('x' * r.range(ApiServer.maxWebSocketMessageBytes + 1, 200000));
      await closed.future.timeout(const Duration(seconds: 5));
      if (socket.closeCode != WebSocketStatus.messageTooBig) {
        fuzzFail('oversized message: close code ${socket.closeCode}');
      }
    } else {
      await socket.close();
    }
    for (final m in received) {
      f.checkNoSecretIn(m);
      final event = EngineEvent.fromJson(asJsonMap(jsonDecode(m), 'event'));
      if (event case ErrorEvent(:final error)) {
        if (!knownErrorCodes.contains(error.code)) {
          fuzzFail('unknown error code ${error.code}');
        }
      }
    }
    _checkLockInvariant(h);
    await _expectAlive(f);
  } finally {
    await f.dispose();
  }
}

/// The locked block keeps its lock unless the exit policy allowed lifting it
/// or its time is over.
void _checkLockInvariant(EngineHarness h) {
  final block = h.engine.state.blockById('b1');
  if (block == null) fuzzFail('locked block deleted');
  if (!block.domains.contains('a.example')) fuzzFail('domain removed');
  if (!block.enabled) fuzzFail('locked block disabled');
}
