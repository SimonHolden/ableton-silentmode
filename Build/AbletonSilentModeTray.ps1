#Requires -Version 5.1
<#
.SYNOPSIS
    Ableton Silent Mode -- the system tray app itself.

.DESCRIPTION
    Sits in the tray and does exactly one job: make sure that whenever
    Ableton gets launched (by Chataigne, not by this app), it comes up
    completely silent -- no crash-report screen, no "restore this
    document?" prompt, nothing that needs a click. It does this by:

      - Running a cleanup pass (archive, never delete) at its own startup
        and again every time it notices Ableton has exited, so the next
        launch is always ready.
      - Re-detecting the current Ableton install on every tick, so a
        version update (which changes the install folder) is picked up
        automatically and logged, never silently missed.
      - Watching for stray popups while Ableton is running as a safety net,
        for anything not already covered by the two fixes above.

    Every tickbox that controls what it's allowed to touch lives in
    Settings, and Silent / Normal are just one-click presets over those
    same tickboxes -- never a separately stored "mode" that could drift
    out of sync with what's actually ticked.

    This script assumes every other .ps1 module in this project (or their
    combined, PS2EXE-compiled form) has already been dot-sourced/loaded:
    Find-AbletonInstall, SilentModeConfig, ActivityLog, Archive,
    Clear-AbletonState, Set-AbletonOptions, SilentModeEngine, DialogSafetyNet,
    WindowsErrorReporting, TrayIcons. See Build-AbletonSilentMode.ps1.

    Must run STA (WinForms requirement). Build-AbletonSilentMode.ps1 compiles this
    with ps2exe's -STA switch; if you ever run the combined .ps1 directly
    with plain `powershell -File`, Windows PowerShell's console host is STA
    by default, but pwsh (PowerShell 7) is not -- launch it with
    `pwsh -sta -File ...` in that case.

.NOTES
    Part of the Ableton Silent Mode toolkit.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

# Never let an unhandled exception in a click handler or timer tick put up
# .NET's own "unhandled exception" dialog -- that would be exactly the kind
# of must-click popup this whole tool exists to eliminate. Log it and keep
# the tray app alive instead.
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$script:DataDir      = Join-Path -Path $env:ProgramData -ChildPath 'Ableton Silent Mode'
$script:SettingsPath = Join-Path -Path $script:DataDir -ChildPath 'settings.json'
$script:StatePath    = Join-Path -Path $script:DataDir -ChildPath 'state.json'

# ---------------------------------------------------------------------------
# Single-instance guard -- launched twice by accident (a manual double-click
# on top of the logon task, say) should never fight itself over cleanup or
# show two tray icons. Fails silently (no popup) if already running.
# ---------------------------------------------------------------------------
$script:CreatedNewMutex = $false
$script:SingleInstanceMutex = New-Object System.Threading.Mutex($true, 'Global\AbletonSilentModeSingleInstance', [ref]$script:CreatedNewMutex)
if (-not $script:CreatedNewMutex) {
    exit 0
}

# ---------------------------------------------------------------------------
# Settings & state
# ---------------------------------------------------------------------------
$script:Settings = Get-WatchdogSettings -SettingsPath $script:SettingsPath
if (-not (Test-Path -LiteralPath $script:SettingsPath)) {
    Save-WatchdogSettings -Settings $script:Settings -SettingsPath $script:SettingsPath
}
$script:State = Get-WatchdogState -StatePath $script:StatePath

# Reset on every Ableton launch (see the timer tick below) so a dialog from
# a previous run is never remembered as "already handled" for a new one.
$script:HandledDialogWindows = New-Object 'System.Collections.Generic.HashSet[IntPtr]'

function Write-TrayLog {
    param(
        [ValidateSet('Info', 'Warn', 'Error')] [string]$Level = 'Info',
        [Parameter(Mandatory)] [string]$Message
    )
    Write-ActivityLog -Message $Message -Level $Level -LogPath $script:Settings.activityLogPath `
        -MaxSizeKB $script:Settings.activityLogMaxSizeKB -KeepCount $script:Settings.activityLogKeepCount
}

# ---------------------------------------------------------------------------
# Tray UI plumbing
# ---------------------------------------------------------------------------
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
# A plain green ring for Normal, a crossed-out speech bubble for Silent
# (and Custom -- see TrayIcons.ps1 for why). Set once here from whatever
# Settings already say so there's never a frame showing the wrong icon, then
# kept in sync by Update-TrayDisplay on every mode/settings change below.
$notifyIcon.Icon = Get-WatchdogTrayIcon -ModeLabel (Get-WatchdogModeLabel -Settings $script:Settings)
$notifyIcon.Visible = $true

$contextMenu = New-Object System.Windows.Forms.ContextMenuStrip

$statusMenuItem = New-Object System.Windows.Forms.ToolStripMenuItem
$statusMenuItem.Enabled = $false
[void]$contextMenu.Items.Add($statusMenuItem)
[void]$contextMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

function Get-TrayStatusText {
    $modeLabel = Get-WatchdogModeLabel -Settings $script:Settings
    $install = Get-AbletonInstall -PreferEdition $script:Settings.preferEdition
    $versionPart = if ($install) { "Live $($install.VersionText)" } else { 'not detected' }
    return "$modeLabel - $versionPart"
}

function Update-TrayDisplay {
    $modeLabel = Get-WatchdogModeLabel -Settings $script:Settings
    $status = Get-TrayStatusText
    $tooltip = "Ableton Silent Mode: $status"
    # NotifyIcon.Text is limited to 63 characters on classic Windows Forms.
    if ($tooltip.Length -gt 63) { $tooltip = $tooltip.Substring(0, 60) + '...' }
    $notifyIcon.Text = $tooltip
    $notifyIcon.Icon = Get-WatchdogTrayIcon -ModeLabel $modeLabel
    $statusMenuItem.Text = $status
}

# Applies a settings change immediately and safely, regardless of whether
# Ableton happens to be running right now:
#   - Options.txt is always reconciled (just a text file, harmless to touch
#     even mid-session -- Ableton only reads it at its own startup).
#   - The archive/crash-file cleanup pass only runs when Ableton is NOT
#     currently running, since it includes a stray-process kill step that
#     would be dangerous to fire during a live show.
function Save-AndApplySettings {
    param(
        [Parameter(Mandatory)] $NewSettings,
        [string]$Reason = 'Settings saved.'
    )

    Save-WatchdogSettings -Settings $NewSettings -SettingsPath $script:SettingsPath
    $script:Settings = $NewSettings
    Write-TrayLog -Level Info -Message $Reason
    Set-WindowsErrorReportingSuppression -Enabled ([bool]$script:Settings.suppressWindowsErrorReporting) -Settings $script:Settings

    $install = Get-AbletonInstall -PreferEdition $script:Settings.preferEdition
    if ($install -and (Test-Path -LiteralPath $install.PreferencesPath)) {
        Set-AbletonOptions -PreferencesPath $install.PreferencesPath -Settings $script:Settings
        if (-not (Test-AbletonRunning -Install $install)) {
            Clear-AbletonStartupBlockers -PreferencesPath $install.PreferencesPath -Settings $script:Settings -RunLabel 'settings-applied'
        }
    }

    Update-TrayDisplay
}

$showModeItem = New-Object System.Windows.Forms.ToolStripMenuItem
$showModeItem.Text = 'Silent'
$showModeItem.Add_Click({
    $updated = Set-ShowModePreset -Settings $script:Settings
    Save-AndApplySettings -NewSettings $updated -Reason 'Mode switched to Silent via tray menu.'
})
[void]$contextMenu.Items.Add($showModeItem)

$normalModeItem = New-Object System.Windows.Forms.ToolStripMenuItem
$normalModeItem.Text = 'Normal'
$normalModeItem.Add_Click({
    $updated = Set-NormalModePreset -Settings $script:Settings
    Save-AndApplySettings -NewSettings $updated -Reason 'Mode switched to Normal via tray menu.'
})
[void]$contextMenu.Items.Add($normalModeItem)

[void]$contextMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

# ---------------------------------------------------------------------------
# Settings dialog
# ---------------------------------------------------------------------------
function Show-SettingsDialog {
    $working = $script:Settings | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    $working = Merge-WatchdogSettings -Base (Get-DefaultWatchdogSettings) -Overrides $working

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Ableton Silent Mode Settings'
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.ClientSize = New-Object System.Drawing.Size(540, 200)
    $form.AutoScroll = $true

    $y = 10

    $labelCleanup = New-Object System.Windows.Forms.Label
    $labelCleanup.Text = 'Cleanup actions (what gets archived -- never deleted -- around each Ableton run):'
    $labelCleanup.SetBounds(10, $y, 510, 20)
    [void]$form.Controls.Add($labelCleanup)
    $y += 24

    $cleanupLabels = [ordered]@{
        clearCrashDetection    = 'Crash detection marker (CrashDetection.cfg)'
        clearCrashRecoveryInfo = 'Crash recovery info (CrashRecoveryInfo.cfg)'
        clearUndoCfg           = 'Undo history (Undo.cfg) -- leave OFF to keep undo history during normal work'
        clearCrashFolder       = 'Preferences\Crash folder'
        resetLiveReportsTemp   = 'Live Reports\Temp'
        resetLiveReportsUsage  = 'Live Reports\Usage'
        archiveLogTxt          = "Ableton's own Log.txt"
    }
    $cleanupChecks = @{}
    foreach ($key in $cleanupLabels.Keys) {
        $cb = New-Object System.Windows.Forms.CheckBox
        $cb.Text = $cleanupLabels[$key]
        $cb.Checked = [bool]$working.cleanupActions.$key
        $cb.SetBounds(24, $y, 490, 20)
        $cb.AutoSize = $false
        [void]$form.Controls.Add($cb)
        $cleanupChecks[$key] = $cb
        $y += 22
    }

    $y += 10
    $labelOptions = New-Object System.Windows.Forms.Label
    $labelOptions.Text = 'Options.txt flags (ticked = line added, unticked = line actively removed):'
    $labelOptions.SetBounds(10, $y, 510, 20)
    [void]$form.Controls.Add($labelOptions)
    $y += 24

    $optionsLabels = [ordered]@{
        DisableAutoBugReporting = 'Disable crash-report screen (DisableAutoBugReporting)'
        NoRestoreDocumentDialog = "Disable 'restore this document?' prompt (NoRestoreDocumentDialog)"
        DisableUpdateOverviews  = "Disable 'what's new' screen after updates (DisableUpdateOverviews)"
        DontLogExceptions       = 'Stop logging exceptions to Log.txt (DontLogExceptions)'
    }
    $optionsChecks = @{}
    foreach ($key in $optionsLabels.Keys) {
        $cb = New-Object System.Windows.Forms.CheckBox
        $cb.Text = $optionsLabels[$key]
        $cb.Checked = [bool]$working.optionsFlags.$key
        $cb.SetBounds(24, $y, 490, 20)
        $cb.AutoSize = $false
        [void]$form.Controls.Add($cb)
        $optionsChecks[$key] = $cb
        $y += 22
    }

    $y += 10
    $werCheck = New-Object System.Windows.Forms.CheckBox
    $werCheck.Text = "Suppress Windows' own crash-dialog popup (machine-wide, all apps)"
    $werCheck.Checked = [bool]$working.suppressWindowsErrorReporting
    $werCheck.SetBounds(10, $y, 510, 20)
    $werCheck.AutoSize = $false
    [void]$form.Controls.Add($werCheck)
    $y += 24

    $dlgCheck = New-Object System.Windows.Forms.CheckBox
    $dlgCheck.Text = 'Enable popup dialog safety net (catches any dialog Ableton still manages to show)'
    $dlgCheck.Checked = [bool]$working.dialogWatchdogEnabled
    $dlgCheck.SetBounds(10, $y, 510, 20)
    $dlgCheck.AutoSize = $false
    [void]$form.Controls.Add($dlgCheck)
    $y += 30

    $labelArchive = New-Object System.Windows.Forms.Label
    $labelArchive.Text = 'Archive folder (anything removed above is moved here, never deleted):'
    $labelArchive.SetBounds(10, $y, 510, 20)
    [void]$form.Controls.Add($labelArchive)
    $y += 22

    $archiveBox = New-Object System.Windows.Forms.TextBox
    $archiveBox.Text = $working.archivePath
    $archiveBox.SetBounds(10, $y, 400, 22)
    [void]$form.Controls.Add($archiveBox)

    $browseButton = New-Object System.Windows.Forms.Button
    $browseButton.Text = 'Browse...'
    $browseButton.SetBounds(420, ($y - 1), 100, 24)
    $browseButton.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        if (Test-Path -LiteralPath $archiveBox.Text) { $dlg.SelectedPath = $archiveBox.Text }
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $archiveBox.Text = $dlg.SelectedPath
        }
    }.GetNewClosure())
    [void]$form.Controls.Add($browseButton)
    $y += 30

    $retentionLabel = New-Object System.Windows.Forms.Label
    $retentionLabel.Text = 'Keep this many past cleanup runs in the archive:'
    $retentionLabel.SetBounds(10, $y, 300, 20)
    [void]$form.Controls.Add($retentionLabel)

    $retentionUpDown = New-Object System.Windows.Forms.NumericUpDown
    $retentionUpDown.Minimum = 1
    $retentionUpDown.Maximum = 9999
    $retentionUpDown.Value = [Math]::Max(1, [int]$working.archiveRetentionCount)
    $retentionUpDown.SetBounds(320, ($y - 2), 80, 22)
    [void]$form.Controls.Add($retentionUpDown)
    $y += 34

    $openArchiveButton = New-Object System.Windows.Forms.Button
    $openArchiveButton.Text = 'Open Archive Folder'
    $openArchiveButton.SetBounds(10, $y, 165, 26)
    $openArchiveButton.Add_Click({
        try {
            if (-not (Test-Path -LiteralPath $archiveBox.Text)) {
                New-Item -ItemType Directory -Path $archiveBox.Text -Force -ErrorAction Stop | Out-Null
            }
            Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$($archiveBox.Text)`""
        } catch {
            [System.Windows.Forms.MessageBox]::Show("Could not open that folder:`n$($_.Exception.Message)", 'Ableton Silent Mode', 'OK', 'Error') | Out-Null
        }
    }.GetNewClosure())
    [void]$form.Controls.Add($openArchiveButton)

    $clearArchiveButton = New-Object System.Windows.Forms.Button
    $clearArchiveButton.Text = 'Clear Archive Now'
    $clearArchiveButton.SetBounds(185, $y, 165, 26)
    $clearArchiveButton.Add_Click({
        $confirm = [System.Windows.Forms.MessageBox]::Show("Permanently delete everything currently in:`n$($archiveBox.Text)`n`nThis cannot be undone.", 'Ableton Silent Mode', 'YesNo', 'Warning')
        if ($confirm -eq [System.Windows.Forms.DialogResult]::Yes) {
            Clear-ArchiveAll -ArchiveRootPath $archiveBox.Text
            Write-TrayLog -Level Info -Message 'Archive folder cleared by user from Settings dialog.'
            [System.Windows.Forms.MessageBox]::Show('Archive folder cleared.', 'Ableton Silent Mode', 'OK', 'Information') | Out-Null
        }
    }.GetNewClosure())
    [void]$form.Controls.Add($clearArchiveButton)
    $y += 40

    $saveButton = New-Object System.Windows.Forms.Button
    $saveButton.Text = 'Save'
    $saveButton.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $saveButton.SetBounds(345, $y, 90, 30)
    [void]$form.Controls.Add($saveButton)
    $form.AcceptButton = $saveButton

    $cancelButton = New-Object System.Windows.Forms.Button
    $cancelButton.Text = 'Cancel'
    $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $cancelButton.SetBounds(440, $y, 90, 30)
    [void]$form.Controls.Add($cancelButton)
    $form.CancelButton = $cancelButton

    $y += 42
    $form.ClientSize = New-Object System.Drawing.Size(540, $y)

    $dialogResult = $form.ShowDialog()
    if ($dialogResult -ne [System.Windows.Forms.DialogResult]::OK) { return }

    foreach ($key in $cleanupChecks.Keys) { $working.cleanupActions.$key = $cleanupChecks[$key].Checked }
    foreach ($key in $optionsChecks.Keys) { $working.optionsFlags.$key = $optionsChecks[$key].Checked }
    $working.suppressWindowsErrorReporting = $werCheck.Checked
    $working.dialogWatchdogEnabled         = $dlgCheck.Checked
    $working.archivePath                   = $archiveBox.Text
    $working.archiveRetentionCount         = [int]$retentionUpDown.Value

    Save-AndApplySettings -NewSettings $working -Reason 'Settings saved via Settings dialog.'
}

$settingsItem = New-Object System.Windows.Forms.ToolStripMenuItem
$settingsItem.Text = 'Settings...'
$settingsItem.Add_Click({ Show-SettingsDialog })
[void]$contextMenu.Items.Add($settingsItem)

$viewLogItem = New-Object System.Windows.Forms.ToolStripMenuItem
$viewLogItem.Text = 'View Activity Log'
$viewLogItem.Add_Click({
    try {
        $logPath = $script:Settings.activityLogPath
        $logDir = Split-Path -Path $logPath -Parent
        if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop | Out-Null }
        if (-not (Test-Path -LiteralPath $logPath)) { Set-Content -LiteralPath $logPath -Value '' -Encoding UTF8 -ErrorAction Stop }
        Start-Process -FilePath 'notepad.exe' -ArgumentList "`"$logPath`""
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Could not open the activity log:`n$($_.Exception.Message)", 'Ableton Silent Mode', 'OK', 'Error') | Out-Null
    }
})
[void]$contextMenu.Items.Add($viewLogItem)

$clearLogItem = New-Object System.Windows.Forms.ToolStripMenuItem
$clearLogItem.Text = 'Clear Activity Log'
$clearLogItem.Add_Click({
    $confirm = [System.Windows.Forms.MessageBox]::Show("Clear the app's own activity log?`n`nThis only affects its history -- never your Ableton files.", 'Ableton Silent Mode', 'YesNo', 'Question')
    if ($confirm -eq [System.Windows.Forms.DialogResult]::Yes) {
        Clear-ActivityLog -LogPath $script:Settings.activityLogPath
    }
})
[void]$contextMenu.Items.Add($clearLogItem)

[void]$contextMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$browseArchiveItem = New-Object System.Windows.Forms.ToolStripMenuItem
$browseArchiveItem.Text = 'Browse Archive Folder'
$browseArchiveItem.Add_Click({
    try {
        if (-not (Test-Path -LiteralPath $script:Settings.archivePath)) {
            New-Item -ItemType Directory -Path $script:Settings.archivePath -Force -ErrorAction Stop | Out-Null
        }
        Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$($script:Settings.archivePath)`""
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Could not open the archive folder:`n$($_.Exception.Message)", 'Ableton Silent Mode', 'OK', 'Error') | Out-Null
    }
})
[void]$contextMenu.Items.Add($browseArchiveItem)

$clearArchiveItem = New-Object System.Windows.Forms.ToolStripMenuItem
$clearArchiveItem.Text = 'Clear Archive'
$clearArchiveItem.Add_Click({
    $confirm = [System.Windows.Forms.MessageBox]::Show("Permanently delete everything in the archive folder?`n`nThis is the one place removed crash/undo files are kept -- once cleared they're gone for good.", 'Ableton Silent Mode', 'YesNo', 'Warning')
    if ($confirm -eq [System.Windows.Forms.DialogResult]::Yes) {
        Clear-ArchiveAll -ArchiveRootPath $script:Settings.archivePath
        Write-TrayLog -Level Info -Message 'Archive folder cleared by user from tray menu.'
    }
})
[void]$contextMenu.Items.Add($clearArchiveItem)

[void]$contextMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$exitItem = New-Object System.Windows.Forms.ToolStripMenuItem
$exitItem.Text = 'Exit'
$exitItem.Add_Click({
    # Exiting the app must never touch a currently-running Ableton -- this
    # only stops the tray app watching it.
    Write-TrayLog -Level Info -Message 'Ableton Silent Mode exiting (user chose Exit from tray menu).'
    $script:Timer.Stop()
    $notifyIcon.Visible = $false
    $notifyIcon.Dispose()
    [System.Windows.Forms.Application]::Exit()
})
[void]$contextMenu.Items.Add($exitItem)

$notifyIcon.ContextMenuStrip = $contextMenu

# ---------------------------------------------------------------------------
# Global safety net: log and swallow anything that would otherwise surface
# as a popup or silently kill the tray app.
# ---------------------------------------------------------------------------
[System.Windows.Forms.Application]::add_ThreadException({
    param($senderObj, $e)
    try { Write-TrayLog -Level Error -Message "Unhandled UI exception (contained, app kept running): $($e.Exception.Message)" } catch {}
})
[System.AppDomain]::CurrentDomain.add_UnhandledException({
    param($senderObj, $e)
    try { Write-TrayLog -Level Error -Message "Unhandled background exception: $($e.ExceptionObject)" } catch {}
})

# ---------------------------------------------------------------------------
# Startup
# ---------------------------------------------------------------------------
Write-TrayLog -Level Info -Message '=== Ableton Silent Mode starting up ==='
Set-WindowsErrorReportingSuppression -Enabled ([bool]$script:Settings.suppressWindowsErrorReporting) -Settings $script:Settings
Invoke-WatchdogStartupCleanup -Settings $script:Settings -State $script:State | Out-Null
Save-WatchdogState -State $script:State -StatePath $script:StatePath
Update-TrayDisplay

# ---------------------------------------------------------------------------
# Main loop: one timer drives version-change detection, launch/exit
# detection (+ the cleanup pass that belongs to an exit), and the popup
# dialog safety net while Ableton is running -- all in this single
# UI-thread tick rather than a second background process, unlike the old
# toolkit.
# ---------------------------------------------------------------------------
$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = [Math]::Max(500, [int]$script:Settings.pollIntervalSeconds * 1000)
$script:Timer.Add_Tick({
    try {
        $tick = Invoke-WatchdogTick -Settings $script:Settings -State $script:State
        Save-WatchdogState -State $script:State -StatePath $script:StatePath

        if ($tick.JustLaunched) {
            # Fresh Ableton session -- don't carry over "already handled"
            # dialog window handles from any previous run.
            $script:HandledDialogWindows.Clear()
        }

        if ($tick.VersionChanged -or $tick.JustLaunched -or $tick.JustExited) {
            Update-TrayDisplay
        }

        if ($tick.IsRunning -and $script:Settings.dialogWatchdogEnabled) {
            Invoke-DialogWatchdogScan -Settings $script:Settings -HandledWindows $script:HandledDialogWindows
        }
    } catch {
        try { Write-TrayLog -Level Error -Message "Timer tick failed (contained, app kept running): $($_.Exception.Message)" } catch {}
    }
})
$script:Timer.Start()

[System.Windows.Forms.Application]::Run()

# Application.Run() only returns after Application.Exit() (the Exit menu
# item above) -- release the single-instance mutex cleanly on the way out.
try { $script:SingleInstanceMutex.ReleaseMutex() } catch {}
