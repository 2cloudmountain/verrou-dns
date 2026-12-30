import 'dart:async';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';

/// Several resolvers behind one [DnsUpstream], in order of preference
/// (Cloudflare, then Google: decision 024, D2).
///
/// - One failed query is enough to leave a server: the others answer the
///   same query, and the first that does is used from then on. Changing
///   server lifts no block, so there is nothing to protect by waiting.
/// - Away from the preferred server, one probe every [retryInterval] asks it
///   again, next to a normal query that does not wait for it. It is used
///   again as soon as it answers.
/// - When none answers, the query fails (SERVFAIL, D3) and the next one
///   tries them all again.
///
/// A server that answers SERVFAIL did answer: that is about the domain.
final class FailoverUpstream implements ReconnectingUpstream {
  FailoverUpstream(
    Iterable<DnsUpstream> servers, {
    required this._clock,
    this.retryInterval = const Duration(seconds: 30),
    this.probeHost = 'example.com',
    this.log,
  }) : servers = List.unmodifiable(servers) {
    if (this.servers.isEmpty) {
      throw ArgumentError.value(servers, 'servers', 'is empty');
    }
  }

  /// Longest wait for one server of the list: two of them must fit in the
  /// 5 s or so an application waits for its DNS answer.
  static const serverTimeout = Duration(milliseconds: 2500);

  final List<DnsUpstream> servers;
  final MonotonicClock _clock;

  /// Shortest time between two tries of the servers preferred to the one in
  /// use.
  final Duration retryInterval;
  final String probeHost;
  final void Function(String message)? log;

  int _current = 0;

  /// When a preferred server last failed (`null`: try it at once).
  Duration? _lastRetry;
  bool _probing = false;

  /// Bumped by [resetConnections]: a failure on the old network says nothing
  /// about the new one.
  int _network = 0;

  /// Answers received so far.
  int _answers = 0;
  bool _allFailed = false;
  bool _closed = false;

  /// The server in use.
  @override
  String get label => servers[_current].label;

  @override
  Future<Uint8List> exchange(Uint8List query) async {
    _probePreferred();
    final first = _current;
    final network = _network;
    final answers = _answers;
    final order = [
      first,
      for (var i = 0; i < servers.length; i++)
        if (i != first) i,
    ];
    final errors = <String>[];
    for (final index in order) {
      if (_closed) break;
      try {
        final response = await servers[index].exchange(query);
        _answered(index, asked: first, sameNetwork: network == _network);
        return response;
      } on UpstreamException catch (e) {
        errors.add(e.message);
      }
    }
    if (_closed) throw UpstreamException('$label: closed');
    // Not if another query was answered meanwhile.
    if (!_allFailed && answers == _answers) {
      _allFailed = true;
      log?.call('Aucun serveur DNS ne répond : ${errors.join(' ; ')}.');
    }
    throw UpstreamException(errors.join(' ; '));
  }

  /// [index] answered a query first sent to [asked].
  void _answered(int index, {required int asked, required bool sameNetwork}) {
    if (_closed) return;
    _answers++;
    if (_allFailed) {
      _allFailed = false;
      log?.call(
        'Serveurs DNS de nouveau joignables (${servers[index].label}).',
      );
    }
    // Only a better server, or the replacement of the one that just failed:
    // a slow answer of a server left meanwhile must not bring it back.
    final failedOver = index != asked && asked == _current && sameNetwork;
    if (index < _current || failedOver) _use(index);
  }

  void _use(int index) {
    if (index == _current) return;
    final previous = label;
    final back = index < _current;
    _current = index;
    _lastRetry = _clock.elapsed;
    log?.call(
      back
          ? 'Serveur DNS : retour sur $label.'
          : 'Serveur DNS : $previous ne répond pas, bascule sur $label.',
    );
  }

  /// Asks the servers preferred to the current one again, in the background.
  void _probePreferred() {
    if (_current == 0 || _probing || _closed) return;
    final last = _lastRetry;
    if (last != null && _clock.elapsed - last < retryInterval) return;
    _probing = true;
    _lastRetry = _clock.elapsed;
    unawaited(_probe().whenComplete(() => _probing = false));
  }

  Future<void> _probe() async {
    for (var i = 0; i < _current && !_closed; i++) {
      try {
        await servers[i].exchange(buildQuery(probeHost, DnsType.a));
        if (!_closed && i < _current) _use(i);
        return;
      } on Object {
        // Still down: tried again after [retryInterval]. Nobody waits for
        // this probe: any other error would end the process.
      }
    }
  }

  /// New network: the preferred server may answer again, ask it at once.
  @override
  void resetConnections() {
    _lastRetry = null;
    _network++;
    for (final server in servers) {
      if (server is ReconnectingUpstream) server.resetConnections();
    }
  }

  @override
  void close() {
    _closed = true;
    for (final server in servers) {
      server.close();
    }
  }
}
