import 'dart:math';

import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/model/block.dart';
import 'package:verroudns_core/src/schedule/schedule.dart';

// Limits on what a request can add. Checked on the requests only: an
// existing state must always stay readable.

/// Most distinct domains in all blocks.
const int kMaxDistinctDomains = 5000;

/// Most domains in one import, each block counted apart: the work grows with
/// this count, even when all the blocks hold the same domains.
const int kMaxImportedDomains = 5 * kMaxDistinctDomains;

/// Most blocks, and most time ranges in one day of a schedule: they are all
/// evaluated at every tick, on the thread that answers the DNS.
const int kMaxBlocks = 200;
const int kMaxRangesPerDay = 48;

/// Checks the number of blocks after a change that adds some.
List<RuleViolation> validateBlockCount(int count) => [
  if (count > kMaxBlocks)
    const RuleViolation(
      ErrorCodes.tooManyBlocks,
      'Trop de blocs : $kMaxBlocks au plus.',
    ),
];

/// Checks the number of time ranges of a new [schedule].
List<RuleViolation> validateRangeCount(Schedule schedule) => [
  if (schedule is WeeklySchedule)
    ...validateDayRangeCount(
      schedule.days.values.fold(0, (most, r) => max(most, r.length)),
    ),
];

/// Checks the [count] of time ranges of one day.
List<RuleViolation> validateDayRangeCount(int count) => [
  if (count > kMaxRangesPerDay)
    const RuleViolation(
      ErrorCodes.tooManyTimeRanges,
      'Trop de plages horaires : $kMaxRangesPerDay par jour au plus.',
    ),
];

/// Checks the number of distinct domains of all the [blocks].
List<RuleViolation> validateDomainCount(Iterable<Block> blocks) {
  final count = {for (final b in blocks) ...b.domains}.length;
  return [
    if (count > kMaxDistinctDomains)
      RuleViolation(
        ErrorCodes.tooManyDomains,
        'Trop de domaines : $count au total, $kMaxDistinctDomains au plus.',
      ),
  ];
}

/// Checks the [count] of domains of an import, those in common included.
List<RuleViolation> validateImportedDomainCount(int count) => [
  if (count > kMaxImportedDomains)
    RuleViolation(
      ErrorCodes.tooManyDomains,
      'Trop de domaines dans l’ensemble des blocs : $count, '
      '$kMaxImportedDomains au plus.',
    ),
];

/// An id derived from [name] (`[a-z0-9-]`), made unique among [taken] with a
/// suffix.
String freeBlockId(String name, Set<String> taken) {
  var base = name
      .toLowerCase()
      .replaceAll(RegExp('[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  if (base.isEmpty) base = 'bloc';
  if (base.length > 48) base = base.substring(0, 48);
  var candidate = base;
  for (var i = 2; taken.contains(candidate); i++) {
    candidate = '$base-$i';
  }
  return candidate;
}
