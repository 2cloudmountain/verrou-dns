import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A real engine for the app's system test: `verroudns-dev run --dry-run`
/// on a throwaway data folder and free ports. It changes nothing on the
/// system (DryRun) and never touches the owner's dev data folder.
final class EngineProcess {
  EngineProcess._(
    this.executable,
    this.dataDir,
    this.apiPort,
    this.dnsPort,
    this._log,
  );

  /// Picks free ports and a new temporary data folder. [logFile] receives
  /// everything the engine prints.
  static Future<EngineProcess> create({
    required String executable,
    required File logFile,
  }) async {
    if (!File(executable).existsSync()) {
      throw StateError(
        'Moteur introuvable : $executable (lancer tool/app_e2e.dart, qui le '
        'compile).',
      );
    }
    final dataDir = await Directory.systemTemp.createTemp('verroudns-app-e2e-');
    logFile.parent.createSync(recursive: true);
    return EngineProcess._(
      executable,
      dataDir,
      await _freeTcpPort(),
      await _freeUdpPort(),
      logFile.openWrite(),
    );
  }

  final String executable;
  final Directory dataDir;
  final int apiPort;
  final int dnsPort;
  final IOSink _log;
  Process? _process;

  bool get isRunning => _process != null;

  /// Starts the engine and waits for « Prêt ».
  Future<void> start({Duration timeout = const Duration(seconds: 60)}) async {
    if (_process != null) return;
    _log.writeln('--- démarrage ${DateTime.now().toIso8601String()}');
    final process = await Process.start(executable, [
      '--data-dir',
      dataDir.path,
      '--port',
      '$apiPort',
      'run',
      '--dry-run',
      '--dns-port',
      '$dnsPort',
    ]);
    _process = process;
    final ready = Completer<void>();
    void onLine(String line) {
      _log.writeln(line);
      if (line.contains('Prêt') && !ready.isCompleted) ready.complete();
    }

    for (final stream in [process.stdout, process.stderr]) {
      stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(onLine);
    }
    unawaited(
      process.exitCode.then((code) {
        _log.writeln('--- moteur arrêté (code $code)');
        if (!ready.isCompleted) {
          ready.completeError(
            StateError('Le moteur s’est arrêté au démarrage (code $code).'),
          );
        }
      }),
    );
    await ready.future.timeout(
      timeout,
      onTimeout: () => throw TimeoutException(
        'Le moteur n’a pas affiché « Prêt » en ${timeout.inSeconds} s.',
      ),
    );
  }

  /// Stops the engine (no clean shutdown needed in DryRun).
  Future<void> stop() async {
    final process = _process;
    if (process == null) return;
    _process = null;
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }

  /// Stops the engine and deletes its data folder.
  Future<void> dispose() async {
    await stop();
    await _log.flush();
    await _log.close();
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        // Windows may hold the files a moment after the process ends.
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
  }

  static Future<int> _freeTcpPort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  static Future<int> _freeUdpPort() async {
    // The DNS server listens on UDP and TCP: a port free for both.
    for (var attempt = 0; attempt < 20; attempt++) {
      final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = udp.port;
      udp.close();
      try {
        final tcp = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
        await tcp.close();
        return port;
      } on SocketException {
        continue;
      }
    }
    throw StateError('Aucun port libre trouvé pour le DNS du moteur.');
  }
}
