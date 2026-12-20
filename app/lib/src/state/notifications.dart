import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:meta/meta.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_core/verroudns_core.dart';

// Notifications in the app (proposal §3.5, decision 020 §5): before the end
// of a lock, the start of a freeze, a scheduled start, the end of an exit
// countdown. The engine computes the upcoming changes (`BlockView.upcoming`,
// trusted time); the app only chooses when to show them.

/// How long before a change the app warns, to choose from.
const List<Duration> kNotificationLeads = [
  Duration(minutes: 5),
  Duration(minutes: 15),
  Duration(minutes: 30),
  Duration(hours: 1),
];

/// The kinds of change the app can warn about, in the settings' order.
const List<TransitionKind> kNotifiableKinds = [
  TransitionKind.lockEngages,
  TransitionKind.lockEnds,
  TransitionKind.lockSuspends,
  TransitionKind.lockStarts,
  TransitionKind.blockStarts,
  TransitionKind.countdownEnds,
];

/// What the user chose in the settings. Kept by the app only, in the user's
/// folder: nothing here changes what the engine allows.
@immutable
final class NotificationSettings {
  const NotificationSettings({
    this.enabled = true,
    this.lead = const Duration(minutes: 15),
    this.kinds = const {...kNotifiableKinds},
  });

  /// Unknown fields and values are ignored: the defaults stay.
  factory NotificationSettings.fromJson(Object? json) {
    if (json is! Map) return const NotificationSettings();
    final enabled = json['enabled'];
    final leadMinutes = json['leadMinutes'];
    final kinds = json['kinds'];
    return NotificationSettings(
      enabled: enabled is! bool || enabled,
      lead: leadMinutes is int && leadMinutes > 0 && leadMinutes <= 24 * 60
          ? Duration(minutes: leadMinutes)
          : const Duration(minutes: 15),
      kinds: kinds is List
          ? {
              for (final k in kinds)
                if (k is String) TransitionKind.fromJson(k),
            }.where(kNotifiableKinds.contains).toSet()
          : const {...kNotifiableKinds},
    );
  }

  final bool enabled;
  final Duration lead;
  final Set<TransitionKind> kinds;

  NotificationSettings copyWith({
    bool? enabled,
    Duration? lead,
    Set<TransitionKind>? kinds,
  }) => NotificationSettings(
    enabled: enabled ?? this.enabled,
    lead: lead ?? this.lead,
    kinds: kinds ?? this.kinds,
  );

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'leadMinutes': lead.inMinutes,
    'kinds': [
      for (final k in kNotifiableKinds)
        if (kinds.contains(k)) k.jsonName,
    ],
  };

  @override
  bool operator ==(Object other) =>
      other is NotificationSettings &&
      other.enabled == enabled &&
      other.lead == lead &&
      other.kinds.length == kinds.length &&
      other.kinds.containsAll(kinds);

  @override
  int get hashCode =>
      Object.hash(enabled, lead, Object.hashAllUnordered(kinds));
}

/// Where the settings are kept.
abstract interface class NotificationSettingsStore {
  NotificationSettings load();
  void save(NotificationSettings settings);
}

/// In memory (tests, unsupported systems).
final class MemoryNotificationSettingsStore
    implements NotificationSettingsStore {
  MemoryNotificationSettingsStore([
    this.settings = const NotificationSettings(),
  ]);

  NotificationSettings settings;

  @override
  NotificationSettings load() => settings;

  @override
  void save(NotificationSettings settings) => this.settings = settings;
}

/// A JSON file in the user's folder: `~/Library/Application Support/
/// VerrouDNS/app-settings.json` on macOS, `%APPDATA%\VerrouDNS\…` on
/// Windows. A missing or unreadable file gives the defaults.
final class FileNotificationSettingsStore implements NotificationSettingsStore {
  FileNotificationSettingsStore(this.path);

  /// `null` when the user's folder is unknown.
  static FileNotificationSettingsStore? forPlatform({
    String? operatingSystem,
    Map<String, String>? environment,
  }) {
    final os = operatingSystem ?? Platform.operatingSystem;
    final env = environment ?? Platform.environment;
    const folder = kVerrouDev ? 'VerrouDNS-dev' : 'VerrouDNS';
    final String? base;
    if (os == 'windows') {
      final appData = env['APPDATA'];
      base = appData == null ? null : '$appData\\$folder';
    } else if (os == 'macos') {
      final home = env['HOME'];
      base = home == null ? null : '$home/Library/Application Support/$folder';
    } else {
      final home = env['HOME'];
      base = home == null ? null : '$home/.config/${folder.toLowerCase()}';
    }
    if (base == null) return null;
    final separator = os == 'windows' ? r'\' : '/';
    return FileNotificationSettingsStore('$base${separator}app-settings.json');
  }

  final String path;

  @override
  NotificationSettings load() {
    try {
      final file = File(path);
      if (!file.existsSync()) return const NotificationSettings();
      final json = jsonDecode(file.readAsStringSync());
      return NotificationSettings.fromJson(
        json is Map ? json['notifications'] : null,
      );
    } on Object {
      return const NotificationSettings();
    }
  }

  @override
  void save(NotificationSettings settings) {
    try {
      final file = File(path);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(
        const JsonEncoder.withIndent('  ')
            .convert({'notifications': settings.toJson()}),
      );
    } on Object {
      // Not kept: the setting still applies until the app quits.
    }
  }
}

final notificationSettingsStoreProvider = Provider<NotificationSettingsStore>(
  (ref) =>
      FileNotificationSettingsStore.forPlatform() ??
      MemoryNotificationSettingsStore(),
);

final class NotificationSettingsController
    extends Notifier<NotificationSettings> {
  @override
  NotificationSettings build() =>
      ref.watch(notificationSettingsStoreProvider).load();

  void change(NotificationSettings settings) {
    state = settings;
    ref.read(notificationSettingsStoreProvider).save(settings);
  }
}

final notificationSettingsProvider =
    NotifierProvider<NotificationSettingsController, NotificationSettings>(
      NotificationSettingsController.new,
    );

/// One warning: [kind] happens to the block [blockName] at [at].
@immutable
final class AppNotification {
  const AppNotification({
    required this.blockId,
    required this.blockName,
    required this.kind,
    required this.at,
  });

  final String blockId;
  final String blockName;
  final TransitionKind kind;
  final DateTime at;

  /// The same change gives the same key: shown once.
  String get key => '$blockId|${kind.jsonName}|${at.toUtc().toIso8601String()}';

  @override
  bool operator ==(Object other) =>
      other is AppNotification && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'AppNotification($key)';
}

/// The changes of [blocks] to warn about at [now] (engine time): those of
/// the chosen kinds, at most [NotificationSettings.lead] ahead. Soonest
/// first.
List<AppNotification> dueNotifications(
  Iterable<BlockView> blocks, {
  required DateTime now,
  required NotificationSettings settings,
}) {
  if (!settings.enabled) return const [];
  final due = <AppNotification>[
    for (final view in blocks)
      for (final t in view.upcoming)
        if (settings.kinds.contains(t.kind) &&
            t.at.isAfter(now) &&
            !t.at.isAfter(now.add(settings.lead)))
          AppNotification(
            blockId: view.block.id,
            blockName: view.block.name,
            kind: t.kind,
            at: t.at,
          ),
  ]..sort((a, b) => a.at.compareTo(b.at));
  return due;
}

/// The warning, in French: `« YouTube » : le verrou entre en vigueur à
/// 18:00 (dans 15 min). Plus que ce temps pour modifier le bloc.`
String notificationMessage(AppNotification n, DateTime? now) {
  final when = '${formatTime(n.at)}${_inText(n.at, now)}';
  final what = switch (n.kind) {
    TransitionKind.lockEngages =>
      'le verrou entre en vigueur à $when. Plus que ce temps pour modifier '
          'le bloc.',
    TransitionKind.lockEnds => 'le verrou se termine à $when.',
    TransitionKind.lockSuspends =>
      'le verrou est suspendu à $when : le bloc redeviendra modifiable.',
    TransitionKind.lockStarts => 'le verrou programmé démarre à $when.',
    TransitionKind.blockStarts => 'le bloc s’active à $when.',
    TransitionKind.countdownEnds =>
      'le compte à rebours de sortie se termine à $when : le verrou sera '
          'levé.',
    TransitionKind.unknown => 'changement à $when.',
  };
  return '« ${n.blockName} » : $what';
}

/// The warning, short, for the tray icon: `« YouTube » : le verrou entre en
/// vigueur à 18:00`.
String trayNotice(AppNotification n) {
  final at = formatTime(n.at);
  final what = switch (n.kind) {
    TransitionKind.lockEngages => 'le verrou entre en vigueur à $at',
    TransitionKind.lockEnds => 'fin du verrou à $at',
    TransitionKind.lockSuspends => 'verrou suspendu à $at',
    TransitionKind.lockStarts => 'verrou programmé à $at',
    TransitionKind.blockStarts => 'le bloc s’active à $at',
    TransitionKind.countdownEnds => 'sortie de secours à $at',
    TransitionKind.unknown => 'changement à $at',
  };
  return '« ${n.blockName} » : $what';
}

String _inText(DateTime at, DateTime? now) =>
    now == null ? '' : ' (dans ${formatDuration(at.difference(now))})';

/// The warnings shown now. A warning appears once its change is within the
/// lead, stays until dismissed or until the change has happened, and is
/// never shown twice.
final class NotificationsController extends Notifier<List<AppNotification>> {
  final _dismissed = <String>{};

  @override
  List<AppNotification> build() {
    ref
      ..listen(blocksProvider, (_, _) => _refresh())
      ..listen(notificationSettingsProvider, (_, _) => _refresh());
    final timer = Timer.periodic(
      ref.watch(notificationCheckIntervalProvider),
      (_) => _refresh(),
    );
    ref.onDispose(timer.cancel);
    return _compute();
  }

  void _refresh() {
    if (!ref.mounted) return;
    final next = _compute();
    if (!_sameKeys(next, state)) state = next;
  }

  List<AppNotification> _compute() {
    final blocks = ref.read(blocksProvider).value;
    final now = ref
        .read(statusProvider)
        .engineNow(ref.read(monotonicClockProvider)());
    if (blocks == null || now == null) return const [];
    final due = dueNotifications(
      blocks,
      now: now,
      settings: ref.read(notificationSettingsProvider),
    );
    return [
      for (final n in due)
        if (!_dismissed.contains(n.key)) n,
    ];
  }

  void dismiss(AppNotification notification) {
    _dismissed.add(notification.key);
    state = [
      for (final n in state)
        if (n.key != notification.key) n,
    ];
  }

  static bool _sameKeys(List<AppNotification> a, List<AppNotification> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].key != b[i].key) return false;
    }
    return true;
  }
}

/// How often the warnings are checked between two engine events.
final notificationCheckIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 20),
);

final notificationsProvider =
    NotifierProvider<NotificationsController, List<AppNotification>>(
      NotificationsController.new,
    );
