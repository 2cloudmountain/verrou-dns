import 'package:verroudns_core/src/build_mode.dart';
import 'package:verroudns_core/src/errors.dart';
import 'package:verroudns_core/src/model/engine_state.dart';
import 'package:verroudns_core/src/model/vpn.dart';

// Rules of the « Mon VPN » setting (decision 024, D15): one VPN allowed at a
// time. Without a lock in force a change is immediate; with one it waits,
// because the browser extension of a VPN can get around VerrouDNS. Enforced
// by the daemon; the CLI and the app only relay.

/// How long a change of VPN waits while a lock is in force, measured on the
/// trusted time. Development builds keep a short delay (PLAN §7).
const Duration kLockedVpnChangeDelay = kVerrouDev
    ? Duration(seconds: 30)
    : Duration(hours: 24);

/// [state] after the user chose [vpnId].
///
/// - [anyLocked] false: applied at once;
/// - [kNoVpnId], or the VPN already allowed: at once too (a hardening, or no
///   change), and a waiting change is dropped;
/// - otherwise the change waits, from [trustedNow] (`null`: from the first
///   trusted time, see [settleVpnChange]). It replaces a waiting change and
///   its delay starts again.
///
/// Throws a [RuleViolationException] for a VPN outside [kKnownVpns].
EngineState requestVpn(
  EngineState state,
  String vpnId, {
  required bool anyLocked,
  required DateTime? trustedNow,
}) {
  if (vpnId != kNoVpnId && vpnById(vpnId) == null) {
    throw RuleViolationException.single(
      ErrorCodes.invalidVpn,
      'VPN inconnu : « $vpnId ». Choix possibles : '
      '${[kNoVpnId, for (final v in kKnownVpns) v.id].join(', ')}.',
    );
  }
  if (!anyLocked || vpnId == kNoVpnId || vpnId == state.vpnId) {
    return state.copyWith(vpnId: vpnId, clearVpnChange: true);
  }
  return state.copyWith(
    vpnChange: VpnChange(vpnId: vpnId, requestedAt: trustedNow),
  );
}

/// [state] without its waiting change of VPN; always allowed.
EngineState cancelVpnChange(EngineState state) {
  if (state.vpnChange == null) {
    throw RuleViolationException.single(
      ErrorCodes.vpnNothingPending,
      'Aucun changement de VPN en attente.',
    );
  }
  return state.copyWith(clearVpnChange: true);
}

/// [state] with its waiting change of VPN applied when due: its delay has
/// passed, or no lock is in force any more. A change asked without trusted
/// time starts its delay at [trustedNow]. Returns [state] itself when
/// nothing changes.
EngineState settleVpnChange(
  EngineState state, {
  required bool anyLocked,
  required DateTime? trustedNow,
  Duration delay = kLockedVpnChangeDelay,
}) {
  final change = state.vpnChange;
  if (change == null) return state;
  if (anyLocked) {
    if (trustedNow == null) return state;
    final requestedAt = change.requestedAt;
    if (requestedAt == null) {
      return state.copyWith(
        vpnChange: VpnChange(vpnId: change.vpnId, requestedAt: trustedNow),
      );
    }
    if (trustedNow.difference(requestedAt) < delay) return state;
  }
  return state.copyWith(vpnId: change.vpnId, clearVpnChange: true);
}

/// When the waiting change of [state] takes effect if the lock stays in
/// force; `null` without one, or while its delay has not started.
DateTime? vpnChangeReadyAt(
  EngineState state, {
  Duration delay = kLockedVpnChangeDelay,
}) => state.vpnChange?.requestedAt?.add(delay);
