#Requires -Version 5.1
<#
.SYNOPSIS
    Reconciles Ableton's hidden Preferences\Options.txt against
    $Settings.optionsFlags -- every flag is driven both ways, every run.

.DESCRIPTION
    Unlike a simple "add what's missing" approach, this makes each flag's
    line match its tickbox exactly on every pass:

      true  + line missing  -> line added
      true  + line present  -> left alone
      false + line present  -> line REMOVED
      false + line missing  -> left alone

    That two-way reconcile is what Normal actually needs: unticking a
    flag must genuinely restore stock Ableton behaviour (no
    DisableAutoBugReporting, no NoRestoreDocumentDialog, etc.) rather than
    just stopping future runs from re-adding it. Any line in Options.txt
    that isn't one of the flags in $Settings.optionsFlags -- a custom entry
    Simon or Ableton itself put there -- is never touched, never reordered,
    never duplicated-checked; it's simply not ours to manage.

    The flag set itself comes from $Settings.optionsFlags rather than a
    hardcoded list, so adding a new toggle to SilentModeConfig.ps1's defaults
    later is enough to have it managed here too -- no second place to edit.

.NOTES
    Part of the Ableton Silent Mode toolkit. Requires ActivityLog.ps1 to
    already be dot-sourced.
#>

function Set-AbletonOptions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$PreferencesPath,
        [Parameter(Mandatory)] $Settings   # full settings object from Get-WatchdogSettings
    )

    $logPath = $Settings.activityLogPath
    $logArgs = @{ LogPath = $logPath; MaxSizeKB = $Settings.activityLogMaxSizeKB; KeepCount = $Settings.activityLogKeepCount }
    function LogInfo($msg) { Write-ActivityLog -Message $msg -Level Info @logArgs }
    function LogWarn($msg) { Write-ActivityLog -Message $msg -Level Warn @logArgs }

    try {
        if (-not (Test-Path -LiteralPath $PreferencesPath)) {
            New-Item -ItemType Directory -Path $PreferencesPath -Force -ErrorAction Stop | Out-Null
            LogInfo "Created Preferences folder (first run on this Ableton version?): $PreferencesPath"
        }

        $optionsPath = Join-Path -Path $PreferencesPath -ChildPath 'Options.txt'
        $existingLines = if (Test-Path -LiteralPath $optionsPath) {
            @(Get-Content -LiteralPath $optionsPath -ErrorAction SilentlyContinue)
        } else {
            @()
        }

        $flagNames = @($Settings.optionsFlags.PSObject.Properties.Name)

        $added   = New-Object System.Collections.Generic.List[string]
        $removed = New-Object System.Collections.Generic.List[string]

        # Walk the file once, keeping every line that isn't one of our managed
        # flags exactly as-is (custom entries, comments, blank lines, whatever
        # casing they were originally in).
        $keptLines = New-Object System.Collections.Generic.List[string]
        foreach ($line in $existingLines) {
            $trimmed = $line.Trim()
            $matchedFlag = $flagNames | Where-Object { $_ -eq $trimmed } | Select-Object -First 1

            if ($null -eq $matchedFlag) {
                # Not one of ours -- leave it exactly where it is.
                $keptLines.Add($line)
                continue
            }

            $desired = [bool]$Settings.optionsFlags.$matchedFlag
            if ($desired) {
                # Wants to be on and already is -- keep this occurrence.
                $keptLines.Add($line)
            } else {
                # Wants to be off but the line is present -- drop it (and
                # silently collapse any accidental duplicates of it too).
                if (-not $removed.Contains($matchedFlag)) {
                    $removed.Add($matchedFlag)
                }
            }
        }

        # Anything that should be on but never appeared in the file at all.
        foreach ($flagName in $flagNames) {
            if (-not [bool]$Settings.optionsFlags.$flagName) { continue }
            $alreadyKept = $keptLines | Where-Object { $_.Trim() -eq $flagName }
            if (-not $alreadyKept) {
                $keptLines.Add($flagName)
                $added.Add($flagName)
            }
        }

        if ($added.Count -eq 0 -and $removed.Count -eq 0) {
            LogInfo "Options.txt already matches settings, no changes needed."
            return
        }

        Set-Content -LiteralPath $optionsPath -Value $keptLines -Encoding ASCII -ErrorAction Stop

        if ($added.Count -gt 0) {
            LogInfo ("Added Options.txt flag(s): {0}" -f ($added -join ', '))
        }
        if ($removed.Count -gt 0) {
            LogInfo ("Removed Options.txt flag(s): {0}" -f ($removed -join ', '))
        }
    } catch {
        LogWarn "Set-AbletonOptions failed: $($_.Exception.Message)"
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines Set-AbletonOptions (reconcile-style). Dot-source it (ActivityLog.ps1 must already be loaded)."
}
