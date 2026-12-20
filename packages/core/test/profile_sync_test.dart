import 'dart:math';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fake_nextdns_server.dart';

void main() {
  late FakeNextDnsServer server;
  late ProfileSync sync;

  setUp(() {
    server = FakeNextDnsServer();
    sync = ProfileSync(
      NextDnsClient(
        transport: server,
        apiKey: 'test-key',
        sleep: (_) async {},
        random: Random(0),
      ),
      profileName: 'VerrouDNS',
    );
  });

  const desired = {'youtube.com': true, 'youtu.be': true, 'reddit.com': false};

  Future<SyncOutcome> setUpProfile() async {
    final outcome = await sync.sync(profileId: null, desired: desired);
    server.calls.clear();
    return outcome;
  }

  test(
    'first setup creates the profile with everything in one write',
    () async {
      final outcome = await sync.sync(profileId: null, desired: desired);

      expect(outcome.created, isTrue);
      final profile = server.profiles[outcome.profileId]!;
      expect(profile.name, 'VerrouDNS');
      expect(profile.denylist, const [
        DomainListEntry('reddit.com', active: false),
        DomainListEntry('youtu.be'),
        DomainListEntry('youtube.com'),
      ]);
      expect(profile.allowlist, const [DomainListEntry('surfshark.com')]);
      expect(profile.sections['parentalControl']!['blockBypass'], isTrue);
      expect(server.writes, hasLength(1));
    },
  );

  test('a second cycle only reads the profile', () async {
    final first = await setUpProfile();
    final outcome = await sync.sync(
      profileId: first.profileId,
      desired: desired,
    );
    expect(outcome.inSync, isTrue);
    expect(outcome.profileId, first.profileId);
    expect(server.calls.map((c) => c.method), ['GET']);
  });

  test('undoes changes made in the NextDNS dashboard', () async {
    final id = (await setUpProfile()).profileId;
    final profile = server.profiles[id]!;
    profile.denylist
      ..removeWhere((e) => e.id == 'youtube.com')
      ..add(const DomainListEntry('rogue.example'));
    profile.allowlist.add(const DomainListEntry('youtu.be'));
    profile.rewrites.add(const RewriteEntry(id: 'rw1', name: 'youtube.com'));
    profile.sections['parentalControl']!['blockBypass'] = false;

    final outcome = await sync.sync(profileId: id, desired: desired);

    expect(outcome.applied, hasLength(5));
    expect(profile.denylist.map((e) => e.id).toSet(), desired.keys.toSet());
    expect(profile.allowlist, const [DomainListEntry('surfshark.com')]);
    expect(profile.rewrites, isEmpty);
    expect(profile.sections['parentalControl']!['blockBypass'], isTrue);

    server.calls.clear();
    expect((await sync.sync(profileId: id, desired: desired)).inSync, isTrue);
  });

  test('a schedule transition toggles entries', () async {
    final id = (await setUpProfile()).profileId;
    final outcome = await sync.sync(
      profileId: id,
      desired: {...desired, 'reddit.com': true},
    );
    expect(outcome.applied, [
      const SetDenylistEntryActive('reddit.com', active: true),
    ]);
    expect(
      server.profiles[id]!.denylist.firstWhere((e) => e.id == 'reddit.com'),
      const DomainListEntry('reddit.com'),
    );
  });

  test('many changes are applied in a single write', () async {
    final id = (await setUpProfile()).profileId;
    final many = {for (var i = 0; i < 30; i++) 'd$i.example': true};
    final outcome = await sync.sync(profileId: id, desired: many);
    expect(outcome.applied.single, isA<ReplaceDenylist>());
    expect(server.writes.single.method, 'PUT');
    expect(server.profiles[id]!.denylist, hasLength(30));
  });

  test('a deleted profile is recreated with a new id', () async {
    final old = (await setUpProfile()).profileId;
    server.profiles.remove(old);

    final outcome = await sync.sync(profileId: old, desired: desired);

    expect(outcome.created, isTrue);
    expect(outcome.profileId, isNot(old));
    expect(server.profiles[outcome.profileId]!.denylist, hasLength(3));
  });

  test('adopts an existing profile with the same name', () async {
    final existing = server.addProfile('VerrouDNS');
    existing.denylist.add(const DomainListEntry('old.example'));

    final outcome = await sync.sync(profileId: null, desired: desired);

    expect(outcome.profileId, existing.id);
    expect(outcome.created, isTrue);
    expect(server.profiles, hasLength(1));
    expect(existing.denylist.map((e) => e.id).toSet(), desired.keys.toSet());
    expect(existing.sections['parentalControl']!['blockBypass'], isTrue);
  });

  test('refuses to adopt a profile it cannot modify', () async {
    server.addProfile('VerrouDNS', role: 'viewer');
    await expectLater(
      sync.sync(profileId: null, desired: desired),
      throwsA(isA<NextDnsDeclined>()),
    );
  });

  test(
    'an entry changed concurrently is reported as stale, not fatal',
    () async {
      final id = (await setUpProfile()).profileId;
      // Between our GET and our PATCH, someone deletes the entry.
      server.interceptor = (call) {
        if (call.method == 'PATCH') {
          server.profiles[id]!.denylist.removeWhere(
            (e) => e.id == 'reddit.com',
          );
        }
        return null;
      };
      final outcome = await sync.sync(
        profileId: id,
        desired: {...desired, 'reddit.com': true},
      );
      expect(outcome.stale, [
        const SetDenylistEntryActive('reddit.com', active: true),
      ]);
      expect(outcome.applied, isEmpty);

      server.interceptor = null;
      final next = await sync.sync(
        profileId: id,
        desired: {...desired, 'reddit.com': true},
      );
      expect(next.applied, [
        const AddDenylistEntry(DomainListEntry('reddit.com')),
      ]);
    },
  );

  test('a revoked API key is reported as access denied', () async {
    final id = (await setUpProfile()).profileId;
    final revoked = ProfileSync(
      NextDnsClient(transport: server, apiKey: 'revoked', sleep: (_) async {}),
      profileName: 'VerrouDNS',
    );
    await expectLater(
      revoked.sync(profileId: id, desired: desired),
      throwsA(isA<NextDnsAccessDenied>()),
    );
  });

  test('works end to end from blocks', () async {
    final now = DateTime.utc(2026, 12, 7, 10);
    final blocks = [
      BlockTemplate.parse('''
        {"schemaVersion": 1, "id": "x", "name": "X",
         "domains": ["x.com", "twitter.com"]}
      ''').toBlock(blockId: 'b1'),
    ];
    final wanted = desiredDenylist(
      blocks,
      EvaluationTime(trustedNow: now, bestEffortNow: now),
    );
    final outcome = await sync.sync(profileId: null, desired: wanted);
    expect(server.profiles[outcome.profileId]!.denylist, const [
      DomainListEntry('twitter.com'),
      DomainListEntry('x.com'),
    ]);
  });
}
