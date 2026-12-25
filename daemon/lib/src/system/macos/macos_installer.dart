import 'dart:io';
import 'dart:math';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/install_refused.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_system_adapter.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';

/// What `install` needs from the Mac (injectable for tests).
final class MacInstallEnvironment {
  MacInstallEnvironment({
    required this.isRoot,
    required this.sourceExecutable,
    required this.port53Occupant,
    required this.nextDnsLeftovers,
    required this.downloadBypassList,
  });

  final bool Function() isRoot;

  /// The running `verroudns-dev` (copied to `/Library/PrivilegedHelperTools`).
  final File sourceExecutable;

  /// `null` when 53 is free on `127.0.0.1` and `::1`, else who holds it.
  final Future<String?> Function() port53Occupant;

  /// NextDNS tools still installed or running (decision 010 §5).
  final Future<List<String>> Function() nextDnsLeftovers;

  /// Downloads the anti-bypass list; throws when it cannot be used.
  final Future<BypassList> Function() downloadBypassList;
}

/// `sudo verroudns-dev install` on macOS (decision 011 §6), run by the
/// owner. Every command is printed; on failure the steps already done are
/// undone, in reverse order.
final class MacInstaller {
  MacInstaller({
    required this.layout,
    required this.environment,
    required this.launchd,
    required this.commands,
    required this.adapter,
    required this.out,
    Random? random,
    this.killSwitch,
  }) : _random = random ?? Random.secure();

  final MacLayout layout;
  final MacInstallEnvironment environment;
  final LaunchdControl launchd;

  /// Must print each command (see `ProcessCommandRunner.echo`).
  final CommandRunner commands;
  final MacSystemAdapter adapter;
  final StringSink out;

  /// Development kill switch file, `null` in final builds.
  final File? killSwitch;
  final Random _random;

  /// Checks every prerequisite; throws [InstallRefused] with all failures.
  /// Returns the anti-bypass list, downloaded last: without it, nothing is
  /// installed (decision 024, D12).
  Future<BypassList> checkPrerequisites() async {
    final reasons = <String>[];
    if (!environment.isRoot()) {
      reasons.add('Droits root nécessaires : lancer avec « sudo ».');
    }
    final exe = environment.sourceExecutable;
    if (exe.uri.pathSegments.last.toLowerCase().startsWith('dart')) {
      reasons.add(
        'Lancer le binaire compilé (build/verroudns-dev), pas « dart run ».',
      );
    }
    reasons.addAll(await environment.nextDnsLeftovers());
    for (final job in LaunchdJob.values) {
      if (File(layout.plistPath(job)).existsSync() ||
          await launchd.state(layout.label(job)) != JobState.absent) {
        reasons.add(
          'Le service ${layout.label(job)} existe déjà : VerrouDNS est '
          'installé.',
        );
      }
    }
    for (final path in [layout.dataDir, layout.installedExecutable]) {
      if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
        reasons.add('$path existe déjà (installation précédente ?).');
      }
    }
    final ks = killSwitch;
    if (ks != null && ks.existsSync()) {
      reasons.add(
        'Le coupe-circuit ${ks.path} est présent : le supprimer d’abord, '
        'sinon le moteur se désinstallerait aussitôt.',
      );
    }
    final occupant = await environment.port53Occupant();
    if (occupant != null) {
      reasons.add('Le port 53 est déjà pris sur la boucle locale : $occupant');
    }
    if (reasons.isNotEmpty) throw InstallRefused(reasons);
    try {
      return await environment.downloadBypassList();
    } on Object catch (e) {
      final reason = switch (e) {
        BypassListDownloadException(:final message) ||
        BypassListRefusedException(:final message) => message,
        _ => '$e',
      };
      final refusal =
          'Liste anti-contournement impossible à télécharger : $reason. '
          'Vérifier la connexion à Internet, puis relancer.';
      throw InstallRefused([refusal]);
    }
  }

  /// Installs and starts both jobs. Throws [InstallRefused] before any
  /// change, or rethrows the failure of a step after undoing the others.
  Future<void> install() async {
    final bypassList = await checkPrerequisites();
    final undo = <(String, Future<void> Function())>[];
    final paths = layout.dataPaths;
    try {
      _step('1/5 Dossier de données ${layout.dataDir}');
      undo
        ..add(('dossier de données', () => _deleteDir(layout.dataDir)))
        ..add(('copie de l’état', () => _deleteDir(layout.stateCopyDir)));
      // Left by an older installation: its locks are not those of this one.
      // The engine writes the new copy when it starts.
      await _deleteDir(layout.stateCopyDir);
      await paths.directory.create(recursive: true);
      // The first state, written here and not by the engine: a started
      // engine that finds none knows they were deleted (decision 015, F3).
      await StateStore(paths).save(EngineState.initial());
      await _run('/bin/chmod', ['600', paths.state.path]);

      _step('2/5 Sauvegarde du DNS de chaque service réseau (dns-backup.json)');
      final backup = await adapter.backup();
      for (final MapEntry(:key, :value) in backup.services.entries) {
        out.writeln(
          '    $key : ${value.isEmpty ? 'automatique' : value.join(', ')}',
        );
      }

      _step('3/5 Liste anti-contournement (bypass-list.json)');
      await BypassListStore(paths.bypassList).save(bypassList);
      out.writeln('    ${bypassList.domains.length} domaines');

      _step('4/5 Binaire, copie de secours, jeton client et droits');
      undo
        ..add(('binaire', () => _deleteFile(layout.installedExecutable)))
        ..add(('lien de commande', () => _deleteFile(layout.commandLink)));
      await _installFiles();

      _step(
        '5/5 Services ${layout.label(LaunchdJob.engine)} et '
        '${layout.label(LaunchdJob.guardian)}',
      );
      // Undone in reverse order: the jobs stop before the system is
      // restored, or the engine would enforce it again.
      undo.add(('réglages du système', _restoreSystem));
      for (final job in LaunchdJob.values) {
        final plist = File(layout.plistPath(job));
        undo.add(('service ${layout.label(job)}', () => _removeJob(job)));
        await plist.parent.create(recursive: true);
        await plist.writeAsString(launchdPlist(job, layout), flush: true);
        await _run('/bin/chmod', ['644', plist.path]);
      }
      for (final job in [LaunchdJob.guardian, LaunchdJob.engine]) {
        await launchd.bootstrap(layout.plistPath(job));
      }
    } on Object catch (e) {
      out
        ..writeln()
        ..writeln('ÉCHEC : $e')
        ..writeln('Retour en arrière…');
      for (final (what, action) in undo.reversed) {
        try {
          await action();
          out.writeln('    défait : $what');
        } on Object catch (u) {
          out.writeln('    IMPOSSIBLE de défaire « $what » : $u');
        }
      }
      rethrow;
    }
  }

  Future<void> _installFiles() async {
    final paths = layout.dataPaths;
    // Traversable, not listable: `client.token` stays readable (011 §1).
    await _run('/bin/chmod', ['711', layout.dataDir]);
    final token = paths.clientToken;
    if (token.existsSync()) token.deleteSync();
    loadOrCreateClientToken(token, _random);
    await _run('/bin/chmod', ['644', token.path]);
    // Root only: `uninstall` runs with sudo (decision 015, F5).
    final adminToken = paths.adminToken;
    if (adminToken.existsSync()) adminToken.deleteSync();
    loadOrCreateClientToken(adminToken, _random);
    await _run('/bin/chmod', ['600', adminToken.path]);
    await paths.logs.create(recursive: true);
    await _run('/bin/chmod', ['755', paths.logs.path]);

    final exe = environment.sourceExecutable;
    final helpers = File(layout.installedExecutable).parent;
    if (!helpers.existsSync()) {
      // As macOS makes it (1755): the umask of this process would make it
      // 700, and the command would fail for the users.
      await helpers.create(recursive: true);
      await _run('/bin/chmod', ['1755', helpers.path]);
    }
    // A copy keeps the owner of the source (the account that built it):
    // root runs this binary, so no one else may replace it.
    for (final target in [layout.installedExecutable, layout.spareExecutable]) {
      await File(target).parent.create(recursive: true);
      await exe.copy(target);
      await _run('/usr/sbin/chown', ['root:wheel', target]);
      await _run('/bin/chmod', ['755', target]);
    }

    final link = Link(layout.commandLink);
    if (!link.parent.existsSync()) {
      await link.parent.create(recursive: true);
      await _run('/bin/chmod', ['755', link.parent.path]);
    }
    if (FileSystemEntity.typeSync(link.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      // A dangling link is not a file: `File.delete` would refuse it.
      await _deleteFile(link.path);
    }
    await link.create(layout.installedExecutable);
    // The link's own mode counts on macOS: under this process's umask it
    // would be 700, and the Dart runtime, which reads the link to find its
    // snapshot, fails for the users (decision 012 §9).
    await _run('/bin/chmod', ['-h', '755', link.path]);
    out.writeln('    commande : ${link.path} → ${layout.installedExecutable}');
  }

  Future<void> _removeJob(LaunchdJob job) async {
    if (await launchd.state(layout.label(job)) != JobState.absent) {
      await launchd.bootout(layout.label(job));
    }
    await _deleteFile(layout.plistPath(job));
  }

  Future<void> _restoreSystem() async {
    try {
      await adapter.restore();
    } on SystemAdapterException catch (e) {
      out.writeln('    restauration incomplète : $e');
    }
  }

  Future<void> _run(String executable, List<String> arguments) async {
    final result = await commands.run(executable, arguments);
    if (!result.ok) {
      throw StateError('${formatCommandLine(executable, arguments)} : $result');
    }
  }

  void _step(String title) => out.writeln('\n== $title');

  static Future<void> _deleteFile(String path) async {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    await (type == FileSystemEntityType.link ? Link(path) : File(path))
        .delete();
  }

  static Future<void> _deleteDir(String path) async {
    final dir = Directory(path);
    if (dir.existsSync()) await dir.delete(recursive: true);
    // Never report a folder as removed while it is still there.
    if (dir.existsSync()) {
      throw FileSystemException('dossier toujours présent', path);
    }
  }
}
