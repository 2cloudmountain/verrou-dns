// The app's system test (checklist `docs/checklists/app.md`, part D), in one
// command, on Windows or macOS:
//
//   dart run tool/app_e2e.dart            # builds the dev engine first
//   dart run tool/app_e2e.dart --no-build # reuses build/verroudns-dev
//
// It opens the real app (dev build) in a window and drives it against a real
// engine in DryRun, on a throwaway data folder and free ports: nothing is
// changed on the system, and the dev data folder is not touched. Do not use
// the mouse or keyboard while it runs (about 6 min).
//
// NEXTDNS_API_KEY (optional): also checks saving the key (D1). The dev
// engine then uses the NextDNS profile "VerrouDNS-dev", like `setup`.
//
// Report: build/app-e2e/DERNIER.txt (and moteur.log for the engine).
import 'dart:convert';
import 'dart:io';

import 'src/flutter_sdk.dart';

Future<void> main(List<String> args) async {
  exitCode = await _run(args);
}

Future<int> _run(List<String> args) async {
  final unknown = args.where((a) => a != '--no-build').toList();
  if (unknown.isNotEmpty) {
    stderr.writeln(
      'Option inconnue : ${unknown.join(' ')}\n'
      'Utilisation : dart run tool/app_e2e.dart [--no-build]',
    );
    return 64;
  }
  final String device;
  if (Platform.isWindows) {
    device = 'windows';
  } else if (Platform.isMacOS) {
    device = 'macos';
  } else {
    stderr.writeln('Essai de l’app : Windows ou macOS seulement.');
    return 1;
  }

  final sep = Platform.pathSeparator;
  final root = File.fromUri(Platform.script).parent.parent.path;
  final engine = [
    root,
    'build',
    'verroudns-dev${Platform.isWindows ? '.exe' : ''}',
  ].join(sep);
  final reports = Directory([root, 'build', 'app-e2e'].join(sep))
    ..createSync(recursive: true);
  final flutter = flutterExecutable();

  if (!args.contains('--no-build')) {
    stdout.writeln('=== Build dev du moteur ===');
    final build = await Process.start(
      Platform.resolvedExecutable,
      ['run', 'tool/build.dart', 'dev'],
      workingDirectory: root,
      mode: ProcessStartMode.inheritStdio,
    );
    if (await build.exitCode != 0) {
      stderr.writeln('\nÉCHEC : build du moteur.');
      return 1;
    }
  }
  if (!File(engine).existsSync()) {
    stderr.writeln('Moteur introuvable : $engine (lancer sans --no-build).');
    return 1;
  }

  final hasKey = (Platform.environment['NEXTDNS_API_KEY'] ?? '').isNotEmpty;
  stdout
    ..writeln('\n=== Essai de l’app ($device) ===')
    ..writeln(
      hasKey
          ? 'Clé NextDNS : fournie (NEXTDNS_API_KEY), D1 complet.'
          : 'Clé NextDNS : absente, l’enregistrement de la clé est sauté.',
    )
    ..writeln(
      'Une fenêtre VerrouDNS va s’ouvrir : ne pas toucher à la souris ni au '
      'clavier pendant l’essai (environ 6 min).\n',
    );

  final started = DateTime.now();
  final report = File('${reports.path}${sep}DERNIER.txt').openWrite()
    ..writeln('Essai de l’app VerrouDNS ($device), $started');
  final test = await Process.start(
    flutter,
    [
      '--suppress-analytics',
      'test',
      'integration_test/app_flow_test.dart',
      '-d',
      device,
      '--dart-define=VERROU_DEV=true',
      '--dart-define=VERROU_E2E_ENGINE=$engine',
      '--dart-define=VERROU_E2E_REPORT_DIR=${reports.path}',
    ],
    workingDirectory: [root, 'app'].join(sep),
    // flutter.bat needs a shell on Windows.
    runInShell: Platform.isWindows,
  );
  for (final (stream, sink) in [(test.stdout, stdout), (test.stderr, stderr)]) {
    stream.transform(const Utf8Decoder(allowMalformed: true)).listen((text) {
      sink.write(text);
      report.write(text);
    });
  }
  final code = await test.exitCode;
  final minutes = DateTime.now().difference(started).inSeconds / 60;
  final verdict = code == 0
      ? '✅ Tout est conforme (${minutes.toStringAsFixed(1)} min).'
      : '❌ ÉCHEC (code $code) : voir ci-dessus, '
            'et ${reports.path}${sep}moteur.log.';
  report.writeln('\n$verdict');
  await report.close();

  stdout
    ..writeln('\n$verdict')
    ..writeln('Rapport : ${reports.path}${sep}DERNIER.txt')
    ..writeln(
      '\nReste à faire à la main (checklist app.md) : l’icône et son menu '
      '(E), une seule instance (F), le lancement à l’ouverture de session '
      '(G), le glisser-déposer depuis une autre app et un défi texte réussi '
      '(D4), la lisibilité de l’image et des textes.',
    );
  return code == 0 ? 0 : 1;
}
