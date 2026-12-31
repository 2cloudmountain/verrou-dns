import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/dns_fixtures.dart';

/// Servers that do not respect HTTP or DNS, found by the fuzz targets
/// `doh-*` and `http-transport` (2026-12-28). An error that reaches the zone
/// fails these tests: in the engine, it ended the process.
void main() {
  late _RawServer server;

  setUp(() async => server = await _RawServer.start());
  tearDown(() => server.close());

  DohUpstream upstreamTo(
    _RawServer server, {
    Duration timeout = const Duration(seconds: 5),
    void Function(DateTime time)? onServerTime,
    DateTime Function()? now,
  }) {
    final upstream = DohUpstream(
      DohEndpoint(
        label: 'Test',
        url: Uri.parse('http://doh.test.invalid:${server.port}/dns-query'),
        bootstrapIps: ['127.0.0.1'],
      ),
      timeout: timeout,
      onServerTime: onServerTime,
      now: now ?? DateTime.now,
    );
    addTearDown(upstream.close);
    return upstream;
  }

  final query = buildQuery('example.com', DnsType.a);
  final fails = throwsA(isA<UpstreamException>());

  group('DoH', () {
    test('an answer nobody asked for does not end the process, and the next '
        'query is answered', () async {
      server.handler = (socket, body) async {
        socket.add(_ok(answerA(body, ['192.0.2.53'])));
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        // The connection is idle again: HttpClient throws from its listener.
        socket.add(ascii.encode('HTTP/1.1 408 Timeout\r\n\r\n'));
      };
      final upstream = upstreamTo(server);
      for (var i = 0; i < 3; i++) {
        final watch = Stopwatch()..start();
        expect(readAddresses(await upstream.exchange(query)), hasLength(1));
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    });

    test('an interim answer (103) is a failure and does not shift the next '
        'answers', () async {
      var interim = true;
      server.handler = (socket, body) async {
        if (interim) {
          socket.add(
            ascii.encode('HTTP/1.1 103 Early Hints\r\nlink: </a>\r\n\r\n'),
          );
          await socket.flush();
        }
        socket.add(_ok(answerA(body, ['192.0.2.53'])));
      };
      final upstream = upstreamTo(server);
      await expectLater(upstream.exchange(query), fails);

      interim = false;
      for (final name in ['a.example', 'b.example', 'c.example']) {
        final answer = await upstream.exchange(buildQuery(name, DnsType.a));
        expect(DnsResponseInfo.parse(answer).question.name, name);
      }
    });

    test('an answer to another question is asked again on a new '
        'connection', () async {
      var wrong = true;
      server.handler = (socket, body) async {
        final asked = wrong ? buildQuery('other.example', DnsType.a) : body;
        wrong = false;
        socket.add(_ok(answerA(asked, ['192.0.2.53'])));
      };
      final answer = await upstreamTo(server).exchange(query);

      expect(DnsResponseInfo.parse(answer).question.name, 'example.com');
      expect(server.accepted, 2);
    });

    test('a redirect (303) is not followed and gives no time', () async {
      final trap = await _RawServer.start();
      addTearDown(trap.close);
      server.handler = (socket, body) async => socket.add(
        ascii.encode(
          'HTTP/1.1 303 See Other\r\ncontent-length: 0\r\n'
          'location: http://127.0.0.1:${trap.port}/\r\n\r\n',
        ),
      );
      final times = <DateTime>[];
      final upstream = upstreamTo(server, onServerTime: times.add);
      await expectLater(upstream.exchange(query), fails);
      expect(trap.accepted, 0);
      expect(times, isEmpty);
    });

    test('asks for no compression and does not inflate an answer', () async {
      server.handler = (socket, body) async =>
          socket.add(_ok(gzip.encode(answerA(body, ['192.0.2.53'])), 'gzip'));
      await expectLater(upstreamTo(server).exchange(query), fails);
      expect(server.heads.join(), isNot(contains('accept-encoding')));
    });

    for (final (name, bytes) in [
      ('a malformed DNS message', Uint8List(40)),
      ('an empty body', Uint8List(0)),
      ('the query sent back', query),
    ]) {
      test('$name is a failure: the next server answers', () async {
        server.handler = (socket, body) async => socket.add(_ok(bytes));
        final failover = FailoverUpstream([
          upstreamTo(server),
          FakeUpstream.fixed(label: 'Second'),
        ], clock: FakeMonotonicClock());

        expect(readAddresses(await failover.exchange(query)), hasLength(1));
        expect(failover.label, 'Second');
      });
    }

    test('the time of an answer received after a sleep is ignored', () async {
      var now = DateTime.utc(2026, 12, 28, 2);
      var asleep = true;
      server.handler = (socket, body) async {
        if (asleep) now = now.add(const Duration(hours: 6));
        socket.add(
          _ok(answerA(body, ['192.0.2.53']), null, [
            'date: Mon, 28 Dec 2026 02:00:00 GMT',
          ]),
        );
      };
      final times = <DateTime>[];
      final upstream = upstreamTo(
        server,
        onServerTime: times.add,
        now: () => now,
      );
      await upstream.exchange(query);
      expect(times, isEmpty);

      asleep = false;
      await upstream.exchange(query);
      expect(times, [DateTime.utc(2026, 12, 28, 2)]);
    });

    test('a body frozen in the middle is closed at the timeout', () async {
      server.handler = _frozenBody;
      final upstream = upstreamTo(
        server,
        timeout: const Duration(milliseconds: 200),
      );
      await expectLater(upstream.exchange(query), fails);
      await server.expectAllClosed();
    });

    test('queries that gave up while waiting for a connection open none '
        'afterwards', () async {
      final silent = await _RawServer.start();
      addTearDown(silent.close);
      silent.handler = (socket, body) async {};
      final upstream = upstreamTo(
        silent,
        timeout: const Duration(milliseconds: 300),
      );
      await Future.wait([
        for (var i = 0; i < 120; i++)
          expectLater(upstream.exchange(query), fails),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // 32 at once.
      expect(silent.accepted, lessThanOrEqualTo(32));
      await silent.expectAllClosed();
    });

    group('queries that never get an answer', () {
      late int stuck;
      bool isStuck(Uint8List body) =>
          DnsQuery.parse(body).question.name.startsWith('stuck');

      setUp(() {
        stuck = 0;
        server.handler = (socket, body) async {
          if (isStuck(body)) {
            stuck++;
          } else {
            socket.add(_ok(answerA(body, ['192.0.2.53'])));
          }
        };
      });

      /// Sends [count] of them, and waits until the server has them.
      Future<List<Future<void>>> block(DohUpstream upstream, int count) async {
        final expected = stuck + count;
        final calls = [
          for (var i = 0; i < count; i++)
            expectLater(
              upstream.exchange(buildQuery('stuck$i.example', DnsType.a)),
              fails,
            ),
        ];
        for (var i = 0; i < 300 && stuck < expected; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(stuck, expected);
        return calls;
      }

      test('do not hold the next ones once the network changed', () async {
        final upstream = upstreamTo(server);
        final blocked = await block(upstream, 32);
        // One already waiting for its turn, one sent afterwards.
        final watch = Stopwatch()..start();
        final waiting = upstream.exchange(query);
        await pumpEventQueue();
        upstream.resetConnections();
        expect(readAddresses(await waiting), hasLength(1));
        expect(readAddresses(await upstream.exchange(query)), hasLength(1));
        // Not the 5 s of the blocked ones.
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        upstream.close();
        await Future.wait(blocked);
      });

      test('never hold more than 128 connections, whatever the number of '
          'network changes', () async {
        final upstream = upstreamTo(server);
        final blocked = <Future<void>>[];
        for (var i = 0; i < 4; i++) {
          blocked.addAll(await block(upstream, 32));
          upstream.resetConnections();
        }
        final waiting = expectLater(upstream.exchange(query), fails);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(server.accepted, 128);
        upstream.close();
        await Future.wait([...blocked, waiting]);
        await server.expectAllClosed();
      });
    });

    for (final (name, answer) in [
      ('refused', 'HTTP/1.1 500 Error\r\ncontent-length: 0\r\n\r\n'),
      ('cut', null),
    ]) {
      test('$name queries give their turn back: the next one is '
          'answered', () async {
        var failing = true;
        server.handler = (socket, body) async {
          if (!failing) {
            socket.add(_ok(answerA(body, ['192.0.2.53'])));
          } else if (answer == null) {
            socket.destroy();
          } else {
            socket.add(ascii.encode(answer));
          }
        };
        final upstream = upstreamTo(server);
        // More than the calls allowed at once, on one client (32) and in all
        // (128).
        for (var round = 0; round < 5; round++) {
          await Future.wait([
            for (var i = 0; i < 40; i++)
              expectLater(upstream.exchange(query), fails),
          ]);
        }
        failing = false;
        final watch = Stopwatch()..start();
        expect(readAddresses(await upstream.exchange(query)), hasLength(1));
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      });
    }

    test('close leaves no timer', () async {
      final timers = <Timer>[];
      await runZoned(
        () async {
          final upstream = upstreamTo(server);
          server.handler = (socket, body) async =>
              socket.add(_ok(answerA(body, ['192.0.2.53'])));
          await upstream.exchange(query);
          upstream
            ..resetConnections()
            ..close();
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
      expect(timers.where((timer) => timer.isActive), isEmpty);
    });
  });

  group('IoHttpTransport', () {
    IoHttpTransport transport({
      Duration timeout = const Duration(seconds: 5),
      int? maxBodyBytes,
    }) {
      final transport = IoHttpTransport(
        timeout: timeout,
        maxBodyBytes: maxBodyBytes,
      );
      addTearDown(transport.close);
      return transport;
    }

    HttpCall call() => HttpCall(
      method: 'GET',
      url: Uri.parse('http://127.0.0.1:${server.port}/list'),
    );
    final refused = throwsA(isA<TransportException>());

    test('a body frozen in the middle leaves no socket open', () async {
      server.handler = _frozenBody;
      final http = transport(timeout: const Duration(milliseconds: 200));
      for (var i = 0; i < 3; i++) {
        await expectLater(http.send(call()), refused);
      }
      expect(server.accepted, 3);
      // Not close(): the owner may keep the transport.
      await server.expectAllClosed();
    });

    test('an answer too many does not end the process nor reach the next '
        'call', () async {
      var count = 0;
      server.handler = (socket, body) async {
        count++;
        socket.add([
          ..._ok(utf8.encode('answer $count')),
          ..._ok(utf8.encode('leftover')),
        ]);
      };
      final http = transport();
      for (var i = 1; i <= 3; i++) {
        expect((await http.send(call())).body, 'answer $i');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });

    test('a compressed body is not asked for, and never taken for the whole '
        'when it stops short', () async {
      final whole = gzip.encode(utf8.encode('0.0.0.0 a.example\n' * 5000));
      server.handler = (socket, body) async =>
          socket.add(_ok(whole.sublist(0, whole.length ~/ 2), 'gzip'));
      await expectLater(transport().send(call()), refused);
      expect(server.heads.join(), isNot(contains('accept-encoding')));
    });

    test('a call after close is a TransportException', () async {
      final http = transport()..close();
      await expectLater(http.send(call()), refused);
    });
  });

  test('cancelling a connection already open is harmless', () async {
    final connector = BootstrapConnector(addresses: ['127.0.0.1']);
    final task = await connector.call(
      Uri.parse('http://doh.test.invalid:${server.port}/'),
      null,
      null,
    );
    final socket = await task.socket;
    task.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    socket.destroy();
  });
}

List<int> _ok(
  List<int> body, [
  String? encoding,
  List<String> more = const [],
]) => [
  ...ascii.encode(
    [
      'HTTP/1.1 200 OK',
      'content-type: application/dns-message',
      'content-length: ${body.length}',
      if (encoding != null) 'content-encoding: $encoding',
      ...more,
      '\r\n',
    ].join('\r\n'),
  ),
  ...body,
];

Future<void> _frozenBody(Socket socket, Uint8List body) async => socket.add(
  ascii.encode(
    'HTTP/1.1 200 OK\r\ncontent-type: application/dns-message\r\n'
    'content-length: 500\r\n\r\nabc',
  ),
);

/// Hands each request to [handler] with the raw socket.
final class _RawServer {
  _RawServer._(this._server) {
    _server.listen((socket) {
      accepted++;
      _open.add(socket);
      socket.done.ignore();
      final received = <int>[];
      void gone() {
        _open.remove(socket);
        socket.destroy();
      }

      socket.listen(
        (data) {
          received.addAll(data);
          final text = latin1.decode(received);
          final end = text.indexOf('\r\n\r\n');
          if (end < 0) return;
          final length = RegExp(r'content-length: (\d+)').firstMatch(text);
          final total = end + 4 + int.parse(length?.group(1) ?? '0');
          if (received.length < total) return;
          heads.add(text.substring(0, end));
          final body = Uint8List.fromList(received.sublist(end + 4, total));
          received.clear();
          unawaited(handler!(socket, body).then((_) {}, onError: (_) {}));
        },
        onDone: gone,
        onError: (Object _) => gone(),
      );
    });
  }

  static Future<_RawServer> start() async =>
      _RawServer._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final _open = <Socket>{};
  final heads = <String>[];
  Future<void> Function(Socket socket, Uint8List body)? handler;
  int accepted = 0;

  int get port => _server.port;

  Future<void> expectAllClosed() async {
    for (var i = 0; i < 300 && _open.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(_open, isEmpty, reason: 'connections the client still holds');
  }

  Future<void> close() async {
    for (final socket in _open.toList()) {
      socket.destroy();
    }
    await _server.close();
  }
}
