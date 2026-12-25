import 'dart:io';

/// Gives a folder the rights of the data folder (root or SYSTEM alone).
/// Throws when it cannot.
typedef ProtectDirectory = Future<void> Function(Directory directory);

/// The spare copy of `state.json`, in a second protected folder (decision
/// 024, D7): deleting the data folder alone lifts no lock.
///
/// Only read when `state.json` cannot be (see `StateStore`).
final class StateCopy {
  StateCopy(this.directory, {required this.protect});

  final Directory directory;
  final ProtectDirectory protect;

  /// Not named `state.json`: both files are put side by side when an
  /// unreadable state is copied aside for the analysis.
  static const fileName = 'state-copy.json';

  File get file => File('${directory.path}${Platform.pathSeparator}$fileName');

  /// The folder was protected by this process.
  bool _protected = false;

  /// Whether the copy already holds [encoded].
  bool holds(String encoded) {
    try {
      return _protected && file.readAsStringSync() == encoded;
    } on Object {
      return false;
    }
  }

  /// Writes [encoded] atomically, in a folder protected first: a copy others
  /// can write could be forged.
  Future<void> write(String encoded) async {
    if (!_protected || !directory.existsSync()) await _prepare();
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(encoded, flush: true);
    await temp.rename(file.path);
  }

  Future<void> _prepare() async {
    _protected = false;
    final path = directory.path;
    // On Windows any user can create a folder or a link here before the
    // engine does: a link is never followed, and only the copy is kept.
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      await Link(path).delete();
    } else if (type == FileSystemEntityType.file) {
      await File(path).delete();
    }
    await directory.create(recursive: true);
    try {
      await _removeForeignEntries();
    } on FileSystemException {
      // A planted folder can refuse the listing, even to SYSTEM. Its parent
      // still lets it be moved away; a new folder takes its place.
      final stamp = DateTime.now().microsecondsSinceEpoch;
      await directory.rename('$path.ecarte-$stamp');
      await directory.create(recursive: true);
    }
    await protect(directory);
    _protected = true;
  }

  /// Keeps only the copy in the folder.
  Future<void> _removeForeignEntries() async {
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is File && entry.uri.pathSegments.last == fileName) continue;
      await entry.delete(recursive: entry is Directory);
    }
  }
}
