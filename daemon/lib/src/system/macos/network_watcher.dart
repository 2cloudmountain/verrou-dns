import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:verroudns_daemon/src/system/macos/macos_tools.dart';

/// What `scutil` is asked to watch (decision 011 §4): the global DNS and
/// addresses (network change, wake), and every published service DNS (a
/// VPN connecting).
const String kWatchScript =
    'n.add State:/Network/Global/DNS\n'
    'n.add State:/Network/Global/IPv4\n'
    'n.add State:/Network/Global/IPv6\n'
    'n.add ${DynamicStore.serviceDnsPattern} pattern\n'
    'n.watch\n';

/// Calls [onChange] soon after the network configuration changes, through
/// a long-lived `scutil` process (no FFI). Several notifications within
/// [debounce] give one call. The process is started again after
/// [restartDelay] if it ends; meanwhile the 15 s health tick still runs.
final class NetworkWatcher {
  NetworkWatcher({
    required this.onChange,
    this.executable = kScutil,
    this.arguments = const [],
    this.script = kWatchScript,
    this.debounce = const Duration(milliseconds: 500),
    this.restartDelay = const Duration(seconds: 5),
    void Function(String message)? log,
  }) : _log = log ?? ((_) {});

  final void Function() onChange;

  /// The watching process (replaceable in tests).
  final String executable;
  final List<String> arguments;

  /// Written to its standard input, which then stays open.
  final String script;
  final Duration debounce;
  final Duration restartDelay;
  final void Function(String message) _log;

  Process? _process;
  Timer? _debounceTimer;
  Timer? _restartTimer;
  bool _stopped = false;

  Future<void> start() async {
    _stopped = false;
    await _spawn();
  }

  Future<void> _spawn() async {
    if (_stopped) return;
    try {
      final process = await Process.start(executable, arguments);
      _process = process;
      // Listen first: a process that ends at once (Linux CI, 2026-12-16)
      // makes the stdin write fail, and its output must not be lost.
      process.stdout
          .transform(systemEncoding.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.trim().isNotEmpty) _changed();
          });
      process.stderr.drain<void>().ignore();
      unawaited(
        process.exitCode.then((code) {
          if (_stopped) return;
          _log('Surveillance du réseau : scutil arrêté ($code), relance.');
          _scheduleRestart();
        }),
      );
      // A broken pipe here only means the process has already ended: the
      // exit handler above restarts it.
      process.stdin.done.ignore();
      try {
        process.stdin.write(script);
        await process.stdin.flush();
      } on Object catch (e) {
        _log('Surveillance du réseau : écriture vers scutil en échec ($e).');
      }
    } on Object catch (e) {
      _log('Surveillance du réseau : scutil impossible à lancer ($e).');
      _scheduleRestart();
    }
  }

  void _scheduleRestart() {
    _restartTimer?.cancel();
    _restartTimer = Timer(restartDelay, () => unawaited(_spawn()));
  }

  void _changed() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () {
      if (!_stopped) onChange();
    });
  }

  Future<void> stop() async {
    _stopped = true;
    _debounceTimer?.cancel();
    _restartTimer?.cancel();
    final process = _process;
    _process = null;
    if (process != null) {
      process.kill();
      await process.exitCode;
    }
  }
}
