import 'dart:io';

// Replaces the installed binaries without ever leaving their place empty for
// longer than a rename: both services run the same file, so none could
// repair the other after a power loss or on a full disk.

/// Marks a binary put aside, followed by a time stamp: a running executable
/// can be renamed on Windows, not deleted.
const List<String> _asideMarks = ['.old-', '.replaced-'];

/// Copies [source] over [target]. [finish] sets the owner and mode of the
/// copy before it takes its place. The file it replaces is kept aside when
/// [keepAside].
Future<void> replaceBinary(
  File source,
  File target, {
  Future<void> Function(File fresh)? finish,
  bool keepAside = false,
}) async {
  await target.parent.create(recursive: true);
  final fresh = File('${target.path}.new');
  if (fresh.existsSync()) await fresh.delete();
  await copyToDisk(source, fresh);
  await finish?.call(fresh);
  if (keepAside && target.existsSync()) {
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    await target.rename('${target.path}.replaced-$stamp');
  }
  await fresh.rename(target.path);
}

/// Copies [source] to [target] and waits until it is on the disk: a rename
/// may otherwise survive a power loss that the content does not.
Future<void> copyToDisk(File source, File target) async {
  await source.copy(target.path);
  final file = await target.open(mode: FileMode.append);
  try {
    await file.flush();
  } finally {
    await file.close();
  }
}

/// Deletes the binaries put aside next to [binary] by earlier repairs and
/// updates. One still running is left for the next start.
void deleteAsideBinaries(File binary) {
  final directory = binary.parent;
  final name = binary.uri.pathSegments.last;
  try {
    for (final entry in directory.listSync(followLinks: false)) {
      final other = entry.uri.pathSegments.last;
      if (entry is! File ||
          !_asideMarks.any((mark) => other.startsWith('$name$mark'))) {
        continue;
      }
      try {
        entry.deleteSync();
      } on FileSystemException {
        // Still running (Windows).
      }
    }
  } on FileSystemException {
    // No folder: nothing to clean.
  }
}
