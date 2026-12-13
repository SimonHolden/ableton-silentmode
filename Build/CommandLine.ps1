#Requires -Version 5.1
<#
.SYNOPSIS
    Command-line control, so another program (the FOL26 Chataigne Show
    Watchdog) can switch presets without a window, prompt or UAC prompt:

        AbletonSilentMode.exe --preset silent
        AbletonSilentMode.exe --preset normal
        AbletonSilentMode.exe --status        (prints silent / normal / custom)

.DESCRIPTION
    The tray app normally runs elevated (from the logon task), while
    whatever calls the command line usually doesn't. A non-elevated process
    can't write settings.json, so a preset change is handed to the tray app
    as a small request file in the data folder, which standard users may
    create files in. The tray app picks requests up within a quarter of a
    second, applies them exactly like the tray menu does (so they persist),
    and deletes them.

    --preset never waits more than about a second:
      - Tray app running: drop the request, wait up to 0.75 s for it to be
        picked up (so an immediate --status sees the new preset), exit.
      - Not running: drop the request and start the app through its logon
        task (elevated, no UAC prompt), which applies it at startup. Exit.
      - Not running and no logon task (e.g. running from source): carry on
        and become the tray app, applying the request at startup.

    Requests older than two minutes are ignored, so a stale one left by an
    old version that didn't know about them can never flip the preset later.

.NOTES
    Part of the Ableton Silent Mode toolkit.
#>

$script:PresetRequestPattern = 'preset-request-*.txt'
$script:PresetRequestMaxAgeSeconds = 120

# Parses the process arguments. Returns $null for a normal tray start, or
# { Action = 'Preset' | 'Status' | 'Help' | 'Error'; Preset; Message }.
function Get-CommandLineRequest {
    param([AllowEmptyCollection()] [string[]]$Arguments)

    $list = @($Arguments | Where-Object { $_ -ne $null -and $_ -ne '' })
    if ($list.Count -eq 0) { return $null }

    $first = $list[0].ToLowerInvariant() -replace '^(--|-|/)', ''
    switch ($first) {
        'preset' {
            if ($list.Count -lt 2) { return [pscustomobject]@{ Action = 'Error'; Preset = $null; Message = '--preset needs silent or normal.' } }
            $value = $list[1].ToLowerInvariant()
            if ($value -notin @('silent', 'normal')) {
                return [pscustomobject]@{ Action = 'Error'; Preset = $null; Message = "Unknown preset '$($list[1])'. Use silent or normal." }
            }
            return [pscustomobject]@{ Action = 'Preset'; Preset = $value; Message = $null }
        }
        'status' { return [pscustomobject]@{ Action = 'Status'; Preset = $null; Message = $null } }
        { $_ -in @('help', '?', 'h') } { return [pscustomobject]@{ Action = 'Help'; Preset = $null; Message = $null } }
        default { return [pscustomobject]@{ Action = 'Error'; Preset = $null; Message = "Unknown option '$($list[0])'. Use --preset silent, --preset normal or --status." } }
    }
}

# Writes to the process's real stdout. The compiled exe has no console and
# ps2exe swallows Write-Output, but a caller that captures stdout (Chataigne,
# PowerShell, cmd redirection) still receives this.
function Write-CommandLineOutput {
    param([string]$Text)
    try {
        [Console]::Out.WriteLine($Text)
        [Console]::Out.Flush()
    } catch {}
}

# True if a tray copy holds the single-instance lock. A non-elevated caller
# may be refused access to an elevated copy's mutex, which still proves it
# exists.
function Test-SilentModeRunning {
    param([string]$MutexName = 'Global\AbletonSilentModeSingleInstance')
    try {
        $m = [System.Threading.Mutex]::OpenExisting($MutexName)
        $m.Dispose()
        return $true
    } catch [System.Threading.WaitHandleCannotBeOpenedException] {
        return $false
    } catch [System.UnauthorizedAccessException] {
        return $true
    }
}

# Drops a request file for the tray app and returns its path.
function Submit-PresetRequest {
    param(
        [Parameter(Mandatory)] [string]$DataDir,
        [Parameter(Mandatory)] [ValidateSet('silent', 'normal')] [string]$Preset
    )
    if (-not (Test-Path -LiteralPath $DataDir)) {
        New-Item -ItemType Directory -Path $DataDir -Force -ErrorAction Stop | Out-Null
    }
    # Sortable timestamp first, so the newest request wins if several are waiting.
    $name = 'preset-request-{0}-{1}.txt' -f [DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $path = Join-Path -Path $DataDir -ChildPath $name
    [System.IO.File]::WriteAllText($path, $Preset)
    return $path
}

# Waits up to $TimeoutMs for the tray app to pick up (delete) a request.
function Wait-PresetRequestTaken {
    param([Parameter(Mandatory)] [string]$Path, [int]$TimeoutMs = 1000)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        if (-not (Test-Path -LiteralPath $Path)) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return -not (Test-Path -LiteralPath $Path)
}

# Tray side: collects waiting requests, deletes them, and returns the newest
# valid preset ('silent' / 'normal'), or $null if there's nothing to do.
# $Seen remembers files it couldn't delete so they aren't applied twice.
function Receive-PresetRequest {
    param(
        [Parameter(Mandatory)] [string]$DataDir,
        [System.Collections.Generic.HashSet[string]]$Seen,
        [int]$MaxAgeSeconds = $script:PresetRequestMaxAgeSeconds
    )
    if (-not (Test-Path -LiteralPath $DataDir)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $DataDir -Filter $script:PresetRequestPattern -File -ErrorAction SilentlyContinue | Sort-Object Name)
    if ($files.Count -eq 0) { return $null }

    $cutoff = [DateTime]::UtcNow.AddSeconds(-$MaxAgeSeconds)
    $preset = $null
    foreach ($f in $files) {
        if ($Seen -and $Seen.Contains($f.Name)) { continue }
        $value = $null
        try { $value = ([System.IO.File]::ReadAllText($f.FullName)).Trim().ToLowerInvariant() } catch {}
        if ($f.LastWriteTimeUtc -ge $cutoff -and $value -in @('silent', 'normal')) { $preset = $value }
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop }
        catch { if ($Seen) { [void]$Seen.Add($f.Name) } }
    }
    return $preset
}

# Starts the installed app through its logon task (elevated, no UAC prompt).
# Returns $false if there's no task to run.
function Start-SilentModeViaTask {
    param([string]$TaskName = 'Ableton Silent Mode')
    try {
        $svc = New-Object -ComObject 'Schedule.Service'
        $svc.Connect()
        $task = $svc.GetFolder('\').GetTask($TaskName)
        if (-not $task.Enabled) { return $false }
        [void]$task.Run($null)
        return $true
    } catch {
        return $false
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines Ableton Silent Mode's command-line functions. Dot-source it."
}
