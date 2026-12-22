# merge_top_owners.ps1
#
# Merges the SteamLadder top-owner IDs into every top_owners_ids.txt instead of
# overwriting them: fresh IDs first, then every ID already present in any list
# (generator's own or user-added). Only 17-digit IDs are kept, no duplicates.
#
#   -Fresh      AE's own cached list (gets the merged result too)
#   -GameList   list next to the generate_emu_config copy in the game folder
#   -CacheRoot  ...\_GBE fork\gse_fork_tools (every <version>\generate_emu_config)

param(
    [Parameter(Mandatory)] [string]$Fresh,
    [string]$GameList,
    [string]$CacheRoot
)

$ErrorActionPreference = 'Stop'
try {
    $base    = (Get-Location).ProviderPath
    $targets = @($Fresh)
    if ($GameList) { $targets += [IO.Path]::Combine($base, $GameList) }
    if ($CacheRoot -and (Test-Path -LiteralPath $CacheRoot)) {
        foreach ($d in @(Get-ChildItem -LiteralPath $CacheRoot -Directory)) {
            $targets += Join-Path $d.FullName 'generate_emu_config\top_owners_ids.txt'
        }
    }

    $seen = New-Object 'Collections.Generic.HashSet[string]'
    $ids  = New-Object 'Collections.Generic.List[string]'
    foreach ($t in $targets) {
        if (-not (Test-Path -LiteralPath $t)) { continue }
        foreach ($line in [IO.File]::ReadAllLines($t)) {
            $id = $line.Trim()
            if ($id -match '^[0-9]{17}$' -and $seen.Add($id)) { $ids.Add($id) }
        }
    }
    if ($ids.Count -eq 0) { throw 'no valid Steam IDs found.' }
} catch {
    Write-Host ('[WARN] Could not merge the top-owners lists: ' + $_.Exception.Message)
    exit 1
}

$text = ($ids -join "`n") + "`n"
$code = 0
foreach ($t in $targets) {
    if (-not (Test-Path -LiteralPath (Split-Path -Parent $t))) { continue }
    try { [IO.File]::WriteAllText($t, $text, [Text.Encoding]::ASCII) }
    catch { Write-Host ('[WARN] Could not update ' + $t + ': ' + $_.Exception.Message); $code = 1 }
}
Write-Host ('[INFO] top_owners_ids.txt merged: {0} unique Steam IDs.' -f $ids.Count)
exit $code
