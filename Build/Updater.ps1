#Requires -Version 5.1
<#
.SYNOPSIS
    In-app updates from this project's GitHub releases, plus the "Open at
    login" switch for the logon Scheduled Task.

.DESCRIPTION
    Updates come only from github.com/SimonHolden/ableton-silentmode
    releases, and a downloaded installer is only ever run if its SHA-256
    matches the line for it in that same release's SHA256SUMS.txt (written
    by the release workflow). Same rule as Remote Computer ID.

    Installing an update = running the new Inno Setup installer with
    /VERYSILENT. The installer already updates in place without touching
    C:\ProgramData\Ableton Silent Mode, stops the running tray app itself
    (see PrepareToInstall in AbletonSilentMode.iss) and starts it again
    through the logon task when it's done. The tray app normally runs
    elevated through that task, so there's no UAC prompt.

    Pre-releases count as updates: everything published so far is a beta
    pre-release, and GitHub's "latest release" endpoint ignores those.

    Network work runs in a background runspace (Start-UpdaterJob) so a slow
    or offline connection never stalls the tray app's timer tick, which
    also drives the popup safety net.

    Open at login flips the Enabled flag of the Scheduled Task the
    installer registers. Changing a task registered by the (elevated)
    installer needs admin rights, which the tray app has when it was
    started by that task.

.NOTES
    Part of the Ableton Silent Mode toolkit. Requires ActivityLog.ps1 to
    already be dot-sourced.
#>

$script:UpdaterRepo       = 'SimonHolden/ableton-silentmode'
$script:UpdaterSumsAsset  = 'SHA256SUMS.txt'
$script:UpdaterAssetRegex = '^AbletonSilentMode-Setup-[\d.]+\.exe$'
$script:LogonTaskName     = 'Ableton Silent Mode'

# "v0.1.5", "0.1.5", "0.1.5-beta" -> [version]0.1.5. $null if unparseable.
function ConvertTo-UpdaterVersion {
    param([string]$Text)
    if ($Text -match '(\d+)\.(\d+)(?:\.(\d+))?') {
        $patch = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
        return New-Object System.Version([int]$Matches[1], [int]$Matches[2], $patch)
    }
    return $null
}

# Picks the newest release that has both an installer and SHA256SUMS.txt.
# $Releases is the parsed JSON array from the GitHub releases API. Kept
# separate from the HTTP call so it can be tested offline.
function Select-UpdaterRelease {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Releases)

    $best = $null
    foreach ($r in $Releases) {
        if ($r.draft) { continue }
        $version = ConvertTo-UpdaterVersion -Text $r.tag_name
        if (-not $version) { continue }
        $setup = @($r.assets | Where-Object { $_.name -match $script:UpdaterAssetRegex }) | Select-Object -First 1
        $sums  = @($r.assets | Where-Object { $_.name -eq $script:UpdaterSumsAsset }) | Select-Object -First 1
        if (-not $setup -or -not $sums) { continue }
        if (-not $best -or $version -gt $best.Version) {
            $best = [pscustomobject]@{
                Version   = $version
                Tag       = [string]$r.tag_name
                SetupName = [string]$setup.name
                SetupUrl  = [string]$setup.browser_download_url
                SumsUrl   = [string]$sums.browser_download_url
                PageUrl   = [string]$r.html_url
            }
        }
    }
    return $best
}

# The expected hash for $FileName from a sha256sum-style file
# ("<hex>  <name>" or "<hex> *<name>" per line). $null if it isn't listed.
function Get-ExpectedUpdateHash {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$SumsText,
        [Parameter(Mandatory)] [string]$FileName
    )
    foreach ($line in ($SumsText -split "`r?`n")) {
        if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$' -and $Matches[2] -eq $FileName) {
            return $Matches[1].ToLowerInvariant()
        }
    }
    return $null
}

function New-UpdaterWebClient {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $wc = New-Object System.Net.WebClient
    $wc.Headers['User-Agent'] = 'AbletonSilentMode-Updater'
    return $wc
}

# Network: asks GitHub for recent releases and returns the best candidate
# (see Select-UpdaterRelease), or $null if none qualifies.
function Get-UpdaterLatestRelease {
    $wc = New-UpdaterWebClient
    try {
        $wc.Headers['Accept'] = 'application/vnd.github+json'
        $json = $wc.DownloadString("https://api.github.com/repos/$script:UpdaterRepo/releases?per_page=20")
    } finally { $wc.Dispose() }
    # Not `@($json | ConvertFrom-Json)`: Windows PowerShell 5.1 emits a JSON
    # array as ONE pipeline object, so that would wrap the whole list in a
    # one-element array and no release would ever be found.
    $parsed = ConvertFrom-Json -InputObject $json
    $releases = @($parsed)
    return Select-UpdaterRelease -Releases $releases
}

# Network: downloads the release's installer and SHA256SUMS.txt into a fresh
# temp folder and returns the installer path, but only if the hash matches.
# Throws (and deletes the download) otherwise.
function Save-UpdaterInstaller {
    param([Parameter(Mandatory)] $Release)

    $dir = Join-Path -Path $env:TEMP -ChildPath 'AbletonSilentModeUpdate'
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $setupPath = Join-Path -Path $dir -ChildPath $Release.SetupName

    $wc = New-UpdaterWebClient
    try {
        $sumsText = $wc.DownloadString($Release.SumsUrl)
        $wc.DownloadFile($Release.SetupUrl, $setupPath)
    } finally { $wc.Dispose() }

    $expected = Get-ExpectedUpdateHash -SumsText $sumsText -FileName $Release.SetupName
    if (-not $expected) {
        Remove-Item -LiteralPath $setupPath -Force -ErrorAction SilentlyContinue
        throw "$($Release.SetupName) isn't listed in the release's $script:UpdaterSumsAsset, so it wasn't installed."
    }
    $actual = (Get-FileHash -LiteralPath $setupPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        Remove-Item -LiteralPath $setupPath -Force -ErrorAction SilentlyContinue
        throw "The download didn't match its published checksum, so it wasn't installed."
    }
    return $setupPath
}

# Starts the verified installer silently. The installer closes this app and
# restarts it through the logon task, so the caller should exit straight
# after this returns.
function Start-UpdaterInstaller {
    param(
        [Parameter(Mandatory)] [string]$InstallerPath,
        [string]$LogPath
    )
    $installerArgs = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-')
    if ($LogPath) { $installerArgs += "/LOG=`"$LogPath`"" }
    Start-Process -FilePath $InstallerPath -ArgumentList $installerArgs | Out-Null
}

# ---------------------------------------------------------------------------
# Background runspace: runs one of the network functions above off the UI
# thread. Poll the returned job from a timer with Receive-UpdaterJob.
# ---------------------------------------------------------------------------
function Start-UpdaterJob {
    param(
        [Parameter(Mandatory)] [ValidateSet('Check', 'Download')] [string]$Kind,
        $Release
    )

    # Hand the runspace the same function definitions this module uses, so
    # there's only one copy of the logic.
    $defs = @{}
    foreach ($name in 'ConvertTo-UpdaterVersion', 'Select-UpdaterRelease', 'Get-ExpectedUpdateHash',
                      'New-UpdaterWebClient', 'Get-UpdaterLatestRelease', 'Save-UpdaterInstaller') {
        $defs[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock.ToString()
    }
    $vars = @{
        UpdaterRepo       = $script:UpdaterRepo
        UpdaterSumsAsset  = $script:UpdaterSumsAsset
        UpdaterAssetRegex = $script:UpdaterAssetRegex
    }

    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param($Defs, $Vars, $Kind, $Release)
        $ErrorActionPreference = 'Stop'
        foreach ($k in $Vars.Keys) { Set-Variable -Name $k -Value $Vars[$k] -Scope Script }
        foreach ($k in $Defs.Keys) { Set-Item -Path "function:script:$k" -Value ([scriptblock]::Create($Defs[$k])) }
        try {
            if ($Kind -eq 'Check') { $value = Get-UpdaterLatestRelease }
            else { $value = Save-UpdaterInstaller -Release $Release }
            [pscustomobject]@{ Ok = $true; Value = $value; Error = $null }
        } catch {
            [pscustomobject]@{ Ok = $false; Value = $null; Error = $_.Exception.Message }
        }
    }).AddArgument($defs).AddArgument($vars).AddArgument($Kind).AddArgument($Release)

    return [pscustomobject]@{ Kind = $Kind; PowerShell = $ps; Handle = $ps.BeginInvoke() }
}

# $null while the job is still running; otherwise its { Ok, Value, Error }
# result, after which the job is disposed.
function Receive-UpdaterJob {
    param([Parameter(Mandatory)] $Job)
    if (-not $Job.Handle.IsCompleted) { return $null }
    try {
        $out = @($Job.PowerShell.EndInvoke($Job.Handle))
        if ($out.Count -gt 0) { return $out[-1] }
        return [pscustomobject]@{ Ok = $false; Value = $null; Error = 'The update check returned nothing.' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Value = $null; Error = $_.Exception.Message }
    } finally {
        $Job.PowerShell.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Open at login: the logon Scheduled Task's Enabled flag.
# ---------------------------------------------------------------------------
# Switches the task's logon TRIGGER, never the task itself: the task has to
# stay enabled so `--preset` (CommandLine.ps1) and the post-update restart
# can still start the app through it, elevated, when Open at login is off.
$script:TaskTriggerLogon = 9    # TASK_TRIGGER_LOGON
$script:TaskUpdate       = 4    # TASK_UPDATE

function Get-LogonTask {
    param([string]$TaskName = $script:LogonTaskName)
    try {
        $svc = New-Object -ComObject 'Schedule.Service'
        $svc.Connect()
        return $svc.GetFolder('\').GetTask($TaskName)
    } catch {
        return $null   # not installed (e.g. running from source)
    }
}

function Get-LogonTriggers {
    param([Parameter(Mandatory)] $Definition)
    $found = @()
    foreach ($t in $Definition.Triggers) { if ($t.Type -eq $script:TaskTriggerLogon) { $found += $t } }
    return $found
}

# True while the logon task has a running instance -- i.e. while the copy it
# started is still running. Used so that copy never asks the task to start it
# again (Task Scheduler would ignore that, and it would exit with nothing
# left running).
function Test-LogonTaskRunning {
    param([string]$TaskName = $script:LogonTaskName)
    $task = Get-LogonTask -TaskName $TaskName
    if (-not $task) { return $false }
    try { return ($task.State -eq 4) } catch { return $false }   # 4 = TASK_STATE_RUNNING
}

# $true / $false, or $null when there's no logon task to switch.
function Get-OpenAtLogin {
    param([string]$TaskName = $script:LogonTaskName)
    $task = Get-LogonTask -TaskName $TaskName
    if (-not $task) { return $null }
    if (-not $task.Enabled) { return $false }
    foreach ($t in (Get-LogonTriggers -Definition $task.Definition)) { if ($t.Enabled) { return $true } }
    return $false
}

# Returns $true if the task now matches $Enabled.
function Set-OpenAtLogin {
    param(
        [Parameter(Mandatory)] [bool]$Enabled,
        [string]$TaskName = $script:LogonTaskName
    )
    $task = Get-LogonTask -TaskName $TaskName
    if (-not $task) { return $false }
    try {
        $def = $task.Definition
        $def.Settings.Enabled = $true
        $triggers = @(Get-LogonTriggers -Definition $def)
        if ($triggers.Count -eq 0) {
            if (-not $Enabled) { return $true }
            [void]$def.Triggers.Create($script:TaskTriggerLogon)
        } else {
            foreach ($t in $triggers) { $t.Enabled = $Enabled }
        }
        $svc = New-Object -ComObject 'Schedule.Service'
        $svc.Connect()
        [void]$svc.GetFolder('\').RegisterTaskDefinition($task.Name, $def, $script:TaskUpdate, $null, $null, $def.Principal.LogonType)
        return ((Get-OpenAtLogin -TaskName $TaskName) -eq $Enabled)
    } catch {
        return $false
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines Ableton Silent Mode's updater and Open at login functions. Dot-source it."
}
