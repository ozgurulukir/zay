#!/usr/bin/env python3
"""Run Zay's `std.testing.fuzz` targets.

The Zig build runner enables true fuzzing only through its own `--fuzz=<n>`
flag, so this wrapper shells out to `zig build test --fuzz=<budget>` once per
target (reading `tests/fuzz/targets.json`). A normal `zig build test` runs the
checked-in corpus only and never enters this script.

Each nested build gets its own `--cache-dir` (filtered test binaries are not
distinguished by Zig's cache key, so sharing a directory would run the wrong
target) and therefore cannot deadlock on the local cache lock held by the outer
`zig build fuzz` invocation.

The nested build defaults to `ReleaseSafe`: Zig 0.16.0's Debug test runner does
not compile its fuzz error path (`*builtin.StackTrace` vs
`*const debug.StackTrace`), while ReleaseSafe disables error return traces and
still keeps the safety checks that turn memory bugs into fuzz failures.

Zig 0.16.0 calls `step.fail()` when the fuzzer finds a crash, but the parent
`zig build` process still exits 0. The runner's diagnostics and its reproducer
file are the real failure signal, so both are checked below.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGETS_FILE = ROOT / "tests" / "fuzz" / "targets.json"

FUZZ_CRASH_MARKERS = (
    "input saved to",
    "exited with code",
    "terminated with signal",
)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--target",
        action="append",
        default=None,
        metavar="NAME",
        help="fuzz target to run (repeatable; default: every target)",
    )
    parser.add_argument(
        "--budget",
        type=int,
        default=None,
        metavar="N",
        help="iterations per target, overriding targets.json",
    )
    parser.add_argument(
        "--nightly",
        action="store_true",
        help="use each target's budget from targets.json instead of default_budget",
    )
    parser.add_argument(
        "--zig",
        default="zig",
        help="Zig executable to invoke (default: zig from PATH)",
    )
    parser.add_argument(
        "--optimize",
        default="ReleaseSafe",
        help="optimization mode for the nested build (default: ReleaseSafe)",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=1800,
        metavar="SECONDS",
        help="per-target wall-clock limit (default: 1800; 0 disables)",
    )
    return parser.parse_args()


def load_targets() -> tuple[list[dict], int]:
    try:
        data = json.loads(TARGETS_FILE.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"cannot read {TARGETS_FILE.relative_to(ROOT)}: {exc}") from exc
    targets = data.get("targets")
    if not isinstance(targets, list) or not targets:
        raise SystemExit(f"{TARGETS_FILE.relative_to(ROOT)}: 'targets' must be a non-empty list")
    for target in targets:
        missing = {"name", "test", "module", "budget"} - target.keys()
        if missing:
            raise SystemExit(f"invalid fuzz target {target!r}: missing {sorted(missing)}")
    return targets, data.get("default_budget", 1000)


def crash_files(cache_dir: Path) -> dict[str, int]:
    """Snapshot reproducer paths and mtimes under a target's cache directory."""
    return {
        str(path): path.stat().st_mtime_ns
        for path in cache_dir.glob("**/f/crash")
        if path.is_file()
    }


def main() -> int:
    args = parse_args()
    targets, default_budget = load_targets()
    known = {target["name"] for target in targets}

    if args.target:
        unknown = sorted(set(args.target) - known)
        if unknown:
            print(f"unknown fuzz target(s): {', '.join(unknown)}", file=sys.stderr)
            print(f"known targets: {', '.join(sorted(known))}", file=sys.stderr)
            return 2
        wanted = set(args.target)
        targets = [target for target in targets if target["name"] in wanted]

    if args.budget is not None and args.budget <= 0:
        print("--budget must be positive", file=sys.stderr)
        return 2
    if args.timeout < 0:
        print("--timeout must be non-negative", file=sys.stderr)
        return 2
    if default_budget <= 0:
        print("targets.json default_budget must be positive", file=sys.stderr)
        return 2
    if not targets:
        print("no fuzz targets selected", file=sys.stderr)
        return 2

    failures: list[str] = []
    for target in targets:
        if args.budget is not None:
            budget = args.budget
        elif args.nightly:
            budget = target["budget"]
        else:
            budget = default_budget
        cache_dir = ROOT / ".zig-cache" / "fuzz" / target["name"]
        command = [
            args.zig,
            "build",
            "test",
            f"--fuzz={budget}",
            f"-Dtest-filter={target['test']}",
            f"-Doptimize={args.optimize}",
            "--cache-dir",
            str(cache_dir),
        ]
        print(f"==> fuzz {target['name']} ({target['module']}), budget={budget}")
        print("    " + " ".join(command), flush=True)

        before = crash_files(cache_dir)
        try:
            completed = subprocess.run(
                command,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=args.timeout or None,
            )
        except subprocess.TimeoutExpired as exc:
            completed = exc

        stdout = completed.stdout or ""
        stderr = completed.stderr or ""
        if stdout:
            print(stdout, end="" if stdout.endswith("\n") else "\n")
        if stderr:
            print(stderr, file=sys.stderr, end="" if stderr.endswith("\n") else "\n")

        after = crash_files(cache_dir)
        new_crash = any(path not in before or stamp != before[path] for path, stamp in after.items())
        timed_out = isinstance(completed, subprocess.TimeoutExpired)
        crashed = (
            timed_out
            or completed.returncode not in (None, 0)
            or any(marker in stdout + "\n" + stderr for marker in FUZZ_CRASH_MARKERS)
            or new_crash
        )
        if crashed:
            failures.append(target["name"])
            reason = "timed out" if timed_out else "fuzzer reported a crash"
            print(f"fuzz {target['name']} failed: {reason}", file=sys.stderr)
            for path in sorted(set(after) - set(before)):
                print(f"reproducer: {Path(path).relative_to(ROOT)}", file=sys.stderr)

    if failures:
        print(f"failed targets: {', '.join(failures)}", file=sys.stderr)
        print(
            "crashing inputs are under .zig-cache/fuzz/<target>; promote the "
            "reproducer into tests/fuzz/corpus/<target>/",
            file=sys.stderr,
        )
        return 1

    print(f"passed {len(targets)} fuzz target(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
