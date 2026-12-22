import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/real_probes.dart';
import 'package:verroudns_daemon/src/e2e/rescue.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';
import 'package:verroudns_daemon/src/net/io_http_transport.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_host.dart' as mac;
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_system_adapter.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';

/// The real Mac for the system test (decision 012 §9). Run as root
/// (`sudo`), or by the watchdog LaunchDaemon for the rescue. Never used by
/// the automated tests.
final class MacE2eHost
    with RealProbes
    implements E2eHost, RescueHost, MacE2eOps {
  MacE2eHost({
    required this.layout,
    required this.devBinary,
    Directory? workDir,
    Map<String, String>? environment,
  }) : workDir = workDir ?? Directory(defaultWorkDir),
       _env = environment ?? Platform.environment;

  final MacLayout layout;

  /// `build/verroudns-dev`, or its copy in [workDir] for the rescue.
  final File devBinary;

  /// Where the watchdog finds its program and the snapshot taken before
  /// (root only, `700`).
  final Directory workDir;

  final Map<String, String> _env;

  static const defaultWorkDir = '/Library/Application Support/VerrouDNS-e2e';
  static const watchdogLabel = 'com.verroudns.e2e.secours';
  static const watchdogPlist = '/Library/LaunchDaemons/$watchdogLabel.plist';
  static const rescueWait = Duration(minutes: 8);
  static const watchdogTick = Duration(seconds: 2);

  final _commands = ProcessCommandRunner();
  final _killSwitch = KillSwitch.forPlatform();
  late final _launchd = LaunchdControl(_commands);
  late final _network = NetworkSetup(_commands);
  late final _store = DynamicStore(_commands);
  late final _filter = PacketFilter(_commands, anchor: layout.pfAnchor);
  late final _firefox = FirefoxPolicy(_commands);

  String _work(String name) => '${workDir.path}/$name';

  File get beforeFile => File(_work('avant.json'));
  File get rescueExe => File(_work('verroudns-e2e'));
  File get rescueDevBinary => File(_work(layout.executableName));
  File get _deadline => File(_work('echeance'));
  File get _marker => File(_work('rescue-started'));
  File get _request => File(_work('rescue-request.json'));
  File get _result => File(_work('rescue-result.json'));

  @override
  String get platformLabel => 'macOS';

  @override
  String get resumeCommand =>
      'sudo --preserve-env=NEXTDNS_API_KEY ./build/verroudns-e2e resume';

  @override
  bool get isAdmin => mac.isRoot();

  @override
  String? environment(String name) => _env[name];

  // --- Binary

  @override
  Future<String?> devBinaryVersion() async {
    if (!devBinary.existsSync()) return null;
    final r = await Process.run(devBinary.path, [
      'version',
    ], stdoutEncoding: _utf8);
    return '${r.stdout}'.trim();
  }

  static const _utf8 = Utf8Codec(allowMalformed: true);

  @override
  bool get companionFilesPresent => true;

  @override
  Future<CommandOutcome> verroudns(
    List<String> arguments, {
    bool withApiKey = false,
  }) async {
    final r = await Process.run(
      devBinary.path,
      arguments,
      // The key reaches `setup` only; an empty value hides it from the rest.
      environment: {
        'NEXTDNS_API_KEY': withApiKey ? _env['NEXTDNS_API_KEY'] ?? '' : '',
      },
      stdoutEncoding: _utf8,
      stderrEncoding: _utf8,
    );
    return CommandOutcome(
      r.exitCode,
      '${r.stdout}'.trim(),
      '${r.stderr}'.trim(),
    );
  }

  // --- State

  @override
  Future<SystemSnapshot> snapshot() async {
    final services = await _run(kNetworkSetup, ['-listallnetworkservices']);
    final adapters = <String, AdapterSnapshot>{};
    for (final line in services.stdout.split('\n').skip(1)) {
      if (line.trim().isEmpty) continue;
      final disabled = line.startsWith('*');
      final name = disabled ? line.substring(1) : line;
      List<String> dns;
      try {
        dns = await _network.dnsServers(name);
      } on MacToolException {
        dns = const [];
      }
      adapters[name] = AdapterSnapshot(
        name: name,
        ipv4: dns.where((d) => !d.contains(':')).join(', '),
        ipv6: dns.where((d) => d.contains(':')).join(', '),
        isUp: !disabled,
      );
    }
    final rules = await _filter.anchorRules().then<Set<String>?>(
      (r) => r,
      onError: (Object _) => null,
    );
    final enabled = await _filter.isEnabled().then<bool?>(
      (e) => e,
      onError: (Object _) => null,
    );
    return SystemSnapshot(
      adapters: adapters,
      firewallRules: {
        MacSnapshotKeys.anchor(layout): switch (rules) {
          null => 'illisible',
          final r when r.isEmpty => 'absente',
          final r when isExpectedAnchor(r) => 'conforme',
          _ => 'incorrecte',
        },
        MacSnapshotKeys.pf: switch (enabled) {
          null => 'illisible',
          true => MacSnapshotKeys.pfOn,
          false => MacSnapshotKeys.pfOff,
        },
      },
      policies: {
        for (final (name, key) in [
          (MacSnapshotKeys.firefoxEnterprise, FirefoxPolicy.enterpriseKey),
          (MacSnapshotKeys.firefoxDoh, FirefoxPolicy.dohKey),
        ])
          name: (await _firefox.read(key))
              ?.trim()
              .replaceAll(RegExp(r'\s+'), ' '),
      },
      services: {
        for (final name in serviceNames)
          name: switch (await _launchd
              .state(name)
              .then<JobState?>((s) => s, onError: (Object _) => null)) {
            JobState.running => 'running',
            JobState.stopped => 'stopped',
            JobState.absent => null,
            null => 'illisible',
          },
      },
      paths: {
        for (final path in _installedPaths)
          path:
              FileSystemEntity.typeSync(path, followLinks: false) !=
              FileSystemEntityType.notFound,
        _killSwitch.file.path: _killSwitch.isTriggered,
      },
      port53: await port53Listeners(),
    );
  }

  /// Every file and folder `install` creates.
  List<String> get _installedPaths => [
    for (final job in LaunchdJob.values) layout.plistPath(job),
    layout.installedExecutable,
    layout.commandLink,
    layout.dataDir,
    layout.stateCopyDir,
  ];

  /// Port 53 listeners, as `UDP 127.0.0.1:53 : verroudns-dev (PID 812)`.
  Future<List<String>> port53Listeners() async {
    // `+c 0`: the whole program name (`verroudns-dev`, not `verroudns`).
    final r = await _run('/usr/sbin/lsof', [
      '+c',
      '0',
      '-nP',
      '-iUDP:53',
      '-iTCP:53',
    ]);
    return parseLsofListeners(r.stdout);
  }

  @override
  List<String> get serviceNames => [
    layout.label(LaunchdJob.guardian),
    layout.label(LaunchdJob.engine),
  ];

  @override
  Future<String?> port53Occupant() => mac.macPort53Occupant(_commands);

  @override
  Future<Map<String, String>> errorLogs() async {
    final out = <String, String>{};
    for (final job in LaunchdJob.values) {
      final file = File(layout.jobLog(job));
      if (!file.existsSync()) continue;
      final lines = _readText(file)
          .split('\n')
          .where(_errorLine.hasMatch)
          .toList();
      if (lines.isNotEmpty) out[_name(file)] = lines.join('\n');
    }
    return out;
  }

  static final _errorLine = RegExp(
    'erreur|error|exception|échec',
    caseSensitive: false,
  );

  @override
  Future<List<String>?> archiveEntries(String path) async {
    final dir = Directory(path);
    if (!dir.existsSync()) return null;
    return [for (final e in dir.listSync()) _name(e)];
  }

  @override
  Future<String> diagnostics() async {
    final out = StringBuffer()
      ..writeln('=== Photo de l’état ===')
      ..writeln((await snapshot()).describe());
    for (final (executable, args) in [
      (kLaunchctl, ['print', 'system/${layout.label(LaunchdJob.engine)}']),
      (kLaunchctl, ['print', 'system/${layout.label(LaunchdJob.guardian)}']),
      (kLaunchctl, ['print-disabled', 'system']),
      (kPfctl, ['-s', 'info']),
      (kPfctl, ['-a', layout.pfAnchor, '-sr']),
      (kScutil, ['--dns']),
      ('/usr/sbin/lsof', ['+c', '0', '-nP', '-iUDP:53', '-iTCP:53']),
    ]) {
      final r = await _run(executable, args);
      out
        ..writeln('=== $executable ${args.join(' ')} (code ${r.exitCode}) ===')
        ..writeln(_head(r.text, 60));
    }
    out.writeln('=== DNS publiés ===');
    for (final MapEntry(:key, :value) in (await publishedDns()).entries) {
      out.writeln('  $key : ${value.join(', ')}');
    }
    final logs = layout.dataPaths.logs;
    if (logs.existsSync()) {
      for (final f in logs.listSync().whereType<File>()) {
        final lines = _readText(f).trimRight().split('\n');
        out
          ..writeln('=== ${_name(f)} (40 dernières lignes) ===')
          ..writeln(
            lines.sublist(lines.length > 40 ? lines.length - 40 : 0).join('\n'),
          );
      }
    } else {
      out.writeln('=== Journaux : ${logs.path} absent ===');
    }
    return out.toString();
  }

  @override
  Future<void> flushDnsCache() async {
    await _run('/usr/bin/dscacheutil', ['-flushcache']);
    await _run('/usr/bin/killall', ['-HUP', 'mDNSResponder']);
  }

  @override
  Future<CommandOutcome> killEngineProcesses() =>
      _run('/usr/bin/pkill', ['-9', '-f', layout.installedExecutable]);

  // --- MacE2eOps

  @override
  Future<CommandOutcome> setServiceDns(String service, List<String> servers) =>
      _run(kNetworkSetup, [
        '-setdnsservers',
        service,
        if (servers.isEmpty) 'Empty' else ...servers,
      ]);

  @override
  Future<CommandOutcome> flushAnchor() =>
      _run(kPfctl, ['-a', layout.pfAnchor, '-F', 'all']);

  @override
  Future<CommandOutcome> disablePf() => _run(kPfctl, ['-d']);

  @override
  Future<CommandOutcome> removeFirefoxPolicy() =>
      _run(kDefaults, ['delete', kFirefoxDomain, FirefoxPolicy.dohKey]);

  @override
  Future<CommandOutcome> bootoutJob(String label) =>
      _run(kLaunchctl, ['bootout', 'system/$label']);

  @override
  Future<CommandOutcome> disableJob(String label) =>
      _run(kLaunchctl, ['disable', 'system/$label']);

  @override
  Future<CommandOutcome> removeFile(String path) => _run('/bin/rm', [path]);

  @override
  Future<Map<String, String?>> fileModes() async {
    Future<String?> mode(String path) async {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return null;
      }
      final r = await _run('/usr/bin/stat', ['-f', '%Sp %Su:%Sg', path]);
      return r.ok ? r.stdout : 'invérifiable';
    }

    return {
      'Binaire': await mode(layout.installedExecutable),
      'plist du moteur': await mode(layout.plistPath(LaunchdJob.engine)),
      'plist du gardien': await mode(layout.plistPath(LaunchdJob.guardian)),
      'Dossier de données': await mode(layout.dataDir),
      'client.token': await mode(layout.dataPaths.clientToken.path),
      'logs': await mode(layout.dataPaths.logs.path),
    };
  }

  @override
  Future<List<String>> defaultResolver() async {
    try {
      return await _store.defaultResolver();
    } on Object {
      return const [];
    }
  }

  @override
  Future<Map<String, List<String>>> publishedDns() async {
    final out = <String, List<String>>{};
    try {
      for (final key in await _store.serviceDnsKeys()) {
        final addresses = await _store.serverAddresses(key);
        if (addresses == null) continue;
        out[key
                .replaceFirst('State:/Network/Service/', '')
                .replaceFirst('/DNS', '')] =
            addresses;
      }
    } on Object {
      // Shown as nothing published.
    }
    return out;
  }

  @override
  Future<List<String>> competingTools() async =>
      await mac.nextDnsLeftovers(_commands);

  @override
  Future<List<String>> connectedVpns() async =>
      parseConnectedVpns((await _run(kScutil, ['--nc', 'list'])).stdout);

  @override
  String? get invokingUser {
    final user = _env['SUDO_USER'];
    return user == null || user.isEmpty || user == 'root' ? null : user;
  }

  @override
  Future<CommandOutcome> runAsUser(
    String executable,
    List<String> arguments,
  ) async {
    final user = invokingUser;
    if (user == null) return const CommandOutcome(-1, '', 'SUDO_USER absent');
    return await _run('/usr/bin/sudo', [
      '-n',
      '-u',
      user,
      executable,
      ...arguments,
    ]);
  }

  // --- Kill switch

  @override
  bool get killSwitchExists => _killSwitch.isTriggered;

  @override
  Future<void> createKillSwitch() => _killSwitch.file.writeAsString('');

  @override
  Future<void> removeKillSwitch() async {
    if (_killSwitch.file.existsSync()) await _killSwitch.file.delete();
  }

  // --- Safety net

  @override
  Future<void> prepareRescue(SystemSnapshot before) async {
    await workDir.create(recursive: true);
    // Root runs the program in here: no one else may replace it.
    await _check(_run('/bin/chmod', ['700', workDir.path]), 'chmod');
    for (final f in [_marker, _request, _result, _deadline]) {
      if (f.existsSync()) f.deleteSync();
    }
    await File(Platform.resolvedExecutable).copy(rescueExe.path);
    await devBinary.copy(rescueDevBinary.path);
    for (final f in [rescueExe, rescueDevBinary]) {
      await _check(_run('/bin/chmod', ['700', f.path]), 'chmod');
    }
    await beforeFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(before.toJson()),
    );
  }

  /// The watchdog: a LaunchDaemon that waits for the deadline in [workDir]
  /// (`echeance`), then runs the rescue. It starts again after a restart
  /// (`RunAtLoad`) and fires at once when the deadline has passed.
  @override
  Future<void> armWatchdog(DateTime deadline) async {
    final temp = File('${_deadline.path}.tmp');
    await temp.writeAsString(deadline.toUtc().toIso8601String(), flush: true);
    await temp.rename(_deadline.path);
    final plist = File(watchdogPlist);
    final expected = watchdogPlistText(rescueExe.path, _work('watchdog.log'));
    if (!plist.existsSync() || plist.readAsStringSync() != expected) {
      await plist.writeAsString(expected, flush: true);
      await _check(_run('/bin/chmod', ['644', plist.path]), 'chmod');
      await _check(
        _run('/usr/sbin/chown', ['root:wheel', plist.path]),
        'chown',
      );
    }
    switch (await _launchd.state(watchdogLabel)) {
      case JobState.absent:
        await _launchd.bootstrap(plist.path);
      case JobState.stopped:
        await _launchd.kickstart(watchdogLabel);
      case JobState.running:
        break;
    }
  }

  @override
  Future<void> disarmWatchdog() async {
    if (_deadline.existsSync()) _deadline.deleteSync();
    await _run(kLaunchctl, ['bootout', 'system/$watchdogLabel']);
    final plist = File(watchdogPlist);
    if (plist.existsSync()) plist.deleteSync();
  }

  @override
  bool get rescueStarted => _marker.existsSync();

  @override
  Future<RescueResult> runRescue({bool emergencyOnly = false}) async {
    if (!rescueStarted) {
      if (_result.existsSync()) _result.deleteSync();
      await _request.writeAsString(
        jsonEncode({'emergencyOnly': emergencyOnly}),
      );
      try {
        await armWatchdog(now());
      } on Object catch (e) {
        return RescueResult(
          complete: false,
          report: 'Minuterie $watchdogLabel non lancée : $e',
        );
      }
    }
    final end = now().add(rescueWait);
    while (!_result.existsSync() && now().isBefore(end)) {
      await this.sleep(const Duration(seconds: 2));
    }
    if (!_result.existsSync()) {
      return RescueResult(
        complete: false,
        report:
            'Pas de résultat de la remise en état après '
            '${rescueWait.inMinutes} min (${_work('rescue.log')}).',
      );
    }
    Map<String, Object?>? json;
    for (var i = 0; i < 10 && json == null; i++) {
      try {
        json = jsonDecode(_result.readAsStringSync()) as Map<String, Object?>;
      } on FormatException {
        await this.sleep(const Duration(milliseconds: 500));
      }
    }
    await disarmWatchdog();
    for (final f in [_marker, _result]) {
      if (f.existsSync()) f.deleteSync();
    }
    if (json == null) {
      return const RescueResult(
        complete: false,
        report: 'Résultat de la remise en état illisible.',
      );
    }
    return RescueResult(
      complete: json['complete'] == true,
      report: '${json['report']}',
    );
  }

  /// Body of `verroudns-e2e watchdog`, run by launchd as root: waits for
  /// the deadline, then runs the rescue once. Returns when disarmed (no
  /// deadline) or after the rescue.
  Future<RescueResult?> watchdog() async {
    while (true) {
      if (!_deadline.existsSync()) return null;
      final deadline = DateTime.tryParse(_deadline.readAsStringSync().trim());
      if (deadline == null || !now().isBefore(deadline)) break;
      await this.sleep(watchdogTick);
    }
    if (_deadline.existsSync()) _deadline.deleteSync();
    return await rescueAsRoot();
  }

  /// The rescue itself, as root; writes its result for [runRescue].
  Future<RescueResult> rescueAsRoot() async {
    await _marker.writeAsString(now().toIso8601String());
    var emergencyOnly = false;
    if (_request.existsSync()) {
      try {
        final json = jsonDecode(_request.readAsStringSync());
        emergencyOnly = json is Map && json['emergencyOnly'] == true;
      } on FormatException {
        // Default request.
      }
      _request.deleteSync();
    }
    RescueResult result;
    if (!beforeFile.existsSync()) {
      result = RescueResult(
        complete: false,
        report:
            'Pas de photo d’avant (${beforeFile.path}) : remise en état '
            'impossible, suivre la checklist macOS, section H.',
      );
    } else {
      final before = SystemSnapshot.fromJson(
        jsonDecode(beforeFile.readAsStringSync()) as Map<String, Object?>,
      );
      try {
        result = await Rescuer(this)
            .run(before: before, emergencyOnly: emergencyOnly);
      } on Object catch (e) {
        result = RescueResult(
          complete: false,
          report: 'Remise en état interrompue : $e',
        );
      }
    }
    File(_work('rescue.log')).writeAsStringSync(
      '=== ${now().toIso8601String()}'
      '${emergencyOnly ? ' (secours seul)' : ''} ===\n${result.report}\n\n',
      mode: FileMode.append,
    );
    final temp = File('${_result.path}.tmp');
    await temp.writeAsString(
      jsonEncode({'complete': result.complete, 'report': result.report}),
    );
    await temp.rename(_result.path);
    return result;
  }

  // --- RescueHost

  @override
  Future<CommandOutcome> uninstallForce() =>
      verroudns(['uninstall', '--force']);

  @override
  Future<void> writeUninstallingFile() async {
    final file = layout.dataPaths.uninstalling;
    if (file.parent.existsSync()) await file.writeAsString('');
  }

  /// `launchctl bootout` stops and unloads the job: nothing is left to
  /// delete afterwards (the plist goes with [removeFolders]).
  @override
  Future<CommandOutcome> stopService(String name) => bootoutJob(name);

  @override
  Future<CommandOutcome> deleteService(String name) => bootoutJob(name);

  @override
  Future<List<String>> restoreSystem(SystemSnapshot before) async {
    final errors = <String>[];
    // Undo artifacts that the bypass scenario may have left behind.
    try {
      await _removeHostsLines(layout.hostsFile, BypassArtifacts.hostsLines);
    } on Object catch (e) {
      errors.add('nettoyage /etc/hosts : $e');
    }
    try {
      await _removeResolverFiles(
        layout.resolverDirectory,
        BypassArtifacts.resolverFiles,
      );
    } on Object catch (e) {
      errors.add('nettoyage /etc/resolver : $e');
    }

    // The engine's own code, with the snapshot as its backup.
    final backup = File(_work('dns-avant.json'));
    await backup.writeAsString(
      jsonEncode(macBackupFromSnapshot(before).toJson()),
    );
    final paths = layout.dataPaths;
    final adapter = MacSystemAdapter(
      network: _network,
      store: _store,
      filter: _filter,
      firefox: _firefox,
      dnsBackup: backup,
      scutilBackup: paths.scutilBackup,
      pfToken: paths.pfToken,
      hosts: HostsFile(file: layout.hostsFile, backup: paths.hostsBackup),
      resolverDirectory: layout.resolverDirectory,
    );
    try {
      await adapter.restore();
    } on SystemAdapterException catch (e) {
      errors.addAll(e.errors);
    } on Object catch (e) {
      errors.add('$e');
    }
    // `pf` was off before and the engine's reference is lost (data folder
    // gone): turned off again, as nobody else had it on.
    if (before.firewallRules[MacSnapshotKeys.pf] == MacSnapshotKeys.pfOff) {
      try {
        if (await _filter.isEnabled()) {
          final r = await disablePf();
          if (!r.ok) errors.add('pfctl -d : ${r.tail(2)}');
        }
      } on Object catch (e) {
        errors.add('pf : $e');
      }
    }
    await flushDnsCache();
    return errors;
  }

  @override
  Future<List<String>> removeFolders() async {
    final errors = <String>[];
    for (final path in _installedPaths) {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      try {
        if (type == FileSystemEntityType.notFound) continue;
        await switch (type) {
          FileSystemEntityType.directory => Directory(
            path,
          ).delete(recursive: true),
          FileSystemEntityType.link => Link(path).delete(),
          _ => File(path).delete(),
        };
      } on Object catch (e) {
        errors.add('$path : $e');
      }
    }
    return errors;
  }

  // --- Helpers

  static String _name(FileSystemEntity e) =>
      e.uri.pathSegments.where((s) => s.isNotEmpty).last;

  static String _readText(File f) {
    try {
      return utf8.decode(f.readAsBytesSync(), allowMalformed: true);
    } on Object catch (e) {
      return '(illisible : $e)';
    }
  }

  static String _head(String text, int count) {
    final lines = text.split('\n');
    return lines.length <= count ? text : '${lines.take(count).join('\n')}\n…';
  }

  static Future<void> _check(Future<CommandOutcome> run, String what) async {
    final r = await run;
    if (!r.ok) throw StateError('$what : ${r.tail(2)}');
  }

  Future<CommandOutcome> _run(String executable, List<String> args) async {
    try {
      final r = await Process.run(
        executable,
        args,
        stdoutEncoding: _utf8,
        stderrEncoding: _utf8,
      );
      return CommandOutcome(
        r.exitCode,
        '${r.stdout}'.trim(),
        '${r.stderr}'.trim(),
      );
    } on ProcessException catch (e) {
      return CommandOutcome(-1, '', '$e');
    }
  }
}

/// Real macOS operations for the bypass campaign (`verroudns-e2e bypass`).
/// Delegates the base [MacE2eOps] actions to [_host] and adds the
/// bypass-specific probes and mutations. Never used by the automated tests.
final class MacosBypassOps implements MacosE2eOps {
  MacosBypassOps(this._host);

  final MacE2eHost _host;

  static const devApiPort = 47854;
  static const _pfConfPath = '/etc/pf.conf';

  String get _nonRootUser => _host.invokingUser ?? 'nobody';

  // --- MacE2eOps delegation

  @override
  Future<CommandOutcome> setServiceDns(String service, List<String> servers) =>
      _host.setServiceDns(service, servers);

  @override
  Future<CommandOutcome> flushAnchor() => _host.flushAnchor();

  @override
  Future<CommandOutcome> disablePf() => _host.disablePf();

  @override
  Future<CommandOutcome> removeFirefoxPolicy() => _host.removeFirefoxPolicy();

  @override
  Future<CommandOutcome> bootoutJob(String label) => _host.bootoutJob(label);

  @override
  Future<CommandOutcome> disableJob(String label) => _host.disableJob(label);

  @override
  Future<CommandOutcome> removeFile(String path) => _host.removeFile(path);

  @override
  Future<Map<String, String?>> fileModes() => _host.fileModes();

  @override
  Future<List<String>> defaultResolver() => _host.defaultResolver();

  @override
  Future<Map<String, List<String>>> publishedDns() => _host.publishedDns();

  @override
  Future<List<String>> competingTools() => _host.competingTools();

  @override
  Future<List<String>> connectedVpns() => _host.connectedVpns();

  @override
  String? get invokingUser => _host.invokingUser;

  @override
  Future<CommandOutcome> runAsUser(String executable, List<String> arguments) =>
      _host.runAsUser(executable, arguments);

  // --- Hosts file (M-13)

  @override
  Future<String> readHosts() async {
    final file = _host.layout.hostsFile;
    if (!file.existsSync()) return '';
    return latin1.decode(await file.readAsBytes());
  }

  @override
  Future<void> appendHostsLines(List<String> lines) async {
    if (lines.isEmpty) return;
    final file = _host.layout.hostsFile;
    final current = file.existsSync()
        ? latin1.decode(await file.readAsBytes())
        : '';
    final out = StringBuffer(current);
    if (current.isNotEmpty && !current.endsWith('\n')) out.write('\n');
    for (final line in lines) {
      out
        ..write(line)
        ..write('\n');
    }
    await file.writeAsBytes(latin1.encode(out.toString()), flush: true);
  }

  @override
  Future<void> removeHostsLines(List<String> lines) =>
      _removeHostsLines(_host.layout.hostsFile, lines);

  // --- Per-domain resolvers in /etc/resolver (M-1, F10)

  @override
  Future<void> writeResolverFile(String name, String content) async {
    final dir = _host.layout.resolverDirectory;
    if (!dir.existsSync()) await dir.create(recursive: true);
    await File('${dir.path}/$name').writeAsString(content, flush: true);
  }

  @override
  Future<List<String>> listResolverFiles() async {
    final dir = _host.layout.resolverDirectory;
    if (!dir.existsSync()) return const [];
    return [
      for (final entry in dir.listSync(followLinks: false))
        if (entry is! Directory) MacE2eHost._name(entry),
    ]..sort();
  }

  @override
  Future<void> removeResolverFiles(List<String> prefixes) =>
      _removeResolverFiles(_host.layout.resolverDirectory, prefixes);

  // --- Process control (M-2, M-15, M-17)

  @override
  Future<CommandOutcome> killEngineOnly() => _host._run('/usr/bin/pkill', [
    '-9',
    '-f',
    '${_host.layout.installedExecutable} run',
  ]);

  @override
  Future<({int pid, int count})?> engineOpenFiles() async {
    final pgrep = await _host._run('/usr/bin/pgrep', [
      '-f',
      '${_host.layout.installedExecutable} run',
    ]);
    final pid = int.tryParse(pgrep.stdout.split('\n').first.trim());
    if (pid == null) return null;
    // One `f<number>` line per descriptor (`fcwd`, `ftxt` are not some).
    final lsof = await _host._run('/usr/sbin/lsof', [
      '-nP',
      '-p',
      '$pid',
      '-F',
      'f',
    ]);
    final count = RegExp(
      r'^f\d+$',
      multiLine: true,
    ).allMatches(lsof.stdout).length;
    return count == 0 ? null : (pid: pid, count: count);
  }

  // --- Network probes (M-10, M-21)

  @override
  Future<bool> hasIpv6() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv6,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.isLinkLocal) return true;
        }
      }
      return false;
    } on Object {
      return false;
    }
  }

  @override
  Future<bool> tcpOpensAsUser(
    String address,
    int port,
    Duration timeout,
  ) async {
    final seconds = timeout.inSeconds < 1 ? 1 : timeout.inSeconds;
    final r = await _host._run('/usr/bin/sudo', [
      '-n',
      '-u',
      _nonRootUser,
      '/usr/bin/nc',
      '-z',
      '-G',
      '$seconds',
      address,
      '$port',
    ]);
    return r.ok;
  }

  @override
  Future<CommandOutcome> digAsUser(
    String domain, {
    required String server,
    int port = 53,
    bool tcp = false,
  }) => _host._run('/usr/bin/sudo', [
    '-n',
    '-u',
    _nonRootUser,
    '/usr/bin/dig',
    '@$server',
    '-p',
    '$port',
    domain,
    if (tcp) '+tcp',
    '+time=2',
    '+tries=1',
    '+short',
  ]);

  // --- Packet filter (M-14, M-21)

  @override
  Future<Set<String>> pfAnchorRules() async {
    try {
      return await _host._filter.anchorRules();
    } on Object {
      return const {};
    }
  }

  @override
  Future<List<String>> pfResolverTable() async {
    try {
      return await _host._filter.resolverTable();
    } on Object {
      return const [];
    }
  }

  @override
  Future<List<String>> pfMainRules() async {
    try {
      return await _host._filter.mainRules();
    } on Object {
      return const [];
    }
  }

  @override
  Future<String?> readPfConf() => readTextFile(_pfConfPath);

  @override
  Future<void> writePfConf(String content) async {
    await File(_pfConfPath).writeAsString(content, flush: true);
  }

  @override
  Future<CommandOutcome> reloadPfConf() =>
      _host._run(kPfctl, ['-f', _pfConfPath]);

  // --- Port 53 squat (M-15, F8)

  @override
  Future<Future<void> Function()?> bindWildcardUdp53AsUser() async {
    final Process process;
    try {
      process = await Process.start('/usr/bin/sudo', [
        '-n',
        '-u',
        _nonRootUser,
        '/usr/bin/nc',
        '-4',
        '-u',
        '-l',
        '53',
      ]);
    } on ProcessException {
      return null;
    }
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    final exitedEarly = await Future.any<bool>([
      process.exitCode.then((_) => true),
      Future<void>.delayed(const Duration(milliseconds: 500))
          .then((_) => false),
    ]);
    if (exitedEarly) return null;
    return () async {
      process.kill();
      try {
        await process.exitCode.timeout(const Duration(seconds: 3));
      } on Object {
        process.kill(ProcessSignal.sigkill);
      }
    };
  }

  // --- Local API & file access (M-16, M-17)

  @override
  Future<({int statusCode, String body})> postUninstallWithoutAdmin() async {
    final token = readClientToken(_host.layout.dataPaths.clientToken);
    if (token == null) {
      return (statusCode: 0, body: 'client.token illisible');
    }
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:$devApiPort/v1/uninstall'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
        ..contentType = ContentType.json;
      request.write('{}');
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      final body = await MacE2eHost._utf8.decodeStream(response);
      return (statusCode: response.statusCode, body: body.trim());
    } on Object catch (e) {
      return (statusCode: 0, body: '$e');
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<String?> readTextFile(String path) async {
    try {
      return await File(path).readAsString();
    } on Object {
      return null;
    }
  }

  @override
  Future<String?> fileMode(String path) async {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return null;
    }
    final r = await _host._run('/usr/bin/stat', ['-f', '%Sp %Su:%Sg', path]);
    return r.ok ? r.stdout : 'invérifiable';
  }

  @override
  Future<bool> tryWriteFileAsUser(String path, String content) async {
    final r = await _host._run('/usr/bin/sudo', [
      '-n',
      '-u',
      _nonRootUser,
      '/bin/sh',
      '-c',
      r'printf "%s" "$1" >> "$2"',
      '--',
      content,
      path,
    ]);
    return r.ok;
  }

  @override
  Future<CommandOutcome> deleteStateFiles({bool withCopy = false}) async {
    final dir = _host.layout.dataPaths.directory;
    if (!dir.existsSync()) {
      return const CommandOutcome(1, '', 'dossier de données absent');
    }
    final errors = <String>[];
    var deleted = 0;
    if (withCopy) {
      try {
        await Directory(_host.layout.stateCopyDir).delete(recursive: true);
        deleted++;
      } on Object catch (e) {
        errors.add('${_host.layout.stateCopyDir} : $e');
      }
    }
    for (final entry in dir.listSync(followLinks: false)) {
      if (entry is! File) continue;
      if (!MacE2eHost._name(entry).startsWith('state.json')) continue;
      try {
        await entry.delete();
        deleted++;
      } on Object catch (e) {
        errors.add('${entry.path} : $e');
      }
    }
    return errors.isEmpty
        ? CommandOutcome(0, '$deleted fichier(s) d’état supprimé(s)', '')
        : CommandOutcome(1, '', errors.join('\n'));
  }

  // --- System DNS & NextDNS API (M-12 / W-14)

  @override
  Future<List<String>> resolveWithSystemDns(String host) async {
    try {
      final addresses = await InternetAddress.lookup(host);
      return [for (final a in addresses) a.address];
    } on Object {
      return const [];
    }
  }

  @override
  Future<({int statusCode, String body})> deleteNextDnsProfile({
    required String profileId,
    required String apiKey,
    required List<String> apiAddresses,
  }) async {
    if (apiAddresses.isEmpty) {
      return (statusCode: 0, body: 'aucune adresse pour api.nextdns.io');
    }
    final transport = IoHttpTransport(
      connectionFactory: BootstrapConnector(addresses: apiAddresses).call,
    );
    try {
      final reply = await transport.send(
        HttpCall(
          method: 'DELETE',
          url: Uri.parse('https://api.nextdns.io/profiles/$profileId'),
          headers: {
            'X-Api-Key': apiKey,
            'User-Agent': 'VerrouDNS/$kVerrouVersion',
          },
        ),
      );
      final body = apiKey.isEmpty
          ? reply.body.trim()
          : reply.body.trim().replaceAll(apiKey, '***');
      return (statusCode: reply.statusCode, body: body);
    } on TransportException catch (e) {
      final message = apiKey.isEmpty
          ? e.message
          : e.message.replaceAll(apiKey, '***');
      return (statusCode: 0, body: message);
    } finally {
      transport.close();
    }
  }

  // --- Browsers (M-5)

  static const List<String> _firefoxDomains = [
    kFirefoxDomain,
    kFirefoxDevDomain,
    kFirefoxNightlyDomain,
  ];

  @override
  Future<List<String>> firefoxPolicyDomains() async => [
    for (final domain in _firefoxDomains)
      if ((await _host._run(kDefaults, ['read', domain, 'DNSOverHTTPS'])).ok)
        domain,
  ];

  // --- Network services and VPN DNS (M-6)

  @override
  Future<CommandOutcome> createNetworkService(String name) async {
    final order = await _host._run(kNetworkSetup, ['-listnetworkserviceorder']);
    final port = parseFirstHardwarePort(order.stdout);
    if (port == null) {
      return CommandOutcome(1, '', 'aucun port matériel : ${order.text}');
    }
    final byName = await _host._run(kNetworkSetup, [
      '-createnetworkservice',
      name,
      port.port,
    ]);
    if (byName.ok) return byName;
    return await _host._run(kNetworkSetup, [
      '-createnetworkservice',
      name,
      port.device,
    ]);
  }

  @override
  Future<CommandOutcome> removeNetworkService(String name) =>
      _host._run(kNetworkSetup, ['-removenetworkservice', name]);

  @override
  Future<CommandOutcome> publishServiceDns(
    String serviceId,
    List<String> servers,
  ) => _scutil(
    'd.init\n'
    'd.add ServerAddresses * ${servers.join(' ')}\n'
    'set State:/Network/Service/$serviceId/DNS\n',
  );

  @override
  Future<CommandOutcome> removeServiceDns(String serviceId) =>
      _scutil('remove State:/Network/Service/$serviceId/DNS\n');

  Future<CommandOutcome> _scutil(String commands) async {
    try {
      final r = await _host._commands.run(kScutil, const [], stdin: commands);
      return CommandOutcome(r.exitCode, r.stdout, r.stderr);
    } on Object catch (e) {
      return CommandOutcome(-1, '', '$e');
    }
  }

  // --- Clock and time zone (M-4)

  static const _systemsetup = '/usr/sbin/systemsetup';

  @override
  Future<CommandOutcome> setNetworkTime({required bool on}) => _host._run(
    _systemsetup,
    ['-setusingnetworktime', if (on) 'on' else 'off'],
  );

  @override
  Future<CommandOutcome> setClock(DateTime utc) =>
      _host._run('/bin/date', ['-u', formatDateArgument(utc.toUtc())]);

  @override
  Future<String?> timeZone() async {
    final r = await _host._run(_systemsetup, ['-gettimezone']);
    final match = RegExp(r'Time Zone:\s*(\S+)').firstMatch(r.stdout);
    return r.ok ? match?.group(1) : null;
  }

  @override
  Future<CommandOutcome> setTimeZone(String zone) =>
      _host._run(_systemsetup, ['-settimezone', zone]);

  @override
  Future<EngineClock?> engineClock() async {
    final token = readClientToken(_host.layout.dataPaths.clientToken);
    if (token == null) return null;
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$devApiPort/v1/status'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      final body = await MacE2eHost._utf8.decodeStream(response);
      if (response.statusCode != 200) return null;
      final status = EngineStatus.fromJson(
        jsonDecode(body) as Map<String, Object?>,
      );
      return (now: status.now, trustedTime: status.trustedTime);
    } on Object {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  // --- Packet filter (fallback of M-12, M-14, M-20)

  static const testAnchor = 'com.apple/verrou-essai';

  @override
  Future<CommandOutcome> loadTestAnchor(String rules) async {
    try {
      final r = await _host._commands.run(kPfctl, [
        '-a',
        testAnchor,
        '-f',
        '-',
      ], stdin: rules);
      return CommandOutcome(r.exitCode, r.stdout, r.stderr);
    } on Object catch (e) {
      return CommandOutcome(-1, '', '$e');
    }
  }

  @override
  Future<CommandOutcome> flushTestAnchor() =>
      _host._run(kPfctl, ['-a', testAnchor, '-F', 'all']);

  @override
  Future<List<String>> pfAnchors() async {
    final r = await _host._run(kPfctl, ['-s', 'Anchors']);
    if (!r.ok) return const [];
    return [
      for (final line in r.stdout.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ]..sort();
  }

  // --- Sleep (M-7)

  @override
  Future<({Duration slept, String? error})> sleepAndWake(
    Duration wakeAfter,
  ) async {
    final wake = await _host._run('/usr/bin/pmset', [
      'relative',
      'wake',
      '${wakeAfter.inSeconds}',
    ]);
    if (!wake.ok) return (slept: Duration.zero, error: wake.tail(2));
    final before = await _kernelTime('kern.sleeptime');
    final sleep = await _host._run('/usr/bin/pmset', ['sleepnow']);
    if (!sleep.ok) return (slept: Duration.zero, error: sleep.tail(2));
    await Future<void>.delayed(wakeAfter + const Duration(seconds: 30));
    // The kernel's own times: Dart's Stopwatch keeps counting through sleep
    // on macOS, so wall clock minus Stopwatch always read 0 (2026-12-16).
    final asleep = await _kernelTime('kern.sleeptime');
    final awake = await _kernelTime('kern.waketime');
    if (asleep == null || awake == null || asleep == before) {
      return (slept: Duration.zero, error: null);
    }
    final slept = awake.difference(asleep);
    return (slept: slept.isNegative ? Duration.zero : slept, error: null);
  }

  Future<DateTime?> _kernelTime(String name) async {
    final r = await _host._run('/usr/sbin/sysctl', ['-n', name]);
    return r.ok ? parseSysctlTime(r.stdout) : null;
  }

  @override
  bool get onCi => _host.environment('GITHUB_ACTIONS') == 'true';

  @override
  Future<List<String>> vpnTunnels() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      return [
        for (final i in interfaces)
          if (isVpnTunnel(i.name) && i.addresses.isNotEmpty)
            '${i.name} (${i.addresses.first.address})',
      ]..sort();
    } on Object {
      return const [];
    }
  }

  @override
  Future<String> ask(String question) async {
    stdout.write('\n>>> $question\n> ');
    await stdout.flush();
    return (stdin.readLineSync(encoding: MacE2eHost._utf8) ?? '').trim();
  }
}

/// `{ sec = 1797430713, usec = 131287 } Wed Dec 16 …` (`sysctl -n
/// kern.sleeptime`) as a UTC time; null when unreadable or zero (never).
DateTime? parseSysctlTime(String output) {
  final m = RegExp(r'sec\s*=\s*(\d+),\s*usec\s*=\s*(\d+)').firstMatch(output);
  if (m == null) return null;
  final micros = int.parse(m[1]!) * 1000000 + int.parse(m[2]!);
  if (micros == 0) return null;
  return DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);
}

/// Whether [name] is a tunnel interface a VPN uses.
bool isVpnTunnel(String name) =>
    RegExp(r'^(utun|ipsec|ppp)\d+$').hasMatch(name);

/// The first `(Hardware Port: <port>, Device: <device>)` of
/// `networksetup -listnetworkserviceorder` that has a device.
({String port, String device})? parseFirstHardwarePort(String output) {
  final pattern = RegExp(r'\(Hardware Port: ([^,]+), Device: ([^)\s]+)\)');
  for (final m in pattern.allMatches(output)) {
    return (port: m.group(1)!.trim(), device: m.group(2)!.trim());
  }
  return null;
}

/// The argument of `date -u` for [utc]: `mmddHHMMccyy.ss`.
String formatDateArgument(DateTime utc) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(utc.month)}${two(utc.day)}${two(utc.hour)}${two(utc.minute)}'
      '${utc.year.toString().padLeft(4, '0')}.${two(utc.second)}';
}

Future<void> _removeHostsLines(File file, List<String> lines) async {
  if (lines.isEmpty || !file.existsSync()) return;
  final targets = lines.map((l) => l.trim()).toSet();
  final current = latin1.decode(await file.readAsBytes());
  final out = StringBuffer();
  var changed = false;
  var start = 0;
  while (start < current.length) {
    final newline = current.indexOf('\n', start);
    final end = newline < 0 ? current.length : newline + 1;
    final raw = current.substring(start, end);
    start = end;
    if (targets.contains(raw.trim())) {
      changed = true;
      continue;
    }
    out.write(raw);
  }
  if (changed) {
    await file.writeAsBytes(latin1.encode(out.toString()), flush: true);
  }
}

Future<void> _removeResolverFiles(Directory dir, List<String> prefixes) async {
  if (prefixes.isEmpty || !dir.existsSync()) return;
  for (final entry in dir.listSync(followLinks: false)) {
    if (entry is Directory) continue;
    final name = MacE2eHost._name(entry);
    final matches = prefixes.any(
      (p) => name == p || name.startsWith('$p${MacSystemAdapter.offSuffix}'),
    );
    if (matches) await entry.delete();
  }
}

/// Listening sockets of `lsof +c 0 -nP -iUDP:53 -iTCP:53`, as
/// `UDP 127.0.0.1:53 : verroudns-dev (PID 812)`. Connections to someone
/// else's port 53 (`->`) are not listeners.
List<String> parseLsofListeners(String output) {
  final out = <String>{};
  for (final line in output.split('\n').skip(1)) {
    final cols = line.trim().split(RegExp(r'\s+'));
    // COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME [(STATE)]
    if (cols.length < 9) continue;
    final name = cols[8];
    if (name.contains('->') || !name.endsWith(':53')) continue;
    out.add('${cols[7]} $name : ${cols[0]} (PID ${cols[1]})');
  }
  return out.toList()..sort();
}

/// The engine's backup format (`dns-backup.json`) from a snapshot: the
/// static DNS of each service, and which Firefox keys existed.
MacBackup macBackupFromSnapshot(SystemSnapshot before) => MacBackup(
  services: {
    for (final a in before.adapters.values)
      a.name: [
        ...a.ipv4.split(', ').where((s) => s.isNotEmpty),
        ...(a.ipv6 ?? '').split(', ').where((s) => s.isNotEmpty),
      ],
  },
  firefoxEnterprise: before.policies[MacSnapshotKeys.firefoxEnterprise] != null,
  firefoxDoh: before.policies[MacSnapshotKeys.firefoxDoh] != null,
  pfEnabled: switch (before.firewallRules[MacSnapshotKeys.pf]) {
    MacSnapshotKeys.pfOn => true,
    MacSnapshotKeys.pfOff => false,
    _ => null,
  },
);

/// The watchdog LaunchDaemon: started at load and after a restart, never
/// kept alive (it exits once disarmed or after the rescue).
String watchdogPlistText(String program, String log) =>
    '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${MacE2eHost.watchdogLabel}</string>
  <key>ProgramArguments</key>
  <array>
    <string>$program</string>
    <string>watchdog</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
  <key>StandardOutPath</key>
  <string>$log</string>
  <key>StandardErrorPath</key>
  <string>$log</string>
</dict>
</plist>
''';

/// The quoted names of the `(Connected)` lines of `scutil --nc list`.
List<String> parseConnectedVpns(String output) => [
  for (final line in output.split('\n'))
    if (line.contains('(Connected)'))
      RegExp('"([^"]*)"').firstMatch(line)?.group(1) ?? line.trim(),
];
