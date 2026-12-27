# Contributing to Syncalibur

Thank you for helping! Installed copies follow `main` and update themselves, so whatever lands there reaches users within minutes. Changes therefore go through a pull request with one review and passing CI.

## Workflow

1. Fork the repository, or create a branch if you have write access:
   ```bash
   git checkout -b fix/what-it-fixes
   ```
2. Make your change. [PROJECT_MEMORY.md](PROJECT_MEMORY.md) explains how the code is organised.
3. Run the checks:
   ```bash
   bash -n syncalibur.sh install.sh
   shellcheck -S warning syncalibur.sh install.sh   # no new warnings
   go vet ./...
   go test ./...
   for t in commit cli sync lifecycle install e2e; do "tests/$t.sh" || break; done
   ```
   While you work, run only what you need: `tests/cli.sh --list` prints the test names, `tests/cli.sh pull` runs one. The scripts need Linux, bash 4.3 or newer, git and Go. They use throwaway home folders and local remotes, never your own repositories.
4. Push the branch and open a pull request:
   ```bash
   git push -u origin fix/what-it-fixes
   gh pr create
   ```

To try your copy by hand, keep it away from your real setup: set `HOME` to an empty folder, use a local bare repository as the remote, and set `SYNCALIBUR_SELF_AUTO_UPDATE=false`.

## Rules

- **Go:** standard library only. The code must also build for macOS and Windows: `GOOS=windows go vet ./...`.
- **Bash:** `syncalibur.sh` and `install.sh` have to run with bash 3.2, the version macOS ships. So no `mapfile`, `declare -A`, `${x,,}` or `wait -n`, and empty arrays are written as `${arr[@]+"${arr[@]}"}`. Tools such as `timeout`, `flock` or `jq` need a fallback.
- **Config keys:** a new or changed key goes into three places in the same commit: `CONFIG_KEYS` in `syncalibur.sh`, `syncalibur.env.example`, and the table in `PROJECT_MEMORY.md`.
- **Tests:** a bug fix comes with a test that fails without it.
- **Texts** the user sees are plain, short English and say what to do next.
- **Commits:** `type(scope): what`, for example `fix(pull): keep untracked files`. The release notes are made from these lines.

## Security and privacy

- Never commit your own `syncalibur.env`, `repos.list` or anything from `bin/`.
- No credentials in code or tests, not even invented ones that look real: build them from parts.
- No personal paths, machine names or private repository names.
- Found a way to lose data or to leak a secret? Say so in the title of the issue, and don't post real secrets.
