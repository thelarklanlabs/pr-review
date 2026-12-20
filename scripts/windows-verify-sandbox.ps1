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

    # Fail closed on privileged group checks using well-known SIDs (Administrators, Backup Operators).
    foreach ($priv in @(
        @{ Name = "Administrators"; Sid = "S-1-5-32-544"; Required = $true },
        @{ Name = "Backup Operators"; Sid = "S-1-5-32-551"; Required = $false }
    )) {
        $groupObj = $null
        try {
            $groupObj = Get-LocalGroup -SID $priv.Sid -ErrorAction Stop
        } catch [Microsoft.PowerShell.Commands.GroupNotFoundException] {
            if ($priv.Required) {
                throw "Required privileged group '$($priv.Name)' ($($priv.Sid)) could not be resolved"
            }
            continue
        }
        $members = Get-LocalGroupMember -SID $groupObj.SID -ErrorAction Stop
        foreach ($member in $members) {
            if ($member.SID.Value -eq $userSid) {
                throw "Sandbox user '$UserName' must not be a member of $($priv.Name)"
            }
        }
    }

    # Require an explicit inherited Deny ACE for SandboxUser covering ReadData/ListDirectory on the maintainer
    # profile (this folder, subfolders, and files — rejecting NoPropagateInherit and InheritOnly), and verify
    # sensitive child directories do not break inheritance or grant explicit Allow overrides.
    if (-not [string]::IsNullOrWhiteSpace($ProfilePath) -and (Test-Path -LiteralPath $ProfilePath)) {
        $readMask = [int][System.Security.AccessControl.FileSystemRights]::ReadData
        $inheritMask = [int]([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)

        $testExplicitReadDeny = {
            param($AclObj, [bool]$RequireInheritAll)
            foreach ($rule in $AclObj.Access) {
                $id = $rule.IdentityReference.Value
                if ($id -like "*\$UserName" -or $id -eq $UserName -or $id -eq $userSid) {
                    if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny -and -not $rule.IsInherited) {
                        $rightsInt = [int]$rule.FileSystemRights
                        if (($rightsInt -band $readMask) -ne $readMask) { continue }
                        if ($RequireInheritAll) {
                            $inhInt = [int]$rule.InheritanceFlags
                            $propNone = ($rule.PropagationFlags -eq [System.Security.AccessControl.PropagationFlags]::None)
                            if (($inhInt -band $inheritMask) -eq $inheritMask -and $propNone) {
                                return $true
                            }
                        } else {
                            $inheritOnly = ($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0
                            if (-not $inheritOnly) {
                                return $true
                            }
                        }
                    }
                }
            }
            return $false
        }

        $acl = Get-Acl -LiteralPath $ProfilePath
        if (-not (& $testExplicitReadDeny $acl $true)) {
            throw "Maintainer profile '$ProfilePath' lacks an explicit inherited Read Deny ACE (OI)(CI) applying to this folder and children for '$UserName'"
        }

        $sensitiveSubdirs = @(
            ".config", ".config\gh", ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".codex", ".claude", ".gemini"
        )
        foreach ($rel in $sensitiveSubdirs) {
            $subPath = Join-Path $ProfilePath $rel
            if (-not (Test-Path -LiteralPath $subPath)) { continue }
            $subAcl = Get-Acl -LiteralPath $subPath
            if (& $testExplicitReadDeny $subAcl $false) {
                continue
            }
            if ($subAcl.AreAccessRulesProtected) {
                throw "Sensitive directory '$subPath' has protected inheritance without an explicit Read Deny ACE for '$UserName'"
            }
            foreach ($rule in $subAcl.Access) {
                if ($rule.IsInherited) { continue }
                if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
                $id = $rule.IdentityReference.Value
                if (
                    $id -like "*\$UserName" -or $id -eq $UserName -or $id -eq $userSid -or
                    $id -eq "BUILTIN\Users" -or $id -eq "Everyone" -or $id -eq "NT AUTHORITY\Authenticated Users"
                ) {
                    throw "Sensitive directory '$subPath' has an explicit Allow ACE for '$id' that overrides inherited Deny"
                }
            }
        }
    }

    # Verify effective active-store outbound firewall block rule covers every active network profile,
    # Windows Firewall is explicitly enabled on every active profile, and no filter narrows the block.
    $fwRule = Get-NetFirewallRule -PolicyStore ActiveStore -Name $RuleName -ErrorAction SilentlyContinue
    if ($null -eq $fwRule) {
        $fwRule = Get-NetFirewallRule -PolicyStore ActiveStore -DisplayName $RuleName -ErrorAction SilentlyContinue
    }
    if ($null -eq $fwRule) {
        throw "Effective ActiveStore outbound Windows Firewall block rule '$RuleName' is missing"
    }
    if ($fwRule.Enabled.ToString() -ne "True" -or $fwRule.Direction.ToString() -ne "Outbound" -or $fwRule.Action.ToString() -ne "Block") {
        throw "Firewall rule '$RuleName' must be enabled, Outbound, and Block"
    }
    $secFilter = $fwRule | Get-NetFirewallSecurityFilter -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($secFilter.LocalUser) -or ($secFilter.LocalUser -notlike "*$userSid*")) {
        throw "Firewall rule '$RuleName' does not bind LocalUser to SID $userSid"
    }

    $appFilter = $fwRule | Get-NetFirewallApplicationFilter -ErrorAction Stop
    if (-not [string]::IsNullOrWhiteSpace($appFilter.Program) -and $appFilter.Program.ToString() -ne "Any") {
        throw "Firewall rule '$RuleName' must apply to Program=Any (got $($appFilter.Program))"
    }
    $addrFilter = $fwRule | Get-NetFirewallAddressFilter -ErrorAction Stop
    if (($addrFilter.LocalAddress -join ",") -ne "Any" -or ($addrFilter.RemoteAddress -join ",") -ne "Any") {
        throw "Firewall rule '$RuleName' must apply to LocalAddress=Any and RemoteAddress=Any"
    }
    $portFilter = $fwRule | Get-NetFirewallPortFilter -ErrorAction Stop
    if ($portFilter.Protocol.ToString() -ne "Any" -or ($portFilter.LocalPort -join ",") -ne "Any" -or ($portFilter.RemotePort -join ",") -ne "Any") {
        throw "Firewall rule '$RuleName' must apply to Protocol=Any, LocalPort=Any, and RemotePort=Any"
    }
    $ifFilter = $fwRule | Get-NetFirewallInterfaceTypeFilter -ErrorAction Stop
    if ($ifFilter.InterfaceType.ToString() -ne "Any") {
        throw "Firewall rule '$RuleName' must apply to InterfaceType=Any (got $($ifFilter.InterfaceType))"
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
        if ($fwProf.Enabled.ToString() -ne "True") {
            throw "Windows Firewall profile '$prof' is not explicitly enabled (Enabled=$($fwProf.Enabled))"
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
