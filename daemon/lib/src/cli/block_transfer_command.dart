import 'dart:io';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/cli/api_client.dart';
import 'package:verroudns_daemon/src/cli/cli_format.dart';

/// Exit code when a file cannot be read or written (BSD `EX_IOERR`).
const int exitIoError = 74;

/// Name standing for the standard input or output.
const String _standardStream = '-';

/// `verroudns block export [<file>|-]`: the blocks without their locks, on
/// [out] or in a new file. An existing file is only replaced with [force]:
/// it may be the only good backup.
Future<int> exportBlocksCommand(
  ApiClient client, {
  required String? target,
  required bool force,
  required StringSink out,
  required StringSink err,
}) async {
  final bundle = await client.exportBlocks();
  final text = bundle.encode();
  if (BlockExportBundle.importRefusal(text) case final reason?) {
    // Not on [out], which may be the file itself.
    err.writeln(
      'Attention : cet export ne pourra pas être importé tel quel. $reason',
    );
  }
  if (target == null || target == _standardStream) {
    out.write(text);
    return 0;
  }
  final file = File(target);
  try {
    _write(file, text, force: force);
  } on PathExistsException {
    err.writeln('$target existe déjà : --force pour le remplacer.');
    return exitIoError;
  } on FileSystemException catch (e) {
    err.writeln('Écriture de $target impossible : ${_reason(e)}');
    return exitIoError;
  }
  out
    ..writeln(
      '${bundle.blocks.length} bloc(s) exporté(s) dans '
      '${file.absolute.path}.',
    )
    ..writeln('Les verrous et les démarrages programmés ne sont pas exportés.');
  return 0;
}

/// Writes [text] next to [file], then renames: a failure (disk full) neither
/// damages the previous file nor leaves half a file.
void _write(File file, String text, {required bool force}) {
  if (!force) {
    // Also reserves the name.
    file.createSync(exclusive: true);
  } else if (file.existsSync() &&
      file.statSync().type != FileSystemEntityType.file) {
    // A pipe or a device: nothing to protect, and not to be replaced.
    file.writeAsStringSync(text, flush: true);
    return;
  }
  final target = force && file.existsSync()
      ? file.resolveSymbolicLinksSync()
      : file.path;
  final temp = File('$target.$pid.tmp');
  try {
    temp
      ..createSync(exclusive: true)
      ..writeAsStringSync(text, flush: true)
      ..renameSync(target);
  } on FileSystemException {
    if (temp.existsSync()) temp.deleteSync();
    if (!force) file.deleteSync();
    rethrow;
  }
}

/// `verroudns block import <file>|- [--dry-run]`. The file is checked here
/// first; the engine checks it again and alone decides.
Future<int> importBlocksCommand(
  ApiClient client, {
  required String source,
  required bool dryRun,
  required Stream<List<int>> input,
  required StringSink out,
  required StringSink err,
}) async {
  final Uint8List bytes;
  try {
    bytes = await _readAll(
      source == _standardStream ? input : File(source).openRead(),
    );
  } on FileSystemException catch (e) {
    err.writeln('Lecture de $source impossible : ${_reason(e)}');
    return exitIoError;
  }
  final bundle = BlockExportBundle.parseBytes(bytes);
  final result = await client.importBlocks(
    BlockImportRequest(bundle, dryRun: dryRun),
  );
  out.writeln(formatImport(bundle, result));
  return 0;
}

/// Stops past the limit: the source may have no end.
Future<Uint8List> _readAll(Stream<List<int>> source) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in source) {
    bytes.add(chunk);
    if (bytes.length > kMaxImportBytes) throw importTooLarge();
  }
  return bytes.takeBytes();
}

String _reason(FileSystemException e) => e.osError?.message ?? e.message;
