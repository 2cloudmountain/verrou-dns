// Long robustness campaigns (random inputs and action sequences).
//
//   dart run tool/fuzz.dart --list
//   dart run tool/fuzz.dart --seed 42 --iterations 100000
//   dart run tool/fuzz.dart --target dns-resolver --minutes 30
//   dart run tool/fuzz.dart --target dns-resolver --case 1598099492
//
// Runs from the `daemon` folder. Touches nothing on the system: fakes,
// temporary folders, and sockets on 127.0.0.1 random high ports only.
import 'dart:io';

import 'package:args/args.dart';

import '../test/fuzz/all_targets.dart';
import '../test/fuzz/fuzz_harness.dart';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addMultiOption(
      'target',
      abbr: 't',
      help: 'Targets to run (all by default).',
    )
    ..addOption('seed', abbr: 's', help: 'Seed of the run (random by default).')
    ..addOption('iterations', abbr: 'n', help: 'Cases per target and round.')
    ..addOption('minutes', help: 'Repeat rounds with new seeds for this long.')
    ..addOption('case', help: 'Replay one case from its case seed.')
    ..addFlag('keep-going', help: 'Report failures and go on.')
    ..addFlag('list', negatable: false, help: 'List the targets.')
    ..addFlag('help', abbr: 'h', negatable: false);
  final ArgResults options;
  try {
    options = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n${parser.usage}');
    exit(64);
  }
  if (options.flag('help')) {
    stdout.writeln(parser.usage);
    return;
  }
  if (options.flag('list')) {
    for (final t in allFuzzTargets) {
      stdout.writeln('${t.name.padRight(28)} ${t.description}');
    }
    return;
  }

  final names = options.multiOption('target');
  final targets = names.isEmpty
      ? allFuzzTargets
      : [
          for (final name in names)
            allFuzzTargets.firstWhere(
              (t) => t.name == name,
              orElse: () {
                stderr.writeln('Unknown target "$name" (see --list).');
                exit(64);
              },
            ),
        ];

  final caseSeed = int.tryParse(options.option('case') ?? '');
  if (caseSeed != null) {
    for (final target in targets) {
      stdout.writeln('Replaying ${target.name} case $caseSeed');
      await replayFuzzCase(target, caseSeed);
    }
    stdout.writeln('OK');
    return;
  }

  final iterationsOption = int.tryParse(options.option('iterations') ?? '');
  final minutes = double.tryParse(options.option('minutes') ?? '');
  final deadline = minutes == null
      ? null
      : DateTime.now().add(Duration(seconds: (minutes * 60).round()));
  var seed =
      int.tryParse(options.option('seed') ?? '') ??
      DateTime.now().microsecondsSinceEpoch & 0x7FFFFFFF;
  final keepGoing = options.flag('keep-going');
  var failures = 0;
  var cases = 0;
  final watch = Stopwatch()..start();

  do {
    for (final target in targets) {
      final iterations = iterationsOption ?? target.testIterations * 10;
      final started = watch.elapsed;
      try {
        await runFuzzTarget(target, seed: seed, iterations: iterations);
        cases += iterations;
        stdout.writeln(
          '${target.name}: $iterations cases OK (seed $seed, '
          '${(watch.elapsed - started).inMilliseconds} ms)',
        );
      } on FuzzFailure catch (failure) {
        failures++;
        cases += failure.iteration + 1;
        stdout.writeln('FAILURE $failure');
        if (!keepGoing) exit(1);
      }
    }
    seed = fuzzCaseSeed(seed, 0x5EED);
  } while (deadline != null && DateTime.now().isBefore(deadline));

  stdout.writeln(
    'Done: $cases cases in ${watch.elapsed.inSeconds} s, $failures failure(s).',
  );
  if (failures > 0) exit(1);
}
