<div align="center">

<img src="assets/syncalibur-logo.png" alt="Syncalibur emblem" width="220" />

# Syncalibur

**Git autopilot, one way or both**  
*One-way push • Two-way sync • Conflicts stop before they touch a file • Secrets are held back • Undo*

[![Release](https://img.shields.io/github/v/release/YusufKaya00/Syncalibur?style=for-the-badge&logo=github&color=blue&label=Release)](https://github.com/YusufKaya00/Syncalibur/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/YusufKaya00/Syncalibur/ci.yml?branch=main&style=for-the-badge&label=CI)](https://github.com/YusufKaya00/Syncalibur/actions)
[![Platform](https://img.shields.io/badge/Platform-Linux%20%7C%20macOS%20%7C%20Windows%20(Git%20Bash)-0ea5e9?style=for-the-badge)](#requirements)
[![Sync](https://img.shields.io/badge/Sync-One--way%20%E2%86%92%20%7C%20Two--way%20%E2%87%84-e8b10f?style=for-the-badge)](#-choose-your-direction)
[![License](https://img.shields.io/badge/License-MIT-amber?style=for-the-badge)](LICENSE)

*Syncalibur commits and pushes your work a few seconds after you stop editing. Per repository you choose the direction: **one-way** only pushes, **two-way** also pulls what your other machines, servers or teammates pushed. Files that look like they contain passwords or keys are held back, and so is code that looks half-written; everything else keeps syncing.*

</div>

---

## ⚡ Quick Install

Install it and sync the repository you name:

```bash
curl -fsSL https://raw.githubusercontent.com/YusufKaya00/Syncalibur/main/install.sh | bash -s -- /path/to/your/repo
```

Without a path (`… | bash`) it syncs the git repository you are in. Outside of one it only installs the command, and you choose later:

```bash
syncalibur install /path/to/your/repo   # watch it now and after every reboot
```

Or from a clone:

```bash
git clone https://github.com/YusufKaya00/Syncalibur.git ~/Syncalibur
~/Syncalibur/syncalibur.sh install /path/to/your/repo
```

Then:

```bash
syncalibur status    # live dashboard; --static prints it once
syncalibur logs      # what it did
syncalibur pause     # stop syncing this repository for a while; 'resume' goes on
syncalibur doctor    # check the installation
```

- A folder that is not a git repository yet becomes one. Your home folder and `/` are refused.
- The service is for one repository; installing another one replaces it. For more than one, see [Several repositories](#several-repositories).
- In a container without systemd, cron or a desktop, nothing starts it after a restart. Run `syncalibur start` from your start script.
- Without a remote, commits stay on your computer. Add one with `git remote add origin <url>`.
- Updates: Syncalibur follows its own `main` branch. It builds and tries a new version before it switches over, and keeps the old one if that fails. `SYNCALIBUR_SELF_AUTO_UPDATE="false"` turns this off; then run the installer again to update. `syncalibur doctor` says why an update was not installed.
- `syncalibur uninstall` stops it and removes the service. Daemons started with `fleet start` keep running; stop them first with `syncalibur fleet stop`. Your repositories stay as they are. To remove the program too, delete `~/Syncalibur`, `~/.local/bin/syncalibur` and `~/.local/share/bash-completion/completions/syncalibur`.

### Requirements

| | |
| :--- | :--- |
| **git** | 2.40 or newer is best. Older versions work too, but two-way sync then uses ordinary rebases and merges when both sides have new commits. |
| **Go** | 1.22 or newer. The secret scan is written in Go and built on your machine. **Without it nothing is committed**, unless you turn the shields off. |
| **Bash** | The version that comes with Linux or macOS, or Git Bash on Windows. |
| *Optional* | `inotify-tools` (Linux) or `fswatch` (macOS) to react to a save at once; otherwise it looks every 3 seconds. `flock` for a safer single-instance check. `gh` or `glab` to open pull requests. `python3`, `node`, `ruby` and `php` for better syntax checks of these languages. |

---

## 🧭 Choose Your Direction

| | → One-way push | ⇄ Two-way sync |
| :--- | :--- | :--- |
| **What it does** | Commits and pushes. Takes nothing from the remote on its own. | Commits and pushes, and pulls new remote commits every 45 seconds. |
| **Good for** | One machine per repository, notes, backups, deploy mirrors | Laptop and server, home and office, a small team |
| **If the remote has new commits** | The push is refused and you get an alert. `syncalibur pull` takes them in once, and commits your saved edits first. | They are pulled and combined with yours. |
| **In a repository's `.syncalibur`** | `BIDIRECTIONAL=false` | `BIDIRECTIONAL=true` |
| **For all, in `syncalibur.env`** | `SYNCALIBUR_BIDIRECTIONAL="false"` | `SYNCALIBUR_BIDIRECTIONAL="true"` (default) |

In both directions a commit is made when nothing has changed for 5 seconds, and pushed after 5 more, so that several quick commits go out together. If you never stop writing, it happens once a minute. These times [can be changed](#configuration). Syncalibur never force-pushes.

### How two-way sync takes in remote commits

- **Only the remote has new commits:** your branch moves forward to them.
- **Both sides have new commits:** yours are put on top of the remote's. This is worked out before any file is touched. When that isn't safe, for example because your commits are on another remote already, one merge commit is made instead.
- **Both sides changed the same lines:** that is a conflict; see below.
- **A local file is in the way:** a file you have not committed is never overwritten. The pull waits and names the file.
- **Somebody force-pushed:** your branch follows, your own commits are kept, and the state from before stays in `refs/syncalibur/before-rewrite/`.

Git only sees what is saved to disk. Unsaved text in an editor is not synced.

### What happens on a conflict

Nothing in your files changes. You get an alert, your edits are still committed on your machine, and pushing and pulling wait until you decide:

```bash
syncalibur resolve            # shows the files both sides changed
syncalibur resolve --ours     # keep your version of these files
syncalibur resolve --theirs   # take the remote's version of these files
syncalibur resolve --both     # keep the lines of both, one after the other (good for notes and lists)
```

Changes in all other files are kept from both sides, and the version you don't take stays in the history. To combine them by hand, run `git merge origin/main`, edit the files, `git add` them, then `syncalibur resolve`. `syncalibur abort` cancels a merge or rebase that is in progress.

### Several remotes

Syncalibur pushes to one remote: the one called `all` if there is one, else `origin`. To push to several places, give `all` several push URLs:

```bash
git remote add all git@github.com:you/notes.git
git remote set-url --add --push all git@github.com:you/notes.git
git remote set-url --add --push all git@gitlab.com:you/notes.git
```

They are pushed one after another. If one is down or refuses, the others still get the commits, and it catches up later. Pulls come from `origin`.

---

## 🛡 What Is Held Back

A file that is held back stays on your disk and is not committed. All other files keep syncing. `syncalibur check` shows what would be held back and why.

| Held back | Examples | How to sync it anyway |
| :--- | :--- | :--- |
| **Sensitive names** | `.env`, `prod.env`, `*.pem`, `*.key`, `id_rsa*`, `credentials.json`, `*.tfstate`, `.npmrc`, `*.bak` | shields off; for names like `prod.env` and `*.bak` also `SYNCALIBUR_SENSITIVE_PATTERNS` |
| **Files with a password or key in them** | tokens of GitHub, AWS, OpenAI, Slack, Stripe and others, private keys, passwords in URLs, generated passwords, long random values | shields off |
| **Half-written code, conflict markers** | an open bracket or string, `<<<<<<<` | `SYNCALIBUR_PROTECT_SYNTAX="false"` for the syntax check, or shields off |
| **Images, PDFs and other binary files** | `*.png`, `*.jpg`, most `*.pdf` | `SYNCALIBUR_SYNC_BINARY="true"` |
| **Archives, programs, databases** | `*.zip`, `*.exe`, `*.sqlite` | `SYNCALIBUR_BINARY_PATTERNS` |
| **Files over 50 MiB** | | `SYNCALIBUR_MAX_FILE_SIZE_MB` |
| **Git repositories inside yours** | a cloned project in a subfolder | remove its `.git` folder, or make it a submodule |

**Images and other binary files are not synced by default.** If your notes contain pictures, set `SYNCALIBUR_SYNC_BINARY="true"` in `syncalibur.env` and run `syncalibur restart`.

A false alarm, or a test repository with dummy passwords?

```bash
syncalibur save --no-shield   # commit without the checks, this one time
syncalibur shield off         # no checks in this repository, on this machine
syncalibur shield on          # and back
```

Turning the shields off turns off the secret scan, the list of sensitive names and the syntax check.

- **The scan is a safety net, not a guarantee.** Short passwords, passwords made of words, and plain hex strings can get through. Keep secrets out of the repository, and use `.gitignore`.
- It looks at exactly what gets committed. If the scan can't run, nothing is committed.
- A key that the last commit of a file already has doesn't hold back later edits of that file. If a real one got out, replace it at its provider: taking it out of the file is not enough.
- If you move a file and its new name is held back, your other computers keep the old file.
- Templates such as `.env.example` pass, and so do documented example keys and placeholders.
- The syntax check knows Go, Python, JavaScript, TypeScript, JSX, Java, Kotlin, Scala, C, C++, C#, Rust, Swift, Ruby, PHP, Lua, shell scripts, SQL, CSS, JSON, YAML, Terraform and Dockerfiles. A file whose last committed version already fails the check is not held.

---

## 🛠 Everyday Use

### Save by hand

`syncalibur save` does one round right now: check, commit, pull (in two-way repositories) and push. It works with and without the daemon.

```bash
syncalibur save                      # writes the commit message itself
syncalibur save "feat: add login"    # your message, everything in one commit
syncalibur save --dry-run            # only show what would happen
```

It names every file that was held back. The exit code is 0 when everything else is committed and pushed, and 1 when nothing could be committed or the pull or push failed.

Without a message, changes are split into separate commits for docs, tests, CI and code, with messages such as `feat(auth): update ValidateToken() (+12/-3)`.

### Undo

```bash
syncalibur undo 2            # take the last 2 commits off the branch; your files stay as they are
syncalibur redo              # bring them back
syncalibur undo --revert     # take the last commit back with a new commit, also on your other machines
```

`undo` **pauses syncing**, so that the changes are not committed again at once; `syncalibur resume` turns it on again. Commits that are already pushed stay on the remote, and `resume` goes back to them. To take those back everywhere, use `undo --revert`.

Syncalibur remembers the last 50 commits it made; `syncalibur checkpoint` lists them.

### Autopilot or manual

In a team repository you may not want a push, and a CI run, after every pause:

```bash
syncalibur mode manual           # nothing in the background; 'syncalibur save' syncs
syncalibur mode autopilot        # commit and sync on its own (default)
syncalibur mode manual --local   # only on this machine
```

Without `--local` the mode is written to the repository's `.syncalibur`. That file is synced, so it changes your other machines too.

### Check your own commits

```bash
syncalibur hook install
```

This adds a git hook that runs the same check on every `git commit` and stops it if a staged file has a problem. It needs no daemon. A second hook suggests a commit message. A hook you have already is kept and runs first; `syncalibur hook uninstall` puts everything back.

### Pull requests

`syncalibur pr` pushes your commits to a branch and opens a pull request with `gh` or `glab`. When GitHub refuses a push because the branch is protected, Syncalibur does this by itself.

### Several repositories

```bash
syncalibur fleet scan ~/code                # add every git repository below a folder
syncalibur fleet add ~/notes --mode=manual  # add one
syncalibur fleet start                      # start a daemon for each of them
syncalibur fleet status                     # one table for all
```

Only the repository you gave to `syncalibur install` starts by itself after a reboot. Run `syncalibur fleet start` again for the others.

### Watch it work

`syncalibur status` opens a full-screen dashboard with the state and the log. Press `?` for the keys. The important ones: `s` sync, `p` pause, `b` pull, `d` doctor, `/` filter the log, `q` quit. Undo (`z`), abort (`a`) and shields off (`x`) ask for a second press. `syncalibur watch` is a smaller live list, and `watch --plain` prints plain lines.

`syncalibur prompt` prints a short status such as `[⚡✓ IN SYNC]`, `[⚡↑ QUEUED 2]` or `[⚡○ OFF]` for your shell prompt, and nothing in repositories Syncalibur doesn't manage:

```bash
PROMPT_COMMAND='SYNC="$(syncalibur prompt --format=raw)"'   # bash
PS1='\w $SYNC \$ '
```

When syncing fails, a terminal window opens with the details. For messages on your phone or in a chat, set up Telegram, Discord or Slack in `syncalibur.env` and try `syncalibur notify hello`. The same failure is reported once, then again after 6 hours, and you get one message when it is over.

---

## 📖 CLI Command Reference

A command is about the repository you are in, or the one you name: `syncalibur status ~/notes`. `install`, `uninstall` and, without a path, `start`, `stop` and `restart` are about the installed one.

```text
Save and sync:
  save | push [msg]         Commit what is safe to commit, pull, push
                              -m <msg>, --tidy (squash first), --no-shield (skip the checks once), --dry-run
  commit [msg]              Commit only, no push (same options, without --tidy)
  pull                      Get the remote's new commits, without overwriting your work
  sync                      Ask the running daemon to sync now
  pause | resume            Stop and restart auto-sync without stopping the daemon
  mode [autopilot|manual]   Show or set the mode (--local: only on this machine, --global: the default)

Check and protect:
  check                     What would be committed, and what is held back (exit code 2: syntax, 3: secrets)
  shield [on|off|status]    Secret and syntax checks of this repository
  hook [install|uninstall]  Run the same check on every 'git commit'

Go back:
  undo [N]                  Take the last N commits off this branch and pause auto-sync; your files stay as they are
  undo --revert [N]         Take the last N commits back with a new commit, also on the other machines
  redo [N|--list]           Bring undone commits back
  resolve                   Show conflicting files; keep --ours, --theirs (the remote's) or --both
  abort                     Cancel a merge or rebase that is in progress
  checkpoint [list|save]    List or create safety checkpoints
  tidy                      Squash the commits that are not pushed yet into one

Publish:
  pr [base] [--preview]     Push a branch and open a pull request
  release [bump]            Version, changelog and tag; bump: auto, major, minor, patch (--dry-run)

Look:
  status [--static]         Live dashboard (--static: print it once)
  watch [--plain]           Live list of pushes, pulls and conflicts
  logs                      Follow the log
  prompt                    Short status for a shell prompt (--format=zsh|bash|tmux|raw, --short)
  doctor                    Check the installation (exit code 1 when something is broken)
  alert [--test]            Show the last failure, or try the alert out
  notify [msg]              Send a test notification to Telegram or a webhook

Service:
  install [path]            Watch a repository and start with the system
  start | stop | restart    The daemon of the installed repository, or of [repo path]
  fleet <command>           Several repositories: status, add <path>, remove <path>, scan [dir], start, stop
  uninstall                 Stop and remove the service
  version                   Print the version
```

An unknown command does nothing and exits with 2.

---

## Configuration

Your settings are in `syncalibur.env` in the install folder (`~/Syncalibur`). It is made from [`syncalibur.env.example`](syncalibur.env.example), which explains every setting. Run `syncalibur restart` after a change. The ones people change most:

```bash
SYNCALIBUR_MODE="autopilot"           # or "manual"
SYNCALIBUR_BIDIRECTIONAL="true"       # two-way; "false" = one-way
SYNCALIBUR_PULL_INTERVAL=45           # two-way: seconds between looks at the remote
SYNCALIBUR_DEBOUNCE_WAIT=5            # commit after this many quiet seconds
SYNCALIBUR_BURST_COOLDOWN=5           # push this many seconds after the commit
SYNCALIBUR_SYNC_BINARY="false"        # "true" also syncs images, PDFs and other binary files
SYNCALIBUR_COMMIT_STYLE="conventional" # or "simple"
SYNCALIBUR_ALERT_TERMINAL="true"      # open a window when syncing fails
SYNCALIBUR_WEBHOOK_URL=""             # Discord, Slack or your own
```

A repository can have its own `.syncalibur` file, with the short names:

```bash
MODE=manual
BIDIRECTIONAL=false
PULL_INTERVAL=300
```

Everybody who can push can change this file. So it can set the mode, direction, times, remote name, commit style and automatic pull requests, but not the shields, tokens, webhooks or the creation of remotes. It can also hold back more than your own settings do: its `SENSITIVE_PATTERNS` are added to yours, and a smaller `MAX_FILE_SIZE_MB` counts.

---

## 🏛 Architecture

A bash script (`syncalibur.sh`) is the command and the daemon. It calls git, waits for file changes, and commits, pulls and pushes. A small Go program (`cmd/syncalibur-engine`, standard library only) scans for secrets and syntax errors, writes commit messages and draws the dashboards. It is built on your machine during the installation.

On a small Linux test machine, with a repository of a few files, the idle daemon used about 1% of one CPU core in a two-way repository, less in a one-way one, and 17 MB of memory. While nothing changes it starts no process, except for looking at the remote. An edit reached the remote after about 11 seconds, most of it the two waiting times above.

The log and all state are in the repository's `.git` folder (`syncalibur.*`), so they are never committed.

### How it's tested

- `go test ./...` covers the engine: secret and syntax scan, file lists, commit messages, dashboards, releases.
- The scripts in `tests/` run the real program in throwaway home folders with local remotes: `commit.sh` (what gets committed), `sync.sh` (pull, push, the daemon), `cli.sh` (each command), `lifecycle.sh` (start, stop, services, fleet), `install.sh` (the installer) and `e2e.sh` (two machines and one remote, with crashes and conflicts).
- They run on Linux. The CI also runs them on macOS, but a failure there doesn't block a change yet. Windows is supported, but the shell tests don't run there.

---

## 🤝 Contributing

Bug reports, ideas and pull requests are welcome; see the [Contributing Guidelines](CONTRIBUTING.md). Changes are listed in the [Changelog](CHANGELOG.md).

## 📜 License

[MIT](LICENSE). Copyright © 2026 Yusuf Kaya.
