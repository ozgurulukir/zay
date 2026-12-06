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

# `grep -R` rather than ripgrep: windows-latest does not ship `rg`, and this
# script is the Windows quality gate that has to run there (#792). `--` stops a
# forbidden phrase starting with `-` from being parsed as an option.
$documentationScopes = @("docs/plugins", "plugins")
foreach ($forbidden in @("cp -r", "in_progress")) {
    # Keep stderr out of $matches: a grep warning with exit 2 must not be
    # mistaken for forbidden text.
    $matches = & grep -R -n -I -E --include="*.md" --include="*.lua" -e $forbidden -- @documentationScopes 2>$null
    $grepExit = $LASTEXITCODE
    # grep exits 0 for matches (the failing case), 1 for "no matches" (the
    # passing case), and 2 for an operational error, which must also fail
    # the gate (#776).
    if ($grepExit -eq 2) {
        throw "grep failed (exit 2) while scanning for '$forbidden' (unreadable path or bad include)"
    }
    if ($grepExit -eq 0) {
        throw "Forbidden plugin documentation text '$forbidden' remains:`n$($matches -join "`n")"
    }
}

& git diff --check
if ($LASTEXITCODE -ne 0) { throw "git diff --check failed" }

Write-Host "Plugin quality verification passed."
