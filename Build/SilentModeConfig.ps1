#Requires -Version 5.1
<#
.SYNOPSIS
    Settings schema, defaults, and load/save for Ableton Silent Mode.

.DESCRIPTION
    Everything the tray app can do is broken into independent, named
    tickbox-style toggles rather than one bundled "mode" -- Silent and
    Normal are just presets that set a bunch of these toggles at once,
    they are not a separate stored state. That keeps the UI honest: what you
    see in Settings is always the actual truth, never a mode label that's
    drifted out of sync with the checkboxes underneath it.

.NOTES
    Part of the Ableton Silent Mode toolkit.
#>

function Get-DefaultWatchdogSettings {
    [pscustomobject]@{
        # Each of these independently controls one thing Clear-AbletonState.ps1
        # is allowed to touch. Disabled = left alone entirely, not "restored".
        cleanupActions = [pscustomobject]@{
            clearCrashDetection     = $true   # Preferences\CrashDetection.cfg
            clearCrashRecoveryInfo  = $true   # Preferences\CrashRecoveryInfo.cfg
            clearUndoCfg            = $true   # Preferences\Undo.cfg (wipes undo history -- off by default makes sense during real work)
            clearCrashFolder        = $true   # Preferences\Crash\
            resetLiveReportsTemp    = $true   # Ableton\Live Reports\Temp
            resetLiveReportsUsage   = $true   # Ableton\Live Reports\Usage
            archiveLogTxt           = $true   # Preferences\Log.txt -- moved to the archive (not deleted), same as everything else here
        }

        # Each Options.txt flag independently toggled. Set-AbletonOptions.ps1
        # is reconcile-style: true means "make sure this line is present",
        # false means "make sure this line is ABSENT", every run. That's what
        # lets Normal genuinely restore stock behaviour rather than just
        # stopping future additions.
        optionsFlags = [pscustomobject]@{
            DisableAutoBugReporting = $true
            NoRestoreDocumentDialog = $true
            DisableUpdateOverviews  = $true
            DontLogExceptions       = $true
        }

        # Machine-wide Windows setting (Windows Error Reporting's own crash
        # dialog), deliberately NOT part of the Silent/Normal presets since it
        # affects every app on the machine, not just Ableton -- kept as its
        # own explicit toggle so it's never flipped as a side effect.
        suppressWindowsErrorReporting = $true

        # Safety-net popup dismisser. Left independent of the presets too --
        # there's little downside to always having this armed.
        dialogWatchdogEnabled = $true
        dialogTitleKeywords   = @('stopped working', 'crash', 'problem', 'recover', 'missing', 'not shut down', 'error', 'report')
        preferredButtonTexts  = @("Don't Send", 'Close the program', 'OK', 'Yes', 'Continue', 'Discard')
        watchdogPollAfterLaunchSeconds = 180

        # Nothing gets permanently deleted: anything a ticked cleanup action
        # would remove is moved here instead, one dated subfolder per run.
        archivePath           = 'C:\ProgramData\Ableton Silent Mode\Archive'
        archiveRetentionCount = 30

        # The app's OWN activity history -- distinct from both Ableton's
        # Log.txt and the archive above. See ActivityLog.ps1.
        activityLogPath       = 'C:\ProgramData\Ableton Silent Mode\Logs\activity.log'
        activityLogMaxSizeKB  = 4096
        activityLogKeepCount  = 5

        # Look for a newer release a minute after starting and then once a
        # day, and offer it with a tray notification. Never installs on its
        # own -- an update restarts the tray app, which is the user's call.
        autoUpdate            = $true

        # Whether the logon Scheduled Task is enabled. Stored here as well as
        # on the task itself because re-running the installer (which is how
        # an update installs) re-registers the task enabled; the tray app
        # puts it back to this value at startup. See Updater.ps1.
        openAtLogin           = $true

        preferEdition         = ''
        # 1 second: tight enough that even a fast manual kill-then-relaunch
        # (as opposed to the real-world scenario of an unattended machine
        # sitting for minutes/hours after a power cut) still lands the
        # exit-detected tick before the relaunch happens, without costing
        # anything noticeable on CPU.
        pollIntervalSeconds   = 1
    }
}

function Merge-WatchdogSettings {
    # Recursively layers $Overrides onto $Base, keeping $Base's shape/defaults
    # for anything $Overrides doesn't mention -- so an old settings.json
    # written before a new toggle existed still loads safely with that
    # toggle at its default rather than missing/null.
    param(
        [Parameter(Mandatory)] $Base,
        [Parameter(Mandatory)] $Overrides
    )

    $result = $Base.PSObject.Copy()
    foreach ($prop in $Overrides.PSObject.Properties) {
        $baseValue = $result.($prop.Name)
        if ($null -ne $baseValue -and $baseValue -is [System.Management.Automation.PSCustomObject] -and
            $prop.Value -is [System.Management.Automation.PSCustomObject]) {
            $result.($prop.Name) = Merge-WatchdogSettings -Base $baseValue -Overrides $prop.Value
        } else {
            $result.($prop.Name) = $prop.Value
        }
    }
    return $result
}

function Get-WatchdogSettings {
    param(
        [Parameter(Mandatory)]
        [string]$SettingsPath
    )

    $defaults = Get-DefaultWatchdogSettings

    if (-not (Test-Path -LiteralPath $SettingsPath)) {
        return $defaults
    }

    try {
        $loaded = Get-Content -LiteralPath $SettingsPath -Raw | ConvertFrom-Json
        return Merge-WatchdogSettings -Base $defaults -Overrides $loaded
    } catch {
        Write-Warning "Could not parse settings at $SettingsPath, using defaults: $($_.Exception.Message)"
        return $defaults
    }
}

function Save-WatchdogSettings {
    param(
        [Parameter(Mandatory)] $Settings,
        [Parameter(Mandatory)] [string]$SettingsPath
    )

    $dir = Split-Path -Path $SettingsPath -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $Settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $SettingsPath -Encoding UTF8
}

# Applies the Silent preset to a settings object IN MEMORY (caller saves).
function Set-ShowModePreset {
    param([Parameter(Mandatory)] $Settings)
    foreach ($key in @($Settings.cleanupActions.PSObject.Properties.Name)) {
        $Settings.cleanupActions.$key = $true
    }
    foreach ($key in @($Settings.optionsFlags.PSObject.Properties.Name)) {
        $Settings.optionsFlags.$key = $true
    }
    return $Settings
}

# Applies the Normal preset: unticks everything so the next reconcile
# pass actively removes the Options.txt flags and stops touching crash files.
function Set-NormalModePreset {
    param([Parameter(Mandatory)] $Settings)
    foreach ($key in @($Settings.cleanupActions.PSObject.Properties.Name)) {
        $Settings.cleanupActions.$key = $false
    }
    foreach ($key in @($Settings.optionsFlags.PSObject.Properties.Name)) {
        $Settings.optionsFlags.$key = $false
    }
    return $Settings
}

# For the tray tooltip/status: describes the current settings as "Silent",
# "Normal", or "Custom" -- derived every time from the actual tickbox
# values, never stored, so it can never drift out of sync.
function Get-WatchdogModeLabel {
    param([Parameter(Mandatory)] $Settings)

    $cleanupValues = @($Settings.cleanupActions.PSObject.Properties.Value)
    $optionValues  = @($Settings.optionsFlags.PSObject.Properties.Value)
    $allValues     = $cleanupValues + $optionValues

    if (($allValues | Where-Object { $_ -eq $false }).Count -eq 0) {
        return 'Silent'
    }
    if (($allValues | Where-Object { $_ -eq $true }).Count -eq 0) {
        return 'Normal'
    }
    return 'Custom'
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines the Ableton Silent Mode settings schema and load/save functions. Dot-source it."
}
