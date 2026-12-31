import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/desktop/block_files.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  late FakeApi api;
  late FakeEvents events;
  late FakeBlockFiles files;

  setUp(() {
    api = FakeApi();
    events = FakeEvents();
    files = FakeBlockFiles();
  });

  final youtube = testBlock();
  final reddit = testBlock(
    id: 'reddit',
    name: 'Reddit',
    domains: ['reddit.com'],
    enabled: false,
  );

  String exportOf(List<Block> blocks) =>
      BlockExportBundle.fromBlocks(blocks).encode();

  Finder byKey(String key) => find.byKey(ValueKey(key));

  /// The error or information of the dialog.
  final notice = find.descendant(
    of: find.byType(AlertDialog),
    matching: find.byType(Notice),
  );

  /// The button of [key] can be pressed.
  bool enabled(WidgetTester tester, String key) =>
      tester.widget<ButtonStyleButton>(byKey(key)).enabled;

  Future<void> press(WidgetTester tester, String key) async {
    await tester.tap(byKey(key));
    await tester.pumpAndSettle();
  }

  /// Opens the page of the blocks, then the dialog behind [button].
  Future<void> openDialog(WidgetTester tester, String button) async {
    await pumpApp(tester, api: api, events: events, blockFiles: files);
    await goTo(tester, 'Blocs');
    await press(tester, button);
    expect(find.byType(AlertDialog), findsOne);
  }

  Future<void> paste(WidgetTester tester, String text) async {
    await tester.enterText(byKey('import-text'), text);
    await tester.pump();
    await press(tester, 'import-preview');
  }

  group('page', () {
    testWidgets('a degraded engine disables both buttons', (tester) async {
      api.currentStatus = engineStatus(mode: EngineMode.degraded);
      await pumpApp(tester, api: api, events: events);
      await goTo(tester, 'Blocs');

      expect(enabled(tester, 'export-blocks'), isFalse);
      expect(enabled(tester, 'import-blocks'), isFalse);
    });

    testWidgets('everything fits in the smallest window, text x2', (
      tester,
    ) async {
      api.currentBlocks = [view(youtube)];
      files.opened = utf8.encode(exportOf([youtube, reddit]));
      await pumpApp(tester, api: api, events: events, blockFiles: files);
      tester.view.physicalSize = const Size(640, 480);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await goTo(tester, 'Blocs');
      expect(tester.takeException(), isNull);

      await press(tester, 'export-blocks');
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Fermer'));
      await tester.pumpAndSettle();

      await press(tester, 'import-blocks');
      expect(tester.takeException(), isNull);
      await tester.dragUntilVisible(
        byKey('import-file'),
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(ListView),
        ),
        const Offset(0, -40),
      );
      await tester.pumpAndSettle();
      await press(tester, 'import-file');
      expect(byKey('import-confirm'), findsOne);
      expect(tester.takeException(), isNull);
      await press(tester, 'import-confirm');
      expect(find.text('Import terminé'), findsOne);
      expect(tester.takeException(), isNull);
    });
  });

  group('export', () {
    /// What the app copied, or the failure of the clipboard.
    String? copied;
    PlatformException? clipboardError;

    setUp(() {
      copied = null;
      clipboardError = null;
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method != 'Clipboard.setData') return null;
            if (clipboardError case final error?) throw error;
            copied =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
            return null;
          });
    });

    tearDown(
      () => TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    testWidgets('copies the blocks, and says the locks are left out', (
      tester,
    ) async {
      final locked = testBlock(
        lock: lockUntil(engineNow.add(const Duration(hours: 2))),
      );
      api.currentBlocks = [view(locked), view(reddit)];
      await openDialog(tester, 'export-blocks');

      expect(find.textContaining('2 blocs à exporter'), findsOne);
      expect(
        find.text(
          'Les verrous, leurs mots de passe et les démarrages programmés ne '
          'sont pas exportés.',
        ),
        findsOne,
      );
      await press(tester, 'export-copy');

      expect(find.text('Copié dans le presse-papiers.'), findsOne);
      expect(copied, exportOf([youtube, reddit]));
    });

    testWidgets('a clipboard held by another program is said', (tester) async {
      clipboardError = PlatformException(code: 'x', message: 'occupé');
      api.currentBlocks = [view(youtube)];
      await openDialog(tester, 'export-blocks');
      await press(tester, 'export-copy');

      expect(find.textContaining('occupé'), findsOne);
      expect(find.textContaining('Copié'), findsNothing);
    });

    testWidgets('saves the file under the suggested name', (tester) async {
      api.currentBlocks = [view(youtube)];
      await openDialog(tester, 'export-blocks');
      await press(tester, 'export-save');

      expect(files.saved.single.suggestedName, 'verroudns-blocs.json');
      expect(files.saved.single.content, exportOf([youtube]));
      expect(find.text('Enregistré : /tmp/blocs.json'), findsOne);
    });

    testWidgets('an export that could not be imported back is said, and '
        'can be saved', (tester) async {
      api.currentBlocks = [
        for (var i = 0; i <= kMaxBlocks; i++) view(testBlock(id: 'b$i')),
      ];
      await openDialog(tester, 'export-blocks');

      expect(
        find.textContaining('ne pourra pas être importé tel quel'),
        findsOne,
      );
      await press(tester, 'export-save');
      expect(files.saved, hasLength(1));
    });

    testWidgets('a cancelled save says nothing', (tester) async {
      files.savePath = null;
      api.currentBlocks = [view(youtube)];
      await openDialog(tester, 'export-blocks');
      await press(tester, 'export-save');

      expect(find.textContaining('Enregistré :'), findsNothing);
      expect(enabled(tester, 'export-save'), isTrue);
    });

    testWidgets('a failed save is said, and can be tried again', (
      tester,
    ) async {
      files.error = BlockFilesException('Disque plein.');
      api.currentBlocks = [view(youtube)];
      await openDialog(tester, 'export-blocks');
      await press(tester, 'export-save');
      expect(find.text('Disque plein.'), findsOne);

      files.error = null;
      await press(tester, 'export-save');
      expect(find.text('Disque plein.'), findsNothing);
      expect(files.saved, hasLength(1));
    });

    testWidgets('a refusal of the engine is said, with nothing to save', (
      tester,
    ) async {
      api.nextError = ApiException(
        409,
        ApiError(ErrorCodes.stateUnreadable, 'État illisible.'),
      );
      await openDialog(tester, 'export-blocks');

      expect(find.text('État illisible.'), findsOne);
      expect(byKey('export-save'), findsNothing);
      expect(byKey('export-copy'), findsNothing);
    });

    testWidgets('without any block, there is nothing to export', (
      tester,
    ) async {
      await openDialog(tester, 'export-blocks');

      expect(find.textContaining('rien à exporter'), findsOne);
      expect(byKey('export-save'), findsNothing);
      expect(byKey('export-copy'), findsNothing);
    });
  });

  group('import', () {
    testWidgets('a file is previewed, then imported on confirmation', (
      tester,
    ) async {
      files.opened = utf8.encode(exportOf([youtube, reddit]));
      await openDialog(tester, 'import-blocks');
      await press(tester, 'import-file');

      expect(find.text('2 blocs à ajouter'), findsOne);
      expect(find.textContaining('leurs verrous ne changent pas'), findsOne);
      expect(
        find.text('Ajouté\n1 domaine · Toujours actif · désactivé'),
        findsOne,
      );
      expect(api.imports.single.dryRun, isTrue);
      expect(api.currentBlocks, isEmpty);

      // What will be blocked can be read.
      expect(find.text('reddit.com'), findsNothing);
      await tester.tap(find.text('Reddit'));
      await tester.pumpAndSettle();
      expect(find.text('reddit.com'), findsOne);

      expect(find.text('Importer 2 blocs'), findsOne);
      await press(tester, 'import-confirm');

      expect(api.imports, hasLength(2));
      expect(api.imports.last.dryRun, isFalse);
      expect(api.imports.last.bundle, same(api.imports.first.bundle));
      expect(find.text('2 blocs ajoutés, sans verrou :'), findsOne);
      expect(find.text('• Reddit'), findsOne);

      await tester.tap(find.text('Fermer'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      // The page was refreshed.
      expect(find.text('Reddit'), findsOne);
    });

    testWidgets('a pasted text: renamed and skipped blocks are said', (
      tester,
    ) async {
      api.currentBlocks = [view(youtube), view(reddit)];
      final other = testBlock(domains: ['youtu.be']);
      await openDialog(tester, 'import-blocks');
      expect(enabled(tester, 'import-preview'), isFalse);
      await paste(tester, exportOf([other, reddit]));

      expect(find.text('1 bloc à ajouter, 1 déjà présent'), findsOne);
      expect(
        find.textContaining(
          'Ajouté sous le nom « YouTube (2) » car un autre bloc porte ce nom',
        ),
        findsOne,
      );
      expect(find.textContaining('Déjà présent, ignoré'), findsOne);
      expect(find.text('Importer 1 bloc'), findsOne);

      await press(tester, 'import-confirm');
      expect(find.text('• YouTube (2)'), findsOne);
      expect(find.text('1 bloc déjà présent, ignoré.'), findsOne);
    });

    testWidgets('nothing to add: cannot be confirmed', (tester) async {
      api.currentBlocks = [view(youtube)];
      await openDialog(tester, 'import-blocks');
      await paste(tester, exportOf([youtube]));

      expect(find.textContaining('Rien à ajouter'), findsOne);
      expect(enabled(tester, 'import-confirm'), isFalse);

      await press(tester, 'import-back');
      await paste(tester, exportOf([]));
      expect(find.textContaining('ne contient aucun bloc'), findsOne);
      expect(enabled(tester, 'import-confirm'), isFalse);
    });

    testWidgets('an unknown outcome is shown as such, without a crash', (
      tester,
    ) async {
      api.importAnswer = BlockImportResult(const [
        BlockImportItem(
          name: 'YouTube',
          action: BlockImportAction.unknown,
          blockId: 'youtube',
          blockName: 'YouTube',
        ),
      ], dryRun: true);
      await openDialog(tester, 'import-blocks');
      // One more block than answers.
      await paste(tester, exportOf([youtube, reddit]));

      expect(find.textContaining('Résultat non reconnu'), findsNWidgets(2));
      expect(find.text('Rien à ajouter.'), findsOne);
      expect(enabled(tester, 'import-confirm'), isFalse);
    });

    testWidgets('an unusable text is refused before the engine, and can be '
        'corrected', (tester) async {
      final lock = jsonDecode(exportOf([youtube])) as Map<String, Object?>;
      ((lock['blocks']! as List<Object?>).first!
              as Map<String, Object?>)['lock'] =
          <String, Object?>{};
      final newer = jsonDecode(exportOf([youtube])) as Map<String, Object?>;
      newer['schemaVersion'] = 2;
      await openDialog(tester, 'import-blocks');

      for (final (text, message) in [
        ('{"format":', 'JSON lisible'),
        ('{}', 'n’est pas un export'),
        (jsonEncode(lock), 'ne crée ni ne change jamais de verrou'),
        (jsonEncode(newer), 'version plus récente'),
        // Deeply nested: never a stack overflow.
        ('${'{"a":' * 100000}1${'}' * 100000}', 'n’est pas un export'),
        (
          '{"format":"verroudns-blocks","schemaVersion":1,"blocks":[{"name":'
              '"a","domains":[${'[' * 100000}${']' * 100000}]}]}',
          'contenu invalide',
        ),
      ]) {
        await paste(tester, text);
        expect(find.textContaining(message), findsWidgets);
        expect(notice, findsOne);
        expect(byKey('import-confirm'), findsNothing);
      }
      expect(api.imports, isEmpty);

      await tester.enterText(byKey('import-text'), 'x');
      await tester.pump();
      expect(notice, findsNothing);
      await paste(tester, exportOf([youtube]));
      expect(find.text('Importer 1 bloc'), findsOne);
    });

    testWidgets('going back to the text drops the preview: only what was '
        'previewed is imported', (tester) async {
      await openDialog(tester, 'import-blocks');
      await paste(tester, exportOf([youtube]));
      // The text cannot change under the preview.
      expect(byKey('import-text'), findsNothing);

      await press(tester, 'import-back');
      expect(byKey('import-confirm'), findsNothing);
      expect(find.textContaining('youtube.com'), findsOne);

      await paste(tester, exportOf([reddit]));
      await press(tester, 'import-confirm');
      expect(
        [for (final r in api.imports) (r.bundle.blocks.single.name, r.dryRun)],
        [('YouTube', true), ('Reddit', true), ('Reddit', false)],
      );
    });

    testWidgets('a refusal of the engine is said at the preview and at the '
        'import', (tester) async {
      final refusal = ApiException(
        409,
        ApiError(ErrorCodes.tooManyBlocks, 'Trop de blocs : 200 au plus.'),
      );
      api.nextError = refusal;
      await openDialog(tester, 'import-blocks');
      await paste(tester, exportOf([youtube]));
      expect(find.text('Trop de blocs : 200 au plus.'), findsOne);
      expect(byKey('import-confirm'), findsNothing);

      await press(tester, 'import-preview');
      api.nextError = refusal;
      await press(tester, 'import-confirm');
      expect(find.text('Trop de blocs : 200 au plus.'), findsOne);
      expect(find.text('Import terminé'), findsNothing);

      await press(tester, 'import-confirm');
      expect(find.text('Import terminé'), findsOne);
    });

    testWidgets('a double click imports once, and the dialog waits for the '
        'outcome', (tester) async {
      await openDialog(tester, 'import-blocks');
      await paste(tester, exportOf([youtube]));
      api.importGate = Completer();
      await tester.tap(byKey('import-confirm'));
      await tester.tap(byKey('import-confirm'));
      await tester.pump();

      expect(enabled(tester, 'import-confirm'), isFalse);
      expect(enabled(tester, 'import-back'), isFalse);
      await tester.tap(find.text('Annuler'));
      await tester.pump();
      expect(find.byType(AlertDialog), findsOne);

      api.importGate!.complete();
      await tester.pumpAndSettle();
      expect(api.imports.where((r) => !r.dryRun), hasLength(1));
      expect(find.text('Import terminé'), findsOne);
    });

    testWidgets('closing during the preview is harmless', (tester) async {
      await openDialog(tester, 'import-blocks');
      await tester.enterText(byKey('import-text'), exportOf([youtube]));
      await tester.pump();
      api.importGate = Completer();
      await tester.tap(byKey('import-preview'));
      await tester.pump();
      await tester.tap(find.text('Annuler'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      api.importGate!.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(api.imports.single.dryRun, isTrue);
    });

    testWidgets('a cancelled choice changes nothing; an unreadable or too '
        'large file is said', (tester) async {
      await openDialog(tester, 'import-blocks');
      await press(tester, 'import-file');
      expect(notice, findsNothing);
      expect(byKey('import-text'), findsOne);

      files.error = BlockFilesException('Accès refusé.');
      await press(tester, 'import-file');
      expect(find.text('Accès refusé.'), findsOne);

      files.error = importTooLarge();
      await press(tester, 'import-file');
      expect(find.textContaining('4 Mo au plus'), findsOne);
      expect(api.imports, isEmpty);
    });

    testWidgets('a long list scrolls', (tester) async {
      files.opened = utf8.encode(
        exportOf([
          for (var i = 0; i < 150; i++)
            testBlock(id: 'b$i', name: 'Bloc $i', domains: ['site$i.com']),
        ]),
      );
      await openDialog(tester, 'import-blocks');
      tester.view.physicalSize = const Size(800, 600);
      await tester.pumpAndSettle();
      await press(tester, 'import-file');
      expect(tester.takeException(), isNull);
      expect(find.text('Bloc 149'), findsNothing);

      await tester.scrollUntilVisible(
        find.text('Bloc 149'),
        400,
        scrollable: find
            .descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(Scrollable),
            )
            .first,
        maxScrolls: 200,
      );
      expect(find.text('Bloc 149'), findsOne);
      expect(find.text('Importer 150 blocs'), findsOne);
      expect(tester.takeException(), isNull);
    });
  });

  group('NativeBlockFiles', () {
    late Directory directory;

    setUp(() => directory = Directory.systemTemp.createTempSync('verrou-app'));
    tearDown(() => directory.deleteSync(recursive: true));

    String path(String name) =>
        '${directory.path}${Platform.pathSeparator}$name';

    NativeBlockFiles opening(String name) =>
        NativeBlockFiles(pickFile: () async => XFile(path(name)));
    NativeBlockFiles saving(String name) =>
        NativeBlockFiles(pickSavePath: (_) async => path(name));

    Matcher fails(String message) => throwsA(
      isA<BlockFilesException>().having(
        (e) => e.message,
        'message',
        contains(message),
      ),
    );

    test('writes UTF-8 where the user chose, and reads it back', () async {
      final saved = await saving('a.json').save('x.json', 'é « ’ »');

      expect(saved, path('a.json'));
      expect(File(saved!).readAsBytesSync(), utf8.encode('é « ’ »'));
      expect(await opening('a.json').open(), utf8.encode('é « ’ »'));
    });

    test('adds the missing extension, but never over another file', () async {
      expect(await saving('a').save('x.json', '1'), path('a.json'));
      await expectLater(saving('a').save('x.json', '2'), fails('existe déjà'));
      expect(File(path('a.json')).readAsStringSync(), '1');
    });

    test('a failure keeps the previous file and leaves nothing else', () async {
      final target = File(path('a.json'))..writeAsStringSync('old');
      // The write fails half way, as on a full disk.
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          saving('a.json').save('x.json', 'new'),
          fails('Disque plein'),
        );
      }, _FullDisk());

      expect(target.readAsStringSync(), 'old');
      expect(directory.listSync(), hasLength(1));
    });

    test('replaces a file, through a link too', () async {
      File(path('real.json')).writeAsStringSync('old');
      Link(path('a.json')).createSync(path('real.json'));
      await saving('a.json').save('x.json', 'new');

      expect(File(path('real.json')).readAsStringSync(), 'new');
      expect(FileSystemEntity.isLinkSync(path('a.json')), isTrue);
      expect(directory.listSync(), hasLength(2));
    }, skip: Platform.isWindows ? 'links need rights there' : false);

    test('a cancelled panel gives null', () async {
      final files = NativeBlockFiles(
        pickFile: () async => null,
        pickSavePath: (_) async => null,
      );
      expect(await files.open(), isNull);
      expect(await files.save('x.json', ''), isNull);
    });

    test('failures of the disk and of the panel are in French', () async {
      await expectLater(
        opening('missing.json').open(),
        fails('Impossible de lire le fichier'),
      );
      await expectLater(
        saving('missing/a.json').save('x.json', ''),
        fails('Impossible d’enregistrer le fichier'),
      );
      await expectLater(
        NativeBlockFiles(
          pickFile: () async => throw PlatformException(code: 'panel'),
        ).open(),
        fails('panel'),
      );
    });

    test('a too large file is refused without being read', () async {
      File(path('big.json')).openSync(mode: FileMode.write)
        ..truncateSync(kMaxImportBytes + 1)
        ..closeSync();
      await expectLater(
        opening('big.json').open(),
        throwsA(
          isA<RuleViolationException>().having(
            (e) => e.violations.single.message,
            'message',
            contains('trop gros'),
          ),
        ),
      );
    });
  });
}

/// Files whose writes stop half way.
final class _FullDisk extends IOOverrides {
  @override
  File createFile(String path) => _FullDiskFile(super.createFile(path));
}

final class _FullDiskFile extends Fake implements File {
  _FullDiskFile(this._file);

  final File _file;

  @override
  String get path => _file.path;

  @override
  bool existsSync() => _file.existsSync();

  @override
  Future<String> resolveSymbolicLinks() => _file.resolveSymbolicLinks();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => _file.delete();

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await _file.writeAsString(contents.substring(0, 1));
    throw FileSystemException('Disque plein', path);
  }
}
