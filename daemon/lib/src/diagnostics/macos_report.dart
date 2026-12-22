import 'dart:io';

import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_host.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';

/// Writes a read-only report of what VerrouDNS manages on macOS to [out].
Future<void> writeMacSystemReport(MacLayout layout, StringSink out) async {
  final user = ProcessCommandRunner();
  final root = _SudoReads(user);

  out
    ..writeln('VerrouDNS — état sur ce Mac (${layout.baseName})')
    ..writeln('Lecture seule. Root pour certaines lectures : sudo -v avant.');

  _title(out, 'DNS des services réseau (networksetup)');
  final network = NetworkSetup(user);
  for (final service in await network.services()) {
    final dns = await _try(() => network.dnsServers(service));
    out.writeln('  $service : ${dns is List<String> ? _dns(dns) : dns}');
  }

  _title(out, 'DNS publiés (State:/Network/Service/*/DNS)');
  final store = DynamicStore(user);
  final keys = await store.serviceDnsKeys();
  if (keys.isEmpty) out.writeln('  aucun');
  for (final key in keys) {
    final addresses = await _try(() => store.serverAddresses(key));
    final id = key
        .replaceFirst('State:/Network/Service/', '')
        .replaceFirst('/DNS', '');
    out.writeln(
      '  $id : ${addresses is List<String> ? _dns(addresses) : addresses}',
    );
  }
  final resolver = await store.defaultResolver();
  final local = resolver.isNotEmpty && resolver.every(kLoopbackDns.contains);
  out.writeln(
    '  Résolveur par défaut : ${_dns(resolver)}'
    '${local ? '' : '  ← pas le DNS local'}',
  );

  _title(out, 'pf');
  final filter = PacketFilter(root, anchor: layout.pfAnchor);
  final enabled = await _try(filter.isEnabled);
  out.writeln('  pf activé : ${_yesNo(enabled)}');
  final rules = await _try(filter.anchorRules);
  if (rules is Set<String>) {
    final ok =
        rules.length == kExpectedAnchorRules.length &&
        rules.containsAll(kExpectedAnchorRules);
    out.writeln(
      '  Ancre ${layout.pfAnchor} : '
      '${rules.isEmpty
          ? 'absente ou vide'
          : ok
          ? 'conforme (53 et 853 bloqués)'
          : 'DIFFÉRENTE'}',
    );
    for (final rule in rules) {
      out.writeln('    $rule');
    }
  } else {
    out.writeln('  Ancre ${layout.pfAnchor} : $rules');
  }

  _title(out, 'Firefox (stratégie DNS via HTTPS)');
  final firefox = FirefoxPolicy(user);
  for (final MapEntry(key: domain, value: browser) in kFirefoxDomains.entries) {
    out.writeln(
      '  $browser ($domain) : '
      '${await firefox.isAppliedTo(domain) ? 'en place' : 'absente'}',
    );
  }

  _title(out, 'Services launchd');
  final launchd = LaunchdControl(root);
  for (final job in LaunchdJob.values) {
    final label = layout.label(job);
    final state = await _try(() => launchd.state(label));
    final plist = File(layout.plistPath(job)).existsSync();
    out.writeln(
      '  $label : ${state is JobState ? _state(state) : state}, '
      'plist ${plist ? 'présent' : 'absent'}',
    );
  }

  _title(out, 'Fichiers');
  final paths = layout.dataPaths;
  for (final (name, path) in [
    ('Binaire', layout.installedExecutable),
    ('Copie de secours', layout.spareExecutable),
    ('Commande', layout.commandLink),
    ('Dossier de données', layout.dataDir),
    ('Copie de l’état', layout.stateCopyDir),
    ('client.token', paths.clientToken.path),
    ('logs', paths.logs.path),
  ]) {
    out.writeln('  $name : ${await _mode(user, path)}  $path');
  }
  final killSwitch = File('/tmp/verroudns-killswitch');
  out.writeln(
    '  Coupe-circuit dev : '
    '${killSwitch.existsSync() ? 'PRÉSENT' : 'absent'}',
  );

  _title(out, 'Port 53 (lsof)');
  final listeners = parseLsof(
    (await root.run('/usr/sbin/lsof', ['-nP', '-iUDP:53', '-iTCP:53'])).stdout,
  );
  if (listeners.isEmpty) {
    out.writeln('  personne (ou sudo -v d’abord)');
  }
  for (final line in listeners) {
    final ours = line.startsWith('verrou');
    out.writeln('  $line${ours ? '' : '  ← pas VerrouDNS'}');
  }
}

void _title(StringSink out, String title) => out.writeln('\n== $title');

String _dns(List<String> servers) =>
    servers.isEmpty ? 'automatique' : servers.join(', ');

String _yesNo(Object? value) => switch (value) {
  true => 'oui',
  false => 'NON',
  _ => '$value',
};

String _state(JobState state) => switch (state) {
  JobState.running => 'en cours',
  JobState.stopped => 'chargé, ARRÊTÉ',
  JobState.absent => 'absent',
};

/// `stat` mode and owner, « absent » or « invérifiable ».
Future<String> _mode(CommandRunner commands, String path) async {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    // The data folder (711) hides nothing by name, but its parent may.
    return Directory(File(path).parent.path).existsSync()
        ? 'absent'
        : 'absent (ou invérifiable)';
  }
  final result = await commands.run('/usr/bin/stat', [
    '-f',
    '%Sp %Su:%Sg',
    path,
  ]);
  return result.ok ? result.stdout : 'invérifiable';
}

Future<Object?> _try(Future<Object?> Function() read) async {
  try {
    return await read();
  } on Object {
    return '? (sudo -v d’abord)';
  }
}

/// Read-only commands that need root, through `sudo -n` (no password
/// prompt: it fails when `sudo -v` was not run).
final class _SudoReads implements CommandRunner {
  _SudoReads(this.inner);

  final CommandRunner inner;

  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? stdin,
  }) => inner.run('/usr/bin/sudo', ['-n', executable, ...arguments]);
}
