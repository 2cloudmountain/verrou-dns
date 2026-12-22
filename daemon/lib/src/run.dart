import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/api/api_server.dart';
import 'package:verroudns_daemon/src/assets/assets.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_manager.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_source.dart';
import 'package:verroudns_daemon/src/bypass/bypass_list_store.dart';
import 'package:verroudns_daemon/src/challenge/challenge_image.dart';
import 'package:verroudns_daemon/src/dns/dns_cache.dart';
import 'package:verroudns_daemon/src/dns/dns_message.dart';
import 'package:verroudns_daemon/src/dns/dns_resolver.dart';
import 'package:verroudns_daemon/src/dns/dns_server.dart';
import 'package:verroudns_daemon/src/dns/doh_endpoint.dart';
import 'package:verroudns_daemon/src/dns/doh_upstream.dart';
import 'package:verroudns_daemon/src/dns/domain_filter.dart';
import 'package:verroudns_daemon/src/dns/failover_upstream.dart';
import 'package:verroudns_daemon/src/dns/upstream.dart';
import 'package:verroudns_daemon/src/engine/block_service.dart';
import 'package:verroudns_daemon/src/engine/challenge_manager.dart';
import 'package:verroudns_daemon/src/engine/dns_control.dart';
import 'package:verroudns_daemon/src/engine/engine.dart';
import 'package:verroudns_daemon/src/logging/daemon_logger.dart';
import 'package:verroudns_daemon/src/logging/log_rotation.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';
import 'package:verroudns_daemon/src/storage/degraded_store.dart';
import 'package:verroudns_daemon/src/storage/engine_config.dart';
import 'package:verroudns_daemon/src/storage/nextdns_leftovers.dart';
import 'package:verroudns_daemon/src/storage/state_copy.dart';
import 'package:verroudns_daemon/src/storage/state_store.dart';
import 'package:verroudns_daemon/src/system/binary_files.dart';
import 'package:verroudns_daemon/src/system/command_runner.dart';
import 'package:verroudns_daemon/src/system/descriptor_watch.dart';
import 'package:verroudns_daemon/src/system/macos/launchd.dart';
import 'package:verroudns_daemon/src/system/macos/macos_cli.dart';
import 'package:verroudns_daemon/src/system/macos/macos_host.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/macos/macos_state_copy.dart';
import 'package:verroudns_daemon/src/system/macos/network_watcher.dart';
import 'package:verroudns_daemon/src/system/open_file_limit.dart';
import 'package:verroudns_daemon/src/system/system_adapter.dart';
import 'package:verroudns_daemon/src/system/windows/registry.dart';
import 'package:verroudns_daemon/src/system/windows/service_guard.dart';
import 'package:verroudns_daemon/src/system/windows/service_manager.dart';
import 'package:verroudns_daemon/src/system/windows/windows_cli.dart';
import 'package:verroudns_daemon/src/system/windows/windows_installer.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_state_copy.dart';
import 'package:verroudns_daemon/src/system/windows/windows_uninstaller.dart';
import 'package:verroudns_daemon/src/system/windows/winsw.dart';
import 'package:verroudns_daemon/src/update/release_installer.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

/// Exit codes (BSD `sysexits`).
const int exitUnavailable = 69;

/// The engine stopped to be restarted on a new binary (locked update,
/// decision 018): a failure code, so that WinSW (`onfailure restart`)
/// restarts it; launchd restarts it anyway (`KeepAlive`).
const int exitRestartForUpdate = 75;
const int exitIoError = 74;

/// The engine ran out of file descriptors and stopped so that its service
/// starts it again (`EX_OSERR`, see [DescriptorWatch]).
const int exitOutOfDescriptors = 71;
const int exitConfig = 78;

/// How often the engine retries to bind port 53 (decision 008).
const Duration kDnsBindRetry = Duration(seconds: 15);

/// Options of `verroudns run`.
final class RunOptions {
  const RunOptions({
    required this.dataDir,
    required this.dnsPort,
    required this.apiPort,
    required this.dryRun,
    this.service = false,
    this.logLevel = kVerrouDev ? LogLevel.debug : LogLevel.info,
  });

  final String dataDir;
  final int dnsPort;
  final int apiPort;
  final bool dryRun;

  /// `run --service`: the Windows service started by WinSW (decision 009).
  final bool service;

  /// Verbosity level of the daemon log.
  final LogLevel logLevel;
}

/// What differs between the dry run and the installed service.
final class _Host {
  _Host({
    required this.paths,
    required this.system,
    required this.dnsAddresses,
    required this.dnsPort,
    required this.apiPort,
    required this.retryDnsBind,
    required this.description,
    this.stateCopy,
    this.uninstaller,
    this.releaseInstaller,
    this.onStarted,
    this.onTokenCreated,
  });

  final DataPaths paths;
  final SystemAdapter system;
  final List<InternetAddress> dnsAddresses;
  final int dnsPort;
  final int apiPort;

  /// Service: keep retrying port 53 instead of exiting.
  final bool retryDnsBind;
  final String description;

  /// Spare copy of the state (decision 024, D7), `null` in the dry run.
  final StateCopy? stateCopy;
  final Uninstaller? uninstaller;

  /// Puts a new binary in place (locked update); `null` in the dry run.
  final ReleaseInstaller? releaseInstaller;

  /// Extra loops once the engine runs (the guardian watch); returns a
  /// function that stops them.
  final void Function() Function(Engine engine, void Function(String) log)?
  onStarted;

  /// Gives a token the rights `install` gives it, when the engine had to
  /// create it again: `client.token` is for every user, `admin.token` for
  /// the administrators.
  final Future<void> Function(
    File token,
    void Function(String) log, {
    required bool admin,
  })?
  onTokenCreated;
}

/// `verroudns run --dry-run` (user mode, nothing changed on the system,
/// decision 006 §1) or `verroudns run --service` (Windows service, decision
/// 009). Returns when stopped (Ctrl+C, WinSW, uninstallation, kill switch).
Future<int> runEngine(
  RunOptions options, {
  required StringSink out,
  required StringSink err,
}) async {
  if (options.dryRun == options.service) {
    err.writeln(
      'Préciser le mode : « run --dry-run » (mode utilisateur, sans rien '
      'modifier) ou « run --service » (service Windows, lancé par WinSW).',
    );
    return 64;
  }
  if (options.service && !Platform.isWindows && !Platform.isMacOS) {
    err.writeln('« run --service » : Windows et macOS seulement.');
    return 64;
  }
  if (options.dryRun && (options.dnsPort < 1024 || options.dnsPort > 65535)) {
    err.writeln(
      'En --dry-run, le port DNS doit être entre 1024 et 65535 '
      '(jamais 53).',
    );
    return 64;
  }

  const systemClock = RealSystemClock();
  final logger = DaemonLogger(
    sink: out.writeln,
    clock: systemClock,
    level: options.logLevel,
  );

  final host = !options.service
      ? _dryRunHost(options)
      : Platform.isMacOS
      ? _macHost(systemClock)
      : _windowsHost(systemClock);
  final paths = host.paths;
  final openFiles = options.service ? raiseOpenFileLimit() : null;

  final EngineConfig config;
  try {
    config = EngineConfig.load(paths.config);
  } on FormatException catch (e) {
    err.writeln('config.json invalide : ${e.message}');
    return exitConfig;
  }

  // State, or the degraded mode when neither the state, nor its copy, nor a
  // backup is readable (decision 009 §7, decision 024).
  EngineState state;
  DegradedMode? degraded;
  final sinceStore = DegradedSinceStore(paths.degradedSince);
  final store = StateStore(paths, copy: host.stateCopy);
  try {
    // Installed: `install` wrote the first state, so no state file at all
    // means they were deleted (decision 015, F3).
    final loaded = store.loadWithSource(allowFirstStart: !options.service);
    state = loaded.state;
    final source = loaded.source;
    if (source != null && source.path != paths.state.path) {
      logger.warn(
        'run',
        'state.json illisible : état lu depuis ${source.path}.',
      );
    }
    if (loaded.restoredLocks.isNotEmpty) {
      logger.warn(
        'run',
        'Verrous repris de sauvegardes plus anciennes (décision 015 §5.2) : '
            '${loaded.restoredLocks.join(', ')}.',
      );
    }
    if (source != null && source.path != paths.state.path) {
      try {
        await store.save(state);
      } on Object catch (e) {
        logger.error('run', 'Réécriture de state.json en échec : $e');
      }
    }
    await sinceStore.clear();
  } on StateUnreadableException catch (e) {
    final copies = recordDegradedEntry(paths, e, systemClock.now());
    logger.error(
      'run',
      'ÉTAT PERDU, copie de secours comprise : mode dégradé '
          '(décisions 009 §7 et 024). ${e.message}. '
          'Copies : $copies',
    );
    degraded = DegradedMode(store: sinceStore, since: sinceStore.read());
    state = EngineState.initial();
  }
  // Both are written by `install` with their rights; recreated here only if
  // missing, so that the app and `uninstall` keep working (decision 015, F5).
  Future<String> loadToken(File file, {required bool admin}) async {
    final missing = readClientToken(file) == null;
    final token = loadOrCreateClientToken(file, Random.secure());
    if (missing) {
      await host.onTokenCreated?.call(
        file,
        logger.forComponent('system'),
        admin: admin,
      );
    }
    return token;
  }

  final token = await loadToken(paths.clientToken, admin: false);
  final adminToken = await loadToken(paths.adminToken, admin: true);

  final monotonic = StopwatchMonotonicClock();
  final clock = TrustedClock(
    system: systemClock,
    monotonic: monotonic,
    lastKnownTrustedTime: state.lastKnownTrustedTime,
  );
  final dohDebug = logger.debugSink('doh');
  DnsUpstream upstreamFor(DohEndpoint endpoint) => DohUpstream(
    endpoint,
    onServerTime: clock.recordServerTime,
    debugLog: dohDebug,
  );
  // Shorter waits: the next server must still have time to answer.
  DnsUpstream failoverServerFor(DohEndpoint endpoint) => DohUpstream(
    endpoint,
    timeout: FailoverUpstream.serverTimeout,
    timeoutPerAddress: const Duration(seconds: 1),
    onServerTime: clock.recordServerTime,
    debugLog: dohDebug,
  );

  // The blocks are unknown: nothing resolves (fail-closed, decision 024 D8).
  final initialUpstream = degraded != null
      ? _FailClosedUpstream() as DnsUpstream
      : FailoverUpstream(
          config.dnsServers.map(failoverServerFor),
          clock: monotonic,
          log: logger.forComponent('dns'),
        );
  final dnsDebug = logger.debugSink('dns');
  final resolver = DnsResolver(
    upstream: initialUpstream,
    cache: DnsCache(clock: monotonic),
    antiBypass: DomainSetFilter(builtInAntiBypassList().domains),
    onQuery: dnsDebug == null
        ? null
        : (event) => dnsDebug(_formatDnsQueryEvent(event)),
  );
  // Asks Cloudflare, then Google, for the time (see
  // `Engine.trustedTimeProbe`). Only the `Date` header of the answer is used.
  final timeProbe = FailoverUpstream(
    config.dnsServers.map(failoverServerFor),
    clock: monotonic,
  );
  Future<void> probeTime() async {
    try {
      await timeProbe.exchange(buildQuery(timeProbe.probeHost, DnsType.a));
    } on Object {
      // No answer, no time: tried again at the next health tick.
    }
  }

  late final Engine engine;
  final dns = ResolverDnsControl(
    resolver: resolver,
    onResult: ({required ok}) => engine.onDnsResult(ok: ok),
  );
  final random = Random.secure();
  engine = Engine(
    initialState: state,
    store: store,
    clock: clock,
    monotonic: monotonic,
    system: host.system,
    dns: dns,
    config: config,
    blocks: BlockService(
      limits: LockLimits.current,
      templates: builtInTemplates(),
    ),
    challenges: ChallengeManager(
      random: random,
      clock: monotonic,
      renderer: ChallengeImageRenderer(random: random),
    ),
    killSwitch: kVerrouDev ? KillSwitch.forPlatform() : null,
    degraded: degraded,
    uninstaller: host.uninstaller,
    updates: switch (host.releaseInstaller) {
      null => null,
      final installer => UpdateManager(
        paths: UpdatePaths(paths),
        installer: installer,
        platform: releasePlatform(),
        current: currentRelease,
        wallClock: systemClock.now,
      ),
    },
    trustedTimeProbe: probeTime,
    bypassList: BypassListManager(
      store: BypassListStore(paths.bypassList),
      source: HttpBypassListSource(
        resolvers: [for (final e in config.dnsServers) upstreamFor(e)],
      ),
      monotonic: monotonic,
      now: () => clock.bestEffortNow,
      log: logger.forComponent('liste'),
    ),
    nextDnsFiles: nextDnsFiles(paths),
    log: logger.forComponent('engine'),
  );

  final listener = _DnsListener(
    resolver: resolver,
    addresses: host.dnsAddresses,
    port: host.dnsPort,
    retry: host.retryDnsBind,
    log: logger.forComponent('dns'),
    onError: engine.reportListenerError,
  );
  // Before the first query: no answer goes out unfiltered at startup.
  engine.loadFilters();
  if (!await listener.start()) {
    err.writeln(
      'Port DNS ${host.dnsPort} indisponible : ${listener.lastError}',
    );
    await dns.close();
    engine.bypassList?.close();
    timeProbe.close();
    return exitUnavailable;
  }
  final ApiServer api;
  try {
    api = await ApiServer.bind(
      engine: engine,
      token: token,
      adminToken: adminToken,
      port: host.apiPort,
      log: logger.forComponent('api'),
    );
  } on SocketException catch (e) {
    err.writeln('Port de l’API ${host.apiPort} indisponible : ${e.message}');
    await listener.close();
    await dns.close();
    engine.bypassList?.close();
    timeProbe.close();
    return exitUnavailable;
  }

  logger
    ..info(
      'run',
      'VerrouDNS $kVerrouVersion ($kBuildModeLabel), '
          'journal : ${logger.level.name}, ${host.description}',
    )
    ..info(
      'run',
      'DNS local : '
          '${host.dnsAddresses.map((a) => a.address).join(' et ')} port '
          '${host.dnsPort} (UDP et TCP).',
    )
    ..info(
      'run',
      'API locale : 127.0.0.1:${api.port}. Données : ${paths.directory.path}',
    );
  if (openFiles != null) {
    logger.info('run', 'Fichiers ouverts autorisés : $openFiles.');
  }
  await engine.start();
  try {
    final confirmed = await engine.confirmUpdateStartup();
    if (confirmed != null) logger.info('run', confirmed);
  } on Object catch (e) {
    logger.error('run', 'Validation de la mise à jour en échec : $e');
  }
  final stopExtras = host.onStarted?.call(engine, logger.forComponent('guard'));
  logger.info('run', options.service ? 'Prêt.' : 'Prêt. Ctrl+C pour arrêter.');

  final interrupted = Completer<void>();
  // Ctrl+C (and WinSW); launchd stops its jobs with SIGTERM.
  final signals = [
    for (final signal in [
      ProcessSignal.sigint,
      if (!Platform.isWindows) ProcessSignal.sigterm,
    ])
      signal.watch().listen((_) {
        if (!interrupted.isCompleted) interrupted.complete();
      }),
  ];
  // A descriptor leak must not leave every app without DNS for hours: the
  // engine stops and launchd starts it again (2026-12-21).
  final exhausted = Completer<void>();
  final descriptors = Platform.isWindows
      ? null
      : (DescriptorWatch(
          onExhausted: () {
            logger.error(
              'run',
              'Plus aucun descripteur de fichier libre (« Too many open '
                  'files ») : arrêt du moteur pour qu’il soit relancé.',
            );
            // Stopping may itself need descriptors and hang: leave anyway.
            Timer(
              const Duration(seconds: 20),
              () => exit(exitOutOfDescriptors),
            );
            if (!exhausted.isCompleted) exhausted.complete();
          },
        )..start());
  await Future.any([engine.done, interrupted.future, exhausted.future]);
  logger.info('run', 'Arrêt du moteur…');
  descriptors?.stop();
  stopExtras?.call();
  for (final subscription in signals) {
    await subscription.cancel();
  }
  await api.close();
  await listener.close();
  await engine.stop();
  timeProbe.close();
  logger.info('run', 'Moteur arrêté.');
  if (exhausted.isCompleted) return exitOutOfDescriptors;
  return engine.restartRequested ? exitRestartForUpdate : 0;
}

_Host _dryRunHost(RunOptions options) {
  final paths = DataPaths(Directory(options.dataDir));
  return _Host(
    paths: paths,
    system: DryRunSystemAdapter(),
    dnsAddresses: [InternetAddress.loopbackIPv4],
    dnsPort: options.dnsPort,
    apiPort: options.apiPort,
    retryDnsBind: false,
    description: 'mode DryRun : rien n’est modifié sur le système.',
  );
}

void _logTokenCreated(
  File token,
  CommandResult rights,
  void Function(String) log,
) {
  final name = token.uri.pathSegments.last;
  log('$name recréé${rights.ok ? '' : ', droits en échec : $rights'}.');
}

_Host _windowsHost(SystemClock systemClock) {
  final layout = WindowsLayout.fromEnvironment();
  final paths = layout.dataPaths;
  final commands = ProcessCommandRunner();
  final services = Win32ServiceControl();
  final adapter = realWindowsAdapter(layout, commands: commands);
  return _Host(
    paths: paths,
    system: adapter,
    dnsAddresses: [InternetAddress.loopbackIPv4, InternetAddress.loopbackIPv6],
    dnsPort: 53,
    apiPort: kApiPort,
    retryDnsBind: true,
    description: 'service Windows ${layout.engineService}.',
    stateCopy: windowsStateCopy(layout, commands),
    onTokenCreated: (token, log, {required admin}) async {
      final result = await commands.run('icacls.exe', [
        token.path,
        '/grant',
        '${admin ? kAdministratorsSid : kUsersSid}:R',
        '/Q',
      ]);
      _logTokenCreated(token, result, log);
    },
    releaseInstaller: WindowsReleaseInstaller(
      layout: layout,
      services: services,
    ),
    uninstaller: WindowsUninstaller(
      system: adapter,
      services: services,
      commands: commands,
      layout: layout,
      now: systemClock.now,
    ).call,
    onStarted: (engine, log) {
      for (final path in [
        layout.installedExecutable,
        '${paths.bin.path}\\${layout.executableName}',
      ]) {
        deleteAsideBinaries(File(path));
      }
      final guard = ServiceGuard(
        services: services,
        commands: commands,
        layout: layout,
        registry: Win32Registry(),
        log: log,
      );
      var busy = false;
      final timer = Timer.periodic(ServiceGuard.interval, (_) async {
        if (busy || engine.isUninstalling) return;
        busy = true;
        try {
          await guard.check(VerrouService.guardian);
        } finally {
          busy = false;
        }
      });
      return timer.cancel;
    },
  );
}

_Host _macHost(SystemClock systemClock) {
  // State, secrets and backups are root's alone (decision 011 §1).
  restrictUmask();
  final layout = MacLayout();
  final paths = layout.dataPaths;
  final commands = ProcessCommandRunner();
  final adapter = realMacAdapter(layout, commands: commands);
  return _Host(
    paths: paths,
    system: adapter,
    dnsAddresses: [InternetAddress.loopbackIPv4, InternetAddress.loopbackIPv6],
    dnsPort: 53,
    apiPort: kApiPort,
    retryDnsBind: true,
    description: 'service launchd ${layout.label(LaunchdJob.engine)}.',
    stateCopy: macStateCopy(layout, commands),
    onTokenCreated: (token, log, {required admin}) async {
      final result = await commands.run('/bin/chmod', [
        if (admin) '600' else '644',
        token.path,
      ]);
      _logTokenCreated(token, result, log);
    },
    uninstaller: realMacUninstaller(layout, adapter, systemClock.now).call,
    releaseInstaller: MacReleaseInstaller(layout: layout, commands: commands),
    onStarted: (engine, log) {
      for (final path in [layout.installedExecutable, layout.spareExecutable]) {
        deleteAsideBinaries(File(path));
      }
      final guard = LaunchdGuard(
        launchd: LaunchdControl(commands),
        commands: commands,
        layout: layout,
        log: log,
      );
      var busy = false;
      final timer = Timer.periodic(LaunchdGuard.interval, (_) async {
        if (busy || engine.isUninstalling) return;
        busy = true;
        try {
          await guard.check(LaunchdJob.guardian);
        } finally {
          busy = false;
        }
      });
      // launchd never rotates StandardOutPath: the engine does it for both
      // jobs (copy then truncate, see rotateLogs).
      final rotation = Timer.periodic(kLogRotationInterval, (_) {
        for (final name in rotateLogs(layout.dataPaths.logs)) {
          log('Journal $name trop gros : copié en $name.1 et vidé.');
        }
      });
      // Network change, wake, VPN: enforce at once (decision 011 §4).
      final watcher = NetworkWatcher(
        onChange: () => unawaited(engine.networkChanged()),
        log: log,
      );
      unawaited(watcher.start());
      return () {
        timer.cancel();
        rotation.cancel();
        unawaited(watcher.stop());
      };
    },
  );
}

/// The local DNS sockets. In the service, a failed bind (port 53 taken) is
/// logged, shown in the status, and retried every [kDnsBindRetry].
final class _DnsListener {
  _DnsListener({
    required this.resolver,
    required this.addresses,
    required this.port,
    required this.retry,
    required this.log,
    required this.onError,
  });

  final DnsResolver resolver;
  final List<InternetAddress> addresses;
  final int port;
  final bool retry;
  final void Function(String) log;
  final void Function(String? error) onError;

  DnsServer? _server;
  Timer? _timer;
  bool _closed = false;
  String? lastError;

  /// `false` when the bind failed and no retry is wanted.
  Future<bool> start() async {
    if (await _bind()) return true;
    if (!retry) return false;
    _timer = Timer.periodic(kDnsBindRetry, (_) async {
      if (_server != null || _closed) return;
      if (await _bind()) _timer?.cancel();
    });
    return true;
  }

  Future<bool> _bind() async {
    try {
      _server = await DnsServer.bind(
        resolver: resolver,
        addresses: addresses,
        port: port,
      );
      if (lastError != null) log('DNS local : port $port enfin disponible.');
      lastError = null;
      onError(null);
      return true;
    } on SocketException catch (e) {
      final message =
          'port DNS $port indisponible (${e.osError?.message ?? e.message})';
      if (message != lastError) {
        final next = retry
            ? ' ; nouvel essai toutes les ${kDnsBindRetry.inSeconds} s'
            : '';
        log('DNS local : $message$next.');
      }
      lastError = message;
      onError('DNS local : $message');
      return false;
    }
  }

  Future<void> close() async {
    _closed = true;
    _timer?.cancel();
    await _server?.close();
  }
}

/// Upstream of the degraded mode: every query fails, so the resolver answers
/// SERVFAIL (fail-closed, decision 024 D8).
final class _FailClosedUpstream implements DnsUpstream {
  @override
  String get label => 'aucun (mode dégradé)';

  @override
  Future<Uint8List> exchange(Uint8List query) =>
      Future.error(UpstreamException('mode dégradé : état perdu'));

  @override
  void close() {}
}

String _formatDnsQueryEvent(DnsQueryEvent event) {
  final q = event.question;
  final query = q == null
      ? '<invalid>'
      : '${q.name.isEmpty ? '.' : q.name} ${_dnsTypeName(q.type)}';
  final error = event.error == null ? '' : ' (${event.error})';
  return 'query $query -> ${event.outcome.name} [${event.upstream}]$error';
}

String _dnsTypeName(int type) => switch (type) {
  DnsType.a => 'A',
  2 => 'NS',
  5 => 'CNAME',
  DnsType.soa => 'SOA',
  12 => 'PTR',
  15 => 'MX',
  16 => 'TXT',
  DnsType.aaaa => 'AAAA',
  33 => 'SRV',
  64 => 'SVCB',
  65 => 'HTTPS',
  255 => 'ANY',
  _ => 'TYPE$type',
};
