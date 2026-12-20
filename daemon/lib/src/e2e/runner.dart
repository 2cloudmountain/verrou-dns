import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:verroudns_daemon/src/e2e/e2e_host.dart';
import 'package:verroudns_daemon/src/e2e/report.dart';
import 'package:verroudns_daemon/src/e2e/snapshot.dart';

/// Exit codes of the system test (decision 012 §1).
abstract final class E2eExit {
  static const ok = 0;
  static const failedRestored = 1;
  static const failedNotRestored = 2;
  static const rebootPending = 3;
  static const refused = 64;
}

enum CheckStatus { ok, warning, failed }

@immutable
final class CheckResult {
  const CheckResult(this.label, this.status, [this.detail]);

  factory CheckResult.fromJson(Map<String, Object?> json) => CheckResult(
    json['label']! as String,
    CheckStatus.values.byName(json['status']! as String),
    json['detail'] as String?,
  );

  final String label;
  final CheckStatus status;
  final String? detail;

  Map<String, Object?> toJson() => {
    'label': label,
    'status': status.name,
    'detail': detail,
  };
}

@immutable
final class PhaseResult {
  const PhaseResult({
    required this.id,
    required this.title,
    required this.checks,
    required this.duration,
  });

  factory PhaseResult.fromJson(Map<String, Object?> json) => PhaseResult(
    id: json['id']! as String,
    title: json['title']! as String,
    checks: [
      for (final c in json['checks']! as List<Object?>)
        CheckResult.fromJson(c! as Map<String, Object?>),
    ],
    duration: Duration(seconds: json['seconds']! as int),
  );

  final String id;
  final String title;
  final List<CheckResult> checks;
  final Duration duration;

  bool get failed => checks.any((c) => c.status == CheckStatus.failed);

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'checks': [for (final c in checks) c.toJson()],
    'seconds': duration.inSeconds,
  };
}

/// A check failed: the phase stops there.
final class StepFailed implements Exception {
  StepFailed(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Saves the full output of each command in `preuves/` (decision 012 §6).
final class Evidence {
  Evidence(this.directory);

  final Directory directory;
  int _count = 0;

  /// Writes [content] to `NN-<name>.txt` and returns the file name.
  String save(String name, String content) {
    directory.createSync(recursive: true);
    _count = directory.listSync().length + 1;
    final safe = name
        .toLowerCase()
        .replaceAll(RegExp('[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-|-$'), '');
    final file = '${_count.toString().padLeft(2, '0')}-$safe.txt';
    File('${directory.path}${Platform.pathSeparator}$file')
        .writeAsStringSync(content);
    return file;
  }
}

/// What a phase can use, and where it records its checks.
final class PhaseContext {
  PhaseContext({
    required this.host,
    required this.evidence,
    required this.data,
    required this.progress,
    this.before,
  });

  final E2eHost host;
  final Evidence evidence;

  /// Values kept between phases and across a reboot (lock end...).
  final Map<String, String> data;

  /// One line per check, for the console.
  final void Function(String line) progress;

  /// The snapshot taken before any change (set by the first phase).
  SystemSnapshot? before;

  final List<CheckResult> checks = [];

  void ok(String label, [String? detail]) =>
      _add(CheckResult(label, CheckStatus.ok, detail));

  void warn(String label, String detail) =>
      _add(CheckResult(label, CheckStatus.warning, detail));

  Never fail(String label, [String? detail]) {
    _add(CheckResult(label, CheckStatus.failed, detail));
    throw StepFailed(detail == null ? label : '$label : $detail');
  }

  // An assertion: the condition reads first, like `expect`.
  void check(bool condition, String label, {String? detail}) {
    final shown = detail == null || detail.trim().isEmpty ? null : detail;
    condition ? ok(label, shown) : fail(label, shown);
  }

  void _add(CheckResult result) {
    checks.add(result);
    final mark = switch (result.status) {
      CheckStatus.ok => 'OK   ',
      CheckStatus.warning => 'NOTE ',
      CheckStatus.failed => 'ÉCHEC',
    };
    progress(
      '  $mark ${result.label}'
      '${result.detail == null ? '' : ' — ${result.detail}'}',
    );
  }

  /// Runs `verroudns-dev` and keeps its output as evidence.
  Future<CommandOutcome> cli(
    List<String> arguments, {
    bool withApiKey = false,
  }) async {
    final r = await host.verroudns(arguments, withApiKey: withApiKey);
    evidence.save(
      'verroudns ${arguments.join(' ')}',
      '> verroudns-dev ${arguments.join(' ')}\ncode ${r.exitCode}\n'
          '--- sortie ---\n${r.stdout}\n--- erreurs ---\n${r.stderr}\n',
    );
    return r;
  }

  /// Keeps the output of any other command as evidence.
  CommandOutcome keep(String name, CommandOutcome r) {
    evidence.save(
      name,
      '$name\ncode ${r.exitCode}\n--- sortie ---\n${r.stdout}\n'
      '--- erreurs ---\n${r.stderr}\n',
    );
    return r;
  }

  /// Polls [condition] every [every] until it holds or [max] has passed.
  Future<bool> waitUntil(
    Duration max,
    Future<bool> Function() condition, {
    Duration every = const Duration(seconds: 1),
  }) async {
    final end = host.now().add(max);
    while (true) {
      if (await condition()) return true;
      if (!host.now().isBefore(end)) return false;
      await host.sleep(every);
    }
  }
}

/// One section of the checklist.
final class Phase {
  const Phase(this.id, this.title, this.body, {this.rebootBefore = false});

  final String id;
  final String title;
  final Future<void> Function(PhaseContext ctx) body;

  /// The machine must be restarted before this phase (`run --reboot`).
  final bool rebootBefore;
}

/// Runs the phases in order and writes the report (decision 012 §1).
///
/// The first phase changes nothing (guards): when it fails the run is
/// refused. After it, a failure stops the run and starts the rescue.
final class E2eRunner {
  E2eRunner({
    required this.host,
    required this.phases,
    required this.reportDir,
    required this.binaryVersion,
    this.progress = _ignore,
  });

  final E2eHost host;
  final List<Phase> phases;
  final Directory reportDir;
  final String binaryVersion;
  final void Function(String line) progress;

  static const watchdogDelay = Duration(minutes: 20);
  static const rebootWatchdogDelay = Duration(minutes: 30);
  static const stateFileName = 'etat-du-run.json';

  Evidence get _evidence => Evidence(Directory(_path('preuves')));

  String _path(String name) =>
      '${reportDir.path}${Platform.pathSeparator}$name';

  /// A fresh run. [reboot]: stop before the phases that need a restart.
  Future<int> run({bool reboot = false}) async {
    reportDir.createSync(recursive: true);
    final started = host.now();
    final selected = [
      for (final p in phases)
        if (reboot || !p.rebootBefore) p,
    ];
    return await _continue(
      started: started,
      phases: selected,
      done: const [],
      data: {},
      before: null,
    );
  }

  /// Continues a run stopped for a restart.
  Future<int> resume() async {
    final file = File(_path(stateFileName));
    if (!file.existsSync()) {
      progress('Aucun essai en attente de redémarrage dans ${reportDir.path}.');
      return E2eExit.refused;
    }
    final json = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    final next = json['next']! as String;
    final index = phases.indexWhere((p) => p.id == next);
    if (index < 0) {
      progress('Phase inconnue dans l’état sauvegardé : $next.');
      return E2eExit.refused;
    }
    file.deleteSync();
    return await _continue(
      started: DateTime.parse(json['started']! as String),
      phases: phases.sublist(index),
      done: [
        for (final p in json['done']! as List<Object?>)
          PhaseResult.fromJson(p! as Map<String, Object?>),
      ],
      data: {
        for (final MapEntry(:key, :value)
            in (json['data']! as Map<String, Object?>).entries)
          key: value! as String,
      },
      before: SystemSnapshot.fromJson(json['before']! as Map<String, Object?>),
      resumed: true,
    );
  }

  Future<int> _continue({
    required DateTime started,
    required List<Phase> phases,
    required List<PhaseResult> done,
    required Map<String, String> data,
    required SystemSnapshot? before,
    bool resumed = false,
  }) async {
    final results = [...done];
    var snapshotBefore = before;
    var guardPhase = !resumed && done.isEmpty;
    for (final (index, phase) in phases.indexed) {
      if (phase.rebootBefore && !(resumed && index == 0)) {
        if (await _armFailed(rebootWatchdogDelay, phase, results)) {
          return await _fail(started, results, snapshotBefore!, data);
        }
        File(_path(stateFileName)).writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert({
            'started': started.toIso8601String(),
            'next': phase.id,
            'done': [for (final r in results) r.toJson()],
            'data': data,
            'before': snapshotBefore!.toJson(),
          }),
        );
        _writeReport(
          RunReport(
            started: started,
            platform: host.platformLabel,
            binaryVersion: binaryVersion,
            phases: results,
            outcome: RunOutcome.rebootPending,
          ),
        );
        progress(
          '\nRedémarre la machine, puis lance en administrateur :\n'
          '  ${host.resumeCommand}\n'
          'La remise en état partira toute seule dans '
          '${rebootWatchdogDelay.inMinutes} min sans cela.',
        );
        return E2eExit.rebootPending;
      }
      if (!guardPhase && host.rescueStarted) {
        results.add(
          PhaseResult(
            id: phase.id,
            title: phase.title,
            checks: const [
              CheckResult(
                'Remise en état déjà lancée par la minuterie',
                CheckStatus.failed,
                'le script a dépassé son délai',
              ),
            ],
            duration: Duration.zero,
          ),
        );
        return await _fail(started, results, snapshotBefore!, data);
      }
      if (!guardPhase && await _armFailed(watchdogDelay, phase, results)) {
        return await _fail(started, results, snapshotBefore!, data);
      }
      progress('\n== ${phase.id}. ${phase.title} ==');
      final ctx = PhaseContext(
        host: host,
        evidence: _evidence,
        data: data,
        progress: progress,
        before: snapshotBefore,
      );
      final phaseStart = host.now();
      try {
        await phase.body(ctx);
      } on StepFailed {
        // Recorded in ctx.checks.
      } on Object catch (e) {
        ctx.checks.add(
          CheckResult('Erreur inattendue du script', CheckStatus.failed, '$e'),
        );
        progress('  ÉCHEC Erreur inattendue du script — $e');
      }
      final result = PhaseResult(
        id: phase.id,
        title: phase.title,
        checks: ctx.checks,
        duration: host.now().difference(phaseStart),
      );
      results.add(result);
      snapshotBefore = ctx.before ?? snapshotBefore;
      if (guardPhase) {
        guardPhase = false;
        // The safety net is in place before anything changes, or nothing
        // changes at all.
        if (!result.failed && snapshotBefore != null) {
          try {
            await host.prepareRescue(snapshotBefore);
            await host.armWatchdog(host.now().add(watchdogDelay));
            ctx.ok('Remise en état et minuterie de sécurité prêtes');
          } on Object catch (e) {
            ctx.checks.add(
              CheckResult(
                'Remise en état et minuterie de sécurité',
                CheckStatus.failed,
                '$e',
              ),
            );
            progress('  ÉCHEC Remise en état et minuterie de sécurité — $e');
          }
        }
        if (result.failed || snapshotBefore == null) {
          _writeReport(
            RunReport(
              started: started,
              platform: host.platformLabel,
              binaryVersion: binaryVersion,
              phases: results,
              outcome: RunOutcome.refused,
            ),
          );
          progress('\nEssai refusé : rien n’a été modifié.');
          return E2eExit.refused;
        }
        _evidence.save(
          'photo avant',
          const JsonEncoder.withIndent('  ').convert(snapshotBefore.toJson()),
        );
        continue;
      }
      if (result.failed) {
        return await _fail(started, results, snapshotBefore!, data);
      }
    }

    await host.disarmWatchdog();
    final after = await host.snapshot();
    final diffs = diffSnapshots(snapshotBefore!, after);
    final outcome = diffs.any((d) => !d.known)
        ? RunOutcome.failedRestored
        : RunOutcome.passed;
    _writeReport(
      RunReport(
        started: started,
        platform: host.platformLabel,
        binaryVersion: binaryVersion,
        phases: results,
        outcome: outcome,
        differences: diffs,
      ),
    );
    return outcome == RunOutcome.passed ? E2eExit.ok : E2eExit.failedRestored;
  }

  /// Re-arms the watchdog before [phase]; on error, records the failure in
  /// [results] and returns true.
  Future<bool> _armFailed(
    Duration delay,
    Phase phase,
    List<PhaseResult> results,
  ) async {
    try {
      await host.armWatchdog(host.now().add(delay));
      return false;
    } on Object catch (e) {
      progress('  ÉCHEC Minuterie de sécurité — $e');
      results.add(
        PhaseResult(
          id: phase.id,
          title: phase.title,
          checks: [
            CheckResult(
              'Minuterie de sécurité non reprogrammée',
              CheckStatus.failed,
              '$e',
            ),
          ],
          duration: Duration.zero,
        ),
      );
      return true;
    }
  }

  Future<int> _fail(
    DateTime started,
    List<PhaseResult> results,
    SystemSnapshot before,
    Map<String, String> data,
  ) async {
    progress('\nÉchec : collecte des preuves, puis remise en état…');
    try {
      _evidence.save('diagnostic apres echec', await host.diagnostics());
    } on Object catch (e) {
      _evidence.save('diagnostic apres echec', 'Diagnostic impossible : $e');
    }
    RescueResult rescue;
    try {
      rescue = await host.runRescue();
    } on Object catch (e) {
      rescue = RescueResult(
        complete: false,
        report: 'La remise en état n’a pas pu être lancée : $e',
      );
    }
    progress(rescue.report);
    final after = await host.snapshot();
    final diffs = diffSnapshots(before, after);
    final restored = rescue.complete && !diffs.any((d) => !d.known);
    // The rescue has run: a second, unattended one later would surprise.
    await host.disarmWatchdog();
    _writeReport(
      RunReport(
        started: started,
        platform: host.platformLabel,
        binaryVersion: binaryVersion,
        phases: results,
        outcome: restored
            ? RunOutcome.failedRestored
            : RunOutcome.failedNotRestored,
        rescue: rescue,
        differences: diffs,
      ),
    );
    return restored ? E2eExit.failedRestored : E2eExit.failedNotRestored;
  }

  void _writeReport(RunReport report) {
    final text = report.toMarkdown(finished: host.now());
    File(_path('rapport.md')).writeAsStringSync(text);
    progress('\n${report.headline}\nRapport : ${_path('rapport.md')}');
  }

  static void _ignore(String line) {}
}
