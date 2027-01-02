#!/usr/bin/env bash
# Tests of the commands a person types: every test gets its own clones, remote and HOME.
#
#   tests/cli.sh                 run everything (parallel)
#   tests/cli.sh <name>...       run only these tests
#   tests/cli.sh --list          list test names
#
#   CLI_JOBS=N  tests at once (default: CPU count)
#   CLI_KEEP=1  keep the sandboxes
#
# Needs bash >= 4.3, git (with git-daemon) and go. No network: remotes are `git daemon` on 127.0.0.1; ssh, gh, glab
# and curl are stubs.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SELF="${ROOT}/tests/$(basename "${BASH_SOURCE[0]}")"

die() {
  echo "    ✕ $*"
  [[ -n "${OUT:-}" ]] && printf '%s\n' "${OUT}" | head -n 40 | sed 's/^/    | /'
  exit 1
}
expect() { local what="$1"; shift; "$@" || die "${what}"; }
not() { ! "$@"; }

wait_for() {
  local end=$(( SECONDS + $1 )) what="$2"
  shift 2
  until "$@"; do
    (( SECONDS < end )) || die "timed out: ${what}"
    sleep 0.1
  done
}

# ------------------------------------------------------------------ sandbox

PIDS=()

setup() {
  S="${CLI_TMP}/${TEST}"
  mkdir -p "${S}/home/.local/bin" "${S}/tmp" "${S}/srv"
  export HOME="${S}/home" TMPDIR="${S}/tmp" XDG_CONFIG_HOME="${S}/home/.config" XDG_STATE_HOME="${S}/home/.state"
  export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 LC_ALL=C.UTF-8 TERM=dumb
  export SYNCALIBUR_FLEET_LIST="${S}/repos.list" SYNCALIBUR_ALERT_TERMINAL=false SYNCALIBUR_SELF_AUTO_UPDATE=false
  export SYNCALIBUR_CONFIG="${S}/main.env"
  unset DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS JOURNAL_STREAM GH_TOKEN GITHUB_TOKEN GITLAB_TOKEN "${!GIT_AUTHOR_@}" "${!GIT_COMMITTER_@}"
  git config --global user.name Tester
  git config --global user.email tester@example.invalid
  git config --global init.defaultBranch main
  git config --global pull.rebase false
  local stub
  for stub in ssh gh glab curl notify-send; do
    printf '#!/bin/sh\nexit 1\n' > "${HOME}/.local/bin/${stub}"
    chmod +x "${HOME}/.local/bin/${stub}"
  done
  # The way a real install puts it on PATH
  ln -s "${CLI_APP}/syncalibur.sh" "${HOME}/.local/bin/syncalibur"
  export PATH="${HOME}/.local/bin:${PATH}"

  R="${S}/srv/notes.git"
  git init -q --bare "${R}"
  net_up
  git clone -q "${URL}" "${S}/a" 2>/dev/null
  A="${S}/a" B="${S}/b"
  printf 'one\ntwo\nthree\n' > "${A}/story.txt"
  echo readme > "${A}/README.md"
  git -C "${A}" add -A
  git -C "${A}" commit -qm "docs: seed"
  git -C "${A}" push -q -u origin main 2>/dev/null
  git clone -q "${URL}" "${B}" 2>/dev/null
  cat > "${SYNCALIBUR_CONFIG}" <<CFG
SYNCALIBUR_REPO_PATH="${A}"
SYNCALIBUR_POLL_INTERVAL=1
SYNCALIBUR_DEBOUNCE_WAIT=1
SYNCALIBUR_BURST_COOLDOWN=1
SYNCALIBUR_PULL_INTERVAL=2
CFG
}

port_open() { (exec 3<> "/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

net_up() {
  local port pid
  for _ in {1..20}; do
    port=$(( 20000 + (RANDOM * 32768 + RANDOM) % 40000 ))
    port_open "${port}" && continue
    git daemon --reuseaddr --listen=127.0.0.1 --port="${port}" --base-path="${S}/srv" --export-all \
      --enable=receive-pack "${S}/srv" > "${S}/net.log" 2>&1 &
    pid=$!
    PIDS+=("${pid}")
    NET_PID="${pid}"
    for _ in {1..50}; do
      port_open "${port}" && break
      kill -0 "${pid}" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "${pid}" 2>/dev/null; then
      URL="git://127.0.0.1:${port}/notes.git"
      return 0
    fi
  done
  die "could not start git daemon"
}

kill_tree() {
  local pid="$1" child parent
  kill -STOP "${pid}" 2>/dev/null || return 0
  while read -r child parent; do
    [[ "${parent}" == "${pid}" ]] && kill_tree "${child}"
  done < <(ps -A -o pid=,ppid=)
  kill -KILL "${pid}" 2>/dev/null
}

teardown() {
  local rc=$? pid
  trap - EXIT
  exec 2>/dev/null
  # A daemon that the CLI (re)started on its own is not in PIDS
  for pid in "${PIDS[@]}" $(cat "${S}"/*/.git/syncalibur.pid); do kill_tree "${pid}"; done
  exit "${rc}"
}

# sy <dir> <args...>: runs the CLI in that folder; sets OUT and RC
sy() {
  local dir="$1"
  shift
  RC=0
  OUT="$(cd "${dir}" && syncalibur "$@" 2>&1 < /dev/null)" || RC=$?
}
ok() { sy "$@"; (( RC == 0 )) || die "'${*:2}' failed with ${RC}"; }
fails() { # fails <rc> <dir> <args...>
  local want="$1"
  shift
  sy "$@"
  (( RC == want )) || die "'${*:2}' returned ${RC}, expected ${want}"
}
says() { grep -qiF -- "$1" <<< "${OUT}" || die "the output does not mention '$1'"; }
silent_on() { ! grep -qiF -- "$1" <<< "${OUT}" || die "the output mentions '$1'"; }

daemon() {
  (cd "$1" && SYNCALIBUR_REPO_PATH="$1" exec syncalibur run) > "${S}/daemon.out" 2>&1 < /dev/null &
  PIDS+=("$!")
  wait_for 20 "the daemon to start" grep -qs "Poll: " "$1/.git/syncalibur.log"
}

head_of() { git -C "$1" rev-parse -q --verify "${2:-HEAD}" 2>/dev/null; }
at() { [[ "$(head_of "$1")" == "$2" ]] || die "$1 is at $(git -C "$1" log -1 --oneline), expected ${2:0:7}: ${3:-}"; }
remote_has() { git -C "${R}" cat-file -e "main:$1" 2>/dev/null; }
remote_is() { [[ "$(git -C "${R}" show "main:$1" 2>/dev/null)" == "$2" ]]; }
clean() { [[ -z "$(git -C "$1" status --porcelain 2>&1)" ]]; }
in_head() { git -C "$1" cat-file -e "HEAD:$2" 2>/dev/null; }
in_sync() { [[ "$(head_of "$1")" == "$(head_of "${R}" refs/heads/main)" ]]; }

commit() { # commit <repo> <file> <text> [message]
  mkdir -p "$(dirname "$1/$2")"
  printf '%s\n' "$3" > "$1/$2"
  git -C "$1" add -A -- "$2"
  git -C "$1" commit -qm "${4:-change $2}"
}
push() { git -C "$1" push -q origin HEAD 2>/dev/null || die "test setup: push failed"; }

secret() { printf 'aws_access_key_id = %s\n' "AKIA""Q7RT2MXWN4LZ9KVB"; }

# a and b both changed line 2 of story.txt, and each added a file of its own. a's version is on the remote.
diverge() {
  commit "${A}" from-a.txt a
  commit "${A}" story.txt $'one\nfrom a\nthree'
  push "${A}"
  commit "${B}" from-b.txt b
  commit "${B}" story.txt $'one\nfrom b\nthree'
}

# ------------------------------------------------------------------ which repository

test_repo_you_are_in() {
  git -C "${B}" switch -qc feature
  echo x > "${B}/x.txt"
  local before
  before="$(head_of "${A}")"
  ok "${B}" save "from b"
  [[ "$(head_of "${R}" refs/heads/feature)" == "$(head_of "${B}")" ]] || die "'feature' was not pushed"
  at "${A}" "${before}" "the configured repository was touched"
}

test_repo_path_argument() {
  echo x > "${B}/x.txt"
  ok "${A}" save "${B}" "with a path"
  expect "x.txt not pushed" remote_has x.txt
  [[ "$(git -C "${B}" log -1 --format=%s)" == "with a path" ]] || die "wrong message"
  mkdir "${A}/3" "${A}/notes"
  echo n > "${A}/notes/n.txt"
  ok "${A}" save notes
  [[ "$(git -C "${A}" log -1 --no-merges --format=%s)" == notes ]] || die "'save notes' did not use the message"
}

test_repo_never_falls_back() {
  local before
  before="$(git -C "${A}" status --porcelain; head_of "${A}")"
  echo dirty > "${A}/dirty.txt"
  fails 2 "${B}/.git" save
  fails 2 "${R}" save
  git -C "${A}" cat-file -e HEAD:dirty.txt 2>/dev/null && die "the configured repository was committed instead"
  [[ -n "${before}" ]] || die "setup"
}

test_repo_git_dir_in_environment() {
  echo x > "${B}/x.txt"
  export GIT_DIR="${A}/.git"
  fails 2 "${B}" save
  GIT_DIR="${B}/.git"
  ok "${B}" save "same repo"
  unset GIT_DIR
  expect "not pushed" remote_has x.txt
}

test_help_changes_nothing() {
  echo x > "${A}/x.txt"
  local cmd before
  before="$(git -C "${A}" for-each-ref; git -C "${R}" for-each-ref; ls "${A}/.git"; git -C "${A}" status --porcelain)"
  for cmd in save push commit check shield undo redo prompt checkpoint release tidy mode hook pr pull sync pause resume abort resolve watch; do
    ok "${A}" "${cmd}" --help
    says "Usage:"
  done
  [[ "${before}" == "$(git -C "${A}" for-each-ref; git -C "${R}" for-each-ref; ls "${A}/.git"; git -C "${A}" status --porcelain)" ]] \
    || die "--help changed something"
}

test_unknown_options_are_errors() {
  echo x > "${A}/x.txt"
  local before args
  before="$(head_of "${A}")"
  for args in "save --frobnicate" "push -x" "commit --tydi" "commit --tidy" "save -m" "check --frob" "check nope" "shield maybe" "undo abc" \
    "undo 0" "undo 1 2" "redo 0" "redo x" "checkpoint nope" "release minro" "tidy --now" "mode manuel" "mode next" "hook instal" "pr --draft" \
    "pull now" "sync nope" "pause nope" "resume nope" "abort nope" "resolve --mine" "resolve --ours --theirs" "watch nope" "nonsense"; do
    # shellcheck disable=SC2086
    fails 2 "${A}" ${args}
  done
  at "${A}" "${before}"
  expect "sync was paused" not test -e "${A}/.git/syncalibur.pause"
  expect ".syncalibur was written" not test -e "${A}/.syncalibur"
}

# ------------------------------------------------------------------ save, commit

test_save_message() {
  echo 1 > "${A}/1.txt"
  ok "${A}" save -m "first message"
  [[ "$(git -C "${A}" log -1 --format=%s)" == "first message" ]] || die "-m was not understood"
  echo 2 > "${A}/2.txt"
  ok "${A}" save two words
  [[ "$(git -C "${A}" log -1 --format=%s)" == "two words" ]] || die "words were not joined"
  echo 3 > "${A}/3.txt"
  ok "${A}" save "- a list item"
  [[ "$(git -C "${A}" log -1 --format=%s)" == "- a list item" ]] || die "a message starting with - was refused"
  echo 4 > "${A}/4.txt"
  ok "${A}" save -- --tidy
  [[ "$(git -C "${A}" log -1 --format=%s)" == "--tidy" ]] || die "-- was ignored"
  expect "not in sync" in_sync "${A}"
}

test_save_deletion() {
  rm "${A}/README.md"
  mv "${A}/story.txt" "${A}/tale.txt"
  ok "${A}" save "remove and rename"
  expect "the deletion was left out" clean "${A}"
  expect "README.md is still on the remote" not remote_has README.md
  expect "story.txt is still on the remote" not remote_has story.txt
  expect "tale.txt is not on the remote" remote_has tale.txt
  [[ "$(git -C "${A}" log -1 --format=%s)" == "remove and rename" ]] || die "wrong message"
}

test_save_staged_then_deleted_secret() {
  secret > "${A}/k.txt"
  git -C "${A}" add k.txt
  rm "${A}/k.txt"
  echo x > "${A}/o.md"
  ok "${A}" save wip
  [[ -z "$(git -C "${A}" log --all --format=%h -- k.txt)" ]] || die "the staged secret was committed"
  expect "o.md not pushed" remote_has o.md
}

test_save_holds_back_blocked_files() {
  printf 'PK' > "${A}/x.zip"
  git -C "${A}" add x.zip
  echo fine > "${A}/fine.txt"
  ok "${A}" save note
  expect "fine.txt not pushed" remote_has fine.txt
  expect "x.zip was committed" not in_head "${A}" x.zip
  says "1 file(s) held back"
  says "x.zip"
  fails 1 "${A}" save again
  says "held back"
  fails 1 "${A}" commit again
  expect "x.zip was committed" not in_head "${A}" x.zip
}

test_save_holds_back_custom_pattern() {
  echo 'SYNCALIBUR_SENSITIVE_PATTERNS="*.private"' >> "${SYNCALIBUR_CONFIG}"
  echo p > "${A}/my.private"
  echo o > "${A}/open.txt"
  ok "${A}" commit "x"
  expect "my.private was committed" not in_head "${A}" my.private
  expect "open.txt was not committed" in_head "${A}" open.txt
  says "my.private"
}

test_save_holds_back_secret() {
  secret > "${A}/conf.txt"
  echo fine > "${A}/fine.txt"
  ok "${A}" save note
  expect "the secret was pushed" not remote_has conf.txt
  expect "fine.txt not pushed" remote_has fine.txt
  says "conf.txt"
  grep -q '^BLOCKED_SHIELD|' "${A}/.git/syncalibur.push_state" || die "push_state: $(cat "${A}/.git/syncalibur.push_state")"
}

test_save_failed_commit() {
  printf '#!/bin/sh\nexit 1\n' > "${A}/.git/hooks/pre-commit"
  chmod +x "${A}/.git/hooks/pre-commit"
  echo x > "${A}/x.txt"
  fails 1 "${A}" save hooked
  silent_on "in sync"
  fails 1 "${A}" commit hooked
  silent_on "✓ Committed"
}

test_save_no_shield() {
  secret > "${A}/conf.txt"
  ok "${A}" hook install
  ok "${A}" save --no-shield "on purpose"
  expect "the file was held back" remote_has conf.txt
  expect "the shield stayed off" not test -e "${A}/.git/syncalibur.noshield"
}

test_save_without_remote() {
  git -C "${A}" remote remove origin
  echo x > "${A}/x.txt"
  fails 1 "${A}" save x
  says "no remote"
  expect "not committed" in_head "${A}" x.txt
}

test_save_in_a_synced_subfolder() {
  mkdir "${A}/notes"
  echo n > "${A}/notes/n.txt"
  echo x > "${A}/outside.txt"
  export SYNCALIBUR_REPO_PATH="${A}/notes"
  ok "${A}/notes" save
  expect "notes/n.txt not pushed" remote_has notes/n.txt
  ok "${A}/notes" save
  says "Nothing new in 'notes'"
  silent_on "tree clean"
}

test_save_push_rejected() {
  printf '#!/bin/sh\necho no thanks >&2\nexit 1\n' > "${R}/hooks/pre-receive"
  chmod +x "${R}/hooks/pre-receive"
  echo x > "${A}/x.txt"
  fails 1 "${A}" save x
  silent_on "PUSH SUCCESS"
}

test_save_combines_with_remote() {
  commit "${A}" other.txt a
  push "${A}"
  echo b > "${B}/mine.txt"
  ok "${B}" save mine
  expect "not in sync" in_sync "${B}"
  expect "a's file is gone" remote_has other.txt
}

test_save_conflict_points_to_resolve() {
  diverge
  fails 1 "${B}" save
  says "syncalibur resolve"
}

test_commit_does_not_push() {
  echo x > "${A}/x.txt"
  ok "${A}" commit "only here"
  expect "not committed" in_head "${A}" x.txt
  expect "pushed" not remote_has x.txt
  ok "${A}" commit
  says "No changes"
}

test_dry_run() {
  echo x > "${A}/x.txt"
  local before
  before="$(head_of "${A}")"
  ok "${A}" save --dry-run
  ok "${A}" commit --dry-run
  at "${A}" "${before}"
  secret > "${A}/conf.txt"
  fails 3 "${A}" save --dry-run
}

# ------------------------------------------------------------------ check, hook

test_check_exit_codes() {
  ok "${A}" check
  echo 'x = (' > "${A}/bad.py"
  fails 2 "${A}" check
  silent_on "Ready to sync"
  secret > "${A}/conf.txt"
  fails 3 "${A}" check
  silent_on "Ready to sync"
}

test_check_behind() {
  commit "${A}" 1.txt 1
  commit "${A}" 2.txt 2
  push "${A}"
  git -C "${B}" fetch -q
  commit "${B}" 3.txt 3
  ok "${B}" check
  says "Behind: 2 | Ahead: 1"
}

test_hook_blocks_what_is_staged() {
  ok "${A}" hook install
  local before
  before="$(head_of "${A}")"
  secret > "${A}/deploy.conf"
  git -C "${A}" add deploy.conf
  OUT="$(git -C "${A}" commit -m oops 2>&1)" && die "the secret was committed"
  at "${A}" "${before}"
  git -C "${A}" rm -q --cached deploy.conf
  echo 'x = (' > "${A}/bad.py"
  git -C "${A}" add bad.py
  OUT="$(git -C "${A}" commit -m oops 2>&1)" && die "the broken file was committed"
  git -C "${A}" rm -q --cached bad.py
  # Neither of them is part of this one
  echo fine > "${A}/fine.txt"
  git -C "${A}" add fine.txt
  OUT="$(git -C "${A}" commit -m fine 2>&1)" || die "a clean commit was stopped"
  secret > "${A}/fine.txt"
  OUT="$(git -C "${A}" commit -m "with -a" fine.txt 2>&1)" && die "a secret in 'git commit <file>' was missed"
  return 0
}

# Needs the engine to scan the index, not the files
test_hook_reads_the_index() {
  ok "${A}" hook install
  secret > "${A}/k.txt"
  git -C "${A}" add k.txt
  echo harmless > "${A}/k.txt"
  OUT="$(git -C "${A}" commit -m oops 2>&1)" && die "the staged secret was committed"
  git -C "${A}" add k.txt
  secret > "${A}/k.txt"
  OUT="$(git -C "${A}" commit -m fine 2>&1)" || die "stopped because of a change that is not staged"
}

test_hook_custom_pattern() {
  echo 'SYNCALIBUR_SENSITIVE_PATTERNS="*.private"' >> "${SYNCALIBUR_CONFIG}"
  ok "${A}" hook install
  echo p > "${A}/my.private"
  git -C "${A}" add my.private
  OUT="$(git -C "${A}" commit -m oops 2>&1)" && die "my.private was committed"
  says "my.private"
}

test_hook_in_worktree() {
  git -C "${A}" worktree add -q "${S}/wt" -b side
  ok "${S}/wt" hook install
  secret > "${S}/wt/deploy.conf"
  git -C "${S}/wt" add deploy.conf
  OUT="$(git -C "${S}/wt" commit -m oops 2>&1)" && die "the secret was committed"
  echo x > "${A}/x.txt"
  git -C "${A}" add x.txt
  OUT="$(git -C "${A}" commit -m fine 2>&1)" || die "a clean commit was stopped"
}

test_hook_keeps_existing() {
  local hook="${A}/.git/hooks/pre-commit" own
  own=$'#!/bin/sh\ntouch ran-mine\n'
  printf '%s' "${own}" > "${hook}"
  chmod +x "${hook}"
  ok "${A}" hook install
  ok "${A}" hook install
  echo x > "${A}/x.txt"
  git -C "${A}" add x.txt
  OUT="$(git -C "${A}" commit -m x 2>&1)" || die "commit failed"
  expect "the existing hook did not run" test -e "${A}/ran-mine"
  ok "${A}" hook uninstall
  [[ "$(cat "${hook}")" == "${own%$'\n'}" && -x "${hook}" ]] || die "the existing hook was not restored"
  ok "${A}" hook uninstall
  [[ -e "${hook}" ]] || die "uninstall removed a hook that is not ours"
  # A failing one still stops the commit
  printf '#!/bin/sh\nexit 1\n' > "${hook}"
  ok "${A}" hook install
  echo y > "${A}/y.txt"
  git -C "${A}" add y.txt
  OUT="$(git -C "${A}" commit -m y 2>&1)" && die "the existing hook's failure was ignored"
  return 0
}

test_hook_upgrades_old_version() {
  local hook="${A}/.git/hooks/pre-commit"
  printf '%s\n' '#!/usr/bin/env bash' '# --- BEGIN SYNCALIBUR PRE-COMMIT HOOK ---' 'syncalibur check || exit 1' \
    '# --- END SYNCALIBUR PRE-COMMIT HOOK ---' 'touch my-own-line' > "${hook}"
  chmod +x "${hook}"
  ok "${A}" hook status
  says "old version"
  ok "${A}" hook install
  grep -q -- '--staged' "${hook}" || die "not upgraded"
  echo x > "${A}/x.txt"
  git -C "${A}" add x.txt
  OUT="$(git -C "${A}" commit -m x 2>&1)" || die "commit failed"
  expect "the line added by the user was lost" test -e "${A}/my-own-line"
  ok "${A}" hook uninstall
  grep -q 'my-own-line' "${hook}" || die "uninstall lost the user's line"
  grep -q SYNCALIBUR "${hook}" && die "uninstall left our part"
  return 0
}

test_hook_shared_folder() {
  mkdir "${S}/shared"
  printf '#!/bin/sh\necho company\n' > "${S}/shared/pre-commit"
  git config --global core.hooksPath "${S}/shared"
  fails 1 "${A}" hook install
  fails 1 "${A}" hook uninstall
  grep -q company "${S}/shared/pre-commit" || die "the shared hook was changed"
  ok "${A}" hook install --force
  grep -q company "${S}/shared/pre-commit.pre-syncalibur" || die "the shared hook was lost"
}

test_hook_without_syncalibur() {
  cp -R "${CLI_APP}" "${S}/app"
  rm "${HOME}/.local/bin/syncalibur"
  (cd "${A}" && bash "${S}/app/syncalibur.sh" hook install) > /dev/null || die "install failed"
  rm -rf "${S}/app"
  echo x > "${A}/x.txt"
  git -C "${A}" add x.txt
  OUT="$(git -C "${A}" commit -m x 2>&1)" || die "the commit was stopped"
  says "NOT checked"
}

test_hook_commit_message() {
  ok "${A}" hook install
  echo x > "${A}/x.txt"
  git -C "${A}" add x.txt
  # The editor sees git's own text below the suggestion
  OUT="$(GIT_EDITOR="cp \"\$1\" '${S}/seen'; :" git -C "${A}" commit 2>&1)" || die "commit failed"
  grep -q '^# Please enter' "${S}/seen" || die "git's template is gone: $(cat "${S}/seen")"
  OUT="$(git -C "${A}" log -1 --format=%B)"
  silent_on "syncalibur"
  (( $(sed '/^$/d' <<< "${OUT}" | wc -l) == 1 )) && [[ "${OUT}" == *:* ]] || die "not a one-line message"
  echo y > "${A}/y.txt"
  git -C "${A}" add y.txt
  git -C "${A}" commit -qm "mine" 2>/dev/null
  [[ "$(git -C "${A}" log -1 --format=%B)" == mine ]] || die "-m was overruled"
  ok "${A}" commit-msg
}

# ------------------------------------------------------------------ resolve, abort

resolved() { # resolved <repo> <text of line 2>
  expect "an operation is still in progress" not test -e "$1/.git/MERGE_HEAD" -o -d "$1/.git/rebase-merge" -o -d "$1/.git/rebase-apply"
  expect "the tree is not clean" clean "$1"
  [[ "$(git -C "$1" show HEAD:story.txt)" == $'one\n'"$2"$'\nthree' ]] || die "story.txt is: $(git -C "$1" show HEAD:story.txt)"
}

test_resolve_after_clash_ours() {
  diverge
  fails 1 "${B}" save
  fails 1 "${B}" resolve
  says "story.txt"
  silent_on "from-a.txt"
  says "--theirs"
  grep -q '^BLOCKED_CONFLICT' "${B}/.git/syncalibur.push_state" || die "listing the files cleared the state"
  echo "not committed" > "${B}/late.txt"
  ok "${B}" resolve --ours
  resolved "${B}" "from b"
  expect "not pushed" in_sync "${B}"
  remote_has from-a.txt && remote_has from-b.txt && remote_has late.txt || die "changes in other files were lost"
  grep -q '^BLOCKED_CONFLICT' "${B}/.git/syncalibur.push_state" 2>/dev/null && die "the conflict is still reported"
  [[ -n "$(git -C "${B}" for-each-ref 'refs/syncalibur/backup-resolve-*')" ]] || die "no backup"
}

test_resolve_after_clash_theirs() {
  diverge
  ok "${B}" resolve --theirs
  resolved "${B}" "from a"
  expect "not pushed" in_sync "${B}"
  remote_has from-a.txt && remote_has from-b.txt || die "changes in other files were lost"
}

test_resolve_deleted_files() {
  commit "${A}" "sp ace.txt" 1
  commit "${A}" del-a.txt 1
  commit "${A}" 'odd*"ü.txt' 1
  push "${A}"
  git -C "${B}" pull -q
  commit "${B}" del-a.txt "kept by b"
  git -C "${B}" rm -q "sp ace.txt" && git -C "${B}" commit -qm "b deletes"
  commit "${B}" 'odd*"ü.txt' "from b"
  commit "${B}" story.txt $'one\nfrom b\nthree'
  git -C "${A}" rm -q del-a.txt && git -C "${A}" commit -qm "a deletes"
  commit "${A}" "sp ace.txt" "kept by a"
  commit "${A}" 'odd*"ü.txt' "from a"
  commit "${A}" story.txt $'one\nfrom a\nthree'
  push "${A}"
  if [[ "$1" == ours ]]; then
    ok "${B}" resolve --ours
    resolved "${B}" "from b"
    expect "b deleted it" not in_head "${B}" "sp ace.txt"
    expect "b kept it" in_head "${B}" del-a.txt
    [[ "$(git -C "${B}" show 'HEAD:odd*"ü.txt')" == "from b" ]] || die "wrong side"
  else
    ok "${B}" resolve --theirs
    resolved "${B}" "from a"
    expect "a kept it" in_head "${B}" "sp ace.txt"
    expect "a deleted it" not in_head "${B}" del-a.txt
    [[ "$(git -C "${B}" show 'HEAD:odd*"ü.txt')" == "from a" ]] || die "wrong side"
  fi
  expect "not pushed" in_sync "${B}"
  git -C "${B}" grep -q '<<<<<<<' HEAD && die "conflict markers were committed"
  return 0
}
test_resolve_deleted_ours() { test_resolve_deleted_files ours; }
test_resolve_deleted_theirs() { test_resolve_deleted_files theirs; }

test_resolve_rename_conflict() {
  git -C "${A}" mv story.txt a-name.txt && git -C "${A}" commit -qm "a renames"
  push "${A}"
  git -C "${B}" mv story.txt b-name.txt && git -C "${B}" commit -qm "b renames"
  ok "${B}" resolve --ours
  expect "not pushed" in_sync "${B}"
  expect "b's name is gone" in_head "${B}" b-name.txt
  expect "a's name is there as well" not in_head "${B}" a-name.txt
  expect "the old name is back" not in_head "${B}" story.txt
  expect "the tree is not clean" clean "${B}"
}

test_resolve_in_merge() {
  diverge
  git -C "${B}" fetch -q
  git -C "${B}" merge origin/main > /dev/null 2>&1 && die "setup: no conflict"
  fails 1 "${B}" resolve
  says "story.txt"
  expect "the merge is gone" test -e "${B}/.git/MERGE_HEAD"
  ok "${B}" resolve --ours
  resolved "${B}" "from b"
  git -C "${B}" log -1 --format=%B | grep -q '^#' && die "comment lines in the commit message"
  return 0
}

test_resolve_both() {
  printf 'x\0y' > "${A}/pic.dat"
  commit "${A}" gone-a.md 1
  commit "${A}" gone-b.md 1
  git -C "${A}" add pic.dat && git -C "${A}" commit -qm pic
  push "${A}"
  git -C "${B}" pull -q
  commit "${A}" story.txt $'one\nfrom a\nthree'
  commit "${B}" story.txt $'one\nfrom b\nthree'
  printf 'new in a' > "${A}/new note.md"
  printf 'new in b\n' > "${B}/new note.md"
  printf 'x\0a' > "${A}/pic.dat"
  printf 'x\0b' > "${B}/pic.dat"
  git -C "${A}" rm -q gone-a.md
  echo 2 > "${B}/gone-a.md"
  git -C "${B}" rm -q gone-b.md
  echo 2 > "${A}/gone-b.md"
  git -C "${A}" add -A && git -C "${A}" commit -qm a
  git -C "${B}" add -A && git -C "${B}" commit -qm b
  push "${A}"
  fails 2 "${B}" resolve --ours --both
  fails 1 "${B}" resolve
  says "--both"
  ok "${B}" resolve --both
  says "pic.dat (not text: your version)"
  resolved "${B}" $'from b\nfrom a'
  [[ "$(git -C "${B}" show 'HEAD:new note.md')" == $'new in b\nnew in a' ]] || die "new note.md is: $(git -C "${B}" show 'HEAD:new note.md')"
  expect "pic.dat is not b's" test "$(git -C "${B}" show HEAD:pic.dat | tr '\0' -)" = x-b
  expect "gone-a.md was changed by b and is lost" in_head "${B}" gone-a.md
  expect "gone-b.md was changed by a and is lost" in_head "${B}" gone-b.md
  expect "not pushed" in_sync "${B}"
  expect "something is left behind" test -z "$(ls -d "${B}"/.git/syncalibur.both.* 2>/dev/null)"
}

# Files that only look like text, a mode, Syncalibur's own settings
test_resolve_both_special_files() {
  printf '*.png filter=lfs\n*.dat -merge\n' > "${A}/.gitattributes"
  git -C "${A}" add .gitattributes
  commit "${A}" p.png old
  commit "${A}" q.dat old
  commit "${A}" run.sh $'#!/bin/sh\nold\nend'
  commit "${A}" .syncalibur 'PULL_INTERVAL=60'
  push "${A}"
  git -C "${B}" pull -q
  local r
  for r in "${A}" "${B}"; do
    echo "of ${r##*/}" > "${r}/p.png"
    echo "of ${r##*/}" > "${r}/q.dat"
    printf '#!/bin/sh\nof %s\nend\n' "${r##*/}" > "${r}/run.sh"
  done
  chmod +x "${A}/run.sh"
  echo 'PULL_INTERVAL=61' > "${A}/.syncalibur"
  echo 'PULL_INTERVAL=62' > "${B}/.syncalibur"
  for r in "${A}" "${B}"; do git -C "${r}" add -A && git -C "${r}" commit -qm edits; done
  push "${A}"
  ok "${B}" resolve --both
  [[ "$(git -C "${B}" show HEAD:p.png)" == "of ${B##*/}" ]] || die "p.png is: $(git -C "${B}" show HEAD:p.png)"
  [[ "$(git -C "${B}" show HEAD:q.dat)" == "of ${B##*/}" ]] || die "q.dat is: $(git -C "${B}" show HEAD:q.dat)"
  (( $(git -C "${B}" show HEAD:run.sh | grep -c '^of ') == 2 )) || die "run.sh is: $(git -C "${B}" show HEAD:run.sh)"
  [[ "$(git -C "${B}" ls-tree HEAD run.sh)" == 100755* ]] || die "run.sh can't be run any more"
  (( $(git -C "${B}" show HEAD:.syncalibur | grep -c PULL_INTERVAL) == 1 )) || die "a setting is there twice"
  expect "the tree is not clean" clean "${B}"
}

# What git before 2.34 leaves: a file on one side is a folder on the other
test_resolve_both_file_against_folder() {
  mkdir "${A}/d"
  commit "${A}" d/x.txt old
  push "${A}"
  git -C "${B}" pull -q
  commit "${A}" d/x.txt "from a"
  push "${A}"
  git -C "${B}" rm -rq d
  commit "${B}" d "a file"
  git -C "${B}" fetch -q
  git -C "${B}" merge origin/main > /dev/null 2>&1 && die "setup: no conflict"
  git -C "${B}" read-tree HEAD
  local ours
  ours="$(git -C "${B}" rev-parse HEAD:d)"
  printf '0 %s\td\n100644 %s 2\td\n100644 %s 1\td/x.txt\n100644 %s 3\td/x.txt\n' "${ours}" "${ours}" \
    "$(git -C "${B}" rev-parse HEAD~1:d/x.txt)" "$(git -C "${B}" rev-parse origin/main:d/x.txt)" | git -C "${B}" update-index --index-info
  echo "a file" > "${B}/d~HEAD"
  fails 1 "${B}" resolve --both
  says "'d' is a file on one side and a folder on the other"
  expect "the merge is gone" test -e "${B}/.git/MERGE_HEAD"
  expect "git's copy is still there" not test -e "${B}/d~HEAD"
}

# A step that fails on the way: nothing is committed, and everything can be taken back
test_resolve_that_fails_halfway() {
  diverge
  commit "${A}" z.txt "from a"
  push "${A}"
  commit "${B}" z.txt "from b"
  local side real step before
  before="$(head_of "${B}")"
  real="$(command -v git)"
  for side in both:hash-object both:cat-file both:checkout-index ours:checkout-index; do
    step="${side#*:}" side="${side%%:*}"
    # shellcheck disable=SC2016
    printf '#!/bin/bash\n[[ "$1" == %s && "$*" != *--batch* ]] && { [[ "$1" != checkout-index ]] || head -c 9 | %q checkout-index -q -f -z --stdin; echo "fatal: No space left on device" >&2; exit 128; }\nexec %q "$@"\n' \
      "${step}" "${real}" "${real}" > "${HOME}/.local/bin/git"
    chmod +x "${HOME}/.local/bin/git"
    fails 1 "${B}" resolve "--${side}"
    rm "${HOME}/.local/bin/git"
    expect "${side}, ${step}: a commit was made" test "$(head_of "${B}")" = "${before}"
    expect "${side}, ${step}: the merge is still there" not test -e "${B}/.git/MERGE_HEAD"
    expect "${side}, ${step}: the tree is not clean" clean "${B}"
  done
  ok "${B}" resolve --both
  resolved "${B}" $'from b\nfrom a'
}

test_resolve_both_in_progress() {
  diverge
  git -C "${B}" fetch -q
  git -C "${B}" merge origin/main > /dev/null 2>&1 && die "setup: no conflict"
  ok "${B}" resolve --both
  resolved "${B}" $'from b\nfrom a'
  git -C "${B}" reset -q --hard HEAD~1
  git -C "${B}" rebase origin/main > /dev/null 2>&1 && die "setup: no conflict"
  fails 1 "${B}" resolve --both
  says "--both works in a merge"
  ok "${B}" abort
}

# 'syncalibur resolve --ours | head -n 1'
test_reader_that_leaves() {
  diverge
  (cd "${B}" && syncalibur resolve --ours 2>&1 < /dev/null | :)
  resolved "${B}" "from b"
  expect "not pushed" test "$(head_of "${R}" refs/heads/main)" = "$(head_of "${B}")"
  commit "${B}" c.txt c
  commit "${B}" d.txt d
  local want
  want="$(head_of "${B}" HEAD~2)"
  (cd "${B}" && syncalibur undo 2 2>&1 < /dev/null | :)
  at "${B}" "${want}" "the undo"
  expect "not paused" test -e "${B}/.git/syncalibur.pause"
}

test_resolve_submodule() {
  git config --global protocol.file.allow always
  git init -q --bare "${S}/srv/sub.git"
  git clone -q "${S}/srv/sub.git" "${S}/sub" 2> /dev/null
  local n theirs base=0
  for n in base one two; do
    echo "${n}" > "${S}/sub/s.txt"
    git -C "${S}/sub" add -A
    git -C "${S}/sub" commit -qm "${n}"
    git -C "${S}/sub" push -q origin "HEAD:refs/heads/${n}" "HEAD~${base:-0}:refs/heads/main"
    git -C "${S}/sub" reset -q --hard "HEAD~${base:-0}"
    base=1
  done 2> /dev/null
  git -C "${A}" submodule --quiet add "${S}/srv/sub.git" sub 2> /dev/null
  git -C "${A}/sub" checkout -q origin/base
  git -C "${A}" add -A
  git -C "${A}" commit -qm "add sub"
  push "${A}"
  git -C "${B}" pull -q
  git -C "${B}" submodule --quiet update --init 2> /dev/null
  git -C "${A}/sub" checkout -q origin/one
  git -C "${A}" commit -qam "sub one"
  push "${A}"
  theirs="$(git -C "${A}" rev-parse HEAD:sub)"
  git -C "${B}/sub" checkout -q origin/two
  git -C "${B}" commit -qam "sub two"
  [[ "$(git -C "${B}" rev-parse HEAD:sub)" != "${theirs}" ]] || die "setup: no conflict"
  ok "${B}" resolve --theirs
  [[ "$(git -C "${B}" rev-parse HEAD:sub)" == "${theirs}" ]] || die "not theirs"
  expect "the submodule still has the other commit" clean "${B}"
  echo x > "${B}/x.txt"
  ok "${B}" save
  [[ "$(git -C "${R}" rev-parse main:sub)" == "${theirs}" ]] || die "the next save undid it"
}

test_resolve_in_rebase() {
  diverge
  commit "${B}" story.txt $'one\nfrom b again\nthree'
  git -C "${B}" fetch -q
  git -C "${B}" branch copy
  git -C "${B}" rebase origin/main > /dev/null 2>&1 && die "setup: no conflict"
  ok "${B}" resolve --ours
  resolved "${B}" "from b again"
  expect "b's file is gone" in_head "${B}" from-b.txt
  git -C "${B}" switch -q copy
  git -C "${B}" rebase origin/main > /dev/null 2>&1 && die "setup: no conflict"
  ok "${B}" resolve --theirs
  resolved "${B}" "from a"
  expect "b's file is gone" in_head "${B}" from-b.txt
}

test_resolve_by_hand() {
  diverge
  git -C "${B}" fetch -q
  git -C "${B}" merge origin/main > /dev/null 2>&1
  git -C "${B}" add story.txt # with the markers still in it
  fails 1 "${B}" resolve
  says "story.txt"
  expect "the merge is gone" test -e "${B}/.git/MERGE_HEAD"
  printf 'one\nboth\nthree\n' > "${B}/story.txt"
  git -C "${B}" add story.txt
  ok "${B}" resolve
  resolved "${B}" both
}

test_resolve_during_undo() {
  diverge
  git -C "${B}" fetch -q
  git -C "${B}" merge -q -X ours --no-edit origin/main
  push "${B}"
  local tip
  tip="$(head_of "${B}")"
  ok "${B}" undo
  ok "${B}" resolve --ours
  at "${B}" "${tip}" "resolve after an undo"
}

test_resolve_nothing() {
  printf 'FAILED|1|00:00:00|login refused\n' > "${A}/.git/syncalibur.push_state"
  ok "${A}" resolve --ours
  says "Nothing to resolve"
  grep -q '^FAILED' "${A}/.git/syncalibur.push_state" || die "an unrelated failure was cleared"
}

test_abort() {
  diverge
  git -C "${B}" fetch -q
  ok "${B}" abort
  says "syncalibur resolve"
  git -C "${B}" merge origin/main > /dev/null 2>&1
  printf 'BLOCKED_CONFLICT|1|00:00:00|x\n' > "${B}/.git/syncalibur.push_state"
  : > "${B}/.git/index.lock"
  fails 1 "${B}" abort
  expect "the state was cleared" test -e "${B}/.git/syncalibur.push_state"
  rm "${B}/.git/index.lock"
  ok "${B}" abort
  resolved "${B}" "from b"
  git -C "${B}" bisect start > /dev/null
  fails 1 "${B}" abort
  says "git bisect reset"
}

# ------------------------------------------------------------------ undo, redo, tidy, checkpoint

test_undo_redo_order() {
  local c1 c2 c3
  c1="$(head_of "${A}")"
  commit "${A}" 2.txt 2; c2="$(head_of "${A}")"
  commit "${A}" 3.txt 3; c3="$(head_of "${A}")"
  ok "${A}" undo
  at "${A}" "${c2}" "undo"
  silent_on "already on the remote"
  ok "${A}" undo
  at "${A}" "${c1}" "undo"
  [[ -e "${A}/3.txt" && -e "${A}/2.txt" ]] || die "undo removed files"
  ok "${A}" redo
  at "${A}" "${c2}" "redo"
  expect "sync is on with one undo left" test -e "${A}/.git/syncalibur.pause"
  ok "${A}" redo
  at "${A}" "${c3}" "second redo"
  expect "still paused" not test -e "${A}/.git/syncalibur.pause"
  expect "not clean" clean "${A}"
  fails 1 "${A}" redo
  ok "${A}" undo 2
  at "${A}" "${c1}" "undo 2"
  fails 1 "${A}" undo 5
  at "${A}" "${c1}" "undo 5"
}

test_redo_refuses_to_drop_commits() {
  commit "${A}" 2.txt 2
  ok "${A}" undo
  git -C "${A}" commit -qm "new work"
  local new
  new="$(head_of "${A}")"
  fails 1 "${A}" redo
  says "new commits"
  at "${A}" "${new}"
}

test_redo_keeps_own_pause() {
  commit "${A}" 2.txt 2
  ok "${A}" pause
  ok "${A}" undo
  ok "${A}" redo
  says "still paused"
  expect "the user's pause was lifted" test -e "${A}/.git/syncalibur.pause"
  ok "${A}" resume
  ok "${A}" undo
  ok "${A}" pause
  ok "${A}" redo
  expect "the user's pause was lifted" test -e "${A}/.git/syncalibur.pause"
}

test_undo_pushed_then_resume() {
  commit "${A}" 2.txt 2
  push "${A}"
  local tip
  tip="$(head_of "${A}")"
  ok "${A}" undo
  says "already on the remote"
  says "--revert"
  [[ "$(cat "${A}/.git/syncalibur.undone")" == "${tip}" ]] || die "syncalibur.undone is wrong"
  echo edited > "${A}/2.txt"
  ok "${A}" resume
  at "${A}" "${tip}" "resume"
  [[ "$(git -C "${A}" status --porcelain)" == *2.txt ]] || die "the edit was lost"
  ok "${A}" save "edited"
  expect "not pushed" remote_is 2.txt edited
  [[ "$(git -C "${A}" rev-list --merges --count HEAD)" == 0 ]] || die "a merge was made"
}

test_undo_twice_pushed_then_save() {
  commit "${A}" 2.txt 2
  commit "${A}" 3.txt 3
  push "${A}"
  local tip
  tip="$(head_of "${A}")"
  commit "${A}" 4.txt 4 # not pushed
  ok "${A}" undo
  ok "${A}" undo
  ok "${A}" undo
  [[ "$(cat "${A}/.git/syncalibur.undone")" == "${tip}" ]] || die "syncalibur.undone is not the newest pushed commit"
  echo edited > "${A}/2.txt"
  ok "${A}" save "edited"
  git -C "${A}" merge-base --is-ancestor "${tip}" HEAD || die "the pushed commits are not in the history"
  expect "not in sync" in_sync "${A}"
  expect "still paused" not test -e "${A}/.git/syncalibur.pause"
}

test_undone_left_alone_after_new_commit() {
  commit "${A}" 2.txt 2
  push "${A}"
  ok "${A}" undo
  git -C "${A}" commit -qm "my own"
  local own
  own="$(head_of "${A}")"
  ok "${A}" resume
  at "${A}" "${own}" "resume"
  expect "syncalibur.undone is still there" not test -e "${A}/.git/syncalibur.undone"
}

test_undo_with_daemon() {
  daemon "${A}"
  echo 2 > "${A}/2.txt"
  wait_for 20 "2.txt on the remote" remote_is 2.txt 2
  ok "${A}" undo
  echo edited > "${A}/2.txt"
  ok "${A}" resume
  silent_on "No daemon"
  echo more > "${A}/3.txt"
  wait_for 25 "the edit on the remote" remote_is 2.txt edited
}

test_undo_revert() {
  commit "${A}" 2.txt 2
  commit "${A}" story.txt changed
  push "${A}"
  local tip
  tip="$(head_of "${A}")"
  echo mine > "${A}/untracked.txt"
  ok "${A}" undo --revert 2
  git -C "${A}" merge-base --is-ancestor "${tip}" HEAD || die "history was rewritten"
  [[ "$(git -C "${A}" rev-list --count "${tip}..HEAD")" == 1 ]] || die "not exactly one new commit"
  expect "2.txt is still there" not test -e "${A}/2.txt"
  [[ "$(cat "${A}/story.txt")" == $'one\ntwo\nthree' ]] || die "story.txt was not restored"
  expect "an untracked file is gone" test -e "${A}/untracked.txt"
  rm "${A}/untracked.txt"
  ok "${A}" save
  expect "2.txt is still on the remote" not remote_has 2.txt
}

test_undo_then_revert() {
  commit "${A}" 2.txt 2
  commit "${A}" 3.txt 3
  push "${A}"
  local tip
  tip="$(head_of "${A}")"
  ok "${A}" undo 2
  ok "${A}" undo --revert
  git -C "${A}" merge-base --is-ancestor "${tip}" HEAD || die "history was rewritten"
  ! in_head "${A}" 2.txt && ! in_head "${A}" 3.txt || die "not both undone commits were taken back"
  expect "not clean" clean "${A}"
  expect "still paused" not test -e "${A}/.git/syncalibur.pause"
}

test_undo_revert_protects_edits() {
  commit "${A}" story.txt changed
  push "${A}"
  local tip
  tip="$(head_of "${A}")"
  echo "not saved" > "${A}/story.txt"
  fails 1 "${A}" undo --revert
  at "${A}" "${tip}"
  [[ "$(cat "${A}/story.txt")" == "not saved" ]] || die "the edit was lost"
  git -C "${A}" add story.txt
  fails 1 "${A}" undo --revert
  at "${A}" "${tip}"
}

test_tidy() {
  commit "${A}" 1.txt 1
  commit "${A}" 2.txt 2
  local old
  old="$(head_of "${A}")"
  echo edit > "${A}/2.txt"
  ok "${A}" tidy
  [[ "$(git -C "${A}" rev-list --count origin/main..HEAD)" == 1 ]] || die "not squashed"
  [[ "$(git -C "${A}" status --porcelain)" == " M 2.txt" ]] || die "the uncommitted edit changed"
  expect "2.txt is gone" in_head "${A}" 2.txt
  # The command it prints brings the old commits back
  local hint
  hint="$(grep -o 'git reset --soft refs/[^ ]*' <<< "${OUT}")" || die "no hint"
  (cd "${A}" && ${hint}) || die "the hint does not work"
  at "${A}" "${old}" "hint"
}

test_tidy_keeps_remote_commits() {
  commit "${B}" remote.txt r
  push "${B}"
  commit "${A}" 1.txt 1
  commit "${A}" 2.txt 2
  git -C "${A}" fetch -q
  ok "${A}" tidy
  ok "${A}" save
  expect "the other machine's file is gone" remote_has remote.txt
  commit "${B}" remote2.txt r
  git -C "${B}" pull -q --rebase && push "${B}"
  commit "${A}" 3.txt 3
  echo 4 > "${A}/4.txt"
  ok "${A}" save --tidy "four"
  remote_has remote2.txt && remote_has 3.txt && remote_has 4.txt || die "a file is missing"
  [[ "$(git -C "${A}" rev-list --count "$(head_of "${B}")..HEAD")" == 1 ]] || die "'save --tidy' did not squash"
}

test_tidy_refuses() {
  commit "${A}" 1.txt 1
  git -C "${A}" push -q origin HEAD:refs/heads/backup 2>/dev/null
  commit "${A}" 2.txt 2
  local old
  old="$(head_of "${A}")"
  ok "${A}" tidy # only one commit is on no remote
  at "${A}" "${old}" "a commit on another remote branch was rewritten"
  commit "${A}" 3.txt 3
  old="$(head_of "${A}")"
  echo staged > "${A}/staged.txt"
  git -C "${A}" add staged.txt
  fails 1 "${A}" tidy
  at "${A}" "${old}" "staged"
  git -C "${A}" rm -q -f staged.txt
  git -C "${A}" switch -qc side HEAD~1
  commit "${A}" side.txt s
  git -C "${A}" switch -q main
  git -C "${A}" merge -q --no-edit side
  old="$(head_of "${A}")"
  fails 1 "${A}" tidy
  at "${A}" "${old}" "merge"
}

test_checkpoint() {
  echo x > "${A}/x.txt"
  ok "${A}" save x
  ok "${A}" checkpoint save
  ok "${A}" checkpoint
  says "auto-commit"
  says "saved by you"
  git init -q "${S}/empty"
  fails 1 "${S}/empty" checkpoint save
}

# ------------------------------------------------------------------ mode, shield, pause, sync, prompt

test_mode() {
  ok "${A}" mode
  says "autopilot"
  says "default"
  expect ".syncalibur was written" not test -e "${A}/.syncalibur"
  ok "${A}" mode manual
  says "other machines"
  grep -q '^MODE="manual"' "${A}/.syncalibur" || die "not written"
  ok "${A}" mode status
  says "manual"
  ok "${A}" mode autopilot --local
  ok "${A}" mode
  says "this machine only"
  [[ "$(git -C "${A}" config --local syncalibur.mode)" == autopilot ]] || die "--local was not stored"
  grep -q '^MODE="manual"' "${A}/.syncalibur" || die "--local changed the shared file"
  ok "${A}" mode manual
  expect "the local setting still wins" not git -C "${A}" config --local syncalibur.mode
  # As other tools and people write it
  printf "export SYNCALIBUR_MODE = 'manual' # quiet\nBURST_COOLDOWN=3\n" > "${A}/.syncalibur"
  ok "${A}" mode
  says "Mode : manual"
  ok "${A}" mode autopilot
  grep -q 'BURST_COOLDOWN=3' "${A}/.syncalibur" || die "another setting was lost"
  [[ "$(grep -c MODE "${A}/.syncalibur")" == 1 ]] || die "two MODE lines"
  ok "${B}" mode manual --global
  ok "${B}" mode
  says "Mode : manual"
  ok "${A}" mode manual --global
  says "stays in 'autopilot'"
}

test_mode_in_running_daemon() {
  daemon "${A}"
  local pid
  pid="$(cat "${A}/.git/syncalibur.pid")"
  ok "${A}" mode manual --local
  wait_for 10 "the daemon to notice" grep -q "Manual mode active" "${A}/.git/syncalibur.log"
  [[ "$(cat "${A}/.git/syncalibur.pid")" == "${pid}" ]] || die "the daemon was restarted"
  ok "${A}" mode autopilot --local
  echo x > "${A}/x.txt"
  wait_for 20 "x.txt on the remote" remote_has x.txt
}

test_shield() {
  ok "${A}" shield off
  secret > "${A}/conf.txt"
  ok "${A}" check
  ok "${A}" shield on
  fails 3 "${A}" check
  echo 'SYNCALIBUR_SECRET_SHIELD="false"' >> "${SYNCALIBUR_CONFIG}"
  fails 1 "${A}" shield on
  says "still OFF"
}

test_sync_and_pause() {
  fails 1 "${A}" sync
  says "no daemon"
  expect "a trigger was left behind" not test -e "${A}/.git/syncalibur.sync"
  daemon "${A}"
  ok "${A}" sync
  ok "${A}" pause
  fails 1 "${A}" sync
  says "paused"
  ok "${A}" resume
  expect "still paused" not test -e "${A}/.git/syncalibur.pause"
}

test_prompt() {
  # A repository that was never synced by Syncalibur stays out of the prompt
  ok "${A}" prompt --format=raw
  [[ -z "${OUT}" ]] || die "a prompt for an unmanaged repository: ${OUT}"
  echo x > "${A}/n.md"
  ok "${A}" save
  ok "${A}" prompt --format=raw
  [[ -n "${OUT}" ]] || die "nothing in a managed repository"
  mkdir "${S}/plain"
  ok "${S}/plain" prompt --format=raw
  [[ -z "${OUT}" ]] || die "another repository's state is shown"
}

test_status_without_a_remote() {
  git -C "${A}" remote remove origin
  ok "${A}" status --static
  says "ONLY ON THIS COMPUTER"
  silent_on "IN SYNC"
}

test_checkpoint_list_shows_only_checkpoints() {
  commit "${B}" b.txt b
  push "${B}"
  echo a > "${A}/a.txt"
  ok "${A}" save
  expect "setup: no bookkeeping refs" git -C "${A}" show-ref --verify -q refs/syncalibur/pre-pull
  ok "${A}" checkpoint list
  says "auto-commit"
  silent_on " other "
  silent_on "pre-pull"
}

test_check_lists_reasons_under_their_heading() {
  secret > "${A}/aws.txt"
  printf '{\n' > "${A}/b.json"
  fails 3 "${A}" check
  [[ "$(grep -n 'aws.txt: ' <<< "${OUT}" | cut -d: -f1 | head -n 1)" -lt "$(grep -n 'SYNTAX' <<< "${OUT}" | cut -d: -f1 | head -n 1)" ]] \
    || die "the reason for the secret is not under its own heading"
}

test_one_way_push_after_somebody_else() {
  echo 'SYNCALIBUR_BIDIRECTIONAL=false' >> "${SYNCALIBUR_CONFIG}"
  commit "${B}" b.txt b
  push "${B}"
  echo a > "${A}/a.txt"
  fails 1 "${A}" save
  expect "the way out is not named" grep -q "syncalibur pull" "${A}/.git/syncalibur.push_state"
}

# ------------------------------------------------------------------ pull, pr, release

test_release_draft_option() {
  ok "${A}" release minor --dry-run --draft
  says "DRY RUN"
}

test_pull() {
  ok "${B}" pull
  says "Up to date"
  commit "${A}" 1.txt 1
  push "${A}"
  echo 'SYNCALIBUR_BIDIRECTIONAL="false"' >> "${SYNCALIBUR_CONFIG}"
  ok "${B}" pull
  says "Pulled 1 commit"
  expect "1.txt did not arrive" test -e "${B}/1.txt"
}

test_pull_reports_problems() {
  diverge
  fails 1 "${B}" pull
  says "syncalibur resolve"
  git -C "${A}" remote remove origin
  fails 1 "${A}" pull
  says "no remote"
}

test_pull_unreachable() {
  kill_tree "${NET_PID}"
  fails 1 "${A}" pull
  silent_on "Up to date"
}

stub_gh() {
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/gh.args"\n%s\n' "${S}" "$1" > "${HOME}/.local/bin/gh"
}

test_pr() {
  stub_gh 'echo https://example.invalid/pr/1'
  fails 1 "${A}" pr
  says "nothing to propose"
  commit "${A}" base.txt b "chore: base-only-commit"
  push "${A}"
  commit "${A}" 1.txt 1 "feat: one"
  echo x > "${A}/dirty.txt"
  ok "${A}" pr --preview
  says "feat: one"
  silent_on "chore: base-only-commit"
  silent_on "[x]"
  ok "${A}" pr
  says "uncommitted changes"
  [[ "$(git -C "${A}" config branch.main.merge)" == refs/heads/main ]] || die "main now pulls from the request's branch"
  grep -qx main "${S}/gh.args" || die "wrong base"
  # Again: the same request, not a second one
  commit "${A}" 2.txt 2
  stub_gh 'echo "a pull request for branch already exists" >&2; exit 1'
  ok "${A}" pr
  (( $(git -C "${R}" for-each-ref 'refs/heads/sync/*' | wc -l) == 1 )) || die "a second branch was made"
  stub_gh 'echo "gh: not logged in" >&2; exit 1'
  fails 1 "${A}" pr
  says "not logged in"
  git -C "${A}" switch -q --detach
  fails 1 "${A}" pr
}

test_pr_default_branch() {
  git -C "${R}" symbolic-ref HEAD refs/heads/trunk
  git -C "${A}" push -q origin main:trunk 2>/dev/null
  git -C "${A}" remote set-head origin -d
  stub_gh 'echo ok'
  git -C "${A}" switch -qc feature
  commit "${A}" 1.txt 1
  ok "${A}" pr
  grep -qx trunk "${S}/gh.args" || die "wrong base: $(cat "${S}/gh.args")"
}

test_release_refuses_staged() {
  commit "${A}" 1.txt 1 "feat: one"
  ok "${A}" release --dry-run
  echo x > "${A}/staged.txt"
  git -C "${A}" add staged.txt
  local before
  before="$(head_of "${A}")"
  fails 1 "${A}" release patch
  at "${A}" "${before}"
  [[ -z "$(git -C "${A}" tag)" ]] || die "a tag was made"
}

# ------------------------------------------------------------------ runner

list_tests() { declare -F | sed -n 's/^declare -f test_//p' | grep -vx resolve_deleted_files; }

if [[ "${1:-}" == "--list" ]]; then
  list_tests
  exit 0
fi
if [[ -n "${CLI_CHILD:-}" ]]; then
  TEST="$1"
  trap teardown EXIT
  trap 'exit 130' INT TERM
  setup
  "test_${TEST}"
  exit 0
fi

TESTS=("$@")
(( ${#TESTS[@]} )) || mapfile -t TESTS < <(list_tests)
for t in "${TESTS[@]}"; do
  declare -F "test_${t}" > /dev/null || { echo "unknown test '${t}' (see --list)" >&2; exit 2; }
done

CLI_TMP="$(mktemp -d "${TMPDIR:-/tmp}/syncalibur-cli.XXXXXX")"
CLI_TMP="$(cd "${CLI_TMP}" && pwd -P)"
export CLI_TMP CLI_APP="${CLI_TMP}/app"
declare -A RUNNING=() # pid -> test
cleanup() {
  local pid
  trap - EXIT INT TERM
  for pid in "${!RUNNING[@]}"; do kill -TERM "${pid}" 2>/dev/null; done
  for pid in "${!RUNNING[@]}"; do wait "${pid}" 2>/dev/null; done
  if [[ -n "${CLI_KEEP:-}" ]]; then echo "sandboxes kept in ${CLI_TMP}"; else rm -rf "${CLI_TMP}"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# A private copy, so that nothing is written into the checkout. CLI_SCRIPT tests another version of the script.
mkdir -p "${CLI_APP}/bin"
cp -R "${ROOT}/go.mod" "${ROOT}/cmd" "${CLI_APP}/"
cp "${CLI_SCRIPT:-${ROOT}/syncalibur.sh}" "${CLI_APP}/syncalibur.sh"
chmod +x "${CLI_APP}/syncalibur.sh"
(cd "${CLI_APP}" && go build -ldflags="-s -w" -o bin/syncalibur ./cmd/syncalibur-engine) || { echo "engine build failed" >&2; exit 2; }
ln -s syncalibur "${CLI_APP}/bin/syncalibur-engine"

JOBS="${CLI_JOBS:-$(nproc 2>/dev/null || echo 4)}"
pass=0
failed=()
reap() {
  local pid t rc
  while true; do
    for pid in "${!RUNNING[@]}"; do
      kill -0 "${pid}" 2>/dev/null && continue
      rc=0
      wait "${pid}" || rc=$?
      t="${RUNNING[$pid]}"
      unset "RUNNING[$pid]"
      if (( rc == 0 )); then
        pass=$(( pass + 1 ))
        printf 'PASS  %s\n' "${t}"
      else
        failed+=("${t}")
        printf 'FAIL  %s\n' "${t}"
        cat "${CLI_TMP}/${t}.out"
      fi
      return 0
    done
    sleep 0.1
  done
}
for t in "${TESTS[@]}"; do
  while (( ${#RUNNING[@]} >= JOBS )); do reap; done
  CLI_CHILD=1 "${BASH}" "${SELF}" "${t}" > "${CLI_TMP}/${t}.out" 2>&1 < /dev/null &
  RUNNING[$!]="${t}"
done
while (( ${#RUNNING[@]} > 0 )); do reap; done

echo
echo "${pass} passed, ${#failed[@]} failed (${SECONDS}s)"
(( ${#failed[@]} == 0 )) || { printf '  FAIL %s\n' "${failed[@]}"; exit 1; }
