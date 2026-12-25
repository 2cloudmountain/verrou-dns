import 'dart:io';

import 'package:verroudns_daemon/src/system/system_adapter.dart';

/// Restores the system when `uninstall` finds no service (unloaded by hand,
/// as the emergency procedure does): no engine is left to do it, and the
/// backups needed for it are deleted with [dataDir] right after.
///
/// Nothing is touched without a data folder: VerrouDNS is not installed.
/// Returns `false` when something could not be restored; the caller then
/// keeps the data folder.
Future<bool> restoreWithoutEngine({
  required SystemAdapter system,
  required Directory dataDir,
  required void Function(String message) log,
}) async {
  if (!dataDir.existsSync()) return true;
  try {
    await system.restore();
    log('Système restauré (DNS, pare-feu, navigateurs).');
    return true;
  } on SystemAdapterException catch (e) {
    for (final error in e.errors) {
      log('Restauration incomplète : $error');
    }
  } on Object catch (e) {
    log('Restauration en échec : $e');
  }
  return false;
}
