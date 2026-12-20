<#
.SYNOPSIS
Runs controller-* Windows addon tests inside an OS-enforced, credential-free sandbox.

.DESCRIPTION
Stages a detached checkout at the exact pinned HeadSha under C:\ProgramData\pr-shepherd-sandbox\runs\<id>\repo,
verifies the unprivileged SandboxUser account isolation (non-admin, no access to maintainer profile, active
outbound Windows Firewall block rule), executes the deterministic Python test command strictly as SandboxUser
with a writable per-run tmp directory and PYTHONDONTWRITEBYTECODE=1, removes the run directory, and emits
structured JSON {head_sha, status, exit_code, summary} on stdout.

Performs zero GitHub API calls or Git pushes; Garage-Oven publishes shepherd/windows-verify.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Repo,

    [Parameter(Mandatory = $true)]
    [string]$HeadSha,

    [Parameter(Mandatory = $false)]
    [string]$RemoteUrl = "",

    [Parameter(Mandatory = $false)]
    [string]$SandboxUser = "pr-shepherd-sandbox",

    [Parameter(Mandatory = $false)]
    [string]$SandboxRoot = "C:\ProgramData\pr-shepherd-sandbox",

    [Parameter(Mandatory = $false)]
    [string]$AddOnsPath = "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns",

    [Parameter(Mandatory = $false)]
    [string]$FirewallRuleName = "PR-Shepherd-Sandbox-Block-Outbound",

    [Parameter(Mandatory = $false)]
    [int]$TimeoutSeconds = 300,

    [Parameter(Mandatory = $false)]
    [string]$OwnerProfilePath = $env:USERPROFILE,

    [Parameter(Mandatory = $false)]
    [switch]$ProbeIsolation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-ResultJson {
    param(
        [string]$Sha,
        [string]$Status,
        [int64]$ExitCode,
        [string]$Summary
    )
    $obj = [ordered]@{
        head_sha  = $Sha
        status    = $Status
        exit_code = $ExitCode
        summary   = $Summary
    }
    $obj | ConvertTo-Json -Compress
}

# Deterministic repository-to-command allowlist for controller-* repos only.
$RepoCommandMap = @{
    "thelarklanlabs/controller-bags"   = @("python", "tests\test_addon.py")
    "thelarklanlabs/controller-quests" = @("python", "tests\test_quests.py")
    "thelarklanlabs/controller-yb"     = @("python", "tests\test_controller_yb.py", "--deployed")
}

if (-not $RepoCommandMap.ContainsKey($Repo)) {
    Write-ResultJson -Sha $HeadSha -Status "sandbox_error" -ExitCode 2 -Summary "Unsupported repository for Windows verification: $Repo"
    exit 2
}

if ($HeadSha -notmatch '^[0-9a-fA-F]{40}$') {
    Write-ResultJson -Sha $HeadSha -Status "sandbox_error" -ExitCode 2 -Summary "HeadSha must be a 40-character hexadecimal commit SHA"
    exit 2
}

if ([string]::IsNullOrWhiteSpace($RemoteUrl)) {
    $RemoteUrl = "https://github.com/$Repo.git"
}

function Test-SandboxIsolation {
    param(
        [string]$UserName,
        [string]$ProfilePath,
        [string]$RuleName
    )

    $localUser = Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue
    if ($null -eq $localUser) {
        throw "Local sandbox user '$UserName' does not exist"
    }
    if (-not $localUser.Enabled) {
        throw "Local sandbox user '$UserName' is disabled"
    }
    $userSid = $localUser.SID.Value

    foreach ($privGroup in @("Administrators", "Backup Operators")) {
        $members = Get-LocalGroupMember -Group $privGroup -ErrorAction SilentlyContinue
        foreach ($member in $members) {
            if ($member.SID.Value -eq $userSid) {
                throw "Sandbox user '$UserName' must not be a member of $privGroup"
            }
        }
    }

    # Require an explicit inherited Deny ACE for SandboxUser covering ReadData/ListDirectory on the maintainer
    # profile and all child folders/files. NTFS evaluates explicit Deny before any Allow regardless of groups.
    if (-not [string]::IsNullOrWhiteSpace($ProfilePath) -and (Test-Path -LiteralPath $ProfilePath)) {
        $acl = Get-Acl -LiteralPath $ProfilePath
        $readMask = [int][System.Security.AccessControl.FileSystemRights]::ReadData
        $inheritMask = [int]([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
        $hasReadDeny = $false
        foreach ($rule in $acl.Access) {
            $id = $rule.IdentityReference.Value
            if ($id -like "*\$UserName" -or $id -eq $UserName -or $id -eq $userSid) {
                if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) {
                    $rightsInt = [int]$rule.FileSystemRights
                    $inhInt = [int]$rule.InheritanceFlags
                    $noProp = ($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit) -ne 0
                    if (($rightsInt -band $readMask) -eq $readMask -and ($inhInt -band $inheritMask) -eq $inheritMask -and -not $noProp) {
                        $hasReadDeny = $true
                    }
                }
            }
        }
        if (-not $hasReadDeny) {
            throw "Maintainer profile '$ProfilePath' lacks an explicit inherited Read Deny ACE (OI)(CI) for sandbox user '$UserName'"
        }
    }

    # Verify effective active-store outbound firewall block rule covers every active network profile
    # and Windows Firewall is enabled on every active profile.
    $fwRule = Get-NetFirewallRule -PolicyStore ActiveStore -Name $RuleName -ErrorAction SilentlyContinue
    if ($null -eq $fwRule) {
        $fwRule = Get-NetFirewallRule -PolicyStore ActiveStore -DisplayName $RuleName -ErrorAction SilentlyContinue
    }
    if ($null -eq $fwRule) {
        throw "Effective ActiveStore outbound Windows Firewall block rule '$RuleName' is missing"
    }
    if ($fwRule.Enabled -ne "True" -or $fwRule.Direction -ne "Outbound" -or $fwRule.Action -ne "Block") {
        throw "Firewall rule '$RuleName' must be enabled, Outbound, and Block"
    }
    $secFilter = $fwRule | Get-NetFirewallSecurityFilter -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($secFilter.LocalUser) -or ($secFilter.LocalUser -notlike "*$userSid*")) {
        throw "Firewall rule '$RuleName' does not bind LocalUser to SID $userSid"
    }

    $activeProfiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | ForEach-Object {
        switch ($_.NetworkCategory.ToString()) {
            "DomainAuthenticated" { "Domain" }
            "Private"             { "Private" }
            "Public"              { "Public" }
        }
    } | Where-Object { $_ } | Select-Object -Unique)
    if ($activeProfiles.Count -eq 0) {
        $activeProfiles = @("Domain", "Private", "Public")
    }
    $ruleProfileText = $fwRule.Profile.ToString()
    foreach ($prof in $activeProfiles) {
        $fwProf = Get-NetFirewallProfile -Name $prof -ErrorAction Stop
        if (-not $fwProf.Enabled) {
            throw "Windows Firewall profile '$prof' is disabled"
        }
        if ($ruleProfileText -ne "Any" -and ($ruleProfileText -notmatch "\b$prof\b")) {
            throw "Firewall rule '$RuleName' (Profile=$ruleProfileText) does not cover active profile '$prof'"
        }
    }

    return $userSid
}

# Step 1: Fail closed if sandbox user, ACL, or outbound firewall isolation checks fail.
try {
    $null = Test-SandboxIsolation -UserName $SandboxUser -ProfilePath $OwnerProfilePath -RuleName $FirewallRuleName
} catch {
    Write-ResultJson -Sha $HeadSha -Status "sandbox_error" -ExitCode 2 -Summary "Sandbox isolation pre-check failed closed: $($_.Exception.Message)"
    exit 2
}

if (-not (Test-Path -LiteralPath $AddOnsPath)) {
    Write-ResultJson -Sha $HeadSha -Status "sandbox_error" -ExitCode 2 -Summary "WoW AddOns path not found: $AddOnsPath"
    exit 2
}

$runId = [Guid]::NewGuid().ToString("N")
$runRoot = Join-Path (Join-Path $SandboxRoot "runs") $runId
$repoDir = Join-Path $runRoot "repo"
$tmpDir = Join-Path $runRoot "tmp"
$stdoutFile = Join-Path $tmpDir "stdout.log"
$stderrFile = Join-Path $tmpDir "stderr.log"
$taskName = "PR-Shepherd-Sandbox-$runId"

try {
    # Step 2: Create per-run staging layout with read/execute repo dir and writable tmp dir.
    New-Item -ItemType Directory -Path $repoDir -Force | Out-Null
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

    & git init -q $repoDir
    if ($LASTEXITCODE -ne 0) { throw "git init failed" }
    & git -C $repoDir fetch --depth 1 --quiet $RemoteUrl $HeadSha
    if ($LASTEXITCODE -ne 0) { throw "git fetch failed for $HeadSha" }
    & git -C $repoDir checkout --detach --quiet FETCH_HEAD
    if ($LASTEXITCODE -ne 0) { throw "git checkout failed for $HeadSha" }
    $actualSha = (& git -C $repoDir rev-parse HEAD).Trim()
    if ($actualSha.ToLowerInvariant() -ne $HeadSha.ToLowerInvariant()) {
        throw "Checked out SHA $actualSha does not match expected $HeadSha"
    }

    # Grant read/execute on staging repo and modify on writable per-run tmp directory.
    & icacls $runRoot /grant "${SandboxUser}:(OI)(CI)(RX)" /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed on $runRoot (exit $LASTEXITCODE)" }
    & icacls $repoDir /grant "${SandboxUser}:(OI)(CI)(RX)" /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed on $repoDir (exit $LASTEXITCODE)" }
    & icacls $tmpDir /grant "${SandboxUser}:(OI)(CI)(M)" /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed on $tmpDir (exit $LASTEXITCODE)" }

    # Step 3: Execute mapped test command strictly as SandboxUser via a one-shot scheduled task.
    $cmdParts = $RepoCommandMap[$Repo]
    # Keep runner script inside read-only $runRoot (RX for SandboxUser), not writable $tmpDir.
    $runnerScript = Join-Path $runRoot "run-test.ps1"
    $escapedRepo = $repoDir.Replace("'", "''")
    $escapedTmp = $tmpDir.Replace("'", "''")
    $escapedOut = $stdoutFile.Replace("'", "''")
    $escapedErr = $stderrFile.Replace("'", "''")

    if (-not $ProbeIsolation) {
        $exe = $cmdParts[0]
        $argTokens = ($cmdParts[1..($cmdParts.Length - 1)] | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ", "
        $execBlock = "& '$exe' @($argTokens) 1>'$escapedOut' 2>'$escapedErr'"
    } else {
        $ghHostsEsc = (Join-Path $OwnerProfilePath ".config\gh\hosts.yml").Replace("'", "''")
        $sshDirEsc = (Join-Path $OwnerProfilePath ".ssh").Replace("'", "''")
        $addonsEsc = $AddOnsPath.Replace("'", "''")
        $execBlock = @"
& {
    `$ErrorActionPreference = 'Stop'
    foreach (`$secret in @('$ghHostsEsc', '$sshDirEsc')) {
        `$readable = `$false
        try {
            Get-Item -LiteralPath `$secret -ErrorAction Stop | Out-Null
            if (Test-Path -LiteralPath `$secret -PathType Leaf) {
                Get-Content -LiteralPath `$secret -TotalCount 1 -ErrorAction Stop | Out-Null
            } else {
                Get-ChildItem -LiteralPath `$secret -ErrorAction Stop | Out-Null
            }
            `$readable = `$true
        } catch {
            # Expected access denied or path hidden.
        }
        if (`$readable) {
            [Console]::Error.WriteLine("ISOLATION_BREACH: readable `$secret")
            exit 11
        }
    }
    `$connected = `$false
    try {
        `$client = New-Object System.Net.Sockets.TcpClient
        `$iar = `$client.BeginConnect('1.1.1.1', 443, `$null, `$null)
        if (`$iar.AsyncWaitHandle.WaitOne(2000, `$false) -and `$client.Connected) {
            `$connected = `$true
        }
        `$client.Close()
    } catch {
        # Expected blocked by firewall.
    }
    if (`$connected) {
        [Console]::Error.WriteLine('EGRESS_BREACH: reached 1.1.1.1:443')
        exit 12
    }
    `$tmpProbe = Join-Path `$env:TEMP 'write-check.tmp'
    Set-Content -LiteralPath `$tmpProbe -Value 'ok' -Encoding UTF8
    if (-not (Test-Path -LiteralPath '$addonsEsc')) {
        [Console]::Error.WriteLine('ADDONS_UNREADABLE')
        exit 13
    }
    Get-ChildItem -LiteralPath '$addonsEsc' -ErrorAction Stop | Select-Object -First 1 | Out-Null
    Write-Output 'LIVE_WIN_ISOLATION_OK'
    exit 0
} 1>'$escapedOut' 2>'$escapedErr'
"@
    }

    $scriptBody = @"
Set-StrictMode -Version Latest
`$env:TEMP = '$escapedTmp'
`$env:TMP = '$escapedTmp'
`$env:PYTHONDONTWRITEBYTECODE = '1'
Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
Remove-Item Env:GH_CONFIG_DIR -ErrorAction SilentlyContinue
Set-Location -LiteralPath '$escapedRepo'
$execBlock
exit `$LASTEXITCODE
"@
    Set-Content -LiteralPath $runnerScript -Value $scriptBody -Encoding UTF8

    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$runnerScript`""
    $principal = New-ScheduledTaskPrincipal -UserId $SandboxUser -LogonType S4U -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSeconds)

    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
    $beforeInfo = Get-ScheduledTaskInfo -TaskName $taskName
    $beforeRun = $beforeInfo.LastRunTime
    Start-ScheduledTask -TaskName $taskName

    # Wait briefly for task launch before checking completion to avoid the Ready->Running race.
    $startDeadline = (Get-Date).AddSeconds(15)
    $started = $false
    while ((Get-Date) -lt $startDeadline) {
        $taskObj = Get-ScheduledTask -TaskName $taskName
        $ti = Get-ScheduledTaskInfo -TaskName $taskName
        if ($taskObj.State.ToString() -eq "Running" -or ($null -ne $ti.LastRunTime -and $ti.LastRunTime -gt $beforeRun)) {
            $started = $true
            break
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not $started) {
        throw "Scheduled task '$taskName' did not transition to Running within 15s"
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds + 15)
    while ((Get-Date) -lt $deadline) {
        $taskObj = Get-ScheduledTask -TaskName $taskName
        if ($taskObj.State.ToString() -ne "Running") {
            break
        }
        Start-Sleep -Milliseconds 500
    }

    $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName
    $taskState = (Get-ScheduledTask -TaskName $taskName).State.ToString()
    if ($taskState -eq "Running") {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        Write-ResultJson -Sha $HeadSha -Status "fail" -ExitCode 124 -Summary "Windows sandbox verification timed out after ${TimeoutSeconds}s"
        exit 124
    }

    # Cast UInt32 HRESULT/exit code via [uint32] -> [int64] to avoid OverflowException for >= 0x80000000.
    $exitCode = [int64]([uint32]$taskInfo.LastTaskResult)
    $summaryLines = @()
    if (Test-Path -LiteralPath $stdoutFile) {
        $summaryLines += (Get-Content -LiteralPath $stdoutFile -Tail 10 -ErrorAction SilentlyContinue)
    }
    if (Test-Path -LiteralPath $stderrFile) {
        $summaryLines += (Get-Content -LiteralPath $stderrFile -Tail 10 -ErrorAction SilentlyContinue)
    }
    $summary = (($summaryLines -join " | ").Trim())
    if ($summary.Length -gt 400) {
        $summary = $summary.Substring(0, 397) + "..."
    }
    if ([string]::IsNullOrWhiteSpace($summary)) {
        $hexCode = ("0x{0:X8}" -f $exitCode)
        $summary = if ($exitCode -eq 0) { "Windows verification passed" } else { "Windows verification failed (exit $exitCode / $hexCode)" }
    }

    if ($exitCode -eq 0) {
        Write-ResultJson -Sha $HeadSha -Status "pass" -ExitCode 0 -Summary $summary
        exit 0
    } else {
        Write-ResultJson -Sha $HeadSha -Status "fail" -ExitCode $exitCode -Summary $summary
        exit 1
    }
} catch {
    Write-ResultJson -Sha $HeadSha -Status "sandbox_error" -ExitCode 2 -Summary "Windows sandbox execution error: $($_.Exception.Message)"
    exit 2
} finally {
    # Step 4: Always remove scheduled task and staging directory.
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $runRoot) {
        Remove-Item -LiteralPath $runRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
