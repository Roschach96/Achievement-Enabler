# core\common\check_ach_schema.ps1
#
# Checks that a steam_settings\achievements.json is a usable schema, not
# just that the file exists.
#
#   -Path <achievements.json>
#
# Usable = a JSON array with at least one object whose "name" (the API name)
# is a non-empty string. Entries without one are ignored, so valid partial
# output still counts as usable.
#
# Exit codes:
#   0 - usable
#   1 - missing
#   2 - present but unusable (empty, malformed, or no valid entry)
#
# Dot-source it (. check_ach_schema.ps1) to get Test-AchSchema without
# running the check.

function Test-AchSchema([string]$Path) {
    # Returns @{ Status = 'ok'|'missing'|'invalid'; Count = <valid entries>; Reason = <text> }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @{ Status = 'missing'; Count = 0; Reason = 'file not found' }
    }
    try {
        $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    } catch {
        return @{ Status = 'invalid'; Count = 0; Reason = 'could not read the file' }
    }
    if (-not $raw -or -not $raw.Trim()) {
        return @{ Status = 'invalid'; Count = 0; Reason = 'file is empty' }
    }
    $t = $raw.Trim().TrimStart([char]0xFEFF)
    if ($t[0] -ne '[') {
        return @{ Status = 'invalid'; Count = 0; Reason = 'not a JSON array of achievements' }
    }
    # Some JSON parsers accept a truncated file - a cut-off write never ends in ']'.
    if ($t[$t.Length - 1] -ne ']') {
        return @{ Status = 'invalid'; Count = 0; Reason = 'truncated (does not end with ])' }
    }
    if ($t -match '^\[\s*\]$') {
        return @{ Status = 'invalid'; Count = 0; Reason = 'empty achievement list' }
    }
    try {
        $data = $t | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return @{ Status = 'invalid'; Count = 0; Reason = 'not valid JSON (truncated or corrupted)' }
    }
    # ConvertFrom-Json unrolls a one-element array - force it back.
    if ($null -eq $data) {
        return @{ Status = 'invalid'; Count = 0; Reason = 'empty achievement list' }
    }
    $valid = @(@($data) | Where-Object {
        $_ -is [pscustomobject] -and $_.name -is [string] -and $_.name.Trim()
    }).Count
    if ($valid -eq 0) {
        return @{ Status = 'invalid'; Count = 0; Reason = 'no entry has an achievement API name' }
    }
    return @{ Status = 'ok'; Count = $valid; Reason = '' }
}

if ($MyInvocation.InvocationName -ne '.') {
    $p = $args[0]
    if ($args.Count -ge 2 -and $args[0] -eq '-Path') { $p = $args[1] }
    $r = Test-AchSchema $p
    switch ($r.Status) {
        'ok'      { exit 0 }
        'missing' { exit 1 }
        default   { Write-Host "[WARN] achievements.json is unusable: $($r.Reason)."; exit 2 }
    }
}
