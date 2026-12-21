import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

void main() {
  late Directory dir;
  late DataPaths paths;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('verroudns_storage_');
    paths = DataPaths(dir);
  });

  tearDown(() => dir.delete(recursive: true));

  EngineState stateWith(String id) => EngineState(
    blocks: [
      Block(
        id: id,
        name: id,
        domains: const ['example.com'],
        schedule: const AlwaysSchedule(),
        enabled: true,
      ),
    ],
  );

  group('StateStore', () {
    test('a first start gives the initial state', () {
      expect(StateStore(paths).load().blocks, isEmpty);
    });

    test('saves atomically and keeps the previous version', () async {
      final store = StateStore(paths);

      await store.save(stateWith('a'));
      await store.save(stateWith('b'));

      expect(store.load().blockById('b'), isNotNull);
      expect(
        EngineState.parse(paths.stateBackups.first.readAsStringSync())
            .blockById('a'),
        isNotNull,
      );
      expect(File('${paths.state.path}.tmp').existsSync(), isFalse);
    });

    test('queued saves never interleave: the last one wins', () async {
      final store = StateStore(paths);

      await Future.wait([
        for (final id in ['a', 'b', 'c']) store.save(stateWith(id)),
      ]);

      expect(store.load().blocks.single.id, 'c');
    });

    test('falls back on the backup when the main file is corrupted', () async {
      final store = StateStore(paths);
      await store.save(stateWith('a'));
      await store.save(stateWith('b'));
      paths.state.writeAsStringSync('{ broken');

      expect(store.load().blocks.single.id, 'a');
    });

    test('refuses to start when no file can be read (fail-closed)', () async {
      paths.state.writeAsStringSync('{ broken');

      expect(
        () => StateStore(paths).load(),
        throwsA(isA<StateUnreadableException>()),
      );
      expect(paths.state.readAsStringSync(), '{ broken');
    });

    test('refuses a state written by a newer version', () async {
      paths.state.writeAsStringSync('{"schemaVersion": 99, "blocks": []}');

      expect(
        () => StateStore(paths).load(),
        throwsA(isA<StateUnreadableException>()),
      );
    });
  });

  group('FileSecretStore', () {
    test('stores and reads the key, trimmed', () async {
      final store = FileSecretStore(paths.apiKey);

      expect(await store.readApiKey(), isNull);
      await store.writeApiKey('  secret \n');
      expect(await store.readApiKey(), 'secret');
      expect(store.toString(), isNot(contains('secret')));
    });
  });

  group('BootstrapStore', () {
    test('round-trips, and ignores an unreadable file', () async {
      final store = BootstrapStore(paths.bootstrap);

      await store.save({
        'api.nextdns.io': ['192.0.2.1'],
      });
      expect(store.load(), {
        'api.nextdns.io': ['192.0.2.1'],
      });

      paths.bootstrap.writeAsStringSync('nope');
      expect(store.load(), isEmpty);
    });
  });

  group('client token', () {
    test('is created once, then reused', () {
      final first = loadOrCreateClientToken(paths.clientToken, Random(1));
      final second = loadOrCreateClientToken(paths.clientToken, Random(2));

      expect(first, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(second, first);
      expect(readClientToken(paths.clientToken), first);
    });

    test(
      'an unreadable token file reads as missing, not as a crash',
      () {
        paths.adminToken
          ..createSync(recursive: true)
          ..writeAsStringSync('secret-token');
        Process.runSync('chmod', ['000', paths.adminToken.path]);
        addTearDown(
          () => Process.runSync('chmod', ['600', paths.adminToken.path]),
        );

        expect(readClientToken(paths.adminToken), isNull);
      },
      testOn: 'mac-os || linux',
      skip: _isRoot ? 'root reads any file' : false,
    );

    test('tokensEqual compares exactly', () {
      expect(tokensEqual('abc', 'abc'), isTrue);
      expect(tokensEqual('abc', 'abd'), isFalse);
      expect(tokensEqual('abc', 'abcd'), isFalse);
    });
  });

  group('EngineConfig', () {
    test('defaults to the plan values', () {
      final config = EngineConfig.load(paths.config);

      expect(config.referencePoints.map((p) => p.host), [
        'one.one.one.one',
        'dns.quad9.net',
        'dns.google',
      ]);
      expect(config.fallbackEndpoints.map((e) => e.label), [
        'Cloudflare',
        'Google',
      ]);
    });

    test('config.json replaces reference points and fallback DoH', () {
      paths.config.writeAsStringSync('''
{
  "schemaVersion": 1,
  "referencePoints": [{"host": "dns.adguard-dns.com", "ips": ["94.140.14.14"]}],
  "fallbackUpstreams": [
    {"label": "AdGuard", "url": "https://dns.adguard-dns.com/dns-query",
     "ips": ["94.140.14.14"]}
  ]
}''');

      final config = EngineConfig.load(paths.config);

      expect(config.referencePoints.single.ips, ['94.140.14.14']);
      expect(config.fallbackEndpoints.single.label, 'AdGuard');
    });

    test('an invalid config.json is an error, not silently ignored', () {
      paths.config.writeAsStringSync(
        '{"schemaVersion": 1, "fallbackUpstreams": [{"label": "X", '
        '"url": "http://x", "ips": ["1.2.3.4"]}]}',
      );

      expect(() => EngineConfig.load(paths.config), throwsFormatException);
    });

    test('a config.json that is not UTF-8 is a format error', () {
      // Regression (robustness tests, 2026-12-13): a FileSystemException
      // escaped, instead of the clean "config.json invalide" exit.
      paths.config.writeAsBytesSync([0x7B, 0xFF, 0xFE, 0x7D]);

      expect(() => EngineConfig.load(paths.config), throwsFormatException);
    });
  });

  group('defaultUserDataDirectory', () {
    test('uses LOCALAPPDATA on Windows', () {
      expect(
        defaultUserDataDirectory(
          environment: {'LOCALAPPDATA': r'C:\Users\x\AppData\Local'},
          operatingSystem: 'windows',
        ),
        r'C:\Users\x\AppData\Local\' + dataFolderName(),
      );
    });

    test('uses Application Support on macOS', () {
      expect(
        defaultUserDataDirectory(
          environment: {'HOME': '/Users/x'},
          operatingSystem: 'macos',
        ),
        '/Users/x/Library/Application Support/${dataFolderName()}',
      );
    });
  });
}

/// Root ignores file modes, so the unreadable-file test cannot run.
final bool _isRoot =
    !Platform.isWindows &&
    (Process.runSync('id', ['-u']).stdout as String).trim() == '0';
