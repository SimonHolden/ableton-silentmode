#Requires -Version 5.1
<#
.SYNOPSIS
    Suppresses (or restores) Windows' OWN native "<App> has stopped
    working" dialog -- a separate thing from anything Ableton-specific,
    since that dialog is hosted by WerFault.exe, a system process, not by
    Ableton itself.

.DESCRIPTION
    Machine-wide, so deliberately kept out of the Silent / Normal presets
    (per SilentModeConfig.ps1) -- flipping it is an explicit, standalone
    toggle, never a side effect of switching modes for a show.

    Reconcile-style like Set-AbletonOptions.ps1: enabling it sets the
    registry value, disabling it REMOVES the value entirely (rather than
    setting it to 0) so "off" genuinely means "back to whatever Windows
    shipped with", not "explicitly configured off".

    Writing to HKLM needs admin rights. The Ableton Silent Mode tray app is
    expected to run via a Scheduled Task set to "run with highest
    privileges" (see the installer), which launches it elevated with no UAC
    prompt -- but if it's ever run unelevated (e.g. during development),
    this fails safely: it logs a warning and leaves the registry untouched
    rather than crashing the tray app over one setting.

.NOTES
    Part of the Ableton Silent Mode toolkit. Requires ActivityLog.ps1 to
    already be dot-sourced.
#>

$script:WerRegistryPath = 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting'
$script:WerValueName    = 'DontShowUI'

function Set-WindowsErrorReportingSuppression {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$Enabled,
        [Parameter(Mandatory)] $Settings
    )

    $logArgs = @{ LogPath = $Settings.activityLogPath; MaxSizeKB = $Settings.activityLogMaxSizeKB; KeepCount = $Settings.activityLogKeepCount }

    try {
        if ($Enabled) {
            if (-not (Test-Path -LiteralPath $script:WerRegistryPath)) {
                New-Item -Path $script:WerRegistryPath -Force -ErrorAction Stop | Out-Null
            }
            $current = Get-ItemProperty -LiteralPath $script:WerRegistryPath -Name $script:WerValueName -ErrorAction SilentlyContinue
            if ($null -eq $current -or $current.$script:WerValueName -ne 1) {
                New-ItemProperty -LiteralPath $script:WerRegistryPath -Name $script:WerValueName -PropertyType DWord -Value 1 -Force -ErrorAction Stop | Out-Null
                Write-ActivityLog -Level Info -Message "Windows Error Reporting UI suppressed (DontShowUI=1)." @logArgs
            }
        } else {
            $current = Get-ItemProperty -LiteralPath $script:WerRegistryPath -Name $script:WerValueName -ErrorAction SilentlyContinue
            if ($null -ne $current -and ($current.PSObject.Properties.Name -contains $script:WerValueName)) {
                Remove-ItemProperty -LiteralPath $script:WerRegistryPath -Name $script:WerValueName -Force -ErrorAction Stop
                Write-ActivityLog -Level Info -Message "Windows Error Reporting UI restored to stock behaviour (DontShowUI removed)." @logArgs
            }
        }
    } catch {
        Write-ActivityLog -Level Warn -Message "Could not change Windows Error Reporting registry setting (needs admin rights -- is it running elevated?): $($_.Exception.Message)" @logArgs
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines Set-WindowsErrorReportingSuppression. Dot-source it (ActivityLog.ps1 must already be loaded)."
}
