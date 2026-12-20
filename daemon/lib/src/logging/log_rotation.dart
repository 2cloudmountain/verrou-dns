import 'dart:io';

/// Size above which a log is rotated.
const int kLogMaxBytes = 5 * 1024 * 1024;

/// Rotated copies kept per log (`x.log.1` … `x.log.3`).
const int kLogKeptCopies = 3;

/// How often the engine looks at the sizes (macOS).
const Duration kLogRotationInterval = Duration(minutes: 1);

/// Rotates the `*.log` files of [logs] larger than [maxBytes]: copies
/// `x.log` to `x.log.1` (older copies shift up to [keep], the oldest is
/// dropped), then truncates `x.log` in place.
///
/// Copy then truncate, because the writer keeps the file open: launchd opens
/// `StandardOutPath` once in append mode (macOS, decision 011), so a renamed
/// file would keep growing under its new name. In append mode the next
/// write goes to the new end of the truncated file. The few lines written
/// between the copy and the truncation are lost: acceptable for a log.
///
/// Returns the names of the rotated logs. Never throws: a log that cannot
/// be rotated is left as it is and tried again next time.
List<String> rotateLogs(
  Directory logs, {
  int maxBytes = kLogMaxBytes,
  int keep = kLogKeptCopies,
}) {
  final rotated = <String>[];
  final List<File> files;
  try {
    if (!logs.existsSync()) return rotated;
    files = logs.listSync().whereType<File>().toList();
  } on FileSystemException {
    return rotated;
  }
  for (final file in files) {
    final name = file.uri.pathSegments.last;
    if (!name.endsWith('.log')) continue;
    try {
      if (file.lengthSync() <= maxBytes) continue;
      final base = file.path;
      for (var i = keep - 1; i >= 1; i--) {
        final older = File('$base.$i');
        if (older.existsSync()) older.renameSync('$base.${i + 1}');
      }
      file.copySync('$base.1');
      final handle = file.openSync(mode: FileMode.append);
      try {
        handle.truncateSync(0);
      } finally {
        handle.closeSync();
      }
      rotated.add(name);
    } on FileSystemException {
      // Next time.
    }
  }
  return rotated;
}
