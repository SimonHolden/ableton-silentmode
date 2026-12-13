#Requires -Version 5.1
<#
.SYNOPSIS
    Move-not-delete: anything a ticked cleanup action would otherwise remove
    goes into a dated subfolder under a configurable archive path instead.

.DESCRIPTION
    One subfolder per cleanup run (named by timestamp), so the whole history
    of what's been cleared on a machine is inspectable later rather than
    just gone. A retention setting prunes the oldest run-folders so this
    doesn't grow forever on a machine that runs for a year.

.NOTES
    Part of the Ableton Silent Mode toolkit.
#>

function New-ArchiveRunFolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ArchiveRootPath,
        [string]$RunLabel = 'cleanup'
    )

    if (-not (Test-Path -LiteralPath $ArchiveRootPath)) {
        New-Item -ItemType Directory -Path $ArchiveRootPath -Force -ErrorAction Stop | Out-Null
    }

    $stamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
    $folderName = "${stamp}_${RunLabel}"
    $runFolder = Join-Path -Path $ArchiveRootPath -ChildPath $folderName

    # Extremely unlikely (would need two runs in the same second with the
    # same label), but cheap to guard against rather than fail a real
    # cleanup pass over a naming collision.
    $suffix = 1
    while (Test-Path -LiteralPath $runFolder) {
        $runFolder = Join-Path -Path $ArchiveRootPath -ChildPath "${folderName}_$suffix"
        $suffix++
    }

    New-Item -ItemType Directory -Path $runFolder -Force -ErrorAction Stop | Out-Null
    return $runFolder
}

function Move-ToArchive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$SourcePath,
        [Parameter(Mandatory)] [string]$ArchiveRunFolder
    )

    if (-not (Test-Path -LiteralPath $SourcePath)) {
        return $false
    }

    $name = Split-Path -Path $SourcePath -Leaf
    $destination = Join-Path -Path $ArchiveRunFolder -ChildPath $name

    # Shouldn't collide within a single run folder (each source name is only
    # ever moved once per run), but guard anyway rather than fail the move.
    $suffix = 1
    while (Test-Path -LiteralPath $destination) {
        $destination = Join-Path -Path $ArchiveRunFolder -ChildPath "${name}.$suffix"
        $suffix++
    }

    Move-Item -LiteralPath $SourcePath -Destination $destination -Force -ErrorAction Stop
    return $true
}

function Clear-OldArchiveRuns {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ArchiveRootPath,
        [int]$RetentionCount = 30
    )

    if (-not (Test-Path -LiteralPath $ArchiveRootPath)) { return }
    if ($RetentionCount -le 0) { return }

    $runFolders = Get-ChildItem -LiteralPath $ArchiveRootPath -Directory -ErrorAction SilentlyContinue |
        Sort-Object -Property CreationTime -Descending

    $toRemove = $runFolders | Select-Object -Skip $RetentionCount
    foreach ($folder in $toRemove) {
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Clear-ArchiveAll {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$ArchiveRootPath)

    if (-not (Test-Path -LiteralPath $ArchiveRootPath)) { return }

    Get-ChildItem -LiteralPath $ArchiveRootPath -ErrorAction SilentlyContinue |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
}

# Removes an empty run folder -- called after a cleanup pass where every
# ticked action found nothing to archive, so we don't leave a trail of empty,
# meaningless timestamped folders behind.
function Remove-ArchiveRunFolderIfEmpty {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$ArchiveRunFolder)

    if (Test-Path -LiteralPath $ArchiveRunFolder) {
        $hasContent = @(Get-ChildItem -LiteralPath $ArchiveRunFolder -Force -ErrorAction SilentlyContinue).Count -gt 0
        if (-not $hasContent) {
            Remove-Item -LiteralPath $ArchiveRunFolder -Force -ErrorAction SilentlyContinue
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Output "This file defines the Archive module (New-ArchiveRunFolder, Move-ToArchive, etc). Dot-source it."
}
