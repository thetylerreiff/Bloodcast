#!/usr/bin/env bash
# Wraps Bloodcast.app in a Retina ULFO disk image with an Applications drag-install link.
# Signs the DMG when BLOODCAST_SIGN_IDENTITY is set; release.sh notarizes and staples it.
#
#   scripts/dmg.sh build/release/Bloodcast.app build/release/Bloodcast.dmg
set -euo pipefail
trap 'echo "error: ${BASH_SOURCE[0]##*/} line $LINENO: \"$BASH_COMMAND\" exited $?" >&2' ERR

cd "$(dirname "$0")/.."
app="$1"
out="$2"
dmgbuild_ver="1.6.7"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Combine @1x and @2x backgrounds into a single multi-representation TIFF for Retina Finder.
tiffutil -cathidpicheck assets/dmg/background.png assets/dmg/background@2x.png \
  -out "$work/background.tiff" 2>/dev/null

rm -f "$out"
mkdir -p "$(dirname "$out")"

use_dmgbuild=0
if command -v uvx >/dev/null 2>&1; then
  dmgbuild=(uvx --quiet --from "dmgbuild==$dmgbuild_ver" dmgbuild)
  use_dmgbuild=1
elif command -v python3 >/dev/null 2>&1; then
  venv=".cache/dmgbuild-$dmgbuild_ver"
  if [[ ! -x "$venv/bin/dmgbuild" ]]; then
    if python3 -m venv "$venv" && "$venv/bin/pip" install --quiet "dmgbuild==$dmgbuild_ver"; then
      use_dmgbuild=1
    fi
  else
    use_dmgbuild=1
  fi
  dmgbuild=("$venv/bin/dmgbuild")
fi

if [[ "$use_dmgbuild" == "1" ]]; then
  "${dmgbuild[@]}" -s scripts/dmg-settings.py \
    -D app="$app" \
    -D background="$work/background.tiff" \
    -D icon="$app/Contents/Resources/AppIcon.icns" \
    Bloodcast "$out"
else
  echo "warning: dmgbuild unavailable; falling back to hdiutil" >&2
  stage="$work/stage"
  mkdir -p "$stage"
  ditto "$app" "$stage/Bloodcast.app"
  ln -s /Applications "$stage/Applications"
  hdiutil create -volname "Bloodcast" -srcfolder "$stage" -ov -format ULFO "$out" >/dev/null
fi

# Finder metadata added during packaging can invalidate a signed source app.
# Check the copy users will install before signing or submitting the image.
(
  volume="$work/verify"
  mkdir "$volume"
  hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$volume" "$out" >/dev/null
  trap 'hdiutil detach "$volume" >/dev/null' EXIT
  codesign --verify --strict --deep "$volume/Bloodcast.app"
  [[ "$(readlink "$volume/Applications")" == /Applications ]]
)

if [[ -n "${BLOODCAST_SIGN_IDENTITY:-}" && "${BLOODCAST_SIGN_IDENTITY}" != "-" ]]; then
  codesign --force --sign "$BLOODCAST_SIGN_IDENTITY" --timestamp "$out"
fi
echo "$out"
