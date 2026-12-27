#!/usr/bin/env bash
# Builds Bloodcast.app: compiles `app.main`, builds AppIcon.icns from assets/icon.png,
# writes Info.plist (LSUIElement, bloodcast:// URL scheme, usage descriptions), and signs it.
#
#   scripts/bundle.sh [release|dev]
set -euo pipefail
trap 'echo "error: ${BASH_SOURCE[0]##*/} line $LINENO: \"$BASH_COMMAND\" exited $?" >&2' ERR

cd "$(dirname "$0")/.."
profile="${1:-release}"
bin_out="build/bloodcast"
mkdir -p build

# Keep the SDK paired with the active Xcode linker when standalone CLT is newer.
if [[ -z "${SDKROOT:-}" ]]; then
  SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
  export SDKROOT
fi

if [[ "$profile" == "release" ]]; then
  blood build app.main -o "$bin_out"
else
  blood build app.main --dev -o "$bin_out"
fi

# Single source of truth for Bloodcast version: pkg/core/src/lib.blood
version="$(sed -n 's/^[[:space:]]*"\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)"/\1/p' pkg/core/src/lib.blood | head -n1)"
if [[ -z "$version" ]]; then
  echo "error: could not parse version from pkg/core/src/lib.blood" >&2
  exit 1
fi

# Nightlies (BLOODCAST_CHANNEL=nightly, with BLOODCAST_BUILD) sort after the base release
# and before the next patch: 0.1.0 < 0.1.0.42 < 0.1.1.
channel="${BLOODCAST_CHANNEL:-stable}"
bundle_version="$version"
display_version="$version"
if [[ "$channel" == "nightly" ]]; then
  bundle_version="$version.${BLOODCAST_BUILD:?nightly builds need BLOODCAST_BUILD}"
  display_version="$version nightly ${BLOODCAST_BUILD}"
fi

# Dev bundles use a distinct bundle ID so macOS Accessibility / Automation grants never collide.
bundle_id="co.thetylerreiff.Bloodcast"
name="Bloodcast"
if [[ "$profile" != "release" ]]; then
  bundle_id="co.thetylerreiff.Bloodcast.dev"
  name="Bloodcast Dev"
fi

app="build/$profile/Bloodcast.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_out" "$app/Contents/MacOS/Bloodcast"
chmod +x "$app/Contents/MacOS/Bloodcast"

# Cut all standard macOS icon sizes from assets/icon.png using sips + iconutil.
icon_tmp="$(mktemp -d)"
trap 'rm -rf "$icon_tmp"' EXIT
iconset="$icon_tmp/Bloodcast.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" assets/icon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" assets/icon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleDisplayName</key><string>$name</string>
  <key>CFBundleExecutable</key><string>Bloodcast</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>$display_version</string>
  <key>CFBundleVersion</key><string>$bundle_version</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Bloodcast sends commands to System Events, Finder, Music, or Spotify when you run a system action.</string>
  <key>NSCalendarsUsageDescription</key><string>Bloodcast displays upcoming events and video meeting links in My Schedule.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Bloodcast displays upcoming events and video meeting links in My Schedule.</string>
  <key>BloodcastUpdateChannel</key><string>$channel</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>$bundle_id</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>bloodcast</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Sign with Developer ID / Apple Development so macOS keeps Accessibility grants across rebuilds.
identity="${BLOODCAST_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | awk '/"(Developer ID Application|Apple Development):/ { print $2; exit }' || true)}"
if [[ -z "$identity" ]]; then
  echo "warning: no signing identity found; signing ad-hoc (permissions reset on rebuild)" >&2
  identity="-"
fi

sign=(codesign --force --sign "$identity" --options runtime --entitlements scripts/Bloodcast.entitlements)
if [[ "${BLOODCAST_TIMESTAMP:-}" == "1" && "$identity" != "-" ]]; then
  sign+=(--timestamp)
fi
"${sign[@]}" "$app"
echo "$app"
