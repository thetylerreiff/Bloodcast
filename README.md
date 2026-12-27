<div align="center">

<img src="assets/icon.png" alt="Bloodcast icon" width="96" height="96">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/wordmark-light.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/wordmark-dark.svg">
  <img src="assets/wordmark-dark.svg" alt="Bloodcast" height="48">
</picture>

**A stupidly fast Raycast rewrite for macOS, built in [Blood](https://github.com/anomalyco/blood).**

A native Metal launcher. No account or subscription required.

[Download](#download) · [Nightly](https://github.com/thetylerreiff/Bloodcast/releases/tag/nightly) · [Benchmarks](#benchmarks) · [Features](#features) · [Shortcuts](#shortcuts) · [Build](#build-and-run) · [Releases](#releases)

</div>

---

Press <kbd>⌥ Space</kbd> to open Bloodcast on the display under your pointer. Start typing to launch apps, find files, run commands, or calculate an answer. Use <kbd>⌘ K</kbd> to see what you can do with the current result. The launcher, Notes, Chat, and Settings share light, dark, and system appearances.

> [!NOTE]
> Built with **Blood `0.0.19`** (`pkg/ui` Metal renderer + typed effect system). macOS 15 Sequoia or later on Apple Silicon.

## Download

- **Stable:** [`Bloodcast.dmg`](https://github.com/thetylerreiff/Bloodcast/releases/latest/download/Bloodcast.dmg) · [All releases](https://github.com/thetylerreiff/Bloodcast/releases/latest)
- **Nightly:** [`Bloodcast-Nightly.dmg`](https://github.com/thetylerreiff/Bloodcast/releases/download/nightly/Bloodcast-Nightly.dmg) (built automatically from `main` every night it changes)

Open the disk image, drag **Bloodcast** into **Applications**, and launch it once. Press <kbd>⌥ Space</kbd> to bring it back. If the shortcut is unavailable, open Bloodcast again from Applications or Spotlight.

Both icons are **off by default**. In **Settings → General** (<kbd>⌘ ,</kbd>), turn on **Show Dock icon** and **Show menu bar icon** independently. The changes apply immediately. Closing a window leaves the launcher running. Choose **Quit Bloodcast** or press <kbd>⌘ Q</kbd> while Bloodcast has focus to quit the app.

## Benchmarks

These historical measurements are from the 0.1.0 release. They were taken on **Apple M4 Max** (48 GB RAM, macOS 27.3) comparing **Bloodcast `0.1.0`** (`build/release/Bloodcast.app`) against **Raycast `2.18.1.0`** (`/Applications/Raycast.app`). Run [`scripts/bench.sh`](scripts/bench.sh) to reproduce on your own Mac.

### App Footprint & Runtime (Bloodcast vs Raycast)

| Metric | Bloodcast `0.1.0` | Raycast `2.18.1.0` | Delta |
| --- | ---: | ---: | ---: |
| **App bundle on disk** | **3.53 MB** | 281.84 MB | **80× smaller** |
| **Main executable** | **2.99 MB** | 17.57 MB | **5.9× smaller** |
| **Files inside `.app`** | **4** | 1,346 | **336× fewer** |
| **Linked dynamic libraries** | **15** | 95 | **6.3× fewer** |
| **Embedded frameworks** | **0** | 3 | — |
| **Cold launch to first window** *(median of 5)* | **333 ms** *(best 299 ms)* | 841 ms *(best 819 ms)* | **2.5× faster** |
| **Processes spawned** | **1** | 3 | **3× fewer** |
| **Threads** *(settled idle)* | **7** | 49 | **7.0× fewer** |
| **Resident memory (RSS)** *(settled idle)* | **99.2 MB** | 173.4 MB | **43% lower** |
| **CPU heap (`Malloc` dirty)** | **17.3 MB** | — | — |
| **Idle CPU** *(5s settled window)* | **0.99%** | 1.34% | **1.4× lower** |
| **macOS `footprint`** *(incl. Metal GPU textures)* | 287.0 MB* | **45.6 MB** | — |

*\*Transparency note: Bloodcast's own CPU heap (`Malloc`) is only **17.3 MB** (~55 MB total CPU-mapped dirty memory). The remaining ~231 MB of `footprint` is `Owned physical footprint (unmapped) (graphics)` allocated by Blood `0.0.19`'s `pkg/ui` Metal renderer for GPU glyph/icon atlases and glass surfaces (of which ~104 MB is marked reclaimable by macOS). Raycast uses system-shared AppKit/dyld pages that appear in RSS (173 MB) rather than private `footprint`.*

### Core Engine Microbenchmarks (`blood bench`, `-O3`)

| Benchmark | Median | p95 | Peak RSS |
| --- | ---: | ---: | ---: |
| `calc.bench_eval_mixed_queries` *(4 math / unit / radix queries)* | **0.69 µs** | 0.71 µs | 1.9 MiB |
| `core.bench_fuzzy_match_100` *(5-tier fuzzy match × 100)* | **8.11 µs** | 8.37 µs | 1.9 MiB |
| `core.bench_launcher_rank_200` *(full rank across ~200 entries)* | **71.4 µs** | 72.6 µs | 2.2 MiB |
| `fileindex.bench_search_10k_files` *(bitmask search across 10,000 files)* | **197.6 µs** | 218.3 µs | 3.7 MiB |

Reproduce both suites locally:

```sh
blood bench          # core engine microbenchmarks (-O3)
scripts/bench.sh     # live Bloodcast vs Raycast launch, CPU, RSS & footprint
```

## Features

- **Launcher.** Search apps, System Settings, Shortcuts, files, and commands together. Assign an alias or global shortcut from Actions. Pin favorites and rearrange them from the keyboard.
- **Automatic app discovery.** Installing, renaming, or removing an app updates the open search. Bloodcast watches `/Applications`, `~/Applications`, and system application folders, including one level of subfolders such as Utilities. App discovery works with File Search off. To rescan immediately, use **Settings → Launcher → Refresh**.
- **Calculator and colors.** Try `20% of 150`, `25% off 80`, `255 to hex`, `100 km in mi`, `#60A5FA`, or `rgb(220, 31, 58)`. Press <kbd>Return</kbd> to copy the result.
- **Clipboard and emoji.** Filter or pin entries, set a history limit, and exclude apps in **Settings → Clipboard**. Auto-paste targets the previous app. Without Accessibility permission, the text remains available to paste manually.
- **Snippets and quicklinks.** Use `{date}`, `{time}`, `{uuid}`, `{clipboard}`, `{cursor}`, and `{argument:name}` in templates. Try a quicklink with alias `docs` and URL `https://example.org/search?q={query}`, then type `docs release notes`. Multiple arguments are requested in order. Switching apps while editing keeps the draft in memory.
- **File Search.** Search Desktop, Documents, and Downloads by name, folder, or category. Preview a file with Quick Look, reveal it in Finder, or copy the path.
- **Window management.** Tile, resize, move between displays, and restore windows. Apply saved layouts or rooms, switch windows, and search the active app’s menu items.
- **Native tools.** Search the Dictionary, view upcoming events and meeting links, write multiline notes, run shell commands and Shortcuts, and control macOS. Destructive actions ask for confirmation.
- **AI.** Choose Ollama, OpenAI, Anthropic, OpenRouter, or a custom endpoint in **AI & Providers**. Quick AI and multi-turn Chat send requests to the selected provider. Disabling AI removes those commands.
- **Local storage.** Data lives in `~/.config/bloodcast/`. Backup & Restore exports settings, snippets, quicklinks, notes, custom commands, layouts, rooms, emoji preferences, and calculator history to `backup.json`. Clipboard history, conversations, and Keychain credentials stay out of the backup. Restore saves a recovery copy first.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| <kbd>⌥ Space</kbd> | Show, refocus, or hide the launcher. Change this in Settings → General. |
| <kbd>↑</kbd> / <kbd>↓</kbd> or <kbd>⌃ P</kbd> / <kbd>⌃ N</kbd> | Move through results |
| <kbd>⌥ ↑</kbd> / <kbd>⌥ ↓</kbd> or <kbd>⌘ ↑</kbd> / <kbd>⌘ ↓</kbd> | Move by page or section |
| <kbd>Return</kbd> | Run the selected action. In collapsed compact mode, show results first. |
| <kbd>⌘ Return</kbd> | Switch between copy and paste for supported items, or save an editor |
| <kbd>Tab</kbd> | With AI enabled, send the launcher query to Quick AI, then cycle through Clipboard and Launcher. With AI off, search Clipboard directly. |
| <kbd>⌘ K</kbd> | Search actions for the selection, or search Settings in the Settings window |
| <kbd>⌘ F</kbd> | Toggle a launcher favorite, or search Settings, Notes, and Chat in their own windows |
| <kbd>⇧ ⌘ ↑</kbd> / <kbd>⇧ ⌘ ↓</kbd> | Reorder the selected favorite |
| <kbd>⌘ 1</kbd>–<kbd>⌘ 9</kbd> | Launch a favorite by position |
| <kbd>⌘ Y</kbd> / <kbd>⌘ R</kbd> / <kbd>⇧ ⌘ C</kbd> | Preview a file, reveal it in Finder, or copy its path |
| <kbd>⌘ N</kbd> / <kbd>⌘ E</kbd> / <kbd>⌘ S</kbd> | Create, edit, or save where supported |
| <kbd>⌘ .</kbd> | Pin a clip or emoji, or stop a running request |
| <kbd>⌘ ,</kbd> | Open Settings |
| <kbd>Esc</kbd> / <kbd>⌘ Esc</kbd> | Step back or dismiss, or return to root search. Customize Escape in General. |
| <kbd>⌘ W</kbd> / <kbd>⌘ Q</kbd> | Close the current window or quit Bloodcast |

## Built in Blood

Blood's typed effect system separates the models from filesystem, process, and macOS effects. Tests use `std.sys.MemFs` for storage and discovery, headless windows for keyboard and layout checks, and native macOS harnesses for the bridges.

```rust
pub fn save_usage(usage: Map<str, u64>, path: str) needs { std.sys.Fs } fails { std.sys.IoError } {
    ensure_parent_dir(path)?
    let out: Map<str, u64> = Map.new()
    usage.for_each { k, v => out.insert(k.clone(), v) }
    std.sys.write_text(path, std.json.encode(UsageFile { counts: move out }))?
}

test "usage persistence roundtrips cleanly" {
    provide { std.sys.MemFs } {
        let usage: Map<str, u64> = Map.new()
        usage.insert("app:/Applications/Safari.app", 7u64)
        save_usage(usage, "/cfg/usage.json")?
        assert load_usage("/cfg/usage.json").lookup("app:/Applications/Safari.app") == .Some(7u64)
    }
}
```

### Workspace

| Package | Role | Effects |
| --- | --- | --- |
| [`pkg/processio`](pkg/processio/) | 4-byte LE length-prefixed JSON wire framing | Pure (`caps: []`) |
| [`pkg/calc`](pkg/calc/) | Recursive-descent math, percentages, radix & unit conversions | Pure (`caps: []`) |
| [`pkg/fileindex`](pkg/fileindex/) | 64-bit bitmask file search, ignore globs & directory crawler | `std.sys.Fs` |
| [`pkg/core`](pkg/core/) | Fuzzy ranking, catalogs, geometry math & JSON stores | Pure models + `std.sys.Fs` |
| [`app`](app/) | Metal GPU multi-window UI (`ui` / `ui.app`) & macOS bridge | `ui.WindowHost`, `std.sys.Host` |

## Build and run

Requires **macOS 15+** on Apple Silicon, Xcode Command Line Tools, and **Blood `0.0.19`**.

```sh
git clone https://github.com/thetylerreiff/Bloodcast.git
cd Bloodcast
scripts/install-blood.sh            # installs pinned Blood 0.0.19 if missing
export PATH="$HOME/.blood/bin:$PATH"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

blood pkg fetch
blood check
blood lint app/src pkg/calc/src pkg/fileindex/src pkg/processio/src pkg/core/src
blood test
scripts/test-native.sh
mkdir -p build && (cd build && blood build app.main)
scripts/bundle.sh release
open build/release/Bloodcast.app
```

To build the Retina drag-to-Applications disk image:

```sh
scripts/dmg.sh build/release/Bloodcast.app build/release/Bloodcast.dmg
```

`bundle.sh` automatically signs with the first *Developer ID Application* or *Apple Development* certificate in your keychain (override with `BLOODCAST_SIGN_IDENTITY`) so macOS preserves Accessibility & Automation permissions across rebuilds, falling back to ad-hoc signing if none is present. Dev builds (`scripts/bundle.sh dev`) use `co.thetylerreiff.Bloodcast.dev` so permissions never collide with a release install.

### Permissions

| Permission | Needed for |
| --- | --- |
| Accessibility | Auto-paste, Hyper Key, window commands, Window Switcher, Menu Bar Search, and simulated keyboard shortcuts |
| Input Monitoring | Detecting the physical Caps Lock key when selected for Hyper Key |
| Automation | Sending commands to System Events, Finder, Music, or Spotify for the selected system action |
| Calendars | Upcoming events and video meeting links in My Schedule |
| Files and Folders | Reading permitted folders for File Search |

## Releases

GitHub Actions ships both channels on Apple Silicon (`macos-26`):

- **CI** ([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) — runs `blood check`, `blood lint`, `blood test`, and native bridge tests. Uploads an ad-hoc `Bloodcast.dmg` artifact on every PR and push to `main`.
- **Stable** ([`.github/workflows/release.yml`](.github/workflows/release.yml)) — push a tag matching `pkg/core/src/lib.blood` (`git tag v0.1.0 && git push origin v0.1.0`) or trigger manually. Runs the full test gate, signs & notarizes `Bloodcast.app` and `Bloodcast.dmg`, attaches `SHA256SUMS.txt` and build provenance attestations, and publishes the GitHub release.
- **Nightly** ([`.github/workflows/nightly.yml`](.github/workflows/nightly.yml)) — runs daily at `08:00 UTC` whenever `main` has new commits (or manually via `workflow_dispatch`), replacing the rolling [`nightly` prerelease](https://github.com/thetylerreiff/Bloodcast/releases/tag/nightly) with `Bloodcast-Nightly.dmg`, versioned `Bloodcast-<ver>.<run>.zip`, and `SHA256SUMS.txt`.

Signing & notarization read these secrets from the `stable` and `nightly` GitHub Environments (falling back cleanly to ad-hoc signing if unset):

| Secret | Purpose |
| --- | --- |
| `DEVELOPER_ID_P12` | Base64-encoded Developer ID Application `.p12` certificate |
| `DEVELOPER_ID_P12_PASSWORD` | Password for the `.p12` |
| `NOTARY_KEY`, `NOTARY_KEY_ID`, `NOTARY_ISSUER` | App Store Connect API key (`.p8` contents, key ID, issuer ID) |

### Build a nightly on your Mac

Start from a clean checkout with a Developer ID Application identity in Keychain and a saved `notarytool` profile. Set `BLOODCAST_NOTARY_PROFILE` to the profile name you use across your apps. Choose a build number above the current nightly for the same version.

```sh
BLOODCAST_BUILD=5 BLOODCAST_NOTARY_PROFILE=macos-notary \
  BLOODCAST_REQUIRE_SIGNING=1 BLOODCAST_DRY_RUN=1 scripts/release.sh nightly
```

This signs the app and installer, submits both to Apple for notarization, and writes the stapled packages and checksums to `build/release/dist`. The dry run skips GitHub publication. To publish from a pushed commit, authenticate `gh` and omit `BLOODCAST_DRY_RUN=1`. Publication raises the build number automatically if a local or scheduled release already used it.

## Coding agents

The official Blood skill (`v0.0.19`) is vendored at [`.agents/skills/blood/SKILL.md`](.agents/skills/blood/SKILL.md) (symlinked at `.claude/skills/blood` and `skills/blood`) alongside [`AGENTS.md`](AGENTS.md).

## Credits

Built as a native Blood rewrite of the Raycast launcher workflow; initial feature architecture drew early inspiration from [tinycast](https://github.com/abue-ammar/tinycast).
