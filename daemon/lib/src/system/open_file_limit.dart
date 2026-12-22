import 'dart:ffi';
import 'dart:io';

/// Open files the engine and the guardian allow themselves. launchd's
/// default (256) was reached by a descriptor leak (2026-12-21); the leak is
/// fixed, this gives room to bursts.
const int kOpenFileLimit = 4096;

/// Raises this process's own soft limit of open files to [wanted] and
/// returns the limit in force, `null` when it cannot be read (or on Windows,
/// which has no such small limit). Never lowers it, never throws.
///
/// The launchd plists ask for the same limit, but only once rewritten and
/// loaded again; this does not depend on them. No special right is needed
/// below the hard limit.
int? raiseOpenFileLimit([int wanted = kOpenFileLimit]) {
  if (!Platform.isMacOS && !Platform.isLinux) return null;
  try {
    final libc = DynamicLibrary.process();
    final malloc = libc
        .lookupFunction<
          Pointer<Void> Function(Size),
          Pointer<Void> Function(int)
        >('malloc');
    final free = libc
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('free');
    final getrlimit = libc
        .lookupFunction<
          Int Function(Int, Pointer<Uint64>),
          int Function(int, Pointer<Uint64>)
        >('getrlimit');
    final setrlimit = libc
        .lookupFunction<
          Int Function(Int, Pointer<Uint64>),
          int Function(int, Pointer<Uint64>)
        >('setrlimit');
    // RLIMIT_NOFILE.
    final resource = Platform.isMacOS ? 8 : 7;
    // struct rlimit { rlim_t rlim_cur; rlim_t rlim_max; }, both 64 bits.
    final memory = malloc(16);
    if (memory == nullptr) return null;
    try {
      final limit = memory.cast<Uint64>();
      if (getrlimit(resource, limit) != 0) return null;
      final soft = _finite(limit[0]);
      final hard = _finite(limit[1]);
      final target = wanted < hard ? wanted : hard;
      if (soft >= target) return soft;
      limit[0] = target;
      return setrlimit(resource, limit) == 0 ? target : soft;
    } finally {
      free(memory);
    }
  } on Object {
    // Symbol not found: the default limit stays.
    return null;
  }
}

/// "Unlimited" is `2^63 - 1` on macOS and `2^64 - 1` on Linux, read as -1.
int _finite(int value) => value < 0 ? 0x7fffffffffffffff : value;
