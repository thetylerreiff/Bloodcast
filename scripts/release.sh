#!/usr/bin/env bash
# Publishes Bloodcast.app on the stable or nightly release channel: builds, optionally signs and
# notarizes Bloodcast.app + Bloodcast.dmg, generates SHA256SUMS.txt, and publishes to GitHub.
#
#   scripts/release.sh          Stable: publishes tagged vX.Y.Z matching pkg/core/src/lib.blood
#                               with Bloodcast.dmg, Bloodcast.zip, and SHA256SUMS.txt.
#   scripts/release.sh nightly  Nightly: publishes rolling `nightly` prerelease with
#                               Bloodcast-Nightly.dmg, Bloodcast-X.Y.Z.<build>.zip, SHA256SUMS.txt.
#
# Local or CI credentials:
#   Signing       Developer ID Application cert in keychain (or BLOODCAST_SIGN_IDENTITY)
#   Notarization  NOTARY_KEY_PATH + NOTARY_KEY_ID + NOTARY_ISSUER, or BLOODCAST_NOTARY_PROFILE
#   GitHub        GH_TOKEN or authenticated `gh`
set -euo pipefail
trap 'echo "error: ${BASH_SOURCE[0]##*/} line $LINENO: \"$BASH_COMMAND\" exited $?" >&2' ERR

cd "$(dirname "$0")/.."
channel="${1:-stable}"
version="$(sed -n 's/^[[:space:]]*"\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)"/\1/p' pkg/core/src/lib.blood | head -n1)"
repo="${GITHUB_REPOSITORY:-thetylerreiff/Bloodcast}"

if [[ -z "$version" ]]; then
  echo "error: could not parse version from pkg/core/src/lib.blood" >&2
  exit 1
fi
if [[ -n "$(git status --porcelain)" ]]; then
  echo "error: commit or stash your changes first" >&2
  exit 1
fi

case "$channel" in
  stable)
    tag="v$version"
    bundle_version="$version"
    if [[ "$(git rev-parse -q --verify "refs/tags/$tag^{commit}" || true)" != "$(git rev-parse HEAD)" ]]; then
      echo "error: HEAD isn't tagged $tag; bump pkg/core/src/lib.blood, then tag and push" >&2
      exit 1
    fi
    ;;
  nightly)
    tag="nightly"
    if [[ ! "${BLOODCAST_BUILD:-}" =~ ^[1-9][0-9]*$ ]]; then
      echo "error: nightly releases need a positive integer in BLOODCAST_BUILD" >&2
      exit 1
    fi
    # Local releases can get ahead of GitHub's run counter. Never reuse their
    # bundle version, even when rebuilding the same commit. Skip this lookup for dry runs.
    if [[ "${BLOODCAST_DRY_RUN:-0}" != "1" ]]; then
      assets="$(gh api --paginate "repos/$repo/releases?per_page=100" \
        --jq '.[] | select(.tag_name == "nightly") | .assets[].name')"
      prefix="Bloodcast-$version."
      while IFS= read -r asset; do
        [[ "$asset" == "$prefix"*.zip ]] || continue
        last="${asset#"$prefix"}"
        last="${last%.zip}"
        if [[ "$last" =~ ^[1-9][0-9]*$ ]] && (( last >= BLOODCAST_BUILD )); then
          BLOODCAST_BUILD=$((last + 1))
        fi
      done <<< "$assets"
    fi
    export BLOODCAST_BUILD
    bundle_version="$version.$BLOODCAST_BUILD"
    ;;
  *)
    echo "usage: scripts/release.sh [stable|nightly]" >&2
    exit 1
    ;;
esac

identity="${BLOODCAST_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | awk '/"Developer ID Application:/ { print $2; exit }' || true)}"

should_notarize=0
notary=()
if [[ -n "$identity" ]]; then
  if [[ -n "${NOTARY_KEY_PATH:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" ]]; then
    notary=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
    should_notarize=1
  elif [[ -n "${BLOODCAST_NOTARY_PROFILE:-}" ]]; then
    notary=(--keychain-profile "$BLOODCAST_NOTARY_PROFILE")
    should_notarize=1
  fi
else
  if [[ "${BLOODCAST_REQUIRE_SIGNING:-0}" == "1" ]]; then
    echo "error: releases require a Developer ID Application certificate" >&2
    exit 1
  fi
  echo "warning: no Developer ID Application certificate found; publishing ad-hoc signed build" >&2
fi

app="$(BLOODCAST_SIGN_IDENTITY="$identity" BLOODCAST_TIMESTAMP="${should_notarize}" \
  BLOODCAST_CHANNEL="$channel" scripts/bundle.sh release | tail -n1)"

out="build/release/dist"
rm -rf "$out"
mkdir -p "$out"

if [[ "$channel" == "nightly" ]]; then
  zip_name="Bloodcast-$bundle_version.zip"
  dmg_name="Bloodcast-Nightly.dmg"
else
  zip_name="Bloodcast.zip"
  dmg_name="Bloodcast.dmg"
fi
zip="$out/$zip_name"
dmg="$out/$dmg_name"

ditto -c -k --keepParent "$app" "$zip"
if [[ "$should_notarize" == "1" ]]; then
  xcrun notarytool submit "$zip" "${notary[@]}" --wait
  xcrun stapler staple "$app"
  rm "$zip"
  ditto -c -k --keepParent "$app" "$zip"
fi

BLOODCAST_SIGN_IDENTITY="$identity" scripts/dmg.sh "$app" "$dmg" >/dev/null
if [[ "$should_notarize" == "1" ]]; then
  xcrun notarytool submit "$dmg" "${notary[@]}" --wait
  xcrun stapler staple "$dmg"
fi

(
  cd "$out"
  shasum -a 256 "$dmg_name" "$zip_name" > SHA256SUMS.txt
)

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "dmg_path=$dmg"
    echo "zip_path=$zip"
    echo "sums_path=$out/SHA256SUMS.txt"
    echo "bundle_version=$bundle_version"
  } >> "$GITHUB_OUTPUT"
fi

if [[ "${BLOODCAST_DRY_RUN:-0}" == "1" ]]; then
  echo "Dry run complete: $dmg $zip $out/SHA256SUMS.txt"
  exit 0
fi

signed_note="Signed with Developer ID and notarized for macOS 15+ (Apple Silicon)."
if [[ "$should_notarize" != "1" ]]; then
  signed_note="Ad-hoc signed build for macOS 15+ (Apple Silicon). If Gatekeeper blocks first launch, run \`xattr -dr com.apple.quarantine /Applications/Bloodcast.app\`."
fi

if [[ "$channel" == "nightly" ]]; then
  sha="$(git rev-parse HEAD)"
  short_sha="$(git rev-parse --short HEAD)"
  git tag -f nightly "$sha"
  git push -q -f origin refs/tags/nightly
  notes="$(cat <<EOF
Built from \`$short_sha\` (\`$sha\`) on $(date -u +%Y-%m-%d).

$signed_note

### Assets
- \`$dmg_name\` — Direct drag-to-Applications installer (stable URL for latest nightly)
- \`$zip_name\` — Versioned app archive (\`$bundle_version\`)
- \`SHA256SUMS.txt\` — SHA-256 verification checksums
EOF
)"
  if gh release view nightly --repo "$repo" >/dev/null 2>&1; then
    gh release edit nightly --repo "$repo" --title "Bloodcast Nightly" --notes "$notes"
  else
    gh release create nightly --repo "$repo" --prerelease --title "Bloodcast Nightly" --notes "$notes"
  fi
  gh release upload nightly "$zip" "$dmg" "$out/SHA256SUMS.txt" --repo "$repo" --clobber
  for old in $(gh release view nightly --repo "$repo" --json assets \
    --jq '.assets[].name | select(startswith("Bloodcast-") and endswith(".zip"))'); do
    [[ "$old" == "$zip_name" ]] || gh release delete-asset nightly "$old" --repo "$repo" --yes
  done
  echo "Released Bloodcast nightly $bundle_version"
  exit 0
fi

if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
  gh release upload "$tag" "$zip" "$dmg" "$out/SHA256SUMS.txt" --repo "$repo" --clobber
else
  gh release create "$tag" "$zip" "$dmg" "$out/SHA256SUMS.txt" \
    --repo "$repo" \
    --title "Bloodcast $version" \
    --generate-notes \
    --verify-tag
fi
echo "Released Bloodcast $version"
