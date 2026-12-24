<div align="center">

<img src="assets/icon.png" alt="Bloodcast icon" width="96" height="96">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/wordmark-light.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/wordmark-dark.svg">
  <img src="assets/wordmark-dark.svg" alt="Bloodcast" height="48">
</picture>

**A stupidly fast Raycast rewrite for macOS, built in [Blood](https://github.com/anomalyco/blood).**

Native Metal GPU palette. 2.9 MB binary. No Electron. No account. No subscription.

[Download](#download) · [Nightly](https://github.com/thetylerreiff/Bloodcast/releases/tag/nightly) · [Benchmarks](#benchmarks) · [Features](#features) · [Shortcuts](#shortcuts) · [Build](#build-and-run) · [Releases](#releases)

</div>

---

Bloodcast is a native, local-first Raycast alternative for Apple Silicon Macs written from scratch in Blood. Press <kbd>⌥ Space</kbd> from anywhere and a frosted obsidian panel drops over the display your pointer is on—apps with real macOS icons, inline math and unit conversions, clipboard history, snippets, quicklinks, window tiling, file search, notes, and local or cloud AI in one native binary.

> [!NOTE]
> Built with **Blood `0.0.19`** (`pkg/ui` Metal renderer + typed effect system). macOS 15 Sequoia or later on Apple Silicon.

## Download

- **Stable:** [`Bloodcast.dmg`](https://github.com/thetylerreiff/Bloodcast/releases/latest/download/Bloodcast.dmg) · [All releases](https://github.com/thetylerreiff/Bloodcast/releases/latest)
- **Nightly:** [`Bloodcast-Nightly.dmg`](https://github.com/thetylerreiff/Bloodcast/releases/download/nightly/Bloodcast-Nightly.dmg) (built automatically from `main` every night it changes)

Open the disk image, drag **Bloodcast** into **Applications**, and press <kbd>⌥ Space</kbd>. No Dock icon—it stays out of your way until summoned and auto-hides the moment you launch an app or click away.

## Benchmarks

Measured on **Apple M4 Max** (48 GB RAM, macOS 27.3) comparing **Bloodcast `0.1.0`** (`build/release/Bloodcast.app`) against **Raycast `2.18.1.0`** (`/Applications/Raycast.app`). Run [`scripts/bench.sh`](scripts/bench.sh) to reproduce on your own Mac.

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

- **Instant launcher with real macOS icons.** Fuzzy-matches installed `.app` bundles (including Cryptexes Safari and Utilities), System Settings panes, Apple Shortcuts, favorites (`⌘1–9`), custom search aliases, and learned usage frequency persisted across sessions.
- **Inline calculator & color cards.** Type `20% of 150`, `255 to hex`, `100 km in mi`, `sqrt(144) + pi`, `#60A5FA`, or `rgb(220, 31, 58)` straight into search. Press <kbd>Return</kbd> to copy and log to Calculator History.
- **Clipboard history with auto-paste.** Background pasteboard watcher classifies text, links, code, and color swatches, supports pinning and filtering, and pastes directly into your active app with `Cmd+V`.
- **Snippets with live tokens.** Expand reusable templates containing `{date}`, `{time}`, `{uuid}`, `{clipboard}`, `{clipboard:1}`, `{cursor}`, and `{argument:name}` with live preview and one-step auto-paste.
- **Quicklinks & fast file search.** Parameterized `{query}` URLs, `~/` paths, `smb://` shares, and app deeplinks alongside a 64-bit ASCII bitmask file index (`Desktop`, `Documents`, `Downloads`) with category filters and background reindexing.
- **39 window commands, Layouts & Rooms.** Rectangle-style halves, quarters, thirds, sizing, nudging, multi-app **Window Layouts**, and focus **Workspace Rooms**, plus an open-window switcher and frontmost-app menu bar search.
- **32 macOS System Actions.** Lock, Sleep, Restart, Empty Trash, Volume 5% stepping, Dark/Light toggle, Stage Manager, Hidden Files, Eject Disks, and App Uninstaller (`~/Library/*` scan to Trash) with confirmation dialogs for destructive actions.
- **Emoji & Symbols, Dictionary, Calendar, Notes, Custom Commands & AI.** Categorized emoji picker with skin tones, native Apple Dictionary definitions, upcoming Calendar events with one-click meeting join, floating Markdown Notes window, `/bin/zsh` custom commands, and Quick AI / multi-turn AI Chat (Ollama, OpenAI, Anthropic, OpenRouter, or custom endpoint).
- **Plain JSON files & portable backups.** Everything lives in `~/.config/bloodcast/*.json` with one-click Backup export/import (API keys are never written to backups).

## Shortcuts

| Shortcut | Action |
| --- | --- |
| <kbd>⌥ Space</kbd> | Summon or hide Bloodcast (customizable in Settings → General) |
| <kbd>↑</kbd> / <kbd>↓</kbd> | Move selection (viewport auto-scrolls smoothly) |
| <kbd>Return</kbd> | Launch app, open file, run command, or copy & paste |
| <kbd>Tab</kbd> | Ring: Launcher → Quick AI (submits query) → Clipboard → Launcher |
| <kbd>⌘ K</kbd> | Open searchable contextual Actions menu |
| <kbd>⌘ 1</kbd>–<kbd>⌘ 9</kbd> | Launch pinned Favorites slot immediately |
| <kbd>⌘ ,</kbd> | Open Bloodcast Settings |
| <kbd>Esc</kbd> | Clear / step back in sub-screens, or close immediately from Launcher |

## Built in Blood

Blood's typed effect system (`needs { ... }`) enforces a hard boundary between pure logic and OS side effects at compile time. Every store and file crawler is verified deterministically against `std.sys.MemFs` with zero mocks, and every screen is tested against a real headless Metal runner.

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

blood pkg fetch
blood check && blood lint && blood test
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
| Accessibility | Auto-paste (`Cmd+V`), Window Management tiling, Window Switcher & Menu Bar Search |
| Automation (System Events / Finder / Calendar) | System Actions, Move to Trash & My Schedule |
| Calendars | Upcoming events & video meeting links in My Schedule |

## Releases

GitHub Actions ships both channels on Apple Silicon (`macos-26`):

- **CI** ([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) — runs `blood check`, `blood lint`, `blood test`, and uploads an ad-hoc `Bloodcast.dmg` artifact on every PR and push to `main`.
- **Stable** ([`.github/workflows/release.yml`](.github/workflows/release.yml)) — push a tag matching `pkg/core/src/lib.blood` (`git tag v0.1.0 && git push origin v0.1.0`) or trigger manually. Runs the full test gate, signs & notarizes `Bloodcast.app` and `Bloodcast.dmg`, attaches `SHA256SUMS.txt` and build provenance attestations, and publishes the GitHub release.
- **Nightly** ([`.github/workflows/nightly.yml`](.github/workflows/nightly.yml)) — runs daily at `08:00 UTC` whenever `main` has new commits (or manually via `workflow_dispatch`), replacing the rolling [`nightly` prerelease](https://github.com/thetylerreiff/Bloodcast/releases/tag/nightly) with `Bloodcast-Nightly.dmg`, versioned `Bloodcast-<ver>.<run>.zip`, and `SHA256SUMS.txt`.

Signing & notarization read these secrets from the `stable` and `nightly` GitHub Environments (falling back cleanly to ad-hoc signing if unset):

| Secret | Purpose |
| --- | --- |
| `DEVELOPER_ID_P12` | Base64-encoded Developer ID Application `.p12` certificate |
| `DEVELOPER_ID_P12_PASSWORD` | Password for the `.p12` |
| `NOTARY_KEY`, `NOTARY_KEY_ID`, `NOTARY_ISSUER` | App Store Connect API key (`.p8` contents, key ID, issuer ID) |

## Coding agents

The official Blood skill (`v0.0.19`) is vendored at [`.agents/skills/blood/SKILL.md`](.agents/skills/blood/SKILL.md) (symlinked at `.claude/skills/blood` and `skills/blood`) alongside [`AGENTS.md`](AGENTS.md).

## Credits

Built as a native Blood rewrite of the Raycast launcher workflow; initial feature architecture drew early inspiration from [tinycast](https://github.com/abue-ammar/tinycast).
