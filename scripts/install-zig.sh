#!/usr/bin/env bash
# Install the pinned Zig toolchain and append its bin dir to $GITHUB_PATH.
#
# Single source of truth for the Zig version and per-platform download hashes:
# both .github/workflows/ci.yml and release.yml call this script, so a toolchain
# bump is one edit and the two workflows can never drift to different Zig
# versions (#661). Set ZIG_INSTALL_DIR to pin the cache/install root.
# Usage: scripts/install-zig.sh <linux-x86_64|windows-x86_64|macos-aarch64>
set -euo pipefail

ZIG_VERSION="0.16.0"

platform="${1:?usage: install-zig.sh <linux-x86_64|windows-x86_64|macos-aarch64>}"
case "$platform" in
  linux-x86_64)
    url="https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz"
    sha="70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00"
    ext=".tar.xz"
    dir="zig-x86_64-linux-${ZIG_VERSION}" ;;
  windows-x86_64)
    url="https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-windows-${ZIG_VERSION}.zip"
    sha="68659eb5f1e4eb1437a722f1dd889c5a322c9954607f5edcf337bc3684a75a7e"
    ext=".zip"
    dir="zig-x86_64-windows-${ZIG_VERSION}" ;;
  macos-aarch64)
    url="https://ziglang.org/download/${ZIG_VERSION}/zig-aarch64-macos-${ZIG_VERSION}.tar.xz"
    sha="b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489"
    ext=".tar.xz"
    dir="zig-aarch64-macos-${ZIG_VERSION}" ;;
  *)
    echo "unknown platform: $platform" >&2
    exit 2 ;;
esac

if [ -n "${ZIG_INSTALL_DIR:-}" ]; then
  install_root="$ZIG_INSTALL_DIR"
elif [ "$platform" = "windows-x86_64" ] && [ -n "${USERPROFILE:-}" ]; then
  # Match actions/cache (~ -> os.homedir() -> USERPROFILE) when ZIG_INSTALL_DIR is unset on Windows.
  install_root="$USERPROFILE/.cache/zig-toolchain"
else
  install_root="$HOME/.cache/zig-toolchain"
fi
if command -v cygpath >/dev/null 2>&1; then
  install_root="$(cygpath -u "$install_root")"
fi
mkdir -p "$install_root"
# Canonicalize to an absolute path without trailing slashes so $GITHUB_PATH
# remains valid even if a later workflow step changes directories.
install_root="$(cd "$install_root" && pwd)"
zig_dir="${install_root%/}/$dir"

if [ ! -x "$zig_dir/zig" ] && [ ! -x "$zig_dir/zig.exe" ]; then
  archive="$install_root/zig${ext}"
  curl -fsSL "$url" -o "$archive"
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s  %s\n' "$sha" "$archive" | sha256sum -c -
  else
    printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c -
  fi

  if [ "$ext" = ".zip" ]; then
    7z x -y -o"$install_root" "$archive" >/dev/null
  else
    tar -xJf "$archive" -C "$install_root"
  fi
  rm -f "$archive"
fi

# The archive layout differs per platform (e.g. zig-x86_64-linux-0.16.0), so
# fail loudly instead of appending a nonexistent directory to $GITHUB_PATH.
if [ ! -x "$zig_dir/zig" ] && [ ! -x "$zig_dir/zig.exe" ]; then
  echo "install-zig: extracted toolchain not found at $zig_dir" >&2
  exit 1
fi
# Git Bash on Windows reports MSYS paths (/c/...); convert to a Windows path
# (C:\...) so the PATH entry is usable by the runner.
if command -v cygpath >/dev/null 2>&1; then
  zig_dir="$(cygpath -w "$zig_dir")"
fi
printf '%s\n' "$zig_dir" >> "${GITHUB_PATH:?GITHUB_PATH must be set}"
