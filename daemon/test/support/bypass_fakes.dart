import 'dart:async';

import 'package:verroudns_daemon/verroudns_daemon.dart';

/// A list of [count] domains, plus [extra].
String bypassListText(int count, {List<String> extra = const []}) => [
  '# Title: test list',
  for (var i = 0; i < count; i++) 'd$i.example.com',
  ...extra,
].join('\n');

/// Serves [text], or throws [error]; waits for [gate] first when set.
final class FakeBypassListSource implements BypassListSource {
  String text = '';
  Exception? error;
  Completer<void>? gate;
  int fetches = 0;
  bool closed = false;

  @override
  Future<String> fetch() async {
    fetches++;
    await gate?.future;
    if (error case final error?) throw error;
    return text;
  }

  @override
  void close() => closed = true;
}
