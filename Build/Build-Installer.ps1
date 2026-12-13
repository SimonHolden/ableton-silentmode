#Requires -Version 5.1
# Downloads + silently installs Inno Setup Compiler (if not already present),
# then compiles AbletonSilentMode.iss into the final installer exe.
# Everything is logged to installer-build-log.txt next to this script so the
# whole run can be inspected after the fact without needing to watch it live.

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LogPath = Join-Path $ScriptDir 'installer-build-log.txt'

function Log {
    param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.ff'), $Message
    Add-Content -Path $LogPath -Value $line
    Write-Output $line
}

"=== Build-Installer run $(Get-Date) ===" | Set-Content -Path $LogPath

$IsccCandidates = @(
    'C:\Program Files\Inno Setup 7\ISCC.exe',
    'C:\Program Files (x86)\Inno Setup 7\ISCC.exe',
    'C:\Program Files (x86)\Inno Setup 6\ISCC.exe',
    'C:\Program Files\Inno Setup 6\ISCC.exe'
)
$Iscc = $IsccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $Iscc) {
    Log "Inno Setup not found on this machine -- downloading the official installer from GitHub (jrsoftware/issrc releases)..."
    # jrsoftware.org's old /download.php/is.exe link no longer serves the raw
    # binary directly (it returned a ~10KB page last attempt, not an exe) --
    # the project's installers are now published straight from GitHub Releases.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $InstallerUrl = 'https://github.com/jrsoftware/issrc/releases/download/is-7_1_0/innosetup-7.1.0-x64.exe'
    $InstallerPath = Join-Path $env:TEMP 'innosetup-install.exe'

    try {
        Invoke-WebRequest -Uri $InstallerUrl -OutFile $InstallerPath -UseBasicParsing
        $sizeBytes = (Get-Item $InstallerPath).Length
        Log "Downloaded to $InstallerPath ($sizeBytes bytes)"
        if ($sizeBytes -lt 1000000) {
            Log "DOWNLOAD LOOKS WRONG: only $sizeBytes bytes (expected several MB). Not attempting to run it."
            "=== BUILD_DONE (download too small) ===" | Add-Content -Path $LogPath
            exit 1
        }
    } catch {
        Log "DOWNLOAD FAILED: $($_.Exception.Message)"
        "=== BUILD_DONE (download failed) ===" | Add-Content -Path $LogPath
        exit 1
    }

    Log "Running silent install (/VERYSILENT /SUPPRESSMSGBOXES /NORESTART)..."
    try {
        $proc = Start-Process -FilePath $InstallerPath `
            -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-' `
            -PassThru -Wait
        Log "Installer process exited with code: $($proc.ExitCode)"
    } catch {
        Log "INSTALL FAILED TO LAUNCH: $($_.Exception.Message)"
        "=== BUILD_DONE (install launch failed) ===" | Add-Content -Path $LogPath
        exit 1
    }

    $Iscc = $IsccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $Iscc) {
        Log "ISCC.exe still not found after the install attempt. It may have needed elevation (UAC) that this session can't click through."
        "=== BUILD_DONE (iscc not found after install) ===" | Add-Content -Path $LogPath
        exit 1
    }
    Log "Confirmed Inno Setup installed -- ISCC.exe found at $Iscc"
} else {
    Log "Inno Setup already present at $Iscc -- skipping download/install."
}

$IssPath = Join-Path $ScriptDir 'AbletonSilentMode.iss'
if (-not (Test-Path $IssPath)) {
    Log "ERROR: AbletonSilentMode.iss not found at $IssPath"
    "=== BUILD_DONE (iss missing) ===" | Add-Content -Path $LogPath
    exit 1
}

$ExePath = Join-Path $ScriptDir 'AbletonSilentMode.exe'
if (-not (Test-Path $ExePath)) {
    Log "ERROR: AbletonSilentMode.exe not found at $ExePath (the .iss expects it next to itself)"
    "=== BUILD_DONE (exe missing) ===" | Add-Content -Path $LogPath
    exit 1
}
Log "Found source exe: $ExePath ($((Get-Item $ExePath).Length) bytes, last written $((Get-Item $ExePath).LastWriteTime))"

Log "Compiling installer via ISCC..."
$compileOutput = & $Iscc $IssPath 2>&1
$compileOutput | ForEach-Object { Log ("ISCC: {0}" -f $_) }
$isccExit = $LASTEXITCODE
Log "ISCC exit code: $isccExit"

# Filename tracks whatever version Build-AbletonSilentMode.ps1 last wrote to
# Version.iss (it bumps on every build) -- read it back rather than
# hardcoding a version here, so this never goes stale.
$VersionIssPath = Join-Path $ScriptDir 'Version.iss'
$OutputVersion = '0.1.0'
if (Test-Path $VersionIssPath) {
    $versionContent = Get-Content -LiteralPath $VersionIssPath -Raw
    if ($versionContent -match '"([\d.]+)"') {
        $OutputVersion = $Matches[1]
    }
}
$OutputExe = Join-Path (Split-Path -Parent $ScriptDir) "Installer\AbletonSilentMode-Setup-$OutputVersion.exe"
if (Test-Path $OutputExe) {
    Log "SUCCESS: installer produced at $OutputExe ($((Get-Item $OutputExe).Length) bytes)"
} else {
    Log "WARNING: expected output exe not found at $OutputExe -- check ISCC output above."
}

"=== BUILD_DONE ===" | Add-Content -Path $LogPath
