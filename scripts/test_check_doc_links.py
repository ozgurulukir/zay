#!/usr/bin/env python3
"""Self-tests for scripts/check_doc_links.py.

The checker's job is to accept exactly the anchors GitHub resolves and reject
the rest, so the tests pin the two places where the slugger has historically
diverged (#792): Unicode folding, and the duplicate-heading counter. A
temporary git repository fixture keeps `iter_markdown_files` (which asks git
for tracked paths) honest without touching the real docs tree.
"""

import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_doc_links  # noqa: E402


class TempGitRepo:
    """Minimal git repository fixture under the checker's scan roots."""

    def __init__(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = self._tmp.name
        self._git("init", "-q")
        self.write("README.md", "# Docs\n")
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

    def stage_all(self):
        self._git("add", "-A")

    def run_check(self):
        old_root = check_doc_links.REPO_ROOT
        old_cwd = os.getcwd()
        check_doc_links.REPO_ROOT = self.root
        stdout = io.StringIO()
        stderr = io.StringIO()
        try:
            # The checker resolves scan paths relative to the process cwd (CI
            # always runs it from the repo root), so the fixture must too.
            os.chdir(self.root)
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                code = check_doc_links.main()
        finally:
            os.chdir(old_cwd)
            check_doc_links.REPO_ROOT = old_root
        return code, stdout.getvalue(), stderr.getvalue()

    def cleanup(self):
        self._tmp.cleanup()


class GithubSlugTests(unittest.TestCase):
    def test_keeps_unicode_letters_and_marks(self):
        # GitHub never folds compatibility forms, so accent folding would
        # accept `#cafe` for a `café` heading that 404s.
        self.assertEqual(check_doc_links.github_slug("café"), "café")
        self.assertEqual(check_doc_links.github_slug("Über"), "über")

    def test_drops_punctuation_and_html(self):
        self.assertEqual(check_doc_links.github_slug("A <b>bold</b> claim"), "a-bold-claim")
        self.assertEqual(check_doc_links.github_slug("Use `zigdoc` to discover APIs"), "use-zigdoc-to-discover-apis")

    def test_inline_link_keeps_target_text(self):
        self.assertEqual(check_doc_links.github_slug("See [the guide](x.md)"), "see-the-guide")

    def test_spaces_hyphens_underscores(self):
        self.assertEqual(check_doc_links.github_slug("Shared shell-tool pipeline"), "shared-shell-tool-pipeline")
        self.assertEqual(check_doc_links.github_slug("INV_LEAF_1"), "inv_leaf_1")

    def test_strips_trailing_hashes_and_whitespace(self):
        self.assertEqual(check_doc_links.github_slug("  Header  "), "header")


class HeadingSlugDedupTests(unittest.TestCase):
    def setUp(self):
        self.repo = TempGitRepo()
        self.addCleanup(self.repo.cleanup)

    def test_duplicate_headings_get_sequential_suffixes(self):
        self.repo.write("README.md", "# Hello\n## Hello 1\n## Hello\n")
        self.assertEqual(
            check_doc_links.heading_slugs(os.path.join(self.repo.root, "README.md")),
            {"hello", "hello-1", "hello-2"},
        )

    def test_generated_slugs_seed_the_counter(self):
        # The middle heading's own slug is `hello-1`; a base-only counter would
        # emit `hello-1` twice and hide a broken `#hello-2` link.
        self.repo.write("README.md", "# Hello\n## Hello 1\n## Hello\n")
        slugs = check_doc_links.heading_slugs(os.path.join(self.repo.root, "README.md"))
        self.assertIn("hello-2", slugs)

    def test_headings_inside_fences_are_ignored(self):
        self.repo.write("README.md", "# Real\n```md\n# Fenced\n```\n")
        self.assertEqual(
            check_doc_links.heading_slugs(os.path.join(self.repo.root, "README.md")),
            {"real"},
        )


class AnchorLookupTests(unittest.TestCase):
    def test_exact_and_percent_decoded(self):
        self.assertEqual(check_doc_links._lookup_anchor("café", {"café"}), "café")
        self.assertEqual(check_doc_links._lookup_anchor("caf%C3%A9", {"café"}), "café")

    def test_rejects_folded_form(self):
        self.assertIsNone(check_doc_links._lookup_anchor("cafe", {"café"}))


class CheckDocLinksEndToEndTests(unittest.TestCase):
    def setUp(self):
        self.repo = TempGitRepo()
        self.addCleanup(self.repo.cleanup)

    def test_valid_relative_link_and_anchor_pass(self):
        self.repo.write("docs/guide.md", "# Install notes\n")
        self.repo.write("README.md", "# Docs\nSee [install](docs/guide.md#install-notes).\n")
        self.repo.stage_all()

        code, out, err = self.repo.run_check()
        self.assertEqual(code, 0, msg=f"stdout={out}\nstderr={err}")

    def test_broken_anchor_reports_the_target(self):
        self.repo.write("docs/guide.md", "# Install notes\n")
        self.repo.write("README.md", "# Docs\nSee [install](docs/guide.md#nope).\n")
        self.repo.stage_all()

        code, out, _ = self.repo.run_check()
        self.assertEqual(code, 1)
        self.assertIn("broken anchor docs/guide.md#nope", out)

    def test_duplicate_heading_third_anchor_resolves(self):
        self.repo.write("docs/guide.md", "# Hello\n## Hello 1\n## Hello\n")
        self.repo.write("README.md", "# Docs\nSee [third](docs/guide.md#hello-2).\n")
        self.repo.stage_all()

        code, out, err = self.repo.run_check()
        self.assertEqual(code, 0, msg=f"stdout={out}\nstderr={err}")

    def test_missing_target_reported(self):
        self.repo.write("README.md", "# Docs\nSee [gone](docs/gone.md).\n")
        self.repo.stage_all()

        code, out, _ = self.repo.run_check()
        self.assertEqual(code, 1)
        self.assertIn("missing target docs/gone.md", out)

    def test_untracked_markdown_is_not_checked(self):
        self.repo.write("docs/wip.md", "# Wip\n[broken](missing.md)\n")
        # Deliberately not staged: a fresh checkout would not contain it.
        code, out, err = self.repo.run_check()
        self.assertEqual(code, 0, msg=f"stdout={out}\nstderr={err}")


if __name__ == "__main__":
    unittest.main()
