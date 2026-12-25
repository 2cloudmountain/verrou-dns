# Update from the delivered V1 under a lock (decisions 018 and 024): install
# the development build of `main` (NextDNS), lock a block, then update to this
# branch (local filter) twice:
#   1. Cloudflare and Google unreachable: not confirmed, the guardian puts
#      `main` back, with its NextDNS files untouched;
#   2. reachable: confirmed, lock kept, NextDNS files erased.
# Ends with the development kill switch (CLAUDE.md, rule 5). Needs
# NEXTDNS_API_KEY for the version of `main`.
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

if (-not $env:NEXTDNS_API_KEY) {
  Write-Error 'NEXTDNS_API_KEY is missing: main cannot be configured.'
  exit 64
}
$key = $env:NEXTDNS_API_KEY
Remove-Item Env:NEXTDNS_API_KEY # only `setup` gets it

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

# The DNS servers of the new version; the one of `main` uses NextDNS.
$cutRule = 'verrou-essai-coupure'
function Restore-Servers {
  Remove-NetFirewallRule -Name $cutRule -ErrorAction SilentlyContinue
}

# The data folder is closed to administrators: a SYSTEM task lists the
# NextDNS files, with the hash of the key.
function Get-NextDnsFiles {
  $out = 'C:\Windows\Temp\verrou-nextdns.txt'
  $probe = 'C:\Windows\Temp\verrou-nextdns.ps1'
  Remove-Item $out -ErrorAction SilentlyContinue
  @"
`$r = foreach (`$n in 'api_key', 'api_key.dpapi', 'profile.json', 'bootstrap.json') {
  `$p = Join-Path '$data' `$n
  if (Test-Path `$p) { "`$n " + (Get-FileHash `$p).Hash }
}
Set-Content '$out' (@('ok') + `$r)
"@ | Set-Content $probe -Encoding UTF8
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File $probe"
  Register-ScheduledTask 'verrou-nextdns' -Action $action -User 'SYSTEM' -Force | Out-Null
  Start-ScheduledTask 'verrou-nextdns'
  $null = Wait-For 'SYSTEM task' 30 { (Get-Content $out -ErrorAction Stop) -contains 'ok' }
  Unregister-ScheduledTask 'verrou-nextdns' -Confirm:$false
  return @(Get-Content $out -ErrorAction SilentlyContinue | Where-Object { $_ })
}

function Get-KeyLine($files) { return ($files | Where-Object { $_ -like 'api_key*' }) -join ';' }

# NXDOMAIN, or the first address.
function Resolve-Local([string]$name) {
  try {
    $a = Resolve-DnsName $name -Type A -Server 127.0.0.1 -DnsOnly -NoHostsFile -ErrorAction Stop
    return "$(($a | Where-Object { $_.IPAddress } | Select-Object -First 1).IPAddress)"
  } catch {
    if ($_.FullyQualifiedErrorId -match 'DNS_ERROR_RCODE_NAME_ERROR') { return 'NXDOMAIN' }
    return "error: $_"
  }
}
function Test-Blocked([string]$name) { return (Resolve-Local $name) -eq 'NXDOMAIN' }
function Test-Resolved([string]$name) { return (Resolve-Local $name) -match '^\d+\.' }

try {
  Write-Line 'install build 1 (main, state schema 1)'
  & $oldCli install
  Check 'install main' ($LASTEXITCODE -eq 0)
  Check 'main runs' (Wait-For 'build 1' 90 { Has-Version '1' })

  $env:NEXTDNS_API_KEY = $key
  $r = Old setup
  Remove-Item Env:NEXTDNS_API_KEY
  Check 'main configured with NextDNS' ($r.Code -eq 0) $r.Text
  Check 'main has its profile' (Wait-For 'profile' 60 {
    (Status) -match 'Profil NextDNS : (?!aucun)'
  })
  $before = Get-NextDnsFiles
  Check 'key and profile on disk' (("$before" -match 'api_key') -and ("$before" -match 'profile\.json')) "$before"

  $r = Old block add --id upd --name Essai --domain example.org
  Check 'block added on V1' ($r.Code -eq 0) $r.Text
  $r = Old lock add upd --for 10m
  Check 'lock added on V1' ($r.Code -eq 0) $r.Text

  # 1. The new version cannot reach its servers.
  New-NetFirewallRule -Name $cutRule -DisplayName $cutRule -Direction Outbound `
    -Action Block -RemoteAddress 1.1.1.1, 1.0.0.1, 8.8.8.8, 8.8.4.4 | Out-Null
  $r = Old update (Join-Path $root 'build\release-new')
  Check 'update queued (will fail)' ($r.Code -eq 0) $r.Text
  Check 'build 2 runs without its servers' (Wait-For 'build 2' 90 { Has-Version '2' })
  Check 'guardian puts main back' (Wait-For 'rollback' 210 {
    (Show-Log | Out-String) -match 'remise par le gardien'
  })
  Check 'main runs again' (Wait-For 'build 1' 60 { Has-Version '1' })
  Check 'build 2 never confirmed' (-not ((Show-Log | Out-String) -match '0\.0\.1\+2 valid'))
  $after = Get-NextDnsFiles
  Check 'NextDNS files kept' ("$after" -match 'profile\.json') "$after"
  Check 'NextDNS key unchanged' ((Get-KeyLine $before) -and ((Get-KeyLine $after) -eq (Get-KeyLine $before)))
  Check 'main still configured' ((Status) -match 'Profil NextDNS : (?!aucun)')
  Check 'lock kept after the rollback' ((Status) -match '1 verrouill')
  Check 'locked domain still blocked' (Wait-For 'block' 30 {
    # NextDNS answers 0.0.0.0 for a blocked name.
    (Resolve-Local 'example.org') -in 'NXDOMAIN', '0.0.0.0'
  })
  Check 'main resolves again' (Wait-For 'resolve' 60 { Test-Resolved 'example.com' })
  Restore-Servers

  # 2. The same update, for good. Under the lock: queued, applied after the delay (30 s in dev builds).
  $r = Old update (Join-Path $root 'build\release-new')
  Check 'update to this branch queued by V1' ($r.Code -eq 0) $r.Text
  Write-Line $r.Text
  Check 'build 2 runs after the delay' (Wait-For 'build 2' 240 { Has-Version '2' })
  Check 'build 2 confirmed' (Wait-For 'confirm 2' 90 {
    (Show-Log | Out-String) -match '0\.0\.1\+2 valid'
  })

  Check 'NextDNS files erased' (Wait-For 'erase' 30 { "$(Get-NextDnsFiles)" -eq 'ok' })
  Check 'locked domain blocked by the new version' (Wait-For 'block' 30 { Test-Blocked 'example.org' })
  Check 'new version resolves' (Wait-For 'resolve' 30 { Test-Resolved 'example.com' })
  Check 'anti-bypass list in use' (Wait-For 'list' 60 { Test-Blocked 'nordvpn.com' })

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
  Restore-Servers
  Write-Line '--- update.log'
  Show-Log
  Write-Line '--- status'
  Status
  Remove-Item 'C:\VerrouDNS-dev-killswitch' -ErrorAction SilentlyContinue
}

Write-Line "failures: $failures"
if ($failures -gt 0) { exit 1 }
exit 0
