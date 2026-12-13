#Requires -Version 5.1
<#
.SYNOPSIS
    The Watchdog's decision logic -- what to do on each timer tick -- kept
    separate from the tray app's WinForms plumbing so it can be exercised
    and tested without a display.

.DESCRIPTION
    Three things happen on every tick, in order:
      1. Re-detect the current Ableton install (never cached) and log a
         distinct activity-log entry the moment it differs from last tick --
         this is what makes an Ableton version upgrade (which changes the
         install folder) show up as a clear "X -> Y, now watching ..." line
         rather than something you have to infer.
      2. Work out whether Ableton is running right now, and compare that to
         whether it was running last tick, to catch the two edges that
         matter: a launch just happened (arm the dialog watchdog, log it)
         or an exit just happened (run the cleanup pass + Options.txt
         reconcile so the NEXT launch, whenever it comes, is ready).
      3. Persist the small bit of state needed to notice those edges again
         next tick (state.json) -- best-effort, like everything else here.

    A "just started up" pass is handled separately by
    Invoke-WatchdogStartupCleanup, because it has one extra rule the regular
    tick doesn't: if Ableton is *already* running when the Watchdog itself
    starts (e.g. it was restarted mid-show after an update), it must NEVER
    run the startup cleanup pass, since that pass includes killing stray
    Ableton processes as a hygiene step -- fine when nothing should be
    running, dangerous when a live show is actually up.

.NOTES
    Part of the Ableton Silent Mode toolkit. Requires Find-AbletonInstall.ps1,
    ActivityLog.ps1, Archive.ps1, Clear-AbletonState.ps1, and
    Set-AbletonOptions.ps1 to already be dot-sourced.
#>

function Get-DefaultWatchdogState {
    [pscustomobject]@{
        lastVersionText     = ''
        lastPreferencesPath = ''
        abletonWasRunning   = $false
    }
}

function Get-WatchdogState {
    param([Parameter(Mandatory)] [string]$StatePath)

    if (-not (Test-Path -LiteralPath $StatePath)) {
        return Get-DefaultWatchdogState
    }
    try {
        $loaded = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        $state = Get-DefaultWatchdogState
        foreach ($prop in $loaded.PSObject.Properties) {
            if ($state.PSObject.Properties.Name -contains $prop.Name) {
                $state.($prop.Name) = $prop.Value
            }
        }
        return $state
    } catch {
        return Get-DefaultWatchdogState
    }
}

function Save-WatchdogState {
    param(
        [Parameter(Mandatory)] $State,
        [Parameter(Mandatory)] [string]$StatePath
    )
    try {
        $dir = Split-Path -Path $StatePath -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        }
        $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StatePath -Encoding UTF8 -ErrorAction Stop
    } catch {
        # State persistence is a convenience (survives a Watchdog restart
        # mid-run); losing it just means the next tick re-detects fresh
        # rather than corrupting anything.
    }
}

# -ProcessListOverride exists purely as a test seam so this can be exercised
# without a real Ableton process running (or on a non-Windows box at all);
# production callers simply omit it and get live Get-Process output.
function Test-AbletonRunning {
    [CmdletBinding()]
    param($Install, $ProcessListOverride)

    $procs = if ($null -ne $ProcessListOverride) { $ProcessListOverride } else { Get-Process -ErrorAction SilentlyContinue }

    if ($Install -and $Install.ExePath) {
        $exact = @($procs | Where-Object { $_.Path -and $_.Path -eq $Install.ExePath })
        if ($exact.Count -gt 0) { return $true }
    }

    # Fallback: match on the Live executable itself by process name, never a
    # broad "path contains Ableton" check. Confirmed on a real permanent
    # install: Ableton ships long-running helper processes alongside Live
    # (e.g. AbletonAudioCpl.exe, the audio-interface control panel) that stay
    # running whether or not Live itself is open. A path-contains-"Ableton"
    # match sees those and reports Ableton as "running" forever, so a real
    # exit is never detected and post-exit cleanup never fires. Live's own
    # exe is always named "Ableton Live <edition>.exe" (e.g. "Ableton Live 12
    # Suite.exe"), so anchoring on that via ProcessName (Get-Process already
    # strips the ".exe") still covers the case this fallback exists for --
    # the moment right after an update where the running process is still
    # the OLD version's exe but detection has already picked up the new
    # install -- without false-positiving on helper utilities.
    $broad = @($procs | Where-Object { $_.ProcessName -like 'Ableton Live*' })
    return [bool]$broad.Count
}

# Runs the cleanup pass and the Options.txt reconcile on EVERY Preferences
# folder Get-AbletonPreferencesTargets returns (the newest one per installed
# major version of Live), so a second Live version on the same machine comes
# up just as silent. -OptionsOnly skips the cleanup pass (used while Live is
# running, since that pass stops stray Live processes). Returns how many
# folders it worked on.
function Invoke-AbletonPrefsMaintenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Settings,
        [Parameter(Mandatory)] [string]$RunLabel,
        $Install,
        [switch]$OptionsOnly,
        $ProcessListOverride
    )

    $logArgs = @{ LogPath = $Settings.activityLogPath; MaxSizeKB = $Settings.activityLogMaxSizeKB; KeepCount = $Settings.activityLogKeepCount }

    $targets = @(Get-AbletonPreferencesTargets)
    if ($targets.Count -eq 0 -and $Install -and $Install.PreferencesPath) {
        $targets = @([pscustomobject]@{ Major = $Install.SortVersion.Major; VersionText = $Install.VersionText; PreferencesPath = $Install.PreferencesPath })
    }

    $done = 0
    foreach ($target in $targets) {
        if (-not (Test-Path -LiteralPath $target.PreferencesPath)) { continue }
        if ($targets.Count -gt 1) {
            Write-ActivityLog -Level Info -Message "Live $($target.VersionText): applying settings to $($target.PreferencesPath)" @logArgs
        }
        if (-not $OptionsOnly) {
            $cleanArgs = @{ PreferencesPath = $target.PreferencesPath; Settings = $Settings; RunLabel = "$RunLabel-Live$($target.Major)" }
            if ($null -ne $ProcessListOverride) { $cleanArgs.ProcessListOverride = $ProcessListOverride }
            Clear-AbletonStartupBlockers @cleanArgs
        }
        Set-AbletonOptions -PreferencesPath $target.PreferencesPath -Settings $Settings
        $done++
    }
    return $done
}

# "Live 12.4.16" or "Live 12.4.16 + 11.3.21" -- for the tray status and log.
function Get-ManagedAbletonVersionsText {
    $targets = @(Get-AbletonPreferencesTargets)
    if ($targets.Count -eq 0) { return $null }
    return 'Live ' + (($targets | ForEach-Object { $_.VersionText }) -join ' + ')
}

function Invoke-WatchdogStartupCleanup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Settings,
        [Parameter(Mandatory)] $State,
        $ProcessListOverride
    )

    $logArgs = @{ LogPath = $Settings.activityLogPath; MaxSizeKB = $Settings.activityLogMaxSizeKB; KeepCount = $Settings.activityLogKeepCount }
    $install = Get-AbletonInstall -PreferEdition $Settings.preferEdition

    if ($install) {
        $State.lastVersionText     = $install.VersionText
        $State.lastPreferencesPath = $install.PreferencesPath
    }

    $isRunning = Test-AbletonRunning -Install $install -ProcessListOverride $ProcessListOverride

    if ($isRunning) {
        Write-ActivityLog -Level Info -Message "Ableton Silent Mode starting up -- Ableton is already running, skipping startup cleanup so a live session is never touched." @logArgs
        $State.abletonWasRunning = $true
        return [pscustomobject]@{ Install = $install; IsRunning = $true; RanCleanup = $false }
    }

    Write-ActivityLog -Level Info -Message "Ableton Silent Mode starting up -- Ableton is not running, performing startup cleanup pass." @logArgs
    $State.abletonWasRunning = $false

    $ranCleanup = $false
    if ($install) {
        $managed = Get-ManagedAbletonVersionsText
        if ($managed) { Write-ActivityLog -Level Info -Message "Managing $managed." @logArgs }
        $ranCleanup = (Invoke-AbletonPrefsMaintenance -Settings $Settings -RunLabel 'startup' -Install $install -ProcessListOverride $ProcessListOverride) -gt 0
    } else {
        Write-ActivityLog -Level Warn -Message "Ableton Silent Mode starting up -- no Ableton install detected yet." @logArgs
    }

    return [pscustomobject]@{ Install = $install; IsRunning = $false; RanCleanup = $ranCleanup }
}

function Invoke-WatchdogTick {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Settings,
        [Parameter(Mandatory)] $State,   # mutated in place -- caller Save-WatchdogState's it
        $ProcessListOverride
    )

    $logArgs = @{ LogPath = $Settings.activityLogPath; MaxSizeKB = $Settings.activityLogMaxSizeKB; KeepCount = $Settings.activityLogKeepCount }
    $install = Get-AbletonInstall -PreferEdition $Settings.preferEdition

    $result = [pscustomobject]@{
        Install        = $install
        IsRunning      = $false
        VersionChanged = $false
        JustLaunched   = $false
        JustExited     = $false
    }

    if ($install) {
        if ($install.VersionText -ne $State.lastVersionText -or $install.PreferencesPath -ne $State.lastPreferencesPath) {
            if ($State.lastVersionText) {
                Write-ActivityLog -Level Info -Message ("Ableton version changed: {0} -> {1}, now watching Preferences at {2}" -f $State.lastVersionText, $install.VersionText, $install.PreferencesPath) @logArgs
            } else {
                Write-ActivityLog -Level Info -Message ("Ableton detected: version {0}, watching Preferences at {1}" -f $install.VersionText, $install.PreferencesPath) @logArgs
            }
            $State.lastVersionText     = $install.VersionText
            $State.lastPreferencesPath = $install.PreferencesPath
            $result.VersionChanged     = $true
        }
    } elseif ($State.lastVersionText) {
        Write-ActivityLog -Level Warn -Message "Ableton install no longer detected (was version $($State.lastVersionText))." @logArgs
        $State.lastVersionText     = ''
        $State.lastPreferencesPath = ''
    }

    $isRunning        = Test-AbletonRunning -Install $install -ProcessListOverride $ProcessListOverride
    $result.IsRunning = $isRunning

    if ($isRunning -and -not $State.abletonWasRunning) {
        $suffix = if ($install) { " (version $($install.VersionText))" } else { '' }
        Write-ActivityLog -Level Info -Message "Ableton launch detected$suffix" @logArgs
        $result.JustLaunched     = $true
        $State.abletonWasRunning = $true
    } elseif (-not $isRunning -and $State.abletonWasRunning) {
        Write-ActivityLog -Level Info -Message "Ableton exit detected -- running post-exit cleanup." @logArgs
        $result.JustExited       = $true
        $State.abletonWasRunning = $false
        if ($install) {
            [void](Invoke-AbletonPrefsMaintenance -Settings $Settings -RunLabel 'post-exit' -Install $install -ProcessListOverride $ProcessListOverride)
        }
    }

    return $result
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines the Watchdog tick/startup engine. Dot-source it (Find-AbletonInstall.ps1, ActivityLog.ps1, Archive.ps1, Clear-AbletonState.ps1, Set-AbletonOptions.ps1 must already be loaded)."
}
