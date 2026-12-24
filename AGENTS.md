# AGENTS.md — Bloodcast

Bloodcast is a native macOS Raycast alternative built in [Blood](https://github.com/anomalyco/blood).

## Blood Skill

Read [`.agents/skills/blood/SKILL.md`](.agents/skills/blood/SKILL.md) before writing or editing `.blood` files, `package.blood`, or `workspace.blood`. References and examples live under `.agents/skills/blood/references/` and `.agents/skills/blood/examples/`.

## Architecture Rules

1. **Keep models pure.** Pure packages (`pkg/processio`, `pkg/calc`) and model modules in `pkg/core` must not take OS `needs { ... }` effects so every decision layer runs deterministically in unit and property tests.
2. **Inject effects with `needs` / `provide`.** Filesystem persistence, crawling, and process launching declare `needs { std.sys.Fs }` (or `std.sys.Process`) and are tested against `provide { std.sys.MemFs }`.
3. **Zero hidden clones on hot paths.** Prefer `get_view`, `view str`, `Bytes`, and `move` over `.clone()`.
4. **Inner loop & finish gate.**
   - Iterate with `blood test` (or `blood test -k <filter>`).
   - Before finishing, always run `blood check && blood lint app/src pkg/calc/src pkg/fileindex/src pkg/processio/src pkg/core/src && blood test`, and `blood build app.main` when `app/` changed.
