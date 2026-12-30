import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

const _token = 'test-token';

/// Export and import of the blocks: engine, local API and CLI.
void main() {
  late EngineHarness h;

  Matcher throwsCode(String code) => throwsA(
    isA<RuleViolationException>().having((e) => e.codes.first, 'code', code),
  );

  ExportedBlock exported(
    String name, {
    Iterable<String> domains = const ['x.com'],
    Schedule schedule = const AlwaysSchedule(),
    bool enabled = true,
  }) => ExportedBlock(
    name: name,
    domains: domains,
    schedule: schedule,
    enabled: enabled,
  );

  BlockImportRequest request(List<ExportedBlock> blocks, {bool dry = false}) =>
      BlockImportRequest(BlockExportBundle(blocks), dryRun: dry);

  final exit = ExitPolicy(
    randomTextLength: 20,
    countdown: const Duration(minutes: 1),
  );

  /// `yt`: locked, `off`: disabled with a start and a lock waiting.
  Future<void> addBlocks() async {
    await h.engine.createBlock(
      CreateBlockRequest(
        id: 'yt',
        name: 'YouTube',
        domains: const ['youtube.com'],
        schedule: WeeklySchedule({
          Weekday.monday: [TimeRange.parse('09:00', '18:00')],
        }),
      ),
    );
    await h.engine.lockBlock(
      'yt',
      LockRequest(
        duration: const Duration(minutes: 5),
        exitPolicy: exit,
        password: 'mot-de-passe-du-tiers',
      ),
    );
    await h.engine.createBlock(
      CreateBlockRequest(
        id: 'off',
        name: 'Plus tard',
        domains: const ['reddit.com'],
        enabled: false,
        enableAt: monday(11),
      ),
    );
    await h.engine.lockBlock(
      'off',
      LockRequest(
        duration: const Duration(minutes: 5),
        startsAt: monday(10, 5),
        exitPolicy: exit,
      ),
    );
  }

  tearDown(() => h.dispose());

  group('engine', () {
    test('exports the blocks, nothing of their locks', () async {
      h = await EngineHarness.create();
      await addBlocks();

      final bundle = h.engine.exportBlocks();
      final text = bundle.encode();

      expect([for (final b in bundle.blocks) b.name], ['YouTube', 'Plus tard']);
      expect(bundle.blocks.last.enabled, isFalse);
      for (final secret in [
        'lock"',
        'Lock',
        'exit',
        'until',
        'hash',
        'salt',
        'Zone',
      ]) {
        expect(text, isNot(contains(secret)));
      }
      expect(text, isNot(contains(h.dir.path)));
    });

    test('an import next to locks in force changes none of them', () async {
      h = await EngineHarness.create();
      await addBlocks();
      final before = [
        for (final b in h.engine.state.blocks) jsonEncode(b.toJson()),
      ];

      final result = await h.engine.importBlocks(
        request([
          // Everything that would soften the locked block.
          exported(
            'YouTube',
            domains: const [],
            schedule: WeeklySchedule(const {}),
          ),
          exported('YouTube', schedule: WeeklySchedule(const {})),
          exported('YouTube', domains: ['youtube.com'], enabled: false),
          exported('youtube', domains: ['youtube.com', 'youtu.be']),
          exported('Nouveau'),
        ]),
      );

      expect(
        [for (final i in result.items) i.action.name],
        ['skipped', 'renamed', 'renamed', 'renamed', 'added'],
      );
      final after = h.engine.state.blocks;
      expect([for (final b in after.take(2)) jsonEncode(b.toJson())], before);
      for (final block in after.skip(2)) {
        expect(block.isLocked, isFalse);
        expect(block.pendingLock, isNull);
        expect(block.enableAt, isNull);
      }
      // The locked block still refuses to be softened, a new one does not.
      await expectLater(
        h.engine.updateBlock('yt', UpdateBlockRequest(enabled: false)),
        throwsCode(ErrorCodes.lockForbidsDisable),
      );
      await h.engine.deleteBlock(result.items.last.blockId);
    });

    test(
      'is saved with its spare copy, filtered at once and notified',
      () async {
        h = await EngineHarness.create();
        await h.engine.start();
        h.events.clear();

        await h.engine.importBlocks(
          request([
            exported('A'),
            exported('B', domains: ['b.com']),
          ]),
        );
        await Future<void>.delayed(Duration.zero);

        final saved = StateStore(h.paths).load();
        expect(saved.encode(), h.engine.state.encode());
        expect(h.stateCopy.file.readAsStringSync(), saved.encode());
        expect(h.dns.filter, {'x.com', 'b.com'});
        expect(h.events.whereType<StateChanged>().last.status.blockCount, 2);
        expect(h.logs.last, contains('2 ajouté(s)'));
        // The log holds no name nor domain of the file.
        expect(h.logs.join(), isNot(contains('b.com')));
      },
    );

    test('a dry run answers the same and changes nothing', () async {
      h = await EngineHarness.create();
      await addBlocks();
      final before = h.engine.state.encode();
      final file = [exported('YouTube'), exported('A')];
      await Future<void>.delayed(Duration.zero);
      h.events.clear();

      final preview = await h.engine.importBlocks(request(file, dry: true));
      await Future<void>.delayed(Duration.zero);

      expect(preview.dryRun, isTrue);
      expect(h.engine.state.encode(), before);
      expect(StateStore(h.paths).load().encode(), before);
      expect(h.events, isEmpty);
      final result = await h.engine.importBlocks(request(file));
      expect(result.items, preview.items);
    });

    test('is all or nothing', () async {
      h = await EngineHarness.create();
      await addBlocks();
      final before = h.engine.state.encode();
      List<String> domains(String prefix, int count) => [
        for (var i = 0; i < count; i++) '$prefix$i.example',
      ];

      for (final (file, code) in [
        (
          [
            exported('A', domains: domains('a', 3000)),
            exported('B', domains: domains('b', 1999)),
          ],
          ErrorCodes.tooManyDomains,
        ),
        (
          [for (var i = 0; i < kMaxBlocks - 1; i++) exported('B$i')],
          ErrorCodes.tooManyBlocks,
        ),
      ]) {
        for (final dry in [true, false]) {
          await expectLater(
            h.engine.importBlocks(request(file, dry: dry)),
            throwsCode(code),
          );
        }
        expect(h.engine.state.encode(), before);
        expect(StateStore(h.paths).load().encode(), before);
      }
      // One domain less fits exactly.
      await h.engine.importBlocks(
        request([
          exported('A', domains: domains('a', 3000)),
          exported('B', domains: domains('b', 1998)),
        ]),
      );
    });

    test('two imports at once are applied one after the other', () async {
      h = await EngineHarness.create();

      final results = await Future.wait([
        for (var i = 0; i < 3; i++)
          h.engine.importBlocks(request([exported('A')])),
      ]);

      expect([for (final r in results) r.addedCount], [1, 0, 0]);
      expect(h.engine.state.blocks, hasLength(1));
    });

    test('works without trusted time, the locks stay in force', () async {
      h = await EngineHarness.create();
      await addBlocks();
      h
        ..clock = TrustedClock(system: h.systemClock, monotonic: h.monotonic)
        ..build(h.engine.state)
        ..advance(const Duration(days: 30));

      await h.engine.importBlocks(request([exported('A')]));

      expect(h.engine.state.blockById('yt')!.isLocked, isTrue);
    });

    test('the degraded mode refuses both, even a dry run', () async {
      h = await EngineHarness.create(degraded: true);

      // An empty export could replace a good backup.
      expect(h.engine.exportBlocks, throwsCode(ErrorCodes.stateUnreadable));
      for (final dry in [true, false]) {
        await expectLater(
          h.engine.importBlocks(request([exported('A')], dry: dry)),
          throwsCode(ErrorCodes.stateUnreadable),
        );
      }
      expect(h.paths.state.existsSync(), isFalse);
    });

    test('during the uninstallation, only the export works', () async {
      h = await EngineHarness.create(uninstaller: (_) async {});
      await h.engine.uninstall(const UninstallRequest());

      expect(h.engine.exportBlocks().blocks, isEmpty);
      await expectLater(
        h.engine.importBlocks(request([exported('A')])),
        throwsCode(ErrorCodes.uninstallInProgress),
      );
    });
  });

  group('local API', () {
    late ApiServer api;
    late HttpClient http;

    setUp(() async {
      h = await EngineHarness.create();
      api = await ApiServer.bind(
        engine: h.engine,
        token: _token,
        adminToken: 'admin',
        port: 0,
      );
      http = HttpClient();
      await addBlocks();
    });

    tearDown(() async {
      http.close(force: true);
      await api.close();
    });

    Future<(int, JsonMap)> call(
      String method,
      String path, {
      Object? body,
      Map<String, String> headers = const {},
    }) async {
      final request = await http.openUrl(
        method,
        Uri.parse('http://127.0.0.1:${api.port}/v1/$path'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      headers.forEach(request.headers.set);
      if (body != null) request.write(body is String ? body : jsonEncode(body));
      final response = await request.close();
      final text = await utf8.decodeStream(response);
      return (response.statusCode, jsonDecode(text) as JsonMap);
    }

    test('an export imports into another engine', () async {
      final (status, bundle) = await call('GET', 'export/blocks');
      expect(status, HttpStatus.ok);

      final other = await EngineHarness.create();
      addTearDown(other.dispose);
      final result = await other.engine.importBlocks(
        BlockImportRequest.fromJson({'bundle': bundle}),
      );

      expect(result.addedCount, 2);
      expect(other.engine.exportBlocks(), h.engine.exportBlocks());
      expect(other.engine.state.blocks.any((b) => b.isLocked), isFalse);
    });

    test('the import answers one item per block', () async {
      final body = request([exported('YouTube'), exported('A')]).toJson();
      final (status, json) = await call('POST', 'import/blocks', body: body);

      expect(status, HttpStatus.ok);
      expect(json, {
        'dryRun': false,
        'blocks': [
          {
            'name': 'YouTube',
            'action': 'renamed',
            'blockId': 'youtube-2',
            'blockName': 'YouTube (2)',
          },
          {'name': 'A', 'action': 'added', 'blockId': 'a', 'blockName': 'A'},
        ],
      });
    });

    test('asks for the token, refuses web pages and other methods', () async {
      final before = h.engine.state.encode();
      for (final (method, path) in [
        ('GET', 'export/blocks'),
        ('POST', 'import/blocks'),
      ]) {
        final body = method == 'POST'
            ? request([exported('A')]).toJson()
            : null;
        for (final (headers, expected) in [
          ({'Authorization': 'Bearer nope'}, HttpStatus.unauthorized),
          ({'Origin': 'https://evil.example'}, HttpStatus.forbidden),
          ({'Host': 'evil.example:${api.port}'}, HttpStatus.forbidden),
        ]) {
          final (status, _) = await call(
            method,
            path,
            body: body,
            headers: headers,
          );
          expect(status, expected, reason: '$path $headers');
        }
        final (status, _) = await call('PUT', path);
        expect(status, HttpStatus.methodNotAllowed);
      }
      expect(h.engine.state.encode(), before);
    });

    test('a bad file is 400, a limit is 409, and nothing changes', () async {
      final before = h.engine.state.encode();
      final block = exported('A').toJson();
      JsonMap bundle(JsonMap changes, {int version = 1}) => {
        'bundle': {
          'format': 'verroudns-blocks',
          'schemaVersion': version,
          'blocks': [
            block,
            {...block, ...changes},
          ],
        },
      };
      final deep = '${'[' * 100000}${']' * 100000}';

      for (final (body, status, code) in <(Object, int, String)>[
        ('{', 400, ErrorCodes.badRequest),
        (deep, 400, ErrorCodes.badRequest),
        ('{"bundle": $deep}', 400, ErrorCodes.invalidImportFile),
        (<String, Object?>{}, 400, ErrorCodes.invalidImportFile),
        (bundle({'lock': null}), 400, ErrorCodes.invalidImportLock),
        (bundle({}, version: 2), 400, ErrorCodes.invalidImportVersion),
        (bundle({'name': ''}), 400, ErrorCodes.invalidBlockName),
        (
          bundle({
            'domains': ['pas un domaine'],
          }),
          400,
          ErrorCodes.invalidDomain,
        ),
        (
          request([for (var i = 0; i < kMaxBlocks; i++) exported('B$i')])
              .toJson(),
          409,
          ErrorCodes.tooManyBlocks,
        ),
      ]) {
        final (got, json) = await call('POST', 'import/blocks', body: body);
        final error = ApiError.fromJson(json);

        expect((got, error.code), (status, code));
        expect(error.message, isNotEmpty);
      }
      expect(h.engine.state.encode(), before);
    });

    test(
      'accepts a file larger than the other requests, with a limit',
      () async {
        // The same long domains in a few blocks.
        final label = 'x' * 60;
        final domains = [
          for (var i = 0; i < 4990; i++) 'd$i.$label.$label.example.com',
        ];
        final body = jsonEncode(
          request([
            for (var i = 0; i < 5; i++) exported('B$i', domains: domains),
          ]).toJson(),
        );
        expect(body.length, greaterThan(2 << 20));

        final (status, _) = await call('POST', 'import/blocks', body: body);
        expect(status, HttpStatus.ok);

        // The server answers, then closes without reading the rest: the client
        // sees the refusal, or only the closed connection.
        final before = h.engine.state.encode();
        try {
          final (tooLarge, json) = await call(
            'POST',
            'import/blocks',
            body: body.padRight(kMaxImportBytes + 2048),
          );
          expect(tooLarge, HttpStatus.badRequest);
          expect(ApiError.fromJson(json).code, ErrorCodes.invalidImportFile);
        } on IOException {
          // Refused all the same: checked below.
        }
        expect(h.engine.state.encode(), before);
      },
    );

    test(
      'many blocks of the same domains are refused, not worked on',
      () async {
        final domains = [
          for (var i = 0; i < 5000; i++) '${i.toRadixString(36)}.c',
        ];
        final before = h.engine.state.encode();

        final (status, json) = await call(
          'POST',
          'import/blocks',
          body: jsonEncode(
            request([
              for (var i = 0; i < 80; i++) exported('B$i', domains: domains),
            ]).toJson(),
          ),
        );

        expect(status, HttpStatus.conflict);
        expect(ApiError.fromJson(json).code, ErrorCodes.tooManyDomains);
        expect(h.engine.state.encode(), before);
      },
    );

    test('a block may still be called « export » or « import »', () async {
      for (final id in ['export', 'import']) {
        await h.engine.createBlock(CreateBlockRequest(id: id, name: id));
        final (status, json) = await call('GET', 'blocks/$id');

        expect(status, HttpStatus.ok);
        expect(json['id'], id);
      }
    });
  });

  group('CLI', () {
    late ApiServer api;

    setUp(() async {
      h = await EngineHarness.create();
      api = await ApiServer.bind(
        engine: h.engine,
        token: _token,
        adminToken: 'admin',
        port: 0,
      );
      h.paths.clientToken.writeAsStringSync(_token);
      await addBlocks();
    });

    tearDown(() => api.close());

    Future<(int, String, String)> cli(
      List<String> args, {
      List<int> input = const [],
    }) async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await runCli(
        ['--data-dir', h.dir.path, '--port', '${api.port}', 'block', ...args],
        out: out,
        err: err,
        environment: const {},
        input: Stream.value(input),
      );
      return (code, out.toString(), err.toString());
    }

    String path(String name) => '${h.dir.path}${Platform.pathSeparator}$name';

    test('export writes the file, or prints only the JSON', () async {
      final target = path('blocs.json');
      final (code, out, err) = await cli(['export', target]);

      expect(code, 0, reason: err);
      expect(out, contains('2 bloc(s) exporté(s)'));
      expect(out, contains('verrous'));
      final text = File(target).readAsStringSync();
      expect(BlockExportBundle.parse(text), h.engine.exportBlocks());
      for (final args in [
        ['export'],
        ['export', '-'],
      ]) {
        expect(await cli(args), (0, text, ''));
      }
    });

    test('export of a state over the limits works, with a warning', () async {
      await api.close();
      await h.dispose();
      h = await EngineHarness.create(
        state: EngineState(
          blocks: [
            for (var i = 0; i <= kMaxBlocks; i++)
              Block(
                id: 'b$i',
                name: 'B$i',
                domains: const ['x.com'],
                schedule: const AlwaysSchedule(),
                enabled: true,
              ),
          ],
        ),
      );
      api = await ApiServer.bind(
        engine: h.engine,
        token: _token,
        adminToken: 'admin',
        port: 0,
      );
      h.paths.clientToken.writeAsStringSync(_token);

      final (code, out, err) = await cli(['export']);

      expect(code, 0, reason: err);
      expect(out, h.engine.exportBlocks().encode());
      expect(err, contains('ne pourra pas être importé tel quel'));
      expect(err, contains('Trop de blocs'));
    });

    test('export never replaces a file without --force', () async {
      final target = path('blocs.json');
      File(target).writeAsStringSync('ancienne sauvegarde');

      final (code, _, err) = await cli(['export', target]);
      expect(code, 74);
      expect(err, contains('--force'));
      expect(File(target).readAsStringSync(), 'ancienne sauvegarde');

      expect((await cli(['export', target, '--force'])).$1, 0);
      expect(File(target).readAsStringSync(), contains('YouTube'));
      expect((await cli(['export', path('absent/x.json')])).$1, 74);
      // A folder cannot be replaced; no temporary file is left anywhere.
      Directory(path('dossier')).createSync();
      expect((await cli(['export', path('dossier'), '--force'])).$1, 74);
      expect(
        h.dir.listSync().where((f) => f.path.endsWith('.$pid.tmp')),
        isEmpty,
      );
    });

    test('export --force follows a link', () async {
      final target = path('vrai.json');
      File(target).writeAsStringSync('ancienne sauvegarde');
      Link(path('lien.json')).createSync(target);

      expect((await cli(['export', path('lien.json'), '--force'])).$1, 0);
      expect(File(target).readAsStringSync(), contains('YouTube'));
      expect(FileSystemEntity.isLinkSync(path('lien.json')), isTrue);
    }, testOn: '!windows');

    test('import shows a dry run, then adds, then finds nothing new', () async {
      final target = path('in.json');
      File(target).writeAsStringSync(
        BlockExportBundle([
          exported('Actualités', domains: ['news.com']),
          exported('YouTube', domains: ['youtu.be'], enabled: false),
          exported('youtube', domains: ['youtube.com'], enabled: false),
        ]).encode(),
      );
      final before = h.engine.state.encode();

      var (code, out, err) = await cli(['import', target, '--dry-run']);
      expect(code, 0, reason: err);
      expect(out, contains('Simulation'));
      expect(out, contains('« Actualités » : ajouté (actualit-s)'));
      expect(out, contains('ajouté sous le nom « YouTube (2) »'));
      expect(out, contains('désactivé'));
      expect(h.engine.state.encode(), before);

      (code, out, err) = await cli(['import', target]);
      expect(code, 0, reason: err);
      expect(out, isNot(contains('Simulation')));
      expect(out, contains('jamais verrouillé'));
      expect(h.engine.state.blocks, hasLength(greaterThan(3)));

      (code, out, err) = await cli([
        'import',
        '-',
      ], input: File(target).readAsBytesSync());
      expect(code, 0, reason: err);
      expect(out, contains('0 bloc(s) ajouté(s), 3 déjà présent(s)'));
    });

    test('import explains what it refuses', () async {
      final before = h.engine.state.encode();
      for (final (input, code) in [
        ('pas du JSON', ErrorCodes.invalidImportFile),
        (h.engine.state.encode(), ErrorCodes.invalidImportFile),
        (
          BlockExportBundle([exported('A')])
              .encode()
              .replaceFirst('"enabled"', '"lock": {}, "enabled"'),
          ErrorCodes.invalidImportLock,
        ),
        (' ' * (kMaxImportBytes + 1), ErrorCodes.invalidImportFile),
      ]) {
        final (exitCode, out, err) = await cli([
          'import',
          '-',
        ], input: utf8.encode(input));

        expect(exitCode, isNot(0));
        expect(out, isEmpty);
        expect(err, contains('Refusé [$code]'));
      }
      expect((await cli(['import', path('absent.json')])).$1, 74);
      expect((await cli(['import'])).$1, exitUsage);
      expect((await cli(['export', 'a', 'b'])).$1, exitUsage);
      expect(h.engine.state.encode(), before);
    });

    test('a refusal of the engine is reported', () async {
      final (code, _, err) = await cli(
        ['import', '-'],
        input: utf8.encode(
          BlockExportBundle([
            for (var i = 0; i < kMaxBlocks; i++) exported('B$i'),
          ]).encode(),
        ),
      );

      expect(code, exitRefused);
      expect(err, contains(ErrorCodes.tooManyBlocks));
    });
  });
}
