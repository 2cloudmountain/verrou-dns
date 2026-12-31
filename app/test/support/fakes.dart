import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/api/api_client.dart';
import 'package:verroudns_app/src/api/events_connection.dart';
import 'package:verroudns_app/src/app.dart';
import 'package:verroudns_app/src/desktop/block_files.dart';
import 'package:verroudns_app/src/desktop/login_item.dart';
import 'package:verroudns_app/src/desktop/window_control.dart';
import 'package:verroudns_app/src/state/notifications.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Engine time of the fakes.
final DateTime engineNow = DateTime.utc(2026, 12, 11, 17);

/// A 1×1 transparent PNG.
final Uint8List tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);

EngineStatus engineStatus({
  EngineMode mode = EngineMode.normal,
  String buildMode = kBuildModeLabel,
  bool dnsReachable = true,
  BypassListStatus? bypassList,
  DateTime? trustedTime,
  bool hasTrustedTime = true,
  String? systemError,
  int blockCount = 0,
  int activeBlockCount = 0,
  int lockedBlockCount = 0,
}) => EngineStatus(
  version: kVerrouVersion,
  buildMode: buildMode,
  mode: mode,
  now: engineNow,
  trustedTime: hasTrustedTime ? trustedTime ?? engineNow : null,
  dnsServer: 'Cloudflare',
  bypassList: bypassList,
  dnsReachable: dnsReachable,
  dnsFailingSince: dnsReachable
      ? null
      : engineNow.subtract(const Duration(minutes: 6)),
  systemAdapter: 'DryRun',
  systemError: systemError,
  blockCount: blockCount,
  activeBlockCount: activeBlockCount,
  lockedBlockCount: lockedBlockCount,
);

Block testBlock({
  String id = 'youtube',
  String name = 'YouTube',
  List<String> domains = const ['youtube.com', 'ytimg.com'],
  Schedule schedule = const AlwaysSchedule(),
  bool enabled = true,
  Lock? lock,
}) => Block(
  id: id,
  name: name,
  domains: domains,
  schedule: schedule,
  enabled: enabled,
  lock: lock,
);

Lock lockUntil(
  DateTime until, {
  ExitPolicy? exitPolicy,
  ExitState exitState = const ExitIdle(),
}) => Lock(
  until: until,
  exitPolicy:
      exitPolicy ??
      ExitPolicy(randomTextLength: 20, countdown: const Duration(minutes: 15)),
  timeZone: FrozenTimeZone(
    validFrom: DateTime.utc(2026),
    validUntil: DateTime.utc(2036),
    initialOffset: const Duration(hours: 1),
    transitions: const [],
  ),
  exitState: exitState,
);

BlockView view(
  Block block, {
  bool active = true,
  bool? lockInForce,
  DateTime? lockPhaseChangeAt,
  List<UpcomingTransition> upcoming = const [],
}) => BlockView(
  block: block,
  active: active,
  nextTransitionAt: null,
  lockInForce: lockInForce,
  lockPhaseChangeAt: lockPhaseChangeAt,
  upcoming: upcoming,
);

/// A lock "during the time ranges" (mode A), frozen [freeze] before each.
Lock lockDuringSlots({
  Duration freeze = Duration.zero,
  ExitPolicy? exitPolicy,
}) => Lock(
  until: null,
  mode: LockMode.duringSlots,
  freezeBefore: freeze,
  exitPolicy:
      exitPolicy ??
      ExitPolicy(randomTextLength: 20, countdown: const Duration(minutes: 15)),
  timeZone: testTimeZone,
);

/// UTC+1, no change.
final FrozenTimeZone testTimeZone = FrozenTimeZone(
  validFrom: DateTime.utc(2026),
  validUntil: DateTime.utc(2036),
  initialOffset: const Duration(hours: 1),
  transitions: const [],
);

ChallengeImage challengeImage({
  String sessionId = 's1',
  int length = 5,
  int generation = 1,
}) => ChallengeImage(
  sessionId: sessionId,
  length: length,
  generation: generation,
  png: tinyPng,
);

/// Records the calls; answers with what the test set.
final class FakeApi implements VerrouApi {
  EngineStatus currentStatus = engineStatus();
  ApiException? statusError;
  ApiException? blocksError;
  List<BlockView> currentBlocks = [];
  List<BlockTemplate> currentTemplates = [
    BlockTemplate(
      id: 'reddit',
      name: 'Reddit',
      domains: const ['reddit.com', 'redd.it'],
      description: 'Reddit et ses images',
    ),
    BlockTemplate(
      id: 'news',
      name: 'Actualités',
      domains: const ['lemonde.fr'],
      kind: TemplateKind.category,
    ),
  ];
  ExitStarted exitAnswer = ExitChallengeStarted(challengeImage());
  ApiException? nextError;

  final calls = <String>[];
  CreateBlockRequest? created;
  UpdateBlockRequest? updated;
  LockRequest? locked;
  ExtendLockRequest? extended;

  /// « Mon VPN »: a change waits when [vpnWaits] is set.
  String vpnId = 'surfshark';
  String? pendingVpnId;
  bool vpnWaits = false;

  void _check(String call) {
    calls.add(call);
    final error = nextError;
    if (error != null) {
      nextError = null;
      throw error;
    }
  }

  @override
  Future<EngineStatus> status() async {
    calls.add('status');
    if (statusError case final error?) throw error;
    return currentStatus;
  }

  @override
  Future<List<BlockTemplate>> templates() async {
    calls.add('templates');
    return currentTemplates;
  }

  @override
  Future<List<BlockView>> blocks() async {
    calls.add('blocks');
    if (blocksError case final error?) throw error;
    return currentBlocks;
  }

  @override
  Future<BlockView> createBlock(CreateBlockRequest request) async {
    _check('createBlock');
    created = request;
    final result = view(
      testBlock(
        id: 'new',
        name: request.name!,
        domains: request.domains,
        schedule: request.schedule,
        enabled: request.enabled,
      ),
    );
    currentBlocks = [...currentBlocks, result];
    return result;
  }

  @override
  Future<BlockView> updateBlock(String id, UpdateBlockRequest request) async {
    _check('updateBlock $id');
    updated = request;
    final old = currentBlocks.firstWhere((v) => v.block.id == id).block;
    final result = view(
      old.copyWith(
        name: request.name,
        domains: {
          ...(request.domains ?? old.domains),
          ...request.addDomains,
        }.difference(request.removeDomains.toSet()),
        schedule: request.schedule,
        enabled: request.enabled,
      ),
    );
    currentBlocks = [
      for (final v in currentBlocks)
        if (v.block.id == id) result else v,
    ];
    return result;
  }

  @override
  Future<void> deleteBlock(String id) async => _check('deleteBlock $id');

  /// The requests of [importBlocks], in order.
  final imports = <BlockImportRequest>[];

  /// Answer of [importBlocks] instead of the real rule of core.
  BlockImportResult? importAnswer;

  /// Holds back the answer of [importBlocks] until completed.
  Completer<void>? importGate;

  @override
  Future<BlockExportBundle> exportBlocks() async {
    _check('exportBlocks');
    return BlockExportBundle.fromBlocks(currentBlocks.map((v) => v.block));
  }

  @override
  Future<BlockImportResult> importBlocks(BlockImportRequest request) async {
    imports.add(request);
    await importGate?.future;
    _check(request.dryRun ? 'importBlocks dryRun' : 'importBlocks');
    if (importAnswer case final answer?) return answer;
    final plan = planBlockImport(
      currentBlocks.map((v) => v.block),
      request.bundle,
      EvaluationTime(trustedNow: engineNow, bestEffortNow: engineNow),
    );
    if (!request.dryRun) {
      currentBlocks = [...currentBlocks, for (final b in plan.added) view(b)];
    }
    return BlockImportResult(plan.items, dryRun: request.dryRun);
  }

  @override
  Future<BlockView> lock(String id, LockRequest request) async {
    _check('lock $id');
    locked = request;
    final old = currentBlocks.firstWhere((v) => v.block.id == id).block;
    final start = request.startsAt ?? engineNow;
    final policy = request.exitPolicy.withPassword(
      request.password == null ? null : ExitPassword.redactedMarker(),
    );
    final lock = request.mode == LockMode.duringSlots
        ? lockDuringSlots(freeze: request.freezeBefore, exitPolicy: policy)
        : lockUntil(
            request.until ?? start.add(request.duration!),
            exitPolicy: policy,
          );
    final result = view(
      request.startsAt == null
          ? old.withLock(lock)
          : old.withPendingLock(PendingLock(startsAt: start, lock: lock)),
    );
    currentBlocks = [
      for (final v in currentBlocks)
        if (v.block.id == id) result else v,
    ];
    return result;
  }

  @override
  Future<BlockView> extendLock(String id, ExtendLockRequest request) async {
    _check('extendLock $id');
    extended = request;
    return currentBlocks.firstWhere((v) => v.block.id == id);
  }

  @override
  Future<void> removeLock(String id) async {
    _check('removeLock $id');
    currentBlocks = [
      for (final v in currentBlocks)
        if (v.block.id == id)
          view(
            v.block.lock == null
                ? v.block.withPendingLock(null)
                : v.block.withLock(null),
          )
        else
          v,
    ];
  }

  /// The password of the last [startExit], `null` when none was sent.
  String? exitPassword;

  @override
  Future<ExitStarted> startExit(String id, {String? password}) async {
    exitPassword = password;
    _check('startExit $id');
    return exitAnswer;
  }

  @override
  Future<void> cancelExit(String id) async => _check('cancelExit $id');

  VpnView get _vpnView => VpnView(
    current: VpnChoice.of(vpnId),
    pending: switch (pendingVpnId) {
      null => null,
      final id => PendingVpnView(
        vpn: VpnChoice.of(id),
        requestedAt: engineNow,
        readyAt: engineNow.add(const Duration(hours: 24)),
      ),
    },
    choices: [
      VpnChoice.of(kNoVpnId),
      for (final vpn in kKnownVpns) VpnChoice.of(vpn.id),
    ],
  );

  @override
  Future<VpnView> vpn() async => _vpnView;

  @override
  Future<VpnView> setVpn(SetVpnRequest request) async {
    _check('setVpn ${request.vpnId}');
    if (vpnWaits && request.vpnId != kNoVpnId) {
      pendingVpnId = request.vpnId;
    } else {
      vpnId = request.vpnId;
      pendingVpnId = null;
    }
    return _vpnView;
  }

  @override
  Future<VpnView> cancelVpnChange() async {
    _check('cancelVpnChange');
    pendingVpnId = null;
    return _vpnView;
  }

  @override
  void close() {}
}

/// The WebSocket, in memory: [emit] plays the engine, [sent] records what
/// the app sent.
final class FakeEvents implements EngineEventsConnection {
  final _events = StreamController<EngineEvent>.broadcast(sync: true);
  final _connection = StreamController<bool>.broadcast(sync: true);
  final sent = <ChallengeCommand>[];
  var _connected = true;

  void emit(EngineEvent event) => _events.add(event);

  /// The engine stops answering.
  void disconnect() {
    _connected = false;
    _connection.add(false);
  }

  List<String> get sentTypes => [for (final c in sent) c.type];

  /// The characters sent, in order.
  String get sentKeys => [
    for (final c in sent)
      if (c is ChallengeKey) c.character,
  ].join();

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Stream<bool> get connectionChanges => _connection.stream;

  @override
  bool get isConnected => _connected;

  @override
  bool send(ChallengeCommand command) {
    if (!_connected) return false;
    sent.add(command);
    return true;
  }

  @override
  void start() {}

  @override
  Future<void> close() async {}
}

final class FakeLoginItem implements LoginItem {
  bool enabled = false;

  @override
  String get location => r'HKCU\…\Run\VerrouDNS-app';

  @override
  Future<bool> isEnabled() async => enabled;

  @override
  Future<void> enable() async => enabled = true;

  @override
  Future<void> disable() async => enabled = false;
}

/// The open and save panels: [opened] is the file the user chooses (`null`:
/// cancelled), [savePath] where they save.
final class FakeBlockFiles implements BlockFiles {
  List<int>? opened;
  String? savePath = '/tmp/blocs.json';
  Exception? error;

  final saved = <({String suggestedName, String content})>[];

  @override
  Future<List<int>?> open() async {
    if (error case final error?) throw error;
    return opened;
  }

  @override
  Future<String?> save(String suggestedName, String content) async {
    if (error case final error?) throw error;
    if (savePath != null) {
      saved.add((suggestedName: suggestedName, content: content));
    }
    return savePath;
  }
}

final class FakeWindow implements WindowControl {
  final calls = <String>[];

  @override
  Future<void> show() async => calls.add('show');

  @override
  Future<void> hide() async => calls.add('hide');

  @override
  Future<void> quit() async => calls.add('quit');
}

/// The overrides of a widget test.
List<Override> fakeOverrides({
  required FakeApi api,
  required FakeEvents events,
  LoginItem? loginItem,
  WindowControl? window,
  BlockFiles? blockFiles,
  NotificationSettingsStore? notificationSettings,
  Duration Function()? monotonic,
}) => [
  apiProvider.overrideWithValue(api),
  eventsProvider.overrideWithValue(events),
  loginItemProvider.overrideWithValue(loginItem ?? FakeLoginItem()),
  windowControlProvider.overrideWithValue(window ?? FakeWindow()),
  blockFilesProvider.overrideWithValue(blockFiles ?? FakeBlockFiles()),
  monotonicClockProvider.overrideWithValue(monotonic ?? () => Duration.zero),
  statusPollIntervalProvider.overrideWithValue(const Duration(hours: 1)),
  // Never the user's settings file.
  notificationSettingsStoreProvider.overrideWithValue(
    notificationSettings ?? MemoryNotificationSettingsStore(),
  ),
  notificationCheckIntervalProvider.overrideWithValue(const Duration(hours: 1)),
];

/// A desktop-sized window.
void useDesktopSize(WidgetTester tester) {
  // Tall enough for every editor section, timeline included.
  tester.view.physicalSize = const Size(1400, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// The whole app with fakes; the first status is fetched.
Future<void> pumpApp(
  WidgetTester tester, {
  required FakeApi api,
  required FakeEvents events,
  LoginItem? loginItem,
  BlockFiles? blockFiles,
  NotificationSettingsStore? notificationSettings,
  Duration Function()? monotonic,
}) async {
  useDesktopSize(tester);
  await tester.pumpWidget(
    ProviderScope(
      retry: (_, _) => null,
      overrides: fakeOverrides(
        api: api,
        events: events,
        loginItem: loginItem,
        blockFiles: blockFiles,
        notificationSettings: notificationSettings,
        monotonic: monotonic,
      ),
      child: const VerrouApp(),
    ),
  );
  await tester.pump();
  await tester.pump();
}

/// [child] in a French MaterialApp with fakes.
Future<void> pumpPage(
  WidgetTester tester,
  Widget child, {
  required FakeApi api,
  required FakeEvents events,
}) async {
  useDesktopSize(tester);
  await tester.pumpWidget(
    ProviderScope(
      retry: (_, _) => null,
      overrides: fakeOverrides(api: api, events: events),
      child: MaterialApp(
        locale: const Locale('fr', 'FR'),
        supportedLocales: const [Locale('fr', 'FR')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: child,
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

/// Scrolls to [finder], then taps it.
Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
}

/// Selects a screen of the navigation rail.
Future<void> goTo(WidgetTester tester, String label) async {
  await tester.tap(
    find.descendant(
      of: find.byType(NavigationRail),
      matching: find.text(label),
    ),
  );
  await tester.pumpAndSettle();
}
