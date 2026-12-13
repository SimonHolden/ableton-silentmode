#Requires -Version 5.1
<#
.SYNOPSIS
    Locates the currently installed Ableton Live version and resolves its
    executable and Preferences folder paths.

.DESCRIPTION
    Ableton's own installer (and its own auto-updater) can put a Live
    installation under either "C:\ProgramData\Ableton" or
    "C:\Program Files\Ableton" depending on how it was originally installed.

    Two things are scanned INDEPENDENTLY, on every call, rather than one
    being derived from the other:

      - The installed PROGRAM (exe), under ProgramData / Program Files.
        On a real machine this folder is sometimes named generically by
        edition (e.g. "Live 12 Suite") and stays that way across minor
        updates -- it does not necessarily get a new folder per build.

      - The PREFERENCES folder actually in use, under
        %APPDATA%\Ableton. This one DOES get a new, precisely
        build-numbered folder on every update (e.g. "Live 12.3.6" ->
        "Live 12.3.7" -> "Live 12.4"), and Ableton leaves the old ones
        behind rather than cleaning them up. The newest one present is the
        one actually in use.

    Earlier versions of this function derived the Preferences path by
    reusing the Program folder's version-folder NAME (assuming the two
    always match) -- confirmed on a real permanent-install machine to be
    wrong: the Program folder stayed "Live 12 Suite" across several point
    updates while four different dated Preferences folders piled up under
    %APPDATA%. That mismatch meant every Options.txt write silently
    targeted a Preferences folder that didn't exist. Scanning both
    independently and taking each one's own newest match is what makes
    this correct regardless of which naming scheme a given install uses.

    Nothing here is ever cached -- Get-AbletonInstall is called fresh at
    the moment it's needed, every time, which is what makes the whole setup
    survive an Ableton update with zero maintenance.

.NOTES
    Part of the Ableton Silent Mode toolkit.
#>

function ConvertTo-SortableAbletonVersion {
    param([string]$VersionText)

    $versionMatch = [regex]::Match($VersionText, '\d+(\.\d+){1,3}')
    if ($versionMatch.Success) {
        try { return [version]$versionMatch.Value } catch { return [version]'0.0' }
    }
    return [version]'0.0'
}

function Get-AbletonInstall {
    [CmdletBinding()]
    param(
        # Optional substring to prefer when multiple editions are installed
        # side by side (e.g. "Suite", "Standard", "Intro"). If not found,
        # falls back to whatever is newest.
        [string]$PreferEdition
    )

    # --- Scan 1: the installed program (exe) under ProgramData / Program Files ---
    $programRoots = @(
        (Join-Path $env:ProgramData 'Ableton'),
        (Join-Path $env:ProgramFiles 'Ableton')
    )
    if (${env:ProgramFiles(x86)}) {
        $programRoots += (Join-Path ${env:ProgramFiles(x86)} 'Ableton')
    }

    $exeCandidates = @()
    foreach ($root in $programRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }

        $liveDirs = Get-ChildItem -LiteralPath $root -Directory -Filter 'Live *' -ErrorAction SilentlyContinue
        foreach ($liveDir in $liveDirs) {
            $programDir = Join-Path $liveDir.FullName 'Program'
            if (-not (Test-Path -LiteralPath $programDir)) { continue }

            $exes = Get-ChildItem -LiteralPath $programDir -Filter 'Ableton Live*.exe' -File -ErrorAction SilentlyContinue
            foreach ($exe in $exes) {
                $versionText = ($liveDir.Name -replace '^Live\s+', '')
                $exeCandidates += [pscustomobject]@{
                    ExePath       = $exe.FullName
                    ExeName       = $exe.Name
                    VersionFolder = $liveDir.Name        # e.g. "Live 12 Suite" or "Live 12.1.5"
                    VersionText   = $versionText
                    SortVersion   = ConvertTo-SortableAbletonVersion -VersionText $versionText
                    InstallRoot   = $root
                }
            }
        }
    }

    # --- Scan 2: the Preferences folder actually in use, under %APPDATA%\Ableton,
    # found on its own terms -- NOT assumed to share a name with anything above. ---
    $prefsCandidates = @()
    $appDataAbletonRoot = if ($env:APPDATA) { Join-Path -Path $env:APPDATA -ChildPath 'Ableton' } else { $null }
    if ($appDataAbletonRoot -and (Test-Path -LiteralPath $appDataAbletonRoot)) {
        $prefLiveDirs = Get-ChildItem -LiteralPath $appDataAbletonRoot -Directory -Filter 'Live *' -ErrorAction SilentlyContinue
        foreach ($liveDir in $prefLiveDirs) {
            $prefsPath = Join-Path -Path $liveDir.FullName -ChildPath 'Preferences'
            if (-not (Test-Path -LiteralPath $prefsPath)) { continue }

            $versionText = ($liveDir.Name -replace '^Live\s+', '')
            $prefsCandidates += [pscustomobject]@{
                VersionFolder    = $liveDir.Name
                VersionText      = $versionText
                SortVersion      = ConvertTo-SortableAbletonVersion -VersionText $versionText
                PreferencesPath  = $prefsPath
                PrefsLastWrite   = $liveDir.LastWriteTime
            }
        }
    }

    if (-not $exeCandidates -and -not $prefsCandidates) {
        return $null
    }

    $orderedExe = $exeCandidates | Sort-Object -Property SortVersion -Descending

    $chosenExe = $null
    if ($PreferEdition -and $orderedExe) {
        $chosenExe = $orderedExe | Where-Object { $_.ExeName -like "*$PreferEdition*" } | Select-Object -First 1
    }
    if (-not $chosenExe) { $chosenExe = $orderedExe | Select-Object -First 1 }

    # Newest by parsed version number; if several tie (or don't parse as a
    # version at all, e.g. a hypothetical non-numeric folder), fall back to
    # whichever was written to most recently -- that's still a reasonable
    # proxy for "the one actually in use" when version text alone can't
    # decide it.
    $chosenPrefs = $prefsCandidates |
        Sort-Object -Property SortVersion, PrefsLastWrite -Descending |
        Select-Object -First 1

    if (-not $chosenExe -and -not $chosenPrefs) {
        return $null
    }

    # Prefer the independently-detected newest Preferences folder. Only fall
    # back to deriving it from the exe's own version-folder name when the
    # independent scan found nothing there at all -- this keeps a simpler
    # install (where the two really do share a name) working exactly as
    # before, while fixing the mismatched case above.
    $preferencesPath = if ($chosenPrefs) {
        $chosenPrefs.PreferencesPath
    } elseif ($chosenExe -and $appDataAbletonRoot) {
        Join-Path -Path (Join-Path -Path $appDataAbletonRoot -ChildPath $chosenExe.VersionFolder) -ChildPath 'Preferences'
    } else {
        $null
    }

    [pscustomobject]@{
        ExePath         = if ($chosenExe) { $chosenExe.ExePath } else { $null }
        ExeName         = if ($chosenExe) { $chosenExe.ExeName } else { $null }
        VersionFolder   = if ($chosenExe) { $chosenExe.VersionFolder } elseif ($chosenPrefs) { $chosenPrefs.VersionFolder } else { $null }
        # Prefer the Preferences folder's own version text when we have one --
        # it's the more precise, build-exact indicator of what's actually
        # running (e.g. "12.4" rather than a generic edition folder name).
        VersionText     = if ($chosenPrefs) { $chosenPrefs.VersionText } elseif ($chosenExe) { $chosenExe.VersionText } else { $null }
        SortVersion     = if ($chosenPrefs) { $chosenPrefs.SortVersion } elseif ($chosenExe) { $chosenExe.SortVersion } else { [version]'0.0' }
        InstallRoot     = if ($chosenExe) { $chosenExe.InstallRoot } else { $null }
        PreferencesPath = $preferencesPath
    }
}

# Allow running this file directly for a quick manual check, e.g.:
#   pwsh -File Find-AbletonInstall.ps1
if ($MyInvocation.InvocationName -ne '.') {
    Get-AbletonInstall | Format-List
}
