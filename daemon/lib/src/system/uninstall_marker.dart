import 'dart:io';

import 'package:verroudns_daemon/src/storage/data_paths.dart';

/// How long the `uninstalling` file suspends the cross guardian. An
/// uninstallation takes under two minutes; the emergency procedure, typed by
/// hand, a few more.
const Duration kUninstallMarkerLifetime = Duration(minutes: 15);

/// Whether an uninstallation is in progress: the `uninstalling` file exists
/// and is recent.
///
/// An older one is a leftover and is deleted. The emergency procedure
/// creates the file by hand; when VerrouDNS was started again instead of
/// being removed, the file stayed and both guardians did nothing for good,
/// without a word (2026-12-22: plists never updated, no repair).
///
/// The age decides, not the start of the engine: an engine that keeps
/// crashing and restarting must not cancel an emergency stop in progress.
bool uninstallInProgress(
  DataPaths paths, {
  required DateTime now,
  void Function(String message)? log,
}) {
  final marker = paths.uninstalling;
  final stat = marker.statSync();
  if (stat.type == FileSystemEntityType.notFound) return false;
  // Absolute: a date in the future (clock set back) must not last for good.
  final age = now.difference(stat.modified).abs();
  if (age < kUninstallMarkerLifetime) return true;
  try {
    marker.deleteSync();
    log?.call(
      'Gardien : fichier « uninstalling » oublié depuis ${age.inMinutes} min, '
      'supprimé ; la surveillance reprend.',
    );
  } on FileSystemException {
    // Deleted by the other guardian, or tried again at the next check.
  }
  return false;
}
