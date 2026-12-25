import 'package:meta/meta.dart';
import 'package:verroudns_core/src/json.dart';

/// A VPN that « Mon VPN » can allow: its [domains] are taken out of the
/// anti-bypass list (never out of a block).
@immutable
final class VpnProvider {
  const VpnProvider({
    required this.id,
    required this.name,
    required this.domains,
  });

  /// Stable identifier, saved in the state.
  final String id;

  /// Name shown to the user.
  final String name;
  final Set<String> domains;
}

/// The VPNs that can be chosen. Fixed in the code: a free field would accept
/// a proxy. The domains are those of the HaGeZi list of 2026-12-22 that the
/// provider's own app and site use; only Surfshark was tried for real.
const List<VpnProvider> kKnownVpns = [
  VpnProvider(
    id: 'surfshark',
    name: 'Surfshark',
    domains: {'surfshark.com', 'surfshark.app'},
  ),
  VpnProvider(
    id: 'nordvpn',
    name: 'NordVPN',
    domains: {'nordvpn.com', 'nordcdn.com', 'nordaccount.com', 'nord-apps.com'},
  ),
  VpnProvider(
    id: 'protonvpn',
    name: 'Proton VPN',
    domains: {
      'protonvpn.com',
      'protonvpn.ch',
      'protonvpn.net',
      'protondownload.com',
      'vpn-api.proton.me',
      'vpncdn.protonweb.com',
    },
  ),
  VpnProvider(id: 'mullvad', name: 'Mullvad', domains: {'mullvad.net'}),
  VpnProvider(
    id: 'expressvpn',
    name: 'ExpressVPN',
    domains: {'expressvpn.com', 'expressapisv2.net'},
  ),
];

/// The choice « Aucun »: every VPN of the list is blocked.
const String kNoVpnId = 'none';

/// The VPN allowed when the state does not say (states written before the
/// setting existed).
const String kDefaultVpnId = 'surfshark';

/// The VPN [id], or `null` for [kNoVpnId] and for an unknown id: then no VPN
/// is allowed (fail-closed).
VpnProvider? vpnById(String id) {
  for (final vpn in kKnownVpns) {
    if (vpn.id == id) return vpn;
  }
  return null;
}

/// Name of the choice [id] shown to the user (French).
String vpnName(String id) => id == kNoVpnId ? 'Aucun' : vpnById(id)?.name ?? id;

/// A change of VPN asked while a lock was in force, waiting for its delay.
@immutable
final class VpnChange {
  const VpnChange({required this.vpnId, required this.requestedAt});

  factory VpnChange.fromJson(JsonMap json) => VpnChange(
    vpnId: readField<String>(json, 'vpn'),
    requestedAt: readOptionalInstant(json, 'requestedAt'),
  );

  /// VPN that will replace the current one.
  final String vpnId;

  /// Trusted time the delay counts from, `null` before the first trusted
  /// time (the delay has not started).
  final DateTime? requestedAt;

  JsonMap toJson() => {
    'vpn': vpnId,
    'requestedAt': requestedAt == null ? null : writeInstant(requestedAt!),
  };

  @override
  bool operator ==(Object other) =>
      other is VpnChange &&
      other.vpnId == vpnId &&
      other.requestedAt == requestedAt;

  @override
  int get hashCode => Object.hash(vpnId, requestedAt);

  @override
  String toString() => 'VpnChange($vpnId, requested at $requestedAt)';
}
