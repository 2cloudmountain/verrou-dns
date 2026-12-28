import 'dart:io';

import 'package:args/args.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/cli/api_client.dart';
import 'package:verroudns_daemon/src/cli/block_transfer_command.dart';
import 'package:verroudns_daemon/src/cli/cli_format.dart';
import 'package:verroudns_daemon/src/cli/diagnose_command.dart';
import 'package:verroudns_daemon/src/cli/update_command.dart';
import 'package:verroudns_daemon/src/diagnostics/macos_report.dart';
import 'package:verroudns_daemon/src/diagnostics/windows_report.dart';
import 'package:verroudns_daemon/src/logging/daemon_logger.dart';
import 'package:verroudns_daemon/src/run.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';
import 'package:verroudns_daemon/src/system/macos/macos_cli.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_cli.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';

/// Exit code for a command line usage error (BSD `EX_USAGE`).
const int exitUsage = 64;

/// Exit code when the engine refused a request.
const int exitRefused = 1;

/// One-line identification of this binary, e.g. `verroudns 0.0.1 (dev)`.
const String versionLine =
    'verroudns $kVerrouVersion${kVerrouBuild > 0 ? '+$kVerrouBuild' : ''} '
    '($kBuildModeLabel)';

/// User-facing usage text (French, per project conventions).
const String usage = '''
Utilisation : verroudns [--data-dir <dossier>] [--port <port>] <commande>

Moteur :
  run --dry-run [--dns-port 5354] [--log-level error|warn|info|debug]
      Lance le moteur en mode utilisateur, sans rien modifier sur le système.
  run --service         Moteur installé (lancé par son service Windows ou
                        launchd).
  guardian              Gardien installé (lancé de la même façon).

Installation (Windows en administrateur, macOS avec sudo) :
  install               Installe et démarre les services (DNS, pare-feu…).
  uninstall [--force]   Demande au moteur de se désinstaller : refusé tant
                        qu’un bloc est verrouillé. --force : dev seulement.
  update <dossier>      Installe une nouvelle version signée (dossier avec
                        release.json) : tout de suite sans verrou, après
                        24 h sous verrou.
  update --cancel       Annule la mise à jour en attente.
  diagnose [--out <fichier>]
                        Rapport pour diagnostiquer un problème (moteur,
                        système, journaux), sans clé, jeton ni domaine.

Client (le moteur doit tourner) :
  status                État du moteur.
  vpn show              Le VPN autorisé (« Mon VPN ») et les choix possibles.
  vpn set <id>          Autorise un autre VPN (« none » : aucun) : tout de
                        suite sans verrou, après 24 h sous verrou.
  vpn cancel            Annule le changement de VPN en attente.
  template list         Modèles de blocs.
  block list            Liste des blocs.
  block show <id>       Détail d’un bloc.
  block add [--id <id>] [--name <nom>] [--template <modèle>]
            [--domain <domaine>]... [--range <jours>=<HH:MM>-<HH:MM>]...
            [--disabled [--enable-at <date>]]
  block update <id> [--name <nom>] [--add-domain <domaine>]...
            [--remove-domain <domaine>]... [--always | --range ...]...
            [--enable | --disable] [--enable-at <date> | --cancel-start]
  block delete <id>
  block export [<fichier>|-] [--force]
      Sauvegarde des blocs en JSON (sans fichier : à l’écran), sans les
      verrous ni les démarrages programmés. --force remplace un fichier.
  block import <fichier>|- [--dry-run]
      Ajoute les blocs d’un export, sans verrou. Les blocs existants ne
      changent jamais : un bloc déjà présent est ignoré, un bloc différent
      du même nom est ajouté à côté. --dry-run : montre sans rien faire.
  lock add <id> (--for <durée> | --until <date> | --during-slots
            [--freeze <durée>]) [--at <date>] [--text <longueur>]
            [--countdown <durée>]
      --during-slots : verrou en vigueur seulement pendant les créneaux et
      le gel avant chacun (0, 30m, 1h ou 24h) ; --at : le verrou démarre
      seul à cette date. Le mot de passe d’un tiers se pose dans l’app.
  lock extend <id> (--for <durée> | --until <date> | --freeze <durée>)
      --for repousse la fin actuelle de cette durée ; --freeze change le gel.
  lock remove <id>
      Retire un verrou « pendant les créneaux » suspendu, ou annule un
      verrou programmé.

Autres :
  version               Version et mode de build.
  help                  Cette aide.

Durées : 30s, 10m, 2h, 1d. Dates : ISO 8601 avec fuseau, par exemple
2026-12-02T18:30:00+01:00. Jours : mon tue wed thu fri sat sun, en listes
(sat,sun) ou en intervalles (mon-fri). Sans --range, un bloc est toujours
actif. La sortie de secours se fait dans l’application.''';

/// Entry point of the `verroudns` executable. Returns the process exit code.
///
/// [environment] and [input] (the standard input) are injectable for tests.
Future<int> runCli(
  List<String> args, {
  required StringSink out,
  required StringSink err,
  Map<String, String>? environment,
  Stream<List<int>>? input,
}) async {
  final ArgResults results;
  try {
    results = _parser().parse(args);
  } on ArgParserException catch (e) {
    err
      ..writeln('Arguments invalides : ${e.message}')
      ..writeln()
      ..writeln(usage);
    return exitUsage;
  }
  final command = results.command;
  if (command == null && results.rest.isNotEmpty) {
    err
      ..writeln(
        'Arguments invalides : commande inconnue « ${results.rest.first} ».',
      )
      ..writeln()
      ..writeln(usage);
    return exitUsage;
  }
  if (results.flag('help') || command == null || command.name == 'help') {
    out.writeln(usage);
    return 0;
  }
  if (command.name == 'version') {
    out.writeln(versionLine);
    return 0;
  }
  if (const {'install', 'uninstall', 'guardian'}.contains(command.name)) {
    if (Platform.isMacOS) {
      return await switch (command.name) {
        'install' => macInstall(out: out, err: err),
        'uninstall' => macUninstall(
          force: command.flag('force'),
          out: out,
          err: err,
        ),
        _ => macGuardian(out: out),
      };
    }
    if (!Platform.isWindows) {
      err.writeln('« ${command.name} » : Windows et macOS seulement.');
      return exitUsage;
    }
    return await switch (command.name) {
      'install' => windowsInstall(out: out, err: err),
      'uninstall' => windowsUninstall(
        force: command.flag('force'),
        out: out,
        err: err,
      ),
      _ => windowsGuardian(out: out),
    };
  }

  if (command.name == 'update') {
    final DataPaths paths;
    if (Platform.isWindows) {
      paths = WindowsLayout.fromEnvironment().dataPaths;
    } else if (Platform.isMacOS) {
      paths = MacLayout().dataPaths;
    } else {
      err.writeln('« update » : Windows et macOS seulement.');
      return exitUsage;
    }
    final rest = command.rest;
    if (rest.length > 1) {
      err.writeln('« update » : un seul dossier.');
      return exitUsage;
    }
    final int port;
    try {
      port = _port(results.option('port'));
    } on FormatException catch (e) {
      err.writeln(e.message);
      return exitUsage;
    }
    return await updateCommand(
      paths: paths,
      port: port,
      source: rest.isEmpty ? null : rest.single,
      cancel: command.flag('cancel'),
      out: out,
      err: err,
    );
  }

  final env = environment ?? Platform.environment;
  try {
    final dataDir =
        results.option('data-dir') ??
        switch (command.name) {
          'run' when command.flag('service') => serviceDataDirectory(
            environment: env,
          ),
          'run' => defaultUserDataDirectory(environment: env),
          _ => defaultClientDataDirectory(environment: env),
        };
    if (dataDir == null) {
      err.writeln('Dossier de données inconnu : préciser --data-dir.');
      return exitUsage;
    }
    final port = _port(results.option('port'));
    if (command.name == 'run') {
      return await runEngine(
        RunOptions(
          dataDir: dataDir,
          dnsPort: _port(command.option('dns-port')),
          apiPort: port,
          dryRun: command.flag('dry-run'),
          service: command.flag('service'),
          logLevel: _logLevel(command.option('log-level')),
        ),
        out: out,
        err: err,
      );
    }
    if (command.name == 'diagnose') {
      return await diagnoseCommand(
        paths: DataPaths(Directory(dataDir)),
        port: port,
        version: versionLine,
        outFile: command.option('out'),
        systemReport: Platform.isWindows
            ? (sink) => writeWindowsSystemReport(
                WindowsLayout.fromEnvironment(env),
                sink,
              )
            : Platform.isMacOS
            ? (sink) => writeMacSystemReport(MacLayout(), sink)
            : null,
        out: out,
        err: err,
      );
    }
    final token = readClientToken(DataPaths(Directory(dataDir)).clientToken);
    if (token == null) {
      err.writeln(
        'Jeton d’accès introuvable (client.token dans $dataDir). Le moteur '
        'a-t-il été lancé avec ce dossier ? (verroudns run --dry-run)',
      );
      return exitUnavailable;
    }
    final client = ApiClient(port: port, token: token);
    try {
      return await _Commands(client, out, err, input ?? stdin).run(command);
    } finally {
      client.close();
    }
  } on ApiException catch (e) {
    _printError(err, e.error);
    return e.statusCode == 0 ? exitUnavailable : exitRefused;
  } on RuleViolationException catch (e) {
    _printError(err, ApiError.fromViolations(e.violations));
    return exitUsage;
  } on FormatException catch (e) {
    err
      ..writeln('Arguments invalides : ${e.message}')
      ..writeln('Aide : verroudns help');
    return exitUsage;
  }
}

/// Data folder of `run --service`: the installed engine's, whatever the
/// environment (launchd gives a daemon no `HOME`, decision 012 §9).
String? serviceDataDirectory({
  Map<String, String>? environment,
  String? operatingSystem,
}) {
  final os = operatingSystem ?? Platform.operatingSystem;
  return switch (os) {
    'windows' => WindowsLayout.fromEnvironment(environment).dataDir,
    'macos' => MacLayout().dataDir,
    // Refused by `run` with its own message.
    _ => defaultUserDataDirectory(
      environment: environment,
      operatingSystem: os,
    ),
  };
}

/// Data folder of the client commands without `--data-dir`: the installed
/// engine's (its `client.token` is readable by the Users, PLAN §5.2) when
/// there is one, else the user folder of `run --dry-run`.
String? defaultClientDataDirectory({
  Map<String, String>? environment,
  String? operatingSystem,
  bool Function(File file)? exists,
}) {
  final os = operatingSystem ?? Platform.operatingSystem;
  final env = environment ?? Platform.environment;
  final tokenExists = exists ?? (f) => f.existsSync();
  for (final dir in clientDataDirectories(
    operatingSystem: os,
    environment: env,
  )) {
    if (tokenExists(File(clientTokenPath(dir, operatingSystem: os)))) {
      return dir;
    }
  }
  return userDataDirectory(operatingSystem: os, environment: env);
}

void _printError(StringSink err, ApiError error) {
  if (error.violations.length <= 1) {
    err.writeln('Refusé [${error.code}] : ${error.message}');
    return;
  }
  err.writeln('Refusé :');
  for (final v in error.violations) {
    err.writeln('  [${v.code}] ${v.message}');
  }
}

int _port(String? raw) {
  if (raw == null) return kApiPort;
  final port = int.tryParse(raw);
  if (port == null || port < 1 || port > 65535) {
    throw FormatException('port invalide « $raw »');
  }
  return port;
}

LogLevel _logLevel(String? raw) {
  if (raw == null) return kVerrouDev ? LogLevel.debug : LogLevel.info;
  final level = LogLevel.parse(raw);
  if (level == null) {
    throw FormatException(
      'niveau de journal invalide « $raw » (error, warn, info, debug)',
    );
  }
  return level;
}

ArgParser _parser() {
  final parser = ArgParser()
    ..addOption('data-dir', help: 'Dossier de données du moteur.')
    ..addOption('port', help: 'Port de l’API locale.')
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addCommand('help')
    ..addCommand('version')
    ..addCommand('status')
    ..addCommand('install')
    ..addCommand('guardian')
    ..addCommand('uninstall', ArgParser()..addFlag('force', negatable: false))
    ..addCommand('update', ArgParser()..addFlag('cancel', negatable: false))
    ..addCommand('diagnose', ArgParser()..addOption('out'))
    ..addCommand(
      'run',
      ArgParser()
        ..addFlag('dry-run', negatable: false)
        ..addFlag('service', negatable: false)
        ..addOption('dns-port', defaultsTo: '5354')
        ..addOption('log-level'),
    );
  parser.addCommand('template').addCommand('list');
  parser.addCommand('vpn')
    ..addCommand('show')
    ..addCommand('set')
    ..addCommand('cancel');
  parser.addCommand('block')
    ..addCommand('list')
    ..addCommand('show')
    ..addCommand('delete')
    ..addCommand('export', ArgParser()..addFlag('force', negatable: false))
    ..addCommand('import', ArgParser()..addFlag('dry-run', negatable: false))
    ..addCommand(
      'add',
      ArgParser()
        ..addOption('id')
        ..addOption('name')
        ..addOption('template')
        ..addMultiOption('domain')
        ..addMultiOption('range', splitCommas: false)
        ..addFlag('disabled', negatable: false)
        ..addOption('enable-at'),
    )
    ..addCommand(
      'update',
      ArgParser()
        ..addOption('name')
        ..addMultiOption('add-domain')
        ..addMultiOption('remove-domain')
        ..addFlag('always', negatable: false)
        ..addMultiOption('range', splitCommas: false)
        ..addFlag('enable', negatable: false)
        ..addFlag('disable', negatable: false)
        ..addOption('enable-at')
        ..addFlag('cancel-start', negatable: false),
    );
  parser.addCommand('lock')
    ..addCommand(
      'add',
      ArgParser()
        ..addOption('for')
        ..addOption('until')
        ..addFlag('during-slots', negatable: false)
        ..addOption('freeze')
        ..addOption('at')
        ..addOption('text')
        ..addOption('countdown'),
    )
    ..addCommand('remove')
    ..addCommand(
      'extend',
      ArgParser()
        ..addOption('for')
        ..addOption('until')
        ..addOption('freeze'),
    );
  return parser;
}

final class _Commands {
  _Commands(this.client, this.out, this.err, this.input);

  final ApiClient client;
  final StringSink out;
  final StringSink err;
  final Stream<List<int>> input;

  Future<int> run(ArgResults command) async {
    switch (command.name) {
      case 'status':
        out.writeln(formatStatus(await client.status()));
      case 'vpn':
        await _vpn(_sub(command, ['show', 'set', 'cancel']));
      case 'template':
        _sub(command, ['list']);
        out.write(formatTemplates(await client.templates()));
      case 'block':
        return await _block(
          _sub(command, [
            'list',
            'show',
            'add',
            'update',
            'delete',
            'export',
            'import',
          ]),
        );
      case 'lock':
        await _lock(_sub(command, ['add', 'extend', 'remove']));
    }
    return 0;
  }

  Future<void> _vpn(ArgResults sub) async {
    final view = switch (sub.name) {
      'set' => await client.setVpn(
        SetVpnRequest(_single(sub, 'un VPN (« verroudns vpn show »)')),
      ),
      'cancel' => await client.cancelVpnChange(),
      _ => await client.vpn(),
    };
    out.writeln(formatVpn(view));
  }

  Future<int> _block(ArgResults sub) async {
    switch (sub.name) {
      case 'list':
        final blocks = await client.blocks();
        if (blocks.isEmpty) out.writeln('Aucun bloc.');
        blocks.map(formatBlockLine).forEach(out.writeln);
      case 'show':
        out.writeln(formatBlock(await client.block(_id(sub))));
      case 'add':
        final ranges = sub.multiOption('range');
        final view = await client.createBlock(
          CreateBlockRequest(
            id: sub.option('id'),
            name: sub.option('name'),
            templateId: sub.option('template'),
            domains: sub.multiOption('domain'),
            schedule: ranges.isEmpty
                ? const AlwaysSchedule()
                : parseRanges(ranges),
            enabled: !sub.flag('disabled'),
            enableAt: switch (sub.option('enable-at')) {
              null => null,
              final at => parseInstant(at),
            },
          ),
        );
        out
          ..writeln('Bloc créé.')
          ..writeln(formatBlock(view));
      case 'update':
        final id = _id(sub);
        final view = await client.updateBlock(id, _update(sub));
        out
          ..writeln('Bloc modifié.')
          ..writeln(formatBlock(view));
      case 'delete':
        final id = _id(sub);
        await client.deleteBlock(id);
        out.writeln('Bloc $id supprimé.');
      case 'export':
        if (sub.rest.length > 1) {
          throw const FormatException('« export » attend un seul fichier');
        }
        return await exportBlocksCommand(
          client,
          target: sub.rest.firstOrNull,
          force: sub.flag('force'),
          out: out,
          err: err,
        );
      case 'import':
        return await importBlocksCommand(
          client,
          source: _single(sub, 'un fichier (« - » : entrée standard)'),
          dryRun: sub.flag('dry-run'),
          input: input,
          out: out,
          err: err,
        );
    }
    return 0;
  }

  UpdateBlockRequest _update(ArgResults sub) {
    final ranges = sub.multiOption('range');
    if (sub.flag('always') && ranges.isNotEmpty) {
      throw const FormatException('--always et --range s’excluent');
    }
    if (sub.flag('enable') && sub.flag('disable')) {
      throw const FormatException('--enable et --disable s’excluent');
    }
    final request = UpdateBlockRequest(
      name: sub.option('name'),
      addDomains: sub.multiOption('add-domain'),
      removeDomains: sub.multiOption('remove-domain'),
      schedule: sub.flag('always')
          ? const AlwaysSchedule()
          : ranges.isEmpty
          ? null
          : parseRanges(ranges),
      enabled: sub.flag('enable')
          ? true
          : sub.flag('disable')
          ? false
          : null,
      enableAt: switch (sub.option('enable-at')) {
        null => null,
        final at => parseInstant(at),
      },
      clearEnableAt: sub.flag('cancel-start'),
    );
    if (request.isEmpty) {
      throw const FormatException('aucune modification demandée');
    }
    return request;
  }

  Future<void> _lock(ArgResults sub) async {
    final id = _id(sub);
    if (sub.name == 'remove') {
      final view = await client.removeLock(id);
      out
        ..writeln('Verrou retiré (ou verrou programmé annulé).')
        ..writeln(formatBlock(view));
      return;
    }
    final forValue = sub.option('for');
    final untilValue = sub.option('until');
    final freezeValue = sub.option('freeze');
    final duringSlots = sub.name == 'add' && sub.flag('during-slots');
    final ends = [forValue, untilValue].nonNulls.length;
    if (duringSlots ? ends != 0 : ends + (freezeValue == null ? 0 : 1) != 1) {
      throw FormatException(
        duringSlots
            ? '--during-slots n’a pas de fin : pas de --for ni de --until'
            : sub.name == 'add'
            ? 'donner --for, --until ou --during-slots'
            : 'donner soit --for, soit --until, soit --freeze',
      );
    }
    if (sub.name == 'add' && freezeValue != null && !duringSlots) {
      throw const FormatException('--freeze va avec --during-slots');
    }
    final until = untilValue == null ? null : parseInstant(untilValue);
    final duration = forValue == null ? null : parseDuration(forValue);
    final freeze = freezeValue == null ? null : _parseFreeze(freezeValue);
    final BlockView view;
    if (sub.name == 'add') {
      final text = sub.option('text');
      final countdown = sub.option('countdown');
      final length = text == null ? null : int.tryParse(text);
      if (text != null && length == null) {
        throw FormatException('longueur de texte invalide « $text »');
      }
      view = await client.lock(
        id,
        LockRequest(
          until: until,
          duration: duration,
          mode: duringSlots ? LockMode.duringSlots : LockMode.until,
          freezeBefore: freeze ?? Duration.zero,
          startsAt: switch (sub.option('at')) {
            null => null,
            final at => parseInstant(at),
          },
          exitPolicy: ExitPolicy(
            randomTextLength: length,
            countdown: countdown == null ? null : parseDuration(countdown),
          ),
        ),
      );
      out.writeln(
        view.block.pendingLock == null
            ? 'Bloc verrouillé.'
            : 'Verrou programmé.',
      );
    } else {
      view = await client.extendLock(
        id,
        ExtendLockRequest(
          until: until,
          extendBy: duration,
          freezeBefore: freeze,
        ),
      );
      out.writeln(
        freeze == null ? 'Verrou prolongé.' : 'Gel du verrou changé.',
      );
    }
    out.writeln(formatBlock(view));
  }

  /// A freeze: `0` (none) or a duration (`30m`, `1h`, `24h`).
  static Duration _parseFreeze(String raw) =>
      raw == '0' ? Duration.zero : parseDuration(raw);

  static ArgResults _sub(ArgResults command, List<String> allowed) {
    final sub = command.command;
    if (sub == null || !allowed.contains(sub.name)) {
      throw FormatException(
        'sous-commande attendue après « ${command.name} » : '
        '${allowed.join(', ')}',
      );
    }
    return sub;
  }

  static String _id(ArgResults sub) => _single(sub, 'un identifiant de bloc');

  static String _single(ArgResults sub, String what) {
    if (sub.rest.length != 1) {
      throw FormatException('« ${sub.name} » attend exactement $what');
    }
    return sub.rest.single;
  }
}
