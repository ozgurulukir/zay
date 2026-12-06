[CmdletBinding()]
param(
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"

if (-not $SkipBuild) {
    & zig build test-plugin
    if ($LASTEXITCODE -ne 0) { throw "zig build test-plugin failed" }

    & zig build test
    if ($LASTEXITCODE -ne 0) { throw "zig build test failed" }
}

$documentationScopes = @("docs/plugins", "plugins")
foreach ($forbidden in @("cp -r", "in_progress")) {
    # Keep stderr out of $matches: an rg warning with exit 1 must not be
    # mistaken for forbidden text.
    $matches = & rg --fixed-strings --line-number --glob "*.md" --glob "*.lua" $forbidden @documentationScopes 2>$null
    $rgExit = $LASTEXITCODE
    # rg exits 0 for matches (the failing case), 1 for "no matches" (the
    # passing case), and 2 for an operational error, which must also fail
    # the gate (#776).
    if ($rgExit -eq 2) {
        throw "rg failed (exit 2) while scanning for '$forbidden' (bad glob or unreadable path)"
    }
    if ($rgExit -eq 0) {
        throw "Forbidden plugin documentation text '$forbidden' remains:`n$($matches -join "`n")"
    }
}

& git diff --check
if ($LASTEXITCODE -ne 0) { throw "git diff --check failed" }

Write-Host "Plugin quality verification passed."
