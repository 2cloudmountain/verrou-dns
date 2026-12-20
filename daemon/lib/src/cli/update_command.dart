import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/cli/api_client.dart';
import 'package:verroudns_daemon/src/cli/cli_format.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';

/// `verroudns update <dossier>` and `verroudns update --cancel` (decision
/// 018): the CLI only relays; the engine checks the admin token, the
/// signature, the version and the locks.
Future<int> updateCommand({
  required DataPaths paths,
  required int port,
  required String? source,
  required bool cancel,
  required StringSink out,
  required StringSink err,
}) async {
  if (cancel == (source != null)) {
    err.writeln(
      'Utilisation : verroudns update <dossier de la version> | '
      'verroudns update --cancel',
    );
    return 64;
  }
  final token = readClientToken(paths.clientToken);
  if (token == null) {
    err.writeln('Jeton client illisible : le moteur ne peut pas être joint.');
    return 1;
  }
  // Readable by the administrators / root only (decision 015, F5).
  final adminToken = readClientToken(paths.adminToken);
  if (adminToken == null) {
    err.writeln(
      'Jeton administrateur illisible (${paths.adminToken.path}) : lancer '
      'la commande dans un terminal administrateur (Windows) ou avec sudo '
      '(macOS).',
    );
    return 1;
  }
  final client = ApiClient(port: port, token: token);
  try {
    if (cancel) {
      await client.cancelUpdate(adminToken: adminToken);
      out.writeln('Mise à jour en attente annulée.');
      return 0;
    }
    final status = await client.requestUpdate(
      UpdateRequest(source: Directory(source!).absolute.path),
      adminToken: adminToken,
    );
    final pending = status.pendingUpdate;
    out.writeln(
      pending == null
          ? 'Mise à jour vérifiée : installation en cours, le moteur va '
                'redémarrer.'
          : formatPendingUpdate(pending, status.lockedBlockCount > 0),
    );
    return 0;
  } on ApiException catch (e) {
    err.writeln('Refusé [${e.error.code}] : ${e.error.message}');
    return 1;
  } finally {
    client.close();
  }
}

/// One line about a verified update waiting in the engine.
String formatPendingUpdate(PendingUpdateView pending, bool locked) {
  final version = '${pending.version}+${pending.build}';
  final readyAt = pending.readyAt;
  if (!locked) {
    return 'Mise à jour $version vérifiée : installation dans quelques '
        'secondes (aucun verrou actif).';
  }
  if (readyAt == null) {
    return 'Mise à jour $version vérifiée, en attente : le délai de sécurité '
        'commencera dès que l’heure fiable sera connue.';
  }
  return 'Mise à jour $version vérifiée, en attente (verrou actif) : '
      'installée le ${formatInstant(readyAt)}. Annuler : '
      '« verroudns update --cancel ».';
}
