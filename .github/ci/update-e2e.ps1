# Locked update (decision 018), end to end on a disposable CI runner:
# install build 1, update without a lock, update under a lock (30 s delay in
# development builds), cancel, downgrade refused, broken release put back by
# the guardian, then the development kill switch (CLAUDE.md, rule 5).
#
# Runs only on a disposable GitHub-hosted runner. Never run it on a real
# machine: it installs VerrouDNS (DNS, firewall, services).
#
# Expects build\v1, build\release-v2, build\release-v3, build\release-v4
# (see the `update` job of e2e-windows.yml).
$ErrorActionPreference = 'Stop'
if (-not $env:GITHUB_ACTIONS) {
  Write-Error 'Refusing to run outside GitHub Actions.'
  exit 64
}

$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$cli = Join-Path $root 'build\v1\verroudns-dev.exe'
$data = 'C:\ProgramData\VerrouDNS-dev'
$updateLog = Join-Path $data 'logs\update.log'
$failures = 0

function Write-Line([string]$text) {
  # Write-Host: never part of a function's return value.
  Write-Host ('{0:HH:mm:ss} {1}' -f (Get-Date).ToUniversalTime(), $text)
}

function Invoke-V {
  # Refusals are written on stderr: not a script error (PowerShell 5.1).
  $ErrorActionPreference = 'Continue'
  $output = & $cli @args 2>&1 | ForEach-Object { "$_" } | Out-String
  return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $output.Trim() }
}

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

function Status { return (Invoke-V status).Text }

function Has-Version([string]$build) {
  return (Status) -match "VerrouDNS 0\.0\.1\+$build "
}

function Show-Log {
  if (Test-Path $updateLog) { Get-Content $updateLog -Encoding UTF8 }
}

try {
  Write-Line 'install build 1'
  & $cli install
  Check 'install' ($LASTEXITCODE -eq 0)
  Check 'build 1 runs' (Wait-For 'build 1' 90 { Has-Version '1' })

  # A. No lock: applied at once, the service restarts on the new binary.
  $r = Invoke-V update (Join-Path $root 'build\release-v2')
  Check 'A update to build 2 accepted' ($r.Code -eq 0) $r.Text
  Check 'A build 2 runs' (Wait-For 'build 2' 120 { Has-Version '2' })
  Check 'A confirmed in update.log' (Wait-For 'confirm 2' 60 {
    (Show-Log | Out-String) -match '0\.0\.1\+2 valid'
  })

  # B. Under a lock: waits for the delay (30 s in development builds).
  $r = Invoke-V block add --id upd --name Essai --domain example.org
  Check 'B block added' ($r.Code -eq 0) $r.Text
  $r = Invoke-V lock add upd --for 10m
  Check 'B lock added' ($r.Code -eq 0) $r.Text
  $r = Invoke-V update (Join-Path $root 'build\release-v3')
  Check 'B update to build 3 queued' ($r.Code -eq 0) $r.Text
  Write-Line $r.Text
  Check 'B still build 2 right after' (Has-Version '2')
  Check 'B pending shown in status' ((Status) -match 'Mise .+ jour 0\.0\.1\+3')

  # C. Cancel, then queue again.
  $r = Invoke-V update --cancel
  Check 'C cancel accepted' ($r.Code -eq 0) $r.Text
  Check 'C nothing pending' (-not ((Status) -match 'Mise .+ jour 0\.0\.1\+3'))
  $r = Invoke-V update --cancel
  Check 'C second cancel refused' ($r.Code -ne 0) $r.Text
  $r = Invoke-V update (Join-Path $root 'build\release-v3')
  Check 'C queued again' ($r.Code -eq 0) $r.Text
  Check 'B build 3 runs after the delay' (Wait-For 'build 3' 180 { Has-Version '3' })
  # The new engine answers a few seconds before it confirms its startup;
  # meanwhile another request is refused (UPDATE_IN_PROGRESS).
  Check 'B build 3 confirmed' (Wait-For 'confirm 3' 60 {
    (Show-Log | Out-String) -match '0\.0\.1\+3 valid'
  })
  Check 'B lock kept' ((Status) -match '1 verrouill')

  # D. Downgrade refused.
  $r = Invoke-V update (Join-Path $root 'build\release-v2')
  Check 'D downgrade refused' (($r.Code -ne 0) -and ($r.Text -match 'UPDATE_NOT_NEWER')) $r.Text

  # E. A signed release that never confirms: the guardian puts build 3
  # back after the validation window (2 min), lock intact.
  $r = Invoke-V update (Join-Path $root 'build\release-v4')
  Check 'E broken build 4 queued' ($r.Code -eq 0) $r.Text
  Check 'E build 3 back' (Wait-For 'rollback' 420 {
    (Has-Version '3') -and ((Show-Log | Out-String) -match 'non valid')
  })
  Check 'E lock kept after rollback' ((Status) -match '1 verrouill')

  # G. diagnose against the running engine (decision 019): its status and
  # blocks, never the client token nor a blocked domain.
  $r = Invoke-V diagnose
  Check 'G diagnose' ($r.Code -eq 0) $r.Text
  Check 'G diagnose reads the engine' ($r.Text -match 'VerrouDNS 0\.0\.1\+3 ')
  Check 'G diagnose names the block' ($r.Text -match 'Essai')
  Check 'G no blocked domain in the report' (-not ($r.Text -match 'example\.org'))
  $token = (Get-Content (Join-Path $data 'client.token') -Raw).Trim()
  Check 'G no token in the report' (($token.Length -gt 0) -and -not $r.Text.Contains($token))

  # F. Kill switch (development builds): uninstalls whatever the locks.
  New-Item -ItemType File -Force 'C:\VerrouDNS-dev-killswitch' | Out-Null
  Check 'F kill switch uninstalls' (Wait-For 'kill switch' 120 {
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
