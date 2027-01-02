#!/usr/bin/env bash
# Tests of the commit side: what commit_changes stages, scans, holds back and commits, and the helpers around it
# (snapshot, lock healing, config merges). They call the functions of syncalibur.sh directly, in a repository of their own
# per test, without a daemon or a remote.
#
#   tests/commit.sh                 run everything (parallel)
#   tests/commit.sh <name>...       run only these tests
#   tests/commit.sh --list          list test names
#
#   E2E_JOBS=N    tests at once (default: the CPU count)
#   E2E_SCALE=N   multiply every deadline by N (slow machines)
#   E2E_KEEP=1    keep the sandboxes
#
# Needs bash >= 4.3, git, coreutils and go. HOME is a temp directory; ssh/gh/glab/curl are stubs that fail.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SELF="${ROOT}/tests/$(basename "${BASH_SOURCE[0]}")"
SCALE="${E2E_SCALE:-1}"

# ------------------------------------------------------------------ assertions

die() {
  echo "    ✕ $*"
  exit 1
}

wait_for() {
  local secs=$(( $1 * SCALE )) what="$2" end
  shift 2
  end=$(( SECONDS + secs ))
  until "$@"; do
    (( SECONDS < end )) || die "timed out after ${secs}s: ${what}"
    sleep 0.1
  done
}

expect() {
  local what="$1"
  shift
  "$@" || die "${what}"
}

not() { ! "$@"; }

# ------------------------------------------------------------------ sandbox (one per test, runs in the test's own process)

PIDS=()

setup() {
  export S="${E2E_TMP}/${TEST}"
  mkdir -p "${S}/home/.local/bin" "${S}/tmp"
  export HOME="${S}/home" TMPDIR="${S}/tmp" XDG_CONFIG_HOME="${S}/home/.config" XDG_STATE_HOME="${S}/home/.state"
  export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 LC_ALL=C.UTF-8 TERM=dumb
  unset DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS JOURNAL_STREAM GH_TOKEN GITHUB_TOKEN GITLAB_TOKEN "${!GIT_AUTHOR_@}" "${!GIT_COMMITTER_@}"
  cat > "${HOME}/.gitconfig" <<'EOT'
[user]
	name = E2E
	email = e2e@example.invalid
[init]
	defaultBranch = main
[protocol "file"]
	allow = always
EOT
  local stub
  for stub in ssh gh glab curl notify-send; do
    printf '#!/bin/sh\nexit 1\n' > "${HOME}/.local/bin/${stub}"
  done
  chmod +x "${HOME}/.local/bin/"*

  A="${S}/a"
  git init -q "${A}"
  cat > "${S}/a.env" <<EOT
SYNCALIBUR_REPO_PATH="${A}"
SYNCALIBUR_DEBOUNCE_WAIT=1
SYNCALIBUR_ALERT_TERMINAL="false"
SYNCALIBUR_SELF_AUTO_UPDATE="false"
EOT
  cd "${A}" || die "cd"
  echo "# notes" > README.md
  git add README.md
  git commit -qm "docs: seed"
}

set_cfg() { printf '%s\n' "$1" >> "${S}/a.env"; }

# app <code>: runs shell code next to the functions of syncalibur.sh, for the repository in the current directory
app() {
  SYNCALIBUR_CONFIG="${S}/a.env" bash -c '. "$0" pull; '"$1" "${E2E_APP}/functions.sh" "${@:2}" 9>&-
}

# commit [message]: one commit_changes; its exit code is the function's
commit() { app 'commit_changes "$@"' "$@" > "${S}/out" 2>&1; }

# commits <rc> [message]
commits() {
  local want="$1" rc=0
  shift
  commit "$@" || rc=$?
  (( rc == want )) || { sed 's/^/    | /' "${S}/out"; die "commit_changes returned ${rc}, expected ${want}"; }
}

teardown() {
  local rc=$? pid
  trap - EXIT
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill -KILL "${pid}" 2>/dev/null; done
  if (( rc != 0 )); then
    echo "    --- log tail"
    tail -n 20 "${A}/.git/syncalibur.log" 2>/dev/null | sed 's/^/    | /'
    echo "    --- git status"
    git -C "${A}" status --short --branch 2>&1 | head -n 10 | sed 's/^/    | /'
  fi
  exit "${rc}"
}

# ------------------------------------------------------------------ state helpers

in_head() { git cat-file -e "HEAD:$1" 2>/dev/null; }
head_is() { [[ "$(git show "HEAD:$1" 2>/dev/null)" == "$2" ]]; }
clean() { [[ -z "$(git status --porcelain -uall)" ]]; }
# Is this text in any object that a push could take along?
in_history() { git log --all -p --format= --text 2>/dev/null | grep -qaF -- "$1"; }
logged() { grep -qF -- "$1" .git/syncalibur.log 2>/dev/null; }
log_count() { grep -cF -- "$1" .git/syncalibur.log 2>/dev/null; }
state() { cut -d'|' -f1 .git/syncalibur.push_state 2>/dev/null; }
alerts() { cat "${S}/alerts" 2>/dev/null | wc -l | tr -d ' '; }

SECRET="ghp_""Zk3vR8mQ1xT6bN9cW2yL5dF7hJ0sP4gA8eUq"
# A file with a secret in it
leak() { printf 'token = "%s"\n' "${SECRET}" > "$1"; }

# engine_wrapper <shell code>: puts a script in front of the engine for this test; "$REAL" is the engine
engine_wrapper() {
  mkdir -p "${S}/bin"
  printf '#!/bin/bash\nREAL="%s"\n%s\n' "${E2E_APP}/bin/syncalibur" "$1" > "${S}/bin/syncalibur"
  chmod +x "${S}/bin/syncalibur"
  export TEST_ENGINE="${S}/bin/syncalibur"
}

hook() {
  mkdir -p .git/hooks
  printf '#!/bin/bash\n%s\n' "$2" > ".git/hooks/$1"
  chmod +x ".git/hooks/$1"
}

# ------------------------------------------------------------------ names, scope, what goes in

test_odd_names() {
  local -a names=("Meeting, Monday.md" 'say "hi".md' $'tab\there.md' $'line\nbreak.md' " lead.md" "trail.md " 'back\slash.md'
    "-dash.md" ":(top)magic.md" "star*.md" "[x].md" "a|b.md" "türkçe ğ.md" "😀.md")
  # APFS rejects non-UTF-8 file names at the kernel level; include one only where the filesystem allows it
  if ( : > "${S}/probe"$'\xfe' ) 2>/dev/null; then
    rm -f "${S}/probe"$'\xfe'
    names+=($'latin\xfe.md')
  fi
  local n
  mkdir src
  for n in "${names[@]}"; do echo "x" > "${n}"; done
  echo 'x=1' > src/ok.conf
  echo 'int x;' > main.c
  commits 0
  expect "something was left behind" clean
  for n in "${names[@]}"; do expect "'${n}' is not in HEAD" in_head "${n}"; done
  # The same names, changed and deleted
  for n in "${names[@]}"; do echo "y" > "${n}"; done
  rm "${names[0]}" src/ok.conf
  commits 0
  expect "a change was left behind" clean
  expect "a deletion was not committed" not in_head "${names[0]}"
}

test_secret_in_odd_names() {
  local -a names=('my "prod".conf' $'tab\there.conf' $'line\nbreak.conf' " lead.conf" "trail.conf " 'back\slash.conf' "a, b.conf")
  if ( : > "${S}/probe"$'\xfe' ) 2>/dev/null; then
    rm -f "${S}/probe"$'\xfe'
    names+=($'latin\xfe.conf')
  fi
  local n
  for n in "${names[@]}"; do leak "${n}"; done
  echo "x" > ok.md
  echo "int x;" > main.c
  commits 0
  expect "ok.md was held back" in_head ok.md
  expect "main.c was held back" in_head main.c
  expect "the secret was committed" not in_history "${SECRET}"
  for n in "${names[@]}"; do expect "'${n}' was committed" not in_head "${n}"; done
}

test_git_older_than_2_26() {
  leak k.conf
  echo x > "a, b.md"
  app 'GIT_ADD_FROM_FILE=0; commit_changes' > "${S}/out" 2>&1 || die "failed: $(cat "${S}/out")"
  expect "a, b.md is missing" in_head "a, b.md"
  expect "the secret was committed" not in_history "${SECRET}"
}

test_scope_is_respected() {
  mkdir notes private
  echo a > notes/a.md
  echo 'x=1' > notes/b.conf
  echo secret-ish > private/diary.md
  echo staged > private/staged.md
  git add private/staged.md
  set_cfg "SYNCALIBUR_REPO_PATH=\"${A}/notes\""
  sed -i.orig "1d" "${S}/a.env"
  commits 0
  expect "notes/a.md is missing" in_head notes/a.md
  expect "notes/b.conf is missing" in_head notes/b.conf
  expect "a file outside the watched folder was committed" not in_head private/diary.md
  expect "a staged file outside the watched folder was committed" not in_head private/staged.md
  expect "the user's staged file is not staged any more" git diff --cached --quiet HEAD -- notes
  expect "the user's staged file was unstaged" not git diff --cached --quiet HEAD -- private/staged.md
  commits 2
}

test_deletion_next_to_other_changes() {
  local f
  for f in old.md keep.md app.sh; do echo 1 > "${f}"; done
  git add -A && git commit -qm seed2
  git rm -q old.md
  echo 2 > keep.md
  echo 1 > new.md
  echo 2 > app.sh
  commits 0
  expect "something was left behind" clean
  expect "old.md is still there" not in_head old.md
}

test_message_makes_one_commit() {
  echo 1 > gone.md
  git add gone.md && git commit -qm seed2
  local before
  before="$(git rev-parse HEAD)"
  rm gone.md
  echo x > a.md
  echo 'int x;' > main.c
  mkdir k8s && echo 'x: 1' > k8s/v.yaml
  head -c 100 /dev/zero > zero.zip
  git add zero.zip
  commits 0 "my own message"
  expect "not exactly one commit" test "$(git rev-list --count "${before}..HEAD")" = 1
  expect "wrong message" test "$(git log -1 --format=%s)" = "my own message"
  expect "the deletion is missing" not in_head gone.md
  expect "main.c is missing" in_head main.c
  expect "the zip was committed" not in_head zero.zip
}

test_deletion_only() {
  echo 1 > gone.md
  git add gone.md && git commit -qm seed2
  rm gone.md
  commits 0 "remove it"
  expect "the deletion is missing" not in_head gone.md
}

test_type_changes() {
  mkdir dir
  echo 1 > file && echo 1 > dir/x.c && echo 1 > run.sh && echo 1 > link.md
  git add -A && git commit -qm seed2
  rm file dir/x.c link.md && rmdir dir
  mkdir file && echo 2 > file/inner.c
  echo 2 > dir
  chmod +x run.sh
  ln -s README.md link.md
  commits 0
  expect "something was left behind" clean
  expect "file/inner.c is missing" in_head file/inner.c
  expect "dir is not a file" head_is dir 2
  expect "the x bit is missing" grep -q ^100755 <(git ls-tree HEAD run.sh)
  expect "the symlink is missing" grep -q ^120000 <(git ls-tree HEAD link.md)
}

test_sha256_repo_and_linked_worktree() {
  git init -q --object-format=sha256 "${S}/new" 2> /dev/null || exit 0
  local dir
  git worktree add -q "${S}/wt" -b side
  for dir in "${S}/new" "${S}/wt"; do
    cd "${dir}" || die "cd"
    printf 'SYNCALIBUR_REPO_PATH="%s"\n' "${dir}" > "${S}/a.env"
    echo x > a.md
    echo 'int x;' > main.c
    echo x > b.zip
    commits 0
    expect "${dir}: a.md is missing" in_head a.md
    expect "${dir}: main.c is missing" in_head main.c
    rm a.md
    commits 0
    expect "${dir}: a.md is still there" not in_head a.md
  done
}

# 'git status' of an editor or a shell prompt holds index.lock for a moment
test_short_lived_lock() {
  # shellcheck disable=SC2016
  engine_wrapper '[[ "$1" == smart-stage ]] && { : > .git/index.lock; (sleep 1; rm -f .git/index.lock) > /dev/null 2>&1 & }
  exec "$REAL" "$@"'
  echo x > a.md
  echo 'int x;' > main.c
  commits 0
  expect "something was left behind" clean
}

# Writing the message takes seconds with AI. A commit made meanwhile must not be taken back by ours.
test_commit_while_the_message_is_written() {
  engine_wrapper 'if [[ "$1" == commit-msg && ! -e "${S}/once" ]]; then
    : > "${S}/once"
    (unset GIT_INDEX_FILE; cd "${S}/a" && echo theirs > other.txt && git add other.txt && git commit -qm "by somebody else" -- other.txt)
  fi
  exec "$REAL" "$@"'
  echo x > a.md
  commits 1
  expect "their commit was taken back" head_is other.txt theirs
  expect "ours was not put off" not in_head a.md
  commits 0
  expect "ours is missing" in_head a.md
  expect "their commit was taken back later" head_is other.txt theirs
}

# The same between our last look at HEAD and git's own
commit_in_the_last_moment() {
  local real
  real="$(command -v git)"
  printf '#!/bin/bash
if [[ "$1" == commit && ! -e "%s/once" ]]; then
  : > "%s/once"
  (unset GIT_INDEX_FILE; echo theirs > other.txt; %q add other.txt; %q commit -qnm "by somebody else" -- other.txt)
fi
exec %q "$@"
' "${S}" "${S}" "${real}" "${real}" "${real}" > "${HOME}/.local/bin/git"
  chmod +x "${HOME}/.local/bin/git"
  echo x > a.md
  commits 1
  expect "test setup: nothing was committed in between" test -e "${S}/once"
  expect "their commit was taken back" head_is other.txt theirs
  commits 0
  expect "a.md is missing" in_head a.md
  expect "their commit was taken back later" head_is other.txt theirs
}

test_commit_in_the_last_moment() {
  commit_in_the_last_moment
  expect "$(git rev-list --count HEAD) commits instead of 3" test "$(git rev-list --count HEAD)" = 3
}

test_commit_in_the_last_moment_with_a_message_hook() {
  printf '#!/bin/sh\nsed -i.bak "1s/^/T-1 /" "$1"\n' > .git/hooks/commit-msg
  chmod +x .git/hooks/commit-msg
  commit_in_the_last_moment
}

test_first_commit_in_the_last_moment() {
  rm -rf "${A:?}/.git" README.md
  git init -q .
  commit_in_the_last_moment
}

# A hook that commits something itself: with the same message, with another one, or nothing at all, and with git's
# environment (our index) or without
test_post_commit_hook_that_commits() {
  local kind env n=0
  for kind in '-C HEAD -- log.txt' '-m log' '--allow-empty -m log'; do
    for env in 'unset GIT_INDEX_FILE' :; do
      n=$(( n + 1 ))
      printf '#!/bin/sh
[ -z "$IN_HOOK" ] || exit 0
IN_HOOK=1; export IN_HOOK; %s
echo x >> log.txt; git add log.txt; git commit %s
' "${env}" "${kind}" > .git/hooks/post-commit
      chmod +x .git/hooks/post-commit
      # Two groups
      echo x > "n${n}.md"
      echo "int x${n};" > "m${n}.c"
      # shellcheck disable=SC2016
      app 'for i in 1 2 3 4 5; do commit_changes; rc=$?; (( rc == 2 )) && break; done; echo "last=${rc}"' > "${S}/out" 2>&1
      expect "'${kind}', '${env}': it never ends" grep -qx "last=2" "${S}/out"
      expect "'${kind}', '${env}': a file is missing" in_head "n${n}.md"
      expect "'${kind}', '${env}': a file is missing" in_head "m${n}.c"
      expect "'${kind}', '${env}': the hook's change was taken back" clean
    done
  done
}

# 'syncalibur save' has no next round
test_save_with_a_hook_that_commits() {
  printf '#!/bin/sh
[ -z "$IN_HOOK" ] || exit 0
IN_HOOK=1; export IN_HOOK; unset GIT_INDEX_FILE
echo x >> log.txt; git add log.txt; git commit -qm log
' > .git/hooks/post-commit
  chmod +x .git/hooks/post-commit
  mkdir k8s
  echo x > n.md
  echo 'int x;' > m.c
  echo 'x: 1' > k8s/v.yaml
  # shellcheck disable=SC2016
  app 'commit_for_user; echo "${COMMIT_RESULT}"' > "${S}/out" 2>&1
  expect "result" grep -qx committed "${S}/out"
  expect "something was left behind: $(git status --short)" clean
}

# Between two groups of ours
test_commit_between_two_groups() {
  head -c 100 /dev/zero > logo.png
  printf '#!/bin/sh
[ ! -e "%s/once" ] || exit 0
: > "%s/once"
unset GIT_INDEX_FILE
git add -f logo.png; git commit -qm "add the logo" -- logo.png
' "${S}" "${S}" > .git/hooks/post-commit
  chmod +x .git/hooks/post-commit
  echo x > n.md
  echo 'int x;' > m.c
  commits 0
  commits 0
  expect "the logo was taken out again" in_head logo.png
  expect "n.md is missing" in_head n.md
  expect "m.c is missing" in_head m.c
}

# 'git commit -- file' moves HEAD first and then the new index into place
test_commit_between_head_and_index() {
  echo x > a.md
  # shellcheck disable=SC2016
  app 'git_add_all() {
      git add -A
      echo theirs > other.txt
      local new=.git/index.new commit
      commit="$(export GIT_INDEX_FILE="${new}"; git read-tree HEAD; git add other.txt; git commit-tree -p HEAD -m theirs "$(git write-tree)")"
      cp .git/index "${new}"
      GIT_INDEX_FILE="${new}" git add other.txt
      mv "${new}" .git/index.lock
      git update-ref HEAD "${commit}"
      (sleep 1; mv .git/index.lock .git/index) > /dev/null 2>&1 &
    }
    commit_changes' > "${S}/out" 2>&1 || { cat "${S}/out"; die "not committed"; }
  expect "test setup: no other commit" test "$(git log --format=%s HEAD~1 -1)" = theirs
  expect "their commit was taken back" head_is other.txt theirs
  expect "a.md is missing" in_head a.md
}

test_branch_switch_while_the_message_is_written() {
  engine_wrapper '[[ "$1" == commit-msg ]] && (unset GIT_INDEX_FILE; cd "${S}/a" && git checkout -q -b topic)
  exec "$REAL" "$@"'
  echo x > a.md
  local before
  before="$(git rev-parse HEAD)"
  commits 1
  expect "it was committed to the other branch" test "$(git rev-parse HEAD)" = "${before}"
}

# Full disk, read-only file system, files of another user
test_unwritable_git_dir() {
  echo x > a.md
  app 'mkdir() { case "$*" in *syncalibur.commit*) return 1 ;; esac; command mkdir "$@"; }
    commit_changes' > "${S}/out" 2>&1 &
  local job=$!
  PIDS+=("${job}")
  wait_for 30 "commit_changes gives up" not kill -0 "${job}"
  expect "it was committed" not in_head a.md
  expect "the log does not say why" logged "can't be written"
  expect "no alert" test "$(alerts)" -ge 1
  commits 0
  expect "a.md is missing" in_head a.md
}

test_leftover_commit_lock() {
  local lock=.git/syncalibur.commit pid i=0
  sleep 300 &
  pid=$!
  PIDS+=("${pid}")
  # Owner: gone, not written yet, a process with a reused number, ourselves in an earlier life
  for owner in '2147483000|x' '' "${pid}|another start time" 'self'; do
    mkdir "${lock}"
    printf '%s\n' "${owner}" > "${lock}/pid"
    # Some file systems give 0 for a time they don't know
    [[ -n "${owner}" ]] || { rm "${lock}/pid"; TZ=UTC0 touch -t 197001010000 "${lock}"; }
    i=$(( i + 1 ))
    echo x > "f${i}.md"
    # shellcheck disable=SC2016
    app '[[ "$1" != self ]] || echo "$$|x" > .git/syncalibur.commit/pid; commit_changes' "${owner}" > "${S}/out" 2>&1 ||
      { cat "${S}/out"; die "owner '${owner}': not committed"; }
    expect "owner '${owner}'" in_head "f${i}.md"
    expect "the lock is still there" test ! -e "${lock}"
  done
}

test_nothing_to_commit() {
  commits 2
  echo x > big.zip
  commits 2
  commits 2
  expect "an unchanged blocked file is not logged once" test "$(app 'commit_changes; commit_changes' > /dev/null 2>&1; log_count "big.zip")" = 3
}

# 'git add' stops at such a folder
test_empty_repo_in_a_subfolder() {
  git init -q sub
  echo x > sub/inner.txt
  echo x > a.md
  commits 0
  expect "a.md is missing" in_head a.md
}

test_unreadable_file() {
  [[ "$(id -u)" != 0 ]] || exit 0
  echo x > locked.md
  chmod 000 locked.md
  echo x > a.md
  commits 0
  expect "a.md is missing" in_head a.md
  expect "the file is not named" logged "'locked.md'"
  expect "it is called a credential" not logged "credential detected"
}

# ------------------------------------------------------------------ files that are not synced

test_blocked_files_the_user_staged() {
  set_cfg 'SYNCALIBUR_MAX_FILE_SIZE_MB=1'
  set_cfg 'SYNCALIBUR_SENSITIVE_PATTERNS="*.private .env"'
  head -c 2097152 /dev/zero | tr '\0' 'a' > big.txt
  echo x > d.private
  echo x > b.db
  printf 'a\0b' > c.dat
  git add -A
  echo x > n.md
  echo 'int x;' > main.c
  commits 0
  local f
  for f in big.txt d.private b.db c.dat; do
    expect "${f} was committed" not in_head "${f}"
    expect "${f} is still staged" git diff --cached --quiet HEAD -- "${f}"
    expect "${f} is gone" test -s "${f}"
    expect "${f} is not in the log" logged "Not committing '${f}'"
  done
  expect "n.md is missing" in_head n.md
}

test_blocked_files_in_a_new_repo() {
  rm -rf "${A:?}/.git" README.md
  git init -q .
  set_cfg 'SYNCALIBUR_MAX_FILE_SIZE_MB=1'
  mkdir app docs
  head -c 2097152 /dev/zero | tr '\0' 'a' > app/big.txt
  echo x > app/data.sqlite
  echo x > app/syncalibur.env
  printf 'a\0b' > app/x.dat
  echo 'package m' > app/m.go
  echo x > docs/a.md
  leak app/k.conf
  commits 0
  expect "m.go is missing" in_head app/m.go
  expect "a.md is missing" in_head docs/a.md
  local f
  for f in big.txt data.sqlite syncalibur.env x.dat k.conf; do expect "app/${f} was committed" not in_head "app/${f}"; done
}

# A move is a deletion and a new file. When the new one is held back, the other computers must keep the old one.
test_moved_files_that_are_held_back() {
  printf 'a\0b' > pic.png
  printf '%40d\0c' 1 > old.dat
  printf 'a\0d' > gone.png
  printf 'a\0e' > private.png
  leak note.md
  echo x > text.md
  git add -A
  git commit -qm "by hand"
  mkdir assets
  mv pic.png assets/
  mv old.dat assets/new.dat
  mv note.md assets/note-2.md
  mv text.md assets/text.md
  rm gone.png
  git rm -q --cached private.png
  commits 0
  local f
  for f in pic.png old.dat note.md; do expect "${f} is gone on the other computers" in_head "${f}"; done
  for f in gone.png private.png text.md; do expect "${f} is still there" not in_head "${f}"; done
  expect "a file that may go is missing" in_head assets/text.md
  for f in pic.png new.dat note-2.md; do expect "${f} was committed" not in_head "assets/${f}"; done
  expect "the log does not say why" logged "'old.dat' stays on the other computers for now: it was moved to 'assets/new.dat'"
  rm assets/pic.png
  commits 0
  expect "pic.png is deleted now" not in_head pic.png
  commits 2
  expect "old.dat is gone in the next round" in_head old.dat
}

# The same file name alone makes no move
test_deleted_next_to_a_held_file() {
  printf 'about the whole\nproject\n' > README.md
  printf 'PORT=80\nNAME=web\n' > env.txt
  seq 20 > list.md
  printf 'a\0b%040d' 1 > icon.png
  git add -A
  git commit -qm "by hand"
  mkdir api lists
  leak api/README.md
  leak api/env.txt
  printf 'c\0d%040d' 2 > api/icon.png
  git rm -q README.md
  rm env.txt icon.png
  commits 0
  local f
  for f in README.md env.txt icon.png; do expect "${f} is still there" not in_head "${f}"; done
  # Moved and edited
  git mv list.md lists/list.md
  leak extra.txt
  cat extra.txt >> lists/list.md
  commits 2
  expect "list.md is gone on the other computers" in_head list.md
  echo /lists/ >> .git/info/exclude
  commits 0
  expect "list.md is still there" not in_head list.md
}

test_hash_files_that_are_gone() {
  echo a > '"a'
  echo b > "b c"
  app 'hash_files "\"a" gone "b c"; file_sizes "\"a" gone "b c"' > "${S}/out" 2>&1
  [[ "$(tr '\n' ' ' < "${S}/out")" == "$(git hash-object "./\"a") - $(git hash-object "b c") 2 0 2 " ]] || die "$(cat "${S}/out")"
}

test_many_moved_images() {
  mkdir img
  local i
  for i in {1..300}; do printf 'PNG\0%040d' "${i}" > "img/${i} x.png"; done
  git add -A
  git commit -qm "by hand"
  mv img pictures
  echo x > note.md
  SECONDS=0
  commits 0
  expect "note.md is missing" in_head note.md
  expect "an image is gone on the other computers" in_head "img/300 x.png"
  expect "took ${SECONDS}s" test "${SECONDS}" -lt 20
}

test_upstream_that_is_in_already() {
  local head
  echo one > one.md
  git add -A
  git commit -qm one
  echo two > two.md
  git add -A
  git commit -qm two
  head="$(git rev-parse HEAD)"
  app 'take_upstream "$(git rev-parse HEAD~1)" origin/main origin main' > "${S}/out" 2>&1 || die "take_upstream failed"
  expect "an empty merge" test "$(git rev-parse HEAD)" = "${head}"
}

test_connection_that_breaks_off() {
  # shellcheck disable=SC2016
  app 'DAEMON_RUNNING=1
    for m in "" "fatal: the remote end hung up unexpectedly" "client_loop: send disconnect: Broken pipe" \
      "Connection to github.com closed by remote host." "Connection closed by 192.0.2.7 port 22" \
      "error: RPC failed; curl 56 OpenSSL SSL_read: SSL_ERROR_SYSCALL, errno 110" "Timeout, server github.com not responding."; do
      CONNECTION_CUTS=$'\''\n'\''
      connection_was_cut "${m}" origin || { echo "a failure: ${m}"; exit 1; }
      ! connection_was_cut "${m}" origin || { echo "never a failure: ${m}"; exit 1; }
      connection_was_cut "${m}" backup || { echo "the same for all remotes: ${m}"; exit 1; }
    done
    for m in "ERROR: Repository not found. fatal: Could not read from remote repository." \
      "git@github.com: Permission denied (publickey). fatal: Could not read from remote repository." \
      "error: RPC failed; HTTP 413 curl 22 The requested URL returned error: 413 | fatal: the remote end hung up unexpectedly" \
      "remote: fatal: pack exceeds maximum allowed size | fatal: the remote end hung up unexpectedly"; do
      CONNECTION_CUTS=$'\''\n'\''
      ! connection_was_cut "${m}" origin || { echo "no failure: ${m}"; exit 1; }
    done' > "${S}/out" 2>&1 || die "$(cat "${S}/out")"
}

test_clean_up_that_hangs() {
  sleep 60 &
  local pid=$! head
  head="$(git rev-parse HEAD)"
  echo x > x.md
  printf 'merge|%s|%s|main|99999999||%s\n' "$(date +%s)" "${head}" "${head}" > .git/syncalibur.merging
  mkdir .git/syncalibur.recover
  echo "${pid}|" > .git/syncalibur.recover/pid
  SECONDS=0
  commits 1
  expect "took ${SECONDS}s" test "${SECONDS}" -lt 40
  expect "the message does not say why" grep -q "Nothing is committed now: Another Syncalibur command is cleaning up" "${S}/out"
  kill "${pid}"
}

test_sensitive_names() {
  mkdir -p .environment src locales/en a/b certs.key kubeconfigs private secret-notes notes/diary app/deploy/keys deploy
  set_cfg 'SYNCALIBUR_SENSITIVE_PATTERNS="'"$(app 'printf "%s" "${DEFAULT_SENSITIVE_PATTERNS}"')"' private secret* deploy/keys diary/"'
  local f
  local -a fine=("kubeconfig notes.md" src/app.environment.ts .env.example prod.env.sample archive.zip.md locales/en/oauth.json)
  local -a blocked=(kubeconfig auth.json a/b/.env .env.local a/server.key certs.key/x.txt old.bak a/b/x.zip
    a/prod.env .env2 gcp-credentials.json kubeconfig-prod.yaml kubeconfigs/a.yaml oauth.json my.netrc.txt
    private/a.md a/my-private.md secret-notes/a.md app/deploy/keys/a.txt deploy/keys.yaml notes/diary/a.md .environment/x.txt)
  for f in "${fine[@]}" "${blocked[@]}"; do echo '{}' > "${f}"; done
  commits 0
  for f in "${fine[@]}"; do expect "'${f}' was held back" in_head "${f}"; done
  for f in "${blocked[@]}"; do expect "'${f}' was committed" not in_head "${f}"; done
  # The words of a login page
  expect "locales/en/auth.json counts as a login" not app 'block_reason locales/en/auth.json'
}

test_block_reason_same_as_batch() {
  set_cfg 'SYNCALIBUR_MAX_FILE_SIZE_MB=1'
  : > empty.txt
  echo x > ok.txt
  head -c 1048576 /dev/zero | tr '\0' a > limit.txt
  head -c 1048577 /dev/zero | tr '\0' a > over.txt
  { head -c 7999 /dev/zero | tr '\0' a; printf '\0'; } > nul-last.txt
  { head -c 8000 /dev/zero | tr '\0' a; printf '\0'; } > nul-after.txt
  printf '\xff\xfeh\0i\0' > utf16le.txt
  printf '\xfe\xff\0h\0i' > utf16be.txt
  printf '\x89PNG\0' > $'new\nline.png'
  ln -s /nowhere link
  # shellcheck disable=SC2016
  app 'printf "%s\0" * > "${S}/names"
    while IFS= read -r -d "" f; do block_reason "$f" > /dev/null && printf "%s\0" "$f"; done < "${S}/names" | sort -z > "${S}/single"
    list_blocked "${S}/names" "${S}/scratch" > "${S}/records"
    while IFS= read -r -d "" f && IFS= read -r -d "" _; do printf "%s\0" "$f"; done < "${S}/records" | sort -zu > "${S}/batch"'
  expect "the two differ: $(tr '\0' ' ' < "${S}/single") / $(tr '\0' ' ' < "${S}/batch")" cmp "${S}/single" "${S}/batch"
  expect "wrong files: $(tr '\0' ' ' < "${S}/batch")" test "$(tr '\0' ' ' < "${S}/batch")" = $'new\nline.png nul-last.txt over.txt '
}

test_binary_files_setting() {
  printf '\x89PNG\r\n\0\0' > shot.png
  printf '\xff\xfeh\0i\0' > windows.txt
  echo x > a.iso
  commits 0
  expect "UTF-16 text was held back" in_head windows.txt
  expect "the default changed" not in_head shot.png
  set_cfg 'SYNCALIBUR_SYNC_BINARY="true"'
  commits 0
  expect "shot.png was held back in spite of SYNC_BINARY" in_head shot.png
  expect "a.iso was committed" not in_head a.iso
  set_cfg 'SYNCALIBUR_BINARY_PATTERNS="*.foo"'
  echo x > b.foo
  commits 0
  expect "SYNCALIBUR_BINARY_PATTERNS is ignored" in_head a.iso
  expect "b.foo was committed" not in_head b.foo
}

# Such a commit makes every push of the parent fail
test_submodule_commit_not_on_its_remote() {
  git init -q --bare "${S}/sub.git"
  git clone -q "${S}/sub.git" "${S}/subwork" 2> /dev/null
  git -C "${S}/subwork" commit -q --allow-empty -m one
  git -C "${S}/subwork" push -q origin HEAD
  git submodule --quiet add "${S}/sub.git" sub 2> /dev/null
  git commit -qm "add sub"
  local before
  before="$(git rev-parse HEAD:sub)"
  git -C sub checkout -q --detach
  git -C sub commit -q --allow-empty -m two
  echo x > a.md
  commits 0
  expect "a.md is missing" in_head a.md
  expect "the pointer to an unpushed commit was committed" test "$(git rev-parse HEAD:sub)" = "${before}"
  expect "the log does not say what to do" logged "git -C sub push origin HEAD:"
  git -C sub push -q origin HEAD:refs/heads/next
  commits 0
  expect "the pointer was not committed after the push" test "$(git rev-parse HEAD:sub)" = "$(git -C sub rev-parse HEAD)"
}

# Git would commit a link to a commit that only this computer has, and none of the files
test_nested_repository() {
  git init -q inner
  echo text > inner/note.md
  git init -q "new one"
  echo text > "new one/note.md"
  git -C inner add -A
  git -C inner commit -qm inner
  echo x > a.md
  commits 0
  expect "a.md is missing" in_head a.md
  expect "a link was committed" test -z "$(git ls-files -s | grep ^160000)"
  expect "the log does not say why" logged "Not committing 'inner/': is a git repository of its own"
  expect "the empty one is not named" logged "Not committing 'new one/': is a git repository of its own"
  git add inner 2> /dev/null
  echo y > b.md
  commits 0
  expect "b.md is missing" in_head b.md
  expect "the link that the user staged was committed" test -z "$(git ls-tree HEAD | grep ^160000)"
  rm -rf inner/.git
  commits 0
  expect "the files are not committed without .git" head_is inner/note.md text
}

# ------------------------------------------------------------------ secrets

test_secret_quarantined_once() {
  leak k.conf
  echo x > a.md
  app 'commit_changes; echo y > b.md; commit_changes; echo "rc=$?"; commit_changes; echo "rc=$?"
    [[ "${QUARANTINED[*]}" == k.conf ]] && echo listed' > "${S}/out" 2>&1
  expect "k.conf is not in QUARANTINED" grep -q listed "${S}/out"
  expect "return codes: $(tr '\n' ' ' < "${S}/out")" test "$(grep -o 'rc=.' "${S}/out" | tr '\n' ' ')" = "rc=0 rc=2 "
  expect "b.md is missing" in_head b.md
  expect "logged more than once" test "$(log_count Quarantined)" = 1
  expect "$(alerts) alerts instead of 1" test "$(alerts)" = 1
  expect "state is '$(state)'" test "$(state)" = BLOCKED_SHIELD
  expect "the state has no file name" grep -q "1 file(s) held back.*k.conf" .git/syncalibur.push_state
  # After a restart it is still the same hold
  commits 2
  expect "a restart raised a second alert" test "$(alerts)" = 1
}

test_secret_saved_after_the_scan() {
  # shellcheck disable=SC2016
  engine_wrapper 'if [[ "$*" == preflight* && "$*" != *--staged-only* && ! -e "$S/once" ]]; then
    "$REAL" "$@"; rc=$?; touch "$S/once"; printf "token = \"%s\"\n" "'"${SECRET}"'" > a.md; exit $rc
  fi
  exec "$REAL" "$@"'
  echo clean > a.md
  echo clean > b.md
  commits 0
  expect "the secret was committed" not in_history "${SECRET}"
  expect "b.md was held back" in_head b.md
  expect "the secret is still staged" git diff --cached --quiet HEAD -- a.md
  expect "nobody was told" logged "Quarantined 'a.md'"
}

test_staged_secret_whose_file_is_gone() {
  leak k.txt
  git add k.txt
  rm k.txt
  echo x > o.md
  commits 0 wip
  expect "the secret was committed" not in_history "${SECRET}"
  expect "o.md is missing" in_head o.md
}

test_untracked_secret_stays_untracked() {
  echo "TOKEN=abc" > .env
  git add -f .env && git commit -qm "oops"
  git rm -q --cached .env
  echo x > t.md
  commits 0
  expect "t.md is missing" in_head t.md
  expect ".env is still in git" not in_head .env
  expect ".env was tracked again" test -z "$(git ls-files .env)"
  expect ".env is gone" test -s .env
}

test_no_engine_holds_everything() {
  export TEST_ENGINE="${S}/missing"
  leak k.conf
  echo x > a.md
  # shellcheck disable=SC2016
  app 'ensure_go_engine() { return 1; }; commit_changes' > "${S}/out" 2>&1
  expect "the log does not say that the build failed" logged "could not be built"
  rm -f .git/syncalibur.log .git/syncalibur.push_state "${S}/alerts"
  # shellcheck disable=SC2016
  app 'command() { [[ "$*" != "-v go" ]] && builtin command "$@"; }
    ensure_go_engine() { return 1; }; commit_changes; echo "rc=$?"; commit_changes; echo "rc=$?"' > "${S}/out" 2>&1
  expect "return codes: $(cat "${S}/out")" test "$(grep -c 'rc=1' "${S}/out")" = 2
  expect "something was committed" test "$(git rev-list --count HEAD)" = 1
  expect "the log does not say what to do" logged "Install Go"
  expect "logged more than once" test "$(log_count "Nothing is committed")" = 1
  expect "$(alerts) alerts instead of 1" test "$(alerts)" = 1
  expect "state is '$(state)'" test "$(state)" = BLOCKED_SHIELD
  touch .git/syncalibur.noshield
  app 'ensure_go_engine() { return 1; }; commit_changes' > "${S}/out" 2>&1 || die "'shield off' does not help: $(cat "${S}/out")"
  expect "a.md is missing with the shield off" in_head a.md
  expect "state is still '$(state)'" test -z "$(state)"
}

test_killed_engine_holds_everything() {
  leak k.conf
  engine_wrapper 'kill -9 $$'
  commits 1
  engine_wrapper 'echo "all fine"; exit 0' # an old engine: does not know --quarantine-file
  commits 1
  # Killed in the second scan only
  # shellcheck disable=SC2016
  engine_wrapper '[[ "$*" == *--staged-only* ]] && kill -9 $$; exec "$REAL" "$@"'
  echo x > a.md
  commits 1
  expect "something was committed" test "$(git rev-list --count HEAD)" = 1
  unset TEST_ENGINE
  commits 0
  expect "a.md is missing" in_head a.md
}

# ------------------------------------------------------------------ syntax and conflict holds

test_unfinished_file_does_not_hold_the_others() {
  echo '{"a":' > x.json
  echo x > n.md
  echo 'int x;' > main.c
  commits 0
  expect "n.md is missing" in_head n.md
  expect "main.c is missing" in_head main.c
  expect "x.json was committed" not in_head x.json
  expect "x.json is not in the log" logged "[SYNTAX HOLD] 'x.json'"
  expect "state is '$(state)'" test "$(state)" = BLOCKED_SYNTAX
  commits 2
  set_cfg 'SYNCALIBUR_PROTECT_SYNTAX="false"'
  commits 0
  expect "PROTECT_SYNTAX=false is ignored" in_head x.json
}

test_state_clears_when_the_hold_ends() {
  echo '{"a":' > x.json
  leak k.conf
  commits 2
  expect "state is '$(state)'" test "$(state)" = BLOCKED_SHIELD
  app 'record_push_state IN_SYNC all' || die "record_push_state"
  expect "a push by another process hid the hold" test "$(state)" = BLOCKED_SHIELD
  echo '{"a":1}' > x.json
  rm k.conf
  commits 0
  expect "state is still '$(state)'" test -z "$(state)"
  expect "the failure report is still there" test ! -e .git/syncalibur.failure
  # Deleting the file is enough, with nothing left to commit
  leak k.conf
  commits 2
  rm k.conf
  app 'has_changes_in_scope' && die "there are changes"
  expect "state is still '$(state)' after the file was deleted" test -z "$(state)"
}

test_syntax_alert_has_no_source_text() {
  printf 'PW = "hunter2-S3cr\n' > c.py
  commits 2
  expect "c.py is not held" test "$(state)" = BLOCKED_SYNTAX
  expect "source text in the log" not grep -rq "hunter2" .git/syncalibur.log .git/syncalibur.failure "${S}/alerts"
}

test_unmerged_file_without_a_merge() {
  echo base > a.md && git add a.md && git commit -qm base
  echo stashed > a.md && git stash -q
  echo mine > a.md && git add a.md && git commit -qm mine
  git stash pop > /dev/null 2>&1 && die "expected a conflict"
  echo x > b.md
  commits 0
  expect "b.md is missing" in_head b.md
  expect "conflict markers were committed" not in_history "<<<<<<<"
  expect "a.md lost its text" grep -q stashed a.md
  expect "a.md was changed in HEAD" head_is a.md mine
}

# ------------------------------------------------------------------ things that go wrong while committing

test_hanging_hook_is_stopped() {
  set_cfg 'SYNCALIBUR_COMMIT_TIMEOUT=2'
  hook pre-commit "echo \$\$ > '${S}/hook.pid'; echo waiting for you; read -r _ < /dev/null; sleep 300"
  echo x > a.md
  echo 'int x;' > main.c
  SECONDS=0
  commits 1
  expect "took ${SECONDS}s" test "${SECONDS}" -lt $(( 20 * SCALE ))
  expect "the log does not say why" logged "stopped after 2s"
  expect "the hook is still running" not kill -0 "$(cat "${S}/hook.pid")" 2> /dev/null
  expect "a lock was left behind" test -z "$(find .git -name '*.lock')"
  rm .git/hooks/pre-commit
  commits 0
  expect "something was left behind" clean
}

test_failing_hook_is_reported() {
  hook pre-commit "echo 'lint: line 3 is ugly' >&2; exit 1"
  echo x > a.md
  # shellcheck disable=SC2016
  app 'commit_changes; echo "rc=$?"; commit_changes; echo "rc=$?"' > "${S}/out" 2>&1
  expect "return codes: $(cat "${S}/out")" test "$(grep -c '^rc=1' "${S}/out")" = 2
  expect "the hook's words are not in the log" logged "lint: line 3 is ugly"
  expect "$(alerts) alerts instead of 1" test "$(alerts)" = 1
}

# One group is refused, the others go
test_hook_refuses_one_group() {
  hook pre-commit "git diff --cached --name-only | grep -q '\.c$' && exit 1; exit 0"
  echo x > a.md
  echo 'int x;' > main.c
  commits 0
  expect "a.md is missing" in_head a.md
  expect "main.c was committed" not in_head main.c
  rm .git/hooks/pre-commit
  commits 0
  expect "something was left behind" clean
}

test_formatting_hook_leaves_a_clean_tree() {
  hook pre-commit "for f in \$(git diff --cached --name-only -- '*.md'); do echo formatted >> \"\$f\"; git add \"\$f\"; done"
  echo x > a.md
  echo 'int x;' > main.c
  commits 0
  expect "HEAD does not have the hook's version" head_is a.md $'x\nformatted'
  expect "the tree is not clean" clean
}

# smart-stage left a file out of its plan
test_incomplete_plan() {
  # shellcheck disable=SC2016
  engine_wrapper 'if [[ "$1" == smart-stage ]]; then printf "G\0one\0docs\0001\0a.md\0G\0two\0feat\0001\0main.c\0"; exit 0; fi
  exec "$REAL" "$@"'
  echo x > a.md
  echo x > "b c.md"
  echo 'int x;' > main.c
  commits 0
  expect "something was left behind" clean
}

test_killed_half_way() {
  # The second commit never ends
  hook pre-commit "[ -e '${S}/first' ] && { echo \$PPID > '${S}/git.pid'; sleep 300; }; touch '${S}/first'; exit 0"
  echo x > a.md
  echo 'int x;' > main.c
  echo v1 > staged-only.md
  # shellcheck disable=SC2016
  app 'echo $$ > "${S}/app.pid"; commit_changes' > "${S}/out" 2>&1 &
  wait_for 20 "the second commit" test -s "${S}/git.pid"
  kill -KILL "$(cat "${S}/app.pid")" "$(cat "${S}/git.pid")"
  expect "the staged files are gone" test -n "$(git diff --cached --name-only)"
  rm .git/hooks/pre-commit
  commits 0
  expect "something was left behind" clean
  expect "a.md is missing" in_head a.md
  expect "main.c is missing" in_head main.c
}

# Somebody commits between the scan and our commit: theirs must stay
test_commit_by_somebody_else_meanwhile() {
  # shellcheck disable=SC2016
  engine_wrapper 'if [[ "$1" == smart-stage && ! -e "$S/once" ]]; then
    touch "$S/once"; echo theirs > theirs.md; git add theirs.md; git commit -qm theirs -- theirs.md
  fi
  exec "$REAL" "$@"'
  echo x > a.md
  echo 'int x;' > main.c
  commits 1
  expect "their commit was undone" in_head theirs.md
  commits 0
  expect "their commit was undone afterwards" in_head theirs.md
  expect "a.md is missing" in_head a.md
  expect "something was left behind" clean
}

test_two_at_the_same_time() {
  hook pre-commit "sleep 0.3"
  local i
  for i in 1 2 3 4 5 6; do echo "${i}" > "${i}.md"; echo "int x${i};" > "${i}.c"; done
  # shellcheck disable=SC2016
  app 'commit_changes' > "${S}/out1" 2>&1 & local one=$!
  # shellcheck disable=SC2016
  app 'commit_changes "by hand"' > "${S}/out2" 2>&1 & local two=$!
  wait "${one}" "${two}"
  expect "something was left behind" clean
  expect "a commit failed: $(cat "${S}/out1" "${S}/out2")" not grep -q "✕" "${S}/out1" "${S}/out2"
  expect "the lock is still there" test ! -e .git/syncalibur.commit
}

test_dead_owner_of_the_commit_lock() {
  mkdir .git/syncalibur.commit
  bash -c 'echo $$' > .git/syncalibur.commit/pid
  echo x > a.md
  commits 0
}

# ------------------------------------------------------------------ snapshot

test_snapshot_sees_content() {
  echo 1 > README.md
  echo 1 > $'new\nfile, "x".md'
  local a b c d
  a="$(app snapshot)"
  b="$(app snapshot)"
  expect "it differs without a change" test "${a}" = "${b}"
  sleep 0.01
  echo 2 > README.md # same size, same status line
  c="$(app snapshot)"
  expect "a second edit of the same file is not visible" test "${b}" != "${c}"
  echo 22 > $'new\nfile, "x".md'
  d="$(app snapshot)"
  expect "an edit of an untracked file is not visible" test "${c}" != "${d}"
}

# ------------------------------------------------------------------ locks

old() {
  local ts=$(( $(date +%s) - ${2:-1200} )) stamp
  stamp="$(date -d "@${ts}" '+%Y%m%d%H%M.%S' 2>/dev/null || date -r "${ts}" '+%Y%m%d%H%M.%S')"
  touch -t "${stamp}" "$1"
}

test_stale_locks_are_removed() {
  git branch feature/x
  local f
  for f in index.lock HEAD.lock packed-refs.lock refs/heads/main.lock refs/heads/feature/x.lock; do
    : > ".git/${f}"
    old ".git/${f}"
  done
  app 'repo_busy' && die "still busy"
  expect "left: $(find .git -name '*.lock')" test -z "$(find .git -name '*.lock')"
  : > .git/index.lock
  old .git/index.lock 300
  expect "a five minute old lock was removed" test "$(app repo_busy)" = index.lock
}

test_lock_of_an_open_commit_editor() {
  hook editor "echo \$PPID > '${S}/git.pid'; exec sleep 300"
  echo 2 > README.md
  GIT_EDITOR="${A}/.git/hooks/editor" git commit -a > /dev/null 2>&1 &
  PIDS+=("$!")
  wait_for 10 "the editor" test -s "${S}/git.pid"
  PIDS+=("$(cat "${S}/git.pid")")
  expect "git holds no lock" test -e .git/index.lock
  old .git/index.lock 7200
  expect "the live lock was removed" test "$(app repo_busy)" = index.lock
}

test_reader_does_not_keep_a_lock() {
  expect "'git log' counts as a lock holder" not app 'git_process_matters "${REPO_ROOT}" log "${REPO_ROOT}"'
  expect "'git commit' does not" app 'git_process_matters "${REPO_ROOT}/sub" commit "${REPO_ROOT}"'
  expect "a neighbour with the same prefix does" not app 'git_process_matters "${REPO_ROOT}2" commit "${REPO_ROOT}"'
  expect "wrong subcommand" test "$(app 'git_subcommand /bin/sh /usr/bin/git -C /x -c a=b --no-pager commit -a')" = commit
}

# ------------------------------------------------------------------ config merges, branch name

# conflict <base> <ours> <theirs>: leaves a merge that stopped at .syncalibur
conflict() {
  printf '%s\n' "$1" > .syncalibur && git add .syncalibur && git commit -qm base
  git checkout -qb other
  printf '%s\n' "$3" > .syncalibur && git commit -qam theirs
  git checkout -q main
  printf '%s\n' "$2" > .syncalibur && git commit -qam ours
  git merge other > /dev/null 2>&1 && die "expected a conflict"
  return 0
}

test_config_merge_keeps_every_key() {
  conflict $'# mine\nMODE="autopilot"\nBIDIRECTIONAL=false\nPOLL_INTERVAL=3\nREMOTE=origin' \
    $'# mine\nMODE="autopilot"\nBIDIRECTIONAL=false\nPOLL_INTERVAL=5\nREMOTE=origin\n# new here\nAUTO_TIDY=true' \
    $'# mine\nMODE="autopilot"\nBIDIRECTIONAL=false\nPOLL_INTERVAL=7\nAUTO_PR=true'
  app 'auto_resolve_config_conflicts' && die "it finished a merge that the user started"
  expect "the user's merge is over" test -e .git/MERGE_HEAD
  touch .git/syncalibur.merging
  app 'repo_busy' && die "still busy"
  local want=$'# mine\nMODE="autopilot"\nBIDIRECTIONAL=false\nPOLL_INTERVAL=7\n# new here\nAUTO_TIDY=true\nAUTO_PR=true'
  expect "wrong result: $(git show HEAD:.syncalibur)" test "$(git show HEAD:.syncalibur | sort)" = "$(sort <<< "${want}")"
  expect "the first lines moved" test "$(git show HEAD:.syncalibur | head -n 3)" = "$(head -n 3 <<< "${want}")"
}

test_config_merge_manual_wins() {
  conflict 'MODE="idle"' $'MODE="manual"\nBURST_COOLDOWN=1' $'SYNCALIBUR_MODE="autopilot"\nBURST_COOLDOWN=2'
  touch .git/syncalibur.merging
  app 'auto_resolve_config_conflicts' || die "not resolved"
  expect "wrong result: $(cat .syncalibur)" test "$(sort .syncalibur)" = $'BURST_COOLDOWN=2\nMODE="manual"'
}

test_config_merge_not_with_other_conflicts() {
  echo base > "a b.md" && git add . && git commit -qm base2
  git checkout -qb other && echo theirs > "a b.md" && echo 'MODE="manual"' > .syncalibur && git add . && git commit -qm t
  git checkout -q main && echo ours > "a b.md" && echo 'MODE="autopilot"' > .syncalibur && git add . && git commit -qm o
  git merge other > /dev/null 2>&1
  touch .git/syncalibur.merging
  app 'auto_resolve_config_conflicts' && die "resolved a conflict in a note"
  expect "the merge is over" test -e .git/MERGE_HEAD
}

test_config_merge_in_a_rebase() {
  conflict 'POLL_INTERVAL=1' 'POLL_INTERVAL=2' 'POLL_INTERVAL=3'
  git merge --abort
  printf 'POLL_INTERVAL=4\n' > .syncalibur && git commit -qam ours2
  touch .git/syncalibur.merging
  git rebase other > /dev/null 2>&1 && die "expected a conflict"
  app 'auto_resolve_config_conflicts' || die "not resolved"
  expect "the rebase is not over" test ! -d .git/rebase-merge
  expect "wrong result: $(cat .syncalibur)" test "$(cat .syncalibur)" = "POLL_INTERVAL=4"
}

test_tag_named_like_the_branch() {
  git tag main
  expect "branch is '$(app get_branch)'" test "$(app get_branch)" = main
}

test_push_state_is_one_line() {
  app 'record_push_state FAILED "$(printf "a\nb|c")"'
  local lines
  lines="$(wc -l < .git/syncalibur.push_state | tr -d ' ')"
  expect "${lines} lines" test "${lines}" -eq 1
  expect "details got lost" grep -q 'a b|c$' .git/syncalibur.push_state
  app 'record_push_state BLOCKED_CONFLICT "story.txt"; get_push_status_summary' > "${S}/out"
  expect "a conflict is not shown: $(cat "${S}/out")" grep -qi conflict "${S}/out"
}

# ------------------------------------------------------------------ speed

test_many_files() {
  local i
  mkdir -p notes/deep
  for (( i = 0; i < 2000; i++ )); do echo "note ${i}" > "notes/deep/n${i}.txt"; done
  SECONDS=0
  commits 0
  echo "    2000 files in ${SECONDS}s"
  expect "2000 files took ${SECONDS}s" test "${SECONDS}" -lt $(( 15 * SCALE ))
  expect "something was left behind" clean
}

# ------------------------------------------------------------------ runner

list_tests() { declare -F | sed -n 's/^declare -f test_//p'; }

if [[ "${1:-}" == "--list" ]]; then
  list_tests
  exit 0
fi

# Internal: one test in its own process
if [[ -n "${E2E_CHILD:-}" ]]; then
  TEST="$1"
  trap teardown EXIT
  trap 'exit 130' INT TERM
  setup
  "test_${TEST}"
  exit 0
fi

mapfile -t ALL < <(list_tests)
TESTS=("$@")
(( ${#TESTS[@]} )) || TESTS=("${ALL[@]}")
for t in "${TESTS[@]}"; do
  declare -F "test_${t}" > /dev/null || { echo "unknown test '${t}' (see --list)" >&2; exit 2; }
done

E2E_TMP="$(mktemp -d "${TMPDIR:-/tmp}/syncalibur-commit.XXXXXX")"
E2E_TMP="$(cd "${E2E_TMP}" && pwd -P)"
export E2E_TMP E2E_APP="${E2E_TMP}/app"

declare -A RUNNING=() STARTED=() # pid -> test, test -> start time
cleanup() {
  local pid
  trap - EXIT INT TERM
  for pid in "${!RUNNING[@]}"; do kill -TERM "${pid}" 2>/dev/null; done
  for pid in "${!RUNNING[@]}"; do wait "${pid}" 2>/dev/null; done
  if [[ -n "${E2E_KEEP:-}" ]]; then
    echo "sandboxes kept in ${E2E_TMP}"
  else
    rm -rf "${E2E_TMP:?}"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

mkdir -p "${E2E_APP}/bin"
cp -R "${ROOT}/go.mod" "${ROOT}/cmd" "${E2E_APP}/"
(cd "${E2E_APP}" && go build -ldflags="-s -w" -o bin/syncalibur ./cmd/syncalibur-engine) || { echo "engine build failed" >&2; exit 2; }
ln -s syncalibur "${E2E_APP}/bin/syncalibur-engine"
# Everything up to the point where the script looks at its command
sed '/^if (( HELP_REQUESTED )); then$/,$d' "${ROOT}/syncalibur.sh" > "${E2E_APP}/functions.sh"
# shellcheck disable=SC2016
printf '%s\n' 'GO_ENGINE_BIN="${TEST_ENGINE:-${GO_ENGINE_BIN}}"' \
  'send_webhook_notification() { printf "%s|" "$@" | tr "\n" " " >> "${S}/alerts"; echo >> "${S}/alerts"; }' >> "${E2E_APP}/functions.sh"

JOBS="${E2E_JOBS:-$(nproc 2>/dev/null || echo 4)}"
pass=0
failed=()

# Waits for one test to end and prints its result
reap() {
  local pid t rc=0
  while true; do
    for pid in "${!RUNNING[@]}"; do
      kill -0 "${pid}" 2>/dev/null && continue
      wait "${pid}" || rc=$?
      t="${RUNNING[$pid]}"
      unset "RUNNING[$pid]"
      if (( rc == 0 )); then
        pass=$(( pass + 1 ))
        printf 'PASS  %-36s %3ss\n' "${t}" "$(( SECONDS - STARTED[$t] ))"
      else
        failed+=("${t}")
        printf 'FAIL  %-36s %3ss\n' "${t}" "$(( SECONDS - STARTED[$t] ))"
        cat "${E2E_TMP}/${t}.out"
      fi
      return 0
    done
    sleep 0.1
  done
}

for t in "${TESTS[@]}"; do
  while (( ${#RUNNING[@]} >= JOBS )); do reap; done
  STARTED["${t}"]=${SECONDS}
  E2E_CHILD=1 "${BASH}" "${SELF}" "${t}" > "${E2E_TMP}/${t}.out" 2>&1 < /dev/null &
  RUNNING[$!]="${t}"
done
while (( ${#RUNNING[@]} > 0 )); do reap; done

echo
echo "${pass} passed, ${#failed[@]} failed (${SECONDS}s)"
if (( ${#failed[@]} > 0 )); then
  printf '  FAIL %s\n' "${failed[@]}"
  exit 1
fi
