#Requires -Version 5.1
<#
.SYNOPSIS
    Safety-net popup dismisser: scans for any dialog box belonging to an
    Ableton-path process and dismisses it, so a permanent install never sits
    stuck waiting for a click that will never come.

.DESCRIPTION
    A single scan, meant to be called once per tray-app timer tick while
    Ableton is running (rather than looping internally like the old
    stand-alone script did) so it lives inside the tray app's own message
    loop instead of a second background process.

    Only ever acts on a window that:
      1. Belongs to a process whose executable path contains "Ableton", and
      2. Uses Windows' standard dialog-box class ("#32770").

    Live's own main window is a custom-drawn class, never "#32770", so this
    combination can never touch the real application UI -- that's what makes
    it safe to run unattended. Within that, it only *clicks* a dialog whose
    title matches one of $Settings.dialogTitleKeywords; anything else is
    logged (so it's easy to add a keyword next time) but left alone.

.NOTES
    Part of the Ableton Silent Mode toolkit. Requires ActivityLog.ps1 to
    already be dot-sourced.
#>

function Install-AbletonWatcherType {
    if (-not ([System.Management.Automation.PSTypeName]'AbletonWatchdog.DialogWatcher').Type) {
        Add-Type -Namespace AbletonWatchdog -Name DialogWatcher -MemberDefinition @'
    public delegate bool EnumWindowsProc(System.IntPtr hWnd, System.IntPtr lParam);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc enumProc, System.IntPtr lParam);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern bool EnumChildWindows(System.IntPtr hWndParent, EnumWindowsProc lpEnumFunc, System.IntPtr lParam);

    [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
    public static extern uint GetWindowThreadProcessId(System.IntPtr hWnd, out uint lpdwProcessId);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern bool IsWindowVisible(System.IntPtr hWnd);

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
    public static extern int GetWindowText(System.IntPtr hWnd, System.Text.StringBuilder lpString, int nMaxCount);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern int GetWindowTextLength(System.IntPtr hWnd);

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
    public static extern int GetClassName(System.IntPtr hWnd, System.Text.StringBuilder lpClassName, int nMaxCount);

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
    public static extern System.IntPtr SendMessage(System.IntPtr hWnd, uint Msg, System.IntPtr wParam, System.IntPtr lParam);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern int GetWindowLong(System.IntPtr hWnd, int nIndex);

    public const uint BM_CLICK = 0x00F5;
    public const int GWL_STYLE = -16;
    public const int BS_TYPEMASK = 0x0F;
    public const int BS_DEFPUSHBUTTON = 0x0001;

    public static string GetText(System.IntPtr hWnd) {
        int len = GetWindowTextLength(hWnd);
        if (len == 0) return string.Empty;
        System.Text.StringBuilder sb = new System.Text.StringBuilder(len + 1);
        GetWindowText(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static string GetClass(System.IntPtr hWnd) {
        System.Text.StringBuilder sb = new System.Text.StringBuilder(256);
        GetClassName(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static bool IsDefaultButton(System.IntPtr hWnd) {
        int style = GetWindowLong(hWnd, GWL_STYLE);
        return (style & BS_TYPEMASK) == BS_DEFPUSHBUTTON;
    }

    public static System.Collections.Generic.List<System.IntPtr> FindTopLevelDialogsForPids(System.Collections.Generic.HashSet<uint> pids) {
        var results = new System.Collections.Generic.List<System.IntPtr>();
        EnumWindows(delegate(System.IntPtr hWnd, System.IntPtr lParam) {
            if (!IsWindowVisible(hWnd)) return true;
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            if (pids.Contains(pid) && GetClass(hWnd) == "#32770") {
                results.Add(hWnd);
            }
            return true;
        }, System.IntPtr.Zero);
        return results;
    }

    public static System.Collections.Generic.List<System.IntPtr> FindChildButtons(System.IntPtr hWndParent) {
        var results = new System.Collections.Generic.List<System.IntPtr>();
        EnumChildWindows(hWndParent, delegate(System.IntPtr hWnd, System.IntPtr lParam) {
            string cls = GetClass(hWnd);
            if (cls != null && cls.IndexOf("Button", System.StringComparison.OrdinalIgnoreCase) >= 0) {
                results.Add(hWnd);
            }
            return true;
        }, System.IntPtr.Zero);
        return results;
    }

    public static void ClickButton(System.IntPtr hWndButton) {
        SendMessage(hWndButton, BM_CLICK, System.IntPtr.Zero, System.IntPtr.Zero);
    }
'@ -ErrorAction Stop
    }
}

# Called once per tray-app timer tick while Ableton is running (and
# $Settings.dialogWatchdogEnabled is true). $HandledWindows is a
# System.Collections.Generic.HashSet[IntPtr] the caller creates ONCE per
# Ableton launch (reset it on JustLaunched) and passes in every tick, so the
# same dialog is never re-logged or re-clicked twice.
function Invoke-DialogWatchdogScan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Settings,
        # AllowEmptyCollection is required here: PowerShell's parameter
        # binder otherwise rejects a freshly-created, still-empty HashSet as
        # if it were missing entirely -- and a brand new HashSet (right
        # after Ableton launches and the caller resets it) is exactly the
        # normal, common case, not an edge case.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[IntPtr]]$HandledWindows,
        $ProcessListOverride
    )

    $logArgs = @{ LogPath = $Settings.activityLogPath; MaxSizeKB = $Settings.activityLogMaxSizeKB; KeepCount = $Settings.activityLogKeepCount }

    try {
        Install-AbletonWatcherType

        # Scoped to the Live process itself by ProcessName, not a broad
        # "path contains Ableton" match -- the same real-world pattern fixed
        # in Test-AbletonRunning and Clear-AbletonStartupBlockers applies
        # here too: Ableton's own long-running helper utilities (e.g.
        # AbletonAudioCpl.exe) match "*Ableton*" and are always running, so a
        # broad match would scan them for dialogs on every tick regardless of
        # whether Live itself is even open, and risk auto-dismissing a
        # legitimate popup from one of them.
        $procs = if ($null -ne $ProcessListOverride) { $ProcessListOverride } else { Get-Process -ErrorAction SilentlyContinue }
        $abletonProcs = @($procs | Where-Object { $_.ProcessName -like 'Ableton Live*' })
        if ($abletonProcs.Count -eq 0) { return }

        $pidSet = New-Object 'System.Collections.Generic.HashSet[uint32]'
        foreach ($proc in $abletonProcs) { [void]$pidSet.Add([uint32]$proc.Id) }

        $dialogWindows = [AbletonWatchdog.DialogWatcher]::FindTopLevelDialogsForPids($pidSet)

        foreach ($hWnd in $dialogWindows) {
            if ($HandledWindows.Contains($hWnd)) { continue }

            $title       = [AbletonWatchdog.DialogWatcher]::GetText($hWnd)
            $buttons     = [AbletonWatchdog.DialogWatcher]::FindChildButtons($hWnd)
            $buttonTexts = $buttons | ForEach-Object { [AbletonWatchdog.DialogWatcher]::GetText($_) }

            Write-ActivityLog -Level Info -Message ("Dialog safety net saw a popup: title='{0}' buttons=[{1}]" -f $title, ($buttonTexts -join ', ')) @logArgs

            $titleMatches = $true
            if ($Settings.dialogTitleKeywords -and $Settings.dialogTitleKeywords.Count -gt 0) {
                $titleMatches = $false
                foreach ($keyword in $Settings.dialogTitleKeywords) {
                    if ($title -and $keyword -and $title.ToLowerInvariant().Contains($keyword.ToLowerInvariant())) {
                        $titleMatches = $true
                        break
                    }
                }
            }

            if (-not $titleMatches) {
                Write-ActivityLog -Level Warn -Message ("Dialog safety net left a popup alone (title didn't match any configured keyword): title='{0}'. Add a word from this title to Dialog Title Keywords in Settings if this IS a blocking dialog." -f $title) @logArgs
                [void]$HandledWindows.Add($hWnd)
                continue
            }

            $clicked = $false
            foreach ($preferredText in $Settings.preferredButtonTexts) {
                for ($i = 0; $i -lt $buttons.Count; $i++) {
                    # Windows button captions carry a "&" accelerator marker
                    # (e.g. "&OK") that has to be stripped before comparing.
                    $cleanButtonText = if ($buttonTexts[$i]) { $buttonTexts[$i].Replace('&', '') } else { $buttonTexts[$i] }
                    if ($cleanButtonText -and $cleanButtonText.Trim().ToLowerInvariant() -eq $preferredText.Trim().ToLowerInvariant()) {
                        [AbletonWatchdog.DialogWatcher]::ClickButton($buttons[$i])
                        Write-ActivityLog -Level Info -Message ("Dialog safety net clicked '{0}' on popup '{1}'" -f $buttonTexts[$i], $title) @logArgs
                        $clicked = $true
                        break
                    }
                }
                if ($clicked) { break }
            }

            if (-not $clicked) {
                for ($i = 0; $i -lt $buttons.Count; $i++) {
                    if ([AbletonWatchdog.DialogWatcher]::IsDefaultButton($buttons[$i])) {
                        [AbletonWatchdog.DialogWatcher]::ClickButton($buttons[$i])
                        Write-ActivityLog -Level Warn -Message ("Dialog safety net found no configured button text on '{0}' -- clicked its default button '{1}' instead. Consider adding this button text to Preferred Button Texts in Settings." -f $title, $buttonTexts[$i]) @logArgs
                        $clicked = $true
                        break
                    }
                }
            }

            if (-not $clicked) {
                Write-ActivityLog -Level Warn -Message ("Dialog safety net saw a popup it couldn't dismiss (no matching or default button): title='{0}'. Add its title to Dialog Title Keywords / its button text to Preferred Button Texts in Settings." -f $title) @logArgs
            }

            [void]$HandledWindows.Add($hWnd)
        }
    } catch {
        Write-ActivityLog -Level Warn -Message "Dialog safety net scan failed: $($_.Exception.Message)" @logArgs
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines the dialog watchdog (Invoke-DialogWatchdogScan). Dot-source it (ActivityLog.ps1 must already be loaded)."
}
