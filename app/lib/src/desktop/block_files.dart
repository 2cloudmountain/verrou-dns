import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// The export files of the blocks, chosen by the user in the native panels.
/// An interface, so that the tests never open a panel.
abstract interface class BlockFiles {
  /// The content of the file chosen, `null` when cancelled. Throws a
  /// [BlockFilesException], or the refusal of core when it is too large.
  Future<List<int>?> open();

  /// Writes [content] where the user chooses. Returns the path, `null` when
  /// cancelled. Throws a [BlockFilesException].
  Future<String?> save(String suggestedName, String content);
}

/// A file cannot be read or written: [message] is shown as is.
final class BlockFilesException implements Exception {
  BlockFilesException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// [BlockFiles] with the panels of the system. The two pickers are injectable
/// for the tests.
final class NativeBlockFiles implements BlockFiles {
  const NativeBlockFiles({
    Future<XFile?> Function() pickFile = _pickFile,
    Future<String?> Function(String suggestedName) pickSavePath = _pickSavePath,
  }) : _openPanel = pickFile,
       _savePanel = pickSavePath;

  final Future<XFile?> Function() _openPanel;
  final Future<String?> Function(String suggestedName) _savePanel;

  static const _json = XTypeGroup(label: 'JSON', extensions: ['json']);

  static Future<XFile?> _pickFile() =>
      openFile(acceptedTypeGroups: const [_json]);

  static Future<String?> _pickSavePath(String suggestedName) async =>
      (await getSaveLocation(
        acceptedTypeGroups: const [_json],
        suggestedName: suggestedName,
      ))?.path;

  @override
  Future<List<int>?> open() =>
      _reported('Impossible de lire le fichier', () async {
        final file = await _openPanel();
        if (file == null) return null;
        // Before reading: a wrong choice may be a file of several GB.
        if (await file.length() > kMaxImportBytes) throw importTooLarge();
        return await file.readAsBytes();
      });

  @override
  Future<String?> save(String suggestedName, String content) =>
      _reported('Impossible d’enregistrer le fichier', () async {
        final chosen = await _savePanel(suggestedName);
        if (chosen == null) return null;
        final file = File(_withExtension(chosen));
        // The panel only asked about the name without the extension.
        if (file.path != chosen && file.existsSync()) {
          throw BlockFilesException(
            '${file.path} existe déjà. Pour le remplacer, choisissez-le dans '
            'la liste.',
          );
        }
        await _replace(file, content);
        return file.path;
      });

  /// Writes [content] (UTF-8) next to [file], then renames: a failure (disk
  /// full) never damages the previous export, maybe the only one.
  static Future<void> _replace(File file, String content) async {
    // Through a link, not over it.
    final target = file.existsSync()
        ? await file.resolveSymbolicLinks()
        : file.path;
    final temp = File('$target.$pid.tmp');
    try {
      await temp.writeAsString(content, flush: true);
      await temp.rename(target);
    } on FileSystemException {
      if (temp.existsSync()) await temp.delete();
      rethrow;
    }
  }

  /// The panel of Windows does not add the extension to a typed name, and the
  /// file would then be missing from the panel of the import.
  static String _withExtension(String path) =>
      path.split(RegExp(r'[/\\]')).last.contains('.') ? path : '$path.json';

  /// Runs [action]; a failure of the disk or of the panel becomes a French
  /// message that starts with [problem].
  static Future<T> _reported<T>(
    String problem,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } on FileSystemException catch (e) {
      throw BlockFilesException(
        '$problem : ${e.osError?.message ?? e.message}',
      );
    } on PlatformException catch (e) {
      throw BlockFilesException('$problem : ${e.message ?? e.code}');
    }
  }
}
