#!/usr/bin/env python3
"""Self-tests for scripts/check_boundaries.py using a temporary git repo fixture."""

import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_boundaries  # noqa: E402


class TempGitRepo:
    """Minimal git repository fixture with the configured PURE_MODULES present."""

    def __init__(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = self._tmp.name
        self._git("init", "-q")
        for pure_path in check_boundaries.PURE_MODULES:
            self.write(pure_path, "pub fn ok() void {}\n")
        self.stage_all()

    def _git(self, *args):
        return subprocess.run(
            ["git", *args],
            cwd=self.root,
            check=True,
            capture_output=True,
            text=True,
        )

    def write(self, rel_path, content):
        full = os.path.join(self.root, rel_path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as handle:
            handle.write(content)

    def remove_from_disk(self, rel_path):
        os.remove(os.path.join(self.root, rel_path))

    def stage_all(self):
        self._git("add", "-A")

    def run_check(self):
        old_root = check_boundaries.REPO_ROOT
        check_boundaries.REPO_ROOT = self.root
        stdout = io.StringIO()
        stderr = io.StringIO()
        try:
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                code = check_boundaries.main()
        finally:
            check_boundaries.REPO_ROOT = old_root
        return code, stdout.getvalue(), stderr.getvalue()

    def cleanup(self):
        self._tmp.cleanup()


class CheckBoundariesTests(unittest.TestCase):
    def setUp(self):
        self.repo = TempGitRepo()
        self.addCleanup(self.repo.cleanup)

    def test_clean_tree_exits_zero(self):
        self.repo.write("lib/foo.zig", 'const std = @import("std");\n')
        self.repo.write("src/tui/widgets/bar.zig", 'const std = @import("std");\n')
        self.repo.stage_all()

        code, out, err = self.repo.run_check()
        self.assertEqual(code, 0, msg=f"stdout={out}\nstderr={err}")

    def test_inv_leaf_1_detected_with_file_and_line(self):
        self.repo.write(
            "lib/bad.zig",
            'const std = @import("std");\n'
            'const app = @import("../src/app.zig");\n',
        )
        self.repo.stage_all()

        code, out, _ = self.repo.run_check()
        self.assertEqual(code, 1)
        self.assertIn("lib/bad.zig:2: INV-LEAF-1:", out)

    def test_inv_widget_1_detected_with_file_and_line(self):
        self.repo.write(
            "src/tui/widgets/bad_widget.zig",
            'const std = @import("std");\n'
            'const tui = @import("../../tui.zig");\n',
        )
        self.repo.stage_all()

        code, out, _ = self.repo.run_check()
        self.assertEqual(code, 1)
        self.assertIn("src/tui/widgets/bad_widget.zig:2: INV-WIDGET-1:", out)

    def test_purity_violations_detected_with_file_and_line(self):
        pure_path = check_boundaries.PURE_MODULES[0]
        self.repo.write(
            pure_path,
            "const std = @import(\"std\");\n"
            "var global_counter: usize = 0;\n"
            "pub fn run(io: std.Io) void {\n"
            "    _ = io.concurrent(work, .{});\n"
            "}\n"
            "fn work() void {}\n",
        )
        self.repo.stage_all()

        code, out, _ = self.repo.run_check()
        self.assertEqual(code, 1)
        self.assertIn(f"{pure_path}:2: purity: decision modules must not declare mutable global state", out)
        self.assertIn(f"{pure_path}:4: purity: decision modules must not use io.concurrent", out)

    def test_commented_and_string_literal_imports_and_tokens_ignored(self):
        self.repo.write(
            "lib/commented.zig",
            '// const app = @import("../src/app.zig");\n'
            'const doc = "example: @import(\\"../src/app.zig\\")";\n',
        )
        pure_path = check_boundaries.PURE_MODULES[0]
        self.repo.write(
            pure_path,
            "// std.fs.cwd() and io.concurrent are forbidden here\n"
            'const note = "std.process.Child";\n'
            "pub fn ok() void {}\n",
        )
        self.repo.stage_all()

        code, out, err = self.repo.run_check()
        self.assertEqual(code, 0, msg=f"stdout={out}\nstderr={err}")

    def test_multiline_import_is_flagged(self):
        self.repo.write(
            "lib/multiline.zig",
            "const app = @import(\n"
            '    "../src/app.zig"\n'
            ");\n",
        )
        self.repo.stage_all()

        code, out, _ = self.repo.run_check()
        self.assertEqual(code, 1)
        self.assertIn("lib/multiline.zig:1: INV-LEAF-1:", out)

    def test_forbidden_tokens_inside_named_and_anonymous_test_blocks_ignored(self):
        pure_a = check_boundaries.PURE_MODULES[0]
        pure_b = check_boundaries.PURE_MODULES[1]
        self.repo.write(
            pure_a,
            "pub fn ok() void {}\n"
            'test "named test" {\n'
            "    _ = std.fs.cwd();\n"
            "}\n",
        )
        self.repo.write(
            pure_b,
            "pub fn ok() void {}\n"
            "test {\n"
            "    _ = std.time.milliTimestamp();\n"
            "}\n",
        )
        self.repo.stage_all()

        code, out, err = self.repo.run_check()
        self.assertEqual(code, 0, msg=f"stdout={out}\nstderr={err}")

    def test_deleted_tracked_file_is_skipped_not_crashed(self):
        self.repo.write("lib/vanished.zig", "pub fn ok() void {}\n")
        self.repo.stage_all()
        self.repo.remove_from_disk("lib/vanished.zig")

        code, out, err = self.repo.run_check()
        self.assertEqual(code, 0, msg=f"stdout={out}\nstderr={err}")
        self.assertIn("lib/vanished.zig:1: skipped, unreadable", err)


if __name__ == "__main__":
    unittest.main()
