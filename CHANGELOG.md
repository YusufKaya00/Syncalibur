# Changelog

All notable changes to **Syncalibur** are documented in this file.
The project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html) and follows [Conventional Commits](https://www.conventionalcommits.org/).

## [Unreleased]

### What you may notice after updating
- Images, most PDFs and other binary files are still not synced. `SYNCALIBUR_SYNC_BINARY="true"` now turns that on.
- Go is required: without the scan that is written in Go, nothing is committed, unless you run `syncalibur shield off`.
- A repository's `.syncalibur` can only set the mode, direction, times, remote name, commit style and pull requests, or hold back more than you do. Shields, tokens, webhooks and everything else belong in your own `syncalibur.env`.
- Exit codes mean something: 1 when a command failed or held everything back, 2 for an unknown command, `check` returns 2 or 3 for findings, `doctor` 1 for a failure.
- The shell prompt shows nothing in repositories Syncalibur doesn't manage, and `○ OFF` when the daemon is not running.
- Undo, abort and shields off in the dashboard need a second key press.
- A command is about the repository you are in, not always about the installed one.

### Data safety
- The installer no longer turns the home folder into a repository when you run it there, and never deletes an existing folder.
- Local files that are not committed, or not tracked by git, are never overwritten by a pull.
- A commit that you or another program makes while Syncalibur is pulling or writing its own commit is never lost or taken back.
- A full disk or a `.git` folder that can't be written is reported, instead of keeping a CPU core busy.
- After a crash, a power cut or a full disk in the middle of a pull, everything goes back to the state before it, file by file. Half-written files are no longer committed, and edits made since then stay.
- When you move a file and its new name is held back, the other computers keep the old file instead of losing it.
- `undo` can no longer be taken back by a daemon that was just about to commit.
- Locks of git commands that are still running, such as an open commit editor, are no longer removed.
- `tidy` can no longer drop commits of another machine, and `undo` handles commits that are already pushed.
- When the watched folder is missing, for example an unmounted drive, the daemon waits instead of syncing another folder.

### Syncing
- One file with a secret or a syntax error no longer stops the whole repository; only that file is held back.
- `syncalibur resolve` really solves a conflict: it shows the files, takes the version you choose, and pushes. `--both` keeps the lines of both, so no note is lost. If it fails on the way, everything goes back to the state before.
- Two-way sync works with git older than 2.38, where every divergence used to look like a conflict.
- A force-push on the remote is followed, and the old state is kept.
- With several push URLs, each is tracked on its own; one that is down or refuses doesn't hide, stop or delay the others.
- Writing without a break, two computers that push at the same moment, a clock that is set back, or one slow connection no longer hold up pulls and pushes.
- A computer that goes to sleep during a push, or a file saved during a pull, no longer raises an alert.
- A git repository inside yours is left out and named, instead of being committed as an empty link.
- Edits made during a commit, a push or a pause are no longer forgotten, and files with unusual names are synced.
- Remotes behind an SSH alias, a proxy or a local path no longer count as offline.

### Secret shield
- Exactly what was scanned gets committed. A file changed or staged in between can't slip through.
- Every file is scanned to the end, and many more kinds of tokens are recognised, also private keys in base64, generated passwords, and labels in Turkish.
- Far fewer false alarms: real parsers decide about syntax, and placeholders, hashes, identifiers, public keys and syntax newer than your interpreter pass.
- A token that the last commit of a file already has no longer holds back every later edit of it.
- The git hook stops bad commits (it never did before) and keeps the hooks you already have.

### Commands
- New: `undo --revert`, `mode --local`, `save --no-shield` for one run, `fleet add --mode` and `--remote`.
- `save` names every file it held back, and reports success only when it pushed.
- Unknown options and typos such as `mode manuel` are refused instead of doing something else.
- `start`, `stop` and `restart` also take the path of a repository.
- `status` says when a repository has no remote, instead of IN SYNC.
- `install` says when it replaces another repository, and `doctor` names repositories inside yours and updates that could not be installed.
- `resolve` takes submodules along, and `undo | head` finishes what it began.
- `AUTO_TIDY` works without setting a threshold: it squashes from 3 unpushed commits on.
- `release` pushes commit and tag together or takes both back, and moves the notes under "Unreleased" into the new version.

### Cockpit
- Prompt, dashboard, `watch` and the fleet table show the same, real state of the repository you are looking at.

### Install & service
- A crashed daemon is restarted, `stop` only signals Syncalibur's own processes, and `fleet start` works next to an installed service.
- A self-update builds and tries the new version first; when that fails, the old one keeps running.
- Each failure is reported once, then again after 6 hours, with one message when it is over. Credentials are masked in all messages.

### Performance
- While nothing changes, the daemon starts no process at all. Before, it was about 50 every three seconds.
- A file that git ignores and that changes all the time no longer keeps a CPU core busy.
- 2000 changed files are committed in about 5 seconds instead of 59, and the open dashboard uses about 1% of a CPU core instead of 10 to 17%.

### Tests
- New shell tests for commits, syncing, commands, services and the installer, and an end-to-end test with two machines.

## [v2.2.0] - 2026-10-20

### 🚀 Features
- **main**: update runRelease() (+10/-1) ([`86dfbcc`](https://github.com/YusufKaya00/Syncalibur/commit/86dfbcc))

### 🐛 Bug Fixes & Stability
- **main**: fix runRelease() (+4/-4) ([`f336c50`](https://github.com/YusufKaya00/Syncalibur/commit/f336c50))

### 📚 Tooling, Tests & Fleet
- **release**: update release.yml (+3/-0) ([`dadc4bd`](https://github.com/YusufKaya00/Syncalibur/commit/dadc4bd))


## [v2.1.0] - 2026-10-20

### 🚀 Features
- **main**: update runRelease() (+43/-1) ([`4cd5bfa`](https://github.com/YusufKaya00/Syncalibur/commit/4cd5bfa))
- **main**: update printVersion() (+8/-1) ([`c2a0a8a`](https://github.com/YusufKaya00/Syncalibur/commit/c2a0a8a))
- **syncalibur**: update syncalibur.sh (+2/-2) ([`0055b16`](https://github.com/YusufKaya00/Syncalibur/commit/0055b16))
- **syncalibur**: update syncalibur.sh (+2/-0) ([`26fe9d1`](https://github.com/YusufKaya00/Syncalibur/commit/26fe9d1))
- update logo.ansi, main.go (+5 more) (+429/-39) ([`3a84104`](https://github.com/YusufKaya00/Syncalibur/commit/3a84104))
- **20**: add 20 (+21/-0) ([`3f1db06`](https://github.com/YusufKaya00/Syncalibur/commit/3f1db06))
- **main**: update main.go (+24/-0) ([`fe3569d`](https://github.com/YusufKaya00/Syncalibur/commit/fe3569d))
- **main**: update runInteractiveTUI() (+1/-0) ([`fd92f9c`](https://github.com/YusufKaya00/Syncalibur/commit/fd92f9c))
- **main**: update runInteractiveTUI() (+23/-3) ([`0835365`](https://github.com/YusufKaya00/Syncalibur/commit/0835365))
- **main**: update renderLineANSI() (+8/-2) ([`b4b541d`](https://github.com/YusufKaya00/Syncalibur/commit/b4b541d))
- **logo_data**: add logo_data.go (+26/-0) ([`2af6911`](https://github.com/YusufKaya00/Syncalibur/commit/2af6911))
- add main() (+309/-5) ([`11ec779`](https://github.com/YusufKaya00/Syncalibur/commit/11ec779))

### 🐛 Bug Fixes & Stability
- **engine**: support cross-platform Windows terminal size and process check ([`1640872`](https://github.com/YusufKaya00/Syncalibur/commit/1640872))

### 📚 Tooling, Tests & Fleet
- **release**: add release.yml (+45/-0) ([`78e69bd`](https://github.com/YusufKaya00/Syncalibur/commit/78e69bd))
- **main_test**: update main_test.go (+1/-0) ([`6999445`](https://github.com/YusufKaya00/Syncalibur/commit/6999445))
- **logo**: remove logo.ansi (+0/-21) ([`b966615`](https://github.com/YusufKaya00/Syncalibur/commit/b966615))
- **main_test**: update TestPlanSmartStaging (+47/-0) ([`196e884`](https://github.com/YusufKaya00/Syncalibur/commit/196e884))
- **main_test**: update TestLoadLogoLines (+3/-2) ([`b089bd1`](https://github.com/YusufKaya00/Syncalibur/commit/b089bd1))
- **main_test**: update main_test.go (+0/-1) ([`6795ff7`](https://github.com/YusufKaya00/Syncalibur/commit/6795ff7))
- **main**: update validateFileSyntax() (+0/-14) ([`4109772`](https://github.com/YusufKaya00/Syncalibur/commit/4109772))
- **main**: update main.go (+20/-26) ([`3b131ee`](https://github.com/YusufKaya00/Syncalibur/commit/3b131ee))
- **ci**: update ci.yml (+1/-1) ([`89a8553`](https://github.com/YusufKaya00/Syncalibur/commit/89a8553))
- **20**: remove 20 (+0/-21) ([`3ff15f2`](https://github.com/YusufKaya00/Syncalibur/commit/3ff15f2))
- **CONTRIBUTING**: update CONTRIBUTING.md (+1/-1) ([`e9fb79f`](https://github.com/YusufKaya00/Syncalibur/commit/e9fb79f))
- **ci**: update ci.yml (+1/-1) ([`bb9e44d`](https://github.com/YusufKaya00/Syncalibur/commit/bb9e44d))
- **logo_data**: remove logo_data.go (+0/-26) ([`6ac5a48`](https://github.com/YusufKaya00/Syncalibur/commit/6ac5a48))
- **main_test**: update TestLoadLogoLines (+17/-1) ([`2ee33a8`](https://github.com/YusufKaya00/Syncalibur/commit/2ee33a8))
- **main**: update loadLogoLines() (+2/-25) ([`33eb136`](https://github.com/YusufKaya00/Syncalibur/commit/33eb136))

## [v2.0.0] - 2026-10-20

### 🚀 Major Architectural Breakthroughs
- **Compiled Go Native Core Engine (`bin/syncalibur`):** Migrated entire synchronization, AST parsing, and terminal rendering pipeline from legacy shell scripts to a compiled Go standard library binary (`cmd/syncalibur-engine/main.go`). Runs under its own compiled process name with zero external dependencies, ~0.0% idle CPU, and ~7 MB RAM.
- **Universal Multi-Language Syntax Hold:** Intelligent pre-flight syntax holding that prevents commits mid-typing if brackets, braces, quotes, or language statements are unclosed. Combines native compilers (`go/parser`, `node --check`, `py_compile`, `tsc`, `javac`, `bash -n`) with a custom Universal Lexical Balance Engine supporting 11+ languages (Go, Python, React JSX/TSX, TypeScript, Node.js, Java, Bash, Rust, C/C++, YAML, PHP).
- **Shannon Entropy Secret Shield:** Real-time mathematical entropy calculation ($H \ge 4.4$ bit/char) paired with high-confidence pattern scanning (AWS keys, GitHub PATs, OpenAI tokens, Slack webhooks, Private RSA/ECDSA keys). Automatically quarantines sensitive files out of Git staging without breaking uninterrupted workflow.
- **Concurrent Multi-Repository Fleet Supervisor:** Parallel discovery and supervision of multiple repositories (`syncalibur fleet scan`, `repos.list`) with status synchronization across all local projects.
- **Interactive Two-Pane Live TUI Cockpit (`syncalibur ui`):** Full-screen terminal dashboard built with raw terminal mode and alternate screen buffering. Features 24-bit TrueColor ANSI logo rendering, live commit sparkline, real-time daemon state, scrollable log viewport with Vim keys (`j`/`k`, `g`/`G`), and single-key actions (`p`, `s`, `b`, `t`, `d`, `q`).
- **Bidirectional Rebase Auto-Sync:** Automated remote tracking with `--rebase --autostash` safety. Instantly detects remote divergence, pulls cleanly on clean trees, and automatically aborts (`git rebase --abort`) if merge conflicts arise, alerting the user via terminal and webhook.
- **Automated SemVer & Release Engine (`syncalibur release`):** Native commit history analyzer parsing Conventional Commits, calculating SemVer bumps, generating formatted changelogs, creating annotated Git tags, and broadcasting to remotes.

---

### 🛡️ Shields & Safety Pre-flight (12 Commits)
- **Mathematical Entropy Analysis:** Implemented `calculateShannonEntropy()` to flag cryptographically random high-entropy strings and quarantine credentials (`calculateShannonEntropy()`, `detectSecretsInFile()`).
- **Lexical Balance Engine:** Implemented `bracketToken` stack parser that ignores string literals, regexes, and comments while validating nesting integrity (`checkLexicalBalance()`).
- **YAML & Helm Block Scalar Support:** Implemented dedicated `validateYAMLSyntax()` supporting block scalars (`|`, `>`), Jinja (`{% ... %}`), and Helm templates (`{{ ... }}`) without falsely treating CSS hex colors as comments.
- **Pre-flight Pipeline Integration:** Bound secrets scanning, syntax hold verification, and large-file filters into a non-blocking commit gate (`runPreflight()`, `validateFileSyntax()`).
- **AST Enclosing Symbol Detection:** Enclosing function and component detection for precise Semantic Conventional Commits (`detectEnclosingSymbol()`).

---

### ✨ Features & Enhancements (53 Commits)
- **Live TUI Cockpit & Emblem:** Side-by-side TrueColor sword emblem and live telemetry cockpit with dynamic viewport scrolling, terminal resize auto-detection (`TIOCGWINSZ`), and instant toggle (`[t]`).
- **TrueColor ANSI Graphics:** 24-bit TrueColor terminal graphic rendering of Syncalibur emblem directly in terminal output (`assets/syncalibur-logo.ansi`).
- **Fleet Orchestration:** Added `syncalibur fleet scan`, interactive fleet tables, and multi-repo process oversight (`cmd_fleet`).
- **Notifications & Webhooks:** Rich alerts dispatched to Telegram, Discord, Slack, and generic webhooks with test commands (`syncalibur notify`).
- **11-Point System Doctor:** Diagnostic command verifying Git identity, compiler health, watcher daemons, SSH connectivity, and push privileges (`syncalibur doctor`).
- **One-Liner Global Installer:** Self-contained global installer script linking into `~/.local/bin/syncalibur` (`install.sh`).

---

### 🐛 Bug Fixes & Hardening (5 Commits)
- **Installer & Symlink Resolution:** Fixed cross-platform symlinking and permission issues in global install script (`install.sh`).
- **Engine Process Signaling:** Corrected PID lockfile handling and clean subprocess termination on exit (`syncalibur.sh`).
- **Parser Robustness:** Fixed edge-case nil pointer panic in Go AST parser when scanning empty or malformed files (`main.go`).
- **Rebase Recovery:** Ensured clean working-tree recovery when aborting remote rebase conflicts (`syncalibur.sh`).
- **YAML Lexing:** Fixed CSS hex colors in Helm ConfigMap templates triggering false unclosed bracket syntax errors.

---

### 🛠️ Tooling, Testing & Documentation (33 Commits)
- **Unit Test Coverage:** Comprehensive test harness in `main_test.go` covering entropy formulas, lexical balance, bracket tokens, SemVer conventional commits, and syntax validations.
- **CI/CD Pipeline:** Added GitHub Actions automation for `shellcheck`, `bash -n`, `go vet`, and security hygiene verification (`.github/workflows/ci.yml`).
- **PR Governance:** Enforced branch protection, CODEOWNERS, structured PR templates, and auto-labelers (`.github/workflows/pr-governance.yml`).
- **Documentation:** Authored comprehensive architectural guides, Mermaid pipeline diagrams, Lucide glyph legends, and developer guidelines (`CONTRIBUTING.md`, `README.md`).

---

### 📦 Installation & Upgrade

```bash
# One-liner quick upgrade / install
curl -fsSL https://raw.githubusercontent.com/YusufKaya00/Syncalibur/main/install.sh | bash

# Verify installation & system doctor
syncalibur doctor

# Launch Live TUI Cockpit
syncalibur ui
```