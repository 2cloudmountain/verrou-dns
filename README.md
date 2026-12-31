# VerrouDNS

A strict domain blocker for Windows 11 and macOS. Filtering is done entirely on your machine: no account and no API key.

A system engine runs a local DNS server that filters every query, and enforces that DNS and firewall rules across the machine. You group domains into **blocks**, activate them on a schedule, and **lock** them. While a lock is in force, a block can only be made stricter (add domains, widen the schedule, extend the duration or freeze), never weakened. An optional emergency exit, configured when creating the lock, can still lift it early.

> ⚠️ **Warning:** VerrouDNS modifies your machine's DNS settings, firewall rules, browser policies, and system services, and it is designed to be difficult to disable. Try the **development build** first (it includes a kill switch, `uninstall --force`, and a 10-minute maximum lock duration), ideally in a throwaway VM or test machine.

*Note: the desktop app and CLI output are currently in French. Where this README cites French labels from the UI, an English explanation is given alongside them.*

## Features

- **Blocks and schedules:** Group domains into named blocks that are always active or active on weekly time ranges (for example, `mon-fri=09:00-18:00` or overnight ranges like `sat,sun=22:00-02:00`). Up to 5,000 distinct domains across all blocks.
- **Built-in templates:** Ready-to-use domain lists in `assets/templates/` for YouTube (`youtube`), Reddit (`reddit`), X (`x`), Instagram (`instagram`), and TikTok (`tiktok`), plus seven categories: social networks (`social`), video (`video`), games (`games`), news (`news`), shopping (`shopping`), gambling (`gambling`), and dating (`dating`). A category lists the best-known sites, not all of them. A template is copied when the block is created: later changes to it do not update existing blocks.
- **Two lock modes:**
  - **Until a date** (*"Jusqu’à une date"*, CLI `--for` / `--until`): the block stays locked continuously until its end date, even outside its active time ranges.
  - **During time slots** (*"Pendant les créneaux"*, CLI `--during-slots`): the lock is only in force while the block is active and during an optional freeze window before each slot. Outside those windows, the lock is suspended so you can edit the block or remove the lock. This mode requires a schedule that leaves some suspended time.
- **Pre-slot freeze** (*"Gel avant chaque créneau"*, CLI `--freeze`): For a *"Pendant les créneaux"* lock, brings the lock into force `30m`, `1h`, or `24h` before each time range (`2m` is also available in development builds; `0` disables the freeze). While in force, the freeze can only be lengthened.
- **Scheduled starts:** Schedule a disabled block to turn on later (`--enable-at`), or schedule a lock to engage automatically at a future time (`--at`). A scheduled lock can be cancelled until it starts.
- **Frozen time zone:** Each lock captures the machine's time zone when created, so changing the system time zone cannot shift a locked schedule.
- **Emergency exit** (*"Sortie de secours"*): Chosen and frozen at lock creation (or disabled completely). You can combine up to three steps, executed in this order:
  1. **Third-party password:** Set in the desktop app (8–128 characters; 4–128 in dev builds) and stored only as a salted PBKDF2-HMAC-SHA256 hash. After 5 wrong attempts, exponential wait times apply (1 min, 2 min, 4 min, up to 24 h, measured on trusted time).
  2. **Random text challenge:** 20–500 characters (excluding ambiguous `0 O o 1 l I i`), rendered as an image by the engine and typed keystroke-by-keystroke in the app. Pasting and non-human typing speeds reset the challenge with a new text.
  3. **Countdown:** At least 15 minutes (30 seconds in dev builds), measured on trusted time. The block remains enforced until the countdown finishes, and can be cancelled in the meantime.
- **"My VPN" setting** (*"Mon VPN"*): known VPNs are blocked, because they get around the filter, except the one you choose in a fixed list (Surfshark by default, NordVPN, Proton VPN, Mullvad, ExpressVPN, or none). Without a lock the change is immediate; under a lock it waits 24 hours on trusted time (30 seconds in dev) and can be cancelled. The setting allows a VPN; it does not guarantee that the VPN works with VerrouDNS.
- **Export and import of blocks:** Save the blocks to a JSON file, or move them to another computer (`verroudns block export` / `block import`, or the *"Exporter"* / *"Importer"* buttons of the app). Locks are never exported, and an import only adds: see [Export and import of blocks](#export-and-import-of-blocks).
- **Desktop app and tray icon:** Flutter app for Windows and macOS with a system tray / menu bar icon, single-instance guard per user, optional launch at login (`--hidden`), and configurable in-app and tray notifications (5, 15, 30, or 60 minutes before a lock engages, ends, or suspends, a scheduled block or lock starts, or an exit countdown finishes).

## How it works

- **Engine as sole authority:** `verroudns run --service` owns all state, lock rules, DNS, and system settings. The desktop app and CLI are simple clients of its local HTTP/WebSocket API (loopback port `47853` in final builds, `47854` in dev builds, authenticated with `client.token` and `admin.token`). Closing the app does not stop blocking.
- **Local filter, DNS over HTTPS by IP:** The engine listens on `127.0.0.1:53` and `[::1]:53` (UDP and TCP). It answers `NXDOMAIN` for the domains of every active block (locked or not) and for the anti-bypass lists, and forwards everything else over DNS-over-HTTPS (RFC 8484) directly by IP with SNI, without relying on the system DNS. Queries go to Cloudflare, and to Google when Cloudflare fails. These two providers therefore see the queries that are not blocked.
- **System enforcement:** Every 15 seconds (and on network changes on macOS), the engine points all network interfaces to `127.0.0.1` / `::1` (and rewrites VPN DNS on macOS), blocks outbound DNS (port 53), DNS-over-TLS (port 853), and well-known public resolver IPs on all ports via the firewall (Windows Firewall / macOS `pf`) for every account except the engine, disables browser DoH by policy (Chrome, Edge, Brave, and Firefox on Windows; Firefox on macOS), blocks anti-bypass domains locally (`assets/anti_bypass.json`, including `use-application-dns.net`, iCloud Private Relay canary domains, and NextDNS DoH hostnames), and clears local overrides (`hosts`, Windows NRPT rules, macOS `/etc/resolver` files) targeting active locked domains.
- **Cross guardian:** Two system services — WinSW services on Windows, `launchd` LaunchDaemons on macOS — watch each other every 5 seconds. If one is stopped, disabled, removed, or modified, the other restarts it and restores its configuration and binary from a spare copy.
- **Anti-bypass list:** Once a day the engine downloads the [HaGeZi](https://github.com/hagezi/dns-blocklists) *Encrypted DNS/VPN/Tor/Proxy Bypass* list (about 15,000 domains; GPL-3.0, downloaded from its source and never bundled here). A few exceptions are fixed in the code. A list that is unreadable, has fewer than 10,000 domains, or lost more than 20% of its domains at once is refused: the previous one stays in use and the status shows a warning.
- **Trusted clock:** Lock expirations, countdowns, password lockouts, and update delays use a trusted clock anchored to the HTTPS `Date` headers of the DNS providers' responses plus a monotonic clock. Changing the system clock has no effect; if trusted time is unavailable, locks do not expire and stay in force.
- **Fail-closed:** If neither Cloudflare nor Google answers, nothing is resolved until one of them comes back; the engine retries by itself and there is no bypass mode. A spare copy of the state is kept in a second protected folder: losing or damaging the state file alone changes nothing. If both are lost, the engine enters read-only degraded mode and no DNS query is answered.
- **Signed updates:** `verroudns update <dir>` only accepts a release directory whose `release.json` manifest carries a valid Ed25519 signature (`release.json.sig`) for the same build mode and platform, matching SHA-256 file hashes, and a strictly newer version (downgrades are refused). Without an active lock, it installs immediately; under a lock, it waits 24 hours on trusted time (30 seconds in dev) and can be cancelled with `verroudns update --cancel`. The new engine confirms the update only once its filter blocks, the anti-bypass list is in place and a DNS provider answers. Without a confirmation within 2 minutes, the guardian rolls back to the previous binary.

## Prerequisites

- **Operating system:** Windows 11 (x64) or macOS 12.0+.
- **Internet access during installation:** `install` downloads the anti-bypass list first, and refuses to change anything if it cannot.
- **SDKs (to build from source):**
  - Full workspace (core, daemon, and Flutter app): **Flutter >= 3.50.0** and **Dart ^3.14.0** (from `app/pubspec.yaml`).
  - Core and daemon only: **Dart ^3.13.0**.
  - Desktop app native toolchain: Visual Studio C++ on Windows, or Xcode on macOS.
- **Windows service wrapper (Windows only):** [WinSW v2.12.0](https://github.com/winsw/winsw/releases/tag/v2.12.0) (`WinSW-x64.exe`), placed in `third_party/winsw/`. The binary is not committed to this repository; its expected SHA-256 hash is checked during build and installation (see [third_party/winsw/README.md](third_party/winsw/README.md)).

## Known limitations

- **VPNs on Windows (Surfshark and potentially other VPNs):** On Windows, enabling the Surfshark desktop app (WireGuard or OpenVPN) while VerrouDNS is installed causes **a complete loss of internet access** (DNS resolution fails). Surfshark's DNS leak protection (Windows Filtering Platform filter) blocks port 53 to every address except Surfshark's own DNS servers — including `127.0.0.1` and `::1` — preventing queries from reaching VerrouDNS's local DNS server, and the Surfshark app does not offer a custom DNS setting. Internet access returns as soon as the VPN is disconnected. **Other Windows VPN clients** that enforce similar DNS leak protection without allowing a local loopback DNS (`127.0.0.1` / `::1`) may cause the same issue. (macOS is not affected.)

## Build and test

Each operating system must compile its own binary (no cross-compilation).

### 1. Install dependencies and run checks

```bash
flutter pub get                      # at the repository root
dart run tool/check.dart             # format, analyze (--fatal-infos), core/daemon/app tests
```

### 2. Build the development version first

```bash
dart run tool/build.dart dev         # builds build/verroudns-dev(.exe) and build/verroudns-e2e(.exe)
```

On Windows, `tool/build.dart` also verifies `third_party/winsw/WinSW-x64.exe` and copies it to `build/WinSW-x64.exe`.

Development builds (`-DVERROU_DEV=true`) use separate service names, data directories and API port (`47854`), and include safety escapes (kill switch, `uninstall --force`, 10-minute max lock duration).

### 3. Try safely without changing the system (`--dry-run`)

You can run the engine in user space without touching DNS, the firewall, or system services:

```bash
# Terminal 1: engine in dry-run mode (default local DNS port 5354)
./build/verroudns-dev run --dry-run

# Terminal 2: desktop app in dev mode (use -d windows or -d macos)
cd app && flutter run -d macos --dart-define=VERROU_DEV=true
```

The app and the engine must use the same build mode (both dev or both final) so they share the same port and `client.token` directory.

### 4. Additional test suites

```bash
# Full desktop app integration test against a real dev engine in --dry-run (~6 min;
# do not use mouse or keyboard while it runs; changes nothing on the system).
dart run tool/app_e2e.dart           # or --no-build to reuse build/verroudns-dev

# Robustness fuzzer (temporary folders and local ports; no system changes)
dart run tool/fuzz.dart --minutes 5 --keep-going
```

GitHub Actions workflows in `.github/workflows/` also run Windows and macOS system E2E tests on disposable runners (`e2e-windows.yml`, `e2e-macos.yml`), the Windows desktop app E2E test (`app-windows.yml`; macOS: `app-macos.yml`), the unit tests on the three systems (`ci.yml`), fuzzing (`fuzz.yml`), and template domain checks (`template-domains.yml`).

### 5. Final build (only when you are ready)

Final builds compile out the kill switch, `uninstall --force`, and the 10-minute lock cap. `tool/build.dart` requires `--owner-approved` as an explicit confirmation, and a repository without uncommitted changes:

```bash
dart run tool/build.dart final --owner-approved
```

To build a signed release folder (`build/release-<mode>`) for `verroudns update`, pass `--build=<n>` with a strictly increasing integer. Development builds sign with `daemon/tool/keys/dev-release-key.txt` (never trusted by final builds). For your own final builds, generate a password-encrypted Ed25519 key with `dart run daemon/tool/release.dart key-create` and put its public key in `kFinalReleasePublicKeys` (`packages/core/lib/src/update/update_rules.dart`) **instead of** the maintainer's: a key left there can update your engine.

## Usage

### Install

Run `install` as an administrator (elevated PowerShell on Windows, `sudo` on macOS). Start with the development build:

```bash
# macOS
sudo ./build/verroudns-dev install

# Windows (elevated PowerShell)
.\build\verroudns-dev.exe install
```

On macOS, `install` creates a symlink at `/usr/local/bin/verroudns-dev` (or `/usr/local/bin/verroudns` for final builds). On Windows, the executable is installed in `C:\Program Files\VerrouDNS-dev\verroudns.exe` (or `C:\Program Files\VerrouDNS\verroudns.exe`).

There is nothing else to configure: `verroudns-dev status` shows the DNS server in use and the state of the anti-bypass list.

### CLI examples

The examples below use `verroudns` (replace with `verroudns-dev` for a development build, where locks are capped at 10 minutes and minimum countdown is 30 seconds). Run `verroudns help` for the complete list of options.

```bash
# Check engine status and list built-in templates
verroudns status
verroudns template list

# Add a block from a template, active weekdays 09:00-18:00
verroudns block add --template youtube --range mon-fri=09:00-18:00

# Add a custom block with an overnight weekend range
verroudns block add --id news --name "News" --domain example.com --range sat,sun=22:00-02:00

# List blocks or inspect one block
verroudns block list
verroudns block show youtube

# Save the blocks (without their locks), preview an import, then import
verroudns block export blocks.json
verroudns block import blocks.json --dry-run
verroudns block import blocks.json

# Lock until a duration expires, with a 200-char text challenge and 1 h countdown
verroudns lock add youtube --for 2h --text 200 --countdown 1h

# Lock during time slots with a 30-minute freeze before each slot
verroudns lock add news --during-slots --freeze 30m --text 200

# Schedule a lock to start at a specific ISO 8601 time with timezone
verroudns lock add youtube --for 2h --at 2026-12-21T08:00:00+01:00

# Harden an existing lock (extend end date or change freeze)
verroudns lock extend youtube --for 1h
verroudns lock extend news --freeze 1h

# Remove a suspended "during slots" lock, or cancel a scheduled lock
verroudns lock remove news

# Show the allowed VPN, choose another one, or cancel a waiting change
verroudns vpn show
verroudns vpn set mullvad
verroudns vpn cancel

# Generate a sanitized diagnostic report (no tokens, blocked domains, or DNS queries)
verroudns diagnose --out report.txt

# Apply or cancel a signed update (requires administrator / sudo)
verroudns update /path/to/release-dir
verroudns update --cancel
```

Setting a third-party password and running an emergency exit are done in the desktop app.

### Export and import of blocks

An export (`GET /v1/export/blocks`) holds the name, state, schedule and domains of each block, and nothing else:

```json
{
  "format": "verroudns-blocks",
  "schemaVersion": 1,
  "blocks": [
    {
      "name": "News",
      "enabled": true,
      "schedule": {
        "type": "weekly",
        "days": { "sat": [{ "start": "22:00", "end": "02:00" }] }
      },
      "domains": ["example.com"]
    }
  ]
}
```

Locks, scheduled locks, exit policies and scheduled starts are left out (a disabled block waiting for its start is exported as disabled). Times are wall-clock times: each computer applies them in its own time zone.

An import (`POST /v1/import/blocks` with `{"bundle": …, "dryRun": false}`) **never changes an existing block**, so it cannot weaken a lock, nor harden a locked block by surprise. It only adds new, unlocked blocks. For each block of the file:

- an existing block of the same name (or *"Name (2)"*…) already blocks at least as much: the block is **skipped**, so importing the same file twice adds nothing;
- the name is free: the block is **added**;
- otherwise it is **added next to the existing one**, as *"Name (2)"*.

It is all or nothing: one invalid block, more than 5,000 distinct domains or 200 blocks in total, more than 25,000 domains in the file (each block counted apart), and nothing is imported. Reading is strict: a file or a request with a lock field or an unknown field is refused rather than partly read. The limit is 4 MiB per file. An export over one of these limits is still saved, with a warning that it cannot be imported as is.

### Desktop app

The Flutter app connects to the running engine automatically (optional flags: `--data-dir <dir>`, `--port <port>`, and `--hidden` to start in the tray/menu bar). From the app you can view engine status, manage blocks and schedules, export and import blocks, configure locks (including third-party passwords), complete emergency exits, choose the allowed VPN, enable launch at login, and adjust upcoming-change notifications.

## Uninstall and emergency exit

### Development build

- **Normal uninstall** (elevated PowerShell / `sudo`, refused if a lock is in force):
  `verroudns-dev uninstall`
- **Forced uninstall** (dev build only, ignores locks):
  `verroudns-dev uninstall --force`
- **Kill switch** (dev build only): create an empty file at:
  - Windows: `C:\VerrouDNS-dev-killswitch`
  - macOS: `/tmp/verroudns-killswitch`
  On the next health tick (within 15 seconds), the engine restores DNS, firewall, and browser settings and stops, regardless of locks. Remove the file before reinstalling.

### Final build

- `verroudns uninstall` (elevated PowerShell / `sudo`) is **refused while any lock is in force**. Once no lock is in force (all locks expired, lifted via emergency exit, or suspended in *"Pendant les créneaux"* mode), `uninstall` restores the system, removes both services, and archives the data folder.
- **Emergency exit:** Open the desktop app, select the locked block, and follow the exit steps configured when the lock was created (third-party password, text challenge, and/or countdown). If the lock was created with no emergency exit, you must wait until it ends.
- **Degraded mode:** If the state file and its spare copy are both damaged or unreadable, the engine cuts DNS resolution and refuses uninstallation for 24 hours measured on trusted time (2 minutes in dev builds).

## Repository structure

| Path | Description |
|---|---|
| `packages/core/` | Pure Dart library: block and schedule models, lock rules, anti-bypass list rules, trusted clock, release verification, and local API DTOs |
| `daemon/` | Single `verroudns` executable: engine, local DNS/DoH server, Windows and macOS system adapters, cross guardian, installer/uninstaller, signed updater, and CLI client |
| `app/` | Flutter desktop app (Windows and macOS): UI screens, tray/menu bar icon, single-instance guard, login item, and local API client |
| `assets/` | Built-in block templates (`assets/templates/`) and always-blocked anti-bypass domains (`assets/anti_bypass.json`) |
| `tool/` | Workspace scripts (`build.dart`, `check.dart`, `app_e2e.dart`, `fuzz.dart`, `embed_assets.dart`) |
| `third_party/` | Instructions and SHA-256 verification for WinSW v2.12.0 on Windows (`third_party/winsw/README.md`) |
| `.github/workflows/` | CI workflows for E2E system tests, desktop app tests, fuzzing, and template checks |

## License

[MIT](LICENSE).
