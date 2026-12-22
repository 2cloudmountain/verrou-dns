#!/bin/bash
# Update from the delivered V1 on macOS: same scenario as
# update-from-main.ps1. Install the development build of `main` (state
# schema 1), lock a block, update to this branch (state schema 2) under the
# lock: the lock must survive, and the new lock options must work after.
# Ends with the development kill switch (CLAUDE.md, rule 5).
#
# Runs only on a disposable GitHub-hosted runner (the test VM was dropped on
# 2026-12-20, decision 021). Never on a real Mac: it installs VerrouDNS.
# Run as root, with MAIN_SRC set to a checkout of `main` (dependencies
# fetched):
#   sudo env PATH="$PATH" GITHUB_ACTIONS=true MAIN_SRC=main-src .github/ci/update-from-main.sh
set -u

if [ -z "${GITHUB_ACTIONS:-}" ]; then
  echo "Refusing to run outside GitHub Actions." >&2
  exit 64
fi
if [ "$(id -u)" != "0" ]; then
  echo "Run it with sudo." >&2
  exit 64
fi
if [ -z "${MAIN_SRC:-}" ] || [ ! -f "$MAIN_SRC/daemon/bin/verroudns.dart" ]; then
  echo "Set MAIN_SRC to a checkout of main." >&2
  exit 64
fi

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root" || exit 1
old="$root/build/main/verroudns-dev"
new="$root/build/new/verroudns-dev"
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

status() { "$old" status 2>&1; }
has_version() { status | grep -q "VerrouDNS 0\.0\.1+$1 "; }
log_has() { grep -q "$1" "$update_log" 2>/dev/null; }
locked() { status | grep -q "1 verrouillé"; }
old_ok() { "$old" "$@"; }
new_ok() { "$new" "$@"; }
new_shows() { "$new" block show "$1" 2>&1 | grep -q "$2"; }
removal_refused() {
  "$new" block update upd --remove-domain example.org 2>&1 | grep -q LOCK_FORBIDS_REMOVAL
}
no_marker() { [ ! -e "$marker" ]; }
plist_has_limit() { grep -q NumberOfFiles "$plist"; }
no_jobs() { ! launchctl print system/com.verroudns.dev.daemon >/dev/null 2>&1; }

# `fri=18:30-19:30`, local time, from 3 h from now.
later_range() {
  local start end day
  start=$(($(date +%s) + 3 * 3600))
  end=$((start + 3600))
  day=$(date -r "$start" +%a | tr '[:upper:]' '[:lower:]' | cut -c1-3)
  echo "$day=$(date -r "$start" +%H:%M)-$(date -r "$end" +%H:%M)"
}

line "builds"
dart="$(command -v dart)"
mkdir -p build/main build/new
(cd "$MAIN_SRC" && "$dart" compile exe daemon/bin/verroudns.dart -DVERROU_DEV=true \
  -DVERROU_BUILD=1 -o "$old" >/dev/null) || exit 1
"$dart" compile exe daemon/bin/verroudns.dart -DVERROU_DEV=true -DVERROU_BUILD=2 \
  -o "$new" >/dev/null || exit 1
"$dart" run daemon/tool/release.dart sign --mode=dev --binary="$new" --build=2 \
  --out=build/release-new || exit 1

line "install build 1 (main, state schema 1)"
check "install main" old_ok install
check "main runs" wait_for 90 has_version 1
check "block added on V1" old_ok block add --id upd --name Essai --domain example.org
check "lock added on V1" old_ok lock add upd --for 10m

# The owner's Mac on 2026-12-22: an `uninstalling` file left behind had
# stopped the guardians, so the plists kept the default limit of open files.
marker="$data/uninstalling"
plist=/Library/LaunchDaemons/com.verroudns.dev.daemon.plist
touch "$marker"
touch -t "$(date -v-1H +%Y%m%d%H%M)" "$marker"
/usr/libexec/PlistBuddy -c "Delete :SoftResourceLimits" "$plist"

check "update to this branch queued by V1" old_ok update build/release-new
check "build 2 runs after the delay" wait_for 240 has_version 2
check "build 2 confirmed" wait_for 90 log_has "0.0.1+2 validée"

check "stale uninstalling file deleted" wait_for 30 no_marker
check "plist repaired by the guardian" wait_for 30 plist_has_limit
check "engine raised its own limit" grep -q "Fichiers ouverts autorisés : 4096" "$data/logs/engine.log"

check "lock kept after the migration" locked
check "lock until a date (mode B) kept" new_shows upd "Verrou : verrouillé jusqu"
check "removal still refused" removal_refused

check "block with a time range added" new_ok block add --id creneaux --name Creneaux \
  --domain example.net --range "$(later_range)"
check "lock during the time ranges added" new_ok lock add creneaux --during-slots --freeze 2m
check "lock suspended outside its range" new_shows creneaux "Suspendu"
check "suspended lock removed" new_ok lock remove creneaux

# F. Kill switch (development builds): uninstalls whatever the locks.
touch /tmp/verroudns-killswitch
check "kill switch uninstalls" wait_for 120 no_jobs
rm -f /tmp/verroudns-killswitch
# The kill switch leaves the binary and the command link: the CLI removes
# them, so the machine can run the next scenario.
"$new" uninstall >/dev/null 2>&1

line "--- update.log"
cat "$update_log" 2>/dev/null
line "failures: $failures"
[ "$failures" -eq 0 ]
