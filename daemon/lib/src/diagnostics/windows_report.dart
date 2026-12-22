import 'dart:io';

import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/protected_domains.dart';
import 'package:verroudns_daemon/src/system/windows/ip_helper.dart';
import 'package:verroudns_daemon/src/system/windows/registry.dart';
import 'package:verroudns_daemon/src/system/windows/service_manager.dart';
import 'package:verroudns_daemon/src/system/windows/windows_host.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_system_adapter.dart';

/// Writes a read-only report of what VerrouDNS manages on Windows to [out].
Future<void> writeWindowsSystemReport(
  WindowsLayout layout,
  StringSink out,
) async {
  final registry = Win32Registry();
  final adapter = WindowsSystemAdapter(
    network: Win32NetworkDns(),
    registry: registry,
    commands: _NoCommands(),
    dnsBackup: layout.dataPaths.dnsBackup,
    hosts: HostsFile.system(backup: layout.dataPaths.hostsBackup),
    rulePrefixName: layout.baseName,
  );

  out.writeln('=== Cartes réseau (DNS statique dans le registre) ===');
  final current = adapter.currentDns();
  for (final a in adapter.managedAdapters()) {
    final dns = current[a.guid]!;
    String show(String? v) =>
        v == null ? '(IPv6 absent)' : (v.isEmpty ? 'automatique' : v);
    final inEffect = a.dnsServers.isEmpty ? '-' : a.dnsServers.join(', ');
    out.writeln(
      '${a.friendlyName} [${a.isUp ? 'active' : 'inactive'}]\n'
      '    IPv4 : ${show(dns.ipv4)}   IPv6 : ${show(dns.ipv6)}\n'
      '    en vigueur : $inEffect',
    );
  }

  out.writeln('\n=== Pare-feu (règles ${layout.firewallRulePrefix}*) ===');
  final rules = adapter.firewallRules();
  for (final rule in adapter.rules) {
    final data = rules[rule.name];
    final state = data == null
        ? 'ABSENTE'
        : (rule.matches(data) ? 'OK' : 'PRÉSENTE MAIS INCORRECTE');
    out.writeln('${rule.name} : $state');
  }

  out.writeln('\n=== Stratégies navigateur ===');
  for (final policy in kBrowserPolicies) {
    final value = registry.read(policy.path, policy.name);
    out.writeln(
      '${policy.browser} ${policy.name} = ${value ?? '(absente)'}'
      '${value == policy.value ? '  OK' : ''}',
    );
  }

  out.writeln('\n=== Services ===');
  final services = Win32ServiceControl();
  for (final name in [
    layout.engineService,
    layout.guardianService,
    'NextDNSService',
  ]) {
    out.writeln('$name : ${services.query(name)?.name ?? 'absent'}');
  }

  out.writeln('\n=== Fichiers ===');
  for (final path in [
    layout.installedExecutable,
    layout.dataDir,
    layout.stateCopyDir,
    layout.dataPaths.dnsBackup.path,
    r'C:\VerrouDNS-dev-killswitch',
  ]) {
    out.writeln('$path : ${_fileState(path)}');
  }

  out.writeln('\n=== Port 53 sur la boucle locale (UDP et TCP) ===');
  final listeners = await port53Listeners(ProcessCommandRunner());
  if (listeners.isEmpty) out.writeln('personne n’écoute');
  for (final line in listeners) {
    final ours = line.contains(': ${layout.executableName} ');
    out.writeln('$line${ours ? '' : '  ← pas VerrouDNS'}');
  }
}

/// `présent`, `absent`, or unknown when the folder is SYSTEM's alone: this
/// report may run as the user, who cannot look inside the data folder.
String _fileState(String path) {
  if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
    return 'présent';
  }
  final parent = File(path).parent;
  if (FileSystemEntity.typeSync(parent.path) ==
      FileSystemEntityType.directory) {
    try {
      parent.listSync();
    } on FileSystemException {
      return 'invérifiable (dossier lisible par SYSTEM seulement)';
    }
  }
  return 'absent';
}

/// The report never runs a command through the adapter.
final class _NoCommands implements CommandRunner {
  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  }) => throw UnsupportedError('read-only tool');
}
