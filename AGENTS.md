# Agent Rules

LyricSub: a VLC Lua extension that fetches synced lyrics from LRCLIB and injects them as subtitles. All code is in `lyricsub.lua`; `archive/` is old, gitignored code (reference only, never edit).

Public docs: `README.md`.

## Workflow

- Question/estimate/advice → answer only, no edits. Implement request → do, verify, report.
- Implementation tasks: give a rough time estimate first.
- Read relevant code and follow its conventions; search before adding helpers.
- Debug from evidence (`lyricsub_debug.log` in VLC's config dir, VLC Messages at verbosity 2, repro, read-only checks); fix root causes.
- Costly if guessed wrong → ask one focused question; else state assumptions and proceed.
- Be concise and honest; separate verified from untested; report failures/logs as-is.

## Token Efficiency

- Search first; read only relevant files/sections; don't re-read unchanged ones.
- Filter noisy command output to what matters; keep full errors.
- Edit in place; don't rewrite or echo whole files.
- While iterating, run targeted checks; full checks once at the end.
- Reports: what changed, what was verified, what's open. No recaps.
- Never save tokens by skipping needed context or verification.

## Code

- Simplest solution, minimal diff. No overengineering, speculative abstractions, drive-by refactors, or broad rewrites.
- Reuse first: repo code → VLC Lua API / Lua standard library → own code. No external dependencies: the extension must stay a single drop-in file.
- No comments unless truly needed (non-obvious "why"). No dead/commented-out code.
- Clear names, small single-purpose functions, match file style (4 spaces, `snake_case`).
- New variables and helpers are `local` (define before use); only VLC callbacks need to be global.
- Preserve existing behavior and cache file naming; new behavior is opt-in.
- Validate input at boundaries (metadata, filenames, API responses); never swallow errors; log actionable messages with `log_msg`.
- No magic numbers; units in names (`timeout_ms`).
- Never hardcode or log secrets. Never invent APIs; check uncertain `vlc.*` calls against VLC's Lua docs/source. Public projects may inspire, not be copied.

## VLC & Lua

- Target VLC 3.x and Lua 5.1 syntax: no `goto`, integer division, or bitwise operators.
- Guard `vlc.*` objects that may be nil and wrap calls that may throw in `pcall`; log the failure.
- Callbacks hold a lock that VLC's UI waits on, and VLC deadlocks if one blocks for 10 seconds. Keep them short.
- Use `request_lrclib` (VLM download with a deadline) for network access, never `vlc.stream()`, which cannot time out.
- Never select a subtitle track when there is no video output: VLC blocks up to 6 seconds per line.
- VLC reports each track change twice, and `vlc.input.item()` can lag behind the playlist.
- The track can change during a fetch: re-check the current item before injecting subtitles.
- Callbacks can fire repeatedly for one track: keep fetch and injection idempotent.
- Support Windows, Linux, and macOS: use the existing platform, temp dir, and path separator helpers.
- LRCLIB: check the cache first, URL-encode parameters, no retry loops.
- Keep `descriptor()` capabilities in sync with the callbacks used. Bump its `version` only for releases, when asked.

## User-Facing Output

- Lyrics load automatically; the only UI is the menu and the "Find lyrics" window. Don't add more UI unless asked.
- VLC allows one dialog per extension: hide and reuse it. `dialog:delete()` blocks on VLC's UI thread.
- Subtitles must be valid SRT (UTF-8, increasing times). Keep on-screen messages short.
- Handle synced, plain-only, not-found, and network-error cases.

## Testing

- No test suite, linter, or build step exists; don't add one unless asked.
- Before finishing: syntax check with `luac -p lyricsub.lua` (Lua 5.1) if available; exercise changed pure logic in a throwaway script with `vlc` stubbed and no network, then delete it.
- If tests exist, cover new behavior and bug fixes; never weaken, skip, or delete tests to pass.
- Runtime behavior needs real VLC: test it, or say you couldn't and list manual steps (install, restart VLC, enable under View, play a track, check the log). Cover track switching and cached/uncached playback when relevant.

## Safety, Docs & Repo

- Never commit, push, tag, or publish a release unless asked.
- Never modify backups or work outside the project. Copying to VLC's extensions folder, deleting cached lyrics, or closing VLC needs approval; reading the debug log is fine.
- Update `README.md` when behavior, installation, or usage changes.
- Respect `.gitignore`; keep private files out of public commits.
- Licensed under GPL-3.0: keep existing copyright/license headers, and only add GPL-compatible code. New source files start with: `-- Copyright (c) 2026 Akshit Agarwal (GitHub: AkshuAgrwl). Licensed under GPL-3.0; see LICENSE.`
