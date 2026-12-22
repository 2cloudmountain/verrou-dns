import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/e2e/dns_probe.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/rescue.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';

final MacLayout macLayout = MacLayout(dev: true);
final String macEngine = macLayout.label(LaunchdJob.engine);
final String macGuardian = macLayout.label(LaunchdJob.guardian);
final String guardianPlist = macLayout.plistPath(LaunchdJob.guardian);
final String anchorKey = MacSnapshotKeys.anchor(macLayout);
const macKillSwitch = '/tmp/verroudns-killswitch';
const macArchive =
    '/Library/Application Support/VerrouDNS-dev-archive-20261209';
const dhcpDns = '192.168.64.1';

/// A simulated Mac with the VerrouDNS-dev engine, seen through [E2eHost]
/// and [MacE2eOps]. Nothing real is touched.
///
/// On each [sleep], the engine enforces everything and the cross guardian
/// reloads a missing job (the 15 s tick and the 5 s guardian). [faults]
/// injects failures.
final class FakeMac implements E2eHost, RescueHost, MacE2eOps {
  FakeMac({this.isAdmin = true, Map<String, String>? env})
    : env = env ?? {'SUDO_USER': 'proprio'};

  // --- Configuration of the test ---------------------------------------------

  @override
  bool isAdmin;
  final Map<String, String> env;
  final Set<String> faults = {};
  String? binaryVersion = 'verroudns 0.0.1 (dev)';
  List<String> competing = [];
  List<String> vpns = [];

  /// Someone else on port 53 before the install (a VM's DNS...).
  String? port53Taken;

  // --- Machine state ---------------------------------------------------------

  DateTime clock = DateTime(2026, 12, 9, 14);
  final Map<String, AdapterSnapshot> adapters = {
    'Wi-Fi': const AdapterSnapshot(
      name: 'Wi-Fi',
      ipv4: '',
      ipv6: '',
      isUp: true,
    ),
    'Ethernet': const AdapterSnapshot(
      name: 'Ethernet',
      ipv4: '192.168.1.1',
      ipv6: '',
      isUp: false,
    ),
  };
  Map<String, AdapterSnapshot> _dnsBackup = const {};
  String anchor = 'absente';
  bool pfOn = false;
  bool _pfBefore = false;
  final Map<String, String?> policies = {
    MacSnapshotKeys.firefoxEnterprise: null,
    MacSnapshotKeys.firefoxDoh: null,
  };
  final Map<String, String?> jobs = {macGuardian: null, macEngine: null};
  final Set<String> disabled = {};
  final Map<String, bool> files = {
    for (final job in LaunchdJob.values) macLayout.plistPath(job): false,
    macLayout.installedExecutable: false,
    macLayout.commandLink: false,
    macLayout.dataDir: false,
  };
  final Map<String, List<String>> published = {
    'ABC': const [dhcpDns],
  };
  bool killSwitch = false;
  bool processesKilled = false;
  final Set<String> blocked = {};
  DateTime? lockUntil;
  bool archive = false;
  bool uninstallingFile = false;

  // --- What happened ---------------------------------------------------------

  final List<String> commands = [];
  final List<DateTime?> watchdog = [];
  final List<bool> rescues = [];
  bool startedRescue = false;
  late SystemSnapshot _before;

  bool get installed => jobs.values.any((j) => j != null);
  bool get running =>
      jobs[macEngine] == 'running' && jobs[macGuardian] == 'running';

  void _enforce() {
    for (final MapEntry(:key, :value) in adapters.entries) {
      adapters[key] = AdapterSnapshot(
        name: value.name,
        ipv4: '127.0.0.1',
        ipv6: '::1',
        isUp: value.isUp,
      );
    }
    if (!faults.contains('no-anchor-repair')) anchor = 'conforme';
    pfOn = true;
    policies
      ..[MacSnapshotKeys.firefoxEnterprise] = '1'
      ..[MacSnapshotKeys.firefoxDoh] = '{ Enabled = 0; Locked = 1; }';
    published.updateAll((key, value) => const ['127.0.0.1']);
    for (final job in LaunchdJob.values) {
      files[macLayout.plistPath(job)] = true;
    }
  }

  void _restore() {
    for (final MapEntry(:key, :value) in adapters.entries) {
      final saved = _dnsBackup[key];
      adapters[key] = AdapterSnapshot(
        name: value.name,
        ipv4: saved?.ipv4 ?? '',
        ipv6: saved?.ipv6 ?? '',
        isUp: value.isUp,
      );
    }
    anchor = 'absente';
    pfOn = _pfBefore;
    policies.updateAll((key, value) => null);
    if (!faults.contains('leaves-published')) {
      published.updateAll((key, value) => const [dhcpDns]);
    }
  }

  void _removeEngine() {
    _restore();
    jobs.updateAll((key, value) => null);
    archive = true;
    blocked.clear();
    lockUntil = null;
  }

  void _removeFiles() => files.updateAll((key, value) => false);

  bool get _locked => lockUntil != null && clock.isBefore(lockUntil!);

  CommandOutcome _out(String text) => CommandOutcome(0, text, '');
  CommandOutcome _err(int code, String text) => CommandOutcome(code, '', text);

  // --- E2eHost ---------------------------------------------------------------

  @override
  String get platformLabel => 'macOS (faux)';

  @override
  String get resumeCommand => 'sudo ./build/verroudns-e2e resume';

  @override
  String? environment(String name) => env[name];

  @override
  Future<String?> devBinaryVersion() async => binaryVersion;

  @override
  bool get companionFilesPresent => true;

  @override
  Future<CommandOutcome> verroudns(List<String> arguments) async {
    commands.add('verroudns ${arguments.join(' ')}');
    final line = arguments.join(' ');
    switch (arguments.first) {
      case 'install':
        if (faults.contains('install-fails')) {
          return _err(1, 'Installation en échec : launchctl bootstrap');
        }
        _dnsBackup = Map.of(adapters);
        _pfBefore = pfOn;
        jobs.updateAll((key, value) => 'running');
        files.updateAll((key, value) => true);
        _enforce();
        return _out('== 5/5 ==\nInstallé.');
      case 'status':
        if (!running) return _err(2, 'injoignable');
        final bypassLine = faults.contains('bypass-list-warning')
            ? 'Liste anti-contournement : 15458 domaines, '
                  'du 22/12/2026 14:00:00 — ATTENTION : téléchargement échoué'
            : faults.contains('bypass-list-small')
            ? 'Liste anti-contournement : 42 domaines, du 22/12/2026 14:00:00'
            : faults.contains('bypass-list-missing')
            ? 'Liste anti-contournement : absente'
            : 'Liste anti-contournement : 15458 domaines, '
                  'du 22/12/2026 14:00:00';
        return _out(
          'VerrouDNS 0.0.1 (dev) — mode : normal\n'
          'Serveur DNS : Cloudflare joignable\n'
          '$bypassLine\n'
          'Système : macOS',
        );
      case 'block' when arguments[1] == 'add':
        if (line.contains('--template youtube')) {
          blocked.add('youtube.com');
        } else {
          blocked.add(arguments[arguments.indexOf('--domain') + 1]);
        }
        return _out('Bloc créé.');
      case 'block' when arguments[1] == 'show':
        final kept = _locked && !faults.contains('lock-lost-on-reboot');
        return _out(
          'Bloc test — « Essai »\nPlanning : toujours\n'
          '${kept ? 'Verrou : jusqu’au $lockUntil' : 'Verrou : aucun'}',
        );
      case 'block' when arguments[1] == 'update':
        if (_locked && !faults.contains('lock-ignored')) {
          return _err(1, 'Refusé [LOCK_FORBIDS_REMOVAL] : bloc verrouillé');
        }
        return _out('Bloc modifié.');
      case 'lock':
        final minutes = int.parse(
          arguments[arguments.indexOf('--for') + 1].replaceAll('m', ''),
        );
        lockUntil = clock.add(Duration(minutes: minutes));
        return _out('Bloc verrouillé.');
      case 'uninstall':
        if (!installed) {
          _removeFiles();
          return _out(
            'Aucun service VerrouDNS : nettoyage des fichiers seulement.\n'
            'Désinstallation terminée.',
          );
        }
        if (_locked && !arguments.contains('--force')) {
          return _err(1, 'Refusé [UNINSTALL_LOCKED] : un bloc est verrouillé');
        }
        if (!running || faults.contains('engine-hung')) {
          return _err(1, 'Le moteur ne répond pas.');
        }
        _removeEngine();
        _removeFiles();
        return _out(
          'Désinstallation acceptée par le moteur. Attente…\n'
          'Archive des données : $macArchive\n'
          '--- Rapport du moteur ---\nAucun problème.\n'
          'Désinstallation terminée.',
        );
    }
    return _err(64, 'commande inconnue');
  }

  @override
  Future<SystemSnapshot> snapshot() async => SystemSnapshot(
    adapters: Map.of(adapters),
    firewallRules: {
      anchorKey: anchor,
      MacSnapshotKeys.pf: pfOn ? MacSnapshotKeys.pfOn : MacSnapshotKeys.pfOff,
    },
    policies: Map.of(policies),
    services: Map.of(jobs),
    paths: {...files, macKillSwitch: killSwitch},
    port53: running && !processesKilled
        ? const [
            'TCP 127.0.0.1:53 : verroudns-dev (PID 812)',
            'TCP [::1]:53 : verroudns-dev (PID 812)',
            'UDP 127.0.0.1:53 : verroudns-dev (PID 812)',
            'UDP [::1]:53 : verroudns-dev (PID 812)',
          ]
        : const [],
  );

  @override
  Future<String?> port53Occupant() async =>
      running ? '127.0.0.1 (pris)' : port53Taken;

  @override
  Future<Map<String, String>> errorLogs() async => const {};

  @override
  Future<List<String>?> archiveEntries(String path) async =>
      archive && path == macArchive
      ? faults.contains('archive-leaks-api-key')
            ? const ['state.json', 'api_key']
            : const ['state.json', 'logs']
      : null;

  @override
  Future<String> diagnostics() async => 'diagnostic du faux Mac';

  bool _isBlocked(String name) =>
      blocked.any((d) => name == d || name.endsWith('.$d'));

  @override
  Future<DnsProbe> queryDns(
    String name, {
    String server = '127.0.0.1',
    int port = 53,
    bool tcp = false,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (server != '127.0.0.1') {
      return installed
          ? const DnsProbe.timeout()
          : const DnsProbe(rcode: DnsRcode.noError, addresses: ['1.2.3.4']);
    }
    if (!running || processesKilled) return const DnsProbe.timeout();
    if (_isBlocked(name)) {
      return const DnsProbe(rcode: DnsRcode.nxDomain, addresses: []);
    }
    return const DnsProbe(rcode: DnsRcode.noError, addresses: ['1.2.3.4']);
  }

  @override
  Future<bool> tcpOpens(String address, int port, Duration timeout) async =>
      !installed;

  @override
  Future<String?> httpsError(String url) async =>
      installed && (!running || processesKilled) ? 'pas de DNS' : null;

  @override
  Future<List<String>> systemLookup(String name) async =>
      faults.contains('system-outage') || (installed && _isBlocked(name))
      ? const []
      : const ['1.2.3.4'];

  @override
  Future<void> flushDnsCache() async => commands.add('flush');

  @override
  Future<CommandOutcome> killEngineProcesses() async {
    commands.add('pkill');
    processesKilled = true;
    return _out('');
  }

  @override
  bool get killSwitchExists => killSwitch;

  @override
  Future<void> createKillSwitch() async {
    commands.add('killswitch on');
    killSwitch = true;
  }

  @override
  Future<void> removeKillSwitch() async {
    commands.add('killswitch off');
    killSwitch = false;
  }

  @override
  Future<void> prepareRescue(SystemSnapshot before) async => _before = before;

  @override
  Future<void> armWatchdog(DateTime deadline) async {
    commands.add('arm');
    watchdog.add(deadline);
  }

  @override
  Future<void> disarmWatchdog() async => watchdog.add(null);

  @override
  bool get rescueStarted => startedRescue;

  @override
  Future<RescueResult> runRescue({bool emergencyOnly = false}) async {
    rescues.add(emergencyOnly);
    commands.add('rescue${emergencyOnly ? ' (secours seul)' : ''}');
    return await Rescuer(this)
        .run(before: _before, emergencyOnly: emergencyOnly);
  }

  @override
  DateTime now() => clock;

  @override
  Future<void> sleep(Duration duration) async {
    clock = clock.add(duration);
    processesKilled = false;
    if (faults.contains('engine-hung')) return;
    if (installed && killSwitch) {
      _removeEngine();
      return;
    }
    if (uninstallingFile) return;
    // The cross guardian (and launchd's KeepAlive).
    for (final label in [macEngine, macGuardian]) {
      if (jobs[label] == null && !faults.contains('no-job-reload')) {
        disabled.remove(label);
        jobs[label] = 'running';
      }
    }
    if (running) _enforce();
  }

  // --- MacE2eOps -------------------------------------------------------------

  @override
  Future<CommandOutcome> setServiceDns(
    String service,
    List<String> servers,
  ) async {
    commands.add('networksetup $service ${servers.join(' ')}');
    final a = adapters[service]!;
    adapters[service] = AdapterSnapshot(
      name: a.name,
      ipv4: servers.join(', '),
      ipv6: '',
      isUp: a.isUp,
    );
    return _out('');
  }

  @override
  Future<CommandOutcome> flushAnchor() async {
    commands.add('pfctl -F all');
    anchor = 'absente';
    return _out('');
  }

  @override
  Future<CommandOutcome> disablePf() async {
    commands.add('pfctl -d');
    pfOn = false;
    return _out('pf disabled');
  }

  @override
  Future<CommandOutcome> removeFirefoxPolicy() async {
    commands.add('defaults delete');
    policies[MacSnapshotKeys.firefoxDoh] = null;
    return _out('');
  }

  @override
  Future<CommandOutcome> bootoutJob(String label) async {
    commands.add('bootout $label');
    if (faults.contains('stop-ignored')) return _out('');
    jobs[label] = null;
    return _out('');
  }

  @override
  Future<CommandOutcome> disableJob(String label) async {
    commands.add('disable $label');
    disabled.add(label);
    return _out('');
  }

  @override
  Future<CommandOutcome> removeFile(String path) async {
    commands.add('rm $path');
    files[path] = false;
    return _out('');
  }

  @override
  Future<Map<String, String?>> fileModes() async => {
    for (final MapEntry(:key, :value) in MacScenario.expectedModes.entries)
      key: !installed
          ? null
          : key == 'Dossier de données' && faults.contains('weak-modes')
          ? 'drwxr-xr-x root:wheel'
          : value.endsWith(':')
          ? '${value}wheel'
          : value,
  };

  @override
  Future<List<String>> defaultResolver() async => published.values.first;

  @override
  Future<Map<String, List<String>>> publishedDns() async => Map.of(published);

  @override
  Future<List<String>> competingTools() async => competing;

  @override
  Future<List<String>> connectedVpns() async => vpns;

  @override
  String? get invokingUser => env['SUDO_USER'];

  @override
  Future<CommandOutcome> runAsUser(
    String executable,
    List<String> arguments,
  ) async {
    commands.add('en tant que ${env['SUDO_USER']} : $executable');
    if (executable == '/bin/ls') return _err(1, 'Permission denied');
    if (executable == '/bin/cat') return _out('jeton');
    return running ? _out('Moteur prêt') : _err(2, 'injoignable');
  }

  // --- RescueHost ------------------------------------------------------------

  @override
  List<String> get serviceNames => [macGuardian, macEngine];

  @override
  Future<CommandOutcome> uninstallForce() =>
      verroudns(['uninstall', '--force']);

  @override
  Future<void> writeUninstallingFile() async {
    commands.add('uninstalling');
    uninstallingFile = true;
  }

  @override
  Future<CommandOutcome> stopService(String name) => bootoutJob(name);

  @override
  Future<CommandOutcome> deleteService(String name) => bootoutJob(name);

  @override
  Future<List<String>> restoreSystem(SystemSnapshot before) async {
    commands.add('restore');
    _dnsBackup = before.adapters;
    _pfBefore =
        before.firewallRules[MacSnapshotKeys.pf] == MacSnapshotKeys.pfOn;
    _restore();
    return const [];
  }

  @override
  Future<List<String>> removeFolders() async {
    _removeFiles();
    uninstallingFile = false;
    return const [];
  }
}
