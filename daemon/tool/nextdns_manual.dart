// Manual NextDNS check (M2), run by the owner. No admin rights, nothing
// touches the system: it only calls the NextDNS API.
//
//   NEXTDNS_API_KEY=... dart run daemon/tool/nextdns_manual.dart [--delete]
//
// Works on a separate test profile, "VerrouDNS-test", never on the real one.
// The API key is read from the environment and never printed.
import 'dart:io';

import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

const _profileName = 'VerrouDNS-test';

var _failures = 0;

void _check(String label, {required bool ok, String detail = ''}) {
  if (!ok) _failures++;
  stdout.writeln(
    '${ok ? '  ✅' : '  ❌'} $label${detail.isEmpty ? '' : ' — $detail'}',
  );
}

Future<void> main(List<String> args) async {
  final apiKey = Platform.environment['NEXTDNS_API_KEY'] ?? '';
  if (apiKey.trim().isEmpty) {
    stderr.writeln(
      'Variable d’environnement NEXTDNS_API_KEY absente.\n'
      'Exemple (PowerShell) : \$env:NEXTDNS_API_KEY = "…"\n'
      'Exemple (macOS)      : export NEXTDNS_API_KEY=…',
    );
    exitCode = 64;
    return;
  }
  final deleteAtEnd = args.contains('--delete');

  DateTime? lastServerTime;
  final transport = IoHttpTransport();
  final client = NextDnsClient(
    transport: transport,
    apiKey: apiKey,
    onServerTime: (t) => lastServerTime = t,
  );
  final sync = ProfileSync(client, profileName: _profileName);

  try {
    stdout.writeln('1. Accès à l’API (User-Agent ${NextDnsClient.userAgent})');
    final profiles = await client.listProfiles();
    _check(
      'liste des profils',
      ok: true,
      detail: '${profiles.length} profil(s)',
    );
    _check(
      'en-tête Date reçu (heure fiable)',
      ok: lastServerTime != null,
      detail: 'serveur $lastServerTime, système ${DateTime.now().toUtc()}',
    );

    final existing = profiles.where((p) => p.name == _profileName);
    var profileId = existing.isEmpty ? null : existing.first.id;
    stdout.writeln(
      profileId == null
          ? '   Profil « $_profileName » absent : il va être créé.'
          : '   Profil « $_profileName » existant : $profileId.',
    );

    // Two demo blocks: one always active, one never active.
    final blocks = [
      Block(
        id: 'actif',
        name: 'Test actif',
        domains: const ['example.com', 'example.org'],
        schedule: const AlwaysSchedule(),
        enabled: true,
      ),
      Block(
        id: 'inactif',
        name: 'Test inactif',
        domains: const ['example.net'],
        schedule: WeeklySchedule(const {}),
        enabled: true,
      ),
    ];
    final now = DateTime.now().toUtc();
    final desired = desiredDenylist(
      blocks,
      EvaluationTime(trustedNow: now, bestEffortNow: now),
    );

    stdout.writeln('\n2. Première réconciliation');
    var outcome = await sync.sync(profileId: profileId, desired: desired);
    profileId = outcome.profileId;
    stdout.writeln(
      '   profil $profileId, créé : ${outcome.created}, '
      'actions : ${outcome.applied}',
    );
    final created = await client.getProfile(profileId);
    _check(
      'allowlist imposée dès le départ (décision 013)',
      ok: _isEnforcedAllowlist(created.allowlist),
      detail: created.allowlist.map((e) => e.id).join(', '),
    );
    stdout.writeln('\n3. Sabotage comme depuis le dashboard');
    await client.addEntry(
      profileId,
      DomainList.denylist,
      const DomainListEntry('rogue.example.com'),
    );
    await client.setEntryActive(
      profileId,
      DomainList.denylist,
      'example.com',
      active: false,
    );
    await client.addEntry(
      profileId,
      DomainList.allowlist,
      const DomainListEntry('example.org'),
    );
    await client.patchSection(profileId, 'parentalControl', {
      'blockBypass': false,
    });
    stdout
      ..writeln(
        '   ajout de rogue.example.com, example.com désactivé, '
        'example.org en allowlist, blockBypass coupé',
      )
      ..writeln('\n4. Réconciliation après sabotage');
    outcome = await sync.sync(profileId: profileId, desired: desired);
    stdout.writeln('   actions : ${outcome.applied}');
    _check(
      'sabotage corrigé',
      ok: outcome.applied.length == 4 && outcome.stale.isEmpty,
      detail: '${outcome.applied.length} action(s), attendu 4',
    );

    stdout.writeln('\n5. Idempotence');
    outcome = await sync.sync(profileId: profileId, desired: desired);
    _check('second passage sans action', ok: outcome.inSync);

    stdout.writeln('\n6. État final lu sur NextDNS');
    final snapshot = await client.getProfile(profileId);
    final denylist = {for (final e in snapshot.denylist) e.id: e.active};
    _check(
      'denylist',
      ok:
          denylist.length == 3 &&
          denylist['example.com'] == true &&
          denylist['example.org'] == true &&
          denylist['example.net'] == false,
      detail: '$denylist',
    );
    _check(
      'allowlist = ${kEnforcedAllowlist.join(', ')} seulement',
      ok: _isEnforcedAllowlist(snapshot.allowlist),
      detail: snapshot.allowlist.map((e) => e.id).join(', '),
    );
    _check(
      'parentalControl.blockBypass = true',
      ok: snapshot.sections['parentalControl']?['blockBypass'] == true,
    );

    stdout.writeln('\n7. Refus « duplicate » renvoyé en HTTP 200');
    try {
      await client.createProfile(name: _profileName);
      _check('nom en double refusé', ok: false, detail: 'profil créé !');
    } on NextDnsDeclined catch (e) {
      _check(
        'nom en double refusé',
        ok: e.codes.contains('duplicate'),
        detail: 'statut ${e.statusCode}, codes ${e.codes}',
      );
    }

    if (deleteAtEnd) {
      await client.deleteProfile(profileId);
      stdout.writeln('\nProfil de test $profileId supprimé (--delete).');
    } else {
      stdout.writeln(
        '\nProfil de test conservé ($profileId). '
        'Relancer avec --delete pour le supprimer.',
      );
    }
  } on NextDnsException catch (e) {
    _failures++;
    stderr.writeln('\n❌ Erreur NextDNS : $e');
  } finally {
    transport.close();
  }

  stdout.writeln(
    _failures == 0
        ? '\nTout est OK.'
        : '\n$_failures vérification(s) en échec.',
  );
  exitCode = _failures == 0 ? 0 : 1;
}

/// The example blocks (`example.*`) leave the whole enforced allowlist.
bool _isEnforcedAllowlist(List<DomainListEntry> list) =>
    list.length == kEnforcedAllowlist.length &&
    list.every((e) => e.active && kEnforcedAllowlist.contains(e.id));
