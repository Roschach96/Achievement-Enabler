# adapters\gog_universelan\gog_info.ps1
#
# Shared goggame-*.info readers for the GOG UniverseLAN adapter. Dot-source
# this file; it does nothing on its own.
#
# A GOG install has one goggame-<id>.info per product it contains: the base
# game AND every installed DLC. Each file's own "gameId" is that product's ID,
# but every one of them carries the base game's ID in "rootGameId". So the
# App ID UniverseLAN / the Achievements app expect is ALWAYS rootGameId -
# never the number in whichever file name happens to sort first (on
# Blasphemous that picked DLC 1772598132 instead of the game 2068474256).
#
# Defines: Get-GogInfoFiles, Get-GogAppId, Get-GogPrimaryExeRel

function Get-GogInfoFiles {
    # Returns parsed goggame-*.info objects (root first, recursive fallback).
    # Each item: File, GameId, RootGameId, Name, Data
    param([string]$GameFolder)

    $files = @(Get-ChildItem -LiteralPath $GameFolder -Filter 'goggame-*.info' -File -Force -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) {
        $files = @(Get-ChildItem -LiteralPath $GameFolder -Recurse -Filter 'goggame-*.info' -File -Force -ErrorAction SilentlyContinue)
    }

    $result = @()
    foreach ($f in $files) {
        $data = $null
        try { $data = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
        $idFromName = if ($f.Name -match 'goggame-(?<id>\d+)\.info') { $Matches['id'] } else { $null }
        $gameId     = if ($data -and $data.gameId)     { [string]$data.gameId }     else { $idFromName }
        $rootId     = if ($data -and $data.rootGameId) { [string]$data.rootGameId } else { $null }
        $result += [PSCustomObject]@{
            File       = $f
            GameId     = $gameId
            RootGameId = $rootId
            Name       = if ($data) { [string]$data.name } else { "" }
            Data       = $data
        }
    }
    return $result
}

function Get-GogAppId {
    # Base-game GOG App ID: rootGameId from the .info files (most common value
    # if they ever disagree). Falls back to the file whose gameId has no
    # rootGameId / is the only one, then to the lowest-numbered file name.
    param([string]$GameFolder, [switch]$Quiet)

    $infos = @(Get-GogInfoFiles -GameFolder $GameFolder)
    if ($infos.Count -eq 0) { return $null }

    $roots = @($infos | Where-Object { $_.RootGameId } | Group-Object RootGameId | Sort-Object Count -Descending)
    if ($roots.Count -gt 0) {
        $appId = $roots[0].Name
        if (-not $Quiet) {
            $main = $infos | Where-Object { $_.GameId -eq $appId } | Select-Object -First 1
            $label = if ($main -and $main.Name) { " ($($main.Name))" } else { "" }
            Write-Host "[INFO] GOG rootGameId read from $($infos.Count) goggame-*.info file(s): $appId$label"
            if ($infos.Count -gt 1) {
                $dlcIds = @($infos | Where-Object { $_.GameId -and $_.GameId -ne $appId } | ForEach-Object { $_.GameId })
                if ($dlcIds.Count -gt 0) { Write-Host "[INFO] Ignoring DLC ID(s): $($dlcIds -join ', ')" }
            }
        }
        return $appId
    }

    # No parsable rootGameId anywhere - old/odd install.
    $fallback = $infos | Where-Object { $_.GameId } | Sort-Object { [int64]$_.GameId } | Select-Object -First 1
    if ($fallback) {
        if (-not $Quiet) {
            Write-Host "[WARN] No rootGameId in goggame-*.info - using ID from file name: $($fallback.GameId)"
            if ($infos.Count -gt 1) { Write-Host "[WARN] Multiple .info files found; verify this is the base game, not a DLC." }
        }
        return $fallback.GameId
    }
    return $null
}

function Get-GogPrimaryExeRel {
    # Relative path of the base game's primary play task (isPrimary + FileTask),
    # straight from goggame-<rootGameId>.info. $null if unavailable.
    param([string]$GameFolder)

    $infos  = @(Get-GogInfoFiles -GameFolder $GameFolder)
    $appId  = Get-GogAppId -GameFolder $GameFolder -Quiet
    $main   = $infos | Where-Object { $_.GameId -eq $appId -and $_.Data } | Select-Object -First 1
    if (-not $main -or -not $main.Data.playTasks) { return $null }

    $task = @($main.Data.playTasks) | Where-Object { $_.isPrimary -and $_.type -eq 'FileTask' -and $_.path } | Select-Object -First 1
    if (-not $task) {
        $task = @($main.Data.playTasks) | Where-Object { $_.type -eq 'FileTask' -and $_.path -match '\.exe$' } | Select-Object -First 1
    }
    if ($task) { return ([string]$task.path).Replace('/', '\') }
    return $null
}
