#!/usr/bin/env bash
# Installs a verified Blood toolchain into ~/.blood for CI and fresh machines.
# Respects BLOOD_VERSION (default: 0.0.19) and skips download if that version is already installed.
set -euo pipefail
trap 'echo "error: ${BASH_SOURCE[0]##*/} line $LINENO: \"$BASH_COMMAND\" exited $?" >&2' ERR

version="${BLOOD_VERSION:-0.0.19}"
export PATH="$HOME/.blood/bin:$PATH"
if [[ -n "${GITHUB_PATH:-}" ]]; then
  echo "$HOME/.blood/bin" >> "$GITHUB_PATH"
fi

if command -v blood >/dev/null 2>&1 && blood --version | grep -q "blood $version"; then
  blood --version
  exit 0
fi

platform="$(uname -sm)"
case "$platform" in
  "Darwin arm64") host="macos-arm64" ;;
  "Linux x86_64") host="linux-x86_64" ;;
  "Linux aarch64") host="linux-arm64" ;;
  *) echo "error: unsupported platform for Blood $version: $platform" >&2; exit 1 ;;
esac

archive="blood-$version-$host.tar.gz"
base="https://github.com/anomalyco/blood/releases/download/v$version"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if curl -fsSL "$base/$archive" -o "$tmp/$archive" && curl -fsSL "$base/SHA256SUMS.txt" -o "$tmp/SHA256SUMS.txt"; then
  (
    cd "$tmp"
    grep "  $archive\$" SHA256SUMS.txt > archive.sha256
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum -c archive.sha256
    else
      shasum -a 256 -c archive.sha256
    fi
  )
  mkdir -p "$HOME/.blood/toolchains/v$version" "$HOME/.blood/bin"
  tar -xzf "$tmp/$archive" -C "$HOME/.blood/toolchains/v$version"
  ln -sfn "toolchains/v$version" "$HOME/.blood/default"
  ln -sfn "../default/blood" "$HOME/.blood/bin/blood"
else
  echo "info: falling back to official Blood install.sh" >&2
  curl -fsSL https://raw.githubusercontent.com/anomalyco/blood/HEAD/tools/install/install.sh -o "$tmp/install.sh"
  sh "$tmp/install.sh"
fi

"$HOME/.blood/bin/blood" --version
