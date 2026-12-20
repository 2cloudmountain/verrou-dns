import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  ProfileSnapshot snapshot({
    List<DomainListEntry> denylist = const [],
    List<DomainListEntry> allowlist = const [DomainListEntry('surfshark.com')],
    List<RewriteEntry> rewrites = const [],
    bool blockBypass = true,
  }) => ProfileSnapshot(
    id: 'p1',
    denylist: denylist,
    allowlist: allowlist,
    rewrites: rewrites,
    sections: {
      'parentalControl': {'blockBypass': blockBypass, 'safeSearch': false},
    },
  );

  group('desiredDenylist', () {
    final workHours = weekly([(Weekday.monday, '09:00', '17:00')]);
    EvaluationTime at(DateTime t, {bool trusted = true}) => EvaluationTime(
      trustedNow: trusted ? t : null,
      bestEffortNow: t,
      zone: utc,
    );

    Block block(String id, List<String> domains, {Lock? lock}) => Block(
      id: id,
      name: id,
      domains: domains,
      schedule: workHours,
      enabled: true,
      lock: lock,
    );

    test('a domain is active if at least one block containing it is', () {
      final blocks = [
        block('a', ['youtube.com', 'youtu.be']),
        Block(
          id: 'b',
          name: 'b',
          domains: const ['youtube.com', 'reddit.com'],
          schedule: const AlwaysSchedule(),
          enabled: true,
        ),
      ];
      expect(desiredDenylist(blocks, at(monday(20))), {
        'youtube.com': true,
        'youtu.be': false,
        'reddit.com': true,
      });
    });

    test('inactive blocks keep their domains, inactive', () {
      expect(
        desiredDenylist([
          block('a', ['x.com']),
        ], at(monday(20))),
        {'x.com': false},
      );
    });

    test('a locked block without trusted time is active (fail-closed)', () {
      final locked = block(
        'a',
        ['x.com'],
        lock: Lock(
          until: monday(12, 0, 1),
          exitPolicy: ExitPolicy.none(),
          timeZone: frozenUtc,
        ),
      );
      expect(desiredDenylist([locked], at(monday(20), trusted: false)), {
        'x.com': true,
      });
    });

    test('no block, no domain', () {
      expect(desiredDenylist(const [], at(monday(10))), isEmpty);
    });
  });

  group('planReconciliation', () {
    test('nothing to do when the profile is in sync', () {
      expect(
        planReconciliation(
          desired: {'a.com': true, 'b.com': false},
          actual: snapshot(
            denylist: const [
              DomainListEntry('b.com', active: false),
              DomainListEntry('a.com'),
            ],
          ),
        ),
        isEmpty,
      );
    });

    test('adds, toggles and removes entries, sorted by domain', () {
      final actions = planReconciliation(
        desired: {'c.com': true, 'a.com': false, 'b.com': true},
        actual: snapshot(
          denylist: const [
            DomainListEntry('a.com'),
            DomainListEntry('zip'),
            DomainListEntry('rogue.example'),
          ],
        ),
      );
      expect(actions, [
        const SetDenylistEntryActive('a.com', active: false),
        const AddDenylistEntry(DomainListEntry('b.com')),
        const AddDenylistEntry(DomainListEntry('c.com')),
        const RemoveDenylistEntry('rogue.example'),
        const RemoveDenylistEntry('zip'),
      ]);
    });

    test('new entries are added with their desired state', () {
      expect(
        planReconciliation(desired: {'a.com': false}, actual: snapshot()),
        [const AddDenylistEntry(DomainListEntry('a.com', active: false))],
      );
    });

    test('beyond the threshold, replaces the denylist in one action', () {
      final desired = {for (var i = 0; i < 9; i++) 'd$i.com': true};
      final actions = planReconciliation(desired: desired, actual: snapshot());
      expect(actions, [
        ReplaceDenylist([
          for (var i = 0; i < 9; i++) DomainListEntry('d$i.com'),
        ]),
      ]);
    });

    test('up to the threshold, keeps individual actions', () {
      final desired = {for (var i = 0; i < 8; i++) 'd$i.com': true};
      final actions = planReconciliation(desired: desired, actual: snapshot());
      expect(actions, hasLength(8));
      expect(actions, everyElement(isA<AddDenylistEntry>()));
    });

    test('duplicated ids in the real list force a full replace', () {
      final actions = planReconciliation(
        desired: {'a.com': true},
        actual: snapshot(
          denylist: const [DomainListEntry('a.com'), DomainListEntry('a.com')],
        ),
      );
      expect(actions, [
        ReplaceDenylist(const [DomainListEntry('a.com')]),
      ]);
    });

    test('the allowlist holds the enforced entries only', () {
      expect(
        planReconciliation(
          desired: const {},
          actual: snapshot(
            allowlist: const [
              DomainListEntry('surfshark.com'),
              DomainListEntry('youtube.com'),
            ],
          ),
        ),
        [
          ReplaceAllowlist(const [DomainListEntry('surfshark.com')]),
        ],
      );
    });

    test('a missing or paused enforced entry is put back', () {
      for (final actual in [
        const <DomainListEntry>[],
        const [DomainListEntry('surfshark.com', active: false)],
      ]) {
        expect(
          planReconciliation(
            desired: const {},
            actual: snapshot(allowlist: actual),
          ),
          [
            ReplaceAllowlist(const [DomainListEntry('surfshark.com')]),
          ],
        );
      }
    });

    test('a block always wins over the enforced allowlist', () {
      for (final blocked in ['surfshark.com', 'api.surfshark.com', 'com']) {
        expect(desiredAllowlist({blocked: false}), isEmpty, reason: blocked);
        expect(
          planReconciliation(
            desired: {blocked: true},
            actual: snapshot(denylist: [DomainListEntry(blocked)]),
          ),
          [ReplaceAllowlist(const [])],
          reason: blocked,
        );
      }
      expect(desiredAllowlist({'notsurfshark.com': true}), [
        const DomainListEntry('surfshark.com'),
      ]);
    });

    test('removes every rewrite', () {
      expect(
        planReconciliation(
          desired: const {},
          actual: snapshot(
            rewrites: const [
              RewriteEntry(id: 'r1', name: 'youtube.com'),
              RewriteEntry(id: 'r2', name: 'x.com'),
            ],
          ),
        ),
        [const RemoveRewrite('r1'), const RemoveRewrite('r2')],
      );
    });

    test('restores blockBypass when it is off or missing', () {
      expect(
        planReconciliation(
          desired: const {},
          actual: snapshot(blockBypass: false),
        ),
        [
          PatchSection('parentalControl', const {'blockBypass': true}),
        ],
      );
      final missing = ProfileSnapshot(
        id: 'p1',
        denylist: const [],
        allowlist: const [DomainListEntry('surfshark.com')],
        rewrites: const [],
        sections: const {},
      );
      expect(planReconciliation(desired: const {}, actual: missing), [
        PatchSection('parentalControl', const {'blockBypass': true}),
      ]);
    });

    test('groups enforced settings by section', () {
      final actions = planReconciliation(
        desired: const {},
        actual: snapshot(blockBypass: false),
        settings: const [
          EnforcedSetting('parentalControl', 'blockBypass', true),
          EnforcedSetting('parentalControl', 'safeSearch', true),
          EnforcedSetting('security', 'tunnelingEndpoints', true),
        ],
      );
      expect(actions, [
        PatchSection('parentalControl', const {
          'blockBypass': true,
          'safeSearch': true,
        }),
        PatchSection('security', const {'tunnelingEndpoints': true}),
      ]);
    });

    test('denylist actions come first', () {
      final actions = planReconciliation(
        desired: {'a.com': true},
        actual: snapshot(
          allowlist: const [DomainListEntry('a.com')],
          rewrites: const [RewriteEntry(id: 'r1', name: 'a.com')],
          blockBypass: false,
        ),
      );
      expect(actions.first, isA<AddDenylistEntry>());
      expect(actions.map((a) => a.runtimeType), [
        AddDenylistEntry,
        ReplaceAllowlist,
        RemoveRewrite,
        PatchSection,
      ]);
    });
  });

  test('enforcedSections and desiredEntries', () {
    expect(enforcedSections(kEnforcedSettings), {
      'parentalControl': {'blockBypass': true},
    });
    expect(desiredEntries({'b.com': false, 'a.com': true}), const [
      DomainListEntry('a.com'),
      DomainListEntry('b.com', active: false),
    ]);
  });

  test('the profile name follows the build mode', () {
    expect(kNextDnsProfileName, kVerrouDev ? 'VerrouDNS-dev' : 'VerrouDNS');
  });
}
