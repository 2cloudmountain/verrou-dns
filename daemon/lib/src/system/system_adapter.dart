import 'dart:io';

/// Every action on the machine goes through this interface (PLAN §2.1).
///
/// Implementations: Windows (M5), macOS (M6) and [DryRunSystemAdapter],
/// which only records and logs. Automated tests use the dry run or fakes.
abstract interface class SystemAdapter {
  /// Short name for the status, e.g. `DryRun`.
  String get label;

  /// Domains of the locked active blocks, set by the engine before each
  /// [enforce]. The adapter removes the local overrides aimed at them: hosts
  /// file entries, `/etc/resolver` files (macOS), NRPT rules (Windows)
  /// (decision 015, F10, F12). Nothing else is touched.
  Set<String> get protectedDomains;
  set protectedDomains(Set<String> domains);

  /// Makes sure the system DNS points to the local server, the firewall
  /// blocks outgoing DNS (53, 853) and the browser policies are in place.
  /// Idempotent; called at start and on every health tick. Returns what it
  /// had to (re)apply, empty when everything was already in place.
  Future<List<String>> enforce();

  /// Undoes everything [enforce] did (uninstall, development kill switch).
  Future<void> restore();

  /// Something the adapter sees but does not fix (shown in the status), or
  /// `null`. macOS: the default resolver bypasses the local DNS.
  String? get warning;
}

/// Records what a real adapter would do, without touching the system.
final class DryRunSystemAdapter implements SystemAdapter {
  DryRunSystemAdapter({this.log});

  /// Called with each would-be action (the engine prints them).
  final void Function(String message)? log;

  /// Every action, in order (tests).
  final List<String> actions = [];

  bool _enforced = false;

  @override
  Set<String> protectedDomains = const {};

  /// Domains whose overrides were last reported (logged once per change).
  Set<String> _reportedDomains = const {};

  @override
  String get label => 'DryRun';

  @override
  String? get warning => null;

  @override
  Future<List<String>> enforce() async {
    _reportProtectedDomains();
    if (_enforced) return const [];
    _enforced = true;
    final done = [
      'DNS : toutes les cartes réseau → 127.0.0.1 et ::1',
      'Pare-feu : blocage des ports 53 et 853 sortants hors boucle locale',
      'Navigateurs : DNS-over-HTTPS désactivé par stratégie',
    ];
    for (final action in done) {
      _record('[DryRun] appliquerait — $action');
    }
    return done;
  }

  @override
  Future<void> restore() async {
    _enforced = false;
    _record(
      '[DryRun] restaurerait — DNS d’origine, règles du pare-feu et '
      'stratégies navigateur supprimées',
    );
  }

  /// Logs the overrides a real adapter would look for, once per change of
  /// [protectedDomains].
  void _reportProtectedDomains() {
    final domains = protectedDomains;
    if (domains.length == _reportedDomains.length &&
        domains.containsAll(_reportedDomains)) {
      return;
    }
    _reportedDomains = {...domains};
    if (domains.isEmpty) return;
    _record(
      '[DryRun] retirerait — entrées hosts, fichiers /etc/resolver et '
      'règles NRPT visant ${(domains.toList()..sort()).join(', ')}',
    );
  }

  void _record(String message) {
    actions.add(message);
    log?.call(message);
  }
}

/// Development kill switch (PLAN §7): when its file exists, the engine
/// restores the system and stops, whatever the locks. Only wired in
/// development builds (`kVerrouDev`).
final class KillSwitch {
  KillSwitch(this.file);

  /// `C:\VerrouDNS-dev-killswitch` (Windows), `/tmp/verroudns-killswitch`
  /// (macOS and others).
  factory KillSwitch.forPlatform() => KillSwitch(
    File(
      Platform.isWindows
          ? r'C:\VerrouDNS-dev-killswitch'
          : '/tmp/verroudns-killswitch',
    ),
  );

  final File file;

  bool get isTriggered => file.existsSync();
}

/// Some system settings could not be applied or restored. [applied] lists
/// what was done anyway.
final class SystemAdapterException implements Exception {
  SystemAdapterException(this.errors, {this.applied = const []});

  final List<String> errors;
  final List<String> applied;

  @override
  String toString() => errors.join(' ; ');
}
