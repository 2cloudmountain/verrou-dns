/// A misbehaving HTTP/1.1 server for the robustness tests of the DoH client:
/// random answers (valid, malformed, cut, frozen, oversized...) drawn before
/// any input or output, so a case replays the same way from its seed.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'dns_gen.dart';
import 'fuzz_harness.dart';

/// What the server does once the bytes of an answer are sent.
enum WireEnd {
  /// Keeps the connection for the next request.
  keep,

  /// Closes the connection.
  destroy,

  /// Says nothing more, but keeps the connection open.
  freeze,
}

/// How much of the queries that follow an answer it may legitimately upset.
enum WireEffect {
  /// A correct answer: the query must succeed with exactly this body.
  clean,

  /// Wrong, but over once read: the next query must not notice.
  contained,

  /// Leaves bytes that look like the answer to the next query of the same
  /// connection: that one may fail, but never get a wrong answer.
  poison,
}

/// One answer of the server, decided beforehand.
final class WireReply {
  WireReply(
    this.description,
    this.chunks, {
    this.end = WireEnd.keep,
    this.effect = WireEffect.contained,
    this.body,
  });

  final String description;
  final List<List<int>> chunks;
  final WireEnd end;
  final WireEffect effect;

  /// The DNS message of a clean answer.
  final Uint8List? body;

  bool get clean => effect == WireEffect.clean;

  @override
  String toString() => '$description (${end.name}, ${effect.name})';
}

const _mediaType = 'application/dns-message';

const _statusLines = [
  'HTTP/9.9 200 OK',
  'HTTP/1.1 99999 OK',
  'HTTP/1.1 abc OK',
  'HTTP/1.1',
  'ICY 200 OK',
  'HTTP/1.0 200 OK',
];

const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _monthNames = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// [date] as an IMF-fixdate, written independently of the parser under test.
String imfFixdate(DateTime date) {
  String two(int v) => '$v'.padLeft(2, '0');
  return '${_days[date.weekday - 1]}, ${two(date.day)} '
      '${_monthNames[date.month - 1]} ${'${date.year}'.padLeft(4, '0')} '
      '${two(date.hour)}:${two(date.minute)}:${two(date.second)} GMT';
}

/// A plausible date, to the second.
DateTime randomDate(Random r) =>
    DateTime.utc(2020)
        .add(Duration(days: r.nextInt(20000), seconds: r.nextInt(86400)));

/// A `Date` value no client may take for a time.
String brokenDate(Random r) {
  final good = imfFixdate(randomDate(r));
  return switch (r.nextInt(12)) {
    0 => '',
    1 => good.replaceFirst('GMT', r.pick(const ['UTC', '+0000', 'gmt', ''])),
    2 => good.replaceFirst(RegExp(r'\d\d:'), '24:'),
    3 => good.replaceFirst(RegExp(r':\d\d GMT'), ':60 GMT'),
    4 => good.replaceFirst(RegExp(r', \d\d '), ', 32 '),
    5 => 'Tue, 30 Feb 2027 10:00:00 GMT',
    6 => 'Tuesday, 01-Dec-26 12:00:00 GMT', // RFC 850.
    7 => 'Tue Dec  1 12:00:00 2026', // asctime.
    8 => '${randomDate(r).millisecondsSinceEpoch}',
    9 => good.replaceFirst(RegExp(r'\d{4}'), '99999'),
    10 => good.replaceFirst(RegExp(r'\d{4}'), '-001'),
    _ => r.text(r.range(1, 40), alphabet: 'MonTue, 0123456789:GMT-+'),
  };
}

/// Splits [bytes] at a few random places.
List<List<int>> splitRandomly(Random r, List<int> bytes) {
  if (bytes.length < 2 || r.chance(0.5)) return [bytes];
  final cuts = {
    for (var i = 0, n = r.range(1, 4); i < n; i++) r.range(1, bytes.length - 1),
  }.toList()..sort();
  final starts = [0, ...cuts];
  final ends = [...cuts, bytes.length];
  return [
    for (var i = 0; i < starts.length; i++) bytes.sublist(starts[i], ends[i]),
  ];
}

List<int> _head(int status, List<(String, String)> headers) => latin1.encode(
  'HTTP/1.1 $status ${status == 200 ? 'OK' : 'Fuzz'}\r\n'
  '${headers.map((h) => '${h.$1}: ${h.$2}\r\n').join()}\r\n',
);

List<int> _chunked(Random r, List<int> body) => [
  for (final part in splitRandomly(r, body))
    if (part.isNotEmpty) ...[
      ...ascii.encode('${part.length.toRadixString(16)}\r\n'),
      ...part,
      13,
      10,
    ],
  ...ascii.encode('0\r\n\r\n'),
];

List<int> _reply(int status, List<int> body, [List<(String, String)>? more]) =>
    [
      ..._head(status, [
        ('content-type', _mediaType),
        ('content-length', '${body.length}'),
        ...?more,
      ]),
      ...body,
    ];

/// Makes the answers of one case. [trapUrl] is a server nobody may contact.
final class WireGen {
  WireGen(this.r, {required this.trapUrl});

  final Random r;
  final String trapUrl;

  /// Every valid `Date` written in an answer: the only times a client may
  /// report.
  final dates = <DateTime>{};

  String _goodDate() {
    final date = randomDate(r);
    dates.add(date);
    return imfFixdate(date);
  }

  /// A correct answer to [query], with the variety a real server may show.
  /// [rcode]: random when `null`.
  WireReply clean(Uint8List query, {int? rcode}) {
    final body = validResponse(r, query, rcode: rcode);
    final date = switch (r.nextInt(4)) {
      0 => null,
      1 => brokenDate(r),
      _ => _goodDate(),
    };
    final chunked = r.chance(0.3);
    final close = r.chance(0.15);
    final bytes = [
      ..._head(200, [
        (
          r.pick(const ['content-type', 'Content-Type', 'CONTENT-TYPE']),
          r.pick(const [
            _mediaType,
            'Application/DNS-Message',
            '$_mediaType; charset=utf-8',
          ]),
        ),
        if (date != null) (r.pick(const ['date', 'Date']), date),
        if (chunked)
          ('transfer-encoding', 'chunked')
        else
          ('content-length', '${body.length}'),
        if (r.chance(0.3)) ('cache-control', 'max-age=${r.nextInt(1 << 30)}'),
        if (r.chance(0.2)) ('set-cookie', 'a=${r.nextInt(99)}; Path=/'),
        if (close) ('connection', 'close'),
      ]),
      if (chunked) ..._chunked(r, body) else ...body,
    ];
    return WireReply(
      'clean',
      splitRandomly(r, bytes),
      end: close ? WireEnd.destroy : WireEnd.keep,
      effect: WireEffect.clean,
      body: body,
    );
  }

  /// A wrong answer to [query]. [freezes]: whether it may never end.
  WireReply bad(Uint8List query, {required bool freezes}) {
    final good = validResponse(r, query);
    final whole = _reply(200, good, [('date', _goodDate())]);
    return switch (r.nextInt(freezes ? 15 : 13)) {
      0 => _status(good),
      1 => _interim(whole),
      2 => _redirect(),
      3 => _oddHeaders(good),
      4 => _wrongLength(good),
      5 => _badChunks(good),
      6 => _dnsGarbage(query),
      7 => _oversized(good),
      8 => _compressed(good),
      9 => WireReply('cut before the answer', const [], end: WireEnd.destroy),
      10 => WireReply(
        'cut in the middle',
        splitRandomly(r, whole.sublist(0, r.range(1, whole.length - 1))),
        end: WireEnd.destroy,
      ),
      11 => WireReply('noise instead of HTTP', [
        r.bytes(r.range(1, 400)),
      ], end: WireEnd.destroy),
      12 => WireReply('two answers to one query', [
        // In one piece or not: the second one is read with the first, or
        // finds the connection idle.
        ...splitRandomly(r, [...whole, ...whole]),
      ], effect: WireEffect.poison),
      13 => WireReply('silence', const [], end: WireEnd.freeze),
      _ => WireReply(
        'frozen in the middle',
        splitRandomly(r, whole.sublist(0, r.range(1, whole.length - 1))),
        end: WireEnd.freeze,
      ),
    };
  }

  WireReply _status(List<int> good) {
    final status = r.pick([
      201,
      204,
      206,
      304,
      400,
      401,
      403,
      404,
      407,
      413,
      415,
      429,
      500,
      502,
      503,
      504,
      505,
      r.range(200, 999),
    ]);
    final noBody = status == 204 || status == 304;
    final body = noBody
        ? const <int>[]
        : r.chance(0.5)
        ? good
        : utf8.encode('<html>${r.text(20)}</html>');
    return WireReply('status $status', [
      if (noBody)
        _head(status, [('date', _goodDate())])
      else
        _reply(status, body, [
          ('date', _goodDate()),
          if (status == 401) ('www-authenticate', 'Basic realm="fuzz"'),
          if (status == 407) ('proxy-authenticate', 'Basic realm="fuzz"'),
        ]),
    ]);
  }

  /// An interim answer (RFC 9110 §15.2), then the final one.
  WireReply _interim(List<int> whole) {
    final status = r.pick(const [100, 101, 102, 103, 199]);
    final interim = _head(status, [
      if (status == 101) ...[('connection', 'upgrade'), ('upgrade', 'fuzz')],
      if (status == 103) ('link', '</style.css>; rel=preload'),
    ]);
    return WireReply(
      'interim $status',
      r.chance(0.5) ? [interim, whole] : [interim + whole],
      effect: WireEffect.poison,
    );
  }

  WireReply _redirect() {
    final status = r.pick(const [300, 301, 302, 303, 303, 303, 307, 308]);
    final location = r.pick([trapUrl, trapUrl, '/other', '', '://', 'ftp://x']);
    return WireReply('redirect $status to "$location"', [
      _reply(status, const [], [
        if (r.chance(0.9)) ('location', location),
        ('date', _goodDate()),
      ]),
    ]);
  }

  WireReply _oddHeaders(List<int> good) {
    final length = ('content-length', '${good.length}');
    const type = ('content-type', _mediaType);
    final (name, raw) = switch (r.nextInt(12)) {
      0 => ('two dates', _headers([type, length, _date(), _date()])),
      1 => (
        'two content types',
        _headers([type, ('content-type', 'text/html'), length]),
      ),
      2 => (
        'two lengths',
        _headers([type, length, ('content-length', '${r.nextInt(999)}')]),
      ),
      3 => (
        'length and chunks',
        _headers([type, length, ('transfer-encoding', 'chunked')]),
      ),
      4 => (
        'giant header',
        _headers([type, length, ('x-big', 'a' * r.range(70000, 1200000))]),
      ),
      5 => (
        'many headers',
        _headers([type, length, for (var i = 0; i < 3000; i++) ('x-$i', '$i')]),
      ),
      6 => ('no content type', _headers([length, _date()])),
      7 => (
        'broken content type',
        _headers([
          (
            'content-type',
            r.pick(const [
              '',
              ';',
              '/',
              'a/b; c="',
              'application',
              'text/html',
            ]),
          ),
          length,
        ]),
      ),
      8 => (
        'folded header',
        latin1.encode(
          'HTTP/1.1 200 OK\r\ncontent-type:\r\n $_mediaType\r\n'
          'content-length: ${good.length}\r\n\r\n',
        ),
      ),
      9 => (
        'bytes not allowed in a header',
        _headers([type, length, ('x\u0000y', '\u0001\u00ff')]),
      ),
      10 => (
        'broken status line',
        latin1.encode(
          '${r.pick(_statusLines)}'
          '\r\ncontent-type: $_mediaType\r\n'
          'content-length: ${good.length}\r\n\r\n',
        ),
      ),
      _ => (
        'line feeds only',
        latin1.encode(
          'HTTP/1.1 200 OK\ncontent-type: $_mediaType\n'
          'content-length: ${good.length}\n\n',
        ),
      ),
    };
    return WireReply(
      name,
      splitRandomly(r, [...raw, ...good]),
      end: WireEnd.destroy,
    );
  }

  (String, String) _date() => ('date', _goodDate());

  static List<int> _headers(List<(String, String)> headers) =>
      _head(200, headers);

  WireReply _wrongLength(List<int> good) {
    final length = r.pick([
      '-1',
      '0',
      '${good.length - r.range(1, good.length)}',
      '${good.length + r.range(1, 500)}',
      '99999999999999999999999',
      '0x10',
      'abc',
      '',
    ]);
    return WireReply(
      'content-length "$length" for ${good.length} bytes',
      splitRandomly(r, [
        ..._head(200, [
          ('content-type', _mediaType),
          ('content-length', length),
        ]),
        ...good,
      ]),
      end: WireEnd.destroy,
    );
  }

  WireReply _badChunks(List<int> good) => WireReply(
    'broken chunks',
    splitRandomly(r, [
      ..._head(200, [
        ('content-type', _mediaType),
        ('transfer-encoding', 'chunked'),
      ]),
      ...switch (r.nextInt(4)) {
        0 => ascii.encode('zz\r\n'),
        1 => ascii.encode('FFFFFFFFFFFFFFFFFFFF\r\n'),
        2 => [...ascii.encode('${good.length.toRadixString(16)}\r\n'), ...good],
        _ => mutate(r, Uint8List.fromList(_chunked(r, good))),
      },
    ]),
    end: WireEnd.destroy,
  );

  /// Correct HTTP around a DNS message that is not a valid answer (or, for
  /// a mutated one, that may still be).
  WireReply _dnsGarbage(Uint8List query) {
    final (name, body) = switch (r.nextInt(7)) {
      0 => ('empty', Uint8List(0)),
      1 => ('too short', Uint8List.fromList(r.bytes(r.range(1, 11)))),
      2 => (
        'for another question',
        validResponse(r, validQuery(r, name: 'other.invalid')),
      ),
      3 => ('the query itself', query),
      4 => ('pathological', pathological(r)),
      5 => ('noise', Uint8List.fromList(r.bytes(r.range(12, 600)))),
      _ => ('mutated', mutate(r, validResponse(r, query))),
    };
    return WireReply('DNS $name', splitRandomly(r, _reply(200, body)));
  }

  WireReply _oversized(List<int> good) {
    final body = [...good, ...List.filled(r.range(65536, 300000), 0)];
    final chunked = r.chance(0.5);
    return WireReply('body of ${body.length} bytes', [
      [
        ..._head(r.pick(const [200, 200, 500]), [
          ('content-type', _mediaType),
          if (chunked)
            ('transfer-encoding', 'chunked')
          else
            ('content-length', '${body.length}'),
        ]),
        if (chunked) ..._chunked(r, body) else ...body,
      ],
    ]);
  }

  WireReply _compressed(List<int> good) {
    final (name, body) = switch (r.nextInt(3)) {
      0 => ('answer', gzip.encode(good)),
      1 => ('bomb', _bomb),
      _ => ('noise', r.bytes(r.range(1, 200))),
    };
    return WireReply(
      'gzip $name',
      splitRandomly(r, _reply(200, body, [('content-encoding', 'gzip')])),
    );
  }

  /// 32 MiB of zeros in about 32 KiB.
  static final List<int> _bomb = gzip.encode(Uint8List(32 << 20));
}

/// A server on 127.0.0.1 (random port) that answers each request with the
/// replies planned for its key, in order, then with [fallback].
final class WireServer {
  WireServer._(this._server, this._keyOf, this._secure) {
    _server.listen(_accept);
  }

  /// [keyOf] names a request from its path and body. [secure] adds TLS.
  static Future<WireServer> start({
    String Function(String path, Uint8List body) keyOf = dnsKeyOf,
    SecurityContext? secure,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    if (server.port == 53) fuzzFail('bound on port 53');
    return WireServer._(server, keyOf, secure);
  }

  /// The name asked by a DoH request.
  static String dnsKeyOf(String path, Uint8List body) =>
      DnsQuery.parse(body).question.name;

  final ServerSocket _server;
  final String Function(String path, Uint8List body) _keyOf;
  final SecurityContext? _secure;
  final _plans = <String, List<WireReply>>{};

  /// Answers a request without a planned reply left.
  WireReply Function(Uint8List body)? fallback;

  /// Outage: every connection is closed as soon as it is accepted.
  bool down = false;

  /// What the next connections do before TLS starts (`null`: nothing odd).
  final handshakes = <WireReply>[];

  int accepted = 0;

  /// Connections the client has not closed yet.
  final _open = <Socket>{};

  /// Those the client had to give up: only its own timeout can close them.
  final _stuck = <Socket>{};

  /// Descriptions of the replies sent, for the failure message.
  final sent = <String>[];

  /// Paths of the requests that are not DNS queries (a redirect followed).
  final unexpected = <String>[];

  int get port => _server.port;
  int get open => _open.length;
  int get stuck => _stuck.length;

  void plan(String key, List<WireReply> replies) => _plans[key] = [...replies];

  Future<void> _accept(Socket raw) async {
    accepted++;
    // A write may fail whenever the client hangs up.
    raw.done.ignore();
    if (down) {
      raw.destroy();
      return;
    }
    _open.add(raw);
    var socket = raw;
    if (_secure != null) {
      if (handshakes.isNotEmpty) {
        final reply = handshakes.removeAt(0);
        await _send(raw, raw, reply);
        if (reply.end != WireEnd.keep) return _watch(raw, raw);
      }
      try {
        socket = await SecureSocket.secureServer(raw, _secure);
        socket.done.ignore();
      } on Object {
        _forget(raw);
        return;
      }
    }
    _Reader(
      socket,
      onRequest: (path, body) => _answer(raw, socket, path, body),
      onDone: () => _forget(raw, socket),
    );
  }

  /// Reads and drops what comes, to see the client close.
  void _watch(Socket raw, Socket socket) => socket.listen(
    (_) {},
    onDone: () => _forget(raw, socket),
    onError: (Object _) => _forget(raw, socket),
    cancelOnError: true,
  );

  void _forget(Socket raw, [Socket? socket]) {
    _open.remove(raw);
    _stuck.remove(raw);
    socket?.destroy();
    raw.destroy();
  }

  Future<bool> _answer(
    Socket raw,
    Socket socket,
    String path,
    Uint8List body,
  ) async {
    final String key;
    try {
      key = _keyOf(path, body);
    } on DnsFormatException {
      unexpected.add(path);
      _forget(raw, socket);
      return false;
    }
    final plan = _plans[key];
    final reply = plan == null || plan.isEmpty
        ? fallback!(body)
        : plan.removeAt(0);
    await _send(raw, socket, reply);
    return reply.end == WireEnd.keep;
  }

  Future<void> _send(Socket raw, Socket socket, WireReply reply) async {
    sent.add('$reply');
    if (reply.end == WireEnd.freeze) _stuck.add(raw);
    try {
      for (final chunk in reply.chunks) {
        socket.add(chunk);
        await socket.flush();
      }
    } on Object {
      // The client hung up first.
    }
    if (reply.end == WireEnd.destroy) _forget(raw, socket);
  }

  Future<void> close() async {
    for (final socket in _open.toList()) {
      socket.destroy();
    }
    await _server.close();
  }
}

/// Splits what a client sends into requests.
final class _Reader {
  _Reader(
    Socket socket, {
    required this.onRequest,
    required void Function() onDone,
  }) {
    socket.listen(
      (data) {
        _buffer.addAll(data);
        unawaited(_drain());
      },
      onDone: onDone,
      onError: (Object _) => onDone(),
      cancelOnError: true,
    );
  }

  final Future<bool> Function(String path, Uint8List body) onRequest;
  final _buffer = <int>[];
  bool _busy = false;
  bool _ended = false;

  Future<void> _drain() async {
    if (_busy) return;
    _busy = true;
    while (!_ended) {
      final request = _next();
      if (request == null) break;
      _ended = !await onRequest(request.$1, request.$2);
    }
    _busy = false;
  }

  (String, Uint8List)? _next() {
    final text = latin1.decode(_buffer);
    final end = text.indexOf('\r\n\r\n');
    if (end < 0) return null;
    final head = text.substring(0, end);
    final length = RegExp(
      r'^content-length: (\d+)',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(head);
    final bodyEnd = end + 4 + int.parse(length?.group(1) ?? '0');
    if (_buffer.length < bodyEnd) return null;
    final body = Uint8List.fromList(_buffer.sublist(end + 4, bodyEnd));
    _buffer.removeRange(0, bodyEnd);
    return (head.split(' ')[1], body);
  }
}
