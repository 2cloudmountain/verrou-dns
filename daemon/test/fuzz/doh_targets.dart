/// Robustness targets of the DoH client (PLAN §10.3): HTTP and DNS answers of
/// a misbehaving server, outages, TLS, failover and trusted time. Servers on
/// 127.0.0.1 random high ports or in memory; no request leaves the machine.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import '../support/dns_fixtures.dart' show FakeMonotonicClock, FakeUpstream;
import 'dns_gen.dart';
import 'doh_gen.dart';
import 'fuzz_harness.dart';

final dohTargets = <FuzzTarget>[
  const FuzzTarget(
    'doh-date',
    'only a real IMF-fixdate gives a time, and the trusted clock keeps it',
    _date,
    testIterations: 3000,
  ),
  const FuzzTarget(
    'doh-response',
    'malformed answers give an UpstreamException, then the client recovers',
    _response,
    testIterations: 60,
  ),
  const FuzzTarget(
    'doh-concurrent',
    'bursts, resets and close: every query ends, none disturbs another',
    _concurrent,
    testIterations: 15,
  ),
  const FuzzTarget(
    'doh-tls',
    'broken handshakes and cut TLS connections are given up and closed',
    _tls,
    testIterations: 8,
  ),
  const FuzzTarget(
    'doh-failover',
    'the failover follows its model whatever each server does',
    _failover,
    testIterations: 400,
  ),
  const FuzzTarget(
    'doh-outages',
    'resolver, failover and two servers going up and down',
    _outages,
    testIterations: 12,
  ),
  const FuzzTarget(
    'http-transport',
    'the HTTP transport of the downloads: TransportException, no leak',
    _transport,
    testIterations: 50,
  ),
];

/// Longest wait of the cases where nothing freezes: never reached, unless the
/// client hangs.
const _patient = Duration(seconds: 10);

/// Longest wait of the cases where the server may freeze.
const _hasty = Duration(milliseconds: 250);

/// Added to every time limit, for a loaded test machine.
const _margin = Duration(seconds: 5);

// --- Leaks and uncaught errors ---------------------------------------------

/// Runs the code under test and notices what it leaves behind.
final class _Watch {
  final _uncaught = <String>[];
  final _timers = <_CountedTimer>{};

  /// Where the client runs: its timers are counted, those of the servers and
  /// of the target are not.
  late final Zone _client = Zone.current.fork(
    specification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        late final _CountedTimer counted;
        counted = _CountedTimer(
          this,
          parent.createTimer(zone, duration, () {
            _timers.remove(counted);
            callback();
          }),
        );
        _timers.add(counted);
        return counted;
      },
    ),
  );

  T client<T>(T Function() body) => _client.run(body);

  /// Timers go away once the client is closed.
  Future<void> expectNoTimer() =>
      _eventually(() => _timers.isEmpty, () => '${_timers.length} timer(s)');
}

final class _CountedTimer implements Timer {
  _CountedTimer(this._watch, this._timer);

  final _Watch _watch;
  final Timer _timer;

  @override
  void cancel() {
    _watch._timers.remove(this);
    _timer.cancel();
  }

  @override
  bool get isActive => _timer.isActive;

  @override
  int get tick => _timer.tick;
}

/// Runs [body] and fails if an error reached the zone, even in a callback:
/// in the engine, it would end the process.
Future<void> _guarded(Future<void> Function(_Watch watch) body) async {
  final done = Completer<void>();
  late final _Watch watch;
  unawaited(
    runZonedGuarded(() async {
      watch = _Watch();
      try {
        await body(watch);
        done.complete();
      } on Object catch (e, stack) {
        done.completeError(e, stack);
      }
    }, (error, stack) => watch._uncaught.add('$error\n$stack')),
  );
  await done.future;
  // Let the last callbacks run.
  await Future<void>.delayed(Duration.zero);
  if (watch._uncaught.isNotEmpty) {
    fuzzFail(
      'uncaught error, fatal for the engine: ${watch._uncaught.join('\n')}',
    );
  }
}

Future<void> _eventually(bool Function() ok, String Function() what) async {
  final watch = Stopwatch()..start();
  while (!ok()) {
    if (watch.elapsed > _margin) fuzzFail('left behind: ${what()}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

// --- Trusted time ----------------------------------------------------------

final class _FakeSystemClock implements SystemClock {
  DateTime time = DateTime.utc(2026, 12);

  @override
  DateTime now() => time;
}

Future<void> _date(Random r) async {
  final monotonic = FakeMonotonicClock();
  final system = _FakeSystemClock();
  final clock = TrustedClock(system: system, monotonic: monotonic);
  DateTime? expected;
  for (var i = 0, n = r.range(1, 8); i < n; i++) {
    final good = r.chance(0.5);
    final date = r.chance(0.2)
        ? DateTime.utc(r.pick(const [1, 1900, 1970, 2038, 2100, 9999]), 12, 31)
        : randomDate(r);
    final text = good ? imfFixdate(date) : brokenDate(r);
    final parsed = parseHttpDate(text);
    if (parsed != (good ? date : null)) fuzzFail('"$text" read as $parsed');
    if (parsed != null) {
      clock.recordServerTime(parsed);
      expected = parsed;
    }
    // Damaged text: any result, but no exception, and only a time that is
    // really written there.
    final damaged = String.fromCharCodes(
      mutate(r, Uint8List.fromList(latin1.encode(imfFixdate(date)))),
    );
    final other = parseHttpDate(damaged);
    if (other != null &&
        imfFixdate(other).substring(4) != damaged.trim().substring(4)) {
      fuzzFail('"$damaged" read as $other');
    }
    final elapsed = Duration(seconds: r.range(0, 100000));
    monotonic.advance(elapsed);
    expected = expected?.add(elapsed);
    // The user may set the system clock to anything.
    system.time = randomDate(r);
    if (clock.trustedNow != expected) {
      fuzzFail('trusted time ${clock.trustedNow}, expected $expected');
    }
    clock.mayBeLate;
    if (expected != null && clock.bestEffortNow != expected) {
      fuzzFail('best effort time ${clock.bestEffortNow}');
    }
  }
}

// --- One client, one server ------------------------------------------------

DohUpstream _dohTo(
  WireServer server, {
  required Duration timeout,
  void Function(DateTime time)? onServerTime,
  SecurityContext? securityContext,
  List<String> addresses = const ['127.0.0.1'],
}) => DohUpstream(
  DohEndpoint(
    label: 'Fuzz',
    url: Uri.parse(
      '${securityContext == null ? 'http' : 'https'}://dns.test.invalid'
      ':${server.port}/dns-query',
    ),
    bootstrapIps: addresses,
  ),
  timeout: timeout,
  timeoutPerAddress: timeout,
  onServerTime: onServerTime,
  securityContext: securityContext,
);

/// Sends [query]: the answer, or `null` after an [UpstreamException]. Fails on
/// any other error, on a hang, and on an answer to something else.
Future<Uint8List?> _ask(
  _Watch watch,
  DnsUpstream upstream,
  Uint8List query,
  Duration limit,
) async {
  final Uint8List answer;
  try {
    answer = await watch
        .client(() => upstream.exchange(query))
        .timeout(limit + _margin);
  } on UpstreamException {
    return null;
  } on TimeoutException {
    fuzzFail('hang: no result $_margin after the timeout');
  }
  final asked = DnsQuery.parse(query).question;
  try {
    final question = DnsResponseInfo.parse(answer).question;
    if (question != asked) fuzzFail('asked $asked, got $question');
  } on DnsFormatException catch (e) {
    fuzzFail('malformed answer returned: $e');
  }
  return answer;
}

void _expectSame(Uint8List? actual, WireReply reply, WireServer server) {
  final expected = reply.body!;
  if (actual == null) fuzzFail('a correct answer was refused: ${server.sent}');
  if (actual.length != expected.length ||
      Iterable<int>.generate(actual.length)
          .any((i) => actual[i] != expected[i])) {
    fuzzFail('answer changed on the way');
  }
}

/// A query nobody else asks in the case: an answer meant for another one
/// shows.
Uint8List _uniqueQuery(Random r, int i) => validQuery(r, name: 'q$i.fuzz.test');

/// A server, a client, and what both must respect in the end.
Future<void> _withClient(
  Random r,
  Future<void> Function(
    _Watch watch,
    WireServer server,
    WireGen gen,
    DohUpstream upstream,
    Duration timeout, {
    required bool freezes,
  })
  body,
) => _guarded((watch) async {
  final trap = await WireServer.start();
  final server = await WireServer.start();
  try {
    final freezes = r.chance(0.2);
    final timeout = freezes ? _hasty : _patient;
    final gen = WireGen(r, trapUrl: 'http://127.0.0.1:${trap.port}/dns-query');
    final monotonic = FakeMonotonicClock();
    final clock = TrustedClock(
      system: _FakeSystemClock(),
      monotonic: monotonic,
    );
    final upstream = watch.client(
      () => _dohTo(
        server,
        timeout: timeout,
        onServerTime: (time) {
          if (!gen.dates.contains(time)) fuzzFail('time $time never sent');
          clock.recordServerTime(time);
          if (clock.trustedNow != time) fuzzFail('trusted clock wrong');
        },
      ),
    );
    try {
      await body(watch, server, gen, upstream, timeout, freezes: freezes);
      // The engine keeps its client for months: a connection given up must be
      // closed without waiting for close().
      await _eventually(
        () => server.stuck == 0,
        () => '${server.stuck} frozen connection(s) after ${server.sent}',
      );
    } finally {
      watch.client(upstream.close);
    }
    if (await _ask(watch, upstream, _uniqueQuery(r, 999), timeout) != null) {
      fuzzFail('a closed client answers');
    }
    await _eventually(
      () => server.open == 0,
      () => '${server.open} connection(s) after ${server.sent}',
    );
    await watch.expectNoTimer();
    if (trap.accepted > 0 || server.unexpected.isNotEmpty) {
      fuzzFail('redirect followed: ${server.sent}');
    }
  } finally {
    await server.close();
    await trap.close();
  }
});

/// The replies to one query: sometimes a second one for the retry.
List<WireReply> _planFor(
  Random r,
  WireGen gen,
  Uint8List query, {
  required bool freezes,
  double good = 0.4,
}) => r.chance(good)
    ? [gen.clean(query)]
    : [
        for (var i = 0, n = r.range(1, 2); i < n; i++)
          gen.bad(query, freezes: freezes),
      ];

Future<void> _response(Random r) => _withClient(r, (
  watch,
  server,
  gen,
  upstream,
  timeout, {
  required freezes,
}) async {
  server.fallback = gen.clean;
  var poisoned = false;
  for (var i = 0, n = r.range(2, 8); i < n; i++) {
    final query = _uniqueQuery(r, i);
    final plan = _planFor(r, gen, query, freezes: freezes);
    server.plan('q$i.fuzz.test', plan);
    final answer = await _ask(watch, upstream, query, timeout);
    // A short timeout can expire on a loaded machine: then no conclusion.
    if (plan.first.clean && !poisoned && !freezes) {
      _expectSame(answer, plan.first, server);
    }
    poisoned = plan.any((reply) => reply.effect == WireEffect.poison);
  }
  await _expectRecovery(r, watch, server, gen, upstream, timeout);
});

/// Whatever happened before, correct answers get through again.
Future<void> _expectRecovery(
  Random r,
  _Watch watch,
  WireServer server,
  WireGen gen,
  DnsUpstream upstream,
  Duration timeout,
) async {
  var failures = 0;
  for (var i = 0; i < 3; i++) {
    final query = _uniqueQuery(r, 100 + i);
    final reply = gen.clean(query);
    // Attempts cut by a short timeout leave replies behind: plan enough.
    server.plan('q${100 + i}.fuzz.test', [reply, reply]);
    final answer = await _ask(watch, upstream, query, timeout);
    if (answer == null) {
      failures++;
    } else {
      _expectSame(answer, reply, server);
    }
  }
  final tolerated = timeout == _hasty ? 2 : 1;
  if (failures > tolerated) {
    fuzzFail('no recovery ($failures of 3 failed) after ${server.sent}');
  }
}

Future<void> _concurrent(Random r) => _withClient(r, (
  watch,
  server,
  gen,
  upstream,
  timeout, {
  required freezes,
}) async {
  server.fallback = gen.clean;
  var next = 0;
  for (var round = 0, rounds = r.range(1, 3); round < rounds; round++) {
    // More than the connections allowed at once (32), sometimes.
    final count = r.range(2, r.chance(0.3) ? 60 : 20);
    final queries = [for (var i = 0; i < count; i++) _uniqueQuery(r, next + i)];
    final plans = [
      for (final query in queries)
        _planFor(r, gen, query, freezes: freezes, good: 0.7),
    ];
    for (var i = 0; i < count; i++) {
      server.plan('q${next + i}.fuzz.test', plans[i]);
    }
    next += count;
    final poisoned = plans.any(
      (plan) => plan.any((reply) => reply.effect == WireEffect.poison),
    );
    final resetAt = r.chance(0.4) ? r.nextInt(count) : -1;
    final calls = <Future<Uint8List?>>[];
    for (var i = 0; i < count; i++) {
      calls.add(_ask(watch, upstream, queries[i], timeout));
      if (i == resetAt) {
        await Future<void>.delayed(Duration.zero);
        watch.client(upstream.resetConnections);
      }
    }
    final answers = await Future.wait(calls);
    // One failure must not take the others with it.
    if (!poisoned && !freezes) {
      for (var i = 0; i < count; i++) {
        if (plans[i].first.clean) {
          _expectSame(answers[i], plans[i].first, server);
        }
      }
    }
  }
  await _expectRecovery(r, watch, server, gen, upstream, timeout);
  if (r.chance(0.3)) {
    // Closed under calls in flight: they all end.
    final calls = [
      for (var i = 0; i < 5; i++)
        _ask(watch, upstream, _uniqueQuery(r, 200 + i), timeout),
    ];
    await Future<void>.delayed(Duration(milliseconds: r.range(0, 3)));
    watch.client(upstream.close);
    await Future.wait(calls);
  }
});

// --- TLS -------------------------------------------------------------------

/// The test certificate, for `dns.test.invalid` (see `fixtures/tls`).
String _fixture(String name) => 'test/fixtures/tls/$name';

final _serverTls = SecurityContext()
  ..useCertificateChain(_fixture('cert.pem'))
  ..usePrivateKey(_fixture('key.pem'));
final _clientTls = SecurityContext()
  ..setTrustedCertificates(_fixture('cert.pem'));

Future<void> _tls(Random r) => _guarded((watch) async {
  final server = await WireServer.start(secure: _serverTls);
  final gen = WireGen(r, trapUrl: 'http://127.0.0.1:1/');
  server.fallback = gen.clean;
  final upstream = watch.client(
    () => _dohTo(
      server,
      timeout: const Duration(milliseconds: 600),
      securityContext: _clientTls,
      // Nothing listens on [::1]: refused, then the next address.
      addresses: r.chance(0.3) ? ['::1', '127.0.0.1'] : ['127.0.0.1'],
    ),
  );
  try {
    for (var i = 0, n = r.range(1, 4); i < n; i++) {
      for (var j = 0, m = r.range(0, 2); j < m; j++) {
        server.handshakes.add(switch (r.nextInt(4)) {
          0 => WireReply('silent', const [], end: WireEnd.freeze),
          1 => WireReply('closed', const [], end: WireEnd.destroy),
          2 => WireReply('noise', [
            r.bytes(r.range(1, 300)),
          ], end: r.pick(const [WireEnd.freeze, WireEnd.destroy])),
          // A TLS record header, then nothing.
          _ => WireReply('half a record', const [
            [22, 3, 3, 0x20, 0],
          ], end: WireEnd.freeze),
        });
      }
      if (r.chance(0.3)) watch.client(upstream.resetConnections);
      final query = _uniqueQuery(r, i);
      server.plan(
        'q$i.fuzz.test',
        _planFor(r, gen, query, freezes: r.chance(0.3)),
      );
      await _ask(watch, upstream, query, upstream.timeout);
    }
    await _eventually(
      () => server.stuck == 0,
      () => '${server.stuck} frozen TLS connection(s) after ${server.sent}',
    );
    server.handshakes.clear();
    var recovered = false;
    for (var i = 0; i < 5 && !recovered; i++) {
      final query = _uniqueQuery(r, 100 + i);
      recovered = await _ask(watch, upstream, query, upstream.timeout) != null;
    }
    if (!recovered) fuzzFail('no recovery after ${server.sent}');
  } finally {
    watch.client(upstream.close);
  }
  try {
    await _eventually(
      () => server.open == 0,
      () => '${server.open} TLS connection(s) after ${server.sent}',
    );
    await watch.expectNoTimer();
  } finally {
    await server.close();
  }
});

// --- Failover (model) ------------------------------------------------------

enum _ServerMode { up, down, slow, servFail }

Future<void> _failover(Random r) => _guarded((watch) async {
  final clock = FakeMonotonicClock();
  final modes = List.generate(r.range(1, 3), (_) => r.pick(_ServerMode.values));
  final gates = <Completer<void>>[];
  final servers = [
    for (var i = 0; i < modes.length; i++)
      FakeUpstream((query) async {
        final mode = modes[i];
        if (mode == _ServerMode.slow) {
          final gate = Completer<void>();
          gates.add(gate);
          await gate.future;
        }
        if (mode == _ServerMode.down) throw UpstreamException('down');
        return validResponse(
          r,
          query,
          rcode: mode == _ServerMode.servFail ? DnsRcode.servFail : 0,
        );
      }, label: 'S$i'),
  ];
  final logs = <String>[];
  final failover = FailoverUpstream(servers, clock: clock, log: logs.add);
  void openGates() {
    for (final gate in gates) {
      gate.complete();
    }
    gates.clear();
  }

  int calls() => servers.fold(0, (sum, s) => sum + s.received.length);

  for (var i = 0, n = r.range(1, 25); i < n; i++) {
    if (r.chance(0.4)) {
      modes[r.nextInt(modes.length)] = r.pick(_ServerMode.values);
    }
    if (r.chance(0.4)) clock.advance(Duration(seconds: r.range(0, 40)));
    if (r.chance(0.1)) failover.resetConnections();
    final before = calls();
    final burst = r.range(1, 4);
    final asked = [
      for (var j = 0; j < burst; j++)
        _ask(watch, failover, _uniqueQuery(r, i), Duration.zero),
    ];
    await Future<void>.delayed(Duration.zero);
    openGates();
    await Future<void>.delayed(Duration.zero);
    openGates();
    final answers = await Future.wait(asked);
    // Slow servers of a probe still running.
    openGates();
    await Future<void>.delayed(Duration.zero);
    openGates();
    final anyUp = modes.any((mode) => mode != _ServerMode.down);
    if (answers.any((answer) => (answer != null) != anyUp)) {
      fuzzFail('answers $answers with servers $modes');
    }
    // Each query asks a server once at most, plus one probe.
    if (calls() - before > (burst + 1) * servers.length) {
      fuzzFail('${calls() - before} calls for $burst queries');
    }
    final current = servers.indexWhere((s) => s.label == failover.label);
    if (anyUp && modes[current] == _ServerMode.down) {
      fuzzFail('stays on ${failover.label} with $modes');
    }
  }
  // Every server is back: the preferred one is used again in the end.
  modes.fillRange(0, modes.length, _ServerMode.up);
  for (var i = 0; i < 2; i++) {
    clock.advance(failover.retryInterval);
    if (await _ask(watch, failover, _uniqueQuery(r, 90), Duration.zero) ==
        null) {
      fuzzFail('no answer with every server up');
    }
    await Future<void>.delayed(Duration.zero);
  }
  if (failover.label != 'S0') fuzzFail('never back on the preferred server');
  failover.close();
  final before = calls();
  if (await _ask(watch, failover, _uniqueQuery(r, 91), Duration.zero) != null ||
      calls() != before) {
    fuzzFail('used after close');
  }
  if (servers.any((s) => !s.closed)) fuzzFail('a server was not closed');
});

// --- Resolver, failover and two real clients -------------------------------

Future<void> _outages(Random r) => _guarded((watch) async {
  final servers = [await WireServer.start(), await WireServer.start()];
  final gen = WireGen(r, trapUrl: 'http://127.0.0.1:1/');
  final clock = FakeMonotonicClock();
  final resolver = watch.client(
    () => DnsResolver(
      upstream: FailoverUpstream([
        for (final server in servers) _dohTo(server, timeout: _patient),
      ], clock: clock),
      cache: DnsCache(clock: clock, maxEntries: r.range(1, 20)),
      localFilter: DomainSetFilter(['blocked.test']),
    ),
  );
  // Always NOERROR: a SERVFAIL then means that no answer got through.
  for (final server in servers) {
    server.fallback = (query) => gen.clean(query, rcode: DnsRcode.noError);
  }
  bool succeeded(DnsResponseInfo info) => info.rcode == DnsRcode.noError;
  try {
    var next = 0;
    var poisoned = false;
    for (var phase = 0, phases = r.range(2, 6); phase < phases; phase++) {
      for (final server in servers) {
        server.down = r.chance(0.4);
      }
      if (r.chance(0.3)) clock.advance(Duration(seconds: r.range(1, 60)));
      if (r.chance(0.2)) {
        watch.client(
          (resolver.upstream as ReconnectingUpstream).resetConnections,
        );
      }
      final count = r.range(1, 12);
      final plannedBad = <int>{};
      final queries = [
        for (var i = 0; i < count; i++) _uniqueQuery(r, next + i),
      ];
      for (var i = 0; i < count; i++) {
        if (!r.chance(0.25)) continue;
        plannedBad.add(i);
        for (final server in servers) {
          final reply = gen.bad(queries[i], freezes: false);
          server.plan('q${next + i}.fuzz.test', [reply]);
          if (reply.effect == WireEffect.poison) poisoned = true;
        }
      }
      final oneIsUp = servers.any((server) => !server.down);
      next += count;
      final answers = await Future.wait([
        for (final query in queries)
          watch
              .client(() => resolver.resolve(query, DnsTransport.tcp))
              .timeout(_patient * 2 + _margin, onTimeout: () => null),
      ]);
      for (var i = 0; i < count; i++) {
        final answer = answers[i];
        if (answer == null) fuzzFail('query without an answer');
        final asked = DnsQuery.parse(queries[i]);
        if (answer[0] != queries[i][0] || answer[1] != queries[i][1]) {
          fuzzFail('answer with another id');
        }
        final info = DnsResponseInfo.parse(answer);
        if (info.question != asked.question) fuzzFail('answer to another');
        // One server is enough, and the failures of the other queries must
        // not spread.
        if (oneIsUp &&
            !poisoned &&
            !plannedBad.contains(i) &&
            !succeeded(info)) {
          fuzzFail('rcode ${info.rcode} with a server up');
        }
        // With both down (new connections only: the pool may still work),
        // no invented record: every record comes from a server.
        if (info.answerCount > 0 &&
            servers.every((server) => server.sent.isEmpty)) {
          fuzzFail('records from nowhere');
        }
      }
      final blocked = await resolver.resolve(
        buildQuery('x.blocked.test', DnsType.a),
        DnsTransport.udp,
      );
      if (blocked![3] & 0xF != DnsRcode.nxDomain) fuzzFail('filter lost');
    }
    // Back to normal: at once or after one upset connection.
    for (final server in servers) {
      server.down = false;
    }
    var failures = 0;
    for (var i = 0; i < 4; i++) {
      final query = buildQuery('back$i.fuzz.test', DnsType.a);
      final answer = await watch.client(
        () => resolver.resolve(query, DnsTransport.tcp),
      );
      final info = DnsResponseInfo.parse(answer!);
      if (info.question.name != 'back$i.fuzz.test') {
        fuzzFail('answer to another question');
      }
      if (!succeeded(info)) failures++;
    }
    if (failures > 1) fuzzFail('$failures of 4 queries failed once back');
  } finally {
    watch.client(resolver.upstream.close);
  }
  try {
    for (final server in servers) {
      await _eventually(
        () => server.open == 0,
        () => '${server.open} connection(s) after ${server.sent}',
      );
      if (server.unexpected.isNotEmpty) fuzzFail('redirect followed');
    }
    await watch.expectNoTimer();
  } finally {
    for (final server in servers) {
      await server.close();
    }
  }
});

// --- HTTP transport of the downloads ---------------------------------------

Future<void> _transport(Random r) => _guarded((watch) async {
  final server = await WireServer.start(keyOf: (path, _) => path);
  final trap = await WireServer.start();
  final freezes = r.chance(0.3);
  final timeout = freezes ? _hasty : _patient;
  final gen = WireGen(r, trapUrl: 'http://127.0.0.1:${trap.port}/');
  final limit = r.pick(const [null, 200, 70000]);
  final transport = watch.client(
    () => IoHttpTransport(
      timeout: timeout,
      maxBodyBytes: limit,
      connectionFactory: BootstrapConnector(addresses: ['127.0.0.1']).call,
    ),
  );
  Future<HttpReply?> send(String path) async {
    try {
      return await watch
          .client(
            () => transport.send(
              HttpCall(
                method: 'GET',
                url: Uri.parse('http://list.test.invalid:${server.port}$path'),
              ),
            ),
          )
          .timeout(timeout + _margin);
    } on TransportException {
      return null;
    } on TimeoutException {
      fuzzFail('hang: no result $_margin after the timeout');
    }
  }

  try {
    final query = _uniqueQuery(r, 0);
    for (var i = 0, n = r.range(1, 6); i < n; i++) {
      server.plan('/$i', [gen.bad(query, freezes: freezes)]);
      final reply = await send('/$i');
      if (reply != null &&
          limit != null &&
          utf8.encode(reply.body).length > limit) {
        fuzzFail('body of ${reply.body.length} characters, limit $limit');
      }
    }
    // Without close(): the owner may keep the transport.
    await _eventually(
      () => server.stuck == 0,
      () => '${server.stuck} frozen connection(s) after ${server.sent}',
    );
  } finally {
    watch.client(transport.close);
  }
  if (await send('/closed') != null) fuzzFail('a closed transport answers');
  try {
    await _eventually(
      () => server.open == 0,
      () => '${server.open} connection(s) after ${server.sent}',
    );
    await watch.expectNoTimer();
    if (trap.accepted > 0) fuzzFail('redirect followed');
  } finally {
    await server.close();
    await trap.close();
  }
});
