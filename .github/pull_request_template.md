## What and why

<!-- What went wrong or was missing for the user, and what changes. Link the issue if there is one. -->

## Area

- [ ] Engine (`cmd/syncalibur-engine/`)
- [ ] Command and daemon (`syncalibur.sh`)
- [ ] Installer or workflows (`install.sh`, `.github/`)
- [ ] Documentation, examples or website

## Checked

<!-- Tick only what you ran. -->

- [ ] `bash -n syncalibur.sh install.sh`
- [ ] `shellcheck -S warning syncalibur.sh install.sh` shows no new warnings
- [ ] `go vet ./...` and `go test ./...`
- [ ] The scripts in `tests/` that cover this change: <!-- which ones -->
- [ ] A bug fix has a test that fails without it
- [ ] Shell code runs with bash 3.2 (macOS)
- [ ] New or changed config keys are in `CONFIG_KEYS`, `syncalibur.env.example` and `PROJECT_MEMORY.md`
- [ ] No `syncalibur.env`, `repos.list`, binaries, credentials or personal paths

## What users will notice

<!-- Changed defaults, messages or exit codes, or "nothing". -->
