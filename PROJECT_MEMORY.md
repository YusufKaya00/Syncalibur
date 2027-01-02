# Syncalibur: project memory

Architecture notes for people and coding agents who change this code. The code is the truth; when a change makes a line here wrong, fix the line in the same commit. What users need is in [README.md](README.md) and [syncalibur.env.example](syncalibur.env.example), not here.

## 1. What it is

Syncalibur keeps git repositories in sync in the background. One-way (push) and two-way (push and pull) are equal modes of use; two-way is the default. `syncalibur save` does one round by hand.

Principles, in this order:

1. **Never lose work.** No force-push, no overwriting of files that are not committed, no history change without a ref that keeps the old state.
2. **Fail closed.** No scan, no commit.
3. **One file never stops the others.** Secrets, half-written files and blocked files are held back one by one.
4. **Say what is true.** Report success only when it was checked, one alert per failure, exit codes that scripts can use.
5. **Plain tools.** Go standard library only, bash that runs on stock macOS, no required helper besides git and Go.

## 2. Architecture

| Part | Role |
| :--- | :--- |
| `syncalibur.sh` | The `syncalibur` command and the daemon: config, repository choice, git calls, commit, pull, push, alerts, services, fleet, self-update |
| `cmd/syncalibur-engine/` | Go program, built to `bin/syncalibur` (link: `bin/syncalibur-engine`): scan, staging plan, commit messages, dashboards, notifications, release, supervisor |
| `install.sh` | Clone or fast-forward update, engine build, PATH line, then `syncalibur install <repo>` |
| `tests/` | Shell suites, see section 9 |
| `site/` | Website |

`bin/` is not tracked. Every machine builds its own engine. `ensure_go_engine` rebuilds it when a source file is newer, one build at a time, and keeps the old engine when the build fails (`bin/.build-failed` has the output).

Process tree: service or `start` → `bin/syncalibur daemon-exec syncalibur.sh run` (supervisor) → bash daemon → git, `inotifywait` or `fswatch`. The supervisor restarts a crashed daemon with growing pauses and passes on a refusal (bad config, second instance). Exit code 75 asks it for a fresh start. The daemon ends when its supervisor is gone.

### Engine files

| File | Content |
| :--- | :--- |
| `main.go` | Subcommands, logo, commit messages, staging groups, DevOps lint, fleet table |
| `gitlist.go` | Changed files as raw bytes (`-z`) |
| `scan.go`, `secrets.go` | Secret scan: signatures, assignments, entropy, names |
| `syntax.go`, `lexical.go` | Syntax gate: real parsers, bracket check for the other languages, conflict markers |
| `state.go`, `repoconfig.go` | `repoState` (one answer for prompt, cockpit, watch and fleet), mode and config lookup |
| `cockpit.go`, `watch.go`, `keys.go`, `terminal*.go`, `textwidth.go`, `telemetry.go` | Terminal UI |
| `notify.go`, `probe.go`, `release.go` | Telegram and webhooks, network probe, releases |
| `supervisor.go`, `proc_*.go` | `daemon-exec`, process groups per system |

## 3. Which repository, which setting

A command is about one repository, decided once at the start (`resolve_command_repo`), before any state path is derived: a path argument, else the repository of the current folder, else `SYNCALIBUR_REPO_PATH`. `install`, `uninstall`, `run` and `fleet` always mean the configured one, and so do `start`, `stop` and `restart` without a path. Texts that tell the user how to start the daemon use `start_command`, which adds the path when it is needed. If the watched path is a subfolder, `SCOPE` is that subfolder and only it is committed.

**Config order:** environment, then `syncalibur.env` (or the file in `SYNCALIBUR_CONFIG`), then the default. Keys in the repository's own file (`.syncalibur`, else `.syncalibur.env`, else `syncalibur.env` in its root) win over all of these, but only the keys in `REPO_CONFIG_KEYS` are accepted there, because everybody who can push can change that file. `REMOTE` must name an existing remote; `SENSITIVE_PATTERNS` are added to the user's and `MAX_FILE_SIZE_MB` counts only when it is smaller. Files are parsed line by line, never sourced. A key that is there twice: the first line counts, in a repository's file the last one.

**Mode order** (`find_repo_mode` and `resolveEffectiveRepoMode` must agree): `git config --local syncalibur.mode`, the repository's file, `repos.list`, environment, `syncalibur.env`, `autopilot`. There are two modes, `autopilot` and `manual`; `idle` and `sentinel` mean manual, any other old name means autopilot. The daemon looks the mode up in every cycle.

**Fleet list** (`repos.list`, `parse_fleet_line`, `readFleetList`): `/path/to/repo [mode=manual] [remote=upstream]`. Paths may contain spaces, `#` and brackets. Example: `~/code/api`, `~/notes [mode=manual]`.

## 4. Daemon loop (`run_daemon`)

Each cycle: self-update check → pause, detached HEAD or git busy? → mode → pull (`safe_bidirectional_sync`) → look at the files → commit (`commit_changes`) → push (`push_changes`) → wait for a file event or `POLL_INTERVAL`.

- Events only make it faster. Every cycle that did something is followed by another look, and there is a full check every 60 seconds while the permanent `inotifywait` runs, otherwise every 15.
- One `inotifywait -m` lives as long as the daemon and writes into a pipe on fd 8 (bash 4 and newer, whole repositories only; otherwise one is started for each wait). `wait_for_work` starts no process as long as `read_marks` (HEAD, branch, config files, fleet list) and the trigger files stay the same. Keep it that way: there may be a daemon for each of twenty repositories.
- `noop_looks`: events that lead to nothing (an ignored log file) are answered less and less often.
- Nothing is committed until `recover_interrupted_sync` has succeeded: until then the files may be half of a pull.
- The snapshot is taken before the commit, so an edit made during it counts as new.
- `wait_for_quiet` waits for `DEBOUNCE_WAIT` quiet seconds, at most `MAX_DEBOUNCE`. A push waits `BURST_COOLDOWN` seconds after the last commit, at most `MAX_DEBOUNCE` after the first.
- `undo` writes the pause file before it moves `HEAD`, so the daemon looks at that file once more right before it commits.
- All times are forgotten when the clock was set back.
- A blocked pull (`PULL_BLOCKED=1`) stops pushing, not committing.
- Ten minutes on a detached HEAD or a busy repository raise one alert.
- The loop runs with `9>&-`, so that children never inherit the instance lock. Slow commands go through `run_captured`, `net_git` or `run_with_timeout`, so that a stop signal works at once.

## 5. Commit (`commit_changes`)

1. Scan the working tree (`preflight`). A missing engine or a failed scan holds everything (`hold_everything`), unless the shields are off.
2. `git add` everything except held and blocked files.
3. Copy the index. From here on only the copy counts: sort out what must not go, scan its blobs (`--staged-only --secrets-only`), commit it group by group.
4. The real index keeps what is staged, minus what is held back.

A commit is only made on the `HEAD` and branch the copy was made from (`head_moved`, checked again after the message is written); otherwise the rest waits for the next round.

Held back by the shell (`block_reason`): sensitive names (`matches_sensitive`: a pattern without wildcards also counts as part of a name, except in `.md` files), `BINARY_PATTERNS`, size limit, null bytes in the first 8000 bytes (unless `SYNC_BINARY=true`; UTF-16 is text), and git repositories that are no submodule (`blocked_link`, `list_blocked`). `shield off` skips the scan and the sensitive names, not the others.

`hold_moved_files`: when a file was moved and its new name is held back or blocked, the deletion waits too. Otherwise the other computers would lose the file. "Moved" means the same content, or the same file name with at least half of the lines. When another computer changes a file that waits, `paths_in_the_way` puts it back to its old place.

`commit_changes [message]` returns 0 = committed something, 2 = nothing to commit, 1 = failed or the scan could not run. It sets `QUARANTINED`, `HELD` and `SKIPPED_PATHS`. With a message everything goes into one commit. All commit paths go through it.

### Secret scan

- Signatures and credential assignments run on all content of every file. Only the entropy guess (tokens of 24 characters or more, 4.4 bits per character or more, not word-like) skips comments, test files, lock files and generated bundles. In documents it only looks at the value of a credential assignment.
- Plain hex, UUIDs, paths, URLs, placeholders and documented example keys pass. `*.example`, `*.sample`, `*.template`, `*.dist`, `*.default` and `*.skel` are not judged by name.
- `forgiveKnownTokens`: a secret that the committed version of the file has does not hold back an edit. `knownPart` decides what has to be the same: a token with a shape of its own as a whole token; passwords and assignments as the whole line, because nobody can tell where such a value ends; private keys as all their lines, because keys of one kind begin the same.
- Reports name the kind and the line and never contain the secret.

### Syntax gate

A false hold is worse than a missed typo, so anything uncertain passes. Go, JSON, YAML, CSS, SQL and Dockerfiles are checked by our own code or Go's parser; Python, JavaScript, Ruby, PHP and shell by their interpreter through stdin, when it is installed; the rest by a bracket check. Nothing in the repository is executed or written. A file whose committed version fails the same check is not held. Syntax that is newer than the installed Python, Node or PHP (`newerSyntax`) gets the bracket check, in PHP none. Parsers stop after 20 seconds, the secret scan always completes.

### DevOps lint

Checks for Kubernetes, Dockerfile and Terraform exist in `main.go`, but they are advisory. Only `syncalibur doctor` runs them ("DevOps Hints").

## 6. Pull and push

**Pull** (`safe_bidirectional_sync` → `take_upstream`, `take_rewritten_upstream`); returns 0 = up to date or pulled, 1 = blocked, 3 = could not check.

- Behind only: fast-forward.
- Both sides moved: test the merge in memory (`git merge-tree --write-tree`, git 2.38), then replay the local commits in memory (`replay_commits`, git 2.40) and move the branch once. Older git uses rebase or merge, undone on failure.
- One merge commit instead of a replay when there are local merges or commits that are on some remote already.
- Everything is computed for the `HEAD` at the start and `move_branch_to` refuses when it has changed since, so a commit made meanwhile is never dropped.
- `paths_in_the_way`: uncommitted, untracked and ignored files are never overwritten.
- A force-push on the remote is followed; the old tip goes to `refs/syncalibur/before-rewrite/`.
- `begin_history_change` marks an operation in `syncalibur.merging`; `recover_interrupted_sync` undoes it after a crash. It never touches an operation the user started.
- `undo_half_move`: git can stop halfway through the files of a pull (stopped, full disk). Only files that are gone, or equal to the new version or its beginning, are put back; everything else was saved by somebody and stays. Until that has worked the mark stays, and nothing is committed.
- A conflict only in `.syncalibur` is merged key by key (`merge_config`).
- `resolve` with a side merges, takes that side for the clashing files only, commits and pushes.

**Push** (`push_changes`); returns 0 = everywhere, 1 = failed, 3 = offline, 4 = no remote.

- Remote: `SYNCALIBUR_REMOTE`, else `all`, else `origin`, else the first. With `all`, pulls come from `origin`.
- Several push URLs are pushed one after another, the one we pull from first, each with its own `refs/syncalibur/pushed/` ref. While the others wait for their next try (`MIRROR_BEHIND`), new commits still go to the first.
- `FETCH_LIMIT` and `PUSH_LIMITS` (per target) grow when git takes too long and go back after a quick one. A second target that used up its limit waits five times as long, because nothing else happens while git waits. HTTPS that sends nothing for 180 seconds is cut off (`GIT_HTTP_LOW_SPEED_TIME`).
- A protected branch (`GH006`) goes to `sync/auto-<time>` with a pull request (`gh` or `glab`).
- Somebody was faster (`SOMEBODY_WAS_FASTER`): pull without waiting for a quiet moment and push again, up to four times. Nothing new came in = it is another problem, and reported.
- An HTTP error or a refused login is a failure, not "offline". A connection that breaks off in the middle of a push (`connection_was_cut`) counts as offline once per target, the second time in a row as a failure. The network probe only saves time: after 5 minutes of "unreachable" the real command is tried anyway.

**Locks:** `is_lock_held_by_process`, `heal_stale_index_lock` and `heal_stale_ref_locks` remove a git lock only after 10 minutes and only when no git process works in the repository.

## 7. Contracts

### Files in the repository's git folder (`syncalibur.*`)

| File | Meaning |
| :--- | :--- |
| `.lock` | flock held = a daemon is running. Without `flock`: `.daemon` and `.pid`, checked by start time or command line |
| `.daemon`, `.daemon-id`, `.pid` | Process ids; a mark to notice a replaced repository |
| `.log` | Log, shortened at `LOG_MAX_KB` |
| `.push_state` | `STATE\|epoch\|HH:MM:SS\|details`, one line. States: `IN_SYNC`, `PUSHING`, `FAILED`, `OFFLINE`, `BLOCKED_SHIELD`, `BLOCKED_SYNTAX`, `BLOCKED_CONFLICT`, `PAUSED`. Written by `record_push_state`; replaced or removed when the condition ends |
| `.last_push` | `epoch\|HH:MM:SS\|commit\|targets` |
| `.failure` | Last failure: time, stage, target, reason, hint, then details |
| `.alert_sent`, `.alert_ts`, `.alert.lock` | Alerts sent (same one again after 6 hours), time of the last window, window open |
| `.pause` | Paused. Content `undo` = by `undo`, `user` = by the user; only the first kind ends by itself |
| `.undone`, `.undone_at` | Pushed commits taken off by `undo`; `reattach_undone` goes back to them |
| `.noshield` | Shields off for this repository |
| `.sync`, `.upd` | Triggers: sync now, look for an update |
| `.offline`, `.probe.*`, `.auth` | Offline mark, probe results, cached login check |
| `.merging` | History change in progress: `kind\|epoch\|HEAD\|branch\|pid\|start\|target commit` |
| `.undo/`, `.undo-files`, `.recover/` | Undoing a pull that was cut off: work folder, files that are being put back, lock |
| `.commit/`, `.update-problem` | Work folder and lock of `commit_changes`, last self-update problem |

Refs under `refs/syncalibur/`: `timeline/` (newest 50 commits), `redo-*`, `checkpoint-*`, `backup-HEAD-*` (tidy), `backup-resolve-*`, `pre-pull`, `rescue`, `before-rewrite/`, `pushed/`, `upstream/`, `pr/`.

Git config: `syncalibur.mode`, `syncalibur.<remote>.seenurl`.

### Exit codes of the command

- 0 done, 1 failed or refused, 2 wrong command or option.
- `save`, `push`, `commit`: 0 also when some files were held back and the rest was committed; 1 when every changed file was held back or a step failed.
- `check`: 2 = syntax or conflict markers, 3 = secrets, 1 = the scan could not run. With `--staged` (the hook) also 127 = no engine.
- `resolve`: 1 while something is unresolved. `doctor`: 1 when a check fails. `fleet start|stop`: 1 when one repository failed.

### Engine subcommands

- `daemon-exec <script> run`
- `preflight <repo> [--json] [--staged-only] [--secrets-only] [--no-shield] [--no-syntax] [--scope <path>] [--quarantine-file <f>] [--hold-file <f>]`: the two files get NUL-terminated raw paths. Exit codes: 0 clean, 2 syntax hold only, 3 secrets, 4 DevOps errors only (advisory), 5 the scan could not run. Callers treat any other code like 5.
- `smart-stage <repo> --staged -z`: per group `G`, scope, type, n, then n paths, each NUL-terminated. Without `-z`: text for people.
- `commit-msg <repo>`, `prompt <repo> [--format=] [--short]`, `sparkline <repo>`, `render-logo <png> <out>`
- `status <script> <repo>`, `watch <script> <repo> [--plain]`, `fleet-scan <dir>`, `fleet-status <file>`
- `probe-network <url> <ms>`: 0 = reachable or can't tell, 1 = surely unreachable
- `webhook <url> <event> <repo> <branch> <title> <message> <details>`, `telegram <token> <chat> ...`
- `release [auto|patch|minor|major] [--dry-run] [--draft]`; `--draft` is for the release workflow

## 8. Services, self-update, releases

- `install` registers one repository: systemd user unit, launchd agent, Windows Startup script, or cron `@reboot` plus a desktop autostart entry. A second config file (`SYNCALIBUR_CONFIG=~/work.env`) gets its own service, `syncalibur-work`. Fleet repositories get a daemon each from `fleet start`, without autostart.
- The home folder, `/` and folders above home are refused (`is_too_broad_to_watch`; `install --force` overrides).
- Self-update follows the branch of the clone (normally `main`) every `SELF_CHECK_INTERVAL` seconds: fetch, build the new engine aside, run it, fast-forward, replace, reload in the same process. If the clone has commits of its own, or the build fails, the running version stays.
- `syncalibur release` works in any repository: it counts from the last `vX.Y.Z` tag, writes the changelog, commits, tags and pushes commit and tag together or takes both back. In this repository it also updates the version in `main.go`, `syncalibur.sh` and `site/`.
- The changelog section of a release is generated from the commit subjects and goes above the newest `## [vX.Y.Z]`. A `## [Unreleased]` section moves to the top of the new version.
- `.github/workflows/release.yml` (started by hand) does this, then builds the engine for six platforms.

## 9. Tests

| Suite | Covers |
| :--- | :--- |
| `go test ./...` | Engine |
| `tests/commit.sh` | What is staged, scanned, held back and committed; locks; config merges |
| `tests/sync.sh` | Pull, push, daemon loop, self-update |
| `tests/cli.sh` | Each command a person types |
| `tests/lifecycle.sh` | Config, engine build, start and stop, services, fleet, alerts |
| `tests/install.sh` | Installer |
| `tests/e2e.sh` | Two machines, one remote, real daemons |

`--list` prints the names, a name as argument runs only that test, exit code 1 means a failure. Each test has its own HOME, local remotes, and stubs for `ssh`, `gh`, `glab` and `curl`.

## 10. Configuration keys

`CONFIG_KEYS` in `syncalibur.sh` is the list of known keys. "Repo" = may also be set in a repository's `.syncalibur`, without the `SYNCALIBUR_` prefix if you like.

| Key | Default | Repo | Meaning |
| :--- | :--- | :---: | :--- |
| `SYNCALIBUR_REPO_PATH` | `.` | | Repository or subfolder to watch; `.` = none chosen |
| `SYNCALIBUR_MODE` | `autopilot` | ✓ | `autopilot` or `manual` |
| `SYNCALIBUR_BIDIRECTIONAL` | `true` | ✓ | Two-way; `false` = one-way |
| `SYNCALIBUR_REMOTE` | empty | ✓ | Remote; empty = `all`, `origin`, first |
| `SYNCALIBUR_FLEET_LIST` | `repos.list` next to the script | | Fleet list |
| `SYNCALIBUR_DEBOUNCE_WAIT` | `5` | ✓ | Quiet seconds before a commit |
| `SYNCALIBUR_MAX_DEBOUNCE` | `60` | ✓ | Commit after this long anyway |
| `SYNCALIBUR_BURST_COOLDOWN` | `5` (manual: `0`) | ✓ | Seconds between commit and push |
| `SYNCALIBUR_PULL_INTERVAL` | `45` | ✓ | Seconds between fetches |
| `SYNCALIBUR_USE_FS_EVENTS` | `true` | | Use `inotifywait` or `fswatch` |
| `SYNCALIBUR_POLL_INTERVAL` | `3` | ✓ | Seconds between looks |
| `SYNCALIBUR_SEMANTIC_COMMITS` | `true` | ✓ | Conventional Commit messages |
| `SYNCALIBUR_COMMIT_STYLE` | `conventional` | ✓ | or `simple` |
| `SYNCALIBUR_SMART_STAGING` | `true` | ✓ | Separate commits per concern |
| `SYNCALIBUR_AUTO_TIDY` | `false` | ✓ | Squash unpushed commits before a push |
| `SYNCALIBUR_TIDY_THRESHOLD` | `3` | ✓ | From this many commits on (at least 2); also what `AUTO_PR="burst"` counts |
| `SYNCALIBUR_AUTO_PR` | `false` | ✓ | `true`, or `burst` (from the threshold on) |
| `SYNCALIBUR_AI_COMMIT` | `false` | | Commit messages by a local Ollama model |
| `SYNCALIBUR_OLLAMA_MODEL` | `qwen2.5-coder:1.5b` | | Its name |
| `SYNCALIBUR_COMMIT_TIMEOUT` | `300` | | Seconds for `git commit` with hooks; `0` = no limit |
| `SYNCALIBUR_SECRET_SHIELD` | `true` | | `false` turns off secret and syntax checks |
| `SYNCALIBUR_PROTECT_SYNTAX` | `true` | | Syntax check only |
| `SYNCALIBUR_DISABLE_SHIELDS` | `false` | | `true` = both off. `SYNCALIBUR_SHIELD=false` is an alias |
| `SYNCALIBUR_SENSITIVE_PATTERNS` | list | adds | Names that are never committed |
| `SYNCALIBUR_SYNC_BINARY` | `false` | | Sync files with null bytes |
| `SYNCALIBUR_BINARY_PATTERNS` | list | | Archives, programs, databases |
| `SYNCALIBUR_MAX_FILE_SIZE_MB` | `50` | smaller | Size limit in MiB; `0` = no limit |
| `SYNCALIBUR_ALERT_TERMINAL` | `true` | | Window on a failure |
| `SYNCALIBUR_ALERT_COOLDOWN` | `600` | | Seconds between windows |
| `SYNCALIBUR_TELEGRAM_BOT_TOKEN`, `SYNCALIBUR_TELEGRAM_CHAT_ID` | empty | | Telegram |
| `SYNCALIBUR_WEBHOOK_URL` | empty | | Discord, Slack or generic JSON |
| `SYNCALIBUR_WEBHOOK_EVENTS` | `failure,recovery,summary` | | also `success`, `all` |
| `SYNCALIBUR_WEBHOOK_ON_SUCCESS` | `false` | | Message for every push |
| `SYNCALIBUR_SELF_AUTO_UPDATE` | `true` | | Self-update |
| `SYNCALIBUR_SELF_CHECK_INTERVAL` | `120` | | Seconds, at least 15 |
| `SYNCALIBUR_AUTO_CREATE_REMOTE` | `false` | | Create a missing remote repository |
| `SYNCALIBUR_REPO_VISIBILITY` | `private` | | or `public` |
| `GITHUB_TOKEN`, `GH_TOKEN`, `GITLAB_TOKEN` | empty | | Login without `gh` or `glab` |
| `SYNCALIBUR_RETRY_BASE`, `SYNCALIBUR_RETRY_MAX` | `30`, `900` | | Pause after a failed push, doubling |
| `SYNCALIBUR_PUSH_TIMEOUT` | `120` | | Seconds for a push; `0` = no limit |
| `SYNCALIBUR_LOG_MAX_KB` | `1024` | | Log size |
| `SYNCALIBUR_SERVICE_NAME` | `syncalibur` | | Service name |

`SYNCALIBUR_REPO_DIR` and the `AUTO_SYNC_*` keys are old names that still work.

Only from the environment: `SYNCALIBUR_CONFIG` (config file), `SYNCALIBUR_PROBE_VETO_SECONDS` (300), `SYNCALIBUR_STALL_ALERT_SECONDS` (600), `SYNCALIBUR_COLOR_DEPTH`; for `install.sh`: `SYNCALIBUR_HOME`, `SYNCALIBUR_REPO_URL`.

## 11. Rules for changes

1. Go: standard library only, Go 1.22 language level, and it must build for macOS and Windows (`GOOS=windows go vet ./...`).
2. Bash: `syncalibur.sh` and `install.sh` must run with bash 3.2: no `mapfile`, `declare -A`, `${x,,}`, `local -n`, `wait -n`, `${arr[-1]}`, `&>>`. Empty arrays need `${arr[@]+"${arr[@]}"}`. Don't rely on `timeout`, `flock`, `jq`, GNU `stat`, `date -d` or `sed -i` without a fallback. Tests may use bash 4.3.
3. File names are bytes: use `-z` and NUL, never parse quoted names.
4. A new or changed config key goes into `CONFIG_KEYS`, `syncalibur.env.example` and section 10 together, and into `REPO_CONFIG_KEYS` only if it is harmless in the hands of anyone who can push.
5. A bug fix comes with a test that fails without it.
6. Texts for users: plain, short English that says what to do next.
7. No credentials in files, not even fake ones that look real: build them from parts in tests. No personal names, paths or private repository names.
