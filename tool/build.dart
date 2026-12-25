// Builds the `verroudns` executable for the current machine (Windows or macOS).
//
//   dart run tool/build.dart dev [--build=<n>]
//   dart run tool/build.dart final --owner-approved [--build=<n>]
//
// With --build, the number is compiled in (`kVerrouBuild`) and a signed
// release for `verroudns update` is written to build/release-<mode>
// (daemon/tool/release.dart, decision 018).
//
// Dart AOT cannot cross-compile to Windows/macOS: run it on each machine.
// A final build is refused without `--owner-approved` (see CLAUDE.md, rule 2).
import 'dart:io';

const _usage = '''
Utilisation :
  dart run tool/build.dart dev [--build=<n>]
  dart run tool/build.dart final --owner-approved [--build=<n>]

  dev    build de développement (-DVERROU_DEV=true) -> build/verroudns-dev
  final  build final -> build/verroudns
         Exige --owner-approved : uniquement avec l'accord explicite
         du propriétaire.
  --build=<n>  numéro de build (entier croissant) : prépare aussi une
         version signée dans build/release-<mode>, pour
         « verroudns update ». La clé du build final est demandée.
         Sans lui, un build final ne peut pas servir de mise à jour.

  Un build final exige un dépôt sans modification non commitée.''';

Future<void> main(List<String> args) async {
  exitCode = await _build(args);
}

Future<int> _build(List<String> args) async {
  if (args.isEmpty || !{'dev', 'final'}.contains(args.first)) {
    stderr.writeln(_usage);
    return 64;
  }
  final dev = args.first == 'dev';
  final extra = args.skip(1).toSet();
  final buildArg = extra.where((a) => a.startsWith('--build=')).toList();
  extra.removeAll(buildArg);
  final buildNumber = buildArg.isEmpty
      ? null
      : int.tryParse(buildArg.last.substring('--build='.length));
  if (buildArg.isNotEmpty && (buildNumber == null || buildNumber < 0)) {
    stderr.writeln('--build : un entier positif.');
    return 64;
  }
  final allowed = dev ? <String>{} : {'--owner-approved'};
  final unknown = extra.difference(allowed);
  if (unknown.isNotEmpty) {
    stderr
      ..writeln('Option inconnue : ${unknown.join(', ')}')
      ..writeln(_usage);
    return 64;
  }
  if (!dev && !extra.contains('--owner-approved')) {
    stderr
      ..writeln('Build final refusé : il faut --owner-approved.')
      ..writeln(
        "Un build final n'a pas de coupe-circuit : à ne lancer qu'avec "
        "l'accord explicite du propriétaire.",
      );
    return 1;
  }

  if (!dev && buildNumber == null) {
    stderr.writeln(
      'Attention : sans --build=<n>, ce build a le numéro 0. Il peut servir '
      'à une première installation, jamais à une mise à jour.',
    );
  }

  final root = File.fromUri(Platform.script).parent.parent.path;
  final commit = await _git(root, ['rev-parse', '--short', 'HEAD']);
  final changes = await _git(root, ['status', '--porcelain']);
  final source = commit == null
      ? 'inconnu'
      : '$commit${changes == '' ? '' : ' + modifications non commitées'}';
  if (!dev && (commit == null || changes != '')) {
    stderr.writeln(
      'Build final refusé : le dépôt doit être sans modification non '
      'commitée, pour savoir ce qui est installé (commit : $source).',
    );
    return 1;
  }
  stdout.writeln('Commit : $source');
  final ext = Platform.isWindows ? '.exe' : '';
  final output = [
    root,
    'build',
    'verroudns${dev ? '-dev' : ''}$ext',
  ].join(Platform.pathSeparator);
  Directory(File(output).parent.path).createSync(recursive: true);

  final dart = Platform.resolvedExecutable;
  final compileArgs = [
    'compile',
    'exe',
    'daemon/bin/verroudns.dart',
    '-DVERROU_DEV=$dev',
    '-DVERROU_BUILD=${buildNumber ?? 0}',
    '-o',
    output,
  ];
  stdout.writeln('> dart ${compileArgs.join(' ')}');
  final compile = await Process.start(
    dart,
    compileArgs,
    workingDirectory: root,
    mode: ProcessStartMode.inheritStdio,
  );
  final compileCode = await compile.exitCode;
  if (compileCode != 0) {
    stderr.writeln('Échec de la compilation (code $compileCode).');
    return compileCode;
  }

  // Smoke test: the binary must report the expected build mode.
  final expectedMode = dev ? '(dev)' : '(final)';
  final version = await Process.run(output, ['version']);
  final line = (version.stdout as String).trim();
  if (version.exitCode != 0 || !line.endsWith(expectedMode)) {
    stderr
      ..writeln('Le binaire ne renvoie pas le mode attendu $expectedMode :')
      ..writeln(line)
      ..writeln(version.stderr);
    return 1;
  }
  if (Platform.isWindows && !await _copyWinsw(root)) return 1;
  if (dev && !await _buildE2e(root, dart, ext)) return 1;
  if (buildNumber != null) {
    final sign = await Process.start(
      dart,
      [
        'run',
        'daemon/tool/release.dart',
        'sign',
        '--mode=${dev ? 'dev' : 'final'}',
        '--binary=$output',
        '--build=$buildNumber',
      ],
      workingDirectory: root,
      mode: ProcessStartMode.inheritStdio,
    );
    if (await sign.exitCode != 0) {
      stderr.writeln('Échec de la signature de la version.');
      return 1;
    }
  }
  stdout
    ..writeln(line)
    ..writeln('OK : $output');
  return 0;
}

/// Output of a git command, `null` when it fails (no git, no repository).
Future<String?> _git(String root, List<String> args) async {
  try {
    final result = await Process.run('git', args, workingDirectory: root);
    return result.exitCode == 0 ? (result.stdout as String).trim() : null;
  } on ProcessException {
    return null;
  }
}

/// The system test (decision 012), next to the development binary.
Future<bool> _buildE2e(String root, String dart, String ext) async {
  final args = [
    'compile',
    'exe',
    'daemon/tool/e2e.dart',
    '-DVERROU_DEV=true',
    '-o',
    [root, 'build', 'verroudns-e2e$ext'].join(Platform.pathSeparator),
  ];
  stdout.writeln('> dart ${args.join(' ')}');
  final process = await Process.start(
    dart,
    args,
    workingDirectory: root,
    mode: ProcessStartMode.inheritStdio,
  );
  final code = await process.exitCode;
  if (code != 0) stderr.writeln('Échec de la compilation de l’essai système.');
  return code == 0;
}

/// SHA-256 of WinSW v2.12.0 (decision 007). Same value as `kWinswSha256`
/// in `daemon/lib/src/system/windows/winsw.dart`, which `install` checks.
const _winswSha256 =
    '05b82d46ad331cc16bdc00de5c6332c1ef818df8ceefcd49c726553209b3a0da';

/// Checks `third_party/winsw/WinSW-x64.exe` and copies it next to the
/// binary, where `install` looks for it (decision 007).
Future<bool> _copyWinsw(String root) async {
  final source = File('$root\\third_party\\winsw\\WinSW-x64.exe');
  if (!source.existsSync()) {
    stdout.writeln(
      'Note : ${source.path} absent : pas de WinSW à côté du binaire, '
      '« install » sera refusé (voir third_party/winsw/README.md).',
    );
    return true;
  }
  final hash = await Process.run('powershell.exe', [
    '-NoProfile',
    '-Command',
    '(Get-FileHash -Algorithm SHA256 -LiteralPath "${source.path}").Hash',
  ]);
  if ((hash.stdout as String).trim().toLowerCase() != _winswSha256) {
    stderr.writeln(
      '${source.path} n’est pas WinSW v2.12.0 (empreinte SHA-256 '
      'différente) : non copié.',
    );
    return false;
  }
  final target = '$root\\build\\WinSW-x64.exe';
  await source.copy(target);
  stdout.writeln('WinSW v2.12.0 vérifié et copié : $target');
  return true;
}
