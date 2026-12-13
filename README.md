# Ableton Silent Mode

![Latest release](https://img.shields.io/github/v/release/SimonHolden/ableton-silentmode?include_prereleases)

A small Windows tray app that keeps Ableton Live launching silently after unattended restarts, with no crash recovery dialogs and nobody needing to click anything.

## Why this exists

If Ableton Live gets killed unexpectedly (a power cut, a forced reboot, a remote restart), it leaves a marker behind that makes it show a crash recovery dialog the next time it opens. That's fine if someone's sitting at the machine to click through it. It's a real problem if the machine is meant to come back up and start playing on its own with nobody there, which is exactly the situation for unattended installs: venues, galleries, art installations, anything running Ableton as part of a show with no human standing by.

Ableton Silent Mode runs quietly in the system tray, clears that crash recovery state before Ableton ever opens, and also silences Windows Error Reporting so a crash doesn't throw up its own popup either. The result is Ableton Live starting clean, every time, with nobody watching.

## What it does

- Clears Ableton's crash recovery flag before launch, silently.
- Suppresses Windows Error Reporting dialogs for Ableton Live specifically, not system wide.
- Archives, never deletes, any crash state it clears, so nothing is lost if you ever want to look back at what happened.
- Runs as a small tray icon with two presets: Normal (plain ring icon) for stock Ableton behaviour when you're at the machine yourself, and Silent (crossed-out speech bubble icon) for a fully locked down unattended rig.
- Works with any edition of Ableton Live (Intro, Standard, Suite), since it detects the install rather than assuming one.
- Handles several Live versions side by side (say Live 11 and Live 12): each installed major version's preferences get the same cleanup and settings. Leftover folders from older point releases (12.3.6 next to 12.4.16) and from uninstalled versions are left alone.
- Installs as a proper Windows app: Start Menu entry, registers itself to launch at logon with the right privileges, and uninstalls cleanly without touching your saved settings.
- Open at login can be switched off and on from the tray menu.
- Updates itself from this repo's GitHub releases (see [Updates](#updates)).

## Installing

Grab the latest installer from the [Releases page](https://github.com/SimonHolden/ableton-silentmode/releases), run it, done. Re-running the installer later to update won't touch your existing settings or activity log.

It starts at login by itself. To stop that, right-click the tray icon and untick **Open at login** (tick it again to turn it back on).

Still in beta, so expect the odd rough edge. Use it at your own risk: it runs well on my own rigs, but there's no warranty, so test it on your own setup before trusting it on a show.

## Updates

Right-click the tray icon and choose **Check for updates...**. If a newer release is out, it offers to install it, then restarts itself with your settings kept. Ableton Live itself is never touched, even if it's running at the time.

It also checks by itself a minute after starting and then once a day. When it finds an update it shows a Windows notification you can click to install it. It never installs anything without you saying yes. Turn the daily check off with **Check for updates automatically** in Settings.

- Updates only ever come from this repo's [releases](https://github.com/SimonHolden/ableton-silentmode/releases), and a download is installed only if it matches the SHA-256 checksum in that release's `SHA256SUMS.txt`.
- While it's in beta, pre-releases count as updates.
- Versions before 0.1.6 can't update themselves, so update those once by hand with the installer.

## Command line

Another program, such as a show controller, can switch presets without any window, prompt or admin prompt:

```powershell
& "C:\Program Files\Ableton Silent Mode\AbletonSilentMode.exe" --preset silent
& "C:\Program Files\Ableton Silent Mode\AbletonSilentMode.exe" --preset normal
& "C:\Program Files\Ableton Silent Mode\AbletonSilentMode.exe" --status
```

- `--preset` hands the preset to the copy already running in the tray and exits. If none is running, it starts Ableton Silent Mode with that preset. Either way the change is saved, the same as picking it from the tray menu, and there's never a second tray icon.
- `--status` prints `silent`, `normal` or `custom` (some boxes ticked, some not) and exits.
- Each call returns in about 1.5 to 2 seconds, most of which is PowerShell starting up. It prints `ok: <preset>` or `error: <reason>`, and exits with 0 on success, 1 if the preset couldn't be passed on or saved, or 2 for a mistyped command.
- It's a windowed app, so typing `& "...\AbletonSilentMode.exe" --status` in a PowerShell window shows nothing. To see the output there, use `Start-Process` with `-Wait -RedirectStandardOutput`, or pipe it: `& "...\AbletonSilentMode.exe" --status | Write-Output`.

Ableton Silent Mode needs admin rights to save its settings, which it gets by starting through its logon task. If it's started some other way (a double-click, say), it restarts itself through that task. If it still ends up without admin rights, it shows a notification, and `--preset` reports an error instead of `ok`.

## Building from source

The app is a set of PowerShell modules in `Build\`, combined into one script and compiled into a single exe with [ps2exe](https://github.com/MScholtes/PS2EXE), then packaged with [Inno Setup](https://jrsoftware.org/isinfo.php).

```powershell
.\Build\RunBuild.bat          # installs ps2exe if needed, builds Build\AbletonSilentMode.exe
.\Build\Build-Installer.bat   # builds Installer\AbletonSilentMode-Setup-<version>.exe
```

Each local build bumps the patch number in `Build\Version.iss`.

Releases are built by GitHub Actions: pushing a tag such as `v0.1.5` builds that exact version, writes `SHA256SUMS.txt`, and attaches it with the installer to that release. Versions below 1.0.0 are published as pre-releases.

## Questions or bugs?

Open an [issue on GitHub](https://github.com/SimonHolden/ableton-silentmode/issues) and I'll take a look.

## Support

Ableton Silent Mode is free to use. If it's saved you from a dead unattended rig, or just made your installs a little less nerve wracking, why not consider supporting it by buying me a cup of joe.

[![Buy Me A Coffee](https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png)](https://buymeacoffee.com/sintech)

---

Built by Simon, Sinclair Technology. Queenstown / Wanaka, New Zealand.
