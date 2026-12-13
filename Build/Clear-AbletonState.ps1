#Requires -Version 5.1
<#
.SYNOPSIS
    Pre-launch hygiene: archives (never deletes) the specific files Ableton
    uses to flag "didn't shut down cleanly last time", scoped to whichever
    cleanup actions are ticked on in settings.

.DESCRIPTION
    Every item here is independently toggleable via $Settings.cleanupActions
    (see SilentModeConfig.ps1) -- a disabled action means "leave this file
    alone entirely", not "restore it". Anything a ticked action removes is
    MOVED into one dated subfolder under the configured archive path rather
    than deleted, so nothing is ever gone for good; Archive.ps1 handles the
    move and retention pruning.

.NOTES
    Part of the Ableton Silent Mode toolkit. Requires Archive.ps1 and
    ActivityLog.ps1 to already be dot-sourced (Start up the tray app does
    this once for all modules).
#>

function Clear-AbletonStartupBlockers {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$PreferencesPath,
        [Parameter(Mandatory)] $Settings,   # full settings object from Get-WatchdogSettings
        [string]$RunLabel = 'cleanup',
        # Test seam only (mirrors Test-AbletonRunning in SilentModeEngine.ps1)
        # -- production callers omit this and get live Get-Process output.
        # Exists specifically so the stray-process-kill step below can be
        # exercised without a real Windows process list, which is exactly
        # what let its self-kill bug go unnoticed until real hardware.
        $ProcessListOverride
    )

    $logPath  = $Settings.activityLogPath
    $logArgs  = @{ LogPath = $logPath; MaxSizeKB = $Settings.activityLogMaxSizeKB; KeepCount = $Settings.activityLogKeepCount }

    function LogInfo($msg)  { Write-ActivityLog -Message $msg -Level Info  @logArgs }
    function LogWarn($msg)  { Write-ActivityLog -Message $msg -Level Warn  @logArgs }

    $actions = $Settings.cleanupActions

    # Stop any stray Ableton LIVE process left over from an unclean exit so
    # file locks don't stop the moves below. Unconditional -- this is just
    # hygiene to let the rest of the function work, not a "crash marker"
    # removal in its own right, so it isn't gated behind a tickbox.
    #
    # Matched by ProcessName, never a broad "path contains Ableton" check --
    # confirmed on a real permanent install that a path-contains-"Ableton"
    # match also catches Ableton's own long-running helper utilities (e.g.
    # AbletonAudioCpl.exe, the audio-interface control panel, which holds no
    # lock on Preferences and has no business being force-killed) AND, far
    # worse, THIS APP'S OWN PROCESS (AbletonSilentMode.exe -- its name
    # literally contains "Ableton"), which meant every startup cleanup pass
    # was killing the app itself seconds after it started. Live's own
    # exe is always named "Ableton Live <edition>.exe", so anchor on that.
    # The explicit $PID exclusion is a second, redundant safety net so this
    # function can never take itself down no matter how the match is
    # written in the future.
    try {
        $procs = if ($null -ne $ProcessListOverride) { $ProcessListOverride } else { Get-Process -ErrorAction SilentlyContinue }
        $strayProcs = $procs |
            Where-Object { $_.Id -ne $PID -and $_.ProcessName -like 'Ableton Live*' }
        foreach ($proc in $strayProcs) {
            LogWarn "Stopping stray process before cleanup: $($proc.ProcessName) (PID $($proc.Id))"
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    } catch {
        LogWarn "Stray-process check failed: $($_.Exception.Message)"
    }

    if (-not (Test-Path -LiteralPath $PreferencesPath)) {
        LogInfo "Preferences path does not exist yet, nothing to clean: $PreferencesPath"
        return
    }

    $runFolder = $null
    $movedAny = $false
    try {
        $runFolder = New-ArchiveRunFolder -ArchiveRootPath $Settings.archivePath -RunLabel $RunLabel
    } catch {
        LogWarn "Could not create archive run folder, cleanup skipped this pass: $($_.Exception.Message)"
        return
    }

    # (settings key, path relative to Preferences, human label)
    $targets = @(
        @{ Key = 'clearCrashDetection';    RelPath = 'CrashDetection.cfg';     Label = 'CrashDetection.cfg' }
        @{ Key = 'clearCrashRecoveryInfo'; RelPath = 'CrashRecoveryInfo.cfg';  Label = 'CrashRecoveryInfo.cfg' }
        @{ Key = 'clearUndoCfg';           RelPath = 'Undo.cfg';               Label = 'Undo.cfg' }
        @{ Key = 'clearCrashFolder';       RelPath = 'Crash';                  Label = 'Preferences\Crash folder' }
        @{ Key = 'archiveLogTxt';          RelPath = 'Log.txt';                Label = 'Log.txt' }
    )

    foreach ($target in $targets) {
        if (-not $actions.($target.Key)) { continue }

        $fullPath = Join-Path -Path $PreferencesPath -ChildPath $target.RelPath
        if (Test-Path -LiteralPath $fullPath) {
            try {
                if (Move-ToArchive -SourcePath $fullPath -ArchiveRunFolder $runFolder) {
                    LogInfo "Archived $($target.Label)"
                    $movedAny = $true
                }
            } catch {
                LogWarn "Failed to archive $($target.Label): $($_.Exception.Message)"
            }
        }
    }

    # "Live Reports" sits alongside the versioned "Live x.x.x" folder, not
    # inside it -- e.g. ...\Ableton\Live Reports\Temp, a sibling of
    # ...\Ableton\Live 12.1.5\Preferences. Live expects these two folders to
    # exist, so after archiving their contents we recreate them empty.
    $abletonAppDataRoot = Split-Path -Path (Split-Path -Path $PreferencesPath -Parent) -Parent
    $liveReportsTargets = @(
        @{ Key = 'resetLiveReportsTemp';  SubFolder = 'Temp';  Label = 'Live Reports\Temp' }
        @{ Key = 'resetLiveReportsUsage'; SubFolder = 'Usage'; Label = 'Live Reports\Usage' }
    )
    foreach ($target in $liveReportsTargets) {
        if (-not $actions.($target.Key)) { continue }

        $reportPath = Join-Path -Path $abletonAppDataRoot -ChildPath (Join-Path -Path 'Live Reports' -ChildPath $target.SubFolder)
        if (Test-Path -LiteralPath $reportPath) {
            try {
                # Archive the folder's CONTENTS (not the folder itself) so we
                # can immediately recreate it empty, since Live expects it to
                # exist on next launch.
                $hasContent = @(Get-ChildItem -LiteralPath $reportPath -Force -ErrorAction SilentlyContinue).Count -gt 0
                if ($hasContent) {
                    $destSubfolder = Join-Path -Path $runFolder -ChildPath ($target.Label -replace '[\\ ]', '_')
                    New-Item -ItemType Directory -Path $destSubfolder -Force -ErrorAction Stop | Out-Null
                    Get-ChildItem -LiteralPath $reportPath -Force -ErrorAction SilentlyContinue | ForEach-Object {
                        Move-ToArchive -SourcePath $_.FullName -ArchiveRunFolder $destSubfolder | Out-Null
                    }
                    LogInfo "Archived contents of $($target.Label)"
                    $movedAny = $true
                }
            } catch {
                LogWarn "Failed to archive $($target.Label): $($_.Exception.Message)"
            }
        }
        New-Item -ItemType Directory -Path $reportPath -Force -ErrorAction SilentlyContinue | Out-Null
    }

    # Generic catch-all for anything crash-adjacent that isn't one of the
    # named files above -- always archived (not gated behind a tickbox,
    # since it's a low-stakes safety net, not one of the named culprits) but
    # still moved, never deleted, same as everything else.
    #
    # Filtered with Where-Object on the extension, NOT Get-ChildItem's
    # -Include -- confirmed on a real permanent install that
    # -Include '*.crash','*.dmp' combined with -Recurse against a
    # -LiteralPath that doesn't itself end in a wildcard is silently
    # ignored by PowerShell (a known long-standing quirk), so this was
    # returning and archiving EVERY file in Preferences -- Preferences.cfg,
    # Library.cfg, Indexer.txt, PluginScanDb.txt, AddOns.txt, and more --
    # not just genuine .crash/.dmp files, on every single cleanup run.
    # Get-ChildItem's own extension-based filtering is what silently swept
    # Ableton's real, in-use config out of Preferences and into the
    # archive. Where-Object on $_.Extension has no such ambiguity.
    try {
        Get-ChildItem -LiteralPath $PreferencesPath -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in '.crash', '.dmp' } |
            ForEach-Object {
                if (Move-ToArchive -SourcePath $_.FullName -ArchiveRunFolder $runFolder) {
                    LogInfo "Archived stray crash artifact: $($_.Name)"
                    $movedAny = $true
                }
            }
    } catch {
        LogWarn "Generic crash-artifact sweep failed: $($_.Exception.Message)"
    }

    if (-not $movedAny) {
        Remove-ArchiveRunFolderIfEmpty -ArchiveRunFolder $runFolder
    } else {
        Clear-OldArchiveRuns -ArchiveRootPath $Settings.archivePath -RetentionCount $Settings.archiveRetentionCount
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines Clear-AbletonStartupBlockers. Dot-source it (Archive.ps1 and ActivityLog.ps1 must already be loaded)."
}
