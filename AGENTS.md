# Instructions for coding agents (Claude, Gemini, Codex…)

## 1. Read the private docs first
The project documentation (plan, design decisions, progress, checklists) and the full working rules live in the **private** repository `2cloudmountain/verrou-dns-doc`. Before changing anything, read its `AGENTS.md`, then `docs/AVANCEMENT.md`.

- **On a local machine**: it is cloned next to this repository, in `../verrou-dns-doc`. If it is missing: `git clone https://github.com/2cloudmountain/verrou-dns-doc.git ../verrou-dns-doc`.
- **In a cloud session** (claude.ai/code): request read access with the `add_repo` tool (owner `2cloudmountain`, repo `verrou-dns-doc`; load it through tool search first if it is deferred), then clone it next to this repository. To write to it (update `docs/AVANCEMENT.md`), request `push` access.
- **If you cannot access it**: do not change anything and ask the owner.

A work step often touches both repositories: code here, progress notes in `verrou-dns-doc`. Commit in each; the docs commit names the code commit.

## 2. Safety rules (apply even without the docs)
VerrouDNS changes the DNS, firewall and services of the machine, and it is designed to be hard to turn off.

1. **Never** run a command that changes the system on a real machine: DNS, firewall (`pf`, `netsh`), services (`sc`, `launchctl`), HKLM registry, `/etc/hosts`, `verroudns install`. These tests only run on disposable GitHub Actions runners (the scripts refuse to run anywhere else).
2. **Never** build or install a final build (without `-DVERROU_DEV=true`) without the owner's explicit approval.
3. Automated tests use fakes: never admin rights, never port 53 (use a high or random port).
4. The development mode (kill switch, `uninstall --force`, locks of 10 minutes at most) must always work.
5. No API key (NextDNS or other) in code, logs, tests or commits: environment variables and GitHub secrets only.
6. No personal data in this public repository (names, addresses, paths of real machines, NextDNS profile IDs, the owner's habits): it belongs in `verrou-dns-doc`.

## 3. Quick reference
- Flutter ≥ 3.50 with its Dart ≥ 3.14 (pub workspace; core and daemon alone: Dart ≥ 3.13). `flutter pub get` at the root, `dart test` in `packages/core` or `daemon`, `dart analyze`, `dart format .`, `dart run tool/check.dart` to check everything.
- Code, identifiers, comments and commit messages in English (Conventional Commits). User-facing texts of the app and CLI are in French for now.
