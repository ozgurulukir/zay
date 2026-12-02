#!/usr/bin/env python3
"""Enforce Zay's module-boundary and decision-module purity invariants.

Three checks run over git-tracked files only, so a fresh checkout and CI see
the same tree:

* ``INV-LEAF-1``  — no file under ``lib/`` may import a path under ``src/``.
* ``INV-WIDGET-1`` — no leaf widget under ``src/tui/widgets/`` may import the
  ``src/tui.zig`` umbrella.
* Decision-module purity — the allowlisted modules below must not perform I/O,
  read a clock, spawn a thread, or declare mutable global state above their
  first ``test "`` block. Allocation through an explicit ``gpa`` stays allowed,
  and the ``std.Io.Writer`` / ``std.Io.Reader`` buffer types remain permitted.

Add a purity module by adding its repo-relative path to ``PURE_MODULES``.

Usage: ``python3 scripts/check_boundaries.py``

Exit code 0 = clean; 1 = violations, printed one per line as
``file:line: message``.
"""

import os
import posixpath
import re
import subprocess
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Generated or vendored trees; never walk them even if something is tracked.
SKIP_DIR_PREFIXES = (
    "vendor/",
    "zig-pkg/",
    "zig-out/",
    ".zig-cache/",
    "node_modules/",
)

LEAF_PREFIX = "lib/"
WIDGET_PREFIX = "src/tui/widgets/"
TUI_UMBRELLA = "src/tui.zig"

# One obvious list: adding a decision module is a one-line change.
PURE_MODULES = [
    "src/context/compaction.zig",
    "src/ai/model_compat.zig",
    "src/sigil_query.zig",
]

# Textual tokens rejected above a purity module's first test block. The
# Writer/Reader buffer types are deliberately absent: they are not I/O.
FORBIDDEN_STD_TOKENS = (
    "std.Io.Dir",
    "std.Io.File",
    "std.Io.net",
    "std.Io.Mutex",
    "std.Io.Condition",
    "std.process",
    "std.Thread",
    "std.time",
    "std.posix",
    "std.os",
    "std.fs",
    "std.heap",
)

IMPORT_RE = re.compile(r'@import\s*\(\s*"([^"]+)"\s*\)')
TEST_RE = re.compile(r'^\s*test\s+"')
# Only a column-0 declaration is container-level; indented `var`s are locals
# or struct state and are not global mutable state.
VAR_RE = re.compile(r"^(?:(?:pub|export|extern)\s+)*(?:threadlocal\s+)?var\b")


def iter_tracked_files():
    """Yield repo-relative paths of tracked files, skipping generated trees."""
    tracked = subprocess.run(
        ["git", "ls-files", "-z"], cwd=REPO_ROOT, check=True, capture_output=True
    ).stdout.decode("utf-8")
    for path in tracked.split("\0"):
        if not path:
            continue
        if any(path.startswith(prefix) for prefix in SKIP_DIR_PREFIXES):
            continue
        yield path


def read_lines(path):
    with open(os.path.join(REPO_ROOT, path), "r", encoding="utf-8", errors="replace") as handle:
        return handle.read().splitlines()


def resolve_import(importer, spec):
    """Resolve an @import spec relative to the importing file's directory."""
    return posixpath.normpath(posixpath.join(posixpath.dirname(importer), spec))


def is_under_src(resolved):
    return resolved == "src" or resolved.startswith("src/")


def is_tui_umbrella(resolved, spec):
    # Handles both `@import("../../tui.zig")` and the extension-inferred
    # `@import("../../tui")`. The repo has exactly one `tui.zig` (the
    # umbrella), so a widget naming that basename with a wrong relative
    # depth (for example `../tui.zig` from a flat widget) is still the
    # umbrella intent and must fail.
    if resolved in (TUI_UMBRELLA, TUI_UMBRELLA[: -len(".zig")]):
        return True
    return posixpath.basename(spec) == "tui.zig"


def first_test_line(lines):
    for number, line in enumerate(lines, 1):
        if TEST_RE.match(line):
            return number
    return None


def check_purity(path, lines, violations):
    limit = first_test_line(lines)
    scanned = lines if limit is None else lines[: limit - 1]
    for number, line in enumerate(scanned, 1):
        for token in FORBIDDEN_STD_TOKENS:
            if token in line:
                violations.append(
                    f"{path}:{number}: purity: decision modules must not use {token}"
                )
        if VAR_RE.match(line):
            violations.append(
                f"{path}:{number}: purity: decision modules must not declare mutable global state"
            )


def main():
    violations = []
    for path in iter_tracked_files():
        if not path.endswith(".zig"):
            continue
        is_leaf = path.startswith(LEAF_PREFIX)
        is_widget = path.startswith(WIDGET_PREFIX)
        is_pure = path in PURE_MODULES
        if not (is_leaf or is_widget or is_pure):
            continue
        lines = read_lines(path)
        if is_leaf or is_widget:
            for number, line in enumerate(lines, 1):
                for match in IMPORT_RE.finditer(line):
                    spec = match.group(1)
                    resolved = resolve_import(path, spec)
                    if is_leaf and is_under_src(resolved):
                        violations.append(
                            f"{path}:{number}: INV-LEAF-1: lib/ module imports src/ "
                            f"(resolves to {resolved})"
                        )
                    if is_widget and is_tui_umbrella(resolved, spec):
                        violations.append(
                            f"{path}:{number}: INV-WIDGET-1: widget imports the "
                            f"src/tui.zig umbrella (import {spec!r})"
                        )
        if is_pure:
            check_purity(path, lines, violations)

    for violation in violations:
        print(violation)
    if violations:
        print(f"\n{len(violations)} boundary violation(s) found", file=sys.stderr)
        return 1
    print("module boundaries and decision-module purity look clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
