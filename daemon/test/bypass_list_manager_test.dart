import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/bypass_fakes.dart';
import 'support/engine_fakes.dart';

void main() {
  late Directory dir;
  late BypassListStore store;
  late FakeBypassListSource source;
  late FakeMonotonicClock monotonic;
  late DateTime wall;
  late List<String> logs;
  late int changes;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('verroudns_list_');
    store = BypassListStore(File('${dir.path}/bypass-list.json'));
    source = FakeBypassListSource();
    monotonic = FakeMonotonicClock();
    wall = monday(10);
    logs = [];
    changes = 0;
  });

  tearDown(() => dir.delete(recursive: true));

  BypassListManager build() => BypassListManager(
    store: store,
    source: source,
    monotonic: monotonic,
    now: () => wall,
    log: logs.add,
  )..onChanged = () => changes++;

  void advance(Duration d) {
    monotonic.advance(d);
    wall = wall.add(d);
  }

  Future<void> tick(BypassListManager m) {
    m.tick();
    return m.idle;
  }

  /// A manager with an accepted list of [count] domains.
  Future<BypassListManager> loaded([int count = 15000]) async {
    source.text = bypassListText(count);
    final m = build()..load();
    await tick(m);
    return m;
  }

  test('an urgent tick asks a missing list again after 10 s', () async {
    source.error = const SocketException('coupé');
    final m = build()..load();
    await tick(m);
    advance(const Duration(seconds: 9));
    m.tick(urgent: true);
    advance(const Duration(seconds: 1));
    await tick(m);
    expect(source.fetches, 1);

    m.tick(urgent: true);
    await m.idle;
    expect(source.fetches, 2);
  });

  test('downloads at once without a file, then uses the file', () async {
    final m = await loaded();

    expect(m.list!.domains, hasLength(15000));
    expect(m.status.warning, isNull);
    expect(m.status.updatedAt, monday(10));
    expect(changes, 1);

    final restarted = build()..load();
    expect(restarted.list!.domains, m.list!.domains);
    await tick(restarted);
    expect(source.fetches, 1, reason: 'the file is recent');
  });

  test('updates once a day', () async {
    final m = await loaded();
    advance(const Duration(hours: 23, minutes: 59));
    await tick(m);
    expect(source.fetches, 1);

    source.text = bypassListText(15001);
    advance(const Duration(minutes: 1));
    await tick(m);
    expect(source.fetches, 2);
    expect(m.list!.domains, hasLength(15001));
  });

  test('a list dated in the future is downloaded again', () async {
    final m = await loaded();
    advance(const Duration(hours: 2));
    wall = monday(1);
    await tick(m);
    expect(source.fetches, 2);
  });

  test('a refused list leaves the old one, with a warning, without time '
      'limit', () async {
    final m = await loaded();
    for (final (text, reason) in [
      ('', 'illisible'),
      ('<html>', 'illisible'),
      (bypassListText(9000), 'trop courte'),
      (bypassListText(11000), 'réduite'),
    ]) {
      source.text = text;
      advance(const Duration(days: 30));
      await tick(m);
      expect(m.list!.domains, hasLength(15000));
      expect(m.status.warning, contains(reason));
      expect(m.status.updatedAt, monday(10));
    }
    expect((build()..load()).list!.domains, hasLength(15000));

    source.text = bypassListText(15000);
    advance(const Duration(hours: 1));
    await tick(m);
    expect(m.status.warning, isNull);
  });

  test('a failed download is tried again after 1 h with a list, 1 min '
      'without', () async {
    final m = await loaded();
    source.error = BypassListDownloadException('panne');
    advance(const Duration(days: 1));
    await tick(m);
    expect(m.status.warning, contains('panne'));
    advance(const Duration(minutes: 59));
    await tick(m);
    expect(source.fetches, 2);
    advance(const Duration(minutes: 1));
    await tick(m);
    expect(source.fetches, 3);

    await store.file.delete();
    final empty = build()..load();
    await tick(empty);
    expect(empty.list, isNull);
    expect(empty.status.domainCount, 0);
    expect(empty.status.warning, contains('absente'));
    await tick(empty);
    expect(source.fetches, 4);
    advance(const Duration(minutes: 1));
    await tick(empty);
    expect(source.fetches, 5);
  });

  test('a deleted file is written again from the list in use', () async {
    final m = await loaded();
    await store.file.delete();
    await tick(m);

    expect(source.fetches, 1);
    expect(store.load()!.domains, m.list!.domains);
  });

  test('writing the file again keeps the warning of a failed update', () async {
    final m = await loaded();
    source.text = bypassListText(11000);
    advance(const Duration(days: 1));
    await tick(m);
    await store.file.delete();
    advance(const Duration(minutes: 2));
    await tick(m);

    expect(store.exists, isTrue);
    expect(source.fetches, 2);
    expect(m.status.warning, contains('réduite'));
  });

  test('the retry delay counts from the end of a slow failure', () async {
    final gate = Completer<void>();
    source
      ..gate = gate
      ..error = BypassListDownloadException('timeout');
    final m = build()..tick();
    advance(const Duration(minutes: 2));
    gate.complete();
    await m.idle;

    await tick(m);
    expect(source.fetches, 1);
    advance(const Duration(minutes: 1));
    await tick(m);
    expect(source.fetches, 2);
  });

  test('nothing is written while paused (uninstallation)', () async {
    source.text = bypassListText(15000);
    final m = build();
    await m.pauseWrites();
    await tick(m);
    expect(m.list, isNotNull);
    expect(store.exists, isFalse);

    m.resumeWrites();
    await tick(m);
    expect(store.exists, isTrue);
  });

  test('a damaged file is downloaded again', () async {
    await loaded();
    final good = await store.file.readAsString();
    for (final bad in [
      '',
      'not json',
      '{}',
      good.substring(0, good.length ~/ 2),
      // Entries removed by hand.
      good.replaceFirst('"d1.example.com",', ''),
      good.replaceFirst('"domainCount":15000', '"domainCount":3'),
    ]) {
      await store.file.writeAsString(bad);
      final m = build()..load();
      expect(m.list, isNull);
      final before = source.fetches;
      await tick(m);
      expect(source.fetches, before + 1);
      expect(m.list!.domains, hasLength(15000));
    }
  });

  test('a list that cannot be written is used anyway', () async {
    store = BypassListStore(File('${dir.path}/missing/bypass-list.json'));
    final m = await loaded();
    expect(m.list, isNotNull);
    expect(m.status.warning, contains('pas enregistrée'));
    expect(Directory('${dir.path}/missing').existsSync(), isFalse);
  });

  test('tick never waits, runs one download at a time, and a closed '
      'manager ignores the answer', () async {
    final gate = Completer<void>();
    source
      ..text = bypassListText(15000)
      ..gate = gate;
    final m = build()
      ..load()
      ..tick()
      ..tick();
    expect(source.fetches, 1);

    m.close();
    gate.complete();
    await m.idle;
    expect(source.closed, isTrue);
    expect(m.list, isNull);
    expect(changes, 0);
    expect(store.exists, isFalse);
    m.tick();
    expect(source.fetches, 1);
  });

  test('an error in onChanged does not escape', () async {
    source.text = bypassListText(15000);
    final m = build()..onChanged = () => throw StateError('bug');
    await tick(m);
    expect(logs.last, contains('bug'));
  });
}
