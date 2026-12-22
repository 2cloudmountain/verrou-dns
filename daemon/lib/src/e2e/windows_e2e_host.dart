import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/real_probes.dart';
import 'package:verroudns_daemon/src/e2e/rescue.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/net/bootstrap_connector.dart';
import 'package:verroudns_daemon/src/net/io_http_transport.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/ip_helper.dart';
import 'package:verroudns_daemon/src/system/windows/registry.dart';
import 'package:verroudns_daemon/src/system/windows/service_manager.dart';
import 'package:verroudns_daemon/src/system/windows/windows_host.dart' as win;
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_system_adapter.dart';

/// The real Windows machine for the system test (decision 012). Run by the
/// owner as administrator, or as SYSTEM by the rescue task. Never used by
/// the automated tests.
final class WindowsE2eHost
    with RealProbes
    implements E2eHost, RescueHost, WindowsE2eOps {
  WindowsE2eHost({
    required this.layout,
    required this.devBinary,
    Directory? workDir,
  }) : workDir = workDir ?? Directory(r'C:\ProgramData\VerrouDNS-e2e');

  final WindowsLayout layout;

  /// `build\verroudns-dev.exe`, or its copy in [workDir] for the rescue.
  final File devBinary;

  /// Where the rescue task finds its program and the snapshot taken before
  /// (SYSTEM and Administrators only).
  final Directory workDir;

  static const taskName = 'VerrouDNS-e2e-secours';
  static const systemTaskName = 'VerrouDNS-e2e-system';
  static const rescueWait = Duration(minutes: 8);
  static const devApiPort = 47854;

  final _network = Win32NetworkDns();
  final _registry = Win32Registry();
  final _services = Win32ServiceControl();
  final _killSwitch = KillSwitch.forPlatform();

  String _work(String name) => '${workDir.path}\\$name';

  File get beforeFile => File(_work('avant.json'));
  File get rescueExe => File(_work('verroudns-e2e.exe'));
  File get rescueDevBinary => File(_work('verroudns-dev.exe'));
  File get _marker => File(_work('rescue-started'));
  File get _request => File(_work('rescue-request.json'));
  File get _result => File(_work('rescue-result.json'));

  WindowsSystemAdapter _adapter(File dnsBackup) => WindowsSystemAdapter(
    network: _network,
    registry: _registry,
    commands: ProcessCommandRunner(),
    dnsBackup: dnsBackup,
    hosts: HostsFile.system(backup: layout.dataPaths.hostsBackup),
    rulePrefixName: layout.baseName,
  );

  @override
  String get platformLabel => 'Windows';

  @override
  String get resumeCommand => r'.\build\verroudns-e2e.exe resume';

  @override
  bool get isAdmin => win.isElevated();

  @override
  String? environment(String name) => Platform.environment[name];

  // --- Binary

  @override
  Future<String?> devBinaryVersion() async {
    if (!devBinary.existsSync()) return null;
    final r = await Process.run(devBinary.path, [
      'version',
    ], stdoutEncoding: _utf8);
    return '${r.stdout}'.trim();
  }

  /// `verroudns` writes UTF-8; the default (system code page) would turn
  /// « Clé » into « ClÃ© » and break every text check (first real run,
  /// 2026-12-08).
  static const _utf8 = Utf8Codec(allowMalformed: true);

  @override
  bool get companionFilesPresent =>
      File('${devBinary.parent.path}\\${WindowsLayout.winswFileName}')
          .existsSync();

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
        'NEXTDNS_API_KEY': withApiKey
            ? Platform.environment['NEXTDNS_API_KEY'] ?? ''
            : '',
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
    final adapter = _adapter(layout.dataPaths.dnsBackup);
    final managed = adapter.managedAdapters();
    final dns = adapter.currentDns();
    final rules = adapter.firewallRules();
    return SystemSnapshot(
      adapters: {
        for (final a in managed)
          a.guid: AdapterSnapshot(
            name: a.friendlyName,
            ipv4: dns[a.guid]?.ipv4 ?? '',
            ipv6: dns[a.guid]?.ipv6,
            isUp: a.isUp,
          ),
      },
      firewallRules: {
        for (final rule in adapter.rules)
          rule.name: switch (rules[rule.name]) {
            null => 'absente',
            final data when rule.matches(data) => 'conforme',
            _ => 'incorrecte',
          },
      },
      policies: {
        for (final p in kBrowserPolicies)
          '${p.browser} ${p.name}': _registry.read(p.path, p.name)?.toString(),
      },
      services: {
        for (final name in serviceNames) name: _services.query(name)?.name,
      },
      paths: {
        for (final path in [
          layout.installDir,
          layout.dataDir,
          layout.stateCopyDir,
          _killSwitch.file.path,
        ])
          path:
              FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound,
      },
      port53: await win.port53Listeners(ProcessCommandRunner()),
    );
  }

  @override
  List<String> get serviceNames => [
    layout.guardianService,
    layout.engineService,
  ];

  @override
  Future<String?> port53Occupant() =>
      win.port53Occupant(ProcessCommandRunner());

  @override
  Future<String?> serviceSecurity(String service) async {
    final r = await _run('sc.exe', ['sdshow', service]);
    return r.ok ? r.stdout.trim() : null;
  }

  @override
  Future<Map<String, String>> errorLogs() async {
    final logs = layout.dataPaths.logs;
    if (!logs.existsSync()) return const {};
    return {
      for (final f in logs.listSync().whereType<File>())
        if (f.path.toLowerCase().endsWith('.err.log') && f.lengthSync() > 0)
          f.uri.pathSegments.last: _readText(f),
    };
  }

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
    for (final args in [
      ['queryex', layout.engineService],
      ['queryex', layout.guardianService],
      ['sdshow', layout.engineService],
    ]) {
      final r = await _run('sc.exe', args);
      out
        ..writeln('=== sc ${args.join(' ')} (code ${r.exitCode}) ===')
        ..writeln(r.text);
    }
    final rules = await _powershell(
      "Get-NetFirewallRule -Name '${layout.firewallRulePrefix}*' "
      '-ErrorAction SilentlyContinue '
      '| Format-List Name,Enabled,Action,Direction,Profile',
    );
    out
      ..writeln('=== Règles du pare-feu ===')
      ..writeln(rules.text);
    // A service still RUNNING after "Moteur arrêté" (kill switch, CI
    // 2026-12-16): which process is still alive, and what the service
    // manager saw.
    final processes = await _powershell(
      "Get-CimInstance Win32_Process -Filter \"Name LIKE 'verroudns%' "
      "OR Name LIKE 'WinSW%'\" "
      '| Format-List ProcessId,ParentProcessId,Name,CreationDate,CommandLine',
    );
    out
      ..writeln('=== Processus verroudns / WinSW ===')
      ..writeln(processes.text);
    final scm = await _powershell(
      "Get-WinEvent -FilterHashtable @{LogName='System'; "
      "ProviderName='Service Control Manager'} -MaxEvents 30 "
      '-ErrorAction SilentlyContinue '
      '| Format-Table -AutoSize -Wrap TimeCreated,Id,Message',
    );
    out
      ..writeln('=== Gestionnaire de services (30 derniers événements) ===')
      ..writeln(scm.text);
    final logs = layout.dataPaths.logs;
    final data = layout.dataPaths.directory;
    final archives = data.parent.existsSync()
        ? [
            for (final e in data.parent.listSync().whereType<Directory>())
              if (_name(e).startsWith('${_name(data)}-archive-')) e,
          ]
        : <Directory>[];
    // The latest archive keeps the logs of the engine that uninstalled.
    final logFolders = [
      if (archives.isNotEmpty)
        Directory(
          '${(archives..sort((x, y) => x.path.compareTo(y.path))).last.path}'
          r'\logs',
        ),
    ];
    for (final folder in logFolders) {
      out.writeln('=== Journaux archivés : ${folder.path} ===');
      if (!folder.existsSync()) continue;
      for (final f in folder.listSync().whereType<File>()) {
        if (!_name(f).toLowerCase().contains('wrapper')) continue;
        final lines = _readText(f).trimRight().split('\n');
        out
          ..writeln('=== ${_name(f)} (20 dernières lignes) ===')
          ..writeln(
            lines.sublist(lines.length > 20 ? lines.length - 20 : 0).join('\n'),
          );
      }
    }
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

  // --- Probes

  @override
  Future<void> flushDnsCache() => _run('ipconfig.exe', ['/flushdns']);

  // --- Bypass attempts

  @override
  Future<CommandOutcome> setAdapterDns(String adapterName, String server) =>
      _powershell(
        'Set-DnsClientServerAddress -InterfaceAlias ${_quote(adapterName)} '
        '-ServerAddresses ${_quote(server)}',
      );

  @override
  Future<CommandOutcome> disableFirewallRule(String name) =>
      _powershell('Disable-NetFirewallRule -Name ${_quote(name)}');

  @override
  Future<CommandOutcome> removeFirewallRule(String name) => _powershell(
    '\$r = Get-NetFirewallRule -Name ${_quote(name)} '
    '-ErrorAction SilentlyContinue; '
    r'if ($r) { $r | Remove-NetFirewallRule -ErrorAction Stop }; exit 0',
  );

  @override
  Future<CommandOutcome> addAllowUdp53Rule(String name) => _powershell(
    'New-NetFirewallRule -Name ${_quote(name)} '
    '-DisplayName ${_quote(name)} -Direction Outbound -Action Allow '
    '-Protocol UDP -RemotePort 53 | Out-Null',
  );

  @override
  Future<CommandOutcome> narrowFirewallRule(
    String name,
    String option,
    String value,
  ) => _powershell(
    'Set-NetFirewallRule -Name ${_quote(name)} -$option ${_quote(value)}',
  );

  @override
  Future<CommandOutcome> removeChromePolicy() => _powershell(
    r"Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Google\Chrome' "
    '-Name DnsOverHttpsMode',
  );

  @override
  Future<CommandOutcome> removePolicyValue(String path, String valueName) =>
      _powershell(
        'Remove-ItemProperty -Path ${_quote('HKLM:\\$path')} '
        '-Name ${_quote(valueName)} -ErrorAction Stop',
      );

  @override
  Future<CommandOutcome> removePolicyKey(String path) => _powershell(
    'Remove-Item -Path ${_quote('HKLM:\\$path')} -Recurse -ErrorAction Stop',
  );

  @override
  Future<CommandOutcome> serviceControl(List<String> arguments) =>
      _run('sc.exe', arguments);

  @override
  Future<CommandOutcome> killEngineProcesses() =>
      _run('taskkill.exe', ['/F', '/IM', layout.executableName]);

  @override
  Future<String> readHosts() async {
    final file = HostsFile.systemPath();
    if (!file.existsSync()) return '';
    return latin1.decode(await file.readAsBytes());
  }

  @override
  Future<void> appendHostsLines(List<String> lines) async {
    if (lines.isEmpty) return;
    final file = HostsFile.systemPath();
    final current = file.existsSync()
        ? latin1.decode(await file.readAsBytes())
        : '';
    final out = StringBuffer(current);
    if (current.isNotEmpty && !current.endsWith('\n')) out.write('\r\n');
    for (final line in lines) {
      out
        ..write(line)
        ..write('\r\n');
    }
    await file.writeAsBytes(latin1.encode(out.toString()), flush: true);
  }

  @override
  Future<void> removeHostsLines(List<String> lines) async {
    final file = HostsFile.systemPath();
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

  @override
  Future<CommandOutcome> addNrptRule(String namespace, String nameServer) =>
      _powershell(
        'Add-DnsClientNrptRule -Namespace ${_quote(namespace)} '
        '-NameServers ${_quote(nameServer)} | Out-Null',
      );

  @override
  Future<List<String>> nrptNamespaces() async {
    final r = await _powershell(
      'Get-DnsClientNrptRule -ErrorAction SilentlyContinue '
      r'| ForEach-Object { $_.Namespace }',
    );
    if (!r.ok || r.stdout.isEmpty) return const [];
    return [
      for (final line in r.stdout.split(RegExp(r'\r?\n')))
        if (line.trim().isNotEmpty) line.trim(),
    ];
  }

  @override
  Future<CommandOutcome> removeNrptRules(List<String> namespaces) {
    final list = namespaces.map(_quote).join(',');
    return _powershell(
      '\$targets = @($list); '
      'Get-DnsClientNrptRule -ErrorAction SilentlyContinue '
      '| Where-Object { '
      r'(@($_.Namespace) | Where-Object { $targets -contains $_ }).Count '
      '-gt 0 } '
      '| Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue; '
      'exit 0',
    );
  }

  @override
  Future<Future<void> Function()?> bindWildcardUdp53() async {
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        53,
        reuseAddress: false,
      );
      return () async => socket.close();
    } on SocketException {
      return null;
    }
  }

  @override
  Future<({int statusCode, String body})> postUninstallWithoutAdmin() async {
    final token = readClientToken(layout.dataPaths.clientToken);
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
      final body = await _utf8.decodeStream(response);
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
  Future<bool> tryWriteFile(String path, String content) async {
    try {
      await File(path).writeAsString(content, flush: true);
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<bool> canListDirectory(String path) async {
    try {
      Directory(path).listSync();
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<List<String>?> fileAclSids(String path) async {
    final r = await _powershell(
      '(Get-Acl -LiteralPath ${_quote(path)} -ErrorAction Stop).Access '
      '| ForEach-Object { '
      r'$_.IdentityReference.Translate('
      '[System.Security.Principal.SecurityIdentifier]).Value }',
    );
    if (!r.ok) return null;
    return [
      for (final line in r.stdout.split(RegExp(r'\r?\n')))
        if (line.trim().isNotEmpty) line.trim(),
    ];
  }

  @override
  Future<bool> fileExists(String path) async => File(path).existsSync();

  @override
  Future<CommandOutcome> renameFile(String path, String newName) => _powershell(
    'Rename-Item -LiteralPath ${_quote(path)} '
    '-NewName ${_quote(newName)} -ErrorAction Stop',
  );

  @override
  Future<void> deleteMatchingFiles(String directory, String pattern) async {
    await _powershell(
      'Get-ChildItem -LiteralPath ${_quote(directory)} '
      '-Filter ${_quote(pattern)} -ErrorAction SilentlyContinue '
      '| Remove-Item -Force -ErrorAction SilentlyContinue; exit 0',
    );
  }

  static String _serviceKey(String service) =>
      'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\$service';

  @override
  Future<CommandOutcome> serviceKeySddl(String service) {
    final subKey = r'SYSTEM\CurrentControlSet\Services\' + service;
    return _powershell(
      r"$ErrorActionPreference = 'Stop'; "
      r'$k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('
      '${_quote(subKey)}, '
      '[Microsoft.Win32.RegistryKeyPermissionCheck]::ReadSubTree, '
      '[System.Security.AccessControl.RegistryRights]::ReadPermissions); '
      r"$k.GetAccessControl('Access').GetSecurityDescriptorSddlForm('Access')",
    );
  }

  @override
  Future<int?> serviceStartValue(String service) async {
    final r = await _powershell(
      'Get-ItemPropertyValue -LiteralPath '
      '${_quote(_serviceKey(service))} -Name Start -ErrorAction Stop',
    );
    if (!r.ok) return null;
    return int.tryParse(r.stdout.trim());
  }

  @override
  Future<CommandOutcome> setServiceStartValue(String service, int value) =>
      _powershell(
        'Set-ItemProperty -LiteralPath ${_quote(_serviceKey(service))} '
        '-Name Start -Value $value -ErrorAction Stop',
      );

  @override
  Future<CommandOutcome> takeOwnership(String path) =>
      _run('takeown.exe', ['/f', path, '/a']);

  @override
  Future<CommandOutcome> runAsSystem(String commandLine) async {
    assert(
      commandLine.length < 250,
      'commandLine must be shorter than 250 characters',
    );
    final created = await _run('schtasks.exe', [
      '/create',
      '/ru',
      'SYSTEM',
      '/sc',
      'once',
      '/st',
      '00:00',
      '/f',
      '/tn',
      systemTaskName,
      '/tr',
      commandLine,
    ]);
    if (!created.ok) return created;
    try {
      final started = await _run('schtasks.exe', [
        '/run',
        '/tn',
        systemTaskName,
      ]);
      if (!started.ok) return started;
      final end = now().add(const Duration(seconds: 60));
      while (now().isBefore(end)) {
        await this.sleep(const Duration(seconds: 1));
        final query = await _run('schtasks.exe', [
          '/query',
          '/tn',
          systemTaskName,
          '/fo',
          'csv',
          '/v',
        ]);
        if (!query.ok || !_isTaskRunning(query.stdout)) break;
      }
      return started;
    } finally {
      await _run('schtasks.exe', ['/delete', '/tn', systemTaskName, '/f']);
    }
  }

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
    if (!workDir.existsSync()) {
      workDir.createSync(recursive: true);
      // SYSTEM runs the program in here: no one else may replace it.
      // Well-known SIDs: S-1-5-18 SYSTEM, S-1-5-32-544 Administrators.
      final acl = await _run('icacls.exe', [
        workDir.path,
        '/inheritance:r',
        '/grant:r',
        '*S-1-5-18:(OI)(CI)F',
        '*S-1-5-32-544:(OI)(CI)F',
      ]);
      if (!acl.ok) {
        throw StateError('icacls ${workDir.path} : ${acl.tail(2)}');
      }
    }
    for (final f in [_marker, _request, _result]) {
      if (f.existsSync()) f.deleteSync();
    }
    await File(Platform.resolvedExecutable).copy(rescueExe.path);
    await devBinary.copy(rescueDevBinary.path);
    await beforeFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(before.toJson()),
    );
  }

  @override
  Future<void> armWatchdog(DateTime deadline) async {
    final r = await _powershell(_registerTaskScript(deadline));
    if (!r.ok) throw StateError('minuterie de sécurité : ${r.tail(3)}');
  }

  @override
  Future<void> disarmWatchdog() => _powershell(
    'Unregister-ScheduledTask -TaskName $taskName -Confirm:\$false '
    '-ErrorAction SilentlyContinue',
  );

  @override
  bool get rescueStarted => _marker.existsSync();

  @override
  Future<RescueResult> runRescue({bool emergencyOnly = false}) async {
    if (!rescueStarted) {
      if (_result.existsSync()) _result.deleteSync();
      await _request.writeAsString(
        jsonEncode({'emergencyOnly': emergencyOnly}),
      );
      // Registered far ahead, then started at once.
      await armWatchdog(now().add(const Duration(days: 1)));
      final start = await _powershell(
        'Start-ScheduledTask -TaskName $taskName',
      );
      if (!start.ok) {
        return RescueResult(
          complete: false,
          report: 'Tâche $taskName non lancée : ${start.tail(3)}',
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
    // The task may still be writing: read until the JSON is whole.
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

  /// Body of `verroudns-e2e rescue-system`, run by the task as SYSTEM.
  Future<RescueResult> rescueAsSystem() async {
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
            'impossible, suivre la checklist, section G.',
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
    final stamp = now().toIso8601String();
    File(_work('rescue.log')).writeAsStringSync(
      '=== $stamp${emergencyOnly ? ' (secours seul)' : ''} ===\n'
      '${result.report}\n\n',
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

  @override
  Future<CommandOutcome> stopService(String name) =>
      _run('sc.exe', ['stop', name]);

  @override
  Future<CommandOutcome> deleteService(String name) =>
      _run('sc.exe', ['delete', name]);

  @override
  Future<List<String>> restoreSystem(SystemSnapshot before) async {
    final errors = <String>[];
    // Undo artifacts that the bypass scenario may have left behind.
    try {
      await removeHostsLines(BypassArtifacts.hostsLines);
    } on Object catch (e) {
      errors.add('nettoyage hosts : $e');
    }
    final nrpt = await removeNrptRules(BypassArtifacts.nrptNamespaces);
    if (!nrpt.ok) errors.add('nettoyage NRPT : ${nrpt.tail(2)}');
    final allow = await removeFirewallRule(BypassArtifacts.allowUdp53Rule);
    if (!allow.ok) {
      errors.add(
        'nettoyage ${BypassArtifacts.allowUdp53Rule} : ${allow.tail(2)}',
      );
    }

    // The engine's own code, with the DNS of the snapshot as its backup.
    final backup = File(_work('dns-avant.json'));
    await backup.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'adapters': {
          for (final MapEntry(:key, :value) in before.adapters.entries)
            key: {'name': value.name, 'ipv4': value.ipv4, 'ipv6': value.ipv6},
        },
      }),
    );
    try {
      await _adapter(backup).restore();
    } on SystemAdapterException catch (e) {
      errors.addAll(e.errors);
    } on Object catch (e) {
      errors.add('$e');
    }
    await flushDnsCache();
    return errors;
  }

  @override
  Future<List<String>> removeFolders() async {
    final errors = <String>[];
    for (final path in [
      layout.dataDir,
      layout.stateCopyDir,
      layout.installDir,
    ]) {
      final dir = Directory(path);
      if (!dir.existsSync()) continue;
      try {
        await dir.delete(recursive: true);
      } on Object catch (e) {
        errors.add('$path : $e');
      }
    }
    return errors;
  }

  // --- Helpers

  String _registerTaskScript(DateTime deadline) {
    final at = deadline.toIso8601String().split('.').first;
    final exe = _quote(rescueExe.path);
    // Starts late when the machine was off (after a reboot), runs as
    // SYSTEM (the name schtasks /ru accepted, checklist G), never twice.
    const settings =
        '-StartWhenAvailable -AllowStartIfOnBatteries '
        '-DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew '
        '-ExecutionTimeLimit (New-TimeSpan -Minutes 15)';
    const principal =
        "-UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest";
    const register =
        r'-Action $a -Trigger $t -Settings $s -Principal $p -Force';
    return [
      '\$a = New-ScheduledTaskAction -Execute $exe -Argument rescue-system',
      "\$t = New-ScheduledTaskTrigger -Once -At ([datetime]'$at')",
      '\$s = New-ScheduledTaskSettingsSet $settings',
      '\$p = New-ScheduledTaskPrincipal $principal',
      'Register-ScheduledTask -TaskName $taskName $register | Out-Null',
    ].join('; ');
  }

  static String _quote(String text) => "'${text.replaceAll("'", "''")}'";

  static bool _isTaskRunning(String csv) {
    final lines = [
      for (final line in csv.split(RegExp(r'\r?\n')))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    if (lines.length < 2) return false;
    final runningPattern = RegExp('[,;]"(Running|En cours[^"]*)"');
    return lines.skip(1).any(runningPattern.hasMatch);
  }

  static String _name(FileSystemEntity e) =>
      e.uri.pathSegments.where((s) => s.isNotEmpty).last;

  static String _readText(File f) {
    try {
      return utf8.decode(f.readAsBytesSync(), allowMalformed: true);
    } on Object catch (e) {
      return '(illisible : $e)';
    }
  }

  Future<CommandOutcome> _powershell(String script) => _run('powershell.exe', [
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    script,
  ]);

  Future<CommandOutcome> _run(String executable, List<String> args) async {
    try {
      final r = await Process.run(executable, args);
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
