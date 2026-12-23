<div align="center">

<img src="assets/syncalibur-logo.png" alt="Syncalibur Emblem" width="220" />

# Syncalibur

**Git Autopilot, One Way or Both — Zero Data Loss**  
*One-Way Instant Push • Two-Way Sync • In-Memory Clash Shield • Shannon Entropy Secret Shield • AST Semantic Commits • Time Machine Rollback*

[![Release Version](https://img.shields.io/github/v/release/YusufKaya00/Syncalibur?style=for-the-badge&logo=github&color=blue&label=Release)](https://github.com/YusufKaya00/Syncalibur/releases)
[![GitHub Stars](https://img.shields.io/github/stars/YusufKaya00/Syncalibur?style=for-the-badge&logo=star&color=gold)](https://github.com/YusufKaya00/Syncalibur/stargazers)
[![CI Status](https://img.shields.io/github/actions/workflow/status/YusufKaya00/Syncalibur/ci.yml?branch=main&style=for-the-badge&label=CI%20Verify)](https://github.com/YusufKaya00/Syncalibur/actions)
[![Platform](https://img.shields.io/badge/Platform-Linux%20%7C%20macOS%20%7C%20Windows-0ea5e9?style=for-the-badge)](#cli-command-reference)
[![Engine](https://img.shields.io/badge/Core-Go%20Standard%20Library%20(0%20Deps)-00ADD8?style=for-the-badge&logo=go&logoColor=white)](#architecture)
[![Secret Shield](https://img.shields.io/badge/Secret%20Shield-Shannon%20Entropy%20(H%E2%89%A54.4)-10b981?style=for-the-badge)](#shannon-entropy-secret-shield)
[![Sync](https://img.shields.io/badge/Sync-One--way%20%E2%86%92%20%7C%20Two--way%20%E2%87%84-e8b10f?style=for-the-badge)](#-choose-your-direction)
[![License](https://img.shields.io/badge/License-MIT-amber?style=for-the-badge)](LICENSE)

*Syncalibur pushes your work the moment you pause typing. Pick the direction per repository: **one-way** for an instant push to the remote and nothing else, or **two-way** to also pull what your other machines (laptop, VPS, CI bot, teammate) pushed — fast-forwarding when it can, rebasing when it is provably clean, and aborting safely before touching a single file when it is not. Along the way it validates syntax across 22 languages, quarantines credentials with Shannon entropy, writes AST-aware Conventional Commits, and records a Time Machine checkpoint you can rewind in one keystroke.*

</div>

---

## ⚡ Quick Install (30 Seconds)

Install globally in one command:

```bash
curl -fsSL https://raw.githubusercontent.com/YusufKaya00/Syncalibur/main/install.sh | bash
```

Or install via standard Go tooling:

```bash
go install github.com/YusufKaya00/Syncalibur/cmd/syncalibur-engine@latest
```

Or clone and watch your repository:

```bash
git clone https://github.com/YusufKaya00/Syncalibur.git ~/Syncalibur
cd ~/Syncalibur
./syncalibur.sh install /path/to/your/project
```

Once installed, the global `syncalibur` CLI is accessible anywhere in your terminal.

---

## 🧭 Choose Your Direction

Each repository picks its own direction. Set it globally in `syncalibur.env` or per repository in the repo's `.syncalibur` file.

| | → One-way push | ⇄ Two-way sync |
| :--- | :--- | :--- |
| **What it does** | Commits on settle and pushes. Never fetches or rebases in the background. | Commits on settle, pushes, and pulls remote commits every `SYNCALIBUR_PULL_INTERVAL` seconds. |
| **Setting** | `SYNCALIBUR_BIDIRECTIONAL="false"` (`.syncalibur`: `BIDIRECTIONAL=false`) | `SYNCALIBUR_BIDIRECTIONAL="true"` (default) |
| **Best for** | One machine per repo, notes, deploy mirrors, backups | Laptop + server on the same repo, home + office |

### → One-way push

The local machine is the source of truth and the remote is a live mirror. Every settled edit goes through the Secret Shield and Syntax Gate, gets an AST-aware commit, and is pushed to every configured remote in parallel — nothing comes back in.

```bash
# syncalibur.env (all repos) — or BIDIRECTIONAL=false in a repo's .syncalibur
SYNCALIBUR_BIDIRECTIONAL="false"
```

Prefer no daemon at all? `syncalibur save [msg]` is a one-shot instant push: secret scan, syntax check, commit and push in one command.

If another machine pushes to the same branch, a one-way repo's next push is rejected instead of being rebased — switch that repo to two-way.

### ⇄ Two-way sync

Push-only tools break the moment you work from **two places**. Edit on your laptop, a VPS agent commits to the same repo, and the next push is rejected with `non-fast-forward` — or worse, a script force-pushes over the other machine's work.

Syncalibur runs a **pull loop beside the push loop**. Every `SYNCALIBUR_PULL_INTERVAL` seconds (default `45`), or instantly with `syncalibur pull` / `[b]` in the cockpit:

```text
                git fetch <remote> <branch>   (Offline Shield: skipped if the network is down)
                             │
             ┌───────────────┼──────────────────────────┐
             ▼               ▼                          ▼
      behind = 0      behind > 0, ahead = 0     behind > 0, ahead > 0
      (nothing new)   (remote moved only)       (both sides moved)
             │               │                          │
             ▼               ▼                          ▼
           idle        Fast-forward pull     In-memory Clash Shield
                                             git merge-tree --write-tree HEAD <upstream>
                                                        │
                                        ┌───────────────┴───────────────┐
                                        ▼                               ▼
                                 clean in memory                 conflict in memory
                                        │                               │
                                        ▼                               ▼
                            git rebase onto upstream       abort BEFORE touching disk
                            then multi-remote push         Telegram / webhook alert
```

What this guarantees:

- **Uncommitted work is committed first** (through the same Secret Shield and Syntax Gate) so a pull never overwrites an open editor buffer.
- **Conflicts are detected in memory.** `git merge-tree` simulates the merge without touching the index or working tree; a dirty rebase is never started.
- **No force-push, ever.** If both sides edited the same lines, Syncalibur stops, alerts you, and offers `syncalibur resolve [--ours|--theirs]` or `syncalibur abort`.
- **Works across machines.** Run one daemon on your laptop and one on a server against the same repo: each pulls the other's commits within a pull interval.

```bash
SYNCALIBUR_BIDIRECTIONAL="true"   # set to "false" for push-only behaviour
SYNCALIBUR_PULL_INTERVAL=45       # seconds between background fetches
```

---

## 🎯 Why Syncalibur? (Problems It Solves)

| The Problem | How Traditional Tools Fail | The Syncalibur Solution |
| :--- | :--- | :--- |
| **Lost Uncommitted Code** (OS crash, battery dies, IDE freezes) | Manual `git commit` is forgotten during deep work; simple auto-sync scripts commit broken, half-written syntax. | **Zero-Data-Loss Autopilot**: 5-second cognitive settle debounce, syntax balance verification, AST conventional commit, and instant multi-remote push. |
| **Credential Leakage** (`.env`, OpenAI keys, AWS secrets) | Blind `git add -A` scripts push API keys to public repositories within seconds. | **Shannon Entropy Secret Shield**: Mathematical entropy scanning ($H \ge 4.4\text{ bit/char}$) + signature detection quarantines secrets *before* staging. |
| **Fear of Losing Control** ("What did it just commit?") | Hard to undo without git reflog gymnastics, often destroying working tree state. | **Time Machine Checkpoints**: Type `syncalibur undo [N]` or press `[z]` in the live cockpit to safely rewind HEAD with soft reset (preserves all working tree edits). |
| **Commit History Pollution** | Naive scripts fill Git history with 500 spam commits like `update file.js (+1/-1)`. | **AST & Function-Aware Engine**: Inspects diffs to generate meaningful Conventional Commits (`feat(auth): update ValidateToken() (+12/-3)`). |
| **Two Machines, One Repo** (laptop + VPS, home + office) | Push-only scripts hit `non-fast-forward` and either stall or force-push over the other machine's commits. | **Bidirectional Sync**: periodic fetch, fast-forward or in-memory-verified rebase, safe abort + alert on real conflicts. |
| **Background Service Friction** | Some developers prefer working on-demand rather than running a background daemon. | **One-Shot Quicksave**: `syncalibur save [msg]` runs the full security scan, AST commit, and push in `<150ms`. |

---

## ⚖️ Why Syncalibur? (Engineering Comparison)

| Capability / Safety Guarantee | Naive Loop Script (`while true`) | `gitwatch` (bash inotify) | VS Code Auto-Save Plugin | Pre-Commit Hooks (Python) | Syncalibur Sentinel & Autopilot |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Remote → Local Pull** | ❌ Push only | ❌ Push only | ❌ None | ❌ None | ✅ **Fast-forward / Clean Rebase Every 45s** |
| **Conflict Pre-Check** | ❌ Breaks mid-rebase | ❌ None | ❌ None | ❌ None | ✅ **In-Memory `merge-tree` Clash Shield** |
| **Zero-Data-Loss Flight Recorder** | ❌ Blind timer | ⚠️ Instant (no debounce) | ❌ Disk only | ❌ Manual commit only | ✅ **5s Cognitive Quiescence Settle** |
| **Shannon Entropy Secret Shield** | ❌ None | ❌ None | ❌ None | ⚠️ Static regex only | ✅ **Mathematical ($H \ge 4.4$) + Signatures** |
| **Polyglot Syntax Hold Gate** | ❌ Pushes broken code | ❌ Commits broken code | ❌ None | ⚠️ Slow python startup | ✅ **Pre-flight Hold (22 Languages)** |
| **Commit Message Quality** | ❌ `update file.js` spam | ❌ Script timestamp | ❌ Naive generic text | ⚠️ Manual typing | ✅ **AST Function-Aware Semantic Commits** |
| **Time Machine Disaster Rollback** | ❌ Reflog hell | ❌ Reflog hell | ❌ None | ❌ None | ✅ **1-Key Soft Undo (`[z]` / `syncalibur undo`)** |
| **Staging Granularity** | ❌ Blind `git add -A` | ❌ Blind `git add -A` | ❌ All or nothing | ⚠️ Staged only | ✅ **Smart Staging by Concern (Docs/CI/K8s/Code)** |
| **DevOps Policy Inspection** | ❌ None | ❌ None | ❌ None | ⚠️ Requires plugin | ✅ **Native K8s Ports, Dockerfile, Terraform** |
| **Multi-Remote Parallel Push** | ❌ Sequential | ❌ Single remote | ❌ Single remote | ❌ None | ✅ **Concurrent Parallel Dispatch (GitHub+GitLab)** |
| **Resource Footprint** | ⚠️ High bash CPU | ⚠️ High bash CPU | ❌ 150MB+ Electron | ❌ Python interpreter delay | ✅ **~0.0% CPU • ~7MB RAM (Compiled Go)** |
| **External Dependencies** | ❌ Bash only | ❌ inotify-tools | ❌ VS Code / Node | ❌ Python + pip packages | ✅ **Pure Go Standard Library (0 Dependencies)** |

---

## 🖥 Terminal Preview (`syncalibur ui`)

Launch the calm, high-contrast cockpit anytime by running `syncalibur ui` (or `syncalibur status`):

<div align="center">
  <img src="assets/syncalibur-terminal.png" alt="Syncalibur Cockpit Preview" width="960" />
</div>

*Features embedded 24-bit TrueColor ANSI logo, live commit velocity sparkline (`▄··▄▆█▂`), telemetry metrics, and instant interactive hotkeys (`[q]` Quit, `[p]` Pause, `[z]` Undo, `[s]` Sync, `[b]` Pull, `[d]` Doctor).*

---

## 🛠 Core Capabilities

### 1. Zero-Data-Loss Autopilot
- Runs silently with near-zero CPU usage (`inotifywait` / `fswatch` native hybrid with polling fallback).
- Detects bursts of coding activity. Once you pause typing for 5 seconds (configurable settle window), it triggers a safe commit cycle.
- Automatically pushes to multiple configured Git remotes in parallel (e.g. GitHub + GitLab + Private Server).
- In two-way repos, pulls remote changes back in the same loop — see [Choose Your Direction](#-choose-your-direction).

### 2. Time Machine Local Checkpoints (`syncalibur undo`)
- Every auto-commit and manual save records a zero-cost timeline checkpoint ref (`refs/syncalibur/timeline/<epoch>`).
- Did you accidentally commit something you didn't want?
  ```bash
  syncalibur undo     # Reverts 1 commit safely
  syncalibur undo 3   # Reverts 3 commits
  syncalibur redo     # Re-applies the last undone checkpoint (redo --list to inspect)
  ```
- **Guaranteed non-destructive:** Uses `git reset --soft` so your working tree, open editor files, and uncommitted changes are **100% preserved**. A redo reference is always saved if you want to jump forward again.
- In the TUI cockpit, just press **`[z]`** for instant rollback.

### 3. One-Shot Quicksave (`syncalibur save`)
For developers who prefer on-demand saves without a continuous daemon:
```bash
syncalibur save                        # AST auto-generates commit message & pushes
syncalibur save "feat: add user login" # Custom message + secret scan + instant push
syncalibur save --dry-run              # Inspect what would be committed without pushing
```
Runs in `<150ms` using the compiled Go engine.

### 4. Shannon Entropy Secret Shield
Pre-flight security gate that intercepts secrets before `git add`:
- **Mathematical Entropy Analysis:** Computes Shannon entropy per string token:
  $$H(X) = -\sum_{i=1}^{n} P(x_i) \log_2 P(x_i)$$
  High-randomness strings ($H \ge 4.4\text{ bit/char}$) like private keys, hex tokens, and base64 hashes are quarantined immediately.
- **Quiet in Documentation:** In `.md`, `.rst` and `.txt` files, only the value of a credential assignment (`token: ...`, `API_KEY=...`, `| Password | ... |`, `Bearer ...`) is checked for entropy, so channel IDs, Drive IDs, and note paths do not raise false alarms. Pattern signatures still apply to these files.
- **Pattern Signatures:** Detects AWS keys (`AKIA...`), GitHub PATs (`ghp_...`), OpenAI keys (`sk-...`), Slack tokens, private keys (`-----BEGIN ... PRIVATE KEY-----`), and `.env` files.
- **Per-Repo Override:** Test repositories with dummy passwords can disable the shield with `syncalibur shield off` (stored in `.git/syncalibur.noshield`) and restore it with `syncalibur shield on`.
- **Selective Quarantine:** Quarantines sensitive files from staging using path exclusion rules while allowing clean source files to be committed.

```text
Modified Files ──► [Token Stream] ──► Calculate H(X) = -Σ P(x) log₂ P(x)
                                            │
                            ┌───────────────┴───────────────┐
                            ▼                               ▼
                    H < 4.4 (Normal Code)          H >= 4.4 (Cryptographic Secret)
                            │                               │
                            ▼                               ▼
                     Staged for Git               Quarantined from Git Index
                                                  Desktop & Webhook Alert Sent
```

### 5. Universal Syntax & Lexical Gate
Ensures broken syntax is never committed:
- Detects unclosed braces, brackets, quotes, template literals, and unresolved merge conflict markers (`<<<<<<<`, `=======`).
- Multi-language verification (22 languages): Go, Python, JavaScript, TypeScript, JSX/TSX, Java, JSON, YAML, Bash/Zsh, Ruby, PHP, Terraform/HCL, SQL, CSS/SCSS, C, C++, Rust, Kotlin, C#, Swift, Scala and Lua.
- Holds commits back until you finish typing the closing brace or statement, keeping Git history buildable.

### 6. Multi-Repository Fleet Management
Supervise all your local repositories from a single terminal:
```bash
syncalibur fleet scan ~/projects       # Auto-discovers all Git repositories
syncalibur fleet add ~/projects/my-api # Enrolls repository into fleet
syncalibur fleet status                # Tabular dashboard of all repos, unpushed counts & dirty files
syncalibur fleet start                 # Starts background autostart supervisor for all enrolled repos
```

### 7. 15ms Native Git Hook (`syncalibur hook install`)
Want protection even when running standard `git commit` in your shell?
```bash
syncalibur hook install
```
Installs a compiled sub-15ms `pre-commit` hook that executes the Go engine's Secret Shield and Syntax Gate on standard Git operations.

---

## 📖 CLI Command Reference

```text
Developer Ergonomics & Flight Recorder:
  syncalibur save [msg]             One-shot quicksave: secret scan + syntax check + AST commit + push
  syncalibur undo [N]               Time Machine: safely revert N commits via soft reset (preserves working tree)
  syncalibur redo [--list]          Re-apply an undone checkpoint (or list redo checkpoints)
  syncalibur push [msg]             Alias to 'save' (one-shot quicksave & multi-remote push)
  syncalibur commit [msg]           Local preflight check & commit (skips network push)
  syncalibur check | preflight      Run pre-push inspection (syntax hold, secret shield, diff, proposed msg)
  syncalibur checkpoint [list|save] List or create safety rollback checkpoints
  syncalibur release [mode]         Automated SemVer bump, CHANGELOG generation & Git release tag
  syncalibur version | -v           Print official release version & platform milestone
  syncalibur tidy                   Squash unpushed local micro-commits into 1 clean conventional commit
  syncalibur hook <install|status>  Install universal pre-commit & prepare-commit-msg Git hooks

Autonomous Daemon & Fleet Control:
  syncalibur install [path]         Configure OS auto-start, compile Go engine, link global CLI & start now
  syncalibur status [path] [--static] Launch interactive cockpit (or static dashboard; auto-detects current repo)
  syncalibur ui [path]              Launch interactive TrueColor cockpit & live log viewer
  syncalibur watch [path]           Live monitor: pushes, pulls and conflicts as they happen
  syncalibur mode [name]            Inspect or toggle operating architecture: autopilot | manual
  syncalibur logs                   Stream live colorized telemetry
  syncalibur fleet <subcmd>         Manage multi-repo fleet: status | add <path> | remove <path> | scan | start | stop
  syncalibur doctor                 Run 12-point system diagnostic health check
  syncalibur notify [msg]           Send an instant test notification to Telegram / Discord / Slack
  syncalibur pr [base|--preview]    Open a structured Pull Request using Syncalibur's PR Template
  syncalibur pull                   Trigger immediate bidirectional fetch, fast-forward or verified rebase
  syncalibur abort                  Cancel a stuck merge/rebase and restore the pre-sync state
  syncalibur resolve [--ours|--theirs]  Finish a conflicted sync by picking a side
  syncalibur shield <on|off|status> Toggle the Secret Shield for this repository
  syncalibur pause | resume         Pause or resume background auto-commits without stopping the service
  syncalibur alert [--test]         Display full status + Sync Failed diagnostic report
  syncalibur restart | stop | start Control background daemon lifecycle
  syncalibur uninstall              Stop Syncalibur and remove OS auto-start service
```

---

## 🛡️ Team Repositories & CI/CD Protection (Autopilot vs Manual)

A common concern with Git auto-sync tools is: *"Will this spam my team's CI/CD pipelines and burn our GitHub Actions quota?"*

Syncalibur eliminates this problem by allowing you to choose the exact automation persona **per-repository**:

| Repository Type | Typical Projects | Recommended Setting | Behavior |
| :--- | :--- | :--- | :--- |
| **Personal / Sandbox** | `k8sfundamentals`, notes, study labs | `syncalibur mode autopilot` | 5s cognitive settle debounce, continuous zero-data-loss streaming to remote. |
| **Team / Heavy CI Repos** | Corporate microservices, shared branches | `syncalibur mode manual` | Background auto-push is **disabled**. Daemon remains idle until you explicitly run `syncalibur save [msg]` or trigger sync via TUI `[s]`. |
| **Hook-Only Protection** | Any repository | `syncalibur hook install` | **Zero background daemon.** Protects standard `git commit` commands with sub-15ms compiled Shannon Secret Shield and syntax validation. |

To configure a repository for on-demand manual saves:
```bash
cd /path/to/team-project
syncalibur mode manual
```
Or configure your multi-repo fleet list (`repos.list`):
```text
/home/user/k8sfundamentals [mode=autopilot]
/home/user/corporate-api   [mode=manual]
```

---

## ⚙ Configuration (`syncalibur.env`)

Configure Syncalibur globally or per-repository (via `.syncalibur` in any repo root):

```bash
# Path to watch:
SYNCALIBUR_REPO_PATH="."

# Operating Mode: "autopilot" (continuous background stream) or "manual" (on-demand quicksave)
SYNCALIBUR_MODE="autopilot"

# Quiescent settle window (seconds) after typing stops before auto-committing:
SYNCALIBUR_BURST_COOLDOWN=5

# Bidirectional sync (fetches & safely rebases clean remote changes):
SYNCALIBUR_BIDIRECTIONAL="true"
SYNCALIBUR_PULL_INTERVAL=45

# AST Semantic Conventional Commits:
SYNCALIBUR_SEMANTIC_COMMITS="true"
SYNCALIBUR_COMMIT_STYLE="conventional"

# Optional local Ollama AI commit messages:
SYNCALIBUR_AI_COMMIT="false"
SYNCALIBUR_OLLAMA_MODEL="qwen2.5-coder:1.5b"

# Multi-Channel Alert Notifications (Telegram / Discord / Slack):
SYNCALIBUR_TELEGRAM_BOT_TOKEN=""
SYNCALIBUR_TELEGRAM_CHAT_ID=""
SYNCALIBUR_WEBHOOK_URL=""
```

---

## ✚ Diagnostic Doctor (`syncalibur doctor`)

Syncalibur includes a built-in 12-point diagnostic engine that audits your workstation environment:

```text
  ╭────────────────────────────────────────────────────────────────────────────────────────╮
  │  ✚  S Y N C A L I B U R   D O C T O R   —   1 2 - P O I N T   D I A G N O S T I C S  │
  ╰────────────────────────────────────────────────────────────────────────────────────────╯

    [✓] Go Native Engine           : Compiled & active (syncalibur)
    [✓] Filesystem Event Watcher   : Polling/inotify mode active
    [✓] Git Repository State       : git version 2.43.0 • Working tree unlocked
    [✓] Daemon Process             : Running (syncalibur)
    [✓] OS Auto-Start Service      : systemd / launchd registered
    [✓] Provider Authentication    : GitHub (gh+SSH) • GitLab (SSH)
    [✓] Push Destinations          : Verified reachable
    [✓] Self-Watching Updater      : Active (every 120s)
    [✓] Global CLI Command         : ~/.local/bin/syncalibur linked
    [✓] Telegram & Webhooks        : Diagnostic notification channels verified
    [✓] Syntax & Secret Shield     : Active (Shannon entropy & lexical balance verified clean)
    [✓] DevOps & GitOps Guard      : Active (Kubernetes ports, Dockerfile, Terraform verified)

  ────────────────────────────────────────────────────────────────────────────────────────
  Summary: 12 Passed  •  0 Warnings  •  0 Failures
```

---

## 🏛 Architecture

Syncalibur is engineered for maximum performance, security, and developer ergonomics:

```
Workstation File Changes
         │
         ▼
[Filesystem Event Watcher] (inotifywait / fswatch / stat polling)
         │
         ▼ (5s cognitive settle debounce)
[Preflight Security & Syntax Gate] (Compiled Go Core - Pure Standard Library)
   ├── 1. Shannon Entropy Secret Shield (H >= 4.4 bit/char quarantine)
   ├── 2. Universal Lexical Balance Gate (unclosed braces, conflict markers)
   └── 3. Static DevOps Manifest Inspection (ports, Dockerfile, ConfigMaps)
         │ (Clean)
         ▼
[AST & Function-Aware Conventional Commit]
   └── Inspects AST / diff hunks: "feat(auth): update ValidateToken() (+12/-3)"
         │
         ├──► Record Time Machine Ref (refs/syncalibur/timeline/<epoch>)
         │
         ▼
[Safe Multi-Remote Push Engine]  ◄──  [Bidirectional Pull Loop] (fetch → FF / merge-tree check → rebase | abort)
   ├── Push to GitHub (main)
   ├── Push to GitLab (main)
   └── Push to Self-Hosted Remote (main)
         │ (If Offline)
         └──► Offline Shield: Queue commits locally, flush on TCP reconnect
```

- **Zero External Dependencies:** Built with 100% Go standard library (`go/parser`, `go/ast`, `crypto/sha256`, `math`, `net`, `os/exec`).
- **Archive Notice:** The legacy 4-mode experimentation matrix (`developer`, `devops`, `pr`, `instant-push`) is preserved in the [`archive/multi-mode-system`](https://github.com/YusufKaya00/Syncalibur/tree/archive/multi-mode-system) branch for historical reference.

---

## 🤝 Contributing

Contributions, issues, and feature requests are welcome!
Please check the [Contributing Guidelines](CONTRIBUTING.md) and open a pull request.

---

## 📜 License

Licensed under the [MIT License](LICENSE). Copyright © 2026 Yusuf Kaya.
