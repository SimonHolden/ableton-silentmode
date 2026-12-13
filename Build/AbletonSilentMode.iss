; Ableton Silent Mode -- Inno Setup installer script.
;
; Packages the single PS2EXE-compiled AbletonSilentMode.exe (built by
; Build-AbletonSilentMode.ps1) with a proper Windows installer/uninstaller: installs
; to Program Files, registers a logon Scheduled Task ("run with highest
; privileges" so the tray app can write the machine-wide Windows Error
; Reporting registry key with no UAC prompt at boot), and adds an
; Add/Remove Programs entry.
;
; Re-running this installer on a machine that already has Ableton Silent
; Mode installed updates it in place -- it does NOT touch
; C:\ProgramData\Ableton Silent Mode (settings.json, state.json, the
; activity log, or the archive folder), so existing configuration survives
; an update. That's deliberate: Simon's chosen update path is "re-run the
; installer per machine", and that only works cleanly if doing so never
; resets a machine's tuned settings back to defaults.
;
; NOTE ON THE RENAME FROM "ABLETON WATCHDOG": this installer uses a fresh
; AppId, a fresh Program Files folder name, and a fresh scheduled task name,
; so it installs as a separate product rather than trying to upgrade an
; existing Ableton Watchdog install in place. A machine that already has the
; old Ableton Watchdog installed should have it uninstalled first (Settings
; > Apps, or the old Start Menu shortcut) to avoid two copies running.
;
; Build with the free Inno Setup Compiler (https://jrsoftware.org/isinfo.php):
;   ISCC.exe AbletonSilentMode.iss
; (or open it in the Inno Setup IDE and press Compile / F9.)

#define MyAppName "Ableton Silent Mode"
; MyAppVersion comes from Version.iss, generated fresh by Build-AbletonSilentMode.ps1
; on every build (it bumps the patch number each time) so the exe and the
; installer never disagree and two builds never carry the same version. We're
; in beta, so this deliberately starts below 1.0.0.
#include "Version.iss"
#define MyAppPublisher "Sinclair Technology"
#define MyAppExeName "AbletonSilentMode.exe"
#define MyTaskName "Ableton Silent Mode"

[Setup]
; Freshly generated GUID for the Ableton Silent Mode rename -- deliberately
; NOT the old Ableton Watchdog AppId, so this installs as its own product
; instead of trying to upgrade in place over a differently-named install.
AppId={{7506BC4B-7DB5-4215-90C2-13E39A502DBE}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\Ableton Silent Mode
DefaultGroupName=Ableton Silent Mode
DisableProgramGroupPage=yes
; A tray/background utility, not something to browse files for -- keep the
; wizard short.
DisableWelcomePage=no
DisableDirPage=no
OutputBaseFilename=AbletonSilentMode-Setup-{#MyAppVersion}
; The project folder keeps this script inside Build\ -- send the finished
; installer up one level into a plain Installer\ folder instead of burying it
; in Build\Output\, so it's the one obvious thing to grab or hand to someone.
OutputDir=..\Installer
Compression=lzma
SolidCompression=yes
; Writing to Program Files and registering a Scheduled Task both need admin.
PrivilegesRequired=admin
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayIcon={app}\{#MyAppExeName}
WizardStyle=modern
; The running tray app is stopped in PrepareToInstall below instead of via
; Restart Manager, so a silent in-app update never stops to ask about it.
CloseApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Files]
; Only the compiled exe ships -- Build-AbletonSilentMode.ps1 concatenates every
; module into it, so there are no loose .ps1 files to get separated from
; it or edited by accident on a client machine.
Source: "AbletonSilentMode.exe"; DestDir: "{app}"; Flags: ignoreversion

[InstallDelete]
; Some early installs named the exe AbletonSilent-Mode.exe. The logon task
; is re-registered below to point at the current name, so remove the old one.
Type: files; Name: "{app}\AbletonSilent-Mode.exe"

[Icons]
Name: "{group}\Ableton Silent Mode"; Filename: "{app}\{#MyAppExeName}"
Name: "{group}\Uninstall Ableton Silent Mode"; Filename: "{uninstallexe}"

[Run]
; Register the logon task. /RL HIGHEST = "run with highest privileges" with
; NO UAC prompt at logon (Task Scheduler elevates silently for a task
; created this way) -- this is what lets the tray app suppress Windows
; Error Reporting's registry key on every boot without ever showing a
; prompt, which would defeat the entire point of an unattended install.
; /F overwrites a pre-existing task of the same name cleanly on a re-run.
Filename: "{sys}\schtasks.exe"; \
    Parameters: "/Create /TN ""{#MyTaskName}"" /TR ""\""{app}\{#MyAppExeName}\"""" /SC ONLOGON /RL HIGHEST /F"; \
    Flags: runhidden; StatusMsg: "Registering the logon task..."

; Offer to launch it immediately so a fresh install (or update) doesn't
; need a reboot/relogon just to start watching. Started through the logon
; task, NOT by running the exe: Inno runs postinstall entries as the
; original (non-elevated) user, and a copy started that way can't save
; settings.json, write its log or set the Windows Error Reporting key.
Filename: "{sys}\schtasks.exe"; Parameters: "/Run /TN ""{#MyTaskName}"""; \
    Description: "Launch Ableton Silent Mode now"; Flags: runhidden postinstall skipifsilent

; Silent installs are how the in-app updater runs this, so start the app
; again on its own -- through the logon task, so it comes back with the
; same highest-privileges token as at login. (The task was just
; re-registered above, enabled; the app then restores the user's Open at
; login choice at startup.)
Filename: "{sys}\schtasks.exe"; Parameters: "/Run /TN ""{#MyTaskName}"""; \
    Flags: runhidden; Check: WizardSilent; StatusMsg: "Starting Ableton Silent Mode..."

[UninstallRun]
; Stop a running instance before removing files, and unregister the logon
; task. RunOnceId so this only ever runs once per uninstall, not per file.
Filename: "{sys}\taskkill.exe"; Parameters: "/IM ""{#MyAppExeName}"" /F"; Flags: runhidden; RunOnceId: "StopWatchdog"
Filename: "{sys}\schtasks.exe"; Parameters: "/Delete /TN ""{#MyTaskName}"" /F"; Flags: runhidden; RunOnceId: "RemoveWatchdogTask"

; Deliberately NOT removing C:\ProgramData\Ableton Silent Mode (settings,
; state, activity log, archive) on uninstall -- that's Simon's own
; quarantined history and tuned configuration, not installer litter.
; Re-running this installer later picks it straight back up.

[Code]
// Stop a running copy before files are replaced, so updating over a
// running tray app (the in-app updater's normal case) never hits a
// file-in-use error. Only Ableton Silent Mode is stopped, never Ableton Live.
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ResultCode: Integer;
begin
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/IM "{#MyAppExeName}" /F', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  // Some early installs named the exe AbletonSilent-Mode.exe.
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/IM "AbletonSilent-Mode.exe" /F', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Result := '';
end;
