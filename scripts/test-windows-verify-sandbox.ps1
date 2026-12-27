<#
.SYNOPSIS
Tests the Windows credential-free sandbox isolation boundary for PR Shepherd.

.DESCRIPTION
Verifies fail-closed behavior when sandbox prerequisites are missing and, with -Live on a provisioned
larklandia host, executes an isolation probe under pr-shepherd-sandbox proving:
  1. Cannot read $env:USERPROFILE\.config\gh\hosts.yml or $env:USERPROFILE\.ssh
  2. Cannot connect to external host 1.1.1.1:443
  3. Can write to its per-run TEMP/TMP directory
  4. Can read the WoW AddOns directory read-only
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [switch]$Live,

    [Parameter(Mandatory = $false)]
    [string]$SandboxUser = "pr-shepherd-sandbox",

    [Parameter(Mandatory = $false)]
    [string]$AddOnsPath = "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns",

    [Parameter(Mandatory = $false)]
    [string]$FirewallRuleName = "PR-Shepherd-Sandbox-Block-Outbound"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$runner = Join-Path $scriptDir "windows-verify-sandbox.ps1"
$dummySha = "0123456789abcdef0123456789abcdef01234567"

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw "FAIL: $Message"
    }
}

# 1. Reject unsupported repository name.
$out1 = & $runner -Repo "thelarklanlabs/other-repo" -HeadSha $dummySha 2>&1
Assert-True ($LASTEXITCODE -eq 2) "expected exit 2 for unsupported repo, got $LASTEXITCODE"
$j1 = ($out1 | Out-String) | ConvertFrom-Json
Assert-True ($j1.status -eq "sandbox_error") "expected sandbox_error for unsupported repo"
Write-Output "OK   allowlist unsupported repository rejected"

# 2. Fail closed when sandbox user does not exist.
$out2 = & $runner -Repo "thelarklanlabs/controller-bags" -HeadSha $dummySha -SandboxUser "nonexistent-pr-shepherd-user-xyz" 2>&1
Assert-True ($LASTEXITCODE -eq 2) "expected exit 2 for missing sandbox user, got $LASTEXITCODE"
$j2 = ($out2 | Out-String) | ConvertFrom-Json
Assert-True ($j2.status -eq "sandbox_error") "expected sandbox_error for missing sandbox user"
Write-Output "OK   fail-closed missing sandbox user rejected"

# 3. Fail closed when firewall rule is missing.
$out3 = & $runner -Repo "thelarklanlabs/controller-bags" -HeadSha $dummySha -SandboxUser $SandboxUser -FirewallRuleName "Nonexistent-PR-Shepherd-FW-Rule-XYZ" 2>&1
Assert-True ($LASTEXITCODE -eq 2) "expected exit 2 for missing firewall rule, got $LASTEXITCODE"
$j3 = ($out3 | Out-String) | ConvertFrom-Json
Assert-True ($j3.status -eq "sandbox_error") "expected sandbox_error for missing firewall rule"
Write-Output "OK   fail-closed missing firewall rule rejected"

if (-not $Live) {
    Write-Output "test-windows-verify-sandbox.ps1: static fail-closed checks passed (pass -Live on provisioned larklandia for live isolation probe)"
    exit 0
}

# 4. Live isolation probe under pr-shepherd-sandbox on provisioned larklandia.
$seedDir = Join-Path $env:TEMP ("pr-shepherd-win-seed-" + [Guid]::NewGuid().ToString("N"))
try {
    New-Item -ItemType Directory -Path $seedDir -Force | Out-Null
    & git init -q -b main $seedDir
    & git -C $seedDir config user.email "smoke@example.invalid"
    & git -C $seedDir config user.name "Smoke"
    Set-Content -LiteralPath (Join-Path $seedDir "probe.txt") -Value "ok" -Encoding UTF8
    & git -C $seedDir add probe.txt
    & git -C $seedDir commit -q -m "seed"
    $seedSha = (& git -C $seedDir rev-parse HEAD).Trim()

    $liveOut = & $runner -Repo "thelarklanlabs/controller-bags" -HeadSha $seedSha -RemoteUrl $seedDir -SandboxUser $SandboxUser -AddOnsPath $AddOnsPath -FirewallRuleName $FirewallRuleName -ProbeIsolation 2>&1
    Assert-True ($LASTEXITCODE -eq 0) "live isolation probe failed (exit $LASTEXITCODE): $liveOut"
    $jLive = ($liveOut | Out-String) | ConvertFrom-Json
    Assert-True ($jLive.status -eq "pass" -and $jLive.summary -like "*LIVE_WIN_ISOLATION_OK*") "unexpected live probe result: $liveOut"
    Write-Output "OK   live isolation probe verified credential, egress, tmp, and AddOns boundaries"
} finally {
    if (Test-Path -LiteralPath $seedDir) {
        Remove-Item -LiteralPath $seedDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
