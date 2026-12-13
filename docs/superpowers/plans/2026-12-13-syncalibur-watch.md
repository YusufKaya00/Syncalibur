# syncalibur watch Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A `syncalibur watch [path]` command that shows one repository's daemon events live (push/pull lane, event transcript, status bar), with a plain line mode for pipes.

**Architecture:** Pure pieces first (log line parser, log tailer, renderer) in a new `watch.go`, each unit-tested; then the terminal loop that wires them with the cockpit's existing raw-mode/alt-screen pattern; finally the bash entry point and docs.

**Tech Stack:** Go standard library only (`cmd/syncalibur-engine`), Bash supervisor `syncalibur.sh`.

**Spec:** `docs/superpowers/specs/2026-12-13-syncalibur-watch-design.md`

## Global Constraints

- No new Go module dependency; stdlib only.
- Colours only through the existing palette vars (`cGold`, `cCyan`, `cGreen`, `cRed`, `cAmber`, `cSlate`, `cWhite`, `cDim`, `cReset`), so `colorDepth()` rules apply.
- Log poll 250 ms; repo state every 5 s; frame tick 50 ms; packet 12 frames; error flash 1 s; startup backlog 200 lines; plain mode backlog 20 events.
- Minimum screen 60x16.
- Gates: `bash -n syncalibur.sh`, `go vet ./cmd/syncalibur-engine`, `go test ./...`.
- Living memory rule: a new command updates `PROJECT_MEMORY.md`, README CLI reference and `usage()` together.

## Review Focus

1. The daemon is mid-write when we poll: the last line has no newline yet. Expect it to be held back and emitted whole on the next read, never split into two events. (Task 2)
2. The log is truncated or rotated while watching. Expect the tailer to restart from offset 0 and keep going, not hang at a stale offset. (Task 2)
3. A long existing log (k8s-hands-on-labs has 9000+ lines). Expect startup to read only the tail, not parse everything. (Task 2)
4. A branch with no upstream (`@{u}` fails) or `git` failing. Expect `ahead ? · behind ?` and no crash. (Task 3)
5. Event text with wide/multibyte glyphs (`⇄`, `⛨`, `↗`) near the right edge. Expect truncation by runes so no line exceeds the width and no glyph is cut in half. (Task 3)

---

### Task 1: Log line parser and settle collapsing

**Files:**
- Create: `cmd/syncalibur-engine/watch.go`
- Test: `cmd/syncalibur-engine/watch_test.go`

**Interfaces:**
- Produces:
  - `type Event struct { Time time.Time; Kind string; Text string; Count int }` (Count ≥ 1; >1 only for collapsed `settle`)
  - `func parseLogLine(line string) (Event, bool)`
  - `func appendEvent(evs []Event, e Event, max int) []Event` — appends, collapses consecutive `settle` into the previous one (`Count++`, `Time` updated), keeps at most `max` events (drops oldest).
  - Kind constants as plain strings: `settle batch commit push pushed pull rebase clash warn error info`.

- [ ] **Step 1: Write the failing tests**

`TestParseLogLine` table, each row `line → (kind, ok)`:
- `[2026-12-13 18:28:47] ✦ Changes detected; waiting for writes to settle...` → `settle`, true; `Time` equals 2026-12-13 18:28:47 local; `Text` starts with `✦ Changes detected`.
- `[2026-12-13 18:29:01] ⏳ Batching rapid edits (cooldown: 4s remaining before push` → `batch`
- `[2026-12-13 18:29:10] ✓ [Smart Stage: helm] Committed 2 file(s): helm(chart): update values.yaml (+3/-1)` → `commit`
- `[2026-12-13 18:29:11] ↗ Pushing 'main' -> GitHub: YusufKaya00/k8s-hands-on-labs, GitLab: x` → `push`
- `[2026-12-13 18:29:12] ✓ Push succeeded (GitHub: a, GitLab: b).` → `pushed`
- `[2026-12-13 18:29:56] ↙ Bidirectional Sync: Remote 'origin/main' has 1 new commit(s). Fast-forwarding...` → `pull`
- `[2026-12-13 18:29:57] ✓ Fast-forward pull succeeded (HEAD @ a1f3c09).` → `pull`
- `[2026-12-13 18:30:02] ⇄ Bidirectional Sync: Divergent history (1 local, 1 remote). In-memory conflict check passed. Rebasing cleanly...` → `rebase`
- `[2026-12-13 18:30:03] ✓ Rebase succeeded! Replayed 1 local commit(s) onto 'origin/main'.` → `rebase`
- `[2026-12-13 18:31:00] ⛨ [CLASH SHIELD] Merge conflict detected in-memory with 'origin/main'; aborting rebase before disk or working tree touch.` → `clash`
- `[2026-12-13 18:31:05] ▲ Not committing 'projects/x/tfplan'` → `warn`
- `[2026-12-13 18:31:06] ✕ Push failed` → `error`
- `[2026-12-13 18:31:07] ◆ Targets: GitHub: a` → `info`
- `To github.com:YusufKaya00/k8s-hands-on-labs.git` → ok false
- `remote: ` → ok false
- ` create mode 100644 a.txt` → ok false
- `` (empty) → ok false

Note `pushed` must win over `commit` (both start with `✓`): check `Push succeeded` before `Committed`; `Fast-forward pull succeeded` and `Rebase succeeded` also start with `✓`.

`TestAppendEventCollapsesSettle`:
- 14 settle events in a row → `len == 1`, `Count == 14`, `Time` == the 14th event's time.
- settle, settle, commit, settle → `len == 3`, counts `2,1,1`.
- max 3 with 5 distinct commits → keeps the last 3 in order.

- [ ] **Step 2: Run** `go test ./cmd/syncalibur-engine -run 'TestParseLogLine|TestAppendEvent' -v` — Expected: FAIL (undefined: parseLogLine).

- [ ] **Step 3: Implement** in `watch.go`: timestamp is `[` + `2006-01-02 15:04:05` + `] ` (parse with `time.ParseInLocation(..., time.Local)`); classify with `strings.HasPrefix`/`strings.Contains` in the order of the test notes.

- [ ] **Step 4: Run** the same command — Expected: PASS. Then `go vet ./cmd/syncalibur-engine`.

- [ ] **Step 5: Commit** `feat(watch): parse daemon log lines into events`

---

### Task 2: Log tailer

**Files:**
- Modify: `cmd/syncalibur-engine/watch.go`
- Test: `cmd/syncalibur-engine/watch_test.go`

**Interfaces:**
- Produces:
  - `type logTail struct { path string; off int64; partial string }`
  - `func (t *logTail) readNew() ([]string, error)` — returns complete new lines since the last call; keeps an unterminated trailing fragment in `partial`; if file size < `off`, resets `off = 0, partial = ""`; a missing file returns `nil, nil` (not an error).
  - `func lastLines(path string, n int) (lines []string, size int64, err error)` — last `n` complete lines and the file size at read time (caller sets `logTail.off = size`). Reads backwards from the end in 64 KiB chunks until it has n newlines or hits the start.

- [ ] **Step 1: Write the failing tests** (use `t.TempDir()`):
  - `TestTailReadsOnlyNew`: write `a\nb\n`; `readNew` → `[a b]`; append `c\n`; `readNew` → `[c]`; no change → empty.
  - `TestTailHoldsPartialLine`: write `a\nhal`; `readNew` → `[a]`; append `f\n`; `readNew` → `[half]`. (Review Focus 1)
  - `TestTailRestartsAfterTruncate`: write `a\nb\nc\n`, read; truncate and write `x\n`; `readNew` → `[x]`. (Review Focus 2)
  - `TestTailMissingFile`: path does not exist → `nil, nil`; create file with `a\n` → `[a]`.
  - `TestLastLines`: 1000 lines `line-0..line-999` (~70 KiB, crosses one chunk) → `lastLines(p, 200)` returns 200 lines, first `line-800`, last `line-999`, `size` == file size. With `n` > line count returns all lines. (Review Focus 3)

- [ ] **Step 2: Run** `go test ./cmd/syncalibur-engine -run 'TestTail|TestLastLines' -v` — Expected: FAIL.

- [ ] **Step 3: Implement** `readNew` (os.Open, Stat, Seek to off, read to EOF, split on `\n`, prefix `partial`) and `lastLines`.

- [ ] **Step 4: Run** the same command — Expected: PASS.

- [ ] **Step 5: Commit** `feat(watch): tail the daemon log with partial-line and truncation handling`

---

### Task 3: Watch state and renderer

**Files:**
- Modify: `cmd/syncalibur-engine/watch.go`
- Test: `cmd/syncalibur-engine/watch_test.go`

**Interfaces:**
- Consumes: `Event` (Task 1).
- Produces:
  - ```go
    type watchState struct {
        Repo, Branch, Mode, Head string
        Remotes      []string
        TwoWay       bool
        PullInterval int
        Ahead, Behind int
        Stale        bool        // git state unknown → "ahead ? · behind ?"
        DaemonAlive  bool
        LastPush     time.Time   // zero → "last push —"
        Events       []Event
        PacketRow    int         // 0 push row, 1 pull row
        PacketFrame  int         // -1 none, 0..11 position
        ErrUntil     time.Time   // lane red while Now < ErrUntil
        Now          time.Time
        Notice       string      // transient one-line message (e.g. "pull is off for this repo")
    }
    ```
  - `func renderWatch(st watchState, width, height int) []string` — exactly `height` lines.
  - `func truncRunes(s string, n int) string` — visible-rune truncation (input has no escape codes).

Layout (from the spec): header line; rule; push row `  this machine  ──…──▶  <remotes joined by " · ">`; pull row `                ◀──…──  pull every <N>s` (two-way) or dim `pull off` (one-way); rule; transcript rows (`HH:MM:SS  <text>` plus ` · ×N` when Count>1), newest at bottom; rule; status bar `daemon running|stopped · ahead A · behind B · HEAD h · last push HH:MM:SS · q quit  s sync  p pause`. Packet `●` drawn on its row at `frame/11` of the row's track length. Colours: push row gold, pull row cyan, red when `Now < ErrUntil`; transcript by kind (pushed/pull/rebase ok → green, clash/error → red, warn → amber, push → gold, else slate). Below 60x16: one line `enlarge the terminal (60x16)` padded to `height`.

- [ ] **Step 1: Write the failing tests** — all with `applyPalette(0)` at the start (and `t.Cleanup(func(){ applyPalette(24) })`), fixed `Now`:
  - `TestRenderTwoWay`: state `Repo "api", Branch "main", Mode "autopilot", TwoWay true, PullInterval 45, Remotes ["origin","gitlab"]`, width 80, height 20 → line 0 contains `api`, `main`, `two-way`, `autopilot`; some line contains `pull every 45s`; some line contains `origin · gitlab`; `len == 20`; every line `utf8.RuneCountInString ≤ 80`.
  - `TestRenderOneWay`: same with `TwoWay false` → some line contains `pull off`, none contains `pull every`; header contains `one-way`.
  - `TestRenderStaleState`: `Stale true` → last line contains `ahead ? · behind ?`. (Review Focus 4)
  - `TestRenderTruncatesWideGlyphs`: one event `Text` = `⇄ ` + 200×`x`, width 60 → every line ≤ 60 runes and `utf8.ValidString` for every line. (Review Focus 5)
  - `TestRenderCollapsedCount`: event Kind settle Count 14 → a line contains `×14`.
  - `TestRenderNoEscapesAtDepth0`: no line contains `"\033"`.
  - `TestRenderTooSmall`: width 50 height 10 → `len == 10`, line 0 contains `enlarge the terminal`.

- [ ] **Step 2: Run** `go test ./cmd/syncalibur-engine -run 'TestRender' -v` — Expected: FAIL.

- [ ] **Step 3: Implement** `renderWatch` and `truncRunes`. Truncate plain text before wrapping it in colour codes so width checks stay rune-based.

- [ ] **Step 4: Run** the same command — Expected: PASS.

- [ ] **Step 5: Commit** `feat(watch): render lane, transcript and status bar`

---

### Task 4: Loop, keys, plain mode and Go dispatch

**Files:**
- Modify: `cmd/syncalibur-engine/watch.go`
- Modify: `cmd/syncalibur-engine/main.go` (switch in `main()`, next to `case "status", "ui":`)
- Test: `cmd/syncalibur-engine/watch_test.go`

**Interfaces:**
- Consumes: Tasks 1–3; existing `getTerminalSize() (int, int)`, `notifyResize(chan os.Signal)`, `isProcessAlive(pid int) bool`, `stdoutIsTerminal() bool`.
- Produces:
  - `func runWatch(scriptPath, repoRoot string, plain bool)`
  - `func refreshRepoState(st *watchState, repoRoot string)` — branch, remotes, short HEAD, ahead/behind via `git rev-list --left-right --count @{u}...HEAD` (left = behind, right = ahead); on any error sets `Stale = true` and keeps old values; daemon liveness from `<git-dir>/syncalibur.pid`.
  - `func applyEvent(st *watchState, e Event)` — appends via `appendEvent(..., 500)`; `push` → `PacketRow 0, PacketFrame 0`; `pull`/`rebase` → `PacketRow 1, PacketFrame 0`; `pushed` → `LastPush = e.Time`; `clash`/`error` → `ErrUntil = st.Now + 1s`.
  - `func formatPlain(e Event) string` — `HH:MM:SS kind text` (with ` ×N` when Count>1).

- [ ] **Step 1: Write the failing tests**:
  - `TestApplyEventPacketAndPush`: apply `push` → `PacketRow 0`, `PacketFrame 0`; apply `pushed` at 18:29:12 → `LastPush` is that time; apply `pull` → `PacketRow 1`; apply `clash` with `Now` T → `ErrUntil == T+1s`.
  - `TestFormatPlain`: commit event at 18:29:10 → `18:29:10 commit ✓ Committed 2 file(s): x`.

- [ ] **Step 2: Run** `go test ./cmd/syncalibur-engine -run 'TestApplyEvent|TestFormatPlain' -v` — Expected: FAIL.

- [ ] **Step 3: Implement** `applyEvent`, `formatPlain`, `refreshRepoState`, `runWatch`:
  - Resolve git dir with `git -C repoRoot rev-parse --absolute-git-dir`; on failure print `syncalibur watch: <path> is not a git repository` to stderr and `os.Exit(2)`.
  - Read `SYNCALIBUR_MODE` (default `autopilot`), `SYNCALIBUR_BIDIRECTIONAL` (`false` → one-way, anything else two-way), `SYNCALIBUR_PULL_INTERVAL` (default 45) from env.
  - Backlog: `lastLines(log, 200)`, parse, `applyEvent` each but with `PacketFrame` reset to -1 afterwards (no animation for history).
  - Plain mode (`plain || !stdoutIsTerminal()`): print `formatPlain` of the last 20 events, then poll every 250 ms and print each new event, `os.Stdout.Sync()`-free (`fmt.Println` is unbuffered on `*os.File`); exit on SIGINT/SIGTERM; exit quietly on write error (SIGPIPE).
  - TUI mode: same stty raw / restore and `\033[?1049h\033[?25l` / `\033[?1049l\033[?25h` as `runInteractiveTUI`, restore in a deferred cleanup and on signals; key reader goroutine → channel; 50 ms ticker advances `PacketFrame` (to -1 after 11) and sets `Now`; 250 ms log poll; 5 s `refreshRepoState`; resize channel; draw with `\033[H` + lines joined by `\033[K\n` only when state changed.
  - Keys: `q`/`Ctrl-C` quit; `s` → if one-way set `Notice "pull is off for this repo"`, else `exec.Command("bash", scriptPath, "pull", repoRoot)` started in background with stdout/stderr discarded and `Notice "sync requested"`; `p` → toggle between `pause` and `resume` the same way, `Notice "paused"` / `"resumed"`. Notice clears after 3 s.
  - `main.go`: `case "watch":` parse `os.Args[2:]` like the status case (script path, repo dir, `--plain` flag), default repo via `git rev-parse --show-toplevel`, call `runWatch`.

- [ ] **Step 4: Run** `go vet ./cmd/syncalibur-engine && go test ./... ` — Expected: PASS. Then plain-mode check against a real log:
  `go build -o bin/syncalibur ./cmd/syncalibur-engine && timeout 2 bin/syncalibur watch /mnt/extra_space/projects/k8s-hands-on-labs | head -5`
  Expected: up to 5 lines like `18:33:34 settle ✦ Changes detected; waiting for writes to settle... ×14`, no `\033`.

- [ ] **Step 5: Commit** `feat(watch): live terminal loop, keys and plain mode`

---

### Task 5: Bash entry point, docs, manual verification

**Files:**
- Modify: `syncalibur.sh` — add `cmd_watch()` next to `cmd_ui()` (~line 3860); add `watch)      shift; cmd_watch "$@" ;;` in the dispatcher next to `ui)` (~line 4826); add one line to `usage()` (~line 4763) and to the header comment `Usage :` list (line 15).
- Modify: `README.md` CLI reference (Autonomous Daemon & Fleet Control block), `site/index.html` CLI `<pre class="term">` block, `PROJECT_MEMORY.md` (command list).

**Interfaces:**
- Consumes: Go `watch` subcommand (Task 4): `"${GO_ENGINE_BIN}" watch "${SCRIPT_PATH}" "<repo>" [--plain]`.

- [ ] **Step 1: Implement `cmd_watch`**: resolve `target_repo` exactly like `cmd_status` (copy its 8-line resolution block), pass through `--plain` if given, `ensure_go_engine || { echo "syncalibur watch needs the Go engine" >&2; return 1; }`, then
  `SYNCALIBUR_MODE="${MODE:-autopilot}" SYNCALIBUR_BIDIRECTIONAL="${BIDIRECTIONAL_SYNC}" SYNCALIBUR_PULL_INTERVAL="${PULL_INTERVAL}" "${GO_ENGINE_BIN}" watch "${SCRIPT_PATH}" "${target_repo}" ${plain_flag}`
  (`MODE` is set by the config loader at line ~598 and is re-read each daemon cycle; per-repo `.syncalibur` overrides are already applied).

- [ ] **Step 2: Docs** — same line in README CLI block and `usage()`:
  `syncalibur watch [path]           Live monitor: pushes, pulls and conflicts as they happen`
  Site CLI block: add
  `<span class="c"># watch pushes, pulls and conflicts live</span>` / `syncalibur watch`.
  `PROJECT_MEMORY.md`: add `watch` to the command list with one sentence.

- [ ] **Step 3: Gates** — `bash -n syncalibur.sh && bash -n install.sh && go vet ./cmd/syncalibur-engine && go test ./...` — Expected: no output from bash -n, `ok` from go test.

- [ ] **Step 4: Manual verification in a pty** (use `script -qc` or the terminal panel):
  - `./syncalibur.sh watch /mnt/extra_space/projects/k8s-hands-on-labs` → header shows the repo, two-way/one-way matches its config, transcript fills, status bar shows daemon running.
  - In a scratch git repo with a running daemon, `touch` a file → settle → commit → push appear within ~1 s, packet moves on the push row.
  - Resize the terminal → redraw without garbage; shrink below 60x16 → notice.
  - `p` twice → paused/resumed notices; `q` → terminal restored (`stty -a` shows `icanon echo`).
  - `./syncalibur.sh watch . | cat` → plain lines, `grep -c $'\033'` = 0.

- [ ] **Step 5: Commit** `feat(cli): syncalibur watch command, docs and usage`
