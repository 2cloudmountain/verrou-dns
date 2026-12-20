import 'dart:convert';
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/cli/api_client.dart';
import 'package:verroudns_daemon/src/cli/cli_format.dart';
import 'package:verroudns_daemon/src/storage/client_token.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';

/// Lines kept from the end of each log.
const int kDiagnoseLogLines = 60;

/// `verroudns diagnose [--out <fichier>]`: one text report to hand over when
/// something goes wrong (`docs/propositions/questions-v1.md` §4). Needs no
/// admin right and works with the engine down. It holds no API key, no
/// token, no blocked domain and no DNS query: the engine's state comes
/// from the API (counts only), the system part from [systemReport], and
/// the logs without their `[dns] query` lines (development builds).
Future<int> diagnoseCommand({
  required DataPaths paths,
  required int port,
  required String version,
  required StringSink out,
  required StringSink err,
  String? outFile,
  Future<void> Function(StringSink out)? systemReport,
  DateTime Function() now = DateTime.now,
  int logLines = kDiagnoseLogLines,
}) async {
  final report = StringBuffer()
    ..writeln('VerrouDNS — rapport de diagnostic')
    ..writeln('Date : ${formatInstant(now())}')
    ..writeln('Commande : $version')
    ..writeln(
      'Système : ${Platform.operatingSystem} '
      '${Platform.operatingSystemVersion}',
    )
    ..writeln('Données : ${paths.directory.path}')
    ..writeln('\n== Moteur (API locale, port $port)');
  await _engine(report, paths, port);

  report.writeln('\n== Système');
  if (systemReport == null) {
    report.writeln('(pas de lecture du système sur ce système)');
  } else {
    try {
      await systemReport(report);
    } on Object catch (e) {
      report.writeln('Lecture du système en échec : $e');
    }
  }

  report.writeln('\n== Journaux ($logLines dernières lignes de chaque)');
  _logs(report, paths.logs, logLines);

  report
    ..writeln()
    ..writeln(
      'Ce rapport ne contient ni clé API, ni jeton, ni domaine bloqué, ni '
      'requête DNS.',
    );

  if (outFile == null) {
    out.write(report);
    return 0;
  }
  try {
    File(outFile).writeAsStringSync(report.toString(), flush: true);
  } on FileSystemException catch (e) {
    err.writeln('Écriture de $outFile impossible : ${e.message}');
    return 74;
  }
  out.writeln('Rapport écrit dans ${File(outFile).absolute.path}.');
  return 0;
}

Future<void> _engine(StringBuffer report, DataPaths paths, int port) async {
  final token = readClientToken(paths.clientToken);
  if (token == null) {
    report.writeln(
      'Jeton client illisible (${paths.clientToken.path}) : moteur non '
      'interrogé.',
    );
    return;
  }
  final client = ApiClient(port: port, token: token);
  try {
    report.writeln(formatStatus(await client.status()));
    final blocks = await client.blocks();
    report.writeln('Blocs (sans leurs domaines) :');
    if (blocks.isEmpty) report.writeln('  aucun');
    for (final view in blocks) {
      report.writeln('  ${formatBlockLine(view)}');
    }
  } on ApiException catch (e) {
    report.writeln(
      'Moteur injoignable ou refus : [${e.error.code}] ${e.error.message}',
    );
  } on Object catch (e) {
    report.writeln('Moteur injoignable : $e');
  } finally {
    client.close();
  }
}

void _logs(StringBuffer report, Directory logs, int logLines) {
  final List<File> files;
  try {
    files =
        logs.existsSync()
              ? logs
                    .listSync()
                    .whereType<File>()
                    .where((f) => f.path.endsWith('.log'))
                    .toList()
              : <File>[]
          ..sort((a, b) => a.path.compareTo(b.path));
  } on FileSystemException catch (e) {
    report.writeln('${logs.path} illisible : ${e.message}');
    return;
  }
  if (files.isEmpty) {
    report.writeln('Aucun journal dans ${logs.path}.');
    return;
  }
  for (final file in files) {
    report.writeln('\n--- ${file.uri.pathSegments.last}');
    final List<String> lines;
    try {
      lines = utf8
          .decode(file.readAsBytesSync(), allowMalformed: true)
          .split(RegExp(r'\r?\n'));
    } on FileSystemException catch (e) {
      report.writeln('illisible : ${e.message}');
      continue;
    }
    final kept = [
      for (final line in lines)
        if (!line.contains('[dns] query')) line,
    ];
    final dropped = lines.length - kept.length;
    if (dropped > 0) {
      report.writeln('($dropped ligne(s) de requêtes DNS retirées)');
    }
    report.writeln(
      kept.skip(kept.length > logLines ? kept.length - logLines : 0).join('\n'),
    );
  }
}
