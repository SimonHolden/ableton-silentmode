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

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$script:DataDir      = Join-Path -Path $env:ProgramData -ChildPath 'Ableton Silent Mode'
$script:SettingsPath = Join-Path -Path $script:DataDir -ChildPath 'settings.json'
$script:StatePath    = Join-Path -Path $script:DataDir -ChildPath 'state.json'

# Stamped into the combined script by Build-AbletonSilentMode.ps1. Running
# the modules straight from source has no version, so treat that as 0.0.0.
if (-not $script:AppVersion) { $script:AppVersion = '0.0.0' }

# ---------------------------------------------------------------------------
# Command line (see CommandLine.ps1): --preset silent|normal, --status.
# Handled before the single-instance guard and any UI, so these return
# quickly and never show a window or a second tray icon.
# ---------------------------------------------------------------------------
$script:CommandLine = Get-CommandLineRequest -Arguments $args
if ($script:CommandLine) {
    switch ($script:CommandLine.Action) {
        'Error' {
            Write-CommandLineOutput "error: $($script:CommandLine.Message)"
            exit 2
        }
        'Help' {
            Write-CommandLineOutput 'Usage: AbletonSilentMode.exe [--preset silent|normal] [--status]'
            exit 0
        }
        'Status' {
            try {
                $statusSettings = Get-WatchdogSettings -SettingsPath $script:SettingsPath
                Write-CommandLineOutput ((Get-WatchdogModeLabel -Settings $statusSettings).ToLowerInvariant())
                exit 0
            } catch {
                Write-CommandLineOutput "error: couldn't read the settings: $($_.Exception.Message)"
                exit 1
            }
        }
        'Preset' {
            $preset = $script:CommandLine.Preset
            try {
                $requestPath = Submit-PresetRequest -DataDir $script:DataDir -Preset $preset
            } catch {
                Write-CommandLineOutput "error: couldn't pass the preset to Ableton Silent Mode: $($_.Exception.Message)"
                exit 1
            }
            if (Test-SilentModeRunning) {
                # The running copy checks every 250 ms and takes the file
                # before applying it, so this is normally a few hundred ms.
                if (-not (Wait-PresetRequestTaken -Path $requestPath -TimeoutMs 750)) {
                    Write-CommandLineOutput "ok: $preset (queued, the running copy applies it within a second)"
                    exit 0
                }
                # Taken isn't the same as saved: a copy running without admin
                # rights takes the request but can't write settings.json.
                if (Wait-PresetApplied -SettingsPath $script:SettingsPath -Preset $preset -TimeoutMs 1000) {
                    Write-CommandLineOutput "ok: $preset"
                    exit 0
                }
                Write-CommandLineOutput ("error: Ableton Silent Mode received the $preset preset but couldn't save it. " +
                    'It is probably running without admin rights: restart it through its logon task (schtasks /Run /TN "Ableton Silent Mode") or sign out and back in.')
                exit 1
            }
            if (Start-SilentModeViaTask) {
                Write-CommandLineOutput "ok: $preset (starting Ableton Silent Mode)"
                exit 0
            }
            # No running copy and no logon task to start one (e.g. running
            # from source): become the tray app ourselves. The request is
            # applied at startup below.
        }
    }
}

# ---------------------------------------------------------------------------
# Started without admin rights (a double-click, or an old installer's
# "Launch now" box) while nothing else is running: restart through the logon
# task, which runs with highest privileges and no UAC prompt. Without admin
# rights this copy couldn't save settings, write its log or set the Windows
# Error Reporting key. On a standard account the task can't give admin
# rights either, so the copy it starts carries on: it sees the task running
# (itself), and Request-ElevatedRestart also allows only one attempt per
# two minutes as a backstop against a restart loop.
# ---------------------------------------------------------------------------
if (-not (Test-ProcessElevated) -and -not (Test-SilentModeRunning)) {
    # Not when the task is already running: then this copy IS the task's,
    # on an account the task can't give admin rights to.
    if ((Get-LogonTask) -and -not (Test-LogonTaskRunning) -and (Request-ElevatedRestart) -and (Start-SilentModeViaTask)) {
        exit 0
    }
}

# Loaded only now, after the command line has been handled, so --preset and
# --status don't pay for the UI libraries.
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
# Single-instance guard -- launched twice by accident (a manual double-click
# on top of the logon task, say) should never fight itself over cleanup or
# show two tray icons. Fails silently (no popup) if already running.
# ---------------------------------------------------------------------------
$script:CreatedNewMutex = $false
try {
    $script:SingleInstanceMutex = New-Object System.Threading.Mutex($true, 'Global\AbletonSilentModeSingleInstance', [ref]$script:CreatedNewMutex)
} catch {
    # A non-elevated launch can be refused access to the elevated copy's
    # mutex. That still means a copy is running.
    exit 0
}
if (-not $script:CreatedNewMutex) {
    exit 0
}

# ---------------------------------------------------------------------------
# Settings & state
# ---------------------------------------------------------------------------
$script:Settings = Get-WatchdogSettings -SettingsPath $script:SettingsPath
# Checked once at startup: a copy that can't save settings (no admin rights)
# says so in a tray notification instead of failing silently.
$script:CanSaveSettings = Test-SettingsWritable -SettingsPath $script:SettingsPath
if (-not (Test-Path -LiteralPath $script:SettingsPath)) {
    try { Save-WatchdogSettings -Settings $script:Settings -SettingsPath $script:SettingsPath } catch {}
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

# Preset requests from the command line (see CommandLine.ps1).
$script:SeenPresetRequests = New-Object 'System.Collections.Generic.HashSet[string]'

function Set-PresetByName {
    param([Parameter(Mandatory)] $Settings, [Parameter(Mandatory)] [string]$Preset)
    if ($Preset -eq 'silent') { return Set-ShowModePreset -Settings $Settings }
    return Set-NormalModePreset -Settings $Settings
}

# Presets change the settings object they are given, so work on a copy and
# only adopt it once it has been saved (Save-AndApplySettings). Changing
# $script:Settings directly left the tray thinking a preset was set when
# saving it had failed, so a repeat request was skipped as "already set".
function Copy-CurrentSettings {
    $copy = $script:Settings | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    return Merge-WatchdogSettings -Base (Get-DefaultWatchdogSettings) -Overrides $copy
}

function Get-PresetDisplayName { param([string]$Preset) if ($Preset -eq 'silent') { 'Silent' } else { 'Normal' } }

# A request waiting from a --preset call that started this copy (or arrived
# while nothing was running) is applied before the startup cleanup pass, so
# that pass already follows the requested preset.
$startupPreset = Receive-PresetRequest -DataDir $script:DataDir -Seen $script:SeenPresetRequests
if ($startupPreset) {
    $script:Settings = Set-PresetByName -Settings $script:Settings -Preset $startupPreset
    try {
        Save-WatchdogSettings -Settings $script:Settings -SettingsPath $script:SettingsPath
        Write-TrayLog -Level Info -Message "Mode switched to $(Get-PresetDisplayName $startupPreset) via command line (applied at startup)."
    } catch {
        Write-TrayLog -Level Warn -Message "Couldn't save the $(Get-PresetDisplayName $startupPreset) preset from the command line: $($_.Exception.Message)"
    }
}

function Show-TrayWarning {
    param([Parameter(Mandatory)] [string]$Text)
    try { $notifyIcon.ShowBalloonTip(15000, 'Ableton Silent Mode', $Text, [System.Windows.Forms.ToolTipIcon]::Warning) } catch {}
}
$script:NoAdminWarning = "Ableton Silent Mode is running without admin rights, so it can't save settings or presets. Sign out and back in, or run: schtasks /Run /TN `"Ableton Silent Mode`""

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
    $versionPart = Get-ManagedAbletonVersionsText
    if (-not $versionPart) {
        $install = Get-AbletonInstall -PreferEdition $script:Settings.preferEdition
        $versionPart = if ($install) { "Live $($install.VersionText)" } else { 'Live not detected' }
    }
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

    # Every managed Live version (see Invoke-AbletonPrefsMaintenance).
    $install = Get-AbletonInstall -PreferEdition $script:Settings.preferEdition
    if ($install) {
        $running = Test-AbletonRunning -Install $install
        [void](Invoke-AbletonPrefsMaintenance -Settings $script:Settings -RunLabel 'settings-applied' -Install $install -OptionsOnly:$running)
    }

    Update-TrayDisplay
}

$showModeItem = New-Object System.Windows.Forms.ToolStripMenuItem
$showModeItem.Text = 'Silent'
$showModeItem.Add_Click({
    $updated = Set-ShowModePreset -Settings (Copy-CurrentSettings)
    try { Save-AndApplySettings -NewSettings $updated -Reason 'Mode switched to Silent via tray menu.' }
    catch { Show-TrayWarning -Text "Couldn't switch to Silent: $($_.Exception.Message)" }
})
[void]$contextMenu.Items.Add($showModeItem)

$normalModeItem = New-Object System.Windows.Forms.ToolStripMenuItem
$normalModeItem.Text = 'Normal'
$normalModeItem.Add_Click({
    $updated = Set-NormalModePreset -Settings (Copy-CurrentSettings)
    try { Save-AndApplySettings -NewSettings $updated -Reason 'Mode switched to Normal via tray menu.' }
    catch { Show-TrayWarning -Text "Couldn't switch to Normal: $($_.Exception.Message)" }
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
    $y += 24

    $updateCheck = New-Object System.Windows.Forms.CheckBox
    $updateCheck.Text = 'Check for updates automatically (once a day, never installs without asking)'
    $updateCheck.Checked = [bool]$working.autoUpdate
    $updateCheck.SetBounds(10, $y, 510, 20)
    $updateCheck.AutoSize = $false
    [void]$form.Controls.Add($updateCheck)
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
    $working.autoUpdate                    = $updateCheck.Checked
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

# ---------------------------------------------------------------------------
# Open at login
# ---------------------------------------------------------------------------
$openAtLoginItem = New-Object System.Windows.Forms.ToolStripMenuItem
$openAtLoginItem.Text = 'Open at login'
$openAtLoginItem.Add_Click({
    $want = -not $openAtLoginItem.Checked
    if (Set-OpenAtLogin -Enabled $want) {
        $script:Settings.openAtLogin = $want
        Save-WatchdogSettings -Settings $script:Settings -SettingsPath $script:SettingsPath
        Write-TrayLog -Level Info -Message "Open at login turned $(if ($want) { 'on' } else { 'off' }) via tray menu."
    } else {
        Write-TrayLog -Level Warn -Message 'Could not change the logon task (Open at login).'
        [System.Windows.Forms.MessageBox]::Show("Couldn't change Open at login.`n`nThat needs administrator rights, which Ableton Silent Mode has when it starts at login. Sign out and back in (or restart) and try again.", 'Ableton Silent Mode', 'OK', 'Warning') | Out-Null
    }
    Update-OpenAtLoginItem
})
[void]$contextMenu.Items.Add($openAtLoginItem)

function Update-OpenAtLoginItem {
    $state = Get-OpenAtLogin
    $openAtLoginItem.Enabled = ($null -ne $state)
    $openAtLoginItem.Checked = [bool]$state
}

# ---------------------------------------------------------------------------
# Updates
# ---------------------------------------------------------------------------
$script:UpdateJob        = $null    # the running background check/download, if any
$script:UpdateJobManual  = $false   # whether the user asked for it (so failures get a message)
$script:AvailableUpdate  = $null    # newest release found that's newer than this build

$updateItem = New-Object System.Windows.Forms.ToolStripMenuItem
$updateItem.Add_Click({
    if ($script:AvailableUpdate) { Confirm-InstallUpdate -Release $script:AvailableUpdate }
    else { Start-UpdateCheck -Manual $true }
})
[void]$contextMenu.Items.Add($updateItem)

$versionItem = New-Object System.Windows.Forms.ToolStripMenuItem
$versionItem.Text = "Version $script:AppVersion"
$versionItem.Enabled = $false
[void]$contextMenu.Items.Add($versionItem)

function Update-UpdateItem {
    if ($script:UpdateJob) {
        $updateItem.Text = if ($script:UpdateJob.Kind -eq 'Download') { 'Downloading update...' } else { 'Checking for updates...' }
        $updateItem.Enabled = $false
    } elseif ($script:AvailableUpdate) {
        $updateItem.Text = "Install update ($($script:AvailableUpdate.Tag))..."
        $updateItem.Enabled = $true
    } else {
        $updateItem.Text = 'Check for updates...'
        $updateItem.Enabled = $true
    }
}

function Show-TrayMessage {
    param([string]$Text, [System.Windows.Forms.MessageBoxIcon]$Icon = 'Information', [System.Windows.Forms.MessageBoxButtons]$Buttons = 'OK')
    return [System.Windows.Forms.MessageBox]::Show($Text, 'Ableton Silent Mode', $Buttons, $Icon)
}

function Start-UpdateCheck {
    param([bool]$Manual = $false)
    if ($script:UpdateJob) { return }
    $script:UpdateJobManual = $Manual
    $script:UpdateJob = Start-UpdaterJob -Kind Check
    Update-UpdateItem
}

function Confirm-InstallUpdate {
    param([Parameter(Mandatory)] $Release)
    if ($script:UpdateJob) { return }
    $answer = Show-TrayMessage -Buttons YesNo -Icon Question -Text ("Ableton Silent Mode $($Release.Tag) is available (you have $script:AppVersion).`n`n" +
        "Install it now? Ableton Silent Mode restarts with your settings kept. Ableton Live itself isn't touched, even if it's running.")
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Write-TrayLog -Level Info -Message "Downloading update $($Release.Tag)."
    $script:UpdateJobManual = $true
    $script:UpdateJob = Start-UpdaterJob -Kind Download -Release $Release
    Update-UpdateItem
}

# Called from the main timer tick: picks up a finished background job.
function Receive-UpdateResult {
    if (-not $script:UpdateJob) { return }
    $job = $script:UpdateJob
    $result = Receive-UpdaterJob -Job $job
    if (-not $result) { return }   # still running
    $script:UpdateJob = $null
    $manual = $script:UpdateJobManual

    if ($job.Kind -eq 'Check') {
        if (-not $result.Ok) {
            Write-TrayLog -Level Warn -Message "Update check failed: $($result.Error)"
            if ($manual) { Show-TrayMessage -Icon Warning -Text "Couldn't check for updates:`n$($result.Error)" | Out-Null }
        } else {
            $current = ConvertTo-UpdaterVersion -Text $script:AppVersion
            $release = $result.Value
            if ($release -and $current -and $release.Version -gt $current) {
                $isNew = (-not $script:AvailableUpdate) -or ($script:AvailableUpdate.Tag -ne $release.Tag)
                $script:AvailableUpdate = $release
                if ($isNew) { Write-TrayLog -Level Info -Message "Update available: $($release.Tag) (running $script:AppVersion)." }
                if ($manual) {
                    Update-UpdateItem
                    Confirm-InstallUpdate -Release $release
                } elseif ($isNew) {
                    $notifyIcon.ShowBalloonTip(15000, 'Update available',
                        "Ableton Silent Mode $($release.Tag) is out. Click here to install it.", [System.Windows.Forms.ToolTipIcon]::Info)
                }
            } else {
                $script:AvailableUpdate = $null
                if ($manual) { Show-TrayMessage -Text "You're up to date (version $script:AppVersion)." | Out-Null }
            }
        }
    } else {
        if (-not $result.Ok) {
            Write-TrayLog -Level Warn -Message "Update download failed: $($result.Error)"
            Show-TrayMessage -Icon Warning -Text "The update wasn't installed:`n$($result.Error)" | Out-Null
        } else {
            try {
                $installerLog = Join-Path -Path (Split-Path -Path $script:Settings.activityLogPath -Parent) -ChildPath 'update-install.log'
                Write-TrayLog -Level Info -Message "Installing update from $($result.Value) (checksum verified). Ableton Silent Mode will restart."
                Start-UpdaterInstaller -InstallerPath $result.Value -LogPath $installerLog
                Stop-TrayApp -Reason 'exiting so the update can install'
                return
            } catch {
                Write-TrayLog -Level Warn -Message "Couldn't start the update installer: $($_.Exception.Message)"
                Show-TrayMessage -Icon Warning -Text "The update wasn't installed:`n$($_.Exception.Message)" | Out-Null
            }
        }
    }
    Update-UpdateItem
}

$notifyIcon.Add_BalloonTipClicked({
    if ($script:AvailableUpdate) { Confirm-InstallUpdate -Release $script:AvailableUpdate }
})

# First automatic check a minute after starting, then once a day.
$script:UpdateTimer = New-Object System.Windows.Forms.Timer
$script:UpdateTimer.Interval = 60 * 1000
$script:UpdateTimer.Add_Tick({
    $script:UpdateTimer.Interval = 24 * 60 * 60 * 1000
    try {
        if ($script:Settings.autoUpdate) { Start-UpdateCheck -Manual $false }
    } catch {
        try { Write-TrayLog -Level Warn -Message "Automatic update check failed to start: $($_.Exception.Message)" } catch {}
    }
})

[void]$contextMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

# Exiting the app must never touch a currently-running Ableton -- this only
# stops the tray app watching it.
function Stop-TrayApp {
    param([string]$Reason = 'user chose Exit from tray menu')
    Write-TrayLog -Level Info -Message "Ableton Silent Mode exiting ($Reason)."
    $script:Timer.Stop()
    $script:UpdateTimer.Stop()
    if ($script:RequestTimer) { $script:RequestTimer.Stop() }
    $notifyIcon.Visible = $false
    $notifyIcon.Dispose()
    [System.Windows.Forms.Application]::Exit()
}

$exitItem = New-Object System.Windows.Forms.ToolStripMenuItem
$exitItem.Text = 'Exit'
$exitItem.Add_Click({ Stop-TrayApp })
[void]$contextMenu.Items.Add($exitItem)

# Refresh the live bits of the menu each time it opens.
$contextMenu.Add_Opening({
    Update-OpenAtLoginItem
    Update-UpdateItem
})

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
Write-TrayLog -Level Info -Message "=== Ableton Silent Mode $script:AppVersion starting up ==="
if (-not $script:CanSaveSettings) {
    Write-TrayLog -Level Warn -Message 'Running without the rights to save settings.json (not started with admin rights).'
    Show-TrayWarning -Text $script:NoAdminWarning
}

# Re-running the installer (how updates install) registers the logon task
# enabled again, so put it back to what the user chose.
$loginState = Get-OpenAtLogin
if ($null -ne $loginState -and $loginState -ne [bool]$script:Settings.openAtLogin) {
    if (Set-OpenAtLogin -Enabled ([bool]$script:Settings.openAtLogin)) {
        Write-TrayLog -Level Info -Message "Logon task set back to Open at login = $([bool]$script:Settings.openAtLogin)."
    } else {
        Write-TrayLog -Level Warn -Message 'Could not set the logon task back to the saved Open at login choice.'
    }
}
Update-OpenAtLoginItem
Update-UpdateItem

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

    # Kept apart from the try above so an update problem can never stop the
    # watchdog work, and vice versa.
    try { Receive-UpdateResult } catch {
        $script:UpdateJob = $null
        try { Write-TrayLog -Level Warn -Message "Update step failed (contained): $($_.Exception.Message)" } catch {}
    }
})
$script:Timer.Start()
$script:UpdateTimer.Start()

# Picks up --preset requests from the command line. Its own fast timer so a
# caller waiting on --preset gets its answer in well under a second.
$script:RequestTimer = New-Object System.Windows.Forms.Timer
$script:RequestTimer.Interval = 250
$script:RequestTimer.Add_Tick({
    try {
        $preset = Receive-PresetRequest -DataDir $script:DataDir -Seen $script:SeenPresetRequests
        if (-not $preset) { return }
        $name = Get-PresetDisplayName $preset
        if ((Get-WatchdogModeLabel -Settings $script:Settings) -eq $name) {
            Write-TrayLog -Level Info -Message "Command line asked for the $name preset; already set."
        } else {
            $updated = Set-PresetByName -Settings (Copy-CurrentSettings) -Preset $preset
            Save-AndApplySettings -NewSettings $updated -Reason "Mode switched to $name via command line."
        }
    } catch {
        try { Write-TrayLog -Level Warn -Message "Command-line preset request failed (contained): $($_.Exception.Message)" } catch {}
        Show-TrayWarning -Text "Couldn't apply a preset from the command line: $($_.Exception.Message)"
    }
})
$script:RequestTimer.Start()

[System.Windows.Forms.Application]::Run()

# Application.Run() only returns after Application.Exit() (the Exit menu
# item above) -- release the single-instance mutex cleanly on the way out.
try { $script:SingleInstanceMutex.ReleaseMutex() } catch {}
