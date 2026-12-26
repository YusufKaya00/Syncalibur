# Harness for tests/lifecycle.sh and tests/install.sh (sourced, not run). Each test_<name> runs in its own process with
# its own HOME and its own copy of Syncalibur; systemctl, launchctl, crontab, ssh, gh, glab and curl are stubs.
#
#   tests/<file>.sh [--list | <name>...]     JOBS=N tests at once, KEEP=1 keeps the sandboxes
# shellcheck shell=bash
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

die() {
  echo "    ✕ $*"
  exit 1
}

expect() {
  local what="$1"
  shift
  "$@" || die "${what}"
}

not() { ! "$@"; }

# wait_for <seconds> <what> <command...>
wait_for() {
  local end=$(( SECONDS + $1 )) what="$2"
  shift 2
  until "$@"; do
    (( SECONDS < end )) || die "timed out: ${what}"
    sleep 0.1
  done
}

has() { [[ "$1" == *"$2"* ]] || { echo "    expected '$2' in: ${1:0:1500}"; return 1; }; }
lacks() { [[ "$1" != *"$2"* ]] || { echo "    unexpected '$2' in: ${1:0:1500}"; return 1; }; }

stub() {
  printf '#!/bin/bash\n%s\n' "$2" > "${HOME}/.local/bin/$1"
  chmod +x "${HOME}/.local/bin/$1"
}

setup() {
  S="${TEST_TMP:?}/${TEST:?}"
  mkdir -p "${S}/home/.local/bin" "${S}/tmp"
  export HOME="${S}/home" TMPDIR="${S}/tmp" S
  unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CURRENT_DESKTOP DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS JOURNAL_STREAM \
    GH_TOKEN GITHUB_TOKEN GITLAB_TOKEN EMAIL ZDOTDIR "${!GIT_@}" "${!SYNCALIBUR_@}"
  # Not inside a repository: commands would mean that one
  cd "${S}" || die cd
  export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 LC_ALL=C.UTF-8 TERM=dumb SHELL=/bin/bash
  export SYNCALIBUR_ALERT_TERMINAL=false SYNCALIBUR_SELF_AUTO_UPDATE=false
  # The sandbox HOME would mean a cold build cache for every test
  export GOCACHE="${TEST_GOCACHE}" GOPATH="${TEST_TMP}/gopath" GOTOOLCHAIN=local GOFLAGS=-buildvcs=false
  git config --file "${HOME}/.gitconfig" user.name Tester
  git config --file "${HOME}/.gitconfig" user.email tester@example.invalid
  git config --file "${HOME}/.gitconfig" init.defaultBranch main
  local name
  for name in ssh gh glab curl notify-send systemctl launchctl loginctl; do stub "${name}" 'exit 1'; done
  stub crontab 'case "$1" in
    -l) cat "$HOME/crontab" 2>/dev/null || { echo "no crontab for tester" >&2; exit 1; } ;;
    -r) rm -f "${HOME:?}/crontab" ;;
    -) cat > "$HOME/crontab" ;;
  esac'
}

# app: this test's own copy of Syncalibur with a built engine
app() {
  cp -Rp "${TEST_TMP}/app" "${S}/app"
  APP="${S}/app"
}

repo() {
  mkdir -p "$1"
  git -C "$1" init -q
  echo "# notes" > "$1/README.md"
  git -C "$1" add -A
  git -C "$1" commit -qm "docs: seed"
}

# config <repo> [line...]: writes a.env with fast timings and uses it
config() {
  export SYNCALIBUR_CONFIG="${S}/a.env"
  {
    printf 'SYNCALIBUR_REPO_PATH="%s"\n' "$1"
    printf 'SYNCALIBUR_%s=1\n' POLL_INTERVAL DEBOUNCE_WAIT BURST_COOLDOWN RETRY_BASE
    printf 'SYNCALIBUR_%s=2\n' PULL_INTERVAL RETRY_MAX
    shift
    if (( $# )); then printf '%s\n' "$@"; fi
  } > "${SYNCALIBUR_CONFIG}"
}

sc() { bash "${APP}/syncalibur.sh" "$@"; }

# in_script <code>: runs code with all of syncalibur.sh's functions and settings loaded, as for 'syncalibur status'
in_script() {
  sed '/^if (( HELP_REQUESTED )); then$/,$d' "${APP}/syncalibur.sh" > "${APP}/lib.sh"
  bash -c 'code="$1" lib="$2"; set -- status; source "${lib}"; eval "${code}"' _ "$1" "${APP}/lib.sh"
}

running() { [[ -e "$1/.git/syncalibur.lock" ]] && ! flock -n -s "$1/.git/syncalibur.lock" true; }

# Processes working for this test's sandbox: everything carries its HOME
sandbox_pids() {
  local f
  for f in /proc/[0-9]*/environ; do
    # Not grep -q: with pipefail its early exit counts as a failure of tr
    tr '\0' '\n' 2>/dev/null < "${f}" | grep -xF "HOME=${HOME}" >/dev/null || continue
    f="${f#/proc/}"
    f="${f%/environ}"
    [[ "${f}" == "$$" || "${f}" == "${BASHPID}" ]] || echo "${f}"
  done 2>/dev/null
}

# Daemons of this sandbox: only the daemon itself keeps a lock file open, and its subshells inherit that
daemon_count() {
  local fd n=0 pid holders=" "
  for fd in /proc/[0-9]*/fd/*; do
    [[ "$(readlink "${fd}" 2>/dev/null)" == "${S}/"*"/syncalibur.lock" ]] || continue
    pid="${fd#/proc/}"
    pid="${pid%%/*}"
    [[ "${holders}" == *" ${pid} "* ]] || holders="${holders}${pid} "
  done
  for pid in ${holders}; do
    # Gone already: was a subshell
    fd="$(awk '{ sub(/^.*\) /, ""); print $2 }' "/proc/${pid}/stat" 2>/dev/null)"
    [[ -z "${fd}" || "${holders}" == *" ${fd} "* ]] || n=$(( n + 1 ))
  done
  echo "${n}"
}

teardown() {
  local pid
  for pid in $(sandbox_pids); do kill -9 "${pid}" 2>/dev/null; done
}

# ------------------------------------------------------------------ runner

finish() {
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null
  wait
  if [[ -n "${KEEP:-}" ]]; then echo "kept ${TEST_TMP}"; else rm -rf "${TEST_TMP:?}"; fi
}

run_tests() {
  local self="$1" t pid rc
  shift
  if [[ "${1:-}" == "--list" ]]; then
    declare -F | sed -n 's/^declare -f test_//p'
    exit 0
  fi
  if [[ -n "${TEST_CHILD:-}" ]]; then
    TEST="$1"
    trap teardown EXIT
    trap 'exit 130' INT TERM
    setup
    "test_${TEST}"
    exit 0
  fi

  local -a tests=("$@") failed=()
  (( ${#tests[@]} )) || mapfile -t tests < <(declare -F | sed -n 's/^declare -f test_//p')
  for t in "${tests[@]}"; do
    declare -F "test_${t}" >/dev/null || { echo "unknown test '${t}' (see --list)" >&2; exit 2; }
  done

  TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/syncalibur-test.XXXXXX")" || exit 2
  TEST_GOCACHE="$(go env GOCACHE)"
  export TEST_TMP TEST_GOCACHE
  trap finish EXIT
  trap 'exit 130' INT TERM
  mkdir -p "${TEST_TMP}/app/bin"
  cp -Rp "${ROOT}/syncalibur.sh" "${ROOT}/syncalibur.env.example" "${ROOT}/go.mod" "${ROOT}/cmd" "${TEST_TMP}/app/"
  (cd "${TEST_TMP}/app" && go build -buildvcs=false -ldflags="-s -w" -o bin/syncalibur ./cmd/syncalibur-engine) || exit 2
  ln -s syncalibur "${TEST_TMP}/app/bin/syncalibur-engine"

  declare -A RUNNING=()
  local pass=0 jobs="${JOBS:-4}"
  reap() {
    while true; do
      for pid in "${!RUNNING[@]}"; do
        kill -0 "${pid}" 2>/dev/null && continue
        rc=0
        wait "${pid}" || rc=$?
        t="${RUNNING[$pid]}"
        unset "RUNNING[$pid]"
        if (( rc == 0 )); then
          pass=$(( pass + 1 ))
          echo "PASS  ${t}"
        else
          failed+=("${t}")
          echo "FAIL  ${t}"
          tail -n 40 "${TEST_TMP}/${t}.out"
        fi
        return 0
      done
      sleep 0.1
    done
  }
  local next
  for next in "${tests[@]}"; do
    while (( ${#RUNNING[@]} >= jobs )); do reap; done
    TEST_CHILD=1 bash "${self}" "${next}" > "${TEST_TMP}/${next}.out" 2>&1 < /dev/null &
    RUNNING[$!]="${next}"
  done
  while (( ${#RUNNING[@]} )); do reap; done
  echo
  echo "${pass} passed, ${#failed[@]} failed (${SECONDS}s)"
  (( ${#failed[@]} == 0 ))
}
