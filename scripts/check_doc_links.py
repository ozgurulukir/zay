#!/usr/bin/env python3
"""Check that relative links and heading anchors in the repo docs resolve.

Scans AGENTS.md, README.md, and every Markdown file under docs/ (dated plan
snapshots under docs/plans/ are excluded on purpose: they record what was true
when written). Verifies that each internal link target exists on disk and that
a `path#anchor` target's anchor matches a real heading, using GitHub's slug
rules so the check matches what a reader lands on.

Exit code 0 = all links resolve; 1 = at least one broken link.
"""

import os
import re
import subprocess
import sys
import unicodedata
import urllib.parse

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Files and trees scanned for links. docs/plans/ holds dated planning
# snapshots, so its links are historical records, not live documentation.
SCAN_ROOTS = ["AGENTS.md", "README.md", "docs"]
SKIP_DIRS = {"plans"}

# `path#L42` is GitHub's source-line permalink style: valid for code files on
# github.com, never a heading anchor.
LINE_PERMALINK_RE = re.compile(r"^L\d+$")

LINK_RE = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*$")
FENCE_RE = re.compile(r"^(?:```+|~~~+)\s*\S*\s*$")


def strip_fenced_blocks(text):
    """Remove fenced code blocks so example links inside them are not checked."""
    out_lines = []
    in_fence = False
    for line in text.splitlines():
        if FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if not in_fence:
            out_lines.append(line)
    return "\n".join(out_lines)


RAW_HTML_RE = re.compile(r"<[^>]+>")
MD_LINK_RE = re.compile(r"!?\[([^\]]*)\]\([^)]*\)")


def github_slug(heading_text):
    """Slugify heading text closely following GitHub's slugger for `#anchor` links.

    GitHub does not fold compatibility forms (no NFKD) and does not strip
    combining marks: `café` and `Über` keep their accents, so `#cafe` is a
    404. It lowercases, drops anything that is not a Unicode letter, mark,
    number, space, hyphen, or underscore, and only then maps spaces to
    hyphens. Raw HTML tags and the target part of inline links are dropped
    because they never reach the rendered heading text. This approximates the
    rendered-text slugger for the constructs used in this repo; image alt text,
    autolinks, and reference links are not reconstructed.
    """
    text = MD_LINK_RE.sub(r"\1", heading_text)
    text = RAW_HTML_RE.sub("", text)
    text = text.strip().lower()
    text = "".join(
        ch
        for ch in text
        if ch in " _-" or unicodedata.category(ch)[0] in ("L", "M", "N")
    )
    return text.replace(" ", "-")


def heading_slugs(path):
    """Return the set of GitHub-style slugs for every heading in a file.

    Repeated headings get GitHub's `-1`, `-2`, … dedup suffixes. The counter
    is seeded with the generated slugs too: `Hello / Hello 1 / Hello` yields
    `hello`, `hello-1`, and `hello-2` (the second heading's own slug occupies
    `hello-1`, so the third cannot reuse it). A naive base-only counter would
    emit a duplicate `hello-1` and silently accept a broken anchor.
    """
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        body = strip_fenced_blocks(handle.read())
    slugs = set()
    for line in body.splitlines():
        match = HEADING_RE.match(line)
        if not match:
            continue
        base = github_slug(match.group(2))
        slug = base
        suffix = 0
        while slug in slugs:
            suffix += 1
            slug = f"{base}-{suffix}"
        slugs.add(slug)
    return slugs


def _lookup_anchor(anchor, slugs):
    """Resolve an in-link `#fragment` against a file's heading slugs.

    Returns the slug that matched, or None. Browsers percent-decode a URL
    fragment before GitHub's anchor script looks it up, so `#caf%C3%A9` lands
    on the same heading as `#café`. Both the raw and decoded forms are tried,
    and each is compared directly and after slugifying. The slugified form
    keeps the checker lenient about anchors that differ only by case or
    spacing (e.g. `#Hello` resolving to `hello`); it never rejects a link
    GitHub would accept.
    """
    candidates = [anchor]
    decoded = urllib.parse.unquote(anchor)
    if decoded != anchor:
        candidates.append(decoded)
    for candidate in candidates:
        for form in (candidate, github_slug(candidate)):
            if form in slugs:
                return form
    return None


def iter_markdown_files():
    """Enumerate git-tracked Markdown files inside the scan roots.

    Tracking matters for CI parity: untracked work-in-progress files are not
    part of the tree a fresh checkout builds, so they are not checked.
    """
    tracked = subprocess.run(
        ["git", "ls-files", "-z"], cwd=REPO_ROOT, check=True, capture_output=True
    ).stdout.decode("utf-8").split("\0")
    for path in tracked:
        if not path.endswith(".md"):
            continue
        if not any(path == root or path.startswith(root.rstrip("/") + "/") for root in SCAN_ROOTS):
            continue
        if any(part in SKIP_DIRS for part in path.split("/")):
            continue
        yield path


def check_file(path, slugs_cache, failures):
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        body = strip_fenced_blocks(handle.read())
    for match in LINK_RE.finditer(body):
        target = match.group(1)
        if target.startswith(("http://", "https://", "mailto:", "<")):
            continue
        anchor = None
        if "#" in target:
            path_part, anchor = target.split("#", 1)
        else:
            path_part = target
        if anchor is not None and LINE_PERMALINK_RE.match(anchor):
            continue
        if path_part == "":
            # Same-file anchor: verify against this file's headings.
            same_file_slugs = slugs_cache.setdefault(path, heading_slugs(path))
            if anchor is not None and _lookup_anchor(anchor, same_file_slugs) is None:
                print(f"{path}: broken same-file anchor #{anchor}")
                failures.append(path)
            continue
        resolved = os.path.normpath(os.path.join(os.path.dirname(path), path_part))
        if not os.path.exists(resolved):
            print(f"{path}: missing target {target}")
            failures.append(path)
            continue
        if anchor is not None and not os.path.isdir(resolved):
            target_slugs = slugs_cache.setdefault(resolved, heading_slugs(resolved))
            matched = _lookup_anchor(anchor, target_slugs)
            if matched is None:
                print(f"{path}: broken anchor {target} (no heading slugifies to {github_slug(anchor)})")
                failures.append(path)


def main():
    failures = []
    slugs_cache = {}
    for path in iter_markdown_files():
        check_file(path, slugs_cache, failures)
    if failures:
        print(f"\n{len(failures)} broken link(s) found")
        return 1
    print("all doc links resolve")
    return 0


if __name__ == "__main__":
    sys.exit(main())
