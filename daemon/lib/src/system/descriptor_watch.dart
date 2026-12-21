import 'dart:async';
import 'dart:io';

/// `EMFILE`, "Too many open files" for this process (macOS and Linux).
const int kErrnoTooManyOpenFiles = 24;

/// Whether [error] says this process has no file descriptor left.
bool isDescriptorExhaustion(Object error) {
  final osError = switch (error) {
    FileSystemException(:final osError) => osError,
    SocketException(:final osError) => osError,
    ProcessException(:final errorCode) => OSError('', errorCode),
    _ => null,
  };
  return osError?.errorCode == kErrnoTooManyOpenFiles;
}

/// Opens and closes one descriptor; `false` when the process has none left.
/// Any other failure is not this watch's business: `true`.
bool probeDescriptor() {
  try {
    File('/dev/null').openSync().closeSync();
    return true;
  } on FileSystemException catch (e) {
    return !isDescriptorExhaustion(e);
  }
}

/// Safety net for a descriptor leak (2026-12-21: the engine ran out of
/// descriptors and answered nothing for hours, every app without DNS).
/// Every [interval], [probe] opens one descriptor; after [threshold] failed
/// probes in a row, [onExhausted] is called once, and the engine stops so
/// that launchd (`KeepAlive`) starts it again with its descriptors free.
///
/// Several failures in a row, not one: a burst (many DNS clients at once)
/// may hit the limit for a moment; a leak stays.
///
/// macOS and Linux only: Windows has no such small per-process limit.
final class DescriptorWatch {
  DescriptorWatch({
    required this.onExhausted,
    this.probe = probeDescriptor,
    this.interval = const Duration(seconds: 15),
    this.threshold = 3,
  });

  final void Function() onExhausted;
  final bool Function() probe;
  final Duration interval;
  final int threshold;

  Timer? _timer;
  int _failures = 0;
  bool _fired = false;

  void start() {
    _timer ??= Timer.periodic(interval, (_) => check());
  }

  /// One probe (called by the timer; public for tests).
  void check() {
    if (_fired) return;
    if (probe()) {
      _failures = 0;
      return;
    }
    if (++_failures < threshold) return;
    _fired = true;
    stop();
    onExhausted();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }
}
