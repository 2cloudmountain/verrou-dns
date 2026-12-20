# Update from the delivered V1 (decision 018, lock options M12): install the
# development build of `main` (state schema 1), lock a block, then update to
# this branch (state schema 2) under the lock. The lock must survive the
# migration, and the new lock options must work afterwards. Ends with the
# development kill switch (CLAUDE.md, rule 5).
#
# Runs only on a disposable GitHub-hosted runner. Never run it on a real
# machine: it installs VerrouDNS (DNS, firewall, services).
#
# Expects build\main (build 1 of `main`, with WinSW), build\new (this
# branch's CLI) and build\release-new (this branch, build 2, signed): see
# the `update-from-main` job of e2e-windows.yml.
$ErrorActionPreference = 'Stop'
if (-not $env:GITHUB_ACTIONS) {
  Write-Error 'Refusing to run outside GitHub Actions.'
  exit 64
}

$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$oldCli = Join-Path $root 'build\main\verroudns-dev.exe'
$newCli = Join-Path $root 'build\new\verroudns-dev.exe'
$data = 'C:\ProgramData\VerrouDNS-dev'
$updateLog = Join-Path $data 'logs\update.log'
$failures = 0

function Write-Line([string]$text) {
  Write-Host ('{0:HH:mm:ss} {1}' -f (Get-Date).ToUniversalTime(), $text)
}

function Invoke-Cli([string]$cli, [string[]]$arguments) {
  $ErrorActionPreference = 'Continue'
  $output = & $cli @arguments 2>&1 | ForEach-Object { "$_" } | Out-String
  return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $output.Trim() }
}

function Old { return Invoke-Cli $oldCli $args }
function New { return Invoke-Cli $newCli $args }

function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) {
    Write-Line "OK    $name"
  } else {
    $script:failures++
    Write-Line "FAIL  $name $detail"
  }
}

function Wait-For([string]$what, [int]$seconds, [scriptblock]$condition) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    try { if (& $condition) { return $true } } catch { }
    Start-Sleep -Seconds 3
  }
  Write-Line "timeout: $what"
  return $false
}

function Status { return (Old status).Text }

function Has-Version([string]$build) {
  return (Status) -match "VerrouDNS 0\.0\.1\+$build "
}

function Show-Log {
  if (Test-Path $updateLog) { Get-Content $updateLog -Encoding UTF8 }
}

# `fri=18:30-19:30`, local time, for $minutes from $start.
function Range([datetime]$start, [int]$minutes) {
  $days = @('sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat')
  $end = $start.AddMinutes($minutes)
  return '{0}={1:HH\:mm}-{2:HH\:mm}' -f $days[[int]$start.DayOfWeek], $start, $end
}

try {
  Write-Line 'install build 1 (main, state schema 1)'
  & $oldCli install
  Check 'install main' ($LASTEXITCODE -eq 0)
  Check 'main runs' (Wait-For 'build 1' 90 { Has-Version '1' })

  $r = Old block add --id upd --name Essai --domain example.org
  Check 'block added on V1' ($r.Code -eq 0) $r.Text
  $r = Old lock add upd --for 10m
  Check 'lock added on V1' ($r.Code -eq 0) $r.Text

  # Under the lock: queued, applied after the delay (30 s in dev builds).
  $r = Old update (Join-Path $root 'build\release-new')
  Check 'update to this branch queued by V1' ($r.Code -eq 0) $r.Text
  Write-Line $r.Text
  Check 'build 2 runs after the delay' (Wait-For 'build 2' 240 { Has-Version '2' })
  Check 'build 2 confirmed' (Wait-For 'confirm 2' 90 {
    (Show-Log | Out-String) -match '0\.0\.1\+2 valid'
  })

  # The lock of V1 survived the migration (schema 1 to 2).
  Check 'lock kept after the migration' ((Status) -match '1 verrouill')
  $r = New block show upd
  Check 'block shown by the new CLI' ($r.Code -eq 0) $r.Text
  Check 'lock until a date (mode B) kept' ($r.Text -match 'Verrou : verrouill.+ jusqu') $r.Text
  $r = New block update upd --remove-domain example.org
  Check 'removal still refused' (($r.Code -ne 0) -and ($r.Text -match 'LOCK_FORBIDS_REMOVAL')) $r.Text

  # The new options work on the migrated state.
  $later = Range (Get-Date).AddHours(3) 60
  $r = New block add --id creneaux --name Creneaux --domain example.net --range $later
  Check 'block with a time range added' ($r.Code -eq 0) $r.Text
  $r = New lock add creneaux --during-slots --freeze 2m
  Check 'lock during the time ranges added' ($r.Code -eq 0) $r.Text
  $r = New block show creneaux
  Check 'lock suspended outside its range' ($r.Text -match 'Suspendu') $r.Text
  $r = New lock remove creneaux
  Check 'suspended lock removed' ($r.Code -eq 0) $r.Text

  # Kill switch (development builds): uninstalls whatever the locks.
  New-Item -ItemType File -Force 'C:\VerrouDNS-dev-killswitch' | Out-Null
  Check 'kill switch uninstalls' (Wait-For 'kill switch' 120 {
    -not (Get-Service -Name 'VerrouDNS-dev*' -ErrorAction SilentlyContinue)
  })
} finally {
  Write-Line '--- update.log'
  Show-Log
  Write-Line '--- status'
  Status
  Remove-Item 'C:\VerrouDNS-dev-killswitch' -ErrorAction SilentlyContinue
}

Write-Line "failures: $failures"
if ($failures -gt 0) { exit 1 }
exit 0
