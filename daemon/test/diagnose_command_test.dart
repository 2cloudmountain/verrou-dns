import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/cli/diagnose_command.dart';
import 'package:verroudns_daemon/src/storage/data_paths.dart';

void main() {
  late Directory dir;
  late DataPaths paths;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('verroudns_diagnose_');
    paths = DataPaths(dir);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<(int, String, String)> diagnose({
    String? outFile,
    Future<void> Function(StringSink)? systemReport,
    int logLines = kDiagnoseLogLines,
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await diagnoseCommand(
      paths: paths,
      port: 1,
      version: 'verroudns 0.0.1+7 (dev)',
      out: out,
      err: err,
      outFile: outFile,
      systemReport: systemReport,
      now: () => DateTime.utc(2026, 12, 16, 12),
      logLines: logLines,
    );
    return (code, out.toString(), err.toString());
  }

  void writeLog(String name, List<String> lines) =>
      File('${paths.logs.path}/$name')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('${lines.join('\n')}\n');

  test('works with the engine down and no token', () async {
    final (code, out, _) = await diagnose();
    expect(code, 0);
    expect(out, contains('verroudns 0.0.1+7 (dev)'));
    expect(out, contains('Jeton client illisible'));
    expect(out, contains('Aucun journal'));
    expect(out, contains('ni clé API, ni jeton, ni domaine bloqué'));
  });

  test('includes the system report, and survives its failure', () async {
    var (_, out, _) = await diagnose(
      systemReport: (sink) async => sink.writeln('DNS : 127.0.0.1'),
    );
    expect(out, contains('== Système\nDNS : 127.0.0.1'));
    (_, out, _) = await diagnose(
      systemReport: (_) async => throw StateError('boom'),
    );
    expect(out, contains('Lecture du système en échec : Bad state: boom'));
  });

  test('keeps the end of each log, without the DNS queries', () async {
    writeLog('VerrouDNS.out.log', [
      for (var i = 1; i <= 5; i++) 'INFO [engine] ligne $i',
      'DEBUG [dns] query secret-site.example A -> forwarded [NextDNS]',
    ]);
    writeLog('VerrouDNS.out.log.1', ['ancienne copie']);
    final (_, out, _) = await diagnose(logLines: 3);
    expect(out, contains('--- VerrouDNS.out.log'));
    expect(out, isNot(contains('secret-site')));
    expect(out, contains('(1 ligne(s) de requêtes DNS retirées)'));
    expect(out, isNot(contains('ligne 2')));
    expect(out, contains('ligne 5'));
    expect(out, isNot(contains('ancienne copie')), reason: 'only *.log');
  });

  test('--out writes the report to a file', () async {
    final file = '${dir.path}/rapport.txt';
    final (code, out, _) = await diagnose(outFile: file);
    expect(code, 0);
    expect(out, contains('Rapport écrit dans'));
    expect(File(file).readAsStringSync(), contains('rapport de diagnostic'));
  });

  test('--out into a missing folder fails cleanly', () async {
    final (code, _, err) = await diagnose(outFile: '${dir.path}/no/r.txt');
    expect(code, 74);
    expect(err, contains('impossible'));
  });
}
