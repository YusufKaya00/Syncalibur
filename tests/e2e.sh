#!/usr/bin/env bash
# End-to-end tests: real daemons, two clones ("machines" a and b), one local remote per test.
#
#   tests/e2e.sh                 run everything (parallel)
#   tests/e2e.sh <name>...       run only these tests
#   tests/e2e.sh --list          list test names
#
#   E2E_JOBS=N    tests at once (default: twice the CPU count)
#   E2E_SCALE=N   multiply every deadline by N (slow machines)
#   E2E_KEEP=1    keep the sandboxes
#
# Needs bash >= 4.3, git (with git-daemon), ps, coreutils and go. No network: remotes are `git daemon` on
# 127.0.0.1, because Syncalibur probes the remote's TCP port before every push. HOME is a temp directory, and
# ssh/gh/glab/curl are stubs that fail.
#
# Tests under "Regressions" reproduce known bugs: each states the behaviour a user expects, so it fails until fixed.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SELF="${ROOT}/tests/$(basename "${BASH_SOURCE[0]}")"
SCALE="${E2E_SCALE:-1}"

# ------------------------------------------------------------------ processes

children_of() {
  local pid ppid
  while read -r pid ppid; do
    [[ "${ppid}" == "$1" ]] && printf '%s\n' "${pid}"
  done < <(ps -A -o pid=,ppid=)
}

kill_tree() {
  local sig="$1" pid="$2" child
  # Stop the parent first, so that it can't start a new child while its tree is walked
  kill -STOP "${pid}" 2>/dev/null || return 0
  for child in $(children_of "${pid}"); do
    kill_tree "${sig}" "${child}"
  done
  kill "-${sig}" "${pid}" 2>/dev/null
  kill -CONT "${pid}" 2>/dev/null
  return 0
}

# ------------------------------------------------------------------ assertions

die() {
  echo "    ✕ $*"
  exit 1
}

# wait_for <seconds> <what> <command...>: poll until the command succeeds
wait_for() {
  local secs=$(( $1 * SCALE )) what="$2" end
  shift 2
  end=$(( SECONDS + secs ))
  until "$@"; do
    (( SECONDS < end )) || die "timed out after ${secs}s: ${what}"
    sleep 0.1
  done
}

# holds_for <seconds> <what> <command...>: the command must stay true
holds_for() {
  local end=$(( SECONDS + $1 )) what="$2"
  shift 2
  while (( SECONDS < end )); do
    "$@" || die "did not hold: ${what}"
    sleep 0.2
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
declare -A DAEMON=() LOG_MARK=()

setup() {
  S="${E2E_TMP}/${TEST}"
  mkdir -p "${S}/home/.local/bin" "${S}/tmp"
  export HOME="${S}/home" TMPDIR="${S}/tmp" XDG_CONFIG_HOME="${S}/home/.config" XDG_STATE_HOME="${S}/home/.state"
  export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 LC_ALL=C.UTF-8 TERM=dumb
  export SYNCALIBUR_FLEET_LIST="${S}/repos.list"
  unset DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS JOURNAL_STREAM GH_TOKEN GITHUB_TOKEN GITLAB_TOKEN "${!GIT_AUTHOR_@}" "${!GIT_COMMITTER_@}"
  cat > "${HOME}/.gitconfig" <<'EOF'
[user]
	name = E2E
	email = e2e@example.invalid
[init]
	defaultBranch = main
[pull]
	rebase = false
EOF
  local stub
  for stub in ssh gh glab curl notify-send; do
    printf '#!/bin/sh\nexit 1\n' > "${HOME}/.local/bin/${stub}"
    chmod +x "${HOME}/.local/bin/${stub}"
  done

  R="${S}/srv/notes.git"
  git init -q --bare "${R}"
  net_up
  git clone -q "${REMOTE_URL}" "${S}/seed" 2>/dev/null
  printf '# notes\n' > "${S}/seed/README.md"
  git -C "${S}/seed" add -A
  git -C "${S}/seed" commit -qm "docs: seed"
  git -C "${S}/seed" push -q origin main 2>/dev/null
  clone a "${S}/a"
  clone b "${S}/b"
}

# clone <machine> <path>: a clone with its own fast config
declare -A DIR=()
clone() {
  git clone -q "${REMOTE_URL}" "$2" 2>/dev/null
  DIR["$1"]="$2"
  cat > "${S}/$1.env" <<EOF
SYNCALIBUR_REPO_PATH="$2"
SYNCALIBUR_POLL_INTERVAL=1
SYNCALIBUR_DEBOUNCE_WAIT=1
SYNCALIBUR_BURST_COOLDOWN=1
SYNCALIBUR_PULL_INTERVAL=2
SYNCALIBUR_RETRY_BASE=1
SYNCALIBUR_RETRY_MAX=2
SYNCALIBUR_ALERT_TERMINAL="false"
SYNCALIBUR_SELF_AUTO_UPDATE="false"
EOF
}

port_open() { (exec 3<> "/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# Start (or restart) the remote's server
NET_PID="" PORT=""
net_up() {
  local try
  for try in {1..20}; do
    [[ -n "${PORT}" ]] || PORT=$(( 20000 + (RANDOM * 32768 + RANDOM) % 40000 ))
    if ! port_open "${PORT}"; then
      git daemon --reuseaddr --listen=127.0.0.1 --port="${PORT}" --base-path="${S}/srv" --export-all \
        --enable=receive-pack "${S}/srv" > "${S}/net.log" 2>&1 &
      NET_PID=$!
      PIDS+=("${NET_PID}")
      for _ in {1..50}; do
        port_open "${PORT}" && break
        kill -0 "${NET_PID}" 2>/dev/null || break
        sleep 0.1
      done
      if kill -0 "${NET_PID}" 2>/dev/null; then
        REMOTE_URL="git://127.0.0.1:${PORT}/notes.git"
        return 0
      fi
    fi
    # A clone already points at a fixed port; only the first start may pick another one
    [[ -d "${S}/a" ]] || PORT=""
    sleep 0.2
  done
  die "could not start git daemon (try ${try})"
}

net_down() {
  kill_tree KILL "${NET_PID}"
  wait "${NET_PID}" 2>/dev/null
  wait_for 5 "the remote's port to close" not port_open "${PORT}"
}

# sync <machine> <args...>: the CLI, from inside that clone
sync() {
  local m="$1"
  shift
  (cd "${DIR[$m]}" && SYNCALIBUR_CONFIG="${S}/${m}.env" bash "${E2E_APP}/syncalibur.sh" "$@")
}

log_of() { printf '%s/.git/syncalibur.log\n' "${DIR[$1]}"; }

logged() { grep -qF -- "$2" "$(log_of "$1")" 2>/dev/null; }

# logged_new: like logged, but only lines written since the last mark
mark() { LOG_MARK["$1"]="$(cat "$(log_of "$1")" 2>/dev/null | wc -c | tr -d ' ')"; }
logged_new() { tail -c "+$(( ${LOG_MARK[$1]:-0} + 1 ))" "$(log_of "$1")" 2>/dev/null | grep -qF -- "$2"; }

start() {
  local m
  for m in "$@"; do
    mark "${m}"
    # shellcheck disable=SC2094
    (cd "${DIR[$m]}" && SYNCALIBUR_CONFIG="${S}/${m}.env" exec bash "${E2E_APP}/syncalibur.sh" run) \
      > "${S}/${m}.out" 2>&1 < /dev/null &
    DAEMON["${m}"]=$!
    PIDS+=("$!")
  done
  for m in "$@"; do
    wait_for 20 "daemon ${m} to start" logged_new "${m}" "Poll: "
  done
}

stop() {
  kill -TERM "${DAEMON[$1]}" 2>/dev/null
  wait_for 10 "daemon $1 to stop" not kill -0 "${DAEMON[$1]}" 2>/dev/null
}

set_cfg() { printf '%s\n' "$2" >> "${S}/$1.env"; }

teardown() {
  local rc=$? pid m
  trap - EXIT
  exec 2>/dev/null # no "Killed" job messages
  for pid in "${PIDS[@]}"; do
    kill_tree KILL "${pid}"
  done
  if (( rc != 0 )); then
    for m in "${!DIR[@]}"; do
      [[ -f "$(log_of "${m}")" ]] || continue
      echo "    --- daemon ${m}: log tail"
      tail -n 25 "$(log_of "${m}")" | sed 's/^/    | /'
      echo "    --- ${m}: git status"
      git -C "${DIR[$m]}" status --short --branch 2>&1 | head -n 10 | sed 's/^/    | /'
    done
  fi
  exit "${rc}"
}

# ------------------------------------------------------------------ state helpers

head_of() { git -C "$1" rev-parse -q --verify "${2:-HEAD}" 2>/dev/null; }
on_remote() { git -C "${R}" cat-file -e "main:$1" 2>/dev/null; }
remote_is() { [[ "$(git -C "${R}" show "main:$1" 2>/dev/null)" == "$2" ]]; }
file_is() { [[ "$(cat -- "${DIR[$1]}/$2" 2>/dev/null)" == "$3" ]]; }
gone() { [[ ! -e "${DIR[$1]}/$2" ]]; }
clean() { [[ -z "$(git -C "${DIR[$1]}" --no-optional-locks status --porcelain 2>&1)" ]]; }

converged() {
  local want m
  want="$(head_of "${R}" refs/heads/main)" || return 1
  for m in "$@"; do
    [[ "$(head_of "${DIR[$m]}")" == "${want}" ]] && clean "${m}" || return 1
  done
}

# Was this text ever pushed, in any commit on any branch?
ever_pushed() { git -C "${R}" log --all -p --format= 2>/dev/null | grep -qF -- "$1"; }
path_ever_pushed() { [[ -n "$(git -C "${R}" log --all --format=%h -- "$1" 2>/dev/null)" ]]; }

# Seed the remote and both clones with a file, before any daemon runs
seed() {
  printf '%s\n' "$2" > "${DIR[a]}/$1"
  git -C "${DIR[a]}" add -- "$1"
  git -C "${DIR[a]}" commit -qm "seed $1"
  git -C "${DIR[a]}" push -q origin main 2>/dev/null
  git -C "${DIR[b]}" pull -q --ff-only 2>/dev/null
  remote_is "$1" "$2" || die "seeding $1 failed"
}

# Both machines change line 2 of story.txt; b finds out when it pulls. Leaves b blocked.
make_conflict() {
  seed story.txt $'one\ntwo\nthree'
  start a b
  sync b pause > /dev/null
  wait_for 10 "b to pause" logged b "Paused by user"
  printf 'one\nfrom b\nthree\n' > "${DIR[b]}/story.txt"
  printf 'one\nfrom a\nthree\n' > "${DIR[a]}/story.txt"
  wait_for 25 "a's edit on the remote" remote_is story.txt $'one\nfrom a\nthree'
  sync b resume > /dev/null
  wait_for 25 "b to report the conflict" logged b "Merge conflict"
}

# ------------------------------------------------------------------ tests

test_push_edit() {
  start a
  echo "hello" > "${DIR[a]}/hello.txt"
  wait_for 25 "hello.txt on the remote" remote_is hello.txt hello
  echo "hello again" > "${DIR[a]}/hello.txt"
  wait_for 25 "the second edit on the remote" remote_is hello.txt "hello again"
  wait_for 10 "a to settle" converged a
}

test_push_edit_polling() {
  set_cfg a 'SYNCALIBUR_USE_FS_EVENTS="false"'
  test_push_edit
  expect "the daemon did not run in polling mode" logged a "watcher: polling"
}

test_two_way() {
  start a b
  echo "from a" > "${DIR[a]}/a.txt"
  wait_for 25 "a.txt to reach b" file_is b a.txt "from a"
  echo "from b" > "${DIR[b]}/b.txt"
  wait_for 25 "b.txt to reach a" file_is a b.txt "from b"
  wait_for 15 "a and b to converge" converged a b
}

test_simultaneous_different_files() {
  start a b
  local i
  for i in 1 2 3; do
    echo "a${i}" > "${DIR[a]}/a${i}.txt"
    echo "b${i}" > "${DIR[b]}/b${i}.txt"
  done
  wait_for 40 "a and b to have all six files" eval \
    'file_is a b1.txt b1 && file_is a b3.txt b3 && file_is b a1.txt a1 && file_is b a3.txt a3'
  wait_for 20 "a and b to converge" converged a b
}

test_simultaneous_different_hunks() {
  seed list.txt "$(printf 'line %s\n' {1..20})"
  start a b
  sed -i.orig 's/^line 2$/line 2 from a/' "${DIR[a]}/list.txt" && rm "${DIR[a]}/list.txt.orig"
  sed -i.orig 's/^line 19$/line 19 from b/' "${DIR[b]}/list.txt" && rm "${DIR[b]}/list.txt.orig"
  local want
  want="$(printf 'line %s\n' {1..20} | sed 's/^line 2$/line 2 from a/; s/^line 19$/line 19 from b/')"
  wait_for 40 "both hunks on a" file_is a list.txt "${want}"
  wait_for 20 "both hunks on b" file_is b list.txt "${want}"
  wait_for 20 "a and b to converge" converged a b
}

test_conflict_loses_nothing() {
  make_conflict
  expect "b's own text is gone from its working tree" file_is b story.txt $'one\nfrom b\nthree'
  expect "b's own text is not in b's history" grep -q "from b" <(git -C "${DIR[b]}" show HEAD:story.txt)
  expect "a's text is gone from a" file_is a story.txt $'one\nfrom a\nthree'
  holds_for 5 "the remote keeps a's text" remote_is story.txt $'one\nfrom a\nthree'
  expect "conflict markers were pushed" not ever_pushed "<<<<<<<"
  # a keeps working while b is stuck
  echo "still alive" > "${DIR[a]}/other.txt"
  wait_for 25 "a to keep pushing" remote_is other.txt "still alive"
}

test_conflict_is_reported() {
  make_conflict
  local out
  out="$(sync b status --static 2>&1)"
  expect "'status --static' does not mention the conflict" grep -qi "conflict" <<< "${out}"
  expect "push_state is not BLOCKED_CONFLICT" grep -q "^BLOCKED_CONFLICT" "${DIR[b]}/.git/syncalibur.push_state"
  expect "'status --static' claims IN SYNC during a conflict" not grep -q "✓ IN SYNC" <<< "${out}"
}

test_conflict_manual_merge_resumes() {
  make_conflict
  git -C "${DIR[b]}" merge origin/main > /dev/null 2>&1 && die "expected a merge conflict"
  # Unresolved: the daemon must keep its hands off
  holds_for 4 "the half-merged file stays local" not ever_pushed "<<<<<<<"
  printf 'one\nfrom a and b\nthree\n' > "${DIR[b]}/story.txt"
  git -C "${DIR[b]}" add story.txt
  git -C "${DIR[b]}" commit -qm "merge both"
  wait_for 25 "the merged text on a" file_is a story.txt $'one\nfrom a and b\nthree'
  echo next > "${DIR[b]}/next.txt"
  wait_for 25 "b's next edit on a" file_is a next.txt next
}

test_conflict_abort_restores() {
  make_conflict
  git -C "${DIR[b]}" merge origin/main > /dev/null 2>&1 && die "expected a merge conflict"
  sync b abort > /dev/null || die "'abort' failed"
  expect "abort left MERGE_HEAD" not test -e "${DIR[b]}/.git/MERGE_HEAD"
  expect "abort lost b's text" file_is b story.txt $'one\nfrom b\nthree'
}

test_conflict_resolve_ours_resumes() {
  make_conflict
  git -C "${DIR[b]}" merge origin/main > /dev/null 2>&1 && die "expected a merge conflict"
  sync b resolve --ours > /dev/null || die "'resolve --ours' failed"
  wait_for 30 "b's version on a" file_is a story.txt $'one\nfrom b\nthree'
  wait_for 20 "a and b to converge" converged a b
}

test_offline_queue() {
  start a
  net_down
  echo one > "${DIR[a]}/one.txt"
  wait_for 25 "a local commit while offline" eval 'git -C "${DIR[a]}" cat-file -e HEAD:one.txt 2>/dev/null'
  echo two > "${DIR[a]}/two.txt"
  wait_for 25 "a second local commit while offline" eval 'git -C "${DIR[a]}" cat-file -e HEAD:two.txt 2>/dev/null'
  wait_for 15 "the offline notice" logged a "Offline Shield"
  expect "something was pushed while offline" not on_remote one.txt
  net_up
  wait_for 30 "the queue to flush" remote_is two.txt two
  expect "one.txt was not flushed" remote_is one.txt one
}

test_sigkill_restart() {
  start a
  echo before > "${DIR[a]}/before.txt"
  wait_for 25 "before.txt on the remote" on_remote before.txt
  echo during > "${DIR[a]}/during.txt"
  wait_for 10 "the daemon to see during.txt" logged_new a "Changes detected"
  kill_tree KILL "${DAEMON[a]}"
  wait "${DAEMON[a]}" 2>/dev/null
  expect "expected a stale pid file" test -s "${DIR[a]}/.git/syncalibur.pid"
  echo down > "${DIR[a]}/while-down.txt"
  start a
  wait_for 25 "the edit made during the kill" remote_is during.txt during
  wait_for 25 "the edit made while it was down" remote_is while-down.txt down
  expect "the pid file is stale" test "$(cat "${DIR[a]}/.git/syncalibur.pid")" = "${DAEMON[a]}"
}

test_second_daemon_refused() {
  start a
  local out rc=0
  out="$(sync a run 2>&1 < /dev/null)" || rc=$?
  expect "the second daemon exited 0" test "${rc}" -ne 0
  expect "no 'already running' message" grep -q "Another Syncalibur instance" <<< "${out}"
  expect "the first daemon died" kill -0 "${DAEMON[a]}"
  expect "the pid file no longer names the first daemon" test "$(cat "${DIR[a]}/.git/syncalibur.pid")" = "${DAEMON[a]}"
  echo ok > "${DIR[a]}/ok.txt"
  wait_for 25 "the first daemon to keep syncing" remote_is ok.txt ok
}

touch_ago() {
  local ts=$(( $(date +%s) - $1 )) stamp
  stamp="$(date -d "@${ts}" '+%Y%m%d%H%M.%S' 2>/dev/null || date -r "${ts}" '+%Y%m%d%H%M.%S')"
  touch -t "${stamp}" "$2"
}

test_stale_index_lock() {
  : > "${DIR[a]}/.git/index.lock"
  touch_ago 1200 "${DIR[a]}/.git/index.lock"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "x.txt on the remote despite a stale lock" remote_is x.txt x
}

test_live_index_lock() {
  start a
  # Old, but held open by a live process: a long-running git command
  exec 7> "${DIR[a]}/.git/index.lock"
  sleep 300 &
  PIDS+=("$!")
  local holder=$!
  exec 7>&-
  touch_ago 1200 "${DIR[a]}/.git/index.lock"
  echo x > "${DIR[a]}/x.txt"
  wait_for 15 "the daemon to notice the lock" logged a "Git operation in progress (index.lock)"
  holds_for 4 "a live index.lock is left alone" test -e "${DIR[a]}/.git/index.lock"
  expect "committed under a live lock" not git -C "${DIR[a]}" cat-file -e HEAD:x.txt 2>/dev/null
  kill "${holder}"
  rm "${DIR[a]}/.git/index.lock"
  wait_for 25 "sync to resume after the lock" remote_is x.txt x
}

test_shield_quarantine() {
  start a
  local key="AKIA""Q7RT2MXWN4LZ9KVB"
  printf 'aws_access_key_id = %s\n' "${key}" > "${DIR[a]}/deploy.conf"
  echo "public" > "${DIR[a]}/public.txt"
  wait_for 25 "public.txt on the remote" remote_is public.txt public
  expect "the quarantine is not in the log" logged a "Quarantined 'deploy.conf'"
  echo "more" > "${DIR[a]}/more.txt"
  wait_for 25 "a later file on the remote" remote_is more.txt more
  expect "the key was pushed" not ever_pushed "${key}"
  expect "the key was committed" not grep -qF "${key}" <(git -C "${DIR[a]}" log --all -p)
  # The secret goes away: the file must follow
  echo "aws_access_key_id = from-env" > "${DIR[a]}/deploy.conf"
  wait_for 40 "the cleaned file on the remote" remote_is deploy.conf "aws_access_key_id = from-env"
}

test_env_never_pushed() {
  start a
  echo "TOKEN=abc" > "${DIR[a]}/.env"
  mkdir "${DIR[a]}/api"
  echo "TOKEN=def" > "${DIR[a]}/api/.env.local"
  echo "ok" > "${DIR[a]}/api/ok.txt"
  echo "ok" > "${DIR[a]}/api/ok.c"
  wait_for 25 "ok.txt on the remote" on_remote api/ok.txt
  wait_for 25 "ok.c on the remote" on_remote api/ok.c
  echo "ok2" > "${DIR[a]}/ok2.txt"
  wait_for 25 "ok2.txt on the remote" on_remote ok2.txt
  expect ".env was pushed" not path_ever_pushed .env
  expect "api/.env.local was pushed" not path_ever_pushed api/.env.local
}

test_syntax_hold() {
  start a
  printf 'def f(:\n    return (1\n' > "${DIR[a]}/app.py"
  wait_for 25 "the syntax hold" logged a "[SYNTAX HOLD]"
  holds_for 3 "the broken file stays local" not on_remote app.py
  printf 'def f():\n    return 1\n' > "${DIR[a]}/app.py"
  wait_for 40 "the fixed file on the remote" remote_is app.py $'def f():\n    return 1'
  expect "the broken version was pushed" not ever_pushed "def f(:"
}

test_manual_mode() {
  printf 'MODE="manual"\n' > "${DIR[a]}/.syncalibur"
  git -C "${DIR[a]}" add .syncalibur
  git -C "${DIR[a]}" commit -qm "manual mode"
  git -C "${DIR[a]}" push -q origin main 2>/dev/null
  local before
  before="$(head_of "${DIR[a]}")"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 15 "the manual-mode notice" logged a "uncommitted changes detected"
  holds_for 5 "nothing is committed in the background" eval '[[ "$(head_of "${DIR[a]}")" == "'"${before}"'" ]]'
  sync a save "my message" > "${S}/save.out" 2>&1 || { cat "${S}/save.out"; die "'save' failed"; }
  expect "x.txt was not pushed by save" remote_is x.txt x
  expect "the custom message was not used" test "$(git -C "${R}" log -1 --format=%s main)" = "my message"
}

test_pause_resume() {
  start a
  sync a pause > /dev/null
  wait_for 10 "the pause notice" logged a "Paused by user"
  echo x > "${DIR[a]}/x.txt"
  holds_for 5 "nothing is committed while paused" not git -C "${DIR[a]}" cat-file -e HEAD:x.txt 2>/dev/null
  sync a resume > /dev/null
  wait_for 25 "x.txt after resume" remote_is x.txt x
}

test_delete_rename() {
  mkdir "${DIR[a]}/docs"
  seed old.txt "some text that git can follow"
  seed docs/dead.txt "bye"
  start a b
  mv "${DIR[a]}/old.txt" "${DIR[a]}/new name.txt"
  wait_for 30 "the rename to reach b" eval 'gone b old.txt && file_is b "new name.txt" "some text that git can follow"'
  rm -r "${DIR[a]}/docs"
  wait_for 30 "the delete to reach b" gone b docs/dead.txt
  wait_for 15 "a and b to converge" converged a b
}

test_odd_names() {
  start a b
  local -a names=("with space.txt" "türkçe ğüşiöç İI.txt" "it's.txt" 'quo"te.txt' "-dash.txt" 'back\slash.txt' "star*.txt" "[x].txt" "😀.txt")
  local n
  for n in "${names[@]}"; do
    printf 'x %s\n' "${n}" > "${DIR[a]}/${n}"
  done
  for n in "${names[@]}"; do
    wait_for 30 "'${n}' to reach b" file_is b "${n}" "x ${n}"
  done
  wait_for 15 "a and b to converge" converged a b
}

test_undo_redo() {
  start a
  echo one > "${DIR[a]}/one.txt"
  wait_for 25 "one.txt on the remote" on_remote one.txt
  local first second
  first="$(head_of "${DIR[a]}")"
  echo two > "${DIR[a]}/two.txt"
  wait_for 25 "two.txt on the remote" on_remote two.txt
  second="$(head_of "${DIR[a]}")"
  sync a undo > /dev/null || die "'undo' failed"
  expect "undo did not move HEAD back" test "$(head_of "${DIR[a]}")" = "${first}"
  expect "undo touched the working tree" file_is a two.txt two
  holds_for 3 "undo is not redone by the daemon" test "$(head_of "${DIR[a]}")" = "${first}"
  sync a redo > /dev/null || die "'redo' failed"
  expect "redo did not restore HEAD" test "$(head_of "${DIR[a]}")" = "${second}"
  expect "redo left changes" clean a
  sync a resume > /dev/null
  echo three > "${DIR[a]}/three.txt"
  wait_for 25 "sync after redo and resume" remote_is three.txt three
}

test_watch_plain() {
  start a b
  (cd "${DIR[b]}" && SYNCALIBUR_CONFIG="${S}/b.env" exec bash "${E2E_APP}/syncalibur.sh" watch --plain) > "${S}/watch.out" 2>&1 < /dev/null &
  PIDS+=("$!")
  echo from-a > "${DIR[a]}/a.txt"
  wait_for 25 "a.txt to reach b" file_is b a.txt from-a
  wait_for 10 "the pull in watch --plain" grep -q "Fast-forward pull succeeded" "${S}/watch.out"
  echo from-b > "${DIR[b]}/b.txt"
  wait_for 25 "b.txt on the remote" on_remote b.txt
  wait_for 10 "the push in watch --plain" grep -q "Push succeeded" "${S}/watch.out"
}

# ------------------------------------------------------------------ Regressions: known bugs, see each comment

# A local path is a valid git remote (USB disk, NAS mount). The liveness probe dials "<path>:22" and reports offline.
test_bug_local_path_remote() {
  git -C "${DIR[a]}" remote set-url origin "${R}"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 20 "a push to a local path remote" remote_is x.txt x
}

# After the clash shield stopped a rebase there is no merge in progress, so 'resolve --ours' has nothing to act on,
# prints success, and the conflict comes straight back.
test_bug_resolve_after_clash_shield() {
  make_conflict
  sync b resolve --ours > "${S}/resolve.out" 2>&1 || exit 0 # an honest failure is fine
  sed 's/^/    resolve: /' "${S}/resolve.out"
  wait_for 20 "b's version on the remote after 'resolve --ours' said it worked" remote_is story.txt $'one\nfrom b\nthree'
}

# The watcher only runs between cycles, and after a quiet cycle the tree is not looked at: an edit that lands
# while the daemon pushes is never committed (until some later event).
test_bug_edit_during_push() {
  printf '#!/bin/sh\nsleep 4\n' > "${R}/hooks/pre-receive"
  chmod +x "${R}/hooks/pre-receive"
  start a
  echo one > "${DIR[a]}/one.txt"
  wait_for 25 "the push to start" logged_new a "Pushing 'main'"
  sleep 1
  echo two > "${DIR[a]}/two.txt"
  wait_for 25 "one.txt on the remote" on_remote one.txt
  wait_for 25 "the edit made during the push" on_remote two.txt
}

# idle_snapshot is taken after the commit and holds only `git status` lines: a file changed again while its commit
# was being made looks like "nothing new", and so does every later edit of it.
test_bug_edit_during_commit() {
  seed diary.txt "v0"
  mkdir -p "${DIR[a]}/.git/hooks"
  printf '#!/bin/sh\nsleep 3\n' > "${DIR[a]}/.git/hooks/post-commit"
  chmod +x "${DIR[a]}/.git/hooks/post-commit"
  start a
  local before
  before="$(head_of "${DIR[a]}")"
  echo v1 > "${DIR[a]}/diary.txt"
  wait_for 25 "the commit of v1" eval '[[ "$(head_of "${DIR[a]}")" != "'"${before}"'" ]]'
  echo v2 > "${DIR[a]}/diary.txt" # the daemon is still inside 'git commit'
  wait_for 25 "the first push" logged a "Push succeeded"
  rm "${DIR[a]}/.git/hooks/post-commit"
  sleep 2
  echo v3 > "${DIR[a]}/diary.txt"
  wait_for 25 "v3 on the remote" remote_is diary.txt v3
}

# The inotify exclude list is matched against absolute paths, and an excluded event is the only trigger.
test_bug_repo_below_build_dir() {
  mkdir -p "${S}/build"
  clone c "${S}/build/notes"
  start c
  wait_for 15 "the first idle cycle" logged c "Poll: "
  sleep 3
  echo x > "${DIR[c]}/x.txt"
  wait_for 25 "an edit in a repo below a directory called build" remote_is x.txt x
}

# Tracked files in build/, dist/, vendor/, target/ never wake the daemon.
test_bug_edit_in_dist_dir() {
  mkdir "${DIR[a]}/dist"
  seed dist/site.html "<p>v1</p>"
  start a
  sleep 3
  echo "<p>v2</p>" > "${DIR[a]}/dist/site.html"
  wait_for 25 "an edit of a tracked file in dist/" remote_is dist/site.html "<p>v2</p>"
}

# smart-stage joins file names with commas and quotes names with '"' the git way; 'git add' then fails for the
# whole group, the other group commits, and the rest counts as handled.
test_bug_comma_in_name() {
  start a
  echo x > "${DIR[a]}/milk, eggs.txt"
  echo x > "${DIR[a]}/plain.txt"
  echo x > "${DIR[a]}/main.c"
  wait_for 25 "main.c on the remote" on_remote main.c
  wait_for 25 "plain.txt on the remote" on_remote plain.txt
  wait_for 5 "'milk, eggs.txt' on the remote" on_remote "milk, eggs.txt"
}

# git quotes names with '"', '\' or control characters even with core.quotePath=false; preflight then looks for a
# file with the quoted name, does not find it and skips the scan.
test_bug_shield_quoted_name() {
  start a
  local key="AKIA""Q7RT2MXWN4LZ9KVB"
  printf 'aws_access_key_id = %s\n' "${key}" > "${DIR[a]}/my \"prod\".conf"
  wait_for 25 "the daemon to handle the file" eval 'logged a Quarantined || logged a "Push succeeded"'
  expect "a key in a file with a quote in its name was pushed" not ever_pushed "${key}"
}

# Killing only the pid in the pid file (what a user, or 'stop' after 5 s, does) leaves the bash daemon running
# and holding the lock, while status says offline and start fails.
test_bug_kill9_pidfile_pid() {
  start a
  local child
  for child in $(children_of "${DAEMON[a]}"); do PIDS+=("${child}"); done
  kill -KILL "$(cat "${DIR[a]}/.git/syncalibur.pid")"
  wait "${DAEMON[a]}" 2>/dev/null
  sleep 2
  [[ -n "${child:-}" ]] && kill -0 "${child}" 2>/dev/null && echo "    the old daemon (pid ${child}) is still running; status says: $(sync a status --static 2>/dev/null | grep -oE 'OFFLINE|ONLINE' | head -n 1)"
  mark a
  (cd "${DIR[a]}" && SYNCALIBUR_CONFIG="${S}/a.env" exec bash "${E2E_APP}/syncalibur.sh" run) > "${S}/a2.out" 2>&1 < /dev/null &
  PIDS+=("$!")
  wait_for 12 "a new daemon to start after kill -9 of the pid-file pid" logged_new a "Poll: "
}

# The syntax check runs 'python3 -m py_compile', which writes __pycache__/*.pyc next to the user's file.
test_bug_pycache_litter() {
  command -v python3 > /dev/null 2>&1 || exit 0
  start a
  echo "x = 1" > "${DIR[a]}/app.py"
  wait_for 25 "app.py on the remote" on_remote app.py
  expect "the syntax check left __pycache__ in the repo" gone a __pycache__
}

# The settle wait compares `git status` lines, not content: a file that is still being written counts as settled.
test_bug_settle_ignores_content() {
  seed diary.txt "line 0"
  set_cfg a 'SYNCALIBUR_DEBOUNCE_WAIT=3'
  sed -i.orig '/DEBOUNCE_WAIT=1/d' "${S}/a.env"
  start a
  local i before
  before="$(head_of "${DIR[a]}")"
  for i in {1..20}; do
    echo "line ${i}" >> "${DIR[a]}/diary.txt"
    sleep 0.5
    [[ "$(head_of "${DIR[a]}")" == "${before}" ]] || die "committed after line ${i}, in the middle of writing (settle time 3s, a write every 0.5s)"
  done
}

# 'syncalibur check' always exits 0, so the pre-commit hook lets everything through.
test_bug_hook_blocks_secret() {
  ln -s "${E2E_APP}/syncalibur.sh" "${HOME}/.local/bin/syncalibur"
  export PATH="${HOME}/.local/bin:${PATH}" SYNCALIBUR_CONFIG="${S}/a.env"
  cd "${DIR[a]}" || die "cd"
  syncalibur hook install > /dev/null || die "'hook install' failed"
  local before
  before="$(head_of .)"
  printf 'aws_access_key_id = %s\n' "AKIA""Q7RT2MXWN4LZ9KVB" > deploy.conf
  git add deploy.conf
  git commit -qm "oops" > /dev/null 2>&1
  expect "the pre-commit hook let an AWS key through" test "$(head_of .)" = "${before}"
}

# The prepare-commit-msg hook calls 'syncalibur commit-msg', which syncalibur.sh does not know: the usage banner
# becomes the commit message.
test_bug_hook_commit_message() {
  ln -s "${E2E_APP}/syncalibur.sh" "${HOME}/.local/bin/syncalibur"
  export PATH="${HOME}/.local/bin:${PATH}" SYNCALIBUR_CONFIG="${S}/a.env"
  cd "${DIR[a]}" || die "cd"
  syncalibur hook install > /dev/null || die "'hook install' failed"
  echo x > x.txt
  git add x.txt
  GIT_EDITOR=true git commit > /dev/null 2>&1
  local msg
  msg="$(git log -1 --format=%B)"
  expect "the usage banner became the commit message" not grep -q "S Y N C A L I B U R" <<< "${msg}"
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

E2E_TMP="$(mktemp -d "${TMPDIR:-/tmp}/syncalibur-e2e.XXXXXX")"
E2E_TMP="$(cd "${E2E_TMP}" && pwd -P)"
export E2E_TMP E2E_APP="${E2E_TMP}/app"

declare -A RUNNING=() # pid -> test
cleanup() {
  local pid
  trap - EXIT INT TERM
  for pid in "${!RUNNING[@]}"; do
    kill -TERM "${pid}" 2>/dev/null
  done
  for pid in "${!RUNNING[@]}"; do
    wait "${pid}" 2>/dev/null
  done
  if [[ -n "${E2E_KEEP:-}" ]]; then
    echo "sandboxes kept in ${E2E_TMP}"
  else
    rm -rf "${E2E_TMP}"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# A private copy: running from the checkout would write syncalibur.env and bin/ into it, and watch its git repo
mkdir -p "${E2E_APP}/bin"
cp -R "${ROOT}/syncalibur.sh" "${ROOT}/go.mod" "${ROOT}/cmd" "${E2E_APP}/"
(cd "${E2E_APP}" && go build -ldflags="-s -w" -o bin/syncalibur ./cmd/syncalibur-engine) || { echo "engine build failed" >&2; exit 2; }
ln -s syncalibur "${E2E_APP}/bin/syncalibur-engine"

JOBS="${E2E_JOBS:-$(( $(nproc 2>/dev/null || echo 4) * 2 ))}" # the tests mostly wait
pass=0
failed=()
declare -A STARTED=()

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
