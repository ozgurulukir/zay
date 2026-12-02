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
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGETS_FILE = ROOT / "tests" / "fuzz" / "targets.json"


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
    return parser.parse_args()


def load_targets() -> tuple[list[dict], int]:
    data = json.loads(TARGETS_FILE.read_text())
    return data["targets"], data.get("default_budget", 1000)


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
        completed = subprocess.run(command, cwd=ROOT)
        if completed.returncode != 0:
            failures.append(target["name"])
            print(
                f"fuzz {target['name']} failed with exit code {completed.returncode}",
                file=sys.stderr,
            )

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
