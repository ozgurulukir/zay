# Releasing Zay

Zay ships as a single Zig binary. Cutting a release is a one-command operation:
tag the commit and push the tag - GitHub Actions does the rest.

## Versioning

The version is the **git tag** (the single source of truth). It is embedded into
the binary at build time and surfaced by `zay --version` and the settings
panel's About tab.

- **Release builds** (`.github/workflows/release.yml`) pass `-Dversion=<tag>`
  explicitly, so the binary reports exactly the tag.
- **Local builds** fall back to `git describe --tags --always --dirty`
  (e.g. `v0.3.0-5-g338b78c-dirty`), or `dev` when git is unavailable or
  the directory is not a repo.

`zay --version` prints `zay <version>` and exits.

## Cutting a release

1. Make sure `main` is green - the `ci` workflow (`.github/workflows/ci.yml`)
   runs `zig build test`, `zig build test-plugin`, `zig fmt --check`, and the
   docs checks on every push and pull request, so a green `main` badge is the
   same gate as the manual procedure below.
2. Update `CHANGELOG.md` and bump `build.zig.zon`'s `.version` **in the same
   commit**. The changelog entry rides the bump commit so every tag carries
   its own `## [X.Y.Z] - YYYY-MM-DD` section: add the section under
   `[Unreleased]`, move the `[Unreleased]` compare link to the new version,
   and add the release link ref at the bottom of the file. The release
   workflow's `version-check` job fails fast when the tag (minus its leading
   `v`) and `.version` disagree, or when the tagged tree's `CHANGELOG.md` has
   no section for the release version, so neither can drift from the release.
   A pre-release tag with a suffix such as `vX.Y.Z-beta.1` needs the matching
   suffix in `.version` and its own changelog heading. (0.11.6 shipped the
   entry on main only, after the tag was published - this convention is what
   prevents a repeat.) Changelog entries are plain text: control characters
   other than newline and tab are rejected by the `ci` workflow's docs job  - 
   raw control bytes once corrupted four words in the `0.11.10` entry and the
   damage is invisible in terminals and most viewers.
3. Tag the commit you want to ship and push that tag. Remove the leading `v`
   from the tag when setting `.version`:

   ```bash
   RELEASE_TAG="v<version>" # Replace <version> with the release version first.
   git tag "$RELEASE_TAG"
   git push origin "$RELEASE_TAG"
   ```

4. The `release` workflow builds `ReleaseFast` binaries for **Linux**,
   **Windows**, and **macOS** on native runners - the Linux and Windows entries
   are cross-targeted to `x86_64-linux-musl` and `x86_64-windows`, while macOS
   builds for its own host triple. Each build embeds the tag as the version,
   computes SHA-256 checksums, and creates a GitHub Release with all three
   binaries, the `api.json` offline registry seed, and their `.sha256` files
   attached.

### Pre-releases

A tag containing `-` is treated as a pre-release and the resulting GitHub
Release is marked **pre-release**. For example, use the `vX.Y.Z-beta.1` shape
with the intended version in place of `X.Y.Z`:

```bash
RELEASE_TAG="v<version>-beta.1" # Replace <version> before running these commands.
git tag "$RELEASE_TAG"
git push origin "$RELEASE_TAG"
```

## What the workflow produces

- `zay-linux-x86_64` + `zay-linux-x86_64.sha256`
- `zay-linux-x86_64.debug` + `zay-linux-x86_64.debug.sha256` (Linux debug sidecar  - 
  the workflow splits ~24 MB of DWARF out of the stripped ELF via `objcopy`, with a
  `.gnu_debuglink` CRC pointing at the sidecar so crash traces stay symbolizable)
- `zay-windows-x86_64.exe` + `zay-windows-x86_64.exe.sha256` (PE ships debug info in a
  sidecar natively)
- `zay-macos-aarch64` + `zay-macos-aarch64.sha256` (Apple Silicon; built on `macos-latest`)
- `api.json` + `api.json.sha256` (offline registry seed - the vendored
  models.dev snapshot `vendor/models.dev/api.json`, staged from the Linux
  build's `dist/share/zay/api.json` and published once per release; the
  installers place it at the runtime's lookup path, see below)

Verify a downloaded asset with:

```bash
sha256sum -c zay-linux-x86_64.sha256
./zay-linux-x86_64 --version   # prints the tag
```

Every `.sha256` file records the **bare basename** of its asset, so
`sha256sum -c` works on a plain download directory with no path fixups. The
workflow writes all of them from a single step, from inside `dist/`, because
`sha256sum` records the path it was handed - running it on `dist/<asset>` from
the repo root would bake that build-machine path into the file and make
verification fail on a good download. (Releases up to and including v0.11.3
shipped `zay-linux-x86_64.debug.sha256` with a stale `dist/` prefix; strip it,
or verify with `sed 's|dist/||' zay-linux-x86_64.debug.sha256 | sha256sum -c -`.)

## One-Line installers

Users can install the latest release directly via the root installer scripts:

- **Linux / macOS:** `curl -fsSL https://raw.githubusercontent.com/ozgurulukir/zay/main/install.sh | bash`
- **Windows (PowerShell):** `irm https://raw.githubusercontent.com/ozgurulukir/zay/main/install.ps1 | iex`

The scripts automatically download the platform binary, verify the SHA256 checksum, place it in the user's PATH, and make it executable. Both `install.sh` and `install.ps1` are **fail-closed on verification failure**: they abort on a checksum mismatch, an empty or unparseable checksum file, or an unavailable checksum sidecar (and `install.sh` also aborts when no `sha256sum`/`shasum` tool exists). `ZAY_SKIP_CHECKSUM=1` (`$env:ZAY_SKIP_CHECKSUM = "1"` in PowerShell) is the explicit opt-out only when verification cannot be performed (missing sidecar or checksum tool) - it never bypasses a failed checksum verification. They also fetch `api.json` into the runtime's seed location - `<install-root>/share/zay/api.json`, the parent of the binary directory (e.g. `~/.local/share/zay/api.json` on Linux, `%LOCALAPPDATA%\Programs\share\zay\api.json` on Windows) - so offline first runs can still resolve models. That fetch is best-effort: a failure warns and continues, and an unverified seed is never installed.

## Notes

- Both `ci.yml` and `release.yml` download Zig 0.16.0 directly from
  `ziglang.org/download/0.16.0/` (verifying the official archive's SHA-256 digest
  before extraction; the `mlugg/setup-zig` action 404s on 0.16.0)
  and build with `shell: bash` + a `VERSION` env var (PowerShell mangles dotted
  versions).
- `release.yml` scopes workflow permissions to `contents: read` by default and
  grants `contents: write` only on the `release` job.
- Before building, the workflow fetches the pinned libvaxis revision, which
  already contains the upstream fixes previously carried as local patches.
- Release notes are auto-generated from merged PRs
  (`generate_release_notes: true`).

## Portability checks before tagging

- **Release CI builds macOS and Windows - verify portability before tagging.** `release.yml` publishes on any `v*` tag push, so a POSIX-portability slip breaks the release after the fact (2026-09-12: `std.posix.kill(pid, 0)` in `src/os.zig` - a `comptime_int` does not coerce to libc's translated `SIG` enum on macOS; invisible in native builds because the non-Linux arm is never analyzed on Linux). Before tagging changes to OS-layer code (`src/os.zig` etc.), force cross-target semantic analysis: `zig test -target aarch64-macos -lc --test-no-exec src/<file>.zig` and `zig test -target x86_64-windows --test-no-exec src/<file>.zig` (plain `zig build-obj` is NOT enough - lazy analysis skips everything). `zig build -Dtarget=x86_64-windows -Doptimize=ReleaseFast` full-graph cross-compiles locally, but macOS cannot link locally (no SDK frameworks) - only analysis checks are possible there. If a release run fails before publishing, re-point the tag (`git push origin :refs/tags/vX.Y.Z`, delete local, re-tag at the fix, push) rather than re-running the workflow. See [Cutting a release](#cutting-a-release) for the tagging process.
