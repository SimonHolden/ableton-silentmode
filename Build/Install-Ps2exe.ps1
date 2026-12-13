#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

try {
    if (Get-Module -ListAvailable -Name ps2exe) {
        Write-Output "ps2exe already installed."
        exit 0
    }

    Write-Output "Installing NuGet package provider (needed by Install-Module)..."
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null

    Write-Output "Trusting PSGallery for this install..."
    try { Set-PSRepository -Name PSGallery -InstallationPolicy Trusted } catch { Write-Output "  (could not set PSGallery trusted, continuing anyway: $($_.Exception.Message))" }

    Write-Output "Installing ps2exe module (CurrentUser scope)..."
    Install-Module -Name ps2exe -Scope CurrentUser -Force -AllowClobber

    Write-Output "ps2exe installed successfully."
} catch {
    Write-Output "FAILED to install ps2exe: $($_.Exception.Message)"
    exit 1
}
