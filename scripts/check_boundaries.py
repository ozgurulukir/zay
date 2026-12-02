#!/usr/bin/env python3
"""Enforce Zay's module-boundary and decision-module purity invariants.

Three checks run over git-tracked files only, so a fresh checkout and CI see
the same tree:

* ``INV-LEAF-1``  — no file under ``lib/`` may import a path under ``src/``.
* ``INV-WIDGET-1`` — no leaf widget under ``src/tui/widgets/`` may import the
  ``src/tui.zig`` umbrella.
* Decision-module purity — the allowlisted modules below must not perform I/O,
  read a clock, spawn a thread, or declare mutable global state above their
  first ``test`` block. Allocation through an explicit ``gpa`` stays allowed,
  and the ``std.Io.Writer`` / ``std.Io.Reader`` buffer types remain permitted.

Comments and string literals are masked before matching, so a comment that
explains *why* a token is forbidden cannot fail the gate it documents. An
``@import`` is only considered when its keyword survives in the masked copy
(real code, not text inside a comment or string).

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

from zig_source_mask import mask_non_code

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
# ``io.concurrent`` is Zay's actual spawn seam (std.Io.Future jobs).
FORBIDDEN_STD_TOKENS = (
    "std.Io.Dir",
    "std.Io.File",
    "std.Io.net",
    "std.Io.Mutex",
    "std.Io.Condition",
    "std.process",
    "std.Thread",
    "io.concurrent",
    "std.time",
    "std.posix",
    "std.os",
    "std.fs",
    "std.heap",
)

# DOTALL so a valid `@import(\n "path"\n)` is not missed.
IMPORT_RE = re.compile(r'@import\s*\(\s*"([^"]+)"\s*\)', re.DOTALL)
# Both named tests and anonymous `test { ... }` blocks end the production scan.
TEST_RE = re.compile(r'^\s*test\s+(?:"|\{)')
TOKEN_RE = re.compile(
    r"\b(?:" + "|".join(re.escape(token) for token in FORBIDDEN_STD_TOKENS) + r")\b"
)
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


def read_source(path):
    with open(
        os.path.join(REPO_ROOT, path), "r", encoding="utf-8", errors="replace"
    ) as handle:
        text = handle.read()
    masked = mask_non_code(text)
    return text, masked, masked.splitlines()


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


def check_purity(path, original_lines, masked_lines, violations):
    limit = first_test_line(original_lines)
    scanned = masked_lines if limit is None else masked_lines[: limit - 1]
    for number, line in enumerate(scanned, 1):
        for match in TOKEN_RE.finditer(line):
            violations.append(
                f"{path}:{number}: purity: decision modules must not use {match.group(0)}"
            )
        if VAR_RE.match(line):
            violations.append(
                f"{path}:{number}: purity: decision modules must not declare mutable global state"
            )


def main():
    files = list(iter_tracked_files())
    tracked = set(files)
    missing = [path for path in PURE_MODULES if path not in tracked]
    if missing:
        print(
            f"configured purity module(s) not tracked: {', '.join(missing)}",
            file=sys.stderr,
        )
        return 1

    violations = []
    for path in files:
        if not path.endswith(".zig"):
            continue
        is_leaf = path.startswith(LEAF_PREFIX)
        is_widget = path.startswith(WIDGET_PREFIX)
        is_pure = path in PURE_MODULES
        if not (is_leaf or is_widget or is_pure):
            continue
        try:
            text, masked, masked_lines = read_source(path)
        except OSError as exc:
            # A tracked file deleted from the working tree (e.g. mid-refactor)
            # is not a boundary violation; the index still lists it.
            print(f"{path}:1: skipped, unreadable ({exc})", file=sys.stderr)
            continue
        if is_leaf or is_widget:
            for match in IMPORT_RE.finditer(text):
                if masked[match.start() : match.start() + len("@import")] != "@import":
                    continue
                spec = match.group(1)
                number = text.count("\n", 0, match.start()) + 1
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
            check_purity(path, text.splitlines(), masked_lines, violations)

    for violation in violations:
        print(violation)
    if violations:
        print(f"\n{len(violations)} boundary violation(s) found", file=sys.stderr)
        return 1
    print("module boundaries and decision-module purity look clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
