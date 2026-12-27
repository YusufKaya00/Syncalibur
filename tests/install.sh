#!/usr/bin/env bash
# The installer: fresh installs, updates that fail, folders that must survive. See tests/sandbox.sh for options.
source "$(dirname "${BASH_SOURCE[0]}")/sandbox.sh"

# upstream: a repository with the current files, to install from
upstream() {
  U="${S}/upstream"
  mkdir -p "${U}"
  cp -Rp "${TEST_TMP}/app/syncalibur.sh" "${TEST_TMP}/app/syncalibur.env.example" "${TEST_TMP}/app/go.mod" "${TEST_TMP}/app/cmd" "${U}/"
  cp "${ROOT}/install.sh" "${ROOT}/.gitignore" "${U}/"
  git -C "${U}" init -q
  git -C "${U}" add -A
  git -C "${U}" commit -qm "feat: first"
  export SYNCALIBUR_REPO_URL="file://${U}"
  APP="${HOME}/Syncalibur"
}

# new_version <file> <line>: upstream gets a commit that appends a line
new_version() {
  echo "$2" >> "${U}/$1"
  git -C "${U}" add -A
  git -C "${U}" commit -qm "feat: next"
}

# As with curl | bash: the script comes from stdin
inst() { bash -s -- "$@" < "${ROOT}/install.sh"; }

without_go() {
  path_without go
  # The real go may also sit in a fallback folder that syncalibur.sh and install.sh append themselves
  sed -e 's#/usr/local/go/bin#/nonexistent#g' \
      -e 's#/opt/homebrew/bin#/nonexistent#g' \
      -e 's#/usr/local/bin#/nonexistent#g' \
      -e 's#/snap/bin#/nonexistent#g' "${ROOT}/install.sh" > "${S}/install.sh"
}

works() { "${APP}/syncalibur.sh" version >/dev/null 2>&1 && [[ -x "${APP}/bin/syncalibur" ]]; }
head_of() { git -C "${APP}" rev-parse HEAD; }

test_fresh_from_home() {
  upstream
  local out
  cd "${HOME}" || die cd
  out="$(inst 2>&1)" || die "installer failed: ${out}"
  expect "the home folder became a repository" test ! -e "${HOME}/.git"
  expect "next step" has "${out}" "syncalibur install /path/to/your/repo"
  expect "export line" has "${out}" 'export PATH="$HOME/.local/bin:$PATH"'
  expect "engine" works
  expect "command" test "$(readlink "${HOME}/.local/bin/syncalibur")" = "${APP}/syncalibur.sh"
  expect "a daemon runs" test "$(daemon_count)" -eq 0
  if out="$(inst "${HOME}" 2>&1)"; then die "home accepted as argument: ${out}"; fi
  expect "the home folder became a repository" test ! -e "${HOME}/.git"
  expect "temporary folders left" test -z "$(find "${HOME}" -maxdepth 1 -name '.syncalibur-install*')"
}

test_fresh_in_a_repository() {
  upstream; repo "${S}/notes"; mkdir "${S}/notes/sub"
  # On macOS the installer loads a LaunchAgent; make the stub start the daemon just like launchd does
  stub launchctl '[[ "$1" == load ]] && { SYNCALIBUR_BACKGROUND=1 nohup bash "$HOME/Syncalibur/syncalibur.sh" run >/dev/null 2>&1 & }; exit 0'
  cd "${S}/notes/sub" || die cd
  local out
  out="$(inst 2>&1)" || die "installer failed: ${out}"
  expect "not watching: ${out}" running "${S}/notes"
  # Running it again somewhere else is an update, not a change of repository
  repo "${S}/other"; cd "${S}/other" || die cd
  out="$(inst 2>&1)" || die "second run failed: ${out}"
  expect "switched to another repository" not running "${S}/other"
  expect "message" has "${out}" "Still syncing: ${S}/notes"
  # A folder with a space, by name
  repo "${S}/my notes"
  inst "${S}/my notes" >/dev/null 2>&1 || die "with an argument"
  expect "not watching the argument" running "${S}/my notes"
}

test_keeps_existing_folders() {
  upstream
  local out
  mkdir -p "${HOME}/Syncalibur"
  echo thesis > "${HOME}/Syncalibur/thesis.md"
  if out="$(inst 2>&1)"; then die "installed over a folder: ${out}"; fi
  expect "file lost" grep -q thesis "${HOME}/Syncalibur/thesis.md"
  expect "message" has "${out}" "nothing was touched"
  repo "${S}/tools"
  if SYNCALIBUR_HOME="${S}/tools" inst >/dev/null 2>&1; then die "installed into another repository"; fi
  expect "file lost" test -e "${S}/tools/README.md"
  expect "changed" test -z "$(git -C "${S}/tools" status --porcelain)"
}

test_clone_failure_is_visible() {
  export SYNCALIBUR_REPO_URL="file://${S}/nowhere"
  local out
  if out="$(inst 2>&1)"; then die "success without a download"; fi
  expect "git's message" has "${out}" "nowhere"
  expect "leftovers" test -z "$(find "${HOME}" -maxdepth 1 -iname '*syncalibur*')"
}

test_failed_updates_keep_the_old_version() {
  upstream
  inst >/dev/null 2>&1 || die install
  local out old
  old="$(head_of)"

  mv "${U}" "${S}/away"
  if out="$(inst 2>&1)"; then die "unreachable upstream not reported"; fi
  expect "message" has "${out}" "Kept the current version"
  mv "${S}/away" "${U}"

  # An edit in a file that changed upstream
  echo '# mine' >> "${APP}/syncalibur.sh"
  new_version syncalibur.sh '# theirs'
  if out="$(inst 2>&1)"; then die "conflicting edit not reported"; fi
  expect "message" has "${out}" "Kept the current version"
  expect "moved" test "$(head_of)" = "${old}"
  expect "edit lost" grep -q '# mine' "${APP}/syncalibur.sh"
  expect "conflict markers or a stash" test -z "$(git -C "${APP}" diff --name-only --diff-filter=U; git -C "${APP}" stash list)"

  # A local commit
  git -C "${APP}" commit -qam mine
  old="$(head_of)"
  if inst >/dev/null 2>&1; then die "diverged clone not reported"; fi
  expect "moved" test "$(head_of)" = "${old}"
  expect "no branch" test "$(git -C "${APP}" symbolic-ref --short HEAD)" = main
  expect "broken" works
}

test_update_that_does_not_build() {
  upstream
  inst >/dev/null 2>&1 || die install
  local out old engine
  old="$(head_of)"
  engine="$(cksum < "${APP}/bin/syncalibur")"
  new_version cmd/syncalibur-engine/zz.go 'broken('
  if out="$(inst 2>&1)"; then die "failed build not reported"; fi
  expect "compiler output" has "${out}" "zz.go"
  expect "message" has "${out}" "Went back"
  expect "still on the broken version" test "$(head_of)" = "${old}"
  expect "engine changed" test "$(cksum < "${APP}/bin/syncalibur")" = "${engine}"
  expect "broken" works

  rm "${U}/cmd/syncalibur-engine/zz.go"
  new_version syncalibur.sh '# fixed'
  out="$(inst 2>&1)" || die "the next update failed: ${out}"
  expect "not updated" grep -q '# fixed' "${APP}/syncalibur.sh"
}

test_without_go() {
  upstream
  without_go
  sed -e 's#/usr/local/go/bin#/nonexistent#g' \
      -e 's#/opt/homebrew/bin#/nonexistent#g' \
      -e 's#/usr/local/bin#/nonexistent#g' \
      -e 's#/snap/bin#/nonexistent#g' "${U}/syncalibur.sh" > "${U}/syncalibur.sh.tmp" \
    && mv -f "${U}/syncalibur.sh.tmp" "${U}/syncalibur.sh"
  git -C "${U}" commit -qam "test: no go"
  local out
  out="$(bash "${S}/install.sh" 2>&1)" || die "installer failed: ${out}"
  expect "message" has "${out}" "Go is not installed"
  expect "consequence" has "${out}" "holds all commits back"
  expect "hint" has "${out}" "go.dev/dl"
  expect "doctor" has "$("${APP}/syncalibur.sh" doctor 2>&1)" "Missing: no secret scan"
}

test_path_line() {
  upstream
  SHELL=/bin/zsh inst >/dev/null 2>&1 || die zsh
  expect "zsh" grep -q '\.local/bin' "${HOME}/.zshrc"
  SHELL=/bin/zsh inst >/dev/null 2>&1 || die zsh
  expect "added twice" test "$(grep -c 'export PATH' "${HOME}/.zshrc")" -eq 1
  local out
  out="$(SHELL=/usr/bin/fish inst 2>&1)" || die fish
  expect "fish" grep -q 'fish_add_path' "${HOME}/.config/fish/conf.d/syncalibur.fish"
  expect "fish export line" has "${out}" "fish_add_path"
  out="$(PATH="${HOME}/.local/bin:${PATH}" inst 2>&1)" || die bash
  expect "a needless hint" lacks "${out}" "This terminal doesn't know"
  expect "a needless .bashrc" test ! -e "${HOME}/.bashrc" -a ! -e "${HOME}/.bash_profile"
}

run_tests "${BASH_SOURCE[0]}" "$@"
