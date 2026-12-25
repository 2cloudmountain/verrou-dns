import 'dart:async';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

/// Engine additions for macOS (decision 011 §3–§4).
void main() {
  group('enforceSystem', () {
    test(
      'requests during a run ask for one more run, never two at once',
      () async {
        final system = _SlowSystem();
        final h = await EngineHarness.create(system: system);
        addTearDown(h.dispose);

        final first = h.engine.enforceSystem();
        final second = h.engine.enforceSystem();
        final third = h.engine.enforceSystem();
        system.release();
        await Future.wait([first, second, third]);

        expect(system.maxConcurrent, 1);
        expect(system.runs, 2);
      },
    );

    test('an uninstallation waits for the run in progress, which would put '
        'back what it removes', () async {
      final system = _SlowSystem();
      var enforcingDuringRemoval = false;
      final h = await EngineHarness.create(
        system: system,
        uninstaller: (_) async => enforcingDuringRemoval = system.isEnforcing,
      );
      final run = h.engine.enforceSystem();
      await h.engine.uninstall(const UninstallRequest());
      // Past the delay left for the answer of the API.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      system.release();
      await run;
      await h.engine.done;

      expect(enforcingDuringRemoval, isFalse);
      expect(system.runs, 1);
    });

    test('a network change also drops the DNS connections', () async {
      final system = _SlowSystem()..release();
      final h = await EngineHarness.create(system: system);
      addTearDown(h.dispose);

      await h.engine.networkChanged();

      expect(h.dns.connectionResets, 1);
      expect(h.dns.cacheClears, 1, reason: 'its clock stopped in the sleep');
      expect(system.runs, 1);
    });

    test('the adapter warning shows in the status', () async {
      final system = _SlowSystem()
        ..warning = 'Le résolveur par défaut du système vise 1.1.1.1'
        ..release();
      final h = await EngineHarness.create(system: system);
      addTearDown(h.dispose);

      await h.engine.enforceSystem();
      expect(h.engine.status().systemError, contains('1.1.1.1'));
    });
  });
}

/// Counts runs; the first `enforce` waits for [release].
final class _SlowSystem implements SystemAdapter {
  final _gate = Completer<void>();
  int runs = 0;
  int _active = 0;
  int maxConcurrent = 0;
  bool get isEnforcing => _active > 0;

  void release() {
    if (!_gate.isCompleted) _gate.complete();
  }

  @override
  String get label => 'test';

  @override
  Set<String> protectedDomains = const {};

  @override
  String? warning;

  @override
  Future<List<String>> enforce() async {
    runs++;
    _active++;
    if (_active > maxConcurrent) maxConcurrent = _active;
    await _gate.future;
    _active--;
    return const [];
  }

  @override
  Future<void> restore() async {}
}
