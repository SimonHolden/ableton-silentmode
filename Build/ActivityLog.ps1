#Requires -Version 5.1
<#
.SYNOPSIS
    Ableton Silent Mode's own activity history -- separate from Ableton's
    Log.txt and separate from the archive of quarantined crash files.

.DESCRIPTION
    A single rolling text file recording what the app did: started up,
    noticed Ableton is a different version than last time (and where it's
    now pointing), ran a cleanup pass and what it touched, added or removed
    an Options.txt flag, a Silent/Normal mode switch, Ableton launching or
    exiting, anything the popup dialog safety net caught. The point is a
    plain-English audit trail you can open and read, not a debug dump.

    Rotates by size rather than time, since "how much happened" is a better
    proxy for "how big should this get" than "how many days" for a tool that
    might sit quiet for a week then have a busy night of crash recoveries.

.NOTES
    Part of the Ableton Silent Mode toolkit.
#>

function Write-ActivityLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Message,
        [ValidateSet('Info', 'Warn', 'Error')] [string]$Level = 'Info',
        [Parameter(Mandatory)] [string]$LogPath,
        [int]$MaxSizeKB = 4096,
        [int]$KeepCount = 5
    )

    try {
        $dir = Split-Path -Path $LogPath -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        }

        if ((Test-Path -LiteralPath $LogPath)) {
            $sizeKB = (Get-Item -LiteralPath $LogPath).Length / 1KB
            if ($sizeKB -ge $MaxSizeKB) {
                Invoke-ActivityLogRotation -LogPath $LogPath -KeepCount $KeepCount
            }
        }

        $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level.ToUpperInvariant(), $Message
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 -ErrorAction Stop
        Write-Verbose $line
    } catch {
        # The activity log is diagnostic, not load-bearing -- a logging
        # failure should never take down the thing it's trying to describe.
        Write-Verbose "Write-ActivityLog failed: $($_.Exception.Message)"
    }
}

function Invoke-ActivityLogRotation {
    param(
        [Parameter(Mandatory)] [string]$LogPath,
        [int]$KeepCount = 5
    )

    # Shift activity.log.(N-1) -> activity.log.N, ..., activity.log -> activity.log.1
    for ($i = $KeepCount - 1; $i -ge 1; $i--) {
        $src = "$LogPath.$i"
        $dst = "$LogPath.$($i + 1)"
        if (Test-Path -LiteralPath $src) {
            Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction SilentlyContinue
        }
    }
    if (Test-Path -LiteralPath $LogPath) {
        Move-Item -LiteralPath $LogPath -Destination "$LogPath.1" -Force -ErrorAction SilentlyContinue
    }

    # Anything beyond KeepCount that's still hanging around (e.g. KeepCount
    # was lowered since last run) gets cleaned up rather than left orphaned.
    $oldest = "$LogPath.$($KeepCount + 1)"
    if (Test-Path -LiteralPath $oldest) {
        Remove-Item -LiteralPath $oldest -Force -ErrorAction SilentlyContinue
    }
}

function Clear-ActivityLog {
    param([Parameter(Mandatory)] [string]$LogPath)
    # -Path (not -LiteralPath) is required here specifically because we WANT
    # the trailing "*" to glob-match activity.log, activity.log.1, .2, etc.
    # -LiteralPath would treat "*" as a literal character in the filename,
    # match nothing, and silently "succeed" at deleting zero files.
    Get-Item -Path "$LogPath*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines Write-ActivityLog and friends. Dot-source it."
}
