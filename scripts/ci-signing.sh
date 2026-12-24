#!/usr/bin/env bash
# Sets up Apple code signing & notarization on a GitHub Actions runner from environment secrets.
# Gracefully skips (and sets BLOODCAST_SIGNED=0) when secrets are absent unless
# BLOODCAST_REQUIRE_SIGNING=1 is set.
#
#   DEVELOPER_ID_P12           base64-encoded Developer ID Application .p12 certificate
#   DEVELOPER_ID_P12_PASSWORD  password for the .p12
#   NOTARY_KEY                 App Store Connect API key (.p8 contents)
set -euo pipefail
trap 'echo "error: ${BASH_SOURCE[0]##*/} line $LINENO: \"$BASH_COMMAND\" exited $?" >&2' ERR

if [[ -z "${DEVELOPER_ID_P12:-}" || -z "${DEVELOPER_ID_P12_PASSWORD:-}" ]]; then
  if [[ "${BLOODCAST_REQUIRE_SIGNING:-0}" == "1" ]]; then
    echo "error: DEVELOPER_ID_P12 and DEVELOPER_ID_P12_PASSWORD secrets are required" >&2
    exit 1
  fi
  echo "warning: DEVELOPER_ID_P12 secret not configured; building ad-hoc signed release" >&2
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "BLOODCAST_SIGNED=0" >> "$GITHUB_ENV"
  fi
  exit 0
fi

keychain="${RUNNER_TEMP:-/tmp}/bloodcast-signing.keychain-db"
password="$(uuidgen)"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
printf '%s' "$DEVELOPER_ID_P12" | base64 --decode > "${RUNNER_TEMP:-/tmp}/developer-id.p12"
security import "${RUNNER_TEMP:-/tmp}/developer-id.p12" -k "$keychain" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
rm -f "${RUNNER_TEMP:-/tmp}/developer-id.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
# shellcheck disable=SC2046
security list-keychains -d user -s "$keychain" $(security list-keychains -d user | tr -d '"')

if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "BLOODCAST_SIGNED=1" >> "$GITHUB_ENV"
fi

if [[ -n "${NOTARY_KEY:-}" ]]; then
  if [[ "$NOTARY_KEY" == *"-----BEGIN"* ]]; then
    printf '%s\n' "$NOTARY_KEY" > "${RUNNER_TEMP:-/tmp}/notary.p8"
  else
    printf '%s' "$NOTARY_KEY" | base64 --decode > "${RUNNER_TEMP:-/tmp}/notary.p8"
  fi
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "NOTARY_KEY_PATH=${RUNNER_TEMP:-/tmp}/notary.p8" >> "$GITHUB_ENV"
  fi
fi
