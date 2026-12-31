import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:meta/meta.dart';
import 'package:verroudns_app/src/api/api_client.dart';
import 'package:verroudns_app/src/api/credentials.dart';
import 'package:verroudns_app/src/api/events_connection.dart';
import 'package:verroudns_app/src/desktop/block_files.dart';
import 'package:verroudns_app/src/desktop/login_item.dart';
import 'package:verroudns_app/src/desktop/window_control.dart';
import 'package:verroudns_app/src/launch_options.dart';
import 'package:verroudns_core/verroudns_core.dart';

// State of the app. Everything comes from the engine through the API layer
// (`src/api/`); nothing here decides what is allowed.

final launchOptionsProvider = Provider<LaunchOptions>(
  (ref) => const LaunchOptions(),
);

final credentialsProvider = Provider<CredentialsSource>((ref) {
  final options = ref.watch(launchOptionsProvider);
  return CredentialsSource.forPlatform(
    port: options.port,
    dataDir: options.dataDir,
  );
});

final apiProvider = Provider<VerrouApi>((ref) {
  final api = HttpVerrouApi(ref.watch(credentialsProvider));
  ref.onDispose(api.close);
  return api;
});

final eventsProvider = Provider<EngineEventsConnection>((ref) {
  final events = WebSocketEventsConnection(ref.watch(credentialsProvider));
  ref.onDispose(() => unawaited(events.close()));
  return events;
});

/// Monotonic time since the app started, to age the engine's time between
/// two status updates (never the system clock: it may be changed).
final monotonicClockProvider = Provider<Duration Function()>((ref) {
  final stopwatch = Stopwatch()..start();
  return () => stopwatch.elapsed;
});

/// How often the status is fetched when no event comes.
final statusPollIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 10),
);

final windowControlProvider = Provider<WindowControl>(
  (ref) => const ChannelWindowControl(),
);

final blockFilesProvider = Provider<BlockFiles>(
  (ref) => const NativeBlockFiles(),
);

/// Launch at login, `null` where unsupported.
final loginItemProvider = Provider<LoginItem?>(
  (ref) => LoginItem.forPlatform(),
);

/// Last known status of the engine, and whether the last attempt failed.
@immutable
final class StatusSnapshot {
  const StatusSnapshot({
    this.status,
    this.error,
    this.receivedAt = Duration.zero,
  });

  /// Last status received, kept when the engine stops answering.
  final EngineStatus? status;

  /// Why the last refresh failed, `null` when it succeeded.
  final ApiError? error;

  /// Monotonic time of [status] (see [monotonicClockProvider]).
  final Duration receivedAt;

  bool get isLoading => status == null && error == null;
  bool get isReachable => status != null && error == null;

  /// The engine's current time, aged since [receivedAt]: for displays only
  /// (remaining time). The engine decides with its own trusted clock.
  DateTime? engineNow(Duration monotonicNow) =>
      status?.now.add(monotonicNow - receivedAt);
}

/// Keeps [StatusSnapshot] fresh: the WebSocket's `state.changed` events
/// (the engine sends one as soon as the link opens, so a reconnection needs
/// no fetch), and a poll in between.
final class StatusController extends Notifier<StatusSnapshot> {
  @override
  StatusSnapshot build() {
    final events = ref.watch(eventsProvider);
    final eventSubscription = events.events.listen((event) {
      if (event is StateChanged) {
        accept(event.status);
        ref
          ..invalidate(blocksProvider)
          ..invalidate(vpnProvider);
      }
    });
    final timer = Timer.periodic(
      ref.watch(statusPollIntervalProvider),
      (_) => unawaited(refresh()),
    );
    ref.onDispose(() {
      timer.cancel();
      unawaited(eventSubscription.cancel());
    });
    events.start();
    unawaited(Future.microtask(refresh));
    return const StatusSnapshot();
  }

  /// Fetches the status now. Never throws: failures go into the snapshot.
  Future<void> refresh() async {
    try {
      final status = await ref.read(apiProvider).status();
      if (!ref.mounted) return;
      accept(status);
    } on ApiException catch (e) {
      if (!ref.mounted) return;
      // The blocks are not fetched again: it would fail too. The last list
      // stays shown, and accept() fetches it when the engine is back.
      state = StatusSnapshot(
        status: state.status,
        error: e.error,
        receivedAt: state.receivedAt,
      );
    }
  }

  /// Takes a fresh status: fetched, or from an event.
  void accept(EngineStatus status) {
    final wasReachable = state.isReachable;
    state = StatusSnapshot(
      status: status,
      receivedAt: ref.read(monotonicClockProvider)(),
    );
    // Fetched again too when only that one failed: nothing else would.
    void fetchAgain(FutureProvider<Object> provider) {
      final value = ref.read(provider);
      if (!wasReachable || (value.hasError && !value.isLoading)) {
        ref.invalidate(provider);
      }
    }

    fetchAgain(blocksProvider);
    fetchAgain(vpnProvider);
  }
}

final statusProvider = NotifierProvider<StatusController, StatusSnapshot>(
  StatusController.new,
);

/// `true` while the engine is degraded or serves an unsupported API version:
/// the app stays read-only. Its own provider, so that the screens are not
/// rebuilt at every status poll.
final engineReadOnlyProvider = Provider<bool>(
  (ref) => ref.watch(
    statusProvider.select((s) {
      final status = s.status;
      if (status == null) return false;
      return status.mode == EngineMode.degraded ||
          !kSupportedApiVersions.contains(status.apiVersion);
    }),
  ),
);

/// Blocks, sorted by name. Fetched again on every `state.changed`.
final blocksProvider = FutureProvider<List<BlockView>>((ref) async {
  final blocks = await ref.watch(apiProvider).blocks();
  return blocks.toList()..sort(
    (a, b) => a.block.name.toLowerCase().compareTo(b.block.name.toLowerCase()),
  );
});

/// « Mon VPN ». Fetched again on every `state.changed`.
final vpnProvider = FutureProvider<VpnView>(
  (ref) => ref.watch(apiProvider).vpn(),
);

final templatesProvider = FutureProvider<List<BlockTemplate>>(
  (ref) => ref.watch(apiProvider).templates(),
);
