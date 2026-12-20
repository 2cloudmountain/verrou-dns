import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/runner.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';

enum RunOutcome {
  passed,
  refused,
  rebootPending,
  failedRestored,
  failedNotRestored,
}

/// The Markdown report of a run (decision 012 §6), in French.
final class RunReport {
  RunReport({
    required this.started,
    required this.platform,
    required this.binaryVersion,
    required this.phases,
    required this.outcome,
    this.rescue,
    this.differences = const [],
  });

  final DateTime started;
  final String platform;
  final String binaryVersion;
  final List<PhaseResult> phases;
  final RunOutcome outcome;
  final RescueResult? rescue;

  /// Final snapshot compared with the one taken before.
  final List<SnapshotDifference> differences;

  String get headline => switch (outcome) {
    RunOutcome.passed => '✅ Tout est conforme.',
    RunOutcome.refused => '⛔ Essai refusé avant tout changement.',
    RunOutcome.rebootPending => '⏸️ En attente du redémarrage.',
    RunOutcome.failedRestored => '❌ Échec, machine remise en état.',
    RunOutcome.failedNotRestored =>
      '🚨 Échec, remise en état INCOMPLÈTE : suivre la procédure de secours '
          'de la checklist.',
  };

  String toMarkdown({required DateTime finished}) {
    final out = StringBuffer()
      ..writeln('# Essai système $platform — ${_stamp(started)}')
      ..writeln()
      ..writeln('**$headline**')
      ..writeln()
      ..writeln('- Binaire : `$binaryVersion`')
      ..writeln(
        '- Durée : ${_duration(finished.difference(started))} '
        '(fin ${_stamp(finished)})',
      )
      ..writeln()
      ..writeln('## Phases')
      ..writeln()
      ..writeln('| Phase | Résultat | Durée |')
      ..writeln('|---|---|---|');
    for (final p in phases) {
      out.writeln(
        '| ${p.id}. ${p.title} | ${_phaseMark(p)} | ${_duration(p.duration)} |',
      );
    }

    final failed = phases.where((p) => p.failed).toList();
    if (failed.isNotEmpty) {
      out
        ..writeln()
        ..writeln('## Échec');
      for (final p in failed) {
        for (final c in p.checks.where((c) => c.status == CheckStatus.failed)) {
          out
            ..writeln()
            ..writeln('Phase **${p.id}**, « ${c.label} »')
            ..writeln()
            ..writeln('```')
            ..writeln(c.detail ?? '(pas de détail)')
            ..writeln('```');
        }
      }
    }

    if (rescue case final r?) {
      out
        ..writeln()
        ..writeln('## Remise en état')
        ..writeln()
        ..writeln('```')
        ..writeln(r.report)
        ..writeln('```');
    }

    if (outcome != RunOutcome.refused && outcome != RunOutcome.rebootPending) {
      out
        ..writeln()
        ..writeln('## État final comparé à la photo d’avant')
        ..writeln();
      if (differences.isEmpty) out.writeln('Identique.');
      for (final d in differences) {
        out.writeln('- ${d.known ? '⚠️ connu : ' : '❌ '}${d.description}');
      }
    }

    out
      ..writeln()
      ..writeln('## Détail des vérifications');
    for (final p in phases) {
      out
        ..writeln()
        ..writeln('### ${p.id}. ${p.title}')
        ..writeln();
      for (final c in p.checks) {
        final mark = switch (c.status) {
          CheckStatus.ok => '✅',
          CheckStatus.warning => '⚠️',
          CheckStatus.failed => '❌',
        };
        final detail = c.detail == null
            ? ''
            : ' — ${c.detail!.replaceAll('\n', ' / ')}';
        out.writeln('- $mark ${c.label}$detail');
      }
    }
    out
      ..writeln()
      ..writeln(
        'Sorties complètes des commandes, photos et journaux : dossier '
        '`preuves/`.',
      );
    return out.toString();
  }

  static String _phaseMark(PhaseResult p) {
    if (p.failed) return '❌';
    if (p.checks.any((c) => c.status == CheckStatus.warning)) return '✅ ⚠️';
    return '✅';
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _stamp(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)} '
      '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

  static String _duration(Duration d) => d.inMinutes == 0
      ? '${d.inSeconds} s'
      : '${d.inMinutes} min ${_two(d.inSeconds % 60)} s';
}
