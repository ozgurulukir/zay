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
    $matches = & rg --fixed-strings --line-number --glob "*.md" --glob "*.lua" $forbidden @documentationScopes 2>&1
    $rgExit = $LASTEXITCODE
    # rg exits 1 for "no matches" (the passing case) and 2 for an operational
    # error (bad glob, unreadable path), which must fail the gate (#776).
    if ($rgExit -ne 1) {
        throw "rg failed (exit $rgExit) while scanning for '$forbidden':`n$($matches -join "`n")"
    }
    if ($matches) {
        throw "Forbidden plugin documentation text '$forbidden' remains:`n$($matches -join "`n")"
    }
}

& git diff --check
if ($LASTEXITCODE -ne 0) { throw "git diff --check failed" }

Write-Host "Plugin quality verification passed."
