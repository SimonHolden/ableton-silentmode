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

    # A bare major version counts too: program folders are often named by
    # edition ("Live 12 Suite"), and reading that as 0.0 made Live 11.3.21
    # look newer than Live 12 when both are installed.
    $versionMatch = [regex]::Match($VersionText, '\d+(\.\d+){0,3}')
    if ($versionMatch.Success) {
        $text = $versionMatch.Value
        if ($text -notmatch '\.') { $text += '.0' }
        try { return [version]$text } catch { return [version]'0.0' }
    }
    return [version]'0.0'
}

# Major version (11, 12, ...) of an installed Live exe: from the exe's own
# file version when it has one, else the first number in its folder name
# ("Live 12 Suite" -> 12). $null if neither gives one.
function Get-AbletonExeMajorVersion {
    param([Parameter(Mandatory)] $ExeCandidate)
    try {
        $major = (Get-Item -LiteralPath $ExeCandidate.ExePath -ErrorAction Stop).VersionInfo.FileMajorPart
        if ($major -gt 0) { return [int]$major }
    } catch {}
    if ($ExeCandidate.VersionFolder -match '(\d+)') { return [int]$Matches[1] }
    return $null
}

function Get-AbletonInstall {
    [CmdletBinding()]
    param(
        # Optional substring to prefer when multiple editions are installed
        # side by side (e.g. "Suite", "Standard", "Intro"). If not found,
        # falls back to whatever is newest.
        [string]$PreferEdition
    )

    $scan = Get-AbletonCandidates
    $exeCandidates = $scan.Exes
    $prefsCandidates = $scan.Prefs
    $appDataAbletonRoot = $scan.AppDataRoot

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

<#
.SYNOPSIS
    Every Preferences folder Silent Mode should look after: the newest one
    for each major version of Live that's actually installed.

.DESCRIPTION
    Several Live versions can sit side by side (say Live 11 and Live 12),
    and each keeps its own Preferences folder, so each needs its own crash
    files cleared and Options.txt flags set -- otherwise an older Live on
    the same machine still comes up with crash and recovery prompts.

    Within a major version only the newest folder counts: Ableton leaves the
    old point-release folders behind (12.3.6 next to 12.4.16) and never
    reads them again, so they're left alone.

    A major version is included only if a Live exe of that version is
    installed, so leftover Preferences from an uninstalled Live are ignored.
    If no exe is found at all (an unusual install location), this falls back
    to the single newest folder, which is what Get-AbletonInstall uses.

    Returns objects { Major, VersionText, PreferencesPath }, newest first.
#>
function Get-AbletonPreferencesTargets {
    [CmdletBinding()]
    param()

    $scan = Get-AbletonCandidates
    $prefs = @($scan.Prefs | Where-Object { $_.SortVersion.Major -gt 0 })
    if ($prefs.Count -eq 0) { return @() }

    $installedMajors = @($scan.Exes | ForEach-Object { Get-AbletonExeMajorVersion -ExeCandidate $_ } | Where-Object { $_ } | Sort-Object -Unique)

    $targets = @()
    foreach ($group in ($prefs | Group-Object -Property { $_.SortVersion.Major })) {
        $newest = $group.Group | Sort-Object -Property SortVersion, PrefsLastWrite -Descending | Select-Object -First 1
        $targets += [pscustomobject]@{
            Major           = [int]$group.Name
            VersionText     = $newest.VersionText
            SortVersion     = $newest.SortVersion
            PreferencesPath = $newest.PreferencesPath
        }
    }
    $targets = @($targets | Sort-Object -Property SortVersion -Descending)

    if ($installedMajors.Count -gt 0) {
        $targets = @($targets | Where-Object { $installedMajors -contains $_.Major })
    }
    if ($targets.Count -eq 0 -or $installedMajors.Count -eq 0) {
        # Nothing matched an installed exe (or no exe found): keep the old
        # single-folder behaviour rather than managing nothing.
        $all = @($prefs | Sort-Object -Property SortVersion, PrefsLastWrite -Descending)
        $top = $all[0]
        return @([pscustomobject]@{ Major = $top.SortVersion.Major; VersionText = $top.VersionText; SortVersion = $top.SortVersion; PreferencesPath = $top.PreferencesPath })
    }
    return $targets
}

# Both scans, shared by Get-AbletonInstall and Get-AbletonPreferencesTargets.
function Get-AbletonCandidates {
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

    return [pscustomobject]@{
        Exes        = @($exeCandidates)
        Prefs       = @($prefsCandidates)
        AppDataRoot = $appDataAbletonRoot
    }
}

# Allow running this file directly for a quick manual check, e.g.:
#   pwsh -File Find-AbletonInstall.ps1
if ($MyInvocation.InvocationName -ne '.') {
    Get-AbletonInstall | Format-List
}
