import 'dart:convert';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  const day = kLockedVpnChangeDelay;
  final initial = EngineState.initial();

  EngineState ask(
    String vpn, {
    EngineState? from,
    bool locked = true,
    DateTime? at,
  }) => requestVpn(from ?? initial, vpn, anyLocked: locked, trustedNow: at);

  EngineState settle(EngineState s, {bool locked = true, DateTime? at}) =>
      settleVpnChange(s, anyLocked: locked, trustedNow: at);

  test('the delay is 24 h in a final build', () {
    expect(day, const Duration(seconds: kVerrouDev ? 30 : 24 * 3600));
  });

  test('Surfshark is allowed by default', () {
    expect(initial.vpnId, 'surfshark');
    expect(initial.vpnChange, isNull);
  });

  test('without a lock the change is immediate, even without trusted time', () {
    final s = ask('nordvpn', locked: false);
    expect(s.vpnId, 'nordvpn');
    expect(s.vpnChange, isNull);
  });

  test('with a lock the current VPN stays allowed during the delay', () {
    final s = ask('nordvpn', at: monday(10));
    expect(s.vpnId, 'surfshark');
    expect(s.vpnChange, VpnChange(vpnId: 'nordvpn', requestedAt: monday(10)));
    expect(vpnChangeReadyAt(s), monday(10).add(day));

    final before = monday(10).add(day - const Duration(seconds: 1));
    expect(settle(s, at: before), same(s));
    final after = settle(s, at: monday(10).add(day));
    expect(after.vpnId, 'nordvpn');
    expect(after.vpnChange, isNull);
  });

  test('without trusted time the delay does not elapse; it starts at the '
      'first trusted time', () {
    final s = ask('nordvpn');
    expect(s.vpnChange!.requestedAt, isNull);
    expect(vpnChangeReadyAt(s), isNull);
    expect(settle(s), same(s));

    final started = settle(s, at: monday(12));
    expect(started.vpnId, 'surfshark');
    expect(started.vpnChange!.requestedAt, monday(12));
    expect(settle(started), same(started), reason: 'time lost again');
    expect(settle(started, at: monday(12).add(day)).vpnId, 'nordvpn');
  });

  test('the end of the last lock applies the change', () {
    final s = ask('nordvpn', at: monday(10));
    expect(settle(s, locked: false, at: monday(11)).vpnId, 'nordvpn');
  });

  test('a new request replaces the previous one and starts from zero', () {
    final first = ask('nordvpn', at: monday(10));
    final second = ask('mullvad', from: first, at: monday(20));
    expect(
      second.vpnChange,
      VpnChange(vpnId: 'mullvad', requestedAt: monday(20)),
    );
    expect(settle(second, at: monday(10).add(day)), same(second));
  });

  test('« Aucun » is immediate under a lock; coming back waits', () {
    final waiting = ask('nordvpn', at: monday(10));
    final none = ask(kNoVpnId, from: waiting, at: monday(11));
    expect(none.vpnId, kNoVpnId);
    expect(none.vpnChange, isNull);

    final back = ask('surfshark', from: none, at: monday(12));
    expect(back.vpnId, kNoVpnId);
    expect(back.vpnChange!.vpnId, 'surfshark');
  });

  test('choosing the current VPN again drops the waiting change', () {
    final waiting = ask('nordvpn', at: monday(10));
    final s = ask('surfshark', from: waiting, at: monday(11));
    expect(s.vpnId, 'surfshark');
    expect(s.vpnChange, isNull);
  });

  test('cancelling is immediate, and refused without a waiting change', () {
    final waiting = ask('nordvpn', at: monday(10));
    expect(cancelVpnChange(waiting).vpnChange, isNull);
    expect(cancelVpnChange(waiting).vpnId, 'surfshark');
    expect(
      () => cancelVpnChange(initial),
      throwsA(
        isA<RuleViolationException>().having((e) => e.codes, 'codes', [
          ErrorCodes.vpnNothingPending,
        ]),
      ),
    );
  });

  test('a VPN outside the list is refused, lock or not', () {
    for (final locked in [true, false]) {
      expect(
        () => ask('proxy.example.com', locked: locked, at: monday(10)),
        throwsA(
          isA<RuleViolationException>().having((e) => e.codes, 'codes', [
            ErrorCodes.invalidVpn,
          ]),
        ),
      );
    }
  });

  group('in the state file', () {
    test('round-trips', () {
      for (final at in [null, monday(10)]) {
        final s = ask('nordvpn', at: at);
        final back = EngineState.parse(s.encode());
        expect(back.vpnId, 'surfshark');
        expect(back.vpnChange, s.vpnChange);
      }
    });

    test('a file without the setting allows Surfshark, schema unchanged', () {
      final json = jsonDecode(initial.encode()) as Map<String, Object?>
        ..remove('vpn')
        ..remove('vpnChange');
      final s = EngineState.fromJson(json);
      expect(json['schemaVersion'], 2);
      expect(s.vpnId, 'surfshark');
      expect(s.vpnChange, isNull);
    });

    test('an unknown VPN is kept but allows none', () {
      final json = jsonDecode(initial.encode()) as Map<String, Object?>
        ..['vpn'] = 'future-vpn';
      final s = EngineState.fromJson(json);
      expect(s.vpnId, 'future-vpn');
      expect(vpnById(s.vpnId), isNull);
    });
  });

  test('API objects round-trip', () {
    final view = VpnView(
      current: VpnChoice.of('surfshark'),
      pending: PendingVpnView(
        vpn: VpnChoice.of(kNoVpnId),
        requestedAt: monday(10),
        readyAt: null,
      ),
      choices: [VpnChoice.of(kNoVpnId), VpnChoice.of('mullvad')],
    );
    JsonMap wire(JsonMap json) => jsonDecode(jsonEncode(json)) as JsonMap;

    expect(VpnView.fromJson(wire(view.toJson())).toJson(), view.toJson());
    expect(view.pending!.vpn.name, 'Aucun');
    expect(
      SetVpnRequest.fromJson(wire(const SetVpnRequest('mullvad').toJson()))
          .vpnId,
      'mullvad',
    );
    final list = BypassListStatus(
      domainCount: 3,
      updatedAt: monday(10),
      warning: 'x',
    );
    expect(
      BypassListStatus.fromJson(wire(list.toJson())).toJson(),
      list.toJson(),
    );
  });
}
