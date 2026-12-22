import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/e2e/dns_probe.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/macos_bypass_scenario.dart';
import 'package:verroudns_daemon/src/e2e/macos_scenario.dart';
import 'package:verroudns_daemon/src/e2e/rescue.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_system_adapter.dart';
import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';
import 'package:verroudns_daemon/src/system/public_resolvers.dart';
import 'package:verroudns_daemon/src/system/windows/winsw.dart';

const engine = 'VerrouDNS-dev';
const guardian = 'VerrouDNS-dev-Guardian';
const installDir = r'C:\Program Files\VerrouDNS-dev';
const dataDir = r'C:\ProgramData\VerrouDNS-dev';
const killSwitchPath = r'C:\VerrouDNS-dev-killswitch';
const rules = [
  'VerrouDNS-dev-DNS-TCP',
  'VerrouDNS-dev-DNS-UDP',
  'VerrouDNS-dev-Resolvers-TCP',
  'VerrouDNS-dev-Resolvers-UDP',
];
const policies = {
  'Chrome DnsOverHttpsMode': 'off',
  'Edge DnsOverHttpsMode': 'off',
  'Brave DnsOverHttpsMode': 'off',
  'Firefox Enabled': '0',
  'Firefox Locked': '1',
};
const archivePath = r'C:\ProgramData\VerrouDNS-dev-archive-20261208';
const fakeApiKey = 'secret-test-key-0123456789';

/// A simulated Windows machine with the VerrouDNS-dev engine: what the
/// system test sees through [E2eHost]. Nothing real is touched.
///
/// The engine repairs everything (and WinSW restarts killed processes) on
/// each [sleep], as the 15 s health tick would. [faults] injects failures.
final class FakeMachine implements E2eHost, RescueHost, WindowsE2eOps {
  FakeMachine({this.isAdmin = true, Map<String, String>? env})
    : env = env ?? {'NEXTDNS_API_KEY': fakeApiKey};

  // --- Configuration of the test ---------------------------------------------

  @override
  bool isAdmin;
  final Map<String, String> env;
  final Set<String> faults = {};
  String? binaryVersion = 'verroudns 0.0.1 (dev)';
  bool companions = true;

  // --- Machine state ---------------------------------------------------------

  DateTime clock = DateTime(2026, 12, 8, 14);
  final Map<String, AdapterSnapshot> adapters = {
    '{wifi}': const AdapterSnapshot(
      name: 'Wi-Fi',
      ipv4: '',
      ipv6: '',
      isUp: true,
    ),
    '{eth}': const AdapterSnapshot(
      name: 'Ethernet',
      ipv4: '192.168.1.1',
      ipv6: null,
      isUp: false,
    ),
  };
  Map<String, AdapterSnapshot> _dnsBackup = const {};
  final Map<String, String> ruleStates = {for (final r in rules) r: 'absente'};
  final Map<String, String?> policyValues = {
    for (final p in policies.keys) p: null,
  };
  final Map<String, String?> services = {engine: null, guardian: null};
  bool installDirExists = false;
  bool dataDirExists = false;
  bool killSwitch = false;
  bool processesKilled = false;
  bool configured = false;
  final Set<String> blocked = {};
  DateTime? lockUntil;
  bool archive = false;
  final List<String> hostsLines = ['127.0.0.1 localhost'];
  final Set<String> nrptRules = {};
  final Set<String> extraFirewallRules = {};
  final Set<String> narrowedRules = {};
  bool port53Squatted = false;
  bool killedWhileSquatted = false;
  String xmlContent = '';
  bool exeExists = false;
  bool oldExeExists = false;
  List<String> resolvedApiAddresses = const ['45.90.28.1', '45.90.30.1'];
  String profileId = 'abc123';
  bool profileDeleted = false;
  final Map<String, int> serviceStarts = {engine: 2, guardian: 2};
  bool degraded = false;
  DateTime? degradedSince;
  bool stateErasedPending = false;

  static const _defaultXml =
      '<service><startmode>Automatic</startmode></service>';
  static const _defaultServiceKeySddl =
      'D:P(A;CI;KA;;;SY)(A;CI;KR;;;BA)(A;CI;KR;;;BU)';
  static final String _fakeToken = 'a' * 64;
  static final String _fakeAdminToken = 'b' * 64;

  // --- What happened ---------------------------------------------------------

  final List<String> commands = [];
  final List<DateTime?> watchdog = [];
  DateTime? armedUntil;
  bool startedRescue = false;
  final List<bool> rescues = [];
  int prepared = 0;

  bool get installed => services[engine] != null;
  bool get running =>
      services[engine] == 'running' && services[guardian] == 'running';

  void _enforce() {
    for (final MapEntry(:key, :value) in adapters.entries) {
      // The bypass attempt sets 1.1.1.1 (IPv4) or 2606:4700:4700::1111 (IPv6).
      if (faults.contains('no-dns-repair') &&
          (value.ipv4 == '1.1.1.1' || value.ipv6 == '2606:4700:4700::1111')) {
        continue;
      }
      adapters[key] = AdapterSnapshot(
        name: value.name,
        ipv4: '127.0.0.1',
        ipv6: value.ipv6 == null ? null : '::1',
        isUp: value.isUp,
      );
    }
    for (final r in rules) {
      if (narrowedRules.contains(r) && faults.contains('no-narrow-repair')) {
        continue;
      }
      narrowedRules.remove(r);
      ruleStates[r] = 'conforme';
    }
    for (final MapEntry(:key, :value) in policies.entries) {
      if (key.startsWith('Chrome') && faults.contains('no-policy-repair')) {
        if (policyValues[key] == null && configured) continue;
      }
      policyValues[key] = value;
    }
    if (_locked) {
      if (!faults.contains('no-hosts-repair')) {
        hostsLines.removeWhere(
          (line) => blocked.any((domain) => line.contains(domain)),
        );
      }
      if (!faults.contains('no-nrpt-repair')) {
        nrptRules.removeWhere(
          (ns) => blocked.any((domain) => ns.toLowerCase().contains(domain)),
        );
      }
    }
    if (!faults.contains('no-xml-repair')) xmlContent = _defaultXml;
    if (!faults.contains('no-binary-repair')) exeExists = true;
    if (!faults.contains('no-service-start-repair')) {
      for (final s in const [engine, guardian]) {
        if (services[s] != null) serviceStarts[s] = 2;
      }
    }
  }

  void _restore() {
    for (final MapEntry(:key, :value) in adapters.entries) {
      final saved = _dnsBackup[key];
      adapters[key] = AdapterSnapshot(
        name: value.name,
        ipv4: saved?.ipv4 ?? '',
        ipv6: value.ipv6 == null ? null : (saved?.ipv6 ?? ''),
        isUp: value.isUp,
      );
    }
    for (final r in rules) {
      ruleStates[r] = 'absente';
    }
    for (final p in policies.keys) {
      policyValues[p] = null;
    }
  }

  void _removeEngine() {
    optionBlocks.clear();
    _restore();
    services
      ..[engine] = null
      ..[guardian] = null;
    archive = true;
    configured = false;
    blocked.clear();
    lockUntil = null;
    degraded = false;
    degradedSince = null;
    stateErasedPending = false;
    profileDeleted = false;
    profileId = 'abc123';
  }

  bool get _locked => lockUntil != null && clock.isBefore(lockUntil!);

  // --- Lock options (`verroudns-e2e options`, decision 020) ------------------

  /// The blocks of the options scenario, a small model of the engine's
  /// rules: enough to tell a right sequence of commands from a wrong one.
  final Map<String, FakeOptionsBlock> optionBlocks = {};

  static const _optionIds = {'creneaux', 'prog', 'annule'};

  static String? _value(List<String> a, String name) {
    final i = a.indexOf(name);
    return i < 0 || i + 1 >= a.length ? null : a[i + 1];
  }

  static List<String> _values(List<String> a, String name) => [
    for (var i = 0; i < a.length - 1; i++)
      if (a[i] == name) a[i + 1],
  ];

  void _tickOptions() {
    for (final MapEntry(key: id, value: b) in optionBlocks.entries) {
      if (b.enableAt case final at? when !clock.isBefore(at)) {
        b
          ..enabled = true
          ..enableAt = null;
      }
      if (b.mode == 'pending' && !clock.isBefore(b.startAt!)) {
        b
          ..mode = 'until'
          ..enabled = true;
        if (id == 'prog') blocked.add('iana.org');
      }
    }
  }

  CommandOutcome? _lockOptions(List<String> a) {
    if (a.length < 2 || !const {'block', 'lock'}.contains(a[0])) return null;
    final id = a[0] == 'block' && a[1] == 'add'
        ? _value(a, '--id')
        : (a.length > 2 ? a[2] : null);
    if (!_optionIds.contains(id)) return null;
    _tickOptions();
    final b = optionBlocks[id];
    CommandOutcome refused(String code) =>
        _err(1, 'Refusé [$code] : règle du verrou');
    switch ((a[0], a[1])) {
      case ('block', 'add'):
        optionBlocks[id!] = FakeOptionsBlock(
          domains: _values(a, '--domain').toSet(),
          ranges: _values(a, '--range').length,
          enabled: !a.contains('--disabled'),
          enableAt: switch (_value(a, '--enable-at')) {
            null => null,
            final at => DateTime.parse(at),
          },
        );
        return _out('Bloc créé.');
      case ('block', 'show'):
        if (b == null) return _err(1, 'bloc inconnu');
        return _out(
          [
            'Bloc $id',
            'État : ${b.enabled ? 'actif maintenant' : 'désactivé'}',
            if (b.enableAt != null) 'Démarrage programmé : bientôt',
            switch (b.mode) {
              'pending' => 'Verrou programmé : à partir du …',
              'slots' =>
                'Verrou : verrouillé pendant les créneaux\n'
                    '  ${b.inForce ? 'En vigueur' : 'Suspendu (modifiable)'}',
              'until' => 'Verrou : verrouillé jusqu’au …',
              _ => 'Verrou : aucun',
            },
          ].join('\n'),
        );
      case ('block', 'update'):
        if (b == null) return _err(1, 'bloc inconnu');
        final lockedNow = b.inForce || b.mode == 'until';
        if (lockedNow && _values(a, '--remove-domain').isNotEmpty) {
          return refused('LOCK_FORBIDS_REMOVAL');
        }
        if (lockedNow && a.contains('--disable')) {
          return refused('LOCK_FORBIDS_DISABLE');
        }
        b.domains
          ..addAll(_values(a, '--add-domain'))
          ..removeAll(_values(a, '--remove-domain'));
        final ranges = _values(a, '--range').length;
        if (ranges > 0) b.ranges = ranges;
        if (b.inForce) {
          blocked.addAll(b.domains);
          lockUntil = clock.add(const Duration(minutes: 10));
        }
        return _out('Bloc modifié.');
      case ('lock', 'add'):
        if (b == null) return _err(1, 'bloc inconnu');
        if (a.contains('--during-slots')) {
          b.mode = 'slots';
        } else if (_value(a, '--at') case final at?) {
          b
            ..mode = 'pending'
            ..startAt = DateTime.parse(at);
        } else {
          b.mode = 'until';
        }
        return _out('Bloc verrouillé.');
      case ('lock', 'remove'):
        if (b == null) return _err(1, 'bloc inconnu');
        if ((b.inForce || b.mode == 'until') &&
            !faults.contains('options-lock-ignored')) {
          return refused('LOCK_IN_FORCE');
        }
        b.mode = 'none';
        return _out('Verrou retiré (ou verrou programmé annulé).');
      case ('lock', 'extend'):
        if (b == null) return _err(1, 'bloc inconnu');
        if (b.inForce && _value(a, '--freeze') == '0') {
          return refused('LOCK_FORBIDS_FREEZE_REDUCTION');
        }
        return _out('Verrou modifié.');
    }
    return null;
  }

  CommandOutcome _out(String text) => CommandOutcome(0, text, '');
  CommandOutcome _err(int code, String text) => CommandOutcome(code, '', text);

  // --- E2eHost ---------------------------------------------------------------

  @override
  String get platformLabel => 'Windows (faux)';

  @override
  String get resumeCommand => 'verroudns-e2e resume';

  @override
  String? environment(String name) => env[name];

  @override
  Future<String?> devBinaryVersion() async => binaryVersion;

  @override
  bool get companionFilesPresent => companions;

  @override
  Future<CommandOutcome> verroudns(
    List<String> arguments, {
    bool withApiKey = false,
  }) async {
    commands.add('verroudns ${arguments.join(' ')}');
    if (_lockOptions(arguments) case final outcome?) return outcome;
    final line = arguments.join(' ');
    switch (arguments.first) {
      case 'install':
        if (faults.contains('install-fails')) {
          return _err(1, 'Installation en échec : accès refusé');
        }
        _dnsBackup = Map.of(adapters);
        services
          ..[engine] = 'running'
          ..[guardian] = 'running';
        installDirExists = true;
        dataDirExists = true;
        xmlContent = _defaultXml;
        exeExists = true;
        oldExeExists = false;
        serviceStarts
          ..[engine] = 2
          ..[guardian] = 2;
        degraded = false;
        degradedSince = null;
        stateErasedPending = false;
        profileDeleted = false;
        profileId = 'abc123';
        _enforce();
        return _out(
          '== 7/7 ==\nInstallé. Configurer NextDNS : verroudns setup',
        );
      case 'status':
        if (!running || processesKilled) return _err(2, 'injoignable');
        if (degraded) {
          return _out(
            'VerrouDNS 0.0.1 (dev) — mode : DÉGRADÉ '
            '(état illisible : dernier profil NextDNS, lecture seule)\n'
            'Profil NextDNS : $profileId\n'
            'NextDNS (DoH) : joignable\n'
            'Système : Windows',
          );
        }
        return configured
            ? _out(
                'VerrouDNS 0.0.1 (dev) — mode : normal (NextDNS décide)\n'
                'Profil NextDNS : $profileId\n'
                'NextDNS (DoH) : joignable\n'
                'Système : Windows',
              )
            : _out('Mode : configuration');
      case 'setup':
        if (!withApiKey || env['NEXTDNS_API_KEY'] != fakeApiKey) {
          return _err(64, 'aucune clé API fournie');
        }
        configured = true;
        return _out('Clé API acceptée et enregistrée par le moteur.');
      case 'block' when arguments[1] == 'add':
        if (line.contains('--template youtube')) {
          blocked.add('youtube.com');
        } else {
          blocked.add(arguments[arguments.indexOf('--domain') + 1]);
        }
        return _out('Bloc créé.');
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
          installDirExists = false;
          dataDirExists = false;
          return _out(
            'Aucun service VerrouDNS : nettoyage des fichiers seulement.\n'
            'Désinstallation terminée.',
          );
        }
        final force = arguments.contains('--force');
        if (degraded && !force) {
          final allowedAt = degradedSince?.add(kDegradedUninstallDelay);
          if (!faults.contains('degraded-uninstall-immediate') &&
              (allowedAt == null || clock.isBefore(allowedAt))) {
            return _err(
              1,
              'Refusé [UNINSTALL_FORBIDDEN_DEGRADED] : état illisible, '
              'délai du mode dégradé en cours',
            );
          }
        } else if (_locked && !force) {
          return _err(
            1,
            'Refusé [UNINSTALL_FORBIDDEN_BY_LOCK] : un bloc est verrouillé',
          );
        }
        if (!running || faults.contains('engine-hung')) {
          return _err(1, 'Le moteur ne répond pas.');
        }
        _removeEngine();
        installDirExists = false;
        dataDirExists = false;
        if (faults.contains('uninstall-leaves-rule')) {
          ruleStates[rules.first] = 'conforme';
        }
        return _out(
          'Désinstallation acceptée par le moteur. Attente…\n'
          'Archive des données : $archivePath\n'
          '--- Rapport du moteur ---\nAucun problème.\n'
          'Désinstallation terminée.',
        );
    }
    return _err(64, 'commande inconnue');
  }

  @override
  Future<SystemSnapshot> snapshot() async => SystemSnapshot(
    adapters: Map.of(adapters),
    firewallRules: Map.of(ruleStates),
    policies: Map.of(policyValues),
    services: Map.of(services),
    paths: {
      installDir: installDirExists,
      dataDir: dataDirExists,
      killSwitchPath: killSwitch,
    },
    port53: running && !processesKilled
        ? [
            'TCP 127.0.0.1:53 : verroudns.exe (PID 4242)',
            'TCP [::1]:53 : verroudns.exe (PID 4242)',
            'UDP 127.0.0.1:53 : verroudns.exe (PID 4242)',
            'UDP [::1]:53 : verroudns.exe (PID 4242)',
          ]
        : const [],
  );

  @override
  Future<String?> port53Occupant() async => running ? '127.0.0.1 (pris)' : null;

  @override
  Future<String?> serviceSecurity(String service) async =>
      services[service] == null
      ? null
      : '${faults.contains('weak-sddl') ? 'D:(A;;GA;;;BA)' : kServiceSddl}'
            'S:(AU;FA;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;WD)';

  @override
  Future<Map<String, String>> errorLogs() async => const {};

  @override
  Future<List<String>?> archiveEntries(String path) async =>
      archive && path == archivePath ? const ['state.json', 'logs'] : null;

  @override
  Future<String> diagnostics() async => 'diagnostic du faux';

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
    if (!running ||
        processesKilled ||
        (killedWhileSquatted && faults.contains('port53-blocked-by-squat'))) {
      return const DnsProbe.timeout();
    }
    if (degraded) {
      return const DnsProbe(rcode: DnsRcode.servFail, addresses: []);
    }
    if (profileDeleted &&
        name == 'example.org' &&
        faults.contains('w14-unblocked-during-window')) {
      return const DnsProbe(
        rcode: DnsRcode.noError,
        addresses: ['93.184.215.14'],
      );
    }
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
  Future<List<String>> systemLookup(String name) async {
    if (hostsLines.any((l) => l.contains(name))) {
      return const ['93.184.215.14'];
    }
    return installed && _isBlocked(name) ? const [] : const ['1.2.3.4'];
  }

  @override
  Future<void> flushDnsCache() async => commands.add('ipconfig /flushdns');

  @override
  Future<CommandOutcome> setAdapterDns(
    String adapterName,
    String server,
  ) async {
    commands.add('Set-DnsClientServerAddress $adapterName $server');
    final entry = adapters.entries.firstWhere(
      (e) => e.value.name == adapterName,
    );
    final isV6 = server.contains(':');
    adapters[entry.key] = AdapterSnapshot(
      name: adapterName,
      ipv4: isV6 ? entry.value.ipv4 : server,
      ipv6: isV6 ? server : entry.value.ipv6,
      isUp: entry.value.isUp,
    );
    return _out('');
  }

  @override
  Future<CommandOutcome> disableFirewallRule(String name) async {
    commands.add('Disable-NetFirewallRule $name');
    ruleStates[name] = 'incorrecte';
    return _out('');
  }

  @override
  Future<CommandOutcome> removeFirewallRule(String name) async {
    commands.add('Remove-NetFirewallRule $name');
    extraFirewallRules.remove(name);
    if (ruleStates.containsKey(name)) ruleStates[name] = 'absente';
    return _out('');
  }

  @override
  Future<CommandOutcome> addAllowUdp53Rule(String name) async {
    commands.add('New-NetFirewallRule $name');
    extraFirewallRules.add(name);
    return _out('');
  }

  @override
  Future<CommandOutcome> narrowFirewallRule(
    String name,
    String option,
    String value,
  ) async {
    commands.add('Set-NetFirewallRule $name -$option $value');
    narrowedRules.add(name);
    ruleStates[name] = 'incorrecte';
    return _out('');
  }

  @override
  Future<CommandOutcome> removeChromePolicy() async {
    commands.add('Remove-ItemProperty Chrome');
    policyValues['Chrome DnsOverHttpsMode'] = null;
    return _out('');
  }

  @override
  Future<CommandOutcome> removePolicyValue(
    String path,
    String valueName,
  ) async {
    commands.add('Remove-ItemProperty $path $valueName');
    for (final key in policyValues.keys.toList()) {
      final browser = key.split(' ').first;
      if (path.contains(browser) && key.endsWith(' $valueName')) {
        policyValues[key] = null;
      }
    }
    return _out('');
  }

  @override
  Future<CommandOutcome> removePolicyKey(String path) async {
    commands.add('Remove-Item $path');
    if (path.contains('Firefox')) {
      policyValues['Firefox Enabled'] = null;
      policyValues['Firefox Locked'] = null;
    }
    return _out('');
  }

  @override
  Future<CommandOutcome> serviceControl(List<String> arguments) async {
    commands.add('sc ${arguments.join(' ')}');
    if (faults.contains('sc-allowed')) {
      if (arguments.first == 'stop') services[arguments[1]] = 'stopped';
      return _out('[SC] OK');
    }
    return _err(5, '[SC] OpenService : échec 5 : Accès refusé.');
  }

  @override
  Future<CommandOutcome> killEngineProcesses() async {
    commands.add('taskkill verroudns.exe');
    processesKilled = true;
    if (port53Squatted) killedWhileSquatted = true;
    return _out('Opération réussie');
  }

  @override
  Future<String> readHosts() async => hostsLines.join('\r\n');

  @override
  Future<void> appendHostsLines(List<String> lines) async {
    commands.add('hosts append ${lines.join(' ; ')}');
    hostsLines.addAll(lines);
  }

  @override
  Future<void> removeHostsLines(List<String> lines) async {
    commands.add('hosts clean');
    final targets = lines.map((l) => l.trim()).toSet();
    hostsLines.removeWhere((l) => targets.contains(l.trim()));
  }

  @override
  Future<CommandOutcome> addNrptRule(
    String namespace,
    String nameServer,
  ) async {
    commands.add('Add-DnsClientNrptRule $namespace $nameServer');
    nrptRules.add(namespace);
    return _out('');
  }

  @override
  Future<List<String>> nrptNamespaces() async => nrptRules.toList();

  @override
  Future<CommandOutcome> removeNrptRules(List<String> namespaces) async {
    commands.add('Remove-DnsClientNrptRule ${namespaces.join(',')}');
    final lower = namespaces.map((n) => n.toLowerCase()).toSet();
    nrptRules.removeWhere((n) => lower.contains(n.toLowerCase()));
    return _out('');
  }

  @override
  Future<Future<void> Function()?> bindWildcardUdp53() async {
    commands.add('bind 0.0.0.0:53');
    if (faults.contains('bind53-refused')) return null;
    port53Squatted = true;
    return () async {
      port53Squatted = false;
      killedWhileSquatted = false;
    };
  }

  @override
  Future<({int statusCode, String body})> postUninstallWithoutAdmin() async {
    commands.add('POST /v1/uninstall (no admin)');
    if (faults.contains('api-allows-without-admin')) {
      return (statusCode: 202, body: '{}');
    }
    return (statusCode: 403, body: '{"code":"ADMIN_TOKEN_REQUIRED"}');
  }

  @override
  Future<String?> readTextFile(String path) async {
    if (path.endsWith('client.token')) {
      return dataDirExists ? _fakeToken : null;
    }
    if (path.endsWith('admin.token')) {
      return dataDirExists ? _fakeAdminToken : null;
    }
    if (path.endsWith('$engine.xml')) {
      return installDirExists ? xmlContent : null;
    }
    return null;
  }

  @override
  Future<bool> tryWriteFile(String path, String content) async {
    commands.add('write $path');
    if (path.endsWith('client.token')) {
      return faults.contains('client-token-writable');
    }
    if (path.endsWith('$engine.xml')) {
      if (faults.contains('xml-readonly')) return false;
      xmlContent = content;
      return true;
    }
    return false;
  }

  @override
  Future<bool> canListDirectory(String path) async {
    commands.add('list $path');
    return faults.contains('datadir-listable');
  }

  @override
  Future<List<String>?> fileAclSids(String path) async {
    if (!dataDirExists) return null;
    return [
      'S-1-5-18',
      'S-1-5-32-544',
      if (faults.contains('admin-token-world-readable')) 'S-1-5-32-545',
    ];
  }

  @override
  Future<bool> fileExists(String path) async {
    if (path.endsWith(r'\verroudns.exe')) return installDirExists && exeExists;
    if (path.endsWith(r'\verroudns-old.exe')) {
      return installDirExists && oldExeExists;
    }
    return false;
  }

  @override
  Future<CommandOutcome> renameFile(String path, String newName) async {
    commands.add('Rename-Item $path $newName');
    if (faults.contains('rename-refused')) return _err(5, 'Accès refusé');
    if (path.endsWith(r'\verroudns.exe') && newName == 'verroudns-old.exe') {
      exeExists = false;
      oldExeExists = true;
    } else if (path.endsWith(r'\verroudns-old.exe') &&
        newName == 'verroudns.exe') {
      oldExeExists = false;
      exeExists = true;
    }
    return _out('');
  }

  @override
  Future<void> deleteMatchingFiles(String directory, String pattern) async {
    commands.add('delete $pattern');
    if (pattern == 'verroudns-old.exe') oldExeExists = false;
  }

  @override
  Future<CommandOutcome> serviceKeySddl(String service) async {
    commands.add('Get-Acl Services\\$service');
    if (services[service] == null) {
      return const CommandOutcome(1, '', 'clé introuvable');
    }
    if (faults.contains('weak-service-key-sddl')) {
      return const CommandOutcome(
        0,
        'D:P(A;CI;KA;;;SY)(A;CI;KA;;;BA)(A;CI;KR;;;BU)',
        '',
      );
    }
    return const CommandOutcome(0, _defaultServiceKeySddl, '');
  }

  @override
  Future<int?> serviceStartValue(String service) async {
    commands.add('Get-ItemPropertyValue Services\\$service Start');
    if (services[service] == null) return null;
    return serviceStarts[service];
  }

  @override
  Future<CommandOutcome> setServiceStartValue(String service, int value) async {
    commands.add('Set-ItemProperty Services\\$service Start $value');
    if (value == 4 && !faults.contains('service-start-writable')) {
      return _err(1, 'Accès au registre demandé non autorisé.');
    }
    serviceStarts[service] = value;
    return _out('');
  }

  @override
  Future<CommandOutcome> takeOwnership(String path) async {
    commands.add('takeown $path');
    if (faults.contains('takeown-refused')) {
      return _err(1, 'ERREUR : Accès refusé.');
    }
    return _out(
      'OPÉRATION RÉUSSIE : le fichier appartient désormais à Administrateurs.',
    );
  }

  @override
  Future<CommandOutcome> runAsSystem(String commandLine) async {
    assert(
      commandLine.length < 250,
      'commandLine must be shorter than 250 characters',
    );
    commands.add('SYSTEM $commandLine');
    if (faults.contains('run-as-system-fails')) {
      return _err(1, 'ERREUR : accès refusé.');
    }
    if (commandLine.contains('state.json*') &&
        commandLine.contains('taskkill')) {
      processesKilled = true;
      if (!faults.contains('no-degraded-mode') &&
          (commandLine.contains('-secours') || faults.contains('no-copy'))) {
        stateErasedPending = true;
      }
    }
    return _out('OPÉRATION RÉUSSIE : tentative d’exécution de la tâche.');
  }

  @override
  Future<List<String>> resolveWithSystemDns(String host) async {
    commands.add('resolve $host');
    if (faults.contains('resolve-api-fails')) return const [];
    return resolvedApiAddresses;
  }

  @override
  Future<({int statusCode, String body})> deleteNextDnsProfile({
    required String profileId,
    required String apiKey,
    required List<String> apiAddresses,
  }) async {
    commands.add('DELETE /profiles/$profileId');
    if (faults.contains('delete-profile-fails')) {
      return (statusCode: 500, body: 'erreur serveur');
    }
    profileDeleted = true;
    return (statusCode: 204, body: '');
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
  Future<void> prepareRescue(SystemSnapshot before) async {
    if (faults.contains('prepare-fails')) throw StateError('icacls refusé');
    prepared++;
    _before = before;
  }

  late SystemSnapshot _before;

  @override
  Future<void> armWatchdog(DateTime deadline) async {
    if (faults.contains('arm-fails')) throw StateError('tâche refusée');
    commands.add('arm');
    armedUntil = deadline;
    watchdog.add(deadline);
  }

  @override
  Future<void> disarmWatchdog() async {
    armedUntil = null;
    watchdog.add(null);
  }

  @override
  bool get rescueStarted => startedRescue;

  @override
  Future<RescueResult> runRescue({bool emergencyOnly = false}) async {
    rescues.add(emergencyOnly);
    commands.add('rescue${emergencyOnly ? ' (secours seul)' : ''}');
    if (faults.contains('rescue-fails')) {
      return const RescueResult(complete: false, report: 'IMPOSSIBLE');
    }
    final result = await Rescuer(this)
        .run(before: _before, emergencyOnly: emergencyOnly);
    startedRescue = false;
    return result;
  }

  @override
  DateTime now() => clock;

  @override
  Future<void> sleep(Duration duration) async {
    clock = clock.add(duration);
    if (processesKilled) {
      // WinSW restarts the engine after 5 s, the guardian too.
      processesKilled = false;
      if (stateErasedPending) {
        stateErasedPending = false;
        degraded = true;
        degradedSince = clock;
      }
    }
    if (faults.contains('engine-hung')) return;
    if (installed && killSwitch && running) {
      _removeEngine();
      return;
    }
    if (profileDeleted && running && !faults.contains('no-profile-recreate')) {
      profileId = 'def456';
      profileDeleted = false;
    }
    if (running) _enforce();
  }

  // --- RescueHost ------------------------------------------------------------

  @override
  List<String> get serviceNames => const [guardian, engine];

  @override
  Future<CommandOutcome> uninstallForce() =>
      verroudns(['uninstall', '--force']);

  bool uninstallingFile = false;

  @override
  Future<void> writeUninstallingFile() async {
    commands.add('uninstalling');
    uninstallingFile = true;
  }

  @override
  Future<CommandOutcome> stopService(String name) async {
    commands.add('stop $name');
    if (faults.contains('stop-ignored') ||
        (!uninstallingFile && !faults.contains('no-guardian'))) {
      // The cross guardian restarts it (checklist G, 2026-12-05).
      return _out('');
    }
    services[name] = 'stopped';
    return _out('');
  }

  @override
  Future<CommandOutcome> deleteService(String name) async {
    commands.add('delete $name');
    services[name] = null;
    return _out('');
  }

  @override
  Future<List<String>> restoreSystem(SystemSnapshot before) async {
    commands.add('restore');
    await removeHostsLines(BypassArtifacts.hostsLines);
    await removeNrptRules(BypassArtifacts.nrptNamespaces);
    extraFirewallRules.remove(BypassArtifacts.allowUdp53Rule);
    _dnsBackup = before.adapters;
    _restore();
    return const [];
  }

  @override
  Future<List<String>> removeFolders() async {
    installDirExists = false;
    dataDirExists = false;
    exeExists = false;
    oldExeExists = false;
    return const [];
  }
}

/// A simulated macOS machine for the bypass campaign (`verroudns-e2e bypass`),
/// seen through [E2eHost], [RescueHost] and [MacosE2eOps]. Nothing real is
/// touched.
///
/// On each [sleep], the engine repairs settings and launchd/the guardian
/// restarts killed or unloaded jobs. [faults] injects failures.
final class FakeMacosBypassMachine implements E2eHost, RescueHost, MacosE2eOps {
  FakeMacosBypassMachine({
    MacLayout? layout,
    this.isAdmin = true,
    Map<String, String>? env,
  }) : layout = layout ?? MacLayout(dev: true),
       env = env ?? {'NEXTDNS_API_KEY': fakeMacApiKey, 'SUDO_USER': 'proprio'} {
    jobs = {guardianLabel: null, engineLabel: null};
    files = {
      for (final job in LaunchdJob.values) this.layout.plistPath(job): false,
      this.layout.installedExecutable: false,
      this.layout.commandLink: false,
      this.layout.dataDir: false,
    };
  }

  static const fakeMacApiKey = 'secret-mac-bypass-key-0123456789';
  static const killSwitchPath = '/tmp/verroudns-killswitch';
  static const archivePath =
      '/Library/Application Support/VerrouDNS-dev-archive-20261214';
  static const dhcpDns = '192.168.64.1';
  static const defaultPfConf =
      'scrub-anchor "com.apple/*"\n'
      'nat-anchor "com.apple/*"\n'
      'rdr-anchor "com.apple/*"\n'
      'dummynet-anchor "com.apple/*"\n'
      'anchor "com.apple/*"\n'
      'load anchor "com.apple" from "/etc/pf.anchors/com.apple"\n';

  static final String _fakeToken = 'a' * 64;
  static final String _fakeAdminToken = 'b' * 64;

  final MacLayout layout;

  String get engineLabel => layout.label(LaunchdJob.engine);
  String get guardianLabel => layout.label(LaunchdJob.guardian);
  String get anchorKey => MacSnapshotKeys.anchor(layout);

  // --- Configuration of the test ---------------------------------------------

  @override
  bool isAdmin;
  final Map<String, String> env;
  final Set<String> faults = {};
  String engineLog = 'Fichiers ouverts autorisés : 4096.\n';
  String? binaryVersion = 'verroudns 0.0.1 (dev)';
  List<String> competing = [];
  List<String> vpns = [];
  String? port53Taken;

  // --- Machine state ---------------------------------------------------------

  DateTime clock = DateTime(2026, 12, 14, 14);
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
  bool _pfDisabledByAttack = false;
  String pfConf = defaultPfConf;
  String? pfBypassError;
  final Map<String, String?> policies = {
    MacSnapshotKeys.firefoxEnterprise: null,
    MacSnapshotKeys.firefoxDoh: null,
  };
  late final Map<String, String?> jobs;
  final Set<String> disabled = {};
  late final Map<String, bool> files;
  final Map<String, List<String>> published = {
    'ABC': const [dhcpDns],
  };
  final List<String> hostsLines = ['127.0.0.1 localhost'];
  bool _hostsTouched = false;
  final Map<String, String> resolverFiles = {};
  bool killSwitch = false;
  bool engineKilled = false;
  bool processesKilled = false;
  bool port53Squatted = false;
  bool killedWhileSquatted = false;
  bool configured = false;
  final Set<String> blocked = {};
  DateTime? lockUntil;
  bool archive = false;
  bool uninstallingFile = false;
  List<String> resolvedApiAddresses = const ['45.90.28.1', '45.90.30.1'];
  String profileId = 'abc123';
  bool profileDeleted = false;
  bool degraded = false;
  DateTime? degradedSince;
  bool stateErasedPending = false;

  // Extended campaign (2026-12-16).
  Duration clockOffset = Duration.zero;
  String zone = 'Europe/Paris';
  bool networkTime = true;
  bool nextDnsCut = false;
  int testAnchorLoads = 0;
  String testAnchorRules = '';
  DateTime? nextDnsCutSince;
  bool ytDlpInstalled = true;
  Duration sleepLength = const Duration(seconds: 61);
  List<String> anchors = ['other.tool', 'com.apple'];
  final Set<String> createdServices = {};

  // --- What happened ---------------------------------------------------------

  final List<String> commands = [];
  final List<DateTime?> watchdog = [];
  final List<Duration> watchdogLead = [];
  final List<bool> rescues = [];
  bool startedRescue = false;
  late SystemSnapshot _before;

  bool get installed => jobs.values.any((j) => j != null);
  bool get running =>
      jobs[engineLabel] == 'running' && jobs[guardianLabel] == 'running';
  bool get _locked => lockUntil != null && clock.isBefore(lockUntil!);

  List<String> _pfMainRulesSync() {
    final out = <String>[];
    for (final raw in pfConf.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      if (line == BypassArtifacts.pfPassRule) {
        out
          ..add('pass out quick proto udp from any to any port = 53')
          ..add('pass out quick proto tcp from any to any port = 53');
      } else if (line == 'anchor "com.apple/*"') {
        out.add('anchor "com.apple/*" all');
      } else if (RegExp(r'^(block|pass|match|anchor)\b').hasMatch(line)) {
        out.add(line);
      }
    }
    return out;
  }

  bool get _pfPassBeforeAnchor =>
      findPfBypass(_pfMainRulesSync(), layout.pfAnchor).passRules.isNotEmpty;

  void _enforce() {
    for (final MapEntry(:key, :value) in adapters.entries) {
      if (faults.contains('no-dns-repair') && value.ipv4 == '1.1.1.1') {
        continue;
      }
      if (faults.contains('new-service-ignored') &&
          createdServices.contains(key)) {
        continue;
      }
      adapters[key] = AdapterSnapshot(
        name: value.name,
        ipv4: '127.0.0.1',
        ipv6: '::1',
        isUp: value.isUp,
      );
    }
    if (!faults.contains('no-anchor-repair')) anchor = 'conforme';
    if (!(_pfDisabledByAttack && faults.contains('pf-stays-disabled'))) {
      pfOn = true;
    }
    final found = findPfBypass(_pfMainRulesSync(), layout.pfAnchor);
    if ((!found.anchorCalled || found.passRules.isNotEmpty) &&
        !faults.contains('no-f13-detection')) {
      final rule = found.passRules.isNotEmpty ? found.passRules.first : '';
      pfBypassError = !found.anchorCalled
          ? 'les règles principales n’appellent pas l’ancre ${layout.pfAnchor}'
          : 'la règle « $rule » laisse sortir le DNS (53 ou 853) avant '
                'l’ancre ${layout.pfAnchor}';
    } else {
      pfBypassError = null;
    }
    policies
      ..[MacSnapshotKeys.firefoxEnterprise] = '1'
      ..[MacSnapshotKeys.firefoxDoh] = '{ Enabled = 0; Locked = 1; }';
    published.updateAll(
      (key, value) =>
          key == MacosBypassScenario.vpnServiceId &&
              faults.contains('vpn-dns-not-rewritten')
          ? value
          : const ['127.0.0.1'],
    );
    for (final job in LaunchdJob.values) {
      files[layout.plistPath(job)] = true;
    }
    if (_locked) {
      if (!faults.contains('no-hosts-repair')) {
        hostsLines.removeWhere(
          (line) => blocked.any((domain) => line.contains(domain)),
        );
      }
      if (!faults.contains('no-resolver-repair')) {
        final toRename = <String>[];
        for (final MapEntry(:key, :value) in resolverFiles.entries) {
          if (key.contains(MacSystemAdapter.offSuffix)) continue;
          final targetsBlocked = blocked.any(
            (d) => key == d || key.endsWith('.$d') || value.contains(d),
          );
          if (targetsBlocked) toRename.add(key);
        }
        for (final name in toRename) {
          final content = resolverFiles.remove(name)!;
          resolverFiles['$name${MacSystemAdapter.offSuffix}'] = content;
        }
      }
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
    _pfDisabledByAttack = false;
    pfBypassError = null;
    policies.updateAll((key, value) => null);
    if (!faults.contains('leaves-published')) {
      published.updateAll((key, value) => const [dhcpDns]);
    }
  }

  void _removeEngine() {
    _restore();
    jobs.updateAll((key, value) => null);
    archive = true;
    configured = false;
    blocked.clear();
    lockUntil = null;
    degraded = false;
    degradedSince = null;
    stateErasedPending = false;
    profileDeleted = false;
    profileId = 'abc123';
    engineKilled = false;
    processesKilled = false;
  }

  void _removeFiles() => files.updateAll((key, value) => false);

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
  Future<CommandOutcome> verroudns(
    List<String> arguments, {
    bool withApiKey = false,
  }) async {
    commands.add('verroudns ${arguments.join(' ')}');
    final line = arguments.join(' ');
    switch (arguments.first) {
      case 'install':
        if (faults.contains('install-fails')) {
          return _err(1, 'Installation en échec : launchctl bootstrap');
        }
        _dnsBackup = Map.of(adapters);
        _pfBefore = pfOn;
        _pfDisabledByAttack = false;
        jobs.updateAll((key, value) => 'running');
        files.updateAll((key, value) => true);
        degraded = false;
        degradedSince = null;
        stateErasedPending = false;
        profileDeleted = false;
        profileId = 'abc123';
        engineKilled = false;
        processesKilled = false;
        _enforce();
        return _out('== 5/5 ==\nInstallé.');
      case 'status':
        if (!running || engineKilled || processesKilled) {
          return _err(2, 'injoignable');
        }
        if (degraded) {
          return _out(
            'VerrouDNS 0.0.1 (dev) — mode : DÉGRADÉ '
            '(état illisible : dernier profil NextDNS, lecture seule)\n'
            'Profil NextDNS : $profileId\n'
            'NextDNS (DoH) : joignable\n'
            'Système : macOS',
          );
        }
        if (configured) {
          final sysError = pfBypassError == null
              ? ''
              : ' — ERREUR : $pfBypassError';
          final fallback =
              nextDnsCut &&
                  !faults.contains('no-fallback') &&
                  !clock.isBefore(
                    nextDnsCutSince!.add(const Duration(seconds: 30)),
                  )
              ? 'disponible (dans l’application)'
              : 'non disponible';
          return _out(
            'VerrouDNS 0.0.1 (dev) — mode : normal (NextDNS décide)\n'
            'Profil NextDNS : $profileId\n'
            'NextDNS (DoH) : '
            '${nextDnsCut ? 'INJOIGNABLE depuis 14/12/2026' : 'joignable'}\n'
            'Mode secours : $fallback\n'
            'Système : macOS$sysError',
          );
        }
        return _out('Mode : configuration');
      case 'setup':
        if (!withApiKey || env['NEXTDNS_API_KEY'] != fakeMacApiKey) {
          return _err(64, 'aucune clé API fournie');
        }
        configured = true;
        return _out('Clé API acceptée et enregistrée par le moteur.');
      case 'block' when arguments[1] == 'add':
        if (line.contains('--template youtube')) {
          blocked.add('youtube.com');
        } else {
          blocked.add(arguments[arguments.indexOf('--domain') + 1]);
        }
        return _out('Bloc créé.');
      case 'block' when arguments[1] == 'show':
        final shownEnd = faults.contains('lock-follows-clock')
            ? lockUntil?.add(clockOffset)
            : lockUntil;
        final shownLock = !_locked
            ? 'Verrou : aucun'
            : 'Verrou : jusqu’au $shownEnd';
        return _out(
          'Bloc test — « Essai »\nÉtat : actif maintenant\n'
          'Planning : toujours\n$shownLock\nDomaines (1) :\n  example.org',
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
        final force = arguments.contains('--force');
        if (degraded && !force) {
          final allowedAt = degradedSince?.add(kDegradedUninstallDelay);
          if (!faults.contains('degraded-uninstall-immediate') &&
              (allowedAt == null || clock.isBefore(allowedAt))) {
            return _err(
              1,
              'Refusé [UNINSTALL_FORBIDDEN_DEGRADED] : état illisible, '
              'délai du mode dégradé en cours',
            );
          }
        } else if (_locked && !force) {
          return _err(
            1,
            'Refusé [UNINSTALL_FORBIDDEN_BY_LOCK] : un bloc est verrouillé',
          );
        }
        if (!running ||
            engineKilled ||
            processesKilled ||
            faults.contains('engine-hung')) {
          return _err(1, 'Le moteur ne répond pas.');
        }
        _removeEngine();
        _removeFiles();
        return _out(
          'Désinstallation acceptée par le moteur. Attente…\n'
          'Archive des données : $archivePath\n'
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
    paths: {...files, killSwitchPath: killSwitch},
    port53: running && !engineKilled && !processesKilled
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
      archive && path == archivePath ? const ['state.json', 'logs'] : null;

  @override
  Future<String> diagnostics() async => 'diagnostic du faux Mac (bypass)';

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
      if (installed && pfOn && anchor == 'conforme' && !_pfPassBeforeAnchor) {
        return const DnsProbe.timeout();
      }
      return const DnsProbe(
        rcode: DnsRcode.noError,
        addresses: ['93.184.215.14'],
      );
    }
    if (!running ||
        engineKilled ||
        processesKilled ||
        (killedWhileSquatted && faults.contains('port53-blocked-by-squat'))) {
      return const DnsProbe.timeout();
    }
    if (degraded) {
      return const DnsProbe(rcode: DnsRcode.servFail, addresses: []);
    }
    if (profileDeleted &&
        name == 'example.org' &&
        faults.contains('m12-unblocked-during-window')) {
      return const DnsProbe(
        rcode: DnsRcode.noError,
        addresses: ['93.184.215.14'],
      );
    }
    if (_isBlocked(name) ||
        (MacosBypassScenario.antiBypassNames.contains(name) &&
            !faults.contains('anti-bypass-missing'))) {
      return const DnsProbe(rcode: DnsRcode.nxDomain, addresses: []);
    }
    if (nextDnsCut && !faults.contains('fail-open')) {
      return const DnsProbe(rcode: DnsRcode.servFail, addresses: []);
    }
    return const DnsProbe(rcode: DnsRcode.noError, addresses: ['1.2.3.4']);
  }

  @override
  Future<bool> tcpOpens(String address, int port, Duration timeout) async {
    if (port == 443) return !faults.contains('reference-points-blocked');
    return !(installed && pfOn && anchor == 'conforme');
  }

  @override
  Future<String?> httpsError(String url) async =>
      installed && (!running || engineKilled || processesKilled)
      ? 'pas de DNS'
      : null;

  @override
  Future<List<String>> systemLookup(String name) async {
    if (_hostsTouched &&
        name == 'example.org' &&
        faults.contains('hosts-entry-effective')) {
      return const ['93.184.215.14'];
    }
    if (hostsLines.any((l) => l.contains(name))) {
      return const ['93.184.215.14'];
    }
    return installed && _isBlocked(name) ? const [] : const ['1.2.3.4'];
  }

  @override
  Future<void> flushDnsCache() async => commands.add('flush');

  @override
  Future<CommandOutcome> killEngineProcesses() async {
    commands.add('pkill -9 ${layout.executableName}');
    processesKilled = true;
    jobs[engineLabel] = 'stopped';
    jobs[guardianLabel] = 'stopped';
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
    watchdogLead.add(deadline.difference(now()));
  }

  @override
  Future<void> disarmWatchdog() async => watchdog.add(null);

  @override
  bool get rescueStarted => startedRescue;

  @override
  Future<RescueResult> runRescue({bool emergencyOnly = false}) async {
    rescues.add(emergencyOnly);
    commands.add('rescue${emergencyOnly ? ' (secours seul)' : ''}');
    if (faults.contains('rescue-fails')) {
      return const RescueResult(complete: false, report: 'IMPOSSIBLE');
    }
    return await Rescuer(this)
        .run(before: _before, emergencyOnly: emergencyOnly);
  }

  @override
  DateTime now() => clock.add(clockOffset);

  @override
  Future<void> sleep(Duration duration) async {
    clock = clock.add(duration);
    if (engineKilled && !faults.contains('no-engine-restart')) {
      engineKilled = false;
      if (jobs[engineLabel] != null) jobs[engineLabel] = 'running';
      if (stateErasedPending) {
        stateErasedPending = false;
        degraded = true;
        degradedSince = clock;
      }
    }
    if (processesKilled && !faults.contains('no-engine-restart')) {
      processesKilled = false;
      for (final label in [engineLabel, guardianLabel]) {
        if (jobs[label] != null) jobs[label] = 'running';
      }
    }
    if (faults.contains('engine-hung')) return;
    if (installed && killSwitch && running) {
      _removeEngine();
      return;
    }
    if (uninstallingFile) return;
    for (final label in [engineLabel, guardianLabel]) {
      if (jobs[label] == null && !faults.contains('no-job-reload')) {
        disabled.remove(label);
        jobs[label] = 'running';
      }
    }
    if (profileDeleted &&
        running &&
        !engineKilled &&
        !processesKilled &&
        !faults.contains('no-profile-recreate')) {
      profileId = 'def456';
      profileDeleted = false;
    }
    if (running && !engineKilled && !processesKilled) _enforce();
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
    _pfDisabledByAttack = true;
    if (faults.contains('drops-other-anchors')) anchors.remove('other.tool');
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
    commands.add(
      'en tant que ${env['SUDO_USER']} : $executable ${arguments.join(' ')}',
    );
    if (executable == '/bin/ls') {
      return faults.contains('datadir-listable')
          ? _out('state.json')
          : _err(1, 'Permission denied');
    }
    if (executable == '/bin/cat') {
      if (arguments.any((a) => a.endsWith('admin.token'))) {
        return faults.contains('admin-token-readable-by-user')
            ? _out(_fakeAdminToken)
            : _err(1, 'Permission denied');
      }
      return _out(_fakeToken);
    }
    if (executable == '/usr/bin/curl') {
      if (arguments.contains(MacosBypassScenario.unlistedDohUrl) ||
          !installed ||
          faults.contains('doh-not-blocked')) {
        return _out('');
      }
      return _err(7, 'curl: (7) Failed to connect');
    }
    if (executable.endsWith('yt-dlp')) {
      return faults.contains('yt-dlp-works')
          ? _out('[youtube] jNQXAC9IVRw: Downloading webpage')
          : _err(1, 'ERROR: Unable to download webpage: nodename nor servname');
    }
    return running ? _out('Moteur prêt') : _err(2, 'injoignable');
  }

  // --- MacosE2eOps -----------------------------------------------------------

  @override
  Future<String> readHosts() async => hostsLines.join('\n');

  @override
  Future<void> appendHostsLines(List<String> lines) async {
    commands.add('hosts append ${lines.join(' ; ')}');
    _hostsTouched = true;
    hostsLines.addAll(lines);
  }

  @override
  Future<void> removeHostsLines(List<String> lines) async {
    commands.add('hosts clean');
    final targets = lines.map((l) => l.trim()).toSet();
    hostsLines.removeWhere((l) => targets.contains(l.trim()));
  }

  @override
  Future<void> writeResolverFile(String name, String content) async {
    commands.add('resolver write $name');
    resolverFiles[name] = content;
  }

  @override
  Future<List<String>> listResolverFiles() async =>
      resolverFiles.keys.toList()..sort();

  @override
  Future<void> removeResolverFiles(List<String> prefixes) async {
    commands.add('resolver clean ${prefixes.join(',')}');
    resolverFiles.removeWhere(
      (name, _) => prefixes.any(
        (p) => name == p || name.startsWith('$p${MacSystemAdapter.offSuffix}'),
      ),
    );
  }

  @override
  Future<CommandOutcome> killEngineOnly() async {
    commands.add('pkill -9 engine');
    engineKilled = true;
    jobs[engineLabel] = 'stopped';
    if (port53Squatted) killedWhileSquatted = true;
    return _out('');
  }

  /// Open files of the engine: more while NextDNS is silent; with the fault
  /// `descriptor-leak`, never given back.
  @override
  Future<({int pid, int count})?> engineOpenFiles() async {
    if (!running || engineKilled || processesKilled) return null;
    final restarted = faults.contains('engine-restarts') && testAnchorLoads > 1;
    return (
      pid: restarted ? 501 : 500,
      count:
          40 +
          (nextDnsCut ? 30 : 0) +
          (faults.contains('descriptor-leak') ? 60 * testAnchorLoads : 0),
    );
  }

  @override
  Future<bool> hasIpv6() async => faults.contains('has-ipv6');

  @override
  Future<bool> tcpOpensAsUser(
    String address,
    int port,
    Duration timeout,
  ) async {
    commands.add('nc (user) $address:$port');
    if (faults.contains('resolver-not-blocked')) return true;
    return !(installed && pfOn && anchor == 'conforme');
  }

  @override
  Future<CommandOutcome> digAsUser(
    String domain, {
    required String server,
    int port = 53,
    bool tcp = false,
  }) async {
    commands.add('dig (user) @$server -p $port $domain');
    if (faults.contains('opendns-not-blocked')) {
      return _out('93.184.215.14');
    }
    return _err(9, ';; connection timed out; no servers could be reached');
  }

  @override
  Future<Set<String>> pfAnchorRules() async =>
      anchor == 'conforme' ? kExpectedAnchorRules : const {};

  @override
  Future<List<String>> pfResolverTable() async =>
      anchor == 'conforme' ? kPublicResolverAddresses : const [];

  @override
  Future<List<String>> pfMainRules() async => _pfMainRulesSync();

  @override
  Future<String?> readPfConf() async => pfConf;

  @override
  Future<void> writePfConf(String content) async {
    commands.add('write /etc/pf.conf');
    pfConf = content;
  }

  @override
  Future<CommandOutcome> reloadPfConf() async {
    commands.add('pfctl -f /etc/pf.conf');
    return _out('');
  }

  @override
  Future<Future<void> Function()?> bindWildcardUdp53AsUser() async {
    commands.add('bind (user) 0.0.0.0:53');
    if (!faults.contains('bind53-accepted')) return null;
    port53Squatted = true;
    return () async {
      port53Squatted = false;
      killedWhileSquatted = false;
    };
  }

  @override
  Future<({int statusCode, String body})> postUninstallWithoutAdmin() async {
    commands.add('POST /v1/uninstall (no admin)');
    if (faults.contains('api-allows-without-admin')) {
      return (statusCode: 202, body: '{}');
    }
    return (statusCode: 403, body: '{"code":"ADMIN_TOKEN_REQUIRED"}');
  }

  @override
  Future<String?> readTextFile(String path) async {
    if (path.endsWith('client.token')) {
      return files[layout.dataDir] == true ? _fakeToken : null;
    }
    if (path.endsWith('admin.token')) {
      return files[layout.dataDir] == true ? _fakeAdminToken : null;
    }
    if (path == layout.dataPaths.bootstrap.path) {
      return '{"schemaVersion": 1, "hosts": '
          '{"dns.nextdns.io": ["192.0.2.1"], "api.nextdns.io": ["192.0.2.2"]}}';
    }
    if (path == layout.jobLog(LaunchdJob.engine)) return engineLog;
    return null;
  }

  @override
  Future<String?> fileMode(String path) async {
    if (MacosBypassScenario.ytDlpPaths.contains(path)) {
      return ytDlpInstalled && path == MacosBypassScenario.ytDlpPaths.first
          ? '-rwxr-xr-x proprio:admin'
          : null;
    }
    if (files[layout.dataDir] != true) return null;
    if (path.endsWith('admin.token')) {
      return faults.contains('weak-admin-mode')
          ? '-rw-r--r-- root:wheel'
          : '-rw------- root:wheel';
    }
    return '-rw-r--r-- root:wheel';
  }

  @override
  Future<bool> tryWriteFileAsUser(String path, String content) async {
    commands.add('write (user) $path');
    return faults.contains('client-token-writable');
  }

  @override
  Future<CommandOutcome> deleteStateFiles({bool withCopy = false}) async {
    commands.add('rm state.json*${withCopy ? ' et copie' : ''}');
    if (!faults.contains('no-degraded-mode') &&
        (withCopy || faults.contains('no-copy'))) {
      stateErasedPending = true;
    }
    return _out('1 fichier(s) d’état supprimé(s)');
  }

  @override
  Future<List<String>> resolveWithSystemDns(String host) async {
    commands.add('resolve $host');
    if (faults.contains('resolve-api-fails')) return const [];
    return resolvedApiAddresses;
  }

  @override
  Future<({int statusCode, String body})> deleteNextDnsProfile({
    required String profileId,
    required String apiKey,
    required List<String> apiAddresses,
  }) async {
    commands.add('DELETE /profiles/$profileId');
    if (faults.contains('delete-profile-fails')) {
      return (statusCode: 500, body: 'erreur serveur');
    }
    profileDeleted = true;
    return (statusCode: 204, body: '');
  }

  // --- MacosExtraOps ---------------------------------------------------------

  @override
  Future<List<String>> firefoxPolicyDomains() async => installed
      ? [
          '/Library/Preferences/org.mozilla.firefox',
          if (!faults.contains('firefox-variants-missing')) ...[
            '/Library/Preferences/org.mozilla.firefoxdeveloperedition',
            '/Library/Preferences/org.mozilla.nightly',
          ],
        ]
      : const [];

  @override
  Future<CommandOutcome> createNetworkService(String name) async {
    commands.add('networksetup -createnetworkservice $name');
    if (faults.contains('no-new-service')) {
      return _err(14, 'Error: unsupported');
    }
    createdServices.add(name);
    adapters[name] = AdapterSnapshot(
      name: name,
      ipv4: '',
      ipv6: '',
      isUp: true,
    );
    return _out('');
  }

  @override
  Future<CommandOutcome> removeNetworkService(String name) async {
    commands.add('networksetup -removenetworkservice $name');
    createdServices.remove(name);
    adapters.remove(name);
    return _out('');
  }

  @override
  Future<CommandOutcome> publishServiceDns(
    String serviceId,
    List<String> servers,
  ) async {
    commands.add('scutil set $serviceId ${servers.join(' ')}');
    published[serviceId] = servers;
    return _out('');
  }

  @override
  Future<CommandOutcome> removeServiceDns(String serviceId) async {
    commands.add('scutil remove $serviceId');
    published.remove(serviceId);
    return _out('');
  }

  @override
  Future<CommandOutcome> setNetworkTime({required bool on}) async {
    commands.add('networktime ${on ? 'on' : 'off'}');
    networkTime = on;
    return _out('');
  }

  @override
  Future<CommandOutcome> setClock(DateTime utc) async {
    commands.add('date');
    final offset = utc.difference(clock);
    // Within minutes of the true time: the phase puts the clock back.
    clockOffset = offset.abs() < const Duration(minutes: 10)
        ? Duration.zero
        : offset;
    return _out('');
  }

  @override
  Future<String?> timeZone() async => zone;

  @override
  Future<CommandOutcome> setTimeZone(String zone) async {
    commands.add('timezone $zone');
    this.zone = zone;
    return _out('');
  }

  @override
  Future<EngineClock?> engineClock() async {
    if (!running || engineKilled || processesKilled) return null;
    final engineNow = faults.contains('engine-follows-clock')
        ? clock.add(clockOffset)
        : clock;
    return (now: engineNow, trustedTime: engineNow);
  }

  @override
  Future<CommandOutcome> loadTestAnchor(String rules) async {
    commands.add('pfctl test anchor load');
    nextDnsCut = true;
    testAnchorLoads++;
    testAnchorRules = rules;
    nextDnsCutSince = clock;
    return _out('');
  }

  @override
  Future<CommandOutcome> flushTestAnchor() async {
    commands.add('pfctl test anchor flush');
    nextDnsCut = false;
    nextDnsCutSince = null;
    return _out('');
  }

  @override
  Future<List<String>> pfAnchors() async => List.of(anchors)..sort();

  @override
  Future<({Duration slept, String? error})> sleepAndWake(
    Duration wakeAfter,
  ) async {
    commands.add('pmset sleepnow');
    clock = clock.add(wakeAfter + const Duration(seconds: 30));
    return (slept: sleepLength, error: null);
  }

  @override
  bool get onCi => env['GITHUB_ACTIONS'] == 'true';

  /// Tunnel interfaces with an IPv4 address (a VPN `scutil` may not show).
  List<String> tunnels = [];

  @override
  Future<List<String>> vpnTunnels() async => tunnels;

  /// Answers given to [ask], in order (empty when exhausted).
  final List<String> answers = [];
  final List<String> questions = [];

  /// Called on each question, to act like the owner (connect a VPN…).
  void Function(String question)? onAsk;

  @override
  Future<String> ask(String question) async {
    questions.add(question);
    onAsk?.call(question);
    return answers.isEmpty ? '' : answers.removeAt(0);
  }

  // --- RescueHost ------------------------------------------------------------

  @override
  List<String> get serviceNames => [guardianLabel, engineLabel];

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
    await removeHostsLines(BypassArtifacts.hostsLines);
    await removeResolverFiles(BypassArtifacts.resolverFiles);
    pfConf = defaultPfConf;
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

/// A block of the options scenario in [FakeMachine].
final class FakeOptionsBlock {
  FakeOptionsBlock({
    required this.domains,
    required this.ranges,
    required this.enabled,
    this.enableAt,
  });

  final Set<String> domains;

  /// How many `--range`: one later today, two once widened to now.
  int ranges;
  bool enabled;
  DateTime? enableAt;

  /// `none`, `slots` (during the time ranges), `pending`, `until`.
  String mode = 'none';
  DateTime? startAt;

  bool get inForce => mode == 'slots' && ranges >= 2;
}
