#!/usr/bin/env bash
# Build and exercise the macOS bridge without opening the launcher.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# Select the SDK belonging to the active Xcode toolchain. A separate CLT
# installation may have newer .tbd formats than this linker understands.
compile_test() {
  xcrun --sdk macosx clang -std=c23 -fobjc-arc -Wall -Werror "$@"
}
compile_test app/native/tests/host_tests.m \
  -framework AppKit -framework ApplicationServices -framework Carbon -framework CoreFoundation \
  -framework CoreGraphics -framework Foundation -framework Security -framework ServiceManagement \
  -o "$work/host-tests"
"$work/host-tests"

# A background-only AppKit process can exercise the real NSMenu dispatch path
# without activating or adding a Dock item. No event is posted to the system.
plutil -create xml1 "$work/menu.plist"
plutil -insert CFBundleIdentifier -string local.bloodcast.menu-test "$work/menu.plist"
plutil -insert LSBackgroundOnly -bool YES "$work/menu.plist"
compile_test app/native/tests/menu_tests.m \
  -Wl,-sectcreate,__TEXT,__info_plist,"$work/menu.plist" \
  -framework AppKit -framework ApplicationServices -framework Carbon -framework CoreFoundation \
  -framework CoreGraphics -framework Foundation -framework Security -framework ServiceManagement \
  -o "$work/menu-tests"
HOME="$work" "$work/menu-tests"

compile_test -Wextra app/native/tests/apps_tests.m \
  -framework Foundation -framework CoreServices -o "$work/apps-tests"
TMPDIR="$work" "$work/apps-tests"

compile_test -Wextra app/native/tests/editor_tests.m \
  -framework AppKit -framework QuartzCore -o "$work/editor-tests"
"$work/editor-tests"

compile_test -Wextra app/native/tests/jobs_tests.m \
  -framework Foundation -framework EventKit -framework CoreServices -o "$work/jobs-tests"
(cd "$work" && env -i HOME="$work" ZDOTDIR="$work" TMPDIR="$work" PATH=/bin:/usr/bin:/sbin:/usr/sbin "$work/jobs-tests")

compile_test -Wextra app/native/tests/access_tests.m \
  -framework AppKit -framework ApplicationServices -o "$work/access-tests"
"$work/access-tests"

compile_test -Wextra app/native/tests/hyper_tests.m \
  -framework Foundation -framework ApplicationServices -framework CoreGraphics -framework CoreFoundation \
  -framework IOKit -o "$work/hyper-tests"
"$work/hyper-tests"

compile_test -Wextra app/native/tests/windows_tests.m \
  -framework AppKit -framework ApplicationServices -o "$work/windows-tests"
"$work/windows-tests"

compile_test -Wextra app/native/tests/preview_tests.m \
  -framework AppKit -framework Quartz -o "$work/preview-tests"
"$work/preview-tests"
