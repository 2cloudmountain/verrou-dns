/// Robustness of the JSON readers: API DTOs, events, the persisted state
/// and its backups, and the other files of the data folder. Damaged input
/// may only give a FormatException or a RuleViolationException (the
/// defined errors); an unreadable state must lead to the degraded mode
/// (StateUnreadableException), never to another failure.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import '../support/engine_fakes.dart';
import 'engine_model_targets.dart' show randomSchedule;
import 'fuzz_harness.dart';
import 'json_gen.dart';

final jsonTargets = <FuzzTarget>[
  const FuzzTarget(
    'json-dto',
    'damaged JSON for every DTO gives only the defined errors; valid input '
        'round-trips',
    _dto,
    testIterations: 2000,
  ),
  const FuzzTarget(
    'state-files',
    'damaged state, backups and data files: the first readable state, the '
        'degraded mode, or a clean config error',
    _stateFiles,
    testIterations: 150,
  ),
];

/// One reader: decodes a JSON value, and encodes its result back.
final class _Codec<T> {
  const _Codec(this.name, this.decode, this.encode);

  final String name;
  final T Function(Object? json) decode;
  final Object? Function(T value) encode;

  /// Decodes [json]; checks the round trip when it is accepted.
  void check(Object? json) {
    final T value;
    try {
      value = decode(json);
    } on FormatException {
      return;
    } on RuleViolationException {
      return;
    }
    final encoded = jsonDecode(jsonEncode(encode(value)));
    final again = encode(decode(encoded));
    if (jsonEncode(again) != jsonEncode(encoded)) {
      fuzzFail('$name: round trip changed ${jsonEncode(encoded)}');
    }
  }
}

JsonMap _map(Object? json) => asJsonMap(json, 'test');

final _codecs = <_Codec<Object?>>[
  _Codec<EngineState>(
    'EngineState',
    (j) => EngineState.parse(jsonEncode(j)),
    (v) => v.toJson(),
  ),
  _Codec<Block>('Block', (j) => Block.fromJson(_map(j)), (v) => v.toJson()),
  _Codec<Lock>('Lock', (j) => Lock.fromJson(_map(j)), (v) => v.toJson()),
  _Codec<Schedule>(
    'Schedule',
    (j) => Schedule.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<ExitPolicy>(
    'ExitPolicy',
    (j) => ExitPolicy.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<CreateBlockRequest>(
    'CreateBlockRequest',
    (j) => CreateBlockRequest.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<UpdateBlockRequest>(
    'UpdateBlockRequest',
    (j) => UpdateBlockRequest.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<LockRequest>(
    'LockRequest',
    (j) => LockRequest.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<ExtendLockRequest>(
    'ExtendLockRequest',
    (j) => ExtendLockRequest.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<UninstallRequest>(
    'UninstallRequest',
    (j) => UninstallRequest.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<EngineStatus>(
    'EngineStatus',
    (j) => EngineStatus.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<BlockView>(
    'BlockView',
    (j) => BlockView.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<ExitStarted>(
    'ExitStarted',
    (j) => ExitStarted.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<EngineEvent>(
    'EngineEvent',
    (j) => EngineEvent.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<ChallengeCommand>(
    'ChallengeCommand',
    (j) => ChallengeCommand.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<ApiError>(
    'ApiError',
    (j) => ApiError.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<BlockTemplate>(
    'BlockTemplate',
    (j) => BlockTemplate.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<VpnView>(
    'VpnView',
    (j) => VpnView.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<SetVpnRequest>(
    'SetVpnRequest',
    (j) => SetVpnRequest.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<BypassListStatus>(
    'BypassListStatus',
    (j) => BypassListStatus.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<BlockExportBundle>(
    'BlockExportBundle',
    BlockExportBundle.fromJson,
    (v) => v.toJson(),
  ),
  _Codec<BlockImportRequest>(
    'BlockImportRequest',
    (j) => BlockImportRequest.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<BlockImportResult>(
    'BlockImportResult',
    (j) => BlockImportResult.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
  _Codec<VpnChange>(
    'VpnChange',
    (j) => VpnChange.fromJson(_map(j)),
    (v) => v.toJson(),
  ),
];

/// A valid block, sometimes locked.
Block randomBlock(Random r, {String? id}) {
  final domains = <String>{
    for (var i = 0, n = r.range(0, 4); i < n; i++)
      r.pick(const ['youtube.com', 'reddit.com', 'x.com', 'a.example.org']),
  };
  return Block(
    id: id ?? r.pick(const ['a', 'b', 'c', 'yt', 'bloc-2']),
    name: r.pick(['Bloc', 'Réseaux sociaux', 'x' * 80]),
    domains: domains,
    schedule: randomSchedule(r),
    enabled: true,
    lock: r.chance(0.5)
        ? Lock(
            until: monday(10).add(Duration(minutes: r.range(1, 100000))),
            exitPolicy: ExitPolicy(
              randomTextLength: r.chance(0.5) ? r.range(20, 500) : null,
              countdown: r.chance(0.5)
                  ? Duration(minutes: r.range(15, 600))
                  : null,
            ),
            timeZone: frozenUtc,
            exitState: r.chance(0.3)
                ? CountdownRunning(monday(11))
                : const ExitIdle(),
          )
        : null,
  );
}

/// A valid state with distinct block ids.
EngineState randomState(Random r) => EngineState(
  blocks: [
    for (final id in ['a', 'b', 'c', 'd'])
      if (r.chance(0.5)) randomBlock(r, id: id),
  ],
  lastKnownTrustedTime: r.chance(0.5) ? monday(9) : null,
  nextDnsProfileId: r.chance(0.7) ? r.pick(const ['abc123', 'x1']) : null,
  vpnId: r.pick(const [kNoVpnId, 'surfshark', 'nordvpn', 'unknown-vpn']),
  vpnChange: r.chance(0.3)
      ? VpnChange(
          vpnId: 'mullvad',
          requestedAt: r.chance(0.5) ? monday(9) : null,
        )
      : null,
);

/// Valid JSON values to damage, one per codec family.
Object? _sample(Random r, String codec, JsonMap statusJson) {
  final image = ChallengeImage(
    sessionId: 's1',
    length: 20,
    generation: r.range(0, 3),
    png: Uint8List.fromList(r.bytes(r.range(0, 40))),
  );
  final status = EngineStatus.fromJson(statusJson);
  final block = randomBlock(r);
  return switch (codec) {
    'EngineState' => randomState(r).toJson(),
    'Block' => block.toJson(),
    'Lock' => (block.lock ?? randomBlock(r, id: 'z').lock)?.toJson(),
    'Schedule' => r.scheduleJson(),
    'ExitPolicy' => block.lock?.exitPolicy.toJson() ?? {'randomTextLength': 20},
    'CreateBlockRequest' => {
      'name': 'N',
      'domains': [r.domain()],
      'schedule': r.scheduleJson(),
    },
    'UpdateBlockRequest' => {
      'addDomains': [r.domain()],
      'schedule': r.scheduleJson(),
    },
    'LockRequest' => {
      'durationSeconds': r.pick<num>([600, ...fuzzOddNumbers]),
      'exitPolicy': {'randomTextLength': 20, 'countdownSeconds': 900},
    },
    'ExtendLockRequest' => {'extendBySeconds': r.pick(fuzzOddNumbers)},
    'UninstallRequest' => {'force': r.nextBool()},
    'EngineStatus' => {
      ...status.toJson(),
      if (r.chance(0.5))
        'bypassList': BypassListStatus(
          domainCount: r.range(0, 200000),
          updatedAt: r.chance(0.5) ? monday(10) : null,
          warning: r.chance(0.5) ? 'Liste absente.' : null,
        ).toJson(),
    },
    'BlockView' => BlockView(
      block: block,
      active: r.nextBool(),
      nextTransitionAt: r.chance(0.5) ? monday(12) : null,
    ).toJson(),
    'ExitStarted' =>
      r.chance(0.5)
          ? ExitChallengeStarted(image).toJson()
          : ExitCountdownStarted(monday(11)).toJson(),
    'EngineEvent' => r.pick<JsonMap Function()>([
      () => StateChanged(status).toJson(),
      () => ChallengeResetEvent(
        reason: r.pick(ChallengeResetReason.values),
        challenge: image,
      ).toJson(),
      () => ChallengePassedEvent(
        sessionId: 's1',
        result: r.pick(ChallengeResult.values),
        countdownEndsAt: r.chance(0.5) ? monday(11) : null,
      ).toJson(),
      () => ErrorEvent(ApiError('BAD_REQUEST', 'Message')).toJson(),
    ])(),
    'ChallengeCommand' => const ChallengeKey('s1', 'a').toJson(),
    'ApiError' => ApiError.fromViolations(const [
      RuleViolation('LOCK_FORBIDS_REMOVAL', 'Non.'),
    ]).toJson(),
    'VpnView' => VpnView(
      current: VpnChoice.of(
        r.pick([kNoVpnId, for (final v in kKnownVpns) v.id]),
      ),
      pending: r.chance(0.5)
          ? PendingVpnView(
              vpn: VpnChoice.of(r.pick([for (final v in kKnownVpns) v.id])),
              requestedAt: r.chance(0.5) ? monday(10) : null,
              readyAt: r.chance(0.5)
                  ? monday(10).add(kLockedVpnChangeDelay)
                  : null,
            )
          : null,
      choices: [
        VpnChoice.of(kNoVpnId),
        for (final v in kKnownVpns) VpnChoice.of(v.id),
      ],
    ).toJson(),
    'SetVpnRequest' => SetVpnRequest(
      r.pick([kNoVpnId, for (final v in kKnownVpns) v.id, r.text(8)]),
    ).toJson(),
    'BypassListStatus' => BypassListStatus(
      domainCount: r.range(0, 200000),
      updatedAt: r.chance(0.5) ? monday(10) : null,
      warning: r.chance(0.5) ? 'Liste absente.' : null,
    ).toJson(),
    'BlockExportBundle' => r.exportJson(),
    'BlockImportRequest' => {'bundle': r.exportJson(), 'dryRun': r.nextBool()},
    'BlockImportResult' => BlockImportResult([
      for (final action in BlockImportAction.values)
        BlockImportItem(
          name: 'A',
          action: action,
          blockId: 'a',
          blockName: 'A',
        ),
    ], dryRun: r.nextBool()).toJson(),
    'VpnChange' => VpnChange(
      vpnId: r.pick([kNoVpnId, for (final v in kKnownVpns) v.id]),
      requestedAt: r.chance(0.5) ? monday(10) : null,
    ).toJson(),
    _ => BlockTemplate(
      id: 'yt',
      name: 'YouTube',
      domains: const ['youtube.com'],
    ).toJson(),
  };
}

Future<JsonMap>? _status;

/// A real status, from an engine on fakes (built once).
Future<JsonMap> _statusSample() => _status ??= () async {
  final h = await EngineHarness.create();
  try {
    return h.engine.status().toJson();
  } finally {
    await h.dispose();
  }
}();

Future<void> _dto(Random r) async {
  final codec = r.pick(_codecs);
  final valid = _sample(r, codec.name, await _statusSample());
  final json = switch (r.nextInt(4)) {
    0 => valid,
    1 || 2 => r.mutateJson(valid),
    _ => r.jsonValue(),
  };
  codec.check(json);
}

// --- State and data files ---------------------------------------------------

/// Content of one file: missing, valid (with its state), or damaged.
typedef _FileContent = ({String? text, List<int>? bytes, EngineState? state});

_FileContent _randomFile(Random r) {
  final state = randomState(r);
  final text = state.encode();
  return switch (r.nextInt(9)) {
    0 || 1 => (text: null, bytes: null, state: null), // Missing.
    2 || 3 => (text: text, bytes: null, state: state),
    4 => (
      text: text.substring(0, r.nextInt(text.length)),
      bytes: null,
      state: null,
    ),
    5 => (text: '', bytes: null, state: null),
    6 => (text: null, bytes: r.bytes(r.range(1, 200)), state: null),
    7 => (
      text: () {
        // Flip some characters of a valid file.
        final chars = text.split('');
        for (var i = 0, n = r.range(1, 4); i < n; i++) {
          chars[r.nextInt(chars.length)] = r.text(1);
        }
        return chars.join();
      }(),
      bytes: null,
      state: null, // May still parse: decided below.
    ),
    _ => (
      text: r.jsonText(r.mutateJson(state.toJson())),
      bytes: null,
      state: null,
    ),
  };
}

Future<void> _stateFiles(Random r) async {
  final dir = await Directory.systemTemp.createTemp('verroudns_fuzz_state_');
  try {
    final paths = DataPaths(dir);
    final store = StateStore(paths);
    // Expected: the first file that EngineState.parse accepts.
    EngineState? expected;
    File? expectedSource;
    var anyFile = false;
    // Every readable file, for the lock merge of a fallback (§5.2).
    final readable = <EngineState>[];
    for (final file in store.candidates) {
      final content = _randomFile(r);
      if (content.text == null && content.bytes == null) continue;
      anyFile = true;
      file.parent.createSync(recursive: true);
      if (content.bytes != null) {
        file.writeAsBytesSync(content.bytes!);
      } else {
        file.writeAsStringSync(content.text!);
      }
      try {
        final state = EngineState.parse(file.readAsStringSync());
        readable.add(state);
        if (expected == null) {
          expected = state;
          expectedSource = file;
        }
      } on Object {
        // Not readable: the next candidate is tried.
      }
    }

    LoadedState? loaded;
    try {
      loaded = store.loadWithSource();
    } on StateUnreadableException catch (e) {
      if (expected != null || !anyFile) {
        fuzzFail('state unreadable although a file is valid: ${e.message}');
      }
      // The degraded mode records the entry and never throws.
      final note = recordDegradedEntry(paths, e, monday(10));
      if (!paths.degradedLog.existsSync()) fuzzFail('no degraded log ($note)');
      for (final file in e.existingFiles) {
        final name = file.uri.pathSegments.last;
        final copies = paths.corrupt.listSync(recursive: true);
        if (!copies.any((c) => c.path.endsWith(name))) {
          fuzzFail('$name not copied aside');
        }
      }
    }
    if (loaded != null) {
      if (!anyFile) {
        if (loaded.source != null || loaded.state.blocks.isNotEmpty) {
          fuzzFail('first start must give the initial state');
        }
      } else if (loaded.source?.path != expectedSource?.path) {
        fuzzFail(
          'loaded ${loaded.source?.path}, expected ${expectedSource?.path}',
        );
      } else if (expectedSource?.path == paths.state.path) {
        if (loaded.state.encode() != expected?.encode()) {
          fuzzFail('state.json readable but not loaded as is');
        }
      } else {
        _checkLockMerge(expected!, readable, loaded);
      }
      // Saving rotates the backups: the old main file becomes .bak1.
      final before = paths.state.existsSync()
          ? paths.state.readAsBytesSync()
          : null;
      final next = randomState(r);
      await store.save(next);
      if (store.load().encode() != next.encode()) fuzzFail('save lost');
      if (before != null &&
          !_sameBytes(paths.stateBackups.first.readAsBytesSync(), before)) {
        fuzzFail('previous state not kept as the first backup');
      }
    }

    // The other files of the data folder never stop the engine.
    for (final file in [paths.degradedSince, paths.config]) {
      file.parent.createSync(recursive: true);
      final content = _randomFile(r);
      if (content.bytes != null) {
        file.writeAsBytesSync(content.bytes!);
      } else {
        file.writeAsStringSync(
          r.chance(0.5) ? content.text ?? '' : r.jsonText(r.jsonValue()),
        );
      }
    }
    DegradedSinceStore(paths.degradedSince).read();
    try {
      EngineConfig.load(paths.config);
    } on FormatException {
      // A clean "config.json invalide" exit (run.dart).
    }
  } finally {
    await dir.delete(recursive: true);
  }
}

/// Oracle of a fallback to a backup (decision 015, §5.2): [chosen] is the
/// first readable file, [readable] every readable file in order.
void _checkLockMerge(
  EngineState chosen,
  List<EngineState> readable,
  LoadedState loaded,
) {
  final state = loaded.state;
  if (state.lastKnownTrustedTime != chosen.lastKnownTrustedTime ||
      state.nextDnsProfileId != chosen.nextDnsProfileId) {
    fuzzFail('fallback changed the trusted time or the profile');
  }
  final restored = loaded.restoredLocks.toSet();
  final chosenIds = {for (final b in chosen.blocks) b.id};
  final loadedIds = {for (final b in state.blocks) b.id};
  if (!loadedIds.containsAll(chosenIds) ||
      !loadedIds.difference(chosenIds).every(restored.contains)) {
    fuzzFail('fallback lost a block or added an unlocked one');
  }
  for (final block in chosen.blocks) {
    if (!restored.contains(block.id) && state.blockById(block.id) != block) {
      fuzzFail('block ${block.id} changed without a restored lock');
    }
  }
  for (final id in restored) {
    if (state.blockById(id)?.lock == null) fuzzFail('$id restored unlocked');
  }
  DateTime? floor;
  for (final s in readable) {
    final known = s.lastKnownTrustedTime;
    if (known != null && (floor == null || known.isAfter(floor))) {
      floor = known;
    }
  }
  DateTime? end(Lock lock) => switch (lock.exitState) {
    CountdownRunning(:final endsAt)
        when lock.until == null || endsAt.isBefore(lock.until!) =>
      endsAt,
    _ => lock.until,
  };
  for (final s in readable) {
    for (final block in s.blocks) {
      final lock = block.lock;
      if (lock == null || settleLock(lock, floor) == null) continue;
      final kept = state.blockById(block.id)?.lock;
      final keptEnd = kept == null ? null : end(kept);
      final lockEnd = end(lock);
      if (kept == null ||
          (keptEnd != null && (lockEnd == null || keptEnd.isBefore(lockEnd)))) {
        fuzzFail('the fallback shortened the lock of ${block.id}');
      }
    }
  }
  // Independent oracle for the merged VPN (decision 024): when no lock is
  // restored, chosen keeps its VPN and waiting change; otherwise the VPN is
  // that of the older file(s) whose locks were restored (none if they
  // disagree), with no waiting change.
  if (restored.isEmpty) {
    if (state.vpnId != chosen.vpnId || state.vpnChange != chosen.vpnChange) {
      fuzzFail('fallback without restored lock changed the VPN');
    }
  } else {
    if (state.vpnChange != null) {
      fuzzFail('fallback with restored lock kept a waiting VPN change');
    }
    final bestEnd = <String, DateTime?>{
      for (final b in chosen.blocks)
        if (b.lock case final lock?) b.id: end(lock),
    };
    final knownIds = {for (final b in chosen.blocks) b.id};
    final sourceVpns = <String>{};
    for (final s in readable.skip(1)) {
      for (final block in s.blocks) {
        final lock = block.lock;
        if (lock == null || settleLock(lock, floor) == null) continue;
        final candidate = end(lock);
        final hasLock = bestEnd.containsKey(block.id);
        final current = bestEnd[block.id];
        final strengthens =
            !knownIds.contains(block.id) ||
            !hasLock ||
            (current != null &&
                (candidate == null || candidate.isAfter(current)));
        if (!strengthens) continue;
        knownIds.add(block.id);
        bestEnd[block.id] = candidate;
        sourceVpns.add(s.vpnId);
      }
    }
    final expectedVpn = sourceVpns.length == 1 ? sourceVpns.single : kNoVpnId;
    if (state.vpnId != expectedVpn) {
      fuzzFail(
        'fallback VPN is "${state.vpnId}", expected "$expectedVpn" '
        '(sources: $sourceVpns)',
      );
    }
  }
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
