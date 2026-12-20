#!/bin/bash
# Locked update (decision 018), end to end on macOS: same scenario as
# update-e2e.ps1 (install build 1, update without a lock, under a lock,
# cancel, downgrade refused, broken release put back by the guardian, kill
# switch).
#
# Runs only on a disposable GitHub-hosted runner (the test VM was dropped on
# 2026-12-20, decision 021). Never on a real Mac: it installs VerrouDNS
# (DNS, pf, LaunchDaemons). Run as root:
#   sudo env PATH="$PATH" GITHUB_ACTIONS=true .github/ci/update-e2e.sh
#
# Builds everything it needs first (build/v1..v3, build/release-v2..v4).
set -u

if [ -z "${GITHUB_ACTIONS:-}" ]; then
  echo "Refusing to run outside GitHub Actions." >&2
  exit 64
fi
if [ "$(id -u)" != "0" ]; then
  echo "Run it with sudo." >&2
  exit 64
fi

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root" || exit 1
cli="$root/build/v1/verroudns-dev"
data="/Library/Application Support/VerrouDNS-dev"
update_log="$data/logs/update.log"
failures=0

line() { echo "$(date -u +%H:%M:%S) $*"; }

check() { # name, then the command that must succeed
  local name="$1"
  shift
  if "$@"; then line "OK    $name"; else failures=$((failures + 1)); line "FAIL  $name"; fi
}

wait_for() { # seconds, then the command that must succeed
  local deadline=$(($(date +%s) + $1))
  shift
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if "$@" 2>/dev/null; then return 0; fi
    sleep 3
  done
  return 1
}

status() { "$cli" status 2>&1; }
has_version() { status | grep -q "VerrouDNS 0\.0\.1+$1 "; }
log_has() { grep -q "$1" "$update_log" 2>/dev/null; }
pending_shown() { status | grep -q "Mise à jour 0\.0\.1+3"; }
no_pending() { ! pending_shown; }
locked() { status | grep -q "1 verrouillé"; }
run_ok() { "$cli" "$@"; }
run_refused() { ! "$cli" "$@"; }
refused_not_newer() { "$cli" update build/release-v2 2>&1 | grep -q UPDATE_NOT_NEWER; }
no_jobs() { ! launchctl print system/com.verroudns.dev.daemon >/dev/null 2>&1; }
rolled_back() { has_version 3 && log_has "non validée"; }

line "builds"
dart="$(command -v dart)"
for n in 1 2 3; do
  mkdir -p "build/v$n"
  "$dart" compile exe daemon/bin/verroudns.dart -DVERROU_DEV=true "-DVERROU_BUILD=$n" \
    -o "build/v$n/verroudns-dev" >/dev/null || exit 1
done
for n in 2 3; do
  "$dart" run daemon/tool/release.dart sign --mode=dev --binary="build/v$n/verroudns-dev" \
    --build=$n --out="build/release-v$n" || exit 1
done
# A signed release that never confirms (it is not VerrouDNS).
"$dart" run daemon/tool/release.dart sign --mode=dev --binary=/usr/bin/true \
  --build=4 --out=build/release-v4 || exit 1

line "install build 1"
check "install" run_ok install
check "build 1 runs" wait_for 90 has_version 1

# A. No lock: applied at once.
check "A update to build 2 accepted" run_ok update build/release-v2
check "A build 2 runs" wait_for 120 has_version 2
check "A confirmed in update.log" wait_for 60 log_has "0.0.1+2 validée"

# B. Under a lock: waits for the delay (30 s in development builds).
check "B block added" run_ok block add --id upd --name Essai --domain example.org
check "B lock added" run_ok lock add upd --for 10m
check "B update to build 3 queued" run_ok update build/release-v3
check "B still build 2 right after" has_version 2
check "B pending shown in status" pending_shown

# C. Cancel, then queue again.
check "C cancel accepted" run_ok update --cancel
check "C nothing pending" no_pending
check "C second cancel refused" run_refused update --cancel
check "C queued again" run_ok update build/release-v3
check "B build 3 runs after the delay" wait_for 180 has_version 3
# The new engine answers a few seconds before it confirms its startup.
check "B build 3 confirmed" wait_for 60 log_has "0.0.1+3 validée"
check "B lock kept" locked

# D. Downgrade refused.
check "D downgrade refused" refused_not_newer

# E. Broken release: the guardian puts build 3 back after 2 min.
check "E broken build 4 queued" run_ok update build/release-v4
check "E build 3 back" wait_for 420 rolled_back
check "E lock kept after rollback" locked

# G. diagnose against the running engine (decision 019): its status and
# blocks, never the client token nor a blocked domain.
diag="$("$cli" diagnose 2>&1)"
diag_code=$?
token="$(tr -d '[:space:]' <"$data/client.token")"
diag_ok() { [ "$diag_code" = 0 ]; }
diag_has() { grep -q "$1" <<<"$diag"; }
diag_lacks() { ! grep -qF "$1" <<<"$diag"; }
check "G diagnose" diag_ok
check "G diagnose reads the engine" diag_has "VerrouDNS 0\.0\.1+3 "
check "G diagnose names the block" diag_has "Essai"
check "G no blocked domain in the report" diag_lacks "example.org"
check "G client token read" test -n "$token"
check "G no token in the report" diag_lacks "$token"

# F. Kill switch (development builds): uninstalls whatever the locks.
touch /tmp/verroudns-killswitch
check "F kill switch uninstalls" wait_for 120 no_jobs
rm -f /tmp/verroudns-killswitch
# The kill switch leaves the binary and the command link: the CLI removes
# them (checklist macos.md, G3), so the machine can run the next scenario.
"$cli" uninstall >/dev/null 2>&1
check "F binary and command link removed" \
  test ! -e /Library/PrivilegedHelperTools/verroudns-dev -a ! -L /usr/local/bin/verroudns-dev

line "--- update.log"
cat "$update_log" 2>/dev/null || cat "$data"-archive-*/logs/update.log 2>/dev/null | tail -20
line "failures: $failures"
[ "$failures" -eq 0 ]
