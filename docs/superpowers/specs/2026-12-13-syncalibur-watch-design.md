# `syncalibur watch` — live sync monitor

Status: approved design (2026-12-13), awaiting spec review.

## Goal

A full-screen terminal monitor that shows, as it happens, what the daemon of
one repository is doing: changes settling, commits, pushes to each remote,
pulls (fast-forward / rebase), clash-shield aborts and errors. It makes the
two directions visible: in one-way repos the pull lane is shown as off; in
two-way repos packets flow both ways.

Success: `syncalibur watch` in a repo with a running daemon shows each new log
event within ~250 ms, the lane animates for push and pull events, the status
bar is correct for mode and ahead/behind, and quitting restores the terminal.
`syncalibur watch | cat` prints plain parsed events with no escape codes.

## Out of scope

- Fleet-wide monitor (all repos on one screen).
- Seeing another machine's log. The other machine appears only as commits
  arriving from the remote.
- Changing `syncalibur ui` / `status`; they stay as they are.
- Any new Go module dependency (project rule: stdlib only).

## Entry point

- Bash: new `watch)` case in the command dispatcher of `syncalibur.sh`
  -> `cmd_watch "$@"`. It resolves the target repo exactly like `cmd_status`
  (argument, else current repo, else `REPO_ROOT`), ensures the Go engine is
  built, and runs:
  `"${GO_ENGINE_BIN}" watch "${SCRIPT_PATH}" "${target_repo}"`
  with the effective config exported in the environment:
  `SYNCALIBUR_MODE`, `SYNCALIBUR_BIDIRECTIONAL`, `SYNCALIBUR_PULL_INTERVAL`.
  Per-repo `.syncalibur` overrides are already applied by the existing config
  loader before this point.
- Help text (`usage`) and README CLI reference gain one line:
  `syncalibur watch [path]   Live monitor: pushes, pulls and conflicts as they happen`.
- Go: new `case "watch":` in `main()` -> `runWatch(scriptPath, repoRoot)`.

## Data sources

1. **Event log** — `<git-dir>/syncalibur.log`, resolved with
   `git -C <repo> rev-parse --absolute-git-dir`. Tailed by polling every
   250 ms: remember the byte offset, read new bytes, split complete lines.
   If the file shrinks (rotation/truncation), restart from 0. If it does not
   exist yet, show "waiting for the daemon to write its first event".
   On start, the last 200 lines are parsed to fill the transcript.
2. **Repo state** — every 5 s: branch (`git symbolic-ref --short HEAD`),
   remotes (`git remote`), ahead/behind against the upstream
   (`git rev-list --left-right --count @{u}...HEAD`), short HEAD.
3. **Daemon liveness** — read `<git-dir>/syncalibur.pid` (same file the cockpit
   reads) and check it with the existing `isProcessAlive(pid)`. Shown
   as `daemon running` / `daemon stopped` in the status bar.

## Event parser (pure)

`parseLogLine(line string) (Event, bool)`

Input lines look like `[2026-12-13 18:28:47] ✦ Changes detected; ...`.
The timestamp prefix is required; lines without it (raw git output such as
`To github.com:...`, `remote: ...`, ` create mode ...`) return `false` and are
dropped.

| Kind | Matches (after timestamp) | Lane effect |
|---|---|---|
| `settle` | starts with `✦ Changes detected` | none |
| `batch` | starts with `⏳` | none |
| `commit` | starts with `✓` and contains `Committed` | none |
| `push` | starts with `↗ Pushing` | packet local -> remotes |
| `pushed` | starts with `✓ Push succeeded` | lane flash ok |
| `pull` | starts with `↙` or contains `Fast-forward pull succeeded` | packet remotes -> local |
| `rebase` | starts with `⇄ Bidirectional Sync: Divergent` or contains `Rebase succeeded` | packet remotes -> local |
| `clash` | starts with `⛨` | lane flash error |
| `warn` | starts with `▲` | none |
| `error` | starts with `✕` | lane flash error |
| `info` | any other timestamped line | none |

`Event{Time time.Time, Kind string, Text string}`; `Text` is the line after
the timestamp, trimmed, with the leading glyph kept.

**Collapsing:** consecutive `settle` events become one transcript row with a
count (`✦ Changes detected · ×14`), so a noisy repo does not flood the screen.

## Screen (pure renderer)

`renderWatch(st watchState, width, height int) []string`

```
 Syncalibur watch · k8s-hands-on-labs · main · two-way · autopilot
 ──────────────────────────────────────────────────────────────────
   this machine  ───────────●──────────▶  origin · gitlab
                 ◀──────────────────────  pull every 45s
 ──────────────────────────────────────────────────────────────────
 18:28:47  ✦ Changes detected · ×14
 18:29:10  ✓ Committed 2 file(s): feat(api): add rate limiter (+24/-3)
 18:29:11  ↗ Pushing 'main' -> GitHub, GitLab
 18:29:12  ✓ Push succeeded (GitHub, GitLab)
 18:29:56  ↙ Bidirectional Sync: 1 new commit(s). Fast-forwarding...
 ...
 ──────────────────────────────────────────────────────────────────
 daemon running · ahead 0 · behind 0 · HEAD a1f3c09 · last push 18:29:12 · q quit  s sync  p pause
```

- Header: repo name, branch, direction (`one-way` / `two-way`), mode.
- Lane: two rows. The push row always active. The pull row:
  - two-way: active, label `pull every <N>s`;
  - one-way (`SYNCALIBUR_BIDIRECTIONAL=false`): dim, label `pull off`.
- Packet: a `●` that moves along the row over ~600 ms (12 frames at 50 ms)
  when a `push` / `pull` / `rebase` event arrives; gold on push row, blue on
  pull row. Error kinds colour the lane red for 1 s.
- Transcript: newest at the bottom, as many rows as fit; text truncated to
  width (rune-aware). Colour by kind: ok green, error/clash red, warn amber,
  push/pull blue-gold, rest slate.
- Status bar: daemon liveness, ahead/behind, short HEAD, last push time,
  key hints.
- Minimum size 60x16; smaller shows a one-line "enlarge the terminal" notice.
- All colours come from the existing palette variables, so the
  `colorDepth()` rules (NO_COLOR, 256-colour fallback) apply automatically.

## Loop and input

- Alt screen + hidden cursor on start; restore on every exit path (normal,
  `q`, SIGINT/SIGTERM, panic via deferred cleanup) — same mechanism as
  `runInteractiveTUI` (stty raw/restore, `\033[?1049h` / `\033[?1049l`).
- One goroutine reads keys from stdin into a channel; one ticker at 50 ms
  drives frames; log poll every 250 ms; repo state every 5 s; SIGWINCH
  triggers a re-render via the existing `notifyResize` helper.
- Keys:
  - `q` / `Ctrl-C`: quit.
  - `s`: run `syncalibur pull <repo>` in the background (stdout/stderr
    discarded; the result shows up through the log). In one-way repos `s`
    shows `pull is off for this repo` instead.
  - `p`: toggle `syncalibur pause` / `syncalibur resume` for the repo.
- Only redraw when something changed (event, packet frame, resize, state).

## Non-terminal mode

If stdout is not a terminal (or `--plain` is passed), do not take over the
screen and do not read keys. Print the last 20 parsed events, then follow the
log and print each new event as `HH:MM:SS kind text`, one per line, no
colour, flushing after each line. Exit on SIGINT/SIGPIPE. This makes
`syncalibur watch | grep clash` work.

## Errors

- Not a git repository: print `syncalibur watch: <path> is not a git repository`, exit 2.
- Log unreadable (permissions): status bar shows the error; keep polling.
- `git` calls failing: keep the previous state, mark it stale (`ahead ? · behind ?`).

## Testing

- `TestParseLogLine`: table test with real lines taken from an existing log
  (settle, batch, commit, push, pushed, fast-forward, divergent rebase,
  clash, warn, error, raw git output dropped, line without timestamp dropped).
- `TestCollapseSettle`: 14 consecutive settle events -> one row `×14`; a
  commit in between breaks the run.
- `TestRenderWatch`: fixed state -> lines; asserts header text, `pull off`
  in one-way, `pull every 45s` in two-way, every line ≤ width in runes,
  line count == height, and no escape codes when the palette is depth 0.
- `TestTailOffset`: write, read, append, read only new; truncate -> restart.
- Manual: run in a pty against a repo with a running daemon; touch a file and
  watch settle -> commit -> push; check resize, `q`, `p`, and
  `syncalibur watch | cat`.
- Gates (project rules): `bash -n`, `go vet ./cmd/syncalibur-engine`,
  `go test ./...`; `shellcheck -S error` runs in CI.

## Files touched

- `cmd/syncalibur-engine/watch.go` (new): parser, tail, state, renderer, loop.
- `cmd/syncalibur-engine/watch_test.go` (new).
- `cmd/syncalibur-engine/main.go`: `case "watch"` dispatch only.
- `syncalibur.sh`: `cmd_watch`, dispatcher case, usage line.
- `README.md`: CLI reference line; site CLI block gains `syncalibur watch`.
- `PROJECT_MEMORY.md`: new command noted (project rule: living memory).
