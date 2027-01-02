#!/usr/bin/env bash
# ==============================================================================
# Syncalibur (syncalibur.sh) - keeps git repositories in sync, one way or both
# ------------------------------------------------------------------------------
# This script is the 'syncalibur' command and the daemon. It is helped by a Go program (cmd/syncalibur-engine) that
# scans for secrets and half-written files, writes commit messages and draws the dashboards.
#
# Usage : syncalibur --help
# Docs  : ./README.md
# ==============================================================================

set -uo pipefail
# NOTE: `set -e` is intentionally omitted. The daemon loop must survive
# transient git/network errors rather than exiting unexpectedly.

# macOS ships bash 3.2. Everything here also runs on that, but a newer bash is used when one is installed.
if (( ${BASH_VERSINFO[0]:-0} < 4 )); then
  for newer_bash in /opt/homebrew/bin/bash /usr/local/bin/bash /opt/local/bin/bash "${HOME}/.local/bin/bash" \
    "${HOME}/.nix-profile/bin/bash" /run/current-system/sw/bin/bash; do
    if [[ -x "${newer_bash}" ]] && "${newer_bash}" -c '(( BASH_VERSINFO[0] >= 4 ))' 2>/dev/null; then
      exec "${newer_bash}" "${BASH_SOURCE[0]}" "$@"
    fi
  done
fi

# With CDPATH set, `cd` prints the folder it picked, which would end up in captured paths
unset CDPATH
export PATH="${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/c/Program Files/Go/bin:/c/Go/bin:${PATH}"
# A service or cron job does not read ~/.profile, where Go's installer adds its folder
for go_bin_dir in /usr/local/go/bin "${HOME}/go/bin" "${HOME}/.local/go/bin" "${HOME}"/sdk/go*/bin /snap/bin; do
  [[ -d "${go_bin_dir}" && ":${PATH}:" != *":${go_bin_dir}:"* ]] && PATH="${PATH}:${go_bin_dir}"
done
SYNCALIBUR_PLATFORM_VERSION="v2.28.2"
export GIT_TERMINAL_PROMPT=0

# ==============================================================================
# Cross-platform portability helpers (Linux, macOS Bash 3.2+, Windows Git Bash)
# ==============================================================================

OS_KERNEL="$(uname -s 2>/dev/null || echo Unknown)"

normalize_path_input() {
  local raw="$1"
  raw="${raw/#\~/${HOME}}"
  if command -v cygpath >/dev/null 2>&1 && [[ "${raw}" =~ ^[A-Za-z]:[\\/] ]]; then
    cygpath -u "${raw}"
  else
    printf '%s\n' "${raw}"
  fi
}

resolve_path() {
  local target="$1" link dir base hops=0
  # A chain of links (package managers, dotfile tools) must lead to the real install folder
  while [[ -L "${target}" && ! -d "${target}" ]] && (( hops < 20 )); do
    link="$(readlink "${target}" 2>/dev/null)" || break
    [[ "${link}" == /* ]] || link="$(dirname "${target}")/${link}"
    target="${link}"
    hops=$(( hops + 1 ))
  done
  if [[ -d "${target}" ]]; then
    (cd "${target}" 2>/dev/null && pwd -P)
    return
  fi
  base="$(basename "${target}")"
  dir="$(cd "$(dirname "${target}")" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s\n' "${dir%/}" "${base}"
}

if stat -c '%s' . >/dev/null 2>&1; then
  STAT_FLAVOR="gnu"
else
  STAT_FLAVOR="bsd"
fi

file_size_bytes() {
  if [[ "${STAT_FLAVOR}" == "gnu" ]]; then
    stat -c '%s' -- "$1" 2>/dev/null || echo 0
  else
    stat -f '%z' -- "$1" 2>/dev/null || echo 0
  fi
}

file_mtime_epoch() {
  if [[ "${STAT_FLAVOR}" == "gnu" ]]; then
    stat -c '%Y' -- "$1" 2>/dev/null || echo 0
  else
    stat -f '%m' -- "$1" 2>/dev/null || echo 0
  fi
}

file_signature() {
  if [[ "${STAT_FLAVOR}" == "gnu" ]]; then
    stat -c '%s %Y' -- "$1" 2>/dev/null || echo gone
  else
    stat -f '%z %m' -- "$1" 2>/dev/null || echo gone
  fi
}

atomic_write_file() {
  local target_file="$1"
  local content="$2"
  # No mkdir: a repository that was just moved away or unmounted must not come back as a lone .git folder
  local tmp_file="${target_file}.tmp.$$.${RANDOM}"
  if printf '%s\n' "${content}" > "${tmp_file}" 2>/dev/null; then
    mv -f "${tmp_file}" "${target_file}" 2>/dev/null || rm -f "${tmp_file}" 2>/dev/null || true
  fi
}

mask_sensitive_text() {
  # Keep in step with sanitizeTelemetryDetails in the engine, which masks again before sending
  sed -E \
    -e 's#([A-Za-z][A-Za-z0-9+.-]*://)[^/@[:space:]]+@#\1***@#g' \
    -e 's#(hooks\.slack\.com/services/|discord(app)?\.com/api/webhooks/)[^[:space:]]+#\1***#g' \
    -e 's#(gh[opusr]_|github_pat_|glpat-|npm_|[sr]k_(live|test)_|xox[a-z]-)[A-Za-z0-9_-]{10,}#\1***#g' \
    -e 's#(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{16,}#\1sk-***#g' \
    -e 's#(AKIA|ASIA)[A-Z0-9]{16}#\1***#g' \
    -e 's#AIza[A-Za-z0-9_-]{30,}#AIza***#g' \
    -e 's#eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)?#eyJ***#g' \
    -e 's#(^|[^0-9])[0-9]{8,10}:[A-Za-z0-9_-]{30,}#\1***#g' \
    -e 's#([Aa]uthorization:?[[:space:]]*([Bb]asic|[Bb]earer|[Tt]oken))[[:space:]]+[^[:space:]]+#\1 ***#g' \
    -e "s#(([Pp][Aa][Ss][Ss]([Ww][Oo][Rr][Dd]|[Ww][Dd])?|[Ss][Ee][Cc][Rr][Ee][Tt]|[Tt][Oo][Kk][Ee][Nn]|[Aa][Pp][Ii][_-]?[Kk][Ee][Yy])[\"']?[[:space:]]*[=:][[:space:]]*)[^[:space:]]+#\\1***#g" \
    <<< "$1"
}

# The network command or watcher the shell is waiting for. An exit trap must stop it (stop_running_child).
RUNNING_CHILD_PID=""

kill_process_tree() {
  local sig="$1" pid="$2" child
  for child in $(ps -A -o pid=,ppid= 2>/dev/null | awk -v parent="${pid}" '$2 == parent { print $1 }'); do
    kill_process_tree "${sig}" "${child}"
  done
  kill "-${sig}" "${pid}" 2>/dev/null || true
}

stop_running_child() {
  local pid="${RUNNING_CHILD_PID}"
  RUNNING_CHILD_PID=""
  [[ -z "${pid}" ]] || kill_process_tree TERM "${pid}"
}

# run_with_timeout <seconds, 0 = no limit> <command...>: 124 when the time ran out.
# The command runs in the background: bash only runs traps between commands or during `wait`, so a daemon that
# waits for a foreground push cannot be stopped.
run_with_timeout() {
  local secs="$1" rc=0 watchdog_pid="" timed_out_file="" own_int_trap=0
  shift
  if [[ -z "${TIMEOUT_CMD+x}" ]]; then
    TIMEOUT_CMD=""
    if timeout -k 1 5 true 2>/dev/null; then
      TIMEOUT_CMD="timeout -k 5"
    elif timeout 5 true 2>/dev/null; then
      TIMEOUT_CMD="timeout"
    fi
  fi
  # Background jobs ignore Ctrl+C, so pass it on
  if [[ -z "${DAEMON_RUNNING:-}" && -z "$(trap -p INT)" ]]; then
    own_int_trap=1
    trap 'stop_running_child; [[ -z "${watchdog_pid:-}" ]] || kill -TERM "${watchdog_pid}" 2>/dev/null; [[ -z "${timed_out_file:-}" ]] || rm -f "${timed_out_file}" 2>/dev/null; trap - INT; kill -INT "$$"' INT
  fi

  # 0 = no limit, which not every 'timeout' knows
  local limited="${TIMEOUT_CMD}"
  (( secs > 0 )) || limited=""
  # shellcheck disable=SC2086
  if { : <&0; } 2>/dev/null; then
    ${limited:+${limited} "${secs}"} "$@" <&0 &
  else
    ${limited:+${limited} "${secs}"} "$@" < /dev/null &
  fi
  RUNNING_CHILD_PID=$!
  local cmd_pid="${RUNNING_CHILD_PID}"

  if [[ -z "${TIMEOUT_CMD}" ]] && (( secs > 0 )); then
    timed_out_file="${TMPDIR:-/tmp}/.syncalibur-to.$$.${cmd_pid}"
    rm -f "${timed_out_file}" 2>/dev/null || true
    # Output to /dev/null: a sleep that outlives us must not keep the pipe of a $(...) open
    (
      sleeper=""
      trap '[[ -z "${sleeper}" ]] || kill "${sleeper}" 2>/dev/null; exit 0' TERM
      sleep "${secs}" &
      sleeper=$!
      wait "${sleeper}"
      : > "${timed_out_file}" 2>/dev/null || true
      kill_process_tree TERM "${cmd_pid}"
      sleep 5 &
      sleeper=$!
      wait "${sleeper}"
      kill_process_tree KILL "${cmd_pid}"
    ) < /dev/null > /dev/null 2>&1 &
    watchdog_pid=$!
  fi

  wait "${cmd_pid}" 2>/dev/null || rc=$?
  RUNNING_CHILD_PID=""
  if [[ -n "${watchdog_pid}" ]]; then
    kill -TERM "${watchdog_pid}" 2>/dev/null || true
    wait "${watchdog_pid}" 2>/dev/null || true
  fi
  (( own_int_trap )) && trap - INT

  if [[ -n "${timed_out_file}" ]]; then
    if [[ -f "${timed_out_file}" ]]; then
      rm -f "${timed_out_file}" 2>/dev/null || true
      return 124
    fi
    return "${rc}"
  fi
  (( rc == 137 )) && return 124
  return "${rc}"
}

# Like run_with_timeout, with the output (credentials masked) in RUN_OUTPUT. Unlike out="$(run_with_timeout ...)"
# it can be interrupted by a signal.
RUN_OUTPUT=""
RUN_ID=""
run_captured() {
  local out="${GIT_DIR}/syncalibur.out.$$${RUN_ID}" rc=0
  run_with_timeout "$@" > "${out}" 2>&1 || rc=$?
  RUN_OUTPUT="$(mask_sensitive_text "$(cat "${out}" 2>/dev/null)")"
  rm -f "${out}" 2>/dev/null || true
  return "${rc}"
}

# git for commands that talk to a remote. LANGUAGE: the callers read the messages; unlike LC_ALL it leaves the
# character set that hooks see alone.
net_git() {
  local limit="$1"
  shift
  # A connection that died (sleep, another network) says nothing at all. ssh notices that by itself, https doesn't.
  run_captured "${limit}" env LANGUAGE=en GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}" \
    GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-180}" git "$@"
}

detect_service_backend() {
  case "${OS_KERNEL}" in
    Darwin*)
      echo "launchd"
      ;;
    MINGW*|MSYS*|CYGWIN*)
      echo "windows-startup"
      ;;
    *)
      if command -v systemctl >/dev/null 2>&1 && systemctl --user list-units >/dev/null 2>&1; then
        echo "systemd"
      else
        echo "cron"
      fi
      ;;
  esac
}

SERVICE_BACKEND="$(detect_service_backend)"

# ==============================================================================
# Paths, Go Engine Auto-Builder & Configuration Loading
# ==============================================================================

SCRIPT_PATH="$(resolve_path "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "${SCRIPT_PATH}")"
LOGO_ANSI_FILE="${SCRIPT_DIR}/assets/syncalibur-logo.ansi"
LOGO_PNG_FILE="${SCRIPT_DIR}/assets/syncalibur-logo.png"
GO_ENGINE_SRC="${SCRIPT_DIR}/cmd/syncalibur-engine/main.go"
GO_ENGINE_BIN="${SCRIPT_DIR}/bin/syncalibur"
GO_ENGINE_COMPAT_BIN="${SCRIPT_DIR}/bin/syncalibur-engine"
if [[ "${OS_KERNEL}" =~ ^(MINGW|MSYS|CYGWIN) ]]; then
  GO_ENGINE_BIN="${GO_ENGINE_BIN}.exe"
  GO_ENGINE_COMPAT_BIN="${GO_ENGINE_COMPAT_BIN}.exe"
fi
FLEET_LIST_FILE="${SYNCALIBUR_FLEET_LIST:-${SCRIPT_DIR}/repos.list}"
SELF_REPO_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || echo "")"
# An unpacked copy inside some other repository is not a clone of Syncalibur: never update or version that repository
[[ -n "${SELF_REPO_ROOT}" && "${SELF_REPO_ROOT}" -ef "${SCRIPT_DIR}" ]] || SELF_REPO_ROOT=""

resolve_syncalibur_platform_version() {
  local tag=""
  # Only Syncalibur's own tags: the folder a command runs in has the user's project tags
  if [[ -n "${SELF_REPO_ROOT}" ]]; then
    tag="$(git -C "${SELF_REPO_ROOT}" tag -l "v*" --sort=-v:refname 2>/dev/null | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n1)"
  fi
  # Untagged releases must not report an older tag than the pinned constant
  printf '%s\n%s\n' "${tag}" "${SYNCALIBUR_PLATFORM_VERSION}" | awk '
    /^v[0-9]/ {
      split(substr($0, 2), p, /[.-]/)
      n = p[1] * 10000000000 + p[2] * 100000 + p[3]
      if (best == "" || n > max) { max = n; best = $0 }
    }
    END { print best }'
}
SYNCALIBUR_PLATFORM_VERSION="$(resolve_syncalibur_platform_version)"

engine_is_stale() {
  local src
  # Builtins only: this runs many times per sync cycle
  for src in "${SCRIPT_DIR}"/cmd/syncalibur-engine/*.go "${SCRIPT_DIR}/go.mod"; do
    [[ "${src}" == *_test.go ]] && continue
    [[ "${src}" -nt "${GO_ENGINE_BIN}" ]] && return 0
  done
  return 1
}

go_install_hint() {
  case "${OS_KERNEL}" in
    Darwin*) echo "brew install go   (or https://go.dev/dl)" ;;
    MINGW* | MSYS* | CYGWIN*) echo "winget install GoLang.Go   (or https://go.dev/dl)" ;;
    *)
      if command -v apt-get >/dev/null 2>&1; then echo "sudo apt install golang-go   (or https://go.dev/dl)"
      elif command -v dnf >/dev/null 2>&1; then echo "sudo dnf install golang   (or https://go.dev/dl)"
      elif command -v pacman >/dev/null 2>&1; then echo "sudo pacman -S go"
      elif command -v apk >/dev/null 2>&1; then echo "sudo apk add go"
      else echo "https://go.dev/dl"
      fi
      ;;
  esac
}

# Builds next to the running engine and swaps it in only when it works, so a broken update keeps the old engine.
# A failure is remembered in bin/.build-failed (with the compiler's output), or every command would build again.
build_go_engine() {
  local bin_dir="${GO_ENGINE_BIN%/*}" suffix="" lock failed new started owner out rc=1
  failed="${bin_dir}/.build-failed"
  lock="${bin_dir}/.build.lock"
  started="${bin_dir}/.build-start.$$"
  [[ "${GO_ENGINE_BIN}" == *.exe ]] && suffix=".exe"
  new="${GO_ENGINE_BIN%.exe}.new.$$${suffix}"
  mkdir -p "${bin_dir}" 2>/dev/null
  [[ -w "${bin_dir}" ]] || return 1

  if [[ -f "${failed}" && -z "$(find "${SCRIPT_DIR}/cmd/syncalibur-engine" "${SCRIPT_DIR}/go.mod" -newer "${failed}" 2>/dev/null)" \
    && -z "$(find "${failed}" -mmin +10 2>/dev/null)" ]]; then
    return 1
  fi

  while ! (set -o noclobber; echo "$$" > "${lock}") 2>/dev/null; do
    owner="$(cat "${lock}" 2>/dev/null)"
    if [[ -n "$(find "${lock}" -mmin +10 2>/dev/null)" ]] || { [[ -n "${owner}" ]] && ! kill -0 "${owner}" 2>/dev/null; }; then
      rm -f "${lock}"
      continue
    fi
    # Somebody else is building: the old engine will do until then
    [[ -x "${GO_ENGINE_BIN}" ]] && return 0
    sleep 1
  done
  if [[ -x "${GO_ENGINE_BIN}" ]] && ! engine_is_stale; then
    rm -f "${lock}"
    return 0
  fi

  : > "${started}"
  # A caller's git variables (hooks) or a repository git distrusts must not break the build
  if out="$(cd "${SCRIPT_DIR}" && unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE \
    && { go build -ldflags="-s -w" -o "${new}" ./cmd/syncalibur-engine 2>/dev/null \
      || go build -buildvcs=false -ldflags="-s -w" -o "${new}" ./cmd/syncalibur-engine; } 2>&1)" \
    && [[ -x "${new}" ]] && "${new}" version >/dev/null 2>&1; then
    # Sources saved while the build ran have to count as newer
    touch -r "${started}" "${new}" 2>/dev/null || true
    # Windows can't replace a running program, but it can rename it
    if mv -f "${new}" "${GO_ENGINE_BIN}" 2>/dev/null \
      || { mv -f "${GO_ENGINE_BIN}" "${GO_ENGINE_BIN}.old" && mv -f "${new}" "${GO_ENGINE_BIN}"; } 2>/dev/null; then
      rc=0
      rm -f "${failed}"
      ln -sf "${GO_ENGINE_BIN##*/}" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null || cp -f "${GO_ENGINE_BIN}" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null || true
    fi
  else
    printf '%s\n' "${out:-the new engine did not start}" > "${failed}" 2>/dev/null || true
  fi
  rm -f "${new}" "${started}" "${lock}"
  return "${rc}"
}

# The engine (secret scan, syntax check, cockpit) is built on this machine from cmd/syncalibur-engine.
# 0 = there is an engine to use, possibly the previous one when the build failed.
ensure_go_engine() {
  if [[ ! -x "${GO_ENGINE_BIN}" && -x "${GO_ENGINE_COMPAT_BIN}" ]]; then
    cp -p "${GO_ENGINE_COMPAT_BIN}" "${GO_ENGINE_BIN}.tmp.$$" 2>/dev/null && mv -f "${GO_ENGINE_BIN}.tmp.$$" "${GO_ENGINE_BIN}" 2>/dev/null
  fi
  if [[ -f "${GO_ENGINE_SRC}" ]] && { [[ ! -x "${GO_ENGINE_BIN}" ]] || engine_is_stale; } && command -v go >/dev/null 2>&1; then
    build_go_engine
  fi
  [[ -x "${GO_ENGINE_BIN}" ]]
}

CONFIG_KEYS=" SYNCALIBUR_REPO_PATH SYNCALIBUR_REPO_DIR SYNCALIBUR_AUTO_CREATE_REMOTE SYNCALIBUR_REPO_VISIBILITY
  SYNCALIBUR_BIDIRECTIONAL SYNCALIBUR_PULL_INTERVAL SYNCALIBUR_SEMANTIC_COMMITS SYNCALIBUR_COMMIT_STYLE
  SYNCALIBUR_AI_COMMIT SYNCALIBUR_OLLAMA_MODEL
  SYNCALIBUR_SELF_AUTO_UPDATE SYNCALIBUR_SELF_CHECK_INTERVAL
  SYNCALIBUR_ALERT_TERMINAL SYNCALIBUR_ALERT_COOLDOWN
  SYNCALIBUR_TELEGRAM_BOT_TOKEN SYNCALIBUR_TELEGRAM_CHAT_ID
  SYNCALIBUR_WEBHOOK_URL SYNCALIBUR_WEBHOOK_EVENTS SYNCALIBUR_WEBHOOK_ON_SUCCESS
  SYNCALIBUR_USE_FS_EVENTS SYNCALIBUR_FLEET_LIST
  SYNCALIBUR_SERVICE_NAME SYNCALIBUR_REMOTE SYNCALIBUR_POLL_INTERVAL
  SYNCALIBUR_DEBOUNCE_WAIT SYNCALIBUR_MAX_DEBOUNCE SYNCALIBUR_MAX_FILE_SIZE_MB SYNCALIBUR_SENSITIVE_PATTERNS
  SYNCALIBUR_BINARY_PATTERNS SYNCALIBUR_SYNC_BINARY SYNCALIBUR_COMMIT_TIMEOUT
  SYNCALIBUR_PROTECT_SYNTAX SYNCALIBUR_SECRET_SHIELD SYNCALIBUR_DISABLE_SHIELDS SYNCALIBUR_SHIELD SYNCALIBUR_SMART_STAGING
  SYNCALIBUR_MODE SYNCALIBUR_BURST_COOLDOWN SYNCALIBUR_TIDY_THRESHOLD SYNCALIBUR_AUTO_TIDY SYNCALIBUR_AUTO_PR
  SYNCALIBUR_RETRY_BASE SYNCALIBUR_RETRY_MAX SYNCALIBUR_PUSH_TIMEOUT SYNCALIBUR_LOG_MAX_KB
  GITHUB_TOKEN GH_TOKEN GITLAB_TOKEN
  AUTO_SYNC_REPO_PATH AUTO_SYNC_SERVICE_NAME AUTO_SYNC_REMOTE AUTO_SYNC_POLL_INTERVAL
  AUTO_SYNC_DEBOUNCE_WAIT AUTO_SYNC_MAX_DEBOUNCE AUTO_SYNC_MAX_FILE_SIZE_MB AUTO_SYNC_SENSITIVE_PATTERNS
  AUTO_SYNC_RETRY_BASE AUTO_SYNC_RETRY_MAX AUTO_SYNC_PUSH_TIMEOUT AUTO_SYNC_LOG_MAX_KB "

# What a repository's own .syncalibur may set. That file is synced and anyone who can push can change it, so it gets
# preferences only: nothing that weakens the shields, sends data elsewhere or creates remotes. SENSITIVE_PATTERNS are
# added to yours, and MAX_FILE_SIZE_MB counts only when it is smaller.
REPO_CONFIG_KEYS=" SYNCALIBUR_MODE SYNCALIBUR_BIDIRECTIONAL SYNCALIBUR_REMOTE
  SYNCALIBUR_POLL_INTERVAL SYNCALIBUR_PULL_INTERVAL SYNCALIBUR_DEBOUNCE_WAIT SYNCALIBUR_MAX_DEBOUNCE SYNCALIBUR_BURST_COOLDOWN
  SYNCALIBUR_SEMANTIC_COMMITS SYNCALIBUR_COMMIT_STYLE SYNCALIBUR_SMART_STAGING SYNCALIBUR_AUTO_TIDY SYNCALIBUR_TIDY_THRESHOLD
  SYNCALIBUR_AUTO_PR SYNCALIBUR_SENSITIVE_PATTERNS SYNCALIBUR_MAX_FILE_SIZE_MB "

# Config warnings would show up in every shell prompt
CONFIG_QUIET=0
[[ "${1:-}" == "prompt" ]] && CONFIG_QUIET=1

REPO_SENSITIVE_PATTERNS="" REPO_MAX_FILE_SIZE_MB=""
CONFIG_WARNED=""
config_warn() {
  (( CONFIG_QUIET )) && return 0
  [[ $'\n'"${CONFIG_WARNED}"$'\n' == *$'\n'"$*"$'\n'* ]] && return 0
  CONFIG_WARNED="${CONFIG_WARNED}"$'\n'"$*"
  echo "▲  $*" >&2
}

# number_setting <variable> <setting name> <value> <default> <minimum>
# A typo in a file that may have come from another machine must not stop the daemon: say so and use the default.
number_setting() {
  local value="$3"
  if ! [[ "${value}" =~ ^[0-9]+$ ]] || (( ${#value} > 9 )); then
    config_warn "$2='${value}' is not a usable whole number; using $4."
    value="$4"
  fi
  value=$(( 10#${value} ))
  if (( value < $5 )); then
    config_warn "$2=${value} is too low; using $5."
    value="$5"
  fi
  printf -v "$1" '%s' "${value}"
}

# A remote name ends up as a git argument, where "--receive-pack=<command>" would run a command and a URL would
# send the notes to somebody else.
is_known_remote() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]] || return 1
  git -C "$2" remote 2>/dev/null | grep -Fx -- "$1" >/dev/null
}

# load_config <file> [1]: with 1 the file belongs to a repository; it wins, but only for REPO_CONFIG_KEYS.
load_config() {
  local file="$1" from_repo="${2:-0}" line key value n=0 is_set=0 loaded=" "
  local line_re='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$'
  local dquoted_re='^"([^"]*)"[[:space:]]*(#.*)?$' squoted_re="^'([^']*)'[[:space:]]*(#.*)?\$"
  local short_re='^(MODE|BURST_COOLDOWN|TIDY_THRESHOLD|AUTO_TIDY|AUTO_PR|PROTECT_SYNTAX|SECRET_SHIELD|REMOTE|BIDIRECTIONAL|POLL_INTERVAL|PULL_INTERVAL|DEBOUNCE_WAIT|MAX_DEBOUNCE|SEMANTIC_COMMITS|COMMIT_STYLE|SMART_STAGING|SENSITIVE_PATTERNS|MAX_FILE_SIZE_MB)$'
  [[ -f "${file}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$(( n + 1 ))
    line="${line%$'\r'}"
    [[ "${line}" =~ ^[[:space:]]*(#|$) ]] && continue
    if ! [[ "${line}" =~ ${line_re} ]]; then
      config_warn "${file}:${n}: not a KEY=value line (ignored)."
      continue
    fi
    key="${BASH_REMATCH[2]}"
    value="${BASH_REMATCH[3]}"
    [[ "${key}" =~ ${short_re} ]] && key="SYNCALIBUR_${key}"
    if [[ "${CONFIG_KEYS}" != *[[:space:]]"${key}"[[:space:]]* ]]; then
      config_warn "${file}:${n}: unknown key '${key}' (ignored)"
      continue
    fi

    if [[ "${value}" =~ ${dquoted_re} || "${value}" =~ ${squoted_re} ]]; then
      value="${BASH_REMATCH[1]}"
    else
      [[ "${value}" == "#"* ]] && value=""
      value="${value%%[[:space:]]#*}"
      value="${value%"${value##*[![:space:]]}"}"
      # A path with a quote in it, written as "a"b"
      if (( ${#value} >= 2 )) && [[ "${value}" == \"*\" || "${value}" == \'*\' ]]; then
        value="${value:1:${#value}-2}"
      fi
    fi

    if (( from_repo )); then
      if [[ "${REPO_CONFIG_KEYS}" != *[[:space:]]"${key}"[[:space:]]* ]]; then
        config_warn "${file}:${n}: '${key}' can only be set in your own syncalibur.env, not by a repository (ignored)."
        continue
      fi
      if [[ "${key}" == "SYNCALIBUR_REMOTE" && -n "${value}" ]] && ! is_known_remote "${value}" "${file%/*}"; then
        config_warn "${file}:${n}: REMOTE must be the name of a remote of this repository (ignored)."
        continue
      fi
      case "${key}" in
        SYNCALIBUR_SENSITIVE_PATTERNS) REPO_SENSITIVE_PATTERNS="${value}"; continue ;;
        SYNCALIBUR_MAX_FILE_SIZE_MB) REPO_MAX_FILE_SIZE_MB="${value}"; continue ;;
      esac
    else
      # The environment wins over the file; inside the file the first line wins
      eval "[[ -n \"\${${key}+x}\" ]] && is_set=1 || is_set=0"
      if (( is_set )); then
        [[ "${loaded}" != *" ${key} "* || "${!key}" == "${value}" ]] ||
          config_warn "${file}:${n}: '${key}' is already set further up; that line counts."
        continue
      fi
    fi
    loaded="${loaded}${key} "
    printf -v "${key}" '%s' "${value}"
  done < "${file}"
  (( from_repo )) && REPO_CONFIG_LOADED="${loaded}"
  return 0
}

# The repository named in the config file itself, whatever the environment of this process says: the installed
# service reads the file, a fleet daemon gets its repository through the environment.
configured_repo_path() {
  (
    unset SYNCALIBUR_REPO_PATH SYNCALIBUR_REPO_DIR AUTO_SYNC_REPO_PATH
    CONFIG_QUIET=1
    load_config "${CONFIG_FILE}"
    path="$(normalize_path_input "${SYNCALIBUR_REPO_PATH:-${SYNCALIBUR_REPO_DIR:-${AUTO_SYNC_REPO_PATH:-${SCRIPT_DIR}}}}")"
    [[ "${path}" == /* ]] || path="$(dirname "${CONFIG_FILE:-${SCRIPT_PATH}}")/${path}"
    printf '%s\n' "${path}"
  )
}

# ------------------------------------------------------------------------------
# Fleet list: one repository per line, "/path/to/repo [mode=manual] [remote=upstream]"
# ------------------------------------------------------------------------------

# Splits a line into FLEET_PATH, FLEET_MODE and FLEET_REMOTE. Paths may contain spaces, '#', '+' and brackets, so
# only known attributes at the end of the line are taken off. Returns 1 for blank lines and comments.
parse_fleet_line() {
  local line="$1" attr_re='^(.*[^[:space:]])[[:space:]]+\[?(mode|remote|interval)=([^][:space:]]*)\]?$'
  local word_re='^(.*[^[:space:]])[[:space:]]+(autopilot|manual|idle|sentinel|instant-push|instant|stream|continuous|commit-generator|commit-gen|developer|devops|pr)$'
  local comment_re='^(.*[^[:space:]])[[:space:]]+#'
  FLEET_PATH="" FLEET_MODE="" FLEET_REMOTE=""
  line="${line%$'\r'}"
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [[ -z "${line}" || "${line}" == "#"* ]] && return 1
  # shellcheck disable=SC2088 # a literal ~ from the file
  [[ "${line}" == "~" || "${line}" == "~/"* ]] && line="${HOME}${line:1}"
  while true; do
    while [[ "${line}" =~ ${attr_re} ]]; do
      line="${BASH_REMATCH[1]}"
      case "${BASH_REMATCH[2]}" in
        mode) FLEET_MODE="${BASH_REMATCH[3]}" ;;
        remote) FLEET_REMOTE="${BASH_REMATCH[3]}" ;;
      esac
    done
    [[ -d "${line}" ]] && break
    # Not a folder. Older lists have the mode as a bare word, and people write comments behind the path
    if [[ "${line}" =~ ${word_re} ]] && [[ -d "${BASH_REMATCH[1]}" ]]; then
      FLEET_MODE="${BASH_REMATCH[2]}"
      line="${BASH_REMATCH[1]}"
      break
    fi
    [[ "${line}" =~ ${comment_re} ]] || break
    # Attributes seen so far were part of the comment
    line="${BASH_REMATCH[1]}" FLEET_MODE="" FLEET_REMOTE=""
  done
  [[ "${line}" == "/" ]] || line="${line%/}"
  FLEET_PATH="${line}"
  case "${FLEET_MODE}" in
    "") ;;
    manual | idle | sentinel) FLEET_MODE="manual" ;;
    *) FLEET_MODE="autopilot" ;;
  esac
  return 0
}

same_path() {
  [[ "$1" == "$2" || "$1" -ef "$2" ]]
}

# Finds the entry for a repository and sets FLEET_PATH, FLEET_MODE and FLEET_REMOTE from it
fleet_lookup() {
  local line
  if [[ -f "${FLEET_LIST_FILE}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      parse_fleet_line "${line}" && same_path "${FLEET_PATH}" "$1" && return 0
    done < "${FLEET_LIST_FILE}"
  fi
  FLEET_PATH="" FLEET_MODE="" FLEET_REMOTE=""
  return 1
}


DEFAULT_ENV_FILE="${SCRIPT_DIR}/syncalibur.env"
EXAMPLE_ENV_FILE="${SCRIPT_DIR}/syncalibur.env.example"

if [[ -z "${SYNCALIBUR_CONFIG:-${AUTO_SYNC_CONFIG:-}}" && ! -f "${DEFAULT_ENV_FILE}" && -f "${EXAMPLE_ENV_FILE}" ]]; then
  # It is going to hold tokens
  cp "${EXAMPLE_ENV_FILE}" "${DEFAULT_ENV_FILE}" 2>/dev/null && chmod 600 "${DEFAULT_ENV_FILE}" 2>/dev/null || true
fi

CONFIG_FILE="${SYNCALIBUR_CONFIG:-${AUTO_SYNC_CONFIG:-${DEFAULT_ENV_FILE}}}"

# shell_quote <text>: for a command that somebody copies; only quoted when it has to be
shell_quote() {
  local quoted
  if [[ "$1" =~ ^[A-Za-z0-9_./:@%+,=-]+$ ]]; then
    printf '%s' "$1"
  else
    quoted="${1//\'/\'\\\'\'}"
    printf "'%s'" "${quoted}"
  fi
}

# The command that starts the daemon of this repository: without a path it would be the one of the installed repository
start_command() {
  local configured
  configured="$(git -C "$(configured_repo_path)" rev-parse --show-toplevel 2>/dev/null)"
  if [[ -n "${configured}" && "${configured}" -ef "${REPO_ROOT}" ]]; then
    echo "syncalibur start"
  else
    echo "syncalibur start $(shell_quote "${REPO_ROOT}")"
  fi
}

save_repo_path_to_env() {
  local target_path="$1" updated
  local env_file="${SYNCALIBUR_CONFIG:-${AUTO_SYNC_CONFIG:-${DEFAULT_ENV_FILE}}}"
  if [[ ! -f "${env_file}" && -f "${EXAMPLE_ENV_FILE}" ]]; then
    cp "${EXAMPLE_ENV_FILE}" "${env_file}" 2>/dev/null && chmod 600 "${env_file}" 2>/dev/null || true
  fi
  if [[ -f "${env_file}" ]]; then
    # Through the environment, because awk -v would interpret backslashes in the path. Written in place, so that
    # permissions and a symlinked config survive.
    if ! updated="$(NEW_PATH="${target_path}" awk '
      BEGIN { replaced = 0 }
      /^[[:space:]]*(export[[:space:]]+)?(SYNCALIBUR_REPO_PATH|AUTO_SYNC_REPO_PATH)[[:space:]]*=/ {
        if (!replaced) {
          printf "SYNCALIBUR_REPO_PATH=\"%s\"\n", ENVIRON["NEW_PATH"]
          replaced = 1
        }
        next
      }
      { print }
      END {
        if (!replaced) {
          printf "SYNCALIBUR_REPO_PATH=\"%s\"\n", ENVIRON["NEW_PATH"]
        }
      }
    ' "${env_file}")" || ! printf '%s\n' "${updated}" > "${env_file}"; then
      echo "✕ Could not write '${env_file}'." >&2
      exit 1
    fi
  else
    cat > "${env_file}" << EOF
# Syncalibur local configuration (gitignored)
SYNCALIBUR_REPO_PATH="${target_path}"
SYNCALIBUR_BIDIRECTIONAL="true"
SYNCALIBUR_SEMANTIC_COMMITS="true"
SYNCALIBUR_SELF_AUTO_UPDATE="true"
SYNCALIBUR_AUTO_CREATE_REMOTE="false"
SYNCALIBUR_REPO_VISIBILITY="private"
SYNCALIBUR_ALERT_TERMINAL="true"
EOF
    chmod 600 "${env_file}" 2>/dev/null || true
  fi
  CONFIG_FILE="$(resolve_path "${env_file}")"
  SYNCALIBUR_REPO_PATH="${target_path}"
}

# The home folder, / and folders above home hold keys, tokens and every other project
is_too_broad_to_watch() {
  local dir home
  dir="$(resolve_path "$1")"
  home="$(resolve_path "${HOME}")"
  [[ "${dir}" == "/" || "${dir}" == "${home}" || "${home}" == "${dir%/}/"* ]]
}

refuse_too_broad() {
  is_too_broad_to_watch "$1" || return 0
  echo "✕ Not watching '$1': everything below it would be committed, private keys and other projects included." >&2
  echo "  Choose one project: syncalibur install /path/to/repo   (if you are sure: add --force)" >&2
  exit 1
}

INSTALL_FORCE=0
if [[ "${1:-}" == "install" ]]; then
  INSTALL_ARG_PATH="" INSTALL_HELP=0
  for arg in "${@:2}"; do
    case "${arg}" in
      --force) INSTALL_FORCE=1 ;;
      -h | --help) INSTALL_HELP=1 ;;
      -*) echo "✕ Unknown option '${arg}'. Usage: syncalibur install [--force] [/path/to/repo]" >&2; exit 2 ;;
      *) [[ -n "${INSTALL_ARG_PATH}" ]] || INSTALL_ARG_PATH="$(normalize_path_input "${arg}")" ;;
    esac
  done
  if [[ -n "${INSTALL_ARG_PATH}" ]] && (( ! INSTALL_HELP )); then
    if [[ ! -d "${INSTALL_ARG_PATH}" ]]; then
      mkdir -p -- "${INSTALL_ARG_PATH}" 2>/dev/null || {
        echo "✕ '${INSTALL_ARG_PATH}' does not exist and could not be created." >&2
        exit 1
      }
      echo "✦ Created the folder '${INSTALL_ARG_PATH}'."
    fi
    INSTALL_ARG_PATH="$(resolve_path "${INSTALL_ARG_PATH}")"
    (( INSTALL_FORCE )) || refuse_too_broad "${INSTALL_ARG_PATH}"
    [[ ! -f "${CONFIG_FILE}" ]] || REPLACED_REPO="$(configured_repo_path)"
    save_repo_path_to_env "${INSTALL_ARG_PATH}"
  fi
fi

if [[ -f "${CONFIG_FILE}" ]]; then
  CONFIG_FILE="$(resolve_path "${CONFIG_FILE}")"
  load_config "${CONFIG_FILE}"
elif [[ -f "${EXAMPLE_ENV_FILE}" ]]; then
  CONFIG_FILE="$(resolve_path "${EXAMPLE_ENV_FILE}")"
  load_config "${CONFIG_FILE}"
elif [[ -n "${SYNCALIBUR_CONFIG:-${AUTO_SYNC_CONFIG:-}}" ]]; then
  echo "✕ Config file not found: ${CONFIG_FILE}" >&2
  exit 1
else
  CONFIG_FILE=""
fi
[[ -n "${SYNCALIBUR_FLEET_LIST:-}" ]] && FLEET_LIST_FILE="$(normalize_path_input "${SYNCALIBUR_FLEET_LIST}")"

# ==============================================================================
# Repository & Scope Resolution
# ==============================================================================

# Derived settings; re-run after per-repo config so .syncalibur overrides take effect.
derive_settings() {
  AUTO_CREATE_REMOTE="${SYNCALIBUR_AUTO_CREATE_REMOTE:-false}"
  REPO_VISIBILITY="${SYNCALIBUR_REPO_VISIBILITY:-private}"
  [[ "${REPO_VISIBILITY}" == "public" ]] || REPO_VISIBILITY="private"
  BIDIRECTIONAL_SYNC="${SYNCALIBUR_BIDIRECTIONAL:-true}"
  number_setting PULL_INTERVAL SYNCALIBUR_PULL_INTERVAL "${SYNCALIBUR_PULL_INTERVAL:-45}" 45 0
  SEMANTIC_COMMITS="${SYNCALIBUR_SEMANTIC_COMMITS:-true}"
  if [[ "${SYNCALIBUR_COMMIT_STYLE:-conventional}" == "simple" ]]; then
    SEMANTIC_COMMITS="false"
  fi
  AI_COMMIT="${SYNCALIBUR_AI_COMMIT:-false}"
  SMART_STAGING="${SYNCALIBUR_SMART_STAGING:-true}"
  OLLAMA_MODEL="${SYNCALIBUR_OLLAMA_MODEL:-qwen2.5-coder:1.5b}"
  SELF_AUTO_UPDATE="${SYNCALIBUR_SELF_AUTO_UPDATE:-true}"
  number_setting SELF_CHECK_INTERVAL SYNCALIBUR_SELF_CHECK_INTERVAL "${SYNCALIBUR_SELF_CHECK_INTERVAL:-120}" 120 15
  ALERT_TERMINAL="${SYNCALIBUR_ALERT_TERMINAL:-true}"
  number_setting ALERT_COOLDOWN SYNCALIBUR_ALERT_COOLDOWN "${SYNCALIBUR_ALERT_COOLDOWN:-600}" 600 0
  TELEGRAM_BOT_TOKEN="${SYNCALIBUR_TELEGRAM_BOT_TOKEN:-}"
  TELEGRAM_CHAT_ID="${SYNCALIBUR_TELEGRAM_CHAT_ID:-}"
  WEBHOOK_URL="${SYNCALIBUR_WEBHOOK_URL:-}"
  WEBHOOK_EVENTS="${SYNCALIBUR_WEBHOOK_EVENTS:-failure,recovery,summary}"
  WEBHOOK_ON_SUCCESS="${SYNCALIBUR_WEBHOOK_ON_SUCCESS:-false}"
  USE_FS_EVENTS="${SYNCALIBUR_USE_FS_EVENTS:-true}"
}
derive_settings

# 'start', 'stop' and 'restart' with a folder mean the daemon of that repository, like 'fleet start' does for its list
case "${1:-}" in
  start | stop | restart | uninstall)
    for arg in "${@:2}"; do
      case "${arg}" in
        -h | --help) break ;;
        -*) echo "✕ Unknown option '${arg}' for '$1'." >&2; exit 2 ;;
      esac
      if [[ "$1" == "uninstall" ]] || (( $# > 2 )); then
        echo "✕ '$1' does not know '${arg}'. Usage: syncalibur $1$([[ "$1" == "uninstall" ]] || echo " [repo path]")" >&2
        exit 2
      fi
      if ! service_repo="$(git -C "$(normalize_path_input "${arg}")" rev-parse --show-toplevel 2>/dev/null)"; then
        echo "✕ '${arg}' is not a git repository." >&2
        exit 2
      fi
      export SYNCALIBUR_REPO_PATH="${service_repo}"
      # shellcheck disable=SC2093
      exec "${BASH}" "${SCRIPT_PATH}" "$1"
    done
    ;;
esac

# Which repository is this command about?
#   1. an explicit path argument      syncalibur status ~/notes
#   2. the repository you are in      cd ~/notes && syncalibur save
#   3. the configured repository      SYNCALIBUR_REPO_PATH
# Commands about the installed service (install, start, stop, run, fleet, ...) always mean the configured one.
# Everything below (state files, .syncalibur, scope) is derived from the answer, so a command can't read one
# repository's state and act on another.
SYNCALIBUR_CMD="${1:-}"
HELP_REQUESTED=0
for arg in "$@"; do
  [[ "${arg}" == "-h" || "${arg}" == "--help" ]] && HELP_REQUESTED=1
  [[ "${arg}" == "--" ]] && break
done
[[ "${SYNCALIBUR_CMD}" == "help" || -z "${SYNCALIBUR_CMD}" ]] && HELP_REQUESTED=1

# Git sets these for hooks, and they override both the current directory and 'git -C'. GIT_INDEX_FILE has to stay for
# the two commands our hooks run: 'git commit -a' and 'git commit <file>' use a temporary index.
if [[ -n "${GIT_DIR:-}${GIT_WORK_TREE:-}" ]]; then
  env_git_dir="$(git rev-parse --absolute-git-dir 2>/dev/null || true)"
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_PREFIX
  SELF_REPO_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -n "${SELF_REPO_ROOT}" && "${SELF_REPO_ROOT}" -ef "${SCRIPT_DIR}" ]] || SELF_REPO_ROOT=""
  if [[ "${env_git_dir}" != "$(git rev-parse --absolute-git-dir 2>/dev/null || true)" ]] && (( ! HELP_REQUESTED )); then
    echo "✕ GIT_DIR or GIT_WORK_TREE is set and points at another repository than the folder you are in. Unset it first." >&2
    exit 2
  fi
fi
case "${SYNCALIBUR_CMD}" in
  check | preflight | commit-msg) ;;
  *) unset GIT_INDEX_FILE ;;
esac

# Prints the repository a command names or runs in; returns 1 for "use the configured one", 2 for a bad path.
resolve_command_repo() {
  local cmd="${1:-}" arg path top words_are_text=0 skip_next=0
  shift || true
  case "${cmd}" in
    save | quicksave | push | commit | check | preflight | shield | shields | noshield | undo | recover | redo | prompt \
      | checkpoint | checkpoints | release | tidy | mode | hook | status | ui | watch | logs | log | doctor | pr | pull \
      | sync | pause | resume | abort | resolve | alert | commit-msg) ;;
    *) return 1 ;;
  esac
  # 'syncalibur save notes' is a message and 'syncalibur pr develop' a branch, even next to a folder of that name
  case "${cmd}" in save | quicksave | push | commit | mode | hook | pr | release) words_are_text=1 ;; esac

  for arg in "$@"; do
    if (( skip_next )); then
      skip_next=0
      continue
    fi
    # shellcheck disable=SC2088 # a literal ~
    case "${arg}" in
      --) break ;;
      -m | --message) skip_next=1; continue ;;
      -*) continue ;;
      /* | . | .. | ./* | ../* | "~" | "~/"*) ;;
      # Subcommands and counts, not folders that happen to have the same name
      on | off | toggle | enable | disable | arm | disarm | status | list | save | create | ours | theirs | abort) continue ;;
      *)
        (( words_are_text )) && continue
        [[ "${arg}" =~ ^[0-9]+$ ]] && continue
        [[ -d "${arg}" ]] || continue
        ;;
    esac
    path="$(normalize_path_input "${arg}")"
    if [[ ! -d "${path}" ]]; then
      # A message may start with a path ('save "/etc notes"'); anything else is a typo worth reporting
      case "${cmd}" in save | quicksave | push | commit) continue ;; esac
      echo "✕ '${arg}' is not a folder." >&2
      return 2
    fi
    if ! top="$(git -C "${path}" rev-parse --show-toplevel 2>/dev/null)"; then
      explain_no_repo "${path}" || echo "✕ '${arg}' is not inside a git repository." >&2
      return 2
    fi
    printf '%s\n' "${top}"
    return 0
  done

  if ! top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    # A shell prompt shows nothing there instead of an error
    [[ "${cmd}" == "prompt" ]] && return 1
    # Standing in a repository that git refuses to work in must not turn into "use the configured one"
    explain_no_repo "." && return 2
    return 1
  fi
  # Looking at things from inside the install folder (README: 'cd ~/Syncalibur; ./syncalibur.sh status') means the
  # configured repository, unless Syncalibur's own clone is being watched as well.
  if [[ -n "${SELF_REPO_ROOT}" && "$(resolve_path "${top}")" == "$(resolve_path "${SELF_REPO_ROOT}")" ]]; then
    case "${cmd}" in
      status | ui | watch | logs | log | doctor | alert | pause | resume | sync)
        [[ -f "$(git -C "${top}" rev-parse --absolute-git-dir)/syncalibur.log" ]] || return 1
        ;;
    esac
  fi
  printf '%s\n' "${top}"
}

# Says why git does not accept a folder that does belong to a repository; returns 1 if it simply is not one
explain_no_repo() {
  local err
  err="$(LC_ALL=C git -C "$1" rev-parse --show-toplevel 2>&1 >/dev/null)"
  case "${err}" in
    *"dubious ownership"* | *"unsafe repository"*) printf '✕ Git does not trust this repository:\n%s\n' "${err}" >&2 ;;
    *"must be run in a work tree"*) echo "✕ This is a .git folder or a bare repository. Go to the folder with your files first." >&2 ;;
    *"current working directory"*) echo "✕ The folder you are in does not exist any more." >&2 ;;
    *) return 1 ;;
  esac
}

WATCH_PATH="${SYNCALIBUR_REPO_PATH:-${SYNCALIBUR_REPO_DIR:-${AUTO_SYNC_REPO_PATH:-}}}"
WATCH_PATH_CONFIGURED=0
if [[ -n "${WATCH_PATH}" ]]; then
  WATCH_PATH_CONFIGURED=1
  WATCH_PATH="$(normalize_path_input "${WATCH_PATH}")"
  [[ "${WATCH_PATH}" == /* ]] || WATCH_PATH="$(dirname "${CONFIG_FILE:-${SCRIPT_PATH}}")/${WATCH_PATH}"
else
  WATCH_PATH="${SELF_REPO_ROOT:-${SCRIPT_DIR}}"
fi

# Until someone picks a repository, the configured path is the example's "." (Syncalibur's own folder)
no_repo_chosen() {
  [[ "${WATCH_PATH}" -ef "${SCRIPT_DIR}" ]] || return 1
  case "${SYNCALIBUR_REPO_PATH:-${SYNCALIBUR_REPO_DIR:-${AUTO_SYNC_REPO_PATH:-}}}" in "" | . | ./) ;; *) return 1 ;; esac
  # Someone who already syncs this folder keeps doing so
  [[ ! -f "$(git -C "${SCRIPT_DIR}" rev-parse --absolute-git-dir 2>/dev/null)/syncalibur.log" ]]
}
case "${SYNCALIBUR_CMD}" in
  install | start | restart)
    if (( ! HELP_REQUESTED )) && no_repo_chosen; then
      install_top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
      if [[ "${SYNCALIBUR_CMD}" == "install" && -n "${install_top}" ]] && ! [[ "${install_top}" -ef "${SCRIPT_DIR}" ]]; then
        (( INSTALL_FORCE )) || refuse_too_broad "${install_top}"
        WATCH_PATH="$(resolve_path "${install_top}")"
        save_repo_path_to_env "${WATCH_PATH}"
      else
        echo "✕ No repository chosen yet. Run: syncalibur install /path/to/repo" >&2
        exit 1
      fi
    fi
    ;;
esac

# Commands that must work even when the configured repository is missing or not a git repository
repo_is_optional() {
  (( HELP_REQUESTED )) && return 0
  case "${SYNCALIBUR_CMD}" in
    version | --version | -v | uninstall | fleet | notify | telegram-test | webhook-test | prompt) return 0 ;;
  esac
  return 1
}

command_repo_rc=0
COMMAND_REPO="$(resolve_command_repo "$@")" || command_repo_rc=$?
if (( command_repo_rc == 2 )) && (( ! HELP_REQUESTED )); then
  exit 2
elif (( command_repo_rc == 0 )); then
  COMMAND_REPO="$(resolve_path "${COMMAND_REPO}")"
  # Inside the configured repository, keep a configured subfolder as the scope
  if [[ ! -d "${WATCH_PATH}" ]] || [[ "$(resolve_path "$(git -C "${WATCH_PATH}" rev-parse --show-toplevel 2>/dev/null || echo /)")" != "${COMMAND_REPO}" ]]; then
    WATCH_PATH="${COMMAND_REPO}"
  fi
elif [[ ! -d "${WATCH_PATH}" ]] && (( WATCH_PATH_CONFIGURED )) && ! repo_is_optional; then
  # Never fall back to some other folder: the daemon would commit and push whatever is there
  if [[ "${SYNCALIBUR_CMD}" == "run" ]]; then
    echo "▲  Watched folder '${WATCH_PATH}' is missing (drive not mounted? renamed?). Waiting for it..." >&2
    until [[ -d "${WATCH_PATH}" ]]; do sleep 10; done
    echo "✓  Watched folder '${WATCH_PATH}' is back." >&2
  else
    echo "✕ Watched folder '${WATCH_PATH}' (SYNCALIBUR_REPO_PATH in ${CONFIG_FILE:-the environment}) does not exist." >&2
    echo "  Mount it, or choose another one: syncalibur install /path/to/repo" >&2
    exit 1
  fi
fi
WATCH_PATH="$(resolve_path "${WATCH_PATH}")"

if ! REPO_ROOT="$(git -C "${WATCH_PATH}" rev-parse --show-toplevel 2>/dev/null)"; then
  init_allowed=0
  case "${SYNCALIBUR_CMD}" in
    install) init_allowed=1 ;;
    # Not for commands that only look: 'status' must not turn a folder into a repository
    start | restart | run) [[ "${AUTO_CREATE_REMOTE}" == "true" ]] && init_allowed="${WATCH_PATH_CONFIGURED}" ;;
  esac
  if (( init_allowed )); then
    (( INSTALL_FORCE )) || refuse_too_broad "${WATCH_PATH}"
    echo "✦  '${WATCH_PATH}' is not a git repository yet; initializing with 'git init -b main'..."
    git -C "${WATCH_PATH}" init -b main >/dev/null 2>&1 || {
      git -C "${WATCH_PATH}" init >/dev/null 2>&1
      git -C "${WATCH_PATH}" symbolic-ref HEAD refs/heads/main 2>/dev/null || true
    }
    REPO_ROOT="${WATCH_PATH}"
  elif repo_is_optional; then
    REPO_ROOT="${WATCH_PATH:-${SCRIPT_DIR}}"
  else
    echo "✕ '${WATCH_PATH}' is not inside a git repository." >&2
    exit 1
  fi
fi
REPO_ROOT="$(resolve_path "${REPO_ROOT}")"
GIT_DIR="$(git -C "${REPO_ROOT}" rev-parse --absolute-git-dir 2>/dev/null || echo "${REPO_ROOT}/.git")"
GIT_COMMON_DIR="$(git -C "${REPO_ROOT}" rev-parse --git-common-dir 2>/dev/null || echo "${GIT_DIR}")"
[[ "${GIT_COMMON_DIR}" != /* ]] && GIT_COMMON_DIR="$(cd "${REPO_ROOT}/${GIT_COMMON_DIR}" 2>/dev/null && pwd || echo "${GIT_DIR}")"

# Per-Repository Configuration (.syncalibur or syncalibur.env inside repo root)
REPO_CONFIG_LOADED=" "
for repo_cfg in "${REPO_ROOT}/.syncalibur" "${REPO_ROOT}/.syncalibur.env" "${REPO_ROOT}/syncalibur.env"; do
  if [[ -f "${repo_cfg}" ]]; then
    repo_cfg_resolved="$(resolve_path "${repo_cfg}")"
    if [[ -z "${CONFIG_FILE}" || "${repo_cfg_resolved}" != "${CONFIG_FILE}" ]]; then
      load_config "${repo_cfg}" 1
      derive_settings
      break
    fi
  fi
done

# A fleet entry may name the remote: "/path/to/repo [remote=upstream]". The repository's own .syncalibur wins.
if fleet_lookup "${REPO_ROOT}" && [[ -n "${FLEET_REMOTE}" ]] && [[ "${REPO_CONFIG_LOADED}" != *" SYNCALIBUR_REMOTE "* ]]; then
  if is_known_remote "${FLEET_REMOTE}" "${REPO_ROOT}"; then
    SYNCALIBUR_REMOTE="${FLEET_REMOTE}"
  else
    config_warn "${FLEET_LIST_FILE}: '${REPO_ROOT}' has no remote called '${FLEET_REMOTE}' (ignored)."
  fi
fi

SCOPE="$(git -C "${WATCH_PATH}" rev-parse --show-prefix 2>/dev/null || true)"
SCOPE="${SCOPE%/}"
SCOPE="${SCOPE:-.}"

PID_FILE="${GIT_DIR}/syncalibur.pid"
DAEMON_FILE="${GIT_DIR}/syncalibur.daemon"
LOCK_FILE="${GIT_DIR}/syncalibur.lock"
LOG_FILE="${GIT_DIR}/syncalibur.log"
AUTH_CACHE_FILE="${GIT_DIR}/syncalibur.auth"
FAIL_REPORT_FILE="${GIT_DIR}/syncalibur.failure"
OFFLINE_FLAG_FILE="${GIT_DIR}/syncalibur.offline"
ALERT_STATE_FILE="${GIT_DIR}/syncalibur.alert_ts"
ALERT_SENT_FILE="${GIT_DIR}/syncalibur.alert_sent"
ALERT_LOCK_FILE="${GIT_DIR}/syncalibur.alert.lock"
PAUSE_FILE="${GIT_DIR}/syncalibur.pause"
SHIELD_DISABLE_FILE="${GIT_DIR}/syncalibur.noshield"
SYNC_TRIGGER_FILE="${GIT_DIR}/syncalibur.sync"
UPD_TRIGGER_FILE="${GIT_DIR}/syncalibur.upd"
PUSH_STATE_FILE="${GIT_DIR}/syncalibur.push_state"

# launchd services installed by older versions send the output to the log, which log() writes as well; systemd keeps
# its own copy in the journal. Either way each line would be stored twice. Save fd 1 on fd 3 before command substitution
# redirects stdout, and use BSD stat's fstat(stdin) on macOS where stat(/dev/stdout) sees the devfs node, not the file.
stdout_dev_ino() {
  case "${OS_KERNEL}" in
    Darwin*|*BSD*)
      if [[ -x /usr/bin/stat ]]; then
        /usr/bin/stat -f '%d:%i' <&3 2>/dev/null
      else
        stat -f '%d:%i' <&3 2>/dev/null
      fi
      ;;
    *)
      stat -L -c '%d:%i' /dev/fd/3 2>/dev/null
      ;;
  esac
}

if [[ "${SYNCALIBUR_CMD}" == "run" && ! -t 1 ]]; then
  if [[ /dev/stdout -ef "${LOG_FILE}" ]]; then
    export SYNCALIBUR_BACKGROUND=1
  else
    _stdout_id=""
    { _stdout_id="$(stdout_dev_ino || true)"; } 3<&1
    if [[ -n "${_stdout_id}" ]]; then
      if [[ -n "${JOURNAL_STREAM:-}" && "${_stdout_id}" == "${JOURNAL_STREAM}" ]]; then
        export SYNCALIBUR_BACKGROUND=1
      elif [[ -e "${LOG_FILE}" ]]; then
        _log_id=""
        case "${OS_KERNEL}" in
          Darwin*|*BSD*)
            if [[ -x /usr/bin/stat ]]; then
              _log_id="$(/usr/bin/stat -L -f '%d:%i' "${LOG_FILE}" 2>/dev/null || true)"
            else
              _log_id="$(stat -L -f '%d:%i' "${LOG_FILE}" 2>/dev/null || true)"
            fi
            ;;
          *)
            _log_id="$(stat -L -c '%d:%i' "${LOG_FILE}" 2>/dev/null || true)"
            ;;
        esac
        [[ -n "${_log_id}" && "${_stdout_id}" == "${_log_id}" ]] && export SYNCALIBUR_BACKGROUND=1
      fi
    fi
    unset _stdout_id _log_id
  fi
fi

# The git directory of a repository, without asking git when it is the one this process works on
git_dir_of() {
  local target_repo="${1:-.}" g_dir
  if [[ "${target_repo}" == "${REPO_ROOT:-}" && -n "${GIT_DIR:-}" ]]; then
    printf '%s\n' "${GIT_DIR}"
    return 0
  fi
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || true)"
  printf '%s\n' "${g_dir:-${target_repo}/.git}"
}

are_shields_disabled() {
  if [[ "${SYNCALIBUR_SECRET_SHIELD:-true}" == "false" || "${SYNCALIBUR_SHIELD:-true}" == "false" || "${SYNCALIBUR_DISABLE_SHIELDS:-false}" == "true" ]]; then
    return 0
  fi
  local target_repo="${1:-${REPO_ROOT:-.}}" g_dir="${GIT_DIR:-}"
  [[ "${target_repo}" == "${REPO_ROOT:-}" && -n "${g_dir}" ]] || g_dir="$(git_dir_of "${target_repo}")"
  [[ -f "${g_dir}/syncalibur.noshield" ]]
}

record_push_state() {
  local state="$1" details="${2:-}" target_repo="${3:-${REPO_ROOT}}"
  local g_dir now_epoch now_human head_sha current=""
  g_dir="$(git_dir_of "${target_repo}")"
  now_epoch="$(date +%s)"
  now_human="$(date '+%H:%M:%S')"
  details="${details//$'\n'/ }"

  if [[ "${state}" == "IN_SYNC" ]]; then
    [[ "${ANNOUNCED_HOLD}" == "all:"* && "${target_repo}" == "${REPO_ROOT}" ]] && return 0
    head_sha="$(git -C "${target_repo}" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
    atomic_write_file "${g_dir}/syncalibur.last_push" "${now_epoch}|${now_human}|${head_sha}|${details}"
    # Pushing the rest does not end a hold
    if [[ "${target_repo}" == "${REPO_ROOT}" ]]; then
      if (( ${#QUARANTINED[@]} + ${#HELD[@]} > 0 )); then
        state="$(hold_state)"
        details="$(hold_details)"
      elif (( ! HOLDS_KNOWN )); then
        # Another process (the daemon) found it, and the files it is about may still be there
        [[ -f "${g_dir}/syncalibur.push_state" ]] && IFS= read -r current < "${g_dir}/syncalibur.push_state"
        case "${current}" in BLOCKED_SHIELD* | BLOCKED_SYNTAX*) has_changes_in_scope && return 0 ;; esac
      fi
    fi
  fi
  atomic_write_file "${g_dir}/syncalibur.push_state" "${state}|${now_epoch}|${now_human}|${details}"
}

get_push_status_summary() {
  local target_repo="${1:-${REPO_ROOT}}"
  local g_dir remote branch unpushed=0 queued="" s_state="" s_epoch="" s_details=""
  g_dir="$(git_dir_of "${target_repo}")"
  local state_file="${g_dir}/syncalibur.push_state"
  local last_push_file="${g_dir}/syncalibur.last_push"
  remote="$(get_remote "${target_repo}" 2>/dev/null || echo "origin")"
  branch="$(get_branch "${target_repo}" 2>/dev/null || echo "main")"
  unpushed="$(unpushed_count "${remote}" "${branch}" "${target_repo}" 2>/dev/null || echo 0)"
  (( unpushed > 0 )) && queued=" • ${unpushed} unpushed commit(s)"

  if [[ -f "${state_file}" ]]; then
    IFS='|' read -r s_state s_epoch _ s_details < "${state_file}" || true
    [[ "${s_epoch}" =~ ^[0-9]+$ ]] || s_epoch=0
    case "${s_state}" in
      BLOCKED_SHIELD)
        echo -e "${C_RED}⛨ BLOCKED BY SECRET SHIELD${C_RESET} ${C_SLATE}(${s_details}${queued})${C_RESET}"
        return 0
        ;;
      BLOCKED_SYNTAX)
        echo -e "${C_AMBER}▲ BLOCKED BY SYNTAX HOLD${C_RESET} ${C_SLATE}(${s_details}${queued})${C_RESET}"
        return 0
        ;;
      BLOCKED_CONFLICT)
        echo -e "${C_RED}✕ BLOCKED BY A MERGE CONFLICT${C_RESET} ${C_SLATE}(${s_details}${queued})${C_RESET}"
        return 0
        ;;
      PAUSED)
        echo -e "${C_AMBER}▲ PAUSED${C_RESET} ${C_SLATE}(${s_details}${queued})${C_RESET}"
        return 0
        ;;
      OFFLINE)
        echo -e "${C_AMBER}☁ OFFLINE${C_RESET} ${C_SLATE}(${s_details}${queued})${C_RESET}"
        return 0
        ;;
      PUSHING)
        # Older than any push can take: the process that wrote it was killed
        if (( $(date +%s) - s_epoch <= (PUSH_TIMEOUT ? PUSH_TIMEOUT * 4 + 60 : 86400) )); then
          echo -e "${C_CYAN}↗ PUSHING TO REMOTE...${C_RESET} ${C_SLATE}(${s_details})${C_RESET}"
          return 0
        fi
        ;;
      FAILED)
        echo -e "${C_RED}✕ PUSH FAILED${C_RESET} ${C_SLATE}(${s_details}${queued})${C_RESET}"
        return 0
        ;;
    esac
  fi

  if [[ -z "$(get_push_urls "${remote}")" && "${target_repo}" == "${REPO_ROOT}" ]]; then
    echo -e "${C_AMBER}● ONLY ON THIS COMPUTER${C_RESET} ${C_SLATE}(no remote; add one: git remote add origin <url>)${C_RESET}"
    return 0
  fi

  if (( unpushed > 0 )); then
    echo -e "${C_AMBER}● QUEUED (${unpushed} unpushed commit(s) pending push)${C_RESET}"
    return 0
  fi

  if [[ -f "${last_push_file}" ]]; then
    local lp_time lp_sha lp_targets
    IFS='|' read -r _ lp_time lp_sha lp_targets < "${last_push_file}"
    echo -e "${C_GREEN}✓ IN SYNC${C_RESET} ${C_SLATE}(Pushed at ${lp_time} • ${lp_sha} → ${lp_targets})${C_RESET}"
    return 0
  fi

  echo -e "${C_GREEN}✓ IN SYNC${C_RESET} ${C_SLATE}(Remote is up to date • 0 unpushed)${C_RESET}"
}

if [[ -n "${SYNCALIBUR_SERVICE_NAME:-${AUTO_SYNC_SERVICE_NAME:-}}" ]]; then
  SERVICE_NAME="${SYNCALIBUR_SERVICE_NAME:-${AUTO_SYNC_SERVICE_NAME}}"
elif [[ -n "${CONFIG_FILE}" && "$(basename "${CONFIG_FILE}")" != "syncalibur.env" && "$(basename "${CONFIG_FILE}")" != "syncalibur.env.example" ]]; then
  SERVICE_NAME="syncalibur-$(basename "${CONFIG_FILE}" .env | tr -cd 'A-Za-z0-9_-')"
else
  SERVICE_NAME="syncalibur"
fi

UNIT_FILE="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user/${SERVICE_NAME}.service"
PLIST_LABEL="com.syncalibur.${SERVICE_NAME}"
PLIST_FILE="${HOME}/Library/LaunchAgents/${PLIST_LABEL}.plist"
DESKTOP_FILE="${XDG_CONFIG_HOME:-${HOME}/.config}/autostart/${SERVICE_NAME}.desktop"

win_startup_vbs_path() {
  local appdata_posix=""
  if command -v cygpath >/dev/null 2>&1 && [[ -n "${APPDATA:-}" ]]; then
    appdata_posix="$(cygpath -u "${APPDATA}")"
  elif [[ -d "${HOME}/AppData/Roaming" ]]; then
    appdata_posix="${HOME}/AppData/Roaming"
  fi
  if [[ -n "${appdata_posix}" ]]; then
    printf '%s/Microsoft/Windows/Start Menu/Programs/Startup/%s.vbs\n' "${appdata_posix}" "${SERVICE_NAME}"
  else
    printf '%s/.config/syncalibur/%s.vbs\n' "${HOME}" "${SERVICE_NAME}"
  fi
}

# ==============================================================================
# Tunable Parameters & Filesystem Event Watcher Detection
# ==============================================================================

number_setting POLL_INTERVAL SYNCALIBUR_POLL_INTERVAL "${SYNCALIBUR_POLL_INTERVAL:-${AUTO_SYNC_POLL_INTERVAL:-3}}" 3 1
number_setting DEBOUNCE_WAIT SYNCALIBUR_DEBOUNCE_WAIT "${SYNCALIBUR_DEBOUNCE_WAIT:-${AUTO_SYNC_DEBOUNCE_WAIT:-5}}" 5 1
number_setting MAX_DEBOUNCE SYNCALIBUR_MAX_DEBOUNCE "${SYNCALIBUR_MAX_DEBOUNCE:-${AUTO_SYNC_MAX_DEBOUNCE:-60}}" 60 1
number_setting MAX_FILE_SIZE_MB SYNCALIBUR_MAX_FILE_SIZE_MB "${SYNCALIBUR_MAX_FILE_SIZE_MB:-${AUTO_SYNC_MAX_FILE_SIZE_MB:-50}}" 50 0
if [[ -n "${REPO_MAX_FILE_SIZE_MB}" ]]; then
  number_setting REPO_MAX_FILE_SIZE_MB MAX_FILE_SIZE_MB "${REPO_MAX_FILE_SIZE_MB}" 0 0
  if (( REPO_MAX_FILE_SIZE_MB > 0 && (MAX_FILE_SIZE_MB == 0 || REPO_MAX_FILE_SIZE_MB < MAX_FILE_SIZE_MB) )); then
    MAX_FILE_SIZE_MB="${REPO_MAX_FILE_SIZE_MB}"
  fi
fi
number_setting RETRY_BASE SYNCALIBUR_RETRY_BASE "${SYNCALIBUR_RETRY_BASE:-${AUTO_SYNC_RETRY_BASE:-30}}" 30 1
number_setting RETRY_MAX SYNCALIBUR_RETRY_MAX "${SYNCALIBUR_RETRY_MAX:-${AUTO_SYNC_RETRY_MAX:-900}}" 900 1
number_setting PUSH_TIMEOUT SYNCALIBUR_PUSH_TIMEOUT "${SYNCALIBUR_PUSH_TIMEOUT:-${AUTO_SYNC_PUSH_TIMEOUT:-120}}" 120 0
number_setting LOG_MAX_KB SYNCALIBUR_LOG_MAX_KB "${SYNCALIBUR_LOG_MAX_KB:-${AUTO_SYNC_LOG_MAX_KB:-1024}}" 1024 1
REMOTE_OVERRIDE="${SYNCALIBUR_REMOTE:-${AUTO_SYNC_REMOTE:-}}"
if [[ "${REMOTE_OVERRIDE}" == -* ]]; then
  config_warn "SYNCALIBUR_REMOTE='${REMOTE_OVERRIDE}' is not a remote name (ignored)."
  REMOTE_OVERRIDE=""
fi

MODE="${SYNCALIBUR_MODE:-autopilot}"
case "${MODE}" in
  manual | idle | sentinel)
    MODE="manual"
    BURST_COOLDOWN="${SYNCALIBUR_BURST_COOLDOWN:-0}"
    ;;
  *)
    MODE="autopilot"
    BURST_COOLDOWN="${SYNCALIBUR_BURST_COOLDOWN:-5}"
    ;;
esac
AUTO_TIDY="${SYNCALIBUR_AUTO_TIDY:-false}"
AUTO_PR="${SYNCALIBUR_AUTO_PR:-false}"
# How many unpushed commits make a burst, for the two settings above
TIDY_THRESHOLD="${SYNCALIBUR_TIDY_THRESHOLD:-3}"

DEFAULT_SENSITIVE_PATTERNS='.env .env.* *.tfstate *.tfstate.* *.tfvars *.tfvars.json credentials.json client_secret*.json service-account*.json service_account*.json *serviceaccount*.json azureProfile.json *.pem *.key *.p12 *.pfx *.pkcs12 *.jks *.keystore id_rsa* id_ecdsa* id_ed25519* id_dsa* *.asc secring.gpg *.kdbx kubeconfig *.kubeconfig *.ovpn *.tblk auth.json .netrc .npmrc .pypirc *.htpasswd *.dump *.rdb *.bak *.backup'
EFFECTIVE_SENSITIVE="${SYNCALIBUR_SENSITIVE_PATTERNS-${AUTO_SYNC_SENSITIVE_PATTERNS-${DEFAULT_SENSITIVE_PATTERNS}}}"
read -r -a SENSITIVE_PATTERNS <<< "${EFFECTIVE_SENSITIVE} ${REPO_SENSITIVE_PATTERNS}"

DEFAULT_BINARY_PATTERNS='*.iso *.img *.vmdk *.qcow2 *.tar *.gz *.tgz *.bz2 *.xz *.zip *.7z *.rar *.jar *.war *.ear *.exe *.dll *.so *.dylib *.bin *.o *.a *.pyc *.pyo *.class *.parquet *.avro *.db *.sqlite *.sqlite3'
EFFECTIVE_BINARY="${SYNCALIBUR_BINARY_PATTERNS-${DEFAULT_BINARY_PATTERNS}}"
read -r -a BINARY_PATTERNS <<< "${EFFECTIVE_BINARY}"
# "true": images, PDFs and other files with null bytes are synced too; the patterns above and the size limit still apply
SYNC_BINARY="${SYNCALIBUR_SYNC_BINARY:-false}"
# Seconds 'git commit' may take, with its hooks and signing; 0 = no limit
COMMIT_TIMEOUT="${SYNCALIBUR_COMMIT_TIMEOUT:-300}"
[[ "${COMMIT_TIMEOUT}" =~ ^[0-9]+$ ]] || COMMIT_TIMEOUT=300

number_setting BURST_COOLDOWN SYNCALIBUR_BURST_COOLDOWN "${BURST_COOLDOWN}" 5 0
number_setting TIDY_THRESHOLD SYNCALIBUR_TIDY_THRESHOLD "${TIDY_THRESHOLD}" 3 2
MAX_FILE_BYTES=$(( MAX_FILE_SIZE_MB * 1024 * 1024 ))

export GIT_TERMINAL_PROMPT=0
export GCM_INTERACTIVE=never

# GIT_SSH_COMMAND wins over core.sshCommand, so build it from the repository's own setting (often another key).
# Prints nothing when git should be left alone: a wrapper or plink may not know these options.
ssh_command_for() {
  local base first
  base="$(git -C "$1" config --get core.sshCommand 2>/dev/null || true)"
  [[ -n "${base}" || -n "${GIT_SSH:-}" ]] || base="ssh"
  first="${base%% *}"
  first="${first//[\"\']/}"
  case "${first##*[/\\]}" in
    ssh | ssh.exe)
      printf '%s\n' "${base} -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=accept-new"
      ;;
  esac
}

# A value we exported ourselves (fleet start, reload) belongs to another repository or an older config
if [[ -n "${SYNCALIBUR_SSH_COMMAND:-}" && "${GIT_SSH_COMMAND:-}" == "${SYNCALIBUR_SSH_COMMAND}" ]]; then
  unset GIT_SSH_COMMAND
fi
unset SYNCALIBUR_SSH_COMMAND
if [[ -z "${GIT_SSH_COMMAND:-}" ]]; then
  SYNCALIBUR_SSH_COMMAND="$(ssh_command_for "${REPO_ROOT}")"
  if [[ -n "${SYNCALIBUR_SSH_COMMAND}" ]]; then
    export SYNCALIBUR_SSH_COMMAND GIT_SSH_COMMAND="${SYNCALIBUR_SSH_COMMAND}"
  fi
fi

detect_fs_watcher() {
  if [[ "${USE_FS_EVENTS}" == "false" ]]; then
    echo "polling"
  elif command -v inotifywait >/dev/null 2>&1; then
    echo "inotifywait"
  elif command -v fswatch >/dev/null 2>&1; then
    echo "fswatch"
  else
    echo "polling"
  fi
}

FS_WATCHER="$(detect_fs_watcher)"

# ==============================================================================
# Provider Authentication Probing & Automatic Remote Repository Creation
# ==============================================================================

get_remote() {
  local target_repo="${1:-${REPO_ROOT}}" remotes
  remotes=$'\n'"$(git -C "${target_repo}" remote 2>/dev/null)"$'\n'
  # The name becomes a git argument: never one that git would read as an option, and a URL is not a remote either
  if [[ -n "${REMOTE_OVERRIDE}" && "${REMOTE_OVERRIDE}" != -* ]]; then
    if [[ "${remotes}" == *$'\n'"${REMOTE_OVERRIDE}"$'\n'* || "${REMOTE_OVERRIDE}" =~ ^[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]]; then
      echo "${REMOTE_OVERRIDE}"
      return 0
    fi
  fi
  case "${remotes}" in
    *$'\nall\n'*)    echo "all" ;;
    *$'\norigin\n'*) echo "origin" ;;
    *)
      local r
      while IFS= read -r r; do
        [[ -n "${r}" && "${r}" != -* ]] || continue
        echo "${r}"
        return 0
      done <<< "${remotes}"
      ;;
  esac
}

get_branch() {
  local target_repo="${1:-${REPO_ROOT}}"
  local ref
  # Not --short: with a tag of the same name it answers 'heads/main'
  ref="$(git -C "${target_repo}" symbolic-ref --quiet HEAD 2>/dev/null || true)"
  [[ "${ref}" == refs/heads/?* ]] || return 1
  echo "${ref#refs/heads/}"
}

parse_remote_url() {
  local url="$1"
  local proto="SSH" host="" path="" provider="" owner=""

  if [[ "${url}" =~ ^(https?|git)://([^/]+)/(.+)$ ]]; then
    proto="HTTPS"
    [[ "${BASH_REMATCH[1]}" == "http" ]] && proto="HTTP"
    [[ "${BASH_REMATCH[1]}" == "git" ]] && proto="git"
    host="${BASH_REMATCH[2]}"
    path="${BASH_REMATCH[3]}"
    host="${host##*@}"
  elif [[ "${url}" =~ ^ssh://([^/]+)/(.+)$ ]]; then
    host="${BASH_REMATCH[1]}"
    path="${BASH_REMATCH[2]}"
    host="${host##*@}"
    host="${host%%:*}"
  # scp style, user@host:path or an alias from ~/.ssh/config; one letter before the colon is a Windows drive
  elif [[ "${url}" =~ ^([^@/:]+@)?([^@/:][^@/:]+):(.+)$ && "${url}" != *://* ]]; then
    host="${BASH_REMATCH[2]}"
    path="${BASH_REMATCH[3]}"
  else
    proto="Local"
    host="local"
    path="${url#file://}"
    [[ "${path}" == *://* ]] && path="$(mask_sensitive_text "${path}")"
  fi

  path="${path%.git}"
  [[ "${host}" == "local" ]] || path="${path#/}"
  owner="${path%%/*}"

  case "${host}" in
    *github.com*)                     provider="GitHub" ;;
    *gitlab.com*|*gitlab.*)           provider="GitLab" ;;
    *bitbucket.org*)                  provider="Bitbucket" ;;
    *dev.azure.com*|*visualstudio.*)  provider="Azure DevOps" ;;
    local)                            provider="Local Path" ;;
    *)                                provider="${host}" ;;
  esac

  printf '%s|%s|%s|%s\n' "${provider}" "${path}" "${proto}" "${owner}"
}

get_push_urls() {
  local remote="$1"
  [[ -n "${remote}" ]] || return 1
  git -C "${REPO_ROOT}" remote get-url --push --all -- "${remote}" 2>/dev/null \
    || git -C "${REPO_ROOT}" config --get-all "remote.${remote}.pushurl" 2>/dev/null \
    || git -C "${REPO_ROOT}" config --get-all "remote.${remote}.url" 2>/dev/null
}

describe_push_targets_inline() {
  local remote="$1" url parsed provider slug summary=""
  while IFS= read -r url; do
    [[ -z "${url}" ]] && continue
    parsed="$(parse_remote_url "${url}")"
    provider="${parsed%%|*}"
    slug="${parsed#*|}"
    slug="${slug%%|*}"
    if [[ -z "${summary}" ]]; then
      summary="${provider}: ${slug}"
    else
      summary="${summary}, ${provider}: ${slug}"
    fi
  done < <(get_push_urls "${remote}")
  echo "${summary:-${remote} (no URL yet)}"
}

detect_auth_credential() {
  local key_file
  for key_file in "${HOME}/.ssh/id_ed25519" "${HOME}/.ssh/id_ecdsa" "${HOME}/.ssh/id_rsa"; do
    if [[ -f "${key_file}" ]]; then
      basename "${key_file}"
      return 0
    fi
  done
  local helper
  helper="$(git -C "${REPO_ROOT}" config --get credential.helper 2>/dev/null || true)"
  if [[ -n "${helper}" ]]; then
    echo "credential.${helper}"
    return 0
  fi
  echo "default"
}

# Is this host behind one of the remotes (SSH aliases like github-work included), or about to get a new repository?
provider_in_use() {
  [[ "${AUTO_CREATE_REMOTE}" == "true" ]] && return 0
  git -C "${REPO_ROOT}" config --get-regexp '^remote\..*\.(push)?url$' 2>/dev/null | grep -i "$1" >/dev/null
}

probe_provider_auth() {
  local now mtime
  now="$(date +%s)"
  if [[ -f "${AUTH_CACHE_FILE}" ]]; then
    mtime="$(file_mtime_epoch "${AUTH_CACHE_FILE}")"
    if (( now - mtime < 600 )); then
      cat "${AUTH_CACHE_FILE}"
      return 0
    fi
  fi

  local gh_user="" gh_via="" gl_user="" gl_via="" out
  # Runs before the daemon's first log line and before each dashboard: every probe has a limit of its own, and
  # hosts this repository doesn't use are not contacted at all.
  if provider_in_use github; then
    if command -v gh >/dev/null 2>&1; then
      out="$(run_with_timeout 5 gh auth status 2>&1 </dev/null || true)"
      if [[ "${out}" =~ account[[:space:]]+([A-Za-z0-9_.-]+) ]]; then
        gh_user="${BASH_REMATCH[1]}"
        gh_via="gh+SSH"
      fi
    fi
    if [[ -z "${gh_user}" && -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]] && command -v curl >/dev/null 2>&1; then
      local _ght="${GH_TOKEN:-${GITHUB_TOKEN}}"
      out="$(printf 'header = "Authorization: token %s"\n' "${_ght}" | curl -fsSL -m 4 -K - https://api.github.com/user 2>/dev/null || true)"
      if [[ "${out}" =~ \"login\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
        gh_user="${BASH_REMATCH[1]}"
        gh_via="token"
      fi
    fi
    if [[ -z "${gh_user}" ]] && command -v ssh >/dev/null 2>&1; then
      out="$(run_with_timeout 6 ssh -T -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=3 git@github.com 2>&1 </dev/null || true)"
      if [[ "${out}" =~ Hi[[:space:]]+([^!]+)! ]]; then
        gh_user="${BASH_REMATCH[1]}"
        gh_via="SSH"
      fi
    fi
  fi

  if provider_in_use gitlab; then
    if command -v glab >/dev/null 2>&1; then
      out="$(run_with_timeout 5 glab auth status 2>&1 </dev/null || true)"
      if [[ "${out}" =~ Logged[[:space:]]+in[[:space:]]+to[[:space:]]+[^[:space:]]+[[:space:]]+as[[:space:]]+([A-Za-z0-9_.-]+) ]]; then
        gl_user="${BASH_REMATCH[1]}"
        gl_via="glab"
      fi
    fi
    if [[ -z "${gl_user}" && -n "${GITLAB_TOKEN:-}" ]] && command -v curl >/dev/null 2>&1; then
      out="$(printf 'header = "PRIVATE-TOKEN: %s"\n' "${GITLAB_TOKEN}" | curl -fsSL -m 4 -K - https://gitlab.com/api/v4/user 2>/dev/null || true)"
      if [[ "${out}" =~ \"username\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
        gl_user="${BASH_REMATCH[1]}"
        gl_via="token"
      fi
    fi
    if [[ -z "${gl_user}" ]] && command -v ssh >/dev/null 2>&1; then
      out="$(run_with_timeout 6 ssh -T -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=3 git@gitlab.com 2>&1 </dev/null || true)"
      if [[ "${out}" =~ Welcome[[:space:]]+to[[:space:]]+GitLab,[[:space:]]*@([A-Za-z0-9_.-]+)! ]]; then
        gl_user="${BASH_REMATCH[1]}"
        gl_via="SSH"
      fi
    fi
  fi

  local line="${gh_user}|${gh_via}|${gl_user}|${gl_via}"
  atomic_write_file "${AUTH_CACHE_FILE}" "${line}"
  printf '%s\n' "${line}"
}

# Prints name|email|user@host|key|github user|via|gitlab user|via. Looking never changes the repository; only the
# daemon sets an identity, and only when git would refuse to commit without one.
detect_user_identity() {
  local ident git_name="" git_email="" sys_user sys_host ssh_key auth_line gh_user gh_via gl_user gl_via
  sys_user="${USER:-$(id -un 2>/dev/null || echo user)}"
  sys_host="$(hostname -s 2>/dev/null || uname -n 2>/dev/null || echo localhost)"
  ssh_key="$(detect_auth_credential)"
  auth_line="$(probe_provider_auth)"
  IFS='|' read -r gh_user gh_via gl_user gl_via <<< "${auth_line}"

  if ! ident="$(git -C "${REPO_ROOT}" var GIT_AUTHOR_IDENT 2>/dev/null)" && [[ "${SYNCALIBUR_CMD}" == "run" ]]; then
    git -C "${REPO_ROOT}" config --get user.name >/dev/null 2>&1 \
      || git -C "${REPO_ROOT}" config user.name "${gh_user:-${gl_user:-${sys_user}}}" 2>/dev/null || true
    # Not <name>@users.noreply.github.com: that address belongs to whoever has this name on GitHub
    git -C "${REPO_ROOT}" config --get user.email >/dev/null 2>&1 \
      || git -C "${REPO_ROOT}" config user.email "${sys_user}@${sys_host}" 2>/dev/null || true
    ident="$(git -C "${REPO_ROOT}" var GIT_AUTHOR_IDENT 2>/dev/null)"
  fi
  if [[ "${ident}" =~ ^(.*)\ \<([^\>]*)\>\ [0-9]+\ [-+0-9]+$ ]]; then
    git_name="${BASH_REMATCH[1]//|/ }"
    git_email="${BASH_REMATCH[2]//|/ }"
  fi

  printf '%s|%s|%s@%s|%s|%s|%s|%s|%s\n' \
    "${git_name}" "${git_email}" "${sys_user}" "${sys_host}" "${ssh_key}" \
    "${gh_user}" "${gh_via}" "${gl_user}" "${gl_via}"
}

auto_create_or_bind_remote() {
  [[ "${AUTO_CREATE_REMOTE}" == "true" ]] || return 1

  local target_slug="${1:-}" target_provider="${2:-}"
  local repo_name auth_line gh_user gh_via gl_user gl_via is_private="true"
  # Both hosts allow only these characters, and the name goes into JSON and a URL below
  repo_name="$(basename "${REPO_ROOT}" | tr -c 'A-Za-z0-9._\n-' '-')"
  [[ "${REPO_VISIBILITY}" == "public" ]] && is_private="false"

  auth_line="$(probe_provider_auth)"
  IFS='|' read -r gh_user gh_via gl_user gl_via <<< "${auth_line}"

  local slug_re='^[A-Za-z0-9._][A-Za-z0-9._-]*(/[A-Za-z0-9._][A-Za-z0-9._-]*)+$'

  if [[ "${target_provider}" == "GitHub" || ( -z "${target_provider}" && -n "${gh_user}" ) ]]; then
    local slug="${target_slug:-${gh_user}/${repo_name}}"
    [[ "${slug}" =~ ${slug_re} ]] || return 1
    local name_only="${slug##*/}"
    if command -v gh >/dev/null 2>&1 && [[ -n "${gh_user}" ]]; then
      local existing
      existing="$(run_with_timeout 15 gh repo view "${slug}" --json isEmpty,isPrivate -q '"\(.isEmpty) \(.isPrivate)"' 2>/dev/null </dev/null || true)"
      if [[ -n "${existing}" && "${existing}" != "true ${is_private}" ]]; then
        # Same folder name, different project: pushing there would mix or publish it
        notice "▲ GitHub repository '${slug}' already exists and is not an empty ${REPO_VISIBILITY} one, so nothing is pushed there. If it is the right one: git remote add origin git@github.com:${slug}.git"
        return 1
      fi
      [[ -n "${existing}" ]] || log "✦ Creating ${REPO_VISIBILITY} GitHub repository '${slug}' via GitHub CLI..."
      if [[ -n "${existing}" ]] || run_with_timeout 30 gh repo create "--${REPO_VISIBILITY}" -- "${slug}" >/dev/null 2>&1 </dev/null; then
        if ! git -C "${REPO_ROOT}" remote get-url origin >/dev/null 2>&1; then
          git -C "${REPO_ROOT}" remote add origin "git@github.com:${slug}.git" 2>/dev/null || true
        fi
        log "✓ GitHub repository ready: git@github.com:${slug}.git"
        return 0
      fi
    elif [[ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]] && command -v curl >/dev/null 2>&1; then
      log "✦ Creating ${REPO_VISIBILITY} GitHub repository '${slug}' via GitHub API..."
      local _ght="${GH_TOKEN:-${GITHUB_TOKEN}}"
      if printf 'header = "Authorization: token %s"\nheader = "Accept: application/vnd.github+json"\n' "${_ght}" | \
        curl -fsSL -m 10 -X POST -K - https://api.github.com/user/repos \
        -d "{\"name\":$(json_string "${name_only}"),\"private\":${is_private}}" >/dev/null 2>&1; then
        if ! git -C "${REPO_ROOT}" remote get-url origin >/dev/null 2>&1; then
          git -C "${REPO_ROOT}" remote add origin "git@github.com:${slug}.git" 2>/dev/null || true
        fi
        log "✓ GitHub repository ready: git@github.com:${slug}.git"
        return 0
      fi
    fi
  fi

  if [[ "${target_provider}" == "GitLab" || ( -z "${target_provider}" && -n "${gl_user}" ) ]]; then
    local slug="${target_slug:-${gl_user}/${repo_name}}"
    [[ "${slug}" =~ ${slug_re} ]] || return 1
    local name_only="${slug##*/}"
    if command -v glab >/dev/null 2>&1 && [[ -n "${gl_user}" ]]; then
      log "✦ Creating ${REPO_VISIBILITY} GitLab project '${slug}' via GitLab CLI..."
      run_with_timeout 30 glab repo create "--${REPO_VISIBILITY}" -- "${slug}" >/dev/null 2>&1 </dev/null || true
    elif [[ -n "${GITLAB_TOKEN:-}" ]] && command -v curl >/dev/null 2>&1; then
      log "✦ Creating ${REPO_VISIBILITY} GitLab project '${slug}' via GitLab API..."
      printf 'header = "PRIVATE-TOKEN: %s"\n' "${GITLAB_TOKEN}" | \
        curl -fsSL -m 10 -X POST -K - \
        --data-urlencode "name=${name_only}" \
        --data-urlencode "visibility=${REPO_VISIBILITY}" \
        "https://gitlab.com/api/v4/projects" >/dev/null 2>&1 || true
    fi
    if [[ -n "${gl_user}" ]] && ! git -C "${REPO_ROOT}" remote get-url origin >/dev/null 2>&1; then
      git -C "${REPO_ROOT}" remote add origin "git@gitlab.com:${slug}.git" 2>/dev/null || true
      log "✓ Bound remote 'origin' -> git@gitlab.com:${slug}.git (GitLab push-to-create ready)"
      return 0
    fi
  fi

  return 1
}

# ==============================================================================
# Terminal Theme, High-Definition PNG Emblem Renderer & Styled Log Formatter
# ==============================================================================

# Colour depth: none for pipes/NO_COLOR/dumb terminals (https://no-color.org),
# 256 when the terminal does not advertise truecolor, else 24-bit.
# Set directly (not via $(...)) so `-t 1` tests the real stdout tty, not a capture pipe.
syncalibur_color_depth() {
  if [[ -n "${NO_COLOR+x}" || "${TERM:-}" == "dumb" || ! -t 1 ]]; then
    SYNCALIBUR_COLOR_DEPTH=0
  elif [[ "${COLORTERM:-}" =~ ^(truecolor|24bit)$ || -n "${VTE_VERSION:-}${KONSOLE_VERSION:-}${KITTY_WINDOW_ID:-}${WEZTERM_EXECUTABLE:-}${WT_SESSION:-}" || "${OS_KERNEL:-}" =~ ^(MINGW|MSYS|CYGWIN) ]]; then
    SYNCALIBUR_COLOR_DEPTH=24
  else
    SYNCALIBUR_COLOR_DEPTH=8
  fi
}
syncalibur_color_depth
case "${SYNCALIBUR_COLOR_DEPTH}" in
  24)
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
    C_GOLD=$'\033[38;2;245;194;66m'; C_CYAN=$'\033[38;2;56;189;248m'
    C_GREEN=$'\033[38;2;52;211;153m'; C_RED=$'\033[38;2;248;113;113m'
    C_AMBER=$'\033[38;2;251;191;36m'; C_SLATE=$'\033[38;2;148;163;184m'
    C_WHITE=$'\033[38;2;241;245;249m' ;;
  8)
    # Nearest xterm-256 cells to the truecolor palette above
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
    C_GOLD=$'\033[38;5;221m'; C_CYAN=$'\033[38;5;75m'
    C_GREEN=$'\033[38;5;79m'; C_RED=$'\033[38;5;210m'
    C_AMBER=$'\033[38;5;214m'; C_SLATE=$'\033[38;5;103m'
    C_WHITE=$'\033[38;5;255m' ;;
  *)
    C_RESET=''; C_BOLD=''; C_GOLD=''; C_CYAN=''
    C_GREEN=''; C_RED=''; C_AMBER=''; C_SLATE=''; C_WHITE='' ;;
esac
export SYNCALIBUR_COLOR_DEPTH

ensure_logo_ansi() {
  [[ -f "${LOGO_ANSI_FILE}" ]] && return 0
  [[ -f "${LOGO_PNG_FILE}" ]] || return 1
  if command -v python3 >/dev/null 2>&1 && python3 -c "import PIL" >/dev/null 2>&1; then
    python3 - "${LOGO_PNG_FILE}" "${LOGO_ANSI_FILE}" 2>/dev/null << 'PY' && return 0
import sys
from PIL import Image, ImageEnhance, ImageFilter
QUADS = [" ", "▘", "▝", "▀", "▖", "▌", "▞", "▛", "▗", "▚", "▐", "▜", "▄", "▙", "▟", "█"]
src, dst = sys.argv[1], sys.argv[2]
im = Image.open(src).convert("RGBA")
bbox = im.getbbox()
if bbox:
    im = im.crop(bbox)
COLS, ROWS = 44, 21
im_sub = im.resize((COLS * 2, ROWS * 2), Image.Resampling.LANCZOS)
rgb = im_sub.convert("RGB").filter(ImageFilter.UnsharpMask(radius=1.1, percent=175, threshold=2))
rgb = ImageEnhance.Color(ImageEnhance.Contrast(rgb).enhance(1.22)).enhance(1.25)
px_rgb, px_a = rgb.load(), im_sub.split()[3].load()
lines = []
for cy in range(ROWS):
    row = []
    for cx in range(COLS):
        coords = [(cx*2, cy*2), (cx*2+1, cy*2), (cx*2, cy*2+1), (cx*2+1, cy*2+1)]
        alphas = [px_a[x, y] for x, y in coords]
        colors = [px_rgb[x, y] for x, y in coords]
        mask, active = 0, []
        for i, a in enumerate(alphas):
            if a >= 85:
                if a < 220:
                    f = a / 255.0
                    colors[i] = (int(colors[i][0]*f), int(colors[i][1]*f), int(colors[i][2]*f))
                mask |= (1 << i); active.append(i)
        if mask == 0:
            row.append("\033[0m ")
        elif mask != 15:
            r = sum(colors[i][0] for i in active) // len(active)
            g = sum(colors[i][1] for i in active) // len(active)
            b = sum(colors[i][2] for i in active) // len(active)
            row.append(f"\033[0m\033[38;2;{r};{g};{b}m{QUADS[mask]}")
        else:
            best_err, best_m, best_fg, best_bg = 1e18, 3, colors[0], colors[2]
            for m in range(1, 8):
                g1 = [colors[i] for i in range(4) if (m >> i) & 1]
                g2 = [colors[i] for i in range(4) if not ((m >> i) & 1)]
                c1 = tuple(sum(c[k] for c in g1) // len(g1) for k in range(3))
                c2 = tuple(sum(c[k] for c in g2) // len(g2) for k in range(3))
                err = sum(sum((c[k]-c1[k])**2 for k in range(3)) for c in g1) + sum(sum((c[k]-c2[k])**2 for k in range(3)) for c in g2)
                if m == 3:
                    err *= 0.92
                if err < best_err:
                    best_err, best_m, best_fg, best_bg = err, m, c1, c2
            r1, g1, b1 = best_fg; r2, g2, b2 = best_bg
            row.append(f"\033[38;2;{r1};{g1};{b1}m\033[48;2;{r2};{g2};{b2}m{QUADS[best_m]}")
    row.append("\033[0m")
    lines.append("".join(row))
with open(dst, "w") as f:
    f.write("\n".join(lines) + "\n")
PY
  fi
  if ensure_go_engine; then
    "${GO_ENGINE_BIN}" render-logo "${LOGO_PNG_FILE}" "${LOGO_ANSI_FILE}" 2>/dev/null && return 0
  fi
  return 1
}

render_sparkline() {
  if ensure_go_engine; then
    "${GO_ENGINE_BIN}" sparkline "${REPO_ROOT}" 2>/dev/null && return 0
  fi
  local cnt
  cnt="$(git -C "${REPO_ROOT}" rev-list --count --since="7 days ago" HEAD 2>/dev/null || echo 0)"
  printf '%s▂▄▆█%s %s(7d: %s commits)%s' "${C_GREEN}" "${C_RESET}" "${C_SLATE}" "${cnt}" "${C_RESET}"
}

format_log_line() {
  # Git's progress output has escape sequences and carriage returns in it
  local raw="${1//[[:cntrl:]]/}"
  if [[ "${raw}" =~ ^\[([0-9]{4}-[0-9]{2}-[0-9]{2})\ ([0-9]{2}:[0-9]{2}:[0-9]{2})\]\ (.*)$ ]]; then
    local ts="${BASH_REMATCH[2]}"
    local msg="${BASH_REMATCH[3]}"
    local badge_color="${C_SLATE}"
    local badge_text="◈ INFO     "
    local msg_color="${C_WHITE}"

    case "${msg}" in
      *"Syncalibur started"*|*"Syncalibur online"*|*"başlatıldı"*)
        badge_color="${C_GOLD}"; badge_text="● ONLINE   "; msg_color="${C_GOLD}${C_BOLD}" ;;
      *"Targets:"*|*"Identity:"*|*"Poll:"*|*"Kontrol aralığı:"*)
        badge_color="${C_CYAN}"; badge_text="◆ TELEMETRY"; msg_color="${C_SLATE}" ;;
      *"Self-Update:"*|*"Self-Sync:"*|*"hot-reloading"*)
        badge_color="${C_CYAN}${C_BOLD}"; badge_text="⟳ SELF-SYNC"; msg_color="${C_CYAN}" ;;
      *"Fast-forward"*|*"Rebase"*|*"Divergence"*)
        badge_color="${C_CYAN}"; badge_text="⇄ BI-SYNC  "; msg_color="${C_CYAN}" ;;
      *"Creating "*|*"repository ready"*|*"Bound remote"*)
        badge_color="${C_GOLD}"; badge_text="✦ AUTOREPO "; msg_color="${C_GOLD}" ;;
      *"Changes detected"*|*"Değişiklik algılandı"*)
        badge_color="${C_CYAN}"; badge_text="● DETECTED "; msg_color="${C_CYAN}" ;;
      *"[SECRET SHIELD]"*)
        badge_color="${C_RED}${C_BOLD}"; badge_text="⛨ QUARANTINE"; msg_color="${C_RED}" ;;
      *"[SYNTAX HOLD]"*)
        badge_color="${C_AMBER}${C_BOLD}"; badge_text="▲ SYNTAX HOLD"; msg_color="${C_AMBER}" ;;
      *"Committed"*|*"Commit oluşturuldu"*)
        badge_color="${C_GREEN}"; badge_text="✓ COMMIT   "; msg_color="${C_GREEN}" ;;
      *"Pushing"*|*"Uzak depoya"*)
        badge_color="${C_GOLD}"; badge_text="↗ PUSHING  "; msg_color="${C_GOLD}" ;;
      *"Push succeeded"*|*"Başarıyla pushlandı"*)
        badge_color="${C_GREEN}${C_BOLD}"; badge_text="✓ SYNCED   "; msg_color="${C_GREEN}${C_BOLD}" ;;
      *"Not committing"*)
        badge_color="${C_AMBER}"; badge_text="⛨ GUARD    "; msg_color="${C_AMBER}" ;;
      *"Push failed"*|*"timed out"*|*"failed"*|*"conflict"*|*"Another Syncalibur"*|*"SYNC FAILED"*)
        badge_color="${C_RED}${C_BOLD}"; badge_text="✕ ERROR    "; msg_color="${C_RED}" ;;
      *"Retrying"*)
        badge_color="${C_AMBER}"; badge_text="⟳ RETRY    "; msg_color="${C_AMBER}" ;;
      *"paused"*)
        badge_color="${C_AMBER}"; badge_text="▲ PAUSED   "; msg_color="${C_AMBER}" ;;
      *"stopped"*|*"durduruldu"*)
        badge_color="${C_RED}"; badge_text="■ STOPPED  "; msg_color="${C_SLATE}" ;;
    esac

    printf '%s[%s]%s %s⟪%s⟫%s %s%s%s\n' \
      "${C_SLATE}" "${ts}" "${C_RESET}" \
      "${badge_color}" "${badge_text}" "${C_RESET}" \
      "${msg_color}" "${msg}" "${C_RESET}"
  else
    printf '           %s│ %s%s\n' "${C_SLATE}" "${raw}" "${C_RESET}"
  fi
}

describe_notify_channels() {
  local -a ch=()
  if [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" ]]; then
    ch+=("${C_CYAN}✓ Telegram Bot${C_RESET}")
  fi
  if [[ -n "${WEBHOOK_URL}" ]]; then
    local lurl
    lurl="$(tr '[:upper:]' '[:lower:]' <<< "${WEBHOOK_URL}")"
    if [[ "${lurl}" == *"discord"* ]]; then
      ch+=("${C_CYAN}✓ Discord Webhook${C_RESET}")
    elif [[ "${lurl}" == *"slack.com"* ]]; then
      ch+=("${C_CYAN}✓ Slack Webhook${C_RESET}")
    elif [[ "${lurl}" == *"api.telegram.org"* ]]; then
      ch+=("${C_CYAN}✓ Telegram Webhook${C_RESET}")
    else
      ch+=("${C_CYAN}✓ Custom Webhook${C_RESET}")
    fi
  fi
  [[ "${ALERT_TERMINAL}" == "true" ]] && ch+=("${C_CYAN}✓ Alert Popup${C_RESET}")
  if (( ${#ch[@]} == 0 )); then
    printf '%s' "${C_AMBER}○ No failure alerts${C_RESET}"
    return 0
  fi
  local out="${ch[0]}" i
  for (( i = 1; i < ${#ch[@]}; i++ )); do
    out="${out} ${C_SLATE}•${C_RESET} ${ch[$i]}"
  done
  printf '%s' "${out}"
}

daemon_resource_badge() {
  local pid="$1"
  [[ -n "${pid}" ]] || return 0
  local ps_line cpu_pct rss_kb rss_mb comm_name
  ps_line="$(ps -p "${pid}" -o %cpu=,%mem=,rss=,comm= 2>/dev/null | head -n 1 || true)"
  if [[ -n "${ps_line}" ]]; then
    read -r cpu_pct _ rss_kb comm_name <<< "${ps_line}"
    if [[ "${rss_kb:-0}" =~ ^[0-9]+$ ]] && (( rss_kb > 0 )); then
      rss_mb="$(awk -v kb="${rss_kb}" 'BEGIN { printf "%.1f", kb / 1024.0 }')"
      printf '%s[%s • CPU %s%% • RAM %s MB]%s' "${C_SLATE}" "${comm_name:-syncalibur}" "${cpu_pct:-0.0}" "${rss_mb}" "${C_RESET}"
      return 0
    fi
  fi
  return 0
}

print_syncalibur_dashboard() {
  ensure_logo_ansi

  local pid state_str autostart_str branch remote unpushed_str cfg_short watch_short self_str engine_badge res_badge=""
  pid="$(daemon_pid || true)"
  if [[ -f "${PAUSE_FILE}" && -n "${pid}" ]]; then
    state_str="${C_AMBER}${C_BOLD}▲ PAUSED${C_RESET} ${C_SLATE}(PID ${pid} • continue with 'syncalibur resume')${C_RESET}"
  elif [[ -n "${pid}" ]]; then
    res_badge="$(daemon_resource_badge "${pid}")"
    state_str="${C_GREEN}${C_BOLD}● ONLINE${C_RESET} ${C_SLATE}(PID ${pid})${C_RESET} ${res_badge}"
  else
    state_str="${C_RED}${C_BOLD}○ OFFLINE${C_RESET} ${C_SLATE}(start with: $(start_command))${C_RESET}"
    [[ -f "${PAUSE_FILE}" ]] && state_str="${C_RED}${C_BOLD}○ OFFLINE${C_RESET} ${C_SLATE}(and paused)${C_RESET}"
  fi

  if is_service_installed; then
    autostart_str="${C_GREEN}✓ Enabled${C_RESET} ${C_SLATE}(${SERVICE_NAME} • ${SERVICE_BACKEND})${C_RESET}"
  else
    autostart_str="${C_AMBER}○ Not installed${C_RESET} ${C_SLATE}(${SERVICE_BACKEND})${C_RESET}"
  fi

  if ensure_go_engine; then
    engine_badge="${C_CYAN}Go Engine + ${FS_WATCHER}${C_RESET}"
  else
    engine_badge="${C_SLATE}Bash + ${FS_WATCHER}${C_RESET}"
  fi

  remote="$(get_remote)"
  branch="$(get_branch || echo detached)"
  if [[ -f "${FAIL_REPORT_FILE}" ]]; then
    local fail_reason_short
    fail_reason_short="$(sed -n '4p' "${FAIL_REPORT_FILE}" 2>/dev/null | cut -c1-48)"
    unpushed_str="${C_RED}${C_BOLD}✕ SYNC FAILED:${C_RESET} ${C_RED}${fail_reason_short:-see syncalibur alert}${C_RESET}"
  elif [[ "${branch}" != "detached" ]]; then
    local up_cnt
    up_cnt="$(cd "${REPO_ROOT}" && unpushed_count "${remote}" "${branch}")"
    if [[ -z "$(get_push_urls "${remote}")" ]]; then
      unpushed_str="${C_AMBER}○ local only, no remote${C_RESET}  ${C_SLATE}•${C_RESET}  $(render_sparkline)"
    elif (( up_cnt == 0 )); then
      unpushed_str="${C_GREEN}✓ 0 unpushed commits (in sync)${C_RESET}  ${C_SLATE}•${C_RESET}  $(render_sparkline)"
    else
      unpushed_str="${C_AMBER}● ${up_cnt} commit(s) queued${C_RESET}  ${C_SLATE}•${C_RESET}  $(render_sparkline)"
    fi
  else
    unpushed_str="${C_AMBER}▲ Detached HEAD (paused)${C_RESET}"
  fi

  local id_raw git_user git_email sys_ident ssh_cred gh_user gh_via gl_user gl_via
  id_raw="$(detect_user_identity)"
  IFS='|' read -r git_user git_email sys_ident ssh_cred gh_user gh_via gl_user gl_via <<< "${id_raw}"
  local author_str="${C_WHITE}${C_BOLD}${git_user}${C_RESET} ${C_SLATE}<${git_email}> (${sys_ident})${C_RESET}"
  if [[ -z "${git_email}" ]]; then
    author_str="${C_AMBER}not set — run: git config --global user.email you@example.com${C_RESET}"
  fi

  local auth_badges=""
  if [[ -n "${gh_user}" ]]; then
    auth_badges="${C_GREEN}✓ GitHub: @${gh_user}${C_RESET} ${C_SLATE}(${gh_via})${C_RESET}"
  fi
  if [[ -n "${gl_user}" ]]; then
    [[ -n "${auth_badges}" ]] && auth_badges="${auth_badges}  ${C_SLATE}•${C_RESET}  "
    auth_badges="${auth_badges}${C_GREEN}✓ GitLab: @${gl_user}${C_RESET} ${C_SLATE}(${gl_via})${C_RESET}"
  fi
  [[ -z "${auth_badges}" ]] && auth_badges="${C_SLATE}no GitHub/GitLab login checked (credential: ${ssh_cred})${C_RESET}"

  local -a dest_lines=()
  local url parsed provider slug proto owner idx=0
  while IFS= read -r url; do
    [[ -z "${url}" ]] && continue
    idx=$(( idx + 1 ))
    parsed="$(parse_remote_url "${url}")"
    IFS='|' read -r provider slug proto owner <<< "${parsed}"
    local p_color="${C_CYAN}"
    [[ "${provider}" == "GitHub" ]] && p_color="${C_WHITE}${C_BOLD}"
    [[ "${provider}" == "GitLab" ]] && p_color="${C_AMBER}${C_BOLD}"
    dest_lines+=("  ${C_GOLD}◈${C_RESET} ${C_BOLD}Push #${idx}   :${C_RESET} ${p_color}${provider}${C_RESET} ${C_SLATE}→${C_RESET} ${C_CYAN}${slug}${C_RESET} ${C_SLATE}[${branch} • ${proto}]${C_RESET}")
  done < <(get_push_urls "${remote}")

  if (( ${#dest_lines[@]} == 0 )); then
    local dest_str="None — commits stay on this machine (add one: git remote add origin <url>)"
    [[ "${AUTO_CREATE_REMOTE}" == "true" ]] && dest_str="None yet — a ${REPO_VISIBILITY} repo is created on first push"
    dest_lines+=("  ${C_GOLD}◈${C_RESET} ${C_BOLD}Push Dest :${C_RESET} ${C_AMBER}${dest_str}${C_RESET}")
  fi

  if [[ "${SELF_AUTO_UPDATE}" == "true" && -n "${SELF_REPO_ROOT}" ]]; then
    local self_rev self_short
    self_rev="$(git -C "${SELF_REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo main)"
    self_short="${SELF_REPO_ROOT/#${HOME}/~}"
    self_str="${C_GREEN}✓ Watching & Auto-Updating${C_RESET} ${C_SLATE}(${self_short} @ ${self_rev} • every ${SELF_CHECK_INTERVAL}s)${C_RESET}"
  else
    self_str="${C_SLATE}Disabled${C_RESET}"
  fi

  local notify_str
  notify_str="$(describe_notify_channels)"
  local autorepo_str="${C_GREEN}✓ Two-way sync${C_RESET}"
  [[ "${BIDIRECTIONAL_SYNC}" == "false" ]] && autorepo_str="${C_SLATE}○ One-way (push only)${C_RESET}"
  if [[ "${SEMANTIC_COMMITS}" == "false" ]]; then
    autorepo_str="${autorepo_str} ${C_SLATE}• ○ Simple commit messages${C_RESET}"
  else
    autorepo_str="${autorepo_str} ${C_SLATE}•${C_RESET} ${C_GREEN}✓ Semantic Commits${C_RESET}"
  fi
  [[ "${AUTO_CREATE_REMOTE}" == "true" ]] && autorepo_str="${autorepo_str} ${C_SLATE}•${C_RESET} ${C_GREEN}✓ Auto-Repo (${REPO_VISIBILITY})${C_RESET}"
  autorepo_str="${autorepo_str} ${C_SLATE}•${C_RESET} ${notify_str}"

  local mode_str="${C_CYAN}${C_BOLD}⚡ autopilot${C_RESET} ${C_SLATE}(commits ${DEBOUNCE_WAIT}s after the last edit, then pushes)${C_RESET}"
  if [[ "$(resolve_current_repo_mode "${REPO_ROOT}")" == "manual" ]]; then
    mode_str="${C_AMBER}${C_BOLD}⏸ manual${C_RESET} ${C_SLATE}(nothing is committed or pushed until 'syncalibur save')${C_RESET}"
  fi

  local total_commits today_commits
  total_commits="$(git -C "${REPO_ROOT}" rev-list --count HEAD 2>/dev/null || echo "0")"
  today_commits="$(git -C "${REPO_ROOT}" log --since="midnight" --oneline 2>/dev/null | wc -l | tr -d ' ')"

  cfg_short="${CONFIG_FILE:-<defaults>}"
  cfg_short="${cfg_short/#${HOME}/~}"
  watch_short="${WATCH_PATH/#${HOME}/~}"

  local title_text="  S Y N C A L I B U R ${SYNCALIBUR_PLATFORM_VERSION}  •  Git Autopilot, One Way or Both"
  local vis_len=${#title_text}
  local pad_len=$(( 70 - vis_len ))
  local pad=""
  if (( pad_len > 0 )); then
    pad="$(printf '%*s' "${pad_len}" "")"
  fi

  local -a info_lines=(
    "${C_GOLD}╭──────────────────────────────────────────────────────────────────────╮${C_RESET}"
    "${C_GOLD}│${C_RESET}  ${C_GOLD}${C_BOLD}S Y N C A L I B U R${C_RESET} ${C_GREEN}${SYNCALIBUR_PLATFORM_VERSION}${C_RESET}  ${C_SLATE}•${C_RESET}  ${C_CYAN}Git Autopilot, One Way or Both${C_RESET}${pad}${C_GOLD}│${C_RESET}"
    "${C_GOLD}╰──────────────────────────────────────────────────────────────────────╯${C_RESET}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Status    :${C_RESET} ${state_str}  ${C_SLATE}•${C_RESET}  ${engine_badge}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}OS / Svc  :${C_RESET} ${C_WHITE}${OS_KERNEL} (${SERVICE_BACKEND})${C_RESET}  ${C_SLATE}•${C_RESET}  ${autostart_str}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Sync Mode :${C_RESET} ${mode_str}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Author    :${C_RESET} ${author_str}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Verified  :${C_RESET} ${auth_badges}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Watching  :${C_RESET} ${C_WHITE}${watch_short}${C_RESET} ${C_SLATE}(scope: ${SCOPE})${C_RESET}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Config    :${C_RESET} ${C_SLATE}${cfg_short}${C_RESET}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Remote    :${C_RESET} ${C_CYAN}${remote:-none}${C_RESET} ${C_SLATE}(${idx} target(s) • branch '${branch}')${C_RESET}"
  )

  local d_idx=0
  while (( d_idx < ${#dest_lines[@]} && d_idx < 3 )); do
    info_lines+=("${dest_lines[$d_idx]}")
    d_idx=$(( d_idx + 1 ))
  done

  local size_desc="any size"
  (( MAX_FILE_SIZE_MB == 0 )) || size_desc="≤ ${MAX_FILE_SIZE_MB} MiB"
  local shield_desc="${C_SLATE}Poll ${POLL_INTERVAL}s • Debounce ${DEBOUNCE_WAIT}s • ${size_desc} & Secret Guard${C_RESET}"
  if ! ensure_go_engine; then
    shield_desc="${C_RED}${C_BOLD}✕ No secret scan: engine missing${C_RESET} ${C_AMBER}(commits are held; install Go: $(go_install_hint))${C_RESET}"
  fi
  if are_shields_disabled; then
    shield_desc="${C_AMBER}⚠ DISABLED (Test Mode • Secrets Are Not Held Back)${C_RESET}"
  fi

  local push_state_desc
  push_state_desc="$(get_push_status_summary "${REPO_ROOT}")"

  info_lines+=(
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Self-Sync :${C_RESET} ${self_str}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Features  :${C_RESET} ${autorepo_str}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Commits   :${C_RESET} ${C_GREEN}${total_commits}${C_RESET} ${C_SLATE}total${C_RESET}  ${C_SLATE}•${C_RESET}  ${C_GREEN}${today_commits}${C_RESET} ${C_SLATE}today${C_RESET}  ${C_SLATE}•${C_RESET}  ${unpushed_str}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Push State:${C_RESET} ${push_state_desc}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Shield    :${C_RESET} ${shield_desc}"
    "  ${C_SLATE}──────────────────────────────────────────────────────────────────────${C_RESET}"
    "  ${C_SLATE}Commands  : ${C_CYAN}save${C_SLATE} | ${C_CYAN}undo${C_SLATE} | ${C_CYAN}check${C_SLATE} | ${C_CYAN}status${C_SLATE} | ${C_CYAN}shield${C_SLATE} | ${C_CYAN}push${C_SLATE} | ${C_CYAN}doctor${C_SLATE} | ${C_CYAN}fleet${C_SLATE} | ${C_CYAN}version${C_RESET}"
  )

  local -a logo_lines=()
  local line
  # The emblem is 24-bit art; it only renders on truecolor terminals
  if [[ "${SYNCALIBUR_COLOR_DEPTH}" == "24" && -f "${LOGO_ANSI_FILE}" ]]; then
    while IFS= read -r line; do
      logo_lines+=("${line}")
    done < "${LOGO_ANSI_FILE}"
  fi

  local total_rows=${#logo_lines[@]}
  (( ${#info_lines[@]} > total_rows )) && total_rows=${#info_lines[@]}

  printf '\n'
  if (( ${#logo_lines[@]} == 0 )); then
    for line in "${info_lines[@]}"; do
      printf '  %s\n' "${line}"
    done
  else
    local i=0
    local empty_logo="                                            "
    while (( i < total_rows )); do
      local l_part="${logo_lines[$i]:-${empty_logo}}"
      local r_part="${info_lines[$i]:-}"
      printf '  %s   %s\n' "${l_part}" "${r_part}"
      i=$(( i + 1 ))
    done
  fi
  printf '\n'
}

# ==============================================================================
# First-Class Telegram Bot & Multi-Channel Webhook Notification Dispatcher
# ==============================================================================

has_notification_channel() {
  [[ -n "${WEBHOOK_URL}" ]] || [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" ]]
}

json_string() {
  local text="${1//\\/\\\\}"
  text="${text//\"/\\\"}"
  text="${text//$'\n'/\\n}"
  text="${text//$'\t'/ }"
  printf '"%s"' "${text//[[:cntrl:]]/}"
}

# Without the engine: plain messages with curl. $1 is the text; returns 1 unless every configured channel took it.
send_with_curl() {
  local text="$1" event_type="$2" repo_name="$3" rc=0 body lurl
  command -v curl >/dev/null 2>&1 || return 1
  # URLs and the bot token go through stdin (-K -), so they don't show up in the process list
  if [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" ]]; then
    printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "${TELEGRAM_BOT_TOKEN#bot}" \
      | curl -fsSL -m 8 -K - --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=${text}" >/dev/null 2>&1 || rc=1
  fi
  if [[ -n "${WEBHOOK_URL}" ]]; then
    lurl="$(tr '[:upper:]' '[:lower:]' <<< "${WEBHOOK_URL}")"
    case "${lurl}" in
      *discord*) body="{\"content\":$(json_string "${text}")}" ;;
      *slack.com* | *api.telegram.org*) body="{\"text\":$(json_string "${text}")}" ;;
      *) body="{\"event\":$(json_string "${event_type}"),\"repository\":$(json_string "${repo_name}"),\"text\":$(json_string "${text}")}" ;;
    esac
    printf 'url = "%s"\n' "${WEBHOOK_URL}" \
      | curl -fsSL -m 8 -K - -H 'Content-Type: application/json' --data-raw "${body}" >/dev/null 2>&1 || rc=1
  fi
  return "${rc}"
}

# 0 = sent ("sync") or handed to a background process ("async"), 1 = could not be sent, 3 = nothing to send it to
send_webhook_notification() {
  local event_type="$1" title message details sync_flag="${5:-async}"
  has_notification_channel || return 3

  if [[ "${event_type}" != "test" ]]; then
    if [[ "${event_type}" == "success" ]]; then
      if [[ "${WEBHOOK_ON_SUCCESS}" != "true" && ",${WEBHOOK_EVENTS}," != *",success,"* && "${WEBHOOK_EVENTS}" != "all" ]]; then
        return 3
      fi
    elif [[ ",${WEBHOOK_EVENTS}," != *",${event_type},"* && "${WEBHOOK_EVENTS}" != "all" ]]; then
      return 3
    fi
  fi

  local repo_name branch_name
  title="$(mask_sensitive_text "$2")"
  message="$(mask_sensitive_text "$3")"
  details="$(mask_sensitive_text "${4:-}")"
  repo_name="$(basename "${REPO_ROOT}")"
  branch_name="$(get_branch || echo main)"

  # Background jobs without a ( ) wrapper: a waiting subshell would keep the daemon lock open
  if ensure_go_engine; then
    if [[ "${sync_flag}" == "sync" ]]; then
      SYNCALIBUR_TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN}" \
      SYNCALIBUR_TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID}" \
        "${GO_ENGINE_BIN}" webhook "${WEBHOOK_URL}" "${event_type}" "${repo_name}" "${branch_name}" "${title}" "${message}" "${details}"
      return $?
    fi
    SYNCALIBUR_TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN}" \
    SYNCALIBUR_TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID}" \
      "${GO_ENGINE_BIN}" webhook "${WEBHOOK_URL}" "${event_type}" "${repo_name}" "${branch_name}" "${title}" "${message}" "${details}" >/dev/null 2>&1 &
    return 0
  fi

  local text="${title} — ${message} [${repo_name} (${branch_name})]"
  if [[ "${sync_flag}" == "sync" ]]; then
    send_with_curl "${text}" "${event_type}" "${repo_name}"
    return
  fi
  command -v curl >/dev/null 2>&1 || return 1
  send_with_curl "${text}" "${event_type}" "${repo_name}" 9>&- >/dev/null 2>&1 &
  return 0
}

cmd_notify() {
  local custom_msg="${*:-Manual test notification triggered via 'syncalibur notify'. Your Telegram / Webhook pipeline is online!}"
  local repo_name branch_name
  repo_name="$(basename "${REPO_ROOT}")"
  branch_name="$(get_branch || echo main)"

  if ! has_notification_channel; then
    printf '\n  %s▲  No Telegram Bot or Webhook URL is configured yet in %s.%s\n\n' "${C_AMBER}${C_BOLD}" "${CONFIG_FILE:-syncalibur.env}" "${C_RESET}"
    printf '  %sTo enable First-Class Telegram Bot notifications:%s\n' "${C_GOLD}${C_BOLD}" "${C_RESET}"
    printf '    1. Open Telegram and message %s@BotFather%s -> %s/newbot%s to get a token\n' "${C_CYAN}" "${C_RESET}" "${C_WHITE}" "${C_RESET}"
    printf '    2. Set %sSYNCALIBUR_TELEGRAM_BOT_TOKEN="..."%s and %sSYNCALIBUR_TELEGRAM_CHAT_ID="..."%s in %ssyncalibur.env%s\n' "${C_CYAN}" "${C_RESET}" "${C_CYAN}" "${C_RESET}" "${C_WHITE}" "${C_RESET}"
    printf '    3. Or set %sSYNCALIBUR_WEBHOOK_URL="..."%s for Discord / Slack / Telegram / Custom JSON\n\n' "${C_CYAN}" "${C_RESET}"
    return 1
  fi

  printf '  %s✦ Dispatching notification for %s (%s)...%s\n' "${C_CYAN}" "${repo_name}" "${branch_name}" "${C_RESET}"
  if send_webhook_notification "test" "Syncalibur Notification (${repo_name})" "${custom_msg}" "Triggered via: syncalibur notify" "sync"; then
    printf '  %s✓ Notification delivered.%s\n' "${C_GREEN}${C_BOLD}" "${C_RESET}"
    return 0
  else
    printf '  %s✕ Failed to deliver notification. Check your token/chat_id or webhook URL in %s.%s\n' "${C_RED}${C_BOLD}" "${CONFIG_FILE:-syncalibur.env}" "${C_RESET}" >&2
    return 1
  fi
}

# ==============================================================================
# Proactive Failure Diagnostic Report & Automatic Terminal Popup Alert
# ==============================================================================

diagnose_failure_hint() {
  local raw="$1"
  if grep -qiE 'SECRET.*SHIELD|High-entropy credential|quarantined|detected credential' <<< "${raw}"; then
    echo "High-entropy credential or secret detected! It was kept out of Git. Move secrets to .env, or press [X] to disable shield & allow test passwords."
  elif grep -qiE 'SYNTAX.*HOLD|Incomplete syntax|syntax error' <<< "${raw}"; then
    echo "Incomplete syntax or unclosed bracket detected. Complete the syntax, or press [X] to bypass shields."
  elif grep -qiE 'Permission denied \(publickey\)|Authentication failed|Could not read from remote repository' <<< "${raw}"; then
    echo "SSH key or token is not authorized for this remote. Check 'ssh -T git@github.com' / 'gh auth status'."
  elif grep -qiE 'Repository not found|project you were looking for could not be found' <<< "${raw}"; then
    echo "Remote repository does not exist or account lacks access. Authenticate 'gh auth login' or 'glab auth login' for auto-creation."
  elif grep -qiE 'CONFLICT|Merge conflict|rebase' <<< "${raw}"; then
    echo "Merge conflict detected between remote and local commits. Nothing was changed. See both versions and choose: syncalibur resolve"
  elif grep -qiE 'fetch first|non-fast-forward|rejected.*main|rejected.*master' <<< "${raw}"; then
    echo "Remote has new commits. Run 'syncalibur pull' or 'git pull --rebase'."
  elif grep -qiE 'GH001: Large files detected|exceeds GitHub.*file size limit|pack exceeds maximum allowed size' <<< "${raw}"; then
    echo "A large binary is in commit history. Remove it from history and lower SYNCALIBUR_MAX_FILE_SIZE_MB."
  elif grep -qiE 'GH013: Repository rule violations|Push cannot contain secrets' <<< "${raw}"; then
    echo "Remote push protection detected a secret in commit history. Remove the secret and add the file to .gitignore."
  elif grep -qiE 'Could not resolve host|Network is unreachable|Connection timed out|timed out after' <<< "${raw}"; then
    echo "Network/DNS connection failed. Syncalibur will automatically retry with exponential backoff once online."
  else
    echo "Inspect the status and raw git output below, or press [L] to stream live logs."
  fi
}

record_sync_failure() {
  local stage="$1" reason="$2" details="$3" remote="${4:-$(get_remote)}" branch="${5:-$(get_branch || echo main)}"
  local ts targets hint
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  targets="$(describe_push_targets_inline "${remote}")"
  hint="$(diagnose_failure_hint "${details} ${reason}")"

  # Line 4 is the reason: one line, whatever git printed
  {
    printf '%s\n' "${ts}"
    printf '%s\n' "${stage}"
    printf '%s (%s)\n' "${targets}" "${branch}"
    printf '%s\n' "$(mask_sensitive_text "${reason}" | tr '\n' ' ')"
    printf '%s\n' "${hint}"
    printf '%s\n' "$(mask_sensitive_text "${details}")"
  } > "${FAIL_REPORT_FILE}" 2>/dev/null || true
}

# What has been sent, one line per failure: epoch|open or closed|key|stage. Without it a conflict that waits
# overnight sends a message on every pull cycle.
ALERT_REPEAT_AFTER=21600

alert_key() {
  local stage="$1" reason="$2"
  # Leave out what differs between two attempts at the same problem, like the position of a syntax error
  case "${stage}" in
    SYNTAX*) reason="${reason%%: *}" ;;
    "GIT COMMIT"* | "GIT STAGE"*) reason="" ;; # quotes the generated commit message
    "GIT PUSH"*) reason="$(tr -d '0-9' <<< "${reason}")" ;;
  esac
  printf '%s\n%s\n' "${stage}" "${reason}" | cksum | tr ' ' '-'
}

# alert_is_new <key>: not sent yet, sent more than 6 hours ago, or back after a recovery that is not just flapping
alert_is_new() {
  local at state key _ now
  now="$(date +%s)"
  [[ -f "${ALERT_SENT_FILE}" ]] || return 0
  while IFS='|' read -r at state key _; do
    [[ "${key}" == "$1" && "${at}" =~ ^[0-9]+$ ]] || continue
    if [[ "${state}" == "open" ]]; then
      (( now - at < ALERT_REPEAT_AFTER )) && return 1
    else
      (( now - at < ALERT_COOLDOWN )) && return 1
    fi
  done < "${ALERT_SENT_FILE}"
  return 0
}

mark_alert_sent() {
  local now old
  now="$(date +%s)"
  old="$(grep -vF "|$1|" "${ALERT_SENT_FILE}" 2>/dev/null | awk -F'|' -v now="${now}" '$1 + 86400 > now' || true)"
  atomic_write_file "${ALERT_SENT_FILE}" "${old:+${old}$'\n'}${now}|open|$1|$2"
}

# Is this kind of failure still going on, although something else just worked?
alert_still_holds() {
  case "$1" in
    "SECRET SHIELD"*) [[ -n "${QUARANTINED[*]-}" ]] ;;
    "SYNTAX HOLD"*) [[ -n "${HELD[*]-}" ]] ;;
    # A push that works says nothing about the self-update; its own success path clears with "all"
    "SELF-UPDATE"*) [[ "$2" != "all" ]] ;;
    *) return 1 ;;
  esac
}

# clear_sync_failure [all]: something works again. Sends one recovery message, and only if a failure was sent.
# shellcheck disable=SC2120
clear_sync_failure() {
  local scope="${1:-}" at state key stage lines="" recovered=0 report_stage
  if [[ -f "${FAIL_REPORT_FILE}" ]]; then
    report_stage="$(sed -n '2p' "${FAIL_REPORT_FILE}" 2>/dev/null)"
    # Pushing the other files does not resolve a quarantine: keep its report
    alert_still_holds "${report_stage}" "${scope}" || rm -f "${FAIL_REPORT_FILE}" "${ALERT_STATE_FILE}" 2>/dev/null
  fi
  [[ -f "${ALERT_SENT_FILE}" ]] || return 0
  while IFS='|' read -r at state key stage; do
    [[ -n "${key}" ]] || continue
    if [[ "${state}" == "open" ]] && ! alert_still_holds "${stage}" "${scope}"; then
      state="closed"
      recovered=1
    fi
    lines="${lines}${lines:+$'\n'}${at}|${state}|${key}|${stage}"
  done < "${ALERT_SENT_FILE}"
  (( recovered )) || return 0
  atomic_write_file "${ALERT_SENT_FILE}" "${lines}"
  send_webhook_notification "recovery" "✓ Syncalibur Recovered ($(basename "${REPO_ROOT}"))" "Synchronization restored after previous error." "" || true
}

send_desktop_alert() {
  # File names from the repository end up in here; they must not become script code
  local q="'"
  local title="${1//[\"\\]/${q}}" body="${2//[\"\\]/${q}}"
  case "${OS_KERNEL}" in
    Darwin*)
      command -v osascript >/dev/null 2>&1 && osascript -e "display notification \"${body}\" with title \"${title}\" sound name \"Basso\"" >/dev/null 2>&1
      ;;
    MINGW*|MSYS*|CYGWIN*)
      command -v powershell.exe >/dev/null 2>&1 || return 1
      # shellcheck disable=SC2016 # PowerShell variables
      ALERT_TITLE="${title}" ALERT_BODY="${body}" powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command \
        '[void][System.Reflection.Assembly]::LoadWithPartialName("System.Windows.Forms"); [System.Windows.Forms.MessageBox]::Show($env:ALERT_BODY, $env:ALERT_TITLE, "OK", "Warning")' >/dev/null 2>&1 &
      ;;
    *)
      command -v notify-send >/dev/null 2>&1 && notify-send -u critical -i "${LOGO_PNG_FILE}" -- "${title}" "${body}" >/dev/null 2>&1
      ;;
  esac
}

trigger_failure_alert() {
  local stage="$1" reason="$2" details="$3" remote="${4:-$(get_remote)}" branch="${5:-$(get_branch || echo main)}"

  # Credential Redaction: sanitize details to avoid forwarding raw secret matches to webhooks or state files
  local safe_details="${details}"
  if [[ "${stage}" =~ (SECRET|CREDENTIAL|SHIELD) || "${reason}" =~ (credential|secret|token) ]]; then
    if command -v jq >/dev/null 2>&1 && jq -e . >/dev/null 2>&1 <<< "${details}"; then
      safe_details="$(jq -r '"quarantined: " + (.quarantined_files | join(", "))' <<< "${details}" 2>/dev/null || echo "quarantined credentials detected")"
    else
      safe_details="quarantined credentials detected (content masked)"
    fi
  fi

  record_sync_failure "${stage}" "${reason}" "${safe_details}" "${remote}" "${branch}"

  local key
  key="$(alert_key "${stage}" "${reason}")"
  alert_is_new "${key}" || return 0

  # What leaves this machine: names and git's transport messages. Parser and hook output quote the user's files.
  local public_reason="${reason%%$'\n'*}" public_details=""
  case "${stage}" in
    SYNTAX*) public_reason="${public_reason%%: *}" ;;
    "GIT PUSH"* | "BIDIRECTIONAL SYNC"* | "SELF-UPDATE"*) public_details="${safe_details}" ;;
  esac
  send_webhook_notification "failure" "✕ Syncalibur Alert — ${stage}" "${public_reason}" \
    "${public_details:-Run 'syncalibur alert' on this computer for details.}" && mark_alert_sent "${key}" "${stage}"

  [[ "${ALERT_TERMINAL}" == "true" ]] || return 0

  # The cooldown below is for windows only: a different problem that starts right after the first is still told
  mark_alert_sent "${key}" "${stage}"
  send_desktop_alert "Syncalibur — Issue Detected ($(basename "${REPO_ROOT}"))" "$(mask_sensitive_text "${public_reason}")" || true

  local now last_ts=0
  now="$(date +%s)"
  if [[ -f "${ALERT_STATE_FILE}" ]]; then
    last_ts="$(cat "${ALERT_STATE_FILE}" 2>/dev/null || echo 0)"
    [[ "${last_ts}" =~ ^[0-9]+$ ]] || last_ts=0
  fi
  if (( now - last_ts < ALERT_COOLDOWN )); then
    return 0
  fi
  printf '%s\n' "${now}" > "${ALERT_STATE_FILE}" 2>/dev/null || true

  if [[ "${SYNCALIBUR_BACKGROUND:-0}" != "1" && -t 1 ]]; then
    return 0
  fi

  # shortcut: without flock (stock macOS, Git Bash) only the cooldown limits windows; add a PID check if they pile up there
  if command -v flock >/dev/null 2>&1 && ! flock -n "${ALERT_LOCK_FILE}" true; then
    return 0
  fi

  # The window is about this repository, not about the configured one
  local alert_cmd osa_cmd
  printf -v alert_cmd 'SYNCALIBUR_CONFIG=%q %q alert --wait %q' "${CONFIG_FILE}" "${SCRIPT_PATH}" "${REPO_ROOT}"

  case "${OS_KERNEL}" in
    Darwin*)
      if command -v osascript >/dev/null 2>&1; then
        osa_cmd="${alert_cmd//\\/\\\\}"
        osascript -e "tell application \"Terminal\" to activate" \
                  -e "tell application \"Terminal\" to do script \"${osa_cmd//\"/\\\"}\"" >/dev/null 2>&1 &
      fi
      ;;
    MINGW*|MSYS*|CYGWIN*)
      if command -v cygpath >/dev/null 2>&1; then
        local bash_win script_win
        bash_win="$(cygpath -w "$(command -v bash)")"
        script_win="$(cygpath -w "${SCRIPT_PATH}")"
        cmd.exe //c start "Syncalibur Status & Diagnostic Alert" "${bash_win}" "${script_win}" alert --wait "$(cygpath -w "${REPO_ROOT}")" >/dev/null 2>&1 &
      fi
      ;;
    *)
      local uid
      uid="$(id -u 2>/dev/null || echo 1000)"
      [[ -z "${DISPLAY:-}" && -S /tmp/.X11-unix/X0 ]] && export DISPLAY=":0"
      [[ -z "${DISPLAY:-}" && -S /tmp/.X11-unix/X1 ]] && export DISPLAY=":1"
      [[ -z "${WAYLAND_DISPLAY:-}" && -S "/run/user/${uid}/wayland-0" ]] && export WAYLAND_DISPLAY="wayland-0"
      [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" && -S "/run/user/${uid}/bus" ]] && export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus"

      if [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
        return 0
      fi

      if command -v gnome-terminal >/dev/null 2>&1; then
        gnome-terminal --title="Syncalibur Status & Diagnostic Alert" -- bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v konsole >/dev/null 2>&1; then
        konsole -p tabtitle="Syncalibur Status & Diagnostic Alert" -e bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v xfce4-terminal >/dev/null 2>&1; then
        xfce4-terminal --title="Syncalibur Status & Diagnostic Alert" -x bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v kitty >/dev/null 2>&1; then
        kitty --title "Syncalibur Status & Diagnostic Alert" bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v alacritty >/dev/null 2>&1; then
        alacritty -t "Syncalibur Status & Diagnostic Alert" -e bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v wezterm >/dev/null 2>&1; then
        wezterm start -- bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v tilix >/dev/null 2>&1; then
        tilix -t "Syncalibur Status & Diagnostic Alert" -e "bash -c $(printf '%q' "${alert_cmd}")" >/dev/null 2>&1 &
      elif command -v mate-terminal >/dev/null 2>&1; then
        mate-terminal --title="Syncalibur Status & Diagnostic Alert" -x bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v x-terminal-emulator >/dev/null 2>&1; then
        x-terminal-emulator -e bash -c "${alert_cmd}" >/dev/null 2>&1 &
      elif command -v xterm >/dev/null 2>&1; then
        xterm -T "Syncalibur Status & Diagnostic Alert" -e bash -c "${alert_cmd}" >/dev/null 2>&1 &
      fi
      ;;
  esac
}

cmd_alert() {
  local mode="${1:-}"
  print_syncalibur_dashboard

  local ts stage targets reason hint details
  if [[ -f "${FAIL_REPORT_FILE}" ]]; then
    ts="$(sed -n '1p' "${FAIL_REPORT_FILE}")"
    stage="$(sed -n '2p' "${FAIL_REPORT_FILE}")"
    targets="$(sed -n '3p' "${FAIL_REPORT_FILE}")"
    reason="$(sed -n '4p' "${FAIL_REPORT_FILE}")"
    hint="$(sed -n '5p' "${FAIL_REPORT_FILE}")"
    details="$(tail -n +6 "${FAIL_REPORT_FILE}" | head -n 12)"
  else
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    stage="HEALTH CHECK"
    targets="$(describe_push_targets_inline "$(get_remote)") ($(get_branch || echo main))"
    if [[ "${mode}" == "--test" ]]; then
      reason="Simulated Sync Failure Alert (Test Mode)"
      hint="Popup terminal & status view verified! Whenever a sync or self-update fails, this terminal opens automatically."
      details="remote: Test simulation triggered via 'syncalibur alert --test'"
    else
      reason="No active sync failures recorded — repository and self-updater are healthy!"
      hint="Syncalibur automatically pops open this status & diagnostic window whenever an error occurs."
      details=""
    fi
  fi

  local box_color="${C_RED}"
  local box_title="✕  S Y N C   F A I L E D   —   D I A G N O S T I C   R E P O R T"
  if [[ "${stage}" =~ SECRET.*SHIELD ]]; then
    box_color="${C_RED}"
    box_title="⛨  S E C R E T   S H I E L D   —   C R E D E N T I A L   H E L D   B A C K"
  elif [[ "${stage}" =~ SYNTAX.*HOLD ]]; then
    box_color="${C_AMBER}"
    box_title="▲  S Y N T A X   H O L D   —   P U S H   B L O C K E D"
  elif [[ ! -f "${FAIL_REPORT_FILE}" && "${mode}" != "--test" ]]; then
    box_color="${C_GREEN}"
    box_title="✓  D I A G N O S T I C   S T A T U S   —   A L L   S Y S T E M S   HEALTHY"
  fi

  printf '  %s╭────────────────────────────────────────────────────────────────────────────────────────╮%s\n' "${box_color}" "${C_RESET}"
  printf '  %s│%s  %s%s%-84s%s  %s│%s\n' "${box_color}" "${C_RESET}" "${box_color}" "${C_BOLD}" "${box_title}" "${C_RESET}" "${box_color}" "${C_RESET}"
  printf '  %s╰────────────────────────────────────────────────────────────────────────────────────────╯%s\n' "${box_color}" "${C_RESET}"
  printf '    %s◈ Stage / Time :%s %s%s%s  %s(%s)%s\n' "${box_color}" "${C_RESET}" "${C_AMBER}" "${stage}" "${C_RESET}" "${C_SLATE}" "${ts}" "${C_RESET}"
  printf '    %s◈ Target(s)    :%s %s%s%s\n' "${box_color}" "${C_RESET}" "${C_CYAN}" "${targets}" "${C_RESET}"
  printf '    %s◈ Error Summary:%s %s%s%s%s\n' "${box_color}" "${C_RESET}" "${C_RED}" "${C_BOLD}" "${reason}" "${C_RESET}"
  printf '    %s◈ Recommended  :%s %s%s%s\n\n' "${box_color}" "${C_RESET}" "${C_GOLD}" "${hint}" "${C_RESET}"

  if [[ -n "${details}" ]]; then
    printf '  %s%sRaw Git / Transport Output:%s\n' "${C_RED}" "${C_BOLD}" "${C_RESET}"
    printf '  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
    local line
    while IFS= read -r line; do
      [[ -z "${line}" ]] && continue
      printf '    %s│%s %s%s%s\n' "${C_RED}" "${C_RESET}" "${C_SLATE}" "${line}" "${C_RESET}"
    done <<< "${details}"
    printf '\n'
  fi

  if [[ -f "${LOG_FILE}" ]]; then
    printf '  %s%sRecent Activity Log:%s\n' "${C_GOLD}" "${C_BOLD}" "${C_RESET}"
    printf '  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
    local line
    while IFS= read -r line; do
      printf '  '
      format_log_line "${line}"
    done < <(tail -n 6 "${LOG_FILE}")
    printf '\n'
  fi

  if [[ "${mode}" == "--wait" ]]; then
    printf '  %sOptions: [Enter] Close  •  [X] Disable Shield & Allow Test Passwords  •  [R] Retry/Restart  •  [L] Live Logs: %s' "${C_GOLD}${C_BOLD}" "${C_RESET}"
    local reply=""
    # Held while the window waits, so the daemon does not stack another one on top
    exec 8> "${ALERT_LOCK_FILE}"
    command -v flock >/dev/null 2>&1 && flock -w 2 8
    read -r reply || true
    exec 8>&-
    if [[ "${reply}" =~ ^[Xx]$ ]]; then
      cmd_shield off "${REPO_ROOT}"
      rm -f "${FAIL_REPORT_FILE}"
      echo -e "\n  ${C_GREEN}✓ Syncalibur Shields DISABLED for $(basename "${REPO_ROOT}") (Test Mode Active)!${C_RESET}"
      echo -e "  ${C_CYAN}Retrying push now...${C_RESET}\n"
      cmd_push "${REPO_ROOT}" || true
    elif [[ "${reply}" =~ ^[Ll]$ ]]; then
      cmd_logs
    elif [[ "${reply}" =~ ^[Rr]$ ]]; then
      rm -f "${FAIL_REPORT_FILE}"
      cmd_push "${REPO_ROOT}" || cmd_restart
    fi
  fi
}

# ==============================================================================
# Domain 1.2: Bidirectional Sync Engine (`auto-pull --rebase` & Clean Abort)
# ==============================================================================

LAST_BI_SYNC_TS=0
# 1 while a pull is stopped by something a person has to decide; nothing is pushed meanwhile
PULL_BLOCKED=0
LAST_BLOCKED=""
PATHS_SEEN_IN_THE_WAY="" PATHS_ROUNDS=0
FETCH_LIMIT=""
FETCH_FAILS=0
LAST_FETCH_ERROR=""
MERGE_MARKER_FILE="${GIT_DIR}/syncalibur.merging"
NET_LIMIT_CAP=1800

# check_network_liveness <remote or url>: 1 = don't bother trying now.
# The probe saves time, it does not decide: when it says "offline" for 5 minutes the real thing is tried anyway, and
# once that works although the probe failed, this URL is not probed again.
check_network_liveness() {
  local target="${1:-$(get_remote)}" url host="" port="" state="" state_file now
  url="$(git remote get-url -- "${target}" 2>/dev/null || printf '%s' "${target}")"
  case "${url}" in
    "" | /* | ./* | ../* | "~"* | file://* | [A-Za-z]:[\\/]*) return 0 ;;
  esac
  if [[ "${url}" =~ ^([a-z+]+)://([^/@]*@)?(\[[^]]*\]|[^/:]+)(:([0-9]+))? ]]; then
    host="${BASH_REMATCH[3]}"
    port="${BASH_REMATCH[5]}"
    case "${BASH_REMATCH[1]}" in
      http) port="${port:-80}" ;;
      https) port="${port:-443}" ;;
      git) port="${port:-9418}" ;;
      ssh | git+ssh | ssh+git) port="${port:-22}" ;;
      *) return 0 ;;
    esac
    if [[ "${url}" == http* && -n "${https_proxy:-}${HTTPS_PROXY:-}${http_proxy:-}${ALL_PROXY:-}${all_proxy:-}" ]]; then
      return 0
    fi
  elif [[ "${url}" =~ ^([^@/]*@)?([^:/]+): ]]; then
    host="${BASH_REMATCH[2]}"
    port="22"
    # Without a dot it is most likely a Host alias from ~/.ssh/config
    [[ "${host}" == *.* ]] || return 0
  else
    return 0
  fi

  state_file="$(probe_state_file "${url}")"
  [[ -f "${state_file}" ]] && IFS= read -r state < "${state_file}"
  [[ "${state}" == "skip" ]] && return 0

  if ensure_go_engine; then
    "${GO_ENGINE_BIN}" probe-network "${url}" 2000 > /dev/null 2>&1 && state="alive"
  elif [[ "${host}" =~ ^[a-zA-Z0-9.-]+$ ]]; then
    # shellcheck disable=SC2016
    run_with_timeout 2 bash -c 'exec 3<> "/dev/tcp/$1/$2"' _ "${host}" "${port}" 2>/dev/null && state="alive"
  else
    return 0
  fi
  if [[ "${state}" == "alive" ]]; then
    rm -f "${state_file}" 2>/dev/null
    return 0
  fi

  now="$(date +%s)"
  if [[ ! "${state}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "${now}" 2>/dev/null > "${state_file}"
    return 1
  fi
  (( now - state >= ${SYNCALIBUR_PROBE_VETO_SECONDS:-300} )) || return 1
  printf '%s\n' "${now}" 2>/dev/null > "${state_file}"
  return 0
}

probe_state_file() {
  local name="${1##*@}"
  name="${name//[^A-Za-z0-9]/_}"
  printf '%s/syncalibur.probe.%s\n' "${GIT_DIR}" "${name:0:100}"
}

# network_result <remote or url> <ok|offline>: what the real command found out about a probe that had failed
network_result() {
  local url state_file
  url="$(git remote get-url -- "$1" 2>/dev/null || printf '%s' "$1")"
  state_file="$(probe_state_file "${url}")"
  [[ -f "${state_file}" ]] || return 0
  if [[ "$2" == "ok" ]]; then
    echo skip 2>/dev/null > "${state_file}"
  elif grep -qx skip "${state_file}" 2>/dev/null; then
    rm -f "${state_file}"
  fi
}

# Does this git output mean "no connection"? A server that answers with an error (401, 403, 404, 5xx) is not offline.
is_offline_error() {
  grep -qiE 'returned error: [1-5][0-9][0-9]|Authentication failed|Permission denied|Host key verification failed' <<< "$1" && return 1
  grep -qiE 'Could not resolve|Temporary failure in name resolution|Name or service not known|nodename nor servname|No address associated|Network is (unreachable|down)|No route to host|Host is (unreachable|down)|Connection (refused|timed out|reset)|Operation timed out|Failed to connect|Could(n.t| not) connect|unable to connect to|ssh: connect to host' <<< "$1"
}

# The connection broke off in the middle of a push: a computer that goes to sleep, Wi-Fi that ends. Once is no reason to
# call anybody. But some servers hang up on what they don't want, so a second time in a row is a failure.
# connection_was_cut <output> <remote or url>
CONNECTION_CUTS=$'\n' # the remotes and URLs it has happened to
connection_was_cut() {
  [[ -n "${DAEMON_RUNNING:-}" ]] || return 1
  grep -qiE 'remote rejected|remote: (fatal|error)|returned error: [1-5][0-9][0-9]|Permission denied|Authentication failed|Host key verification failed|not found|does not exist' <<< "$1" && return 1
  # git can also end without a word
  [[ -z "${1//[[:space:]]/}" ]] \
    || grep -qiE 'Broken pipe|Connection (to .* )?closed by|hung up unexpectedly|not responding|SSL_ERROR_SYSCALL|recv error|Operation too slow|unexpected disconnect|not closed cleanly|Could not read from remote repository' <<< "$1" \
    || return 1
  [[ "${CONNECTION_CUTS}" != *$'\n'"$2"$'\n'* ]] || return 1
  CONNECTION_CUTS="${CONNECTION_CUTS}$2"$'\n'
}

record_push_state_once() {
  local state="" details="" want="${2//$'\n'/ }"
  [[ -f "${PUSH_STATE_FILE}" ]] && IFS='|' read -r state _ _ details < "${PUSH_STATE_FILE}"
  [[ "${state}" == "$1" && "${details}" == "${want}" ]] || record_push_state "$1" "${want}" "${REPO_ROOT}"
}

went_offline() {
  local remote="$1" branch="$2" waiting
  waiting="$(unpushed_count "${remote}" "${branch}")"
  if [[ ! -f "${OFFLINE_FLAG_FILE}" ]]; then
    touch "${OFFLINE_FLAG_FILE}" 2>/dev/null || true
    log "☁ Offline Shield: Connection to '${remote}' unavailable. ${waiting} commit(s) queued locally (will auto-flush on reconnect)."
  fi
  if (( waiting > 0 && ! PULL_BLOCKED )); then
    record_push_state_once "OFFLINE" "${waiting} commit(s) waiting for a connection"
  fi
}

back_online() {
  [[ -f "${OFFLINE_FLAG_FILE}" ]] || return 0
  rm -f "${OFFLINE_FLAG_FILE}" 2>/dev/null || true
  log "🌐 Network connectivity restored."
}

# raise_limit <seconds>: the time limit after a timeout, so that a big transfer on a slow line gets through one day
raise_limit() {
  local limit=$(( $1 * 2 ))
  (( limit > NET_LIMIT_CAP )) && limit="${NET_LIMIT_CAP}"
  (( limit < $1 )) && limit="$1"
  echo "${limit}"
}

# Where to pull from. A remote called 'all' is a list of push URLs; 'origin' is its read side.
get_fetch_remote() {
  if [[ "$1" == "all" ]] && git remote get-url -- origin > /dev/null 2>&1; then
    echo "origin"
  else
    echo "$1"
  fi
}

on_branch() { [[ "$(git symbolic-ref -q HEAD 2>/dev/null)" == "refs/heads/$1" ]]; }

# block_pull <push state> <stage> <reason> <details> <remote> <branch>
block_pull() {
  PULL_BLOCKED=1
  record_push_state_once "$1" "$3"
  [[ "${LAST_BLOCKED}" == "$3" ]] && return 0
  LAST_BLOCKED="$3"
  log "⛨ $3. Nothing was changed; local edits are still committed here, but not pushed."
  grep -qsF -- "$3" "${FAIL_REPORT_FILE}" || trigger_failure_alert "$2" "$3" "$4" "$5" "$6"
}

pull_is_clear() {
  PATHS_SEEN_IN_THE_WAY="" PATHS_ROUNDS=0
  PULL_BLOCKED=0
  LAST_BLOCKED=""
}

# fetch_branch <remote> <branch>: 0 = refs/remotes/<remote>/<branch> is fresh, 2 = the remote has no such branch, 3 = failed
fetch_branch() {
  local remote="$1" branch="$2" rc=0 reason details limit started
  if ! check_network_liveness "${remote}"; then
    went_offline "${remote}" "${branch}"
    return 3
  fi
  limit="${FETCH_LIMIT:-${PUSH_TIMEOUT}}" started="${SECONDS}"
  net_git "${limit}" fetch -q -- "${remote}" "+refs/heads/${branch}:refs/remotes/${remote}/${branch}" || rc=$?
  if (( rc == 0 )) || grep -q "couldn't find remote ref" <<< "${RUN_OUTPUT}"; then
    network_result "${remote}" ok
    back_online
    # A longer limit is for what really takes longer, not for the next connection that hangs
    (( (SECONDS - started) * 2 >= PUSH_TIMEOUT )) || FETCH_LIMIT=""
    if [[ -n "${LAST_FETCH_ERROR}" ]]; then
      log "✓ '${remote}' can be read again."
      LAST_FETCH_ERROR=""
    fi
    FETCH_FAILS=0
    [[ "$(sed -n '2p' "${FAIL_REPORT_FILE}" 2>/dev/null)" == "GIT FETCH"* ]] && clear_sync_failure
    (( rc == 0 )) && return 0
    return 2
  fi

  if (( rc != 124 )) && is_offline_error "${RUN_OUTPUT}"; then
    network_result "${remote}" offline
    went_offline "${remote}" "${branch}"
    return 3
  fi
  details="${RUN_OUTPUT}"
  if (( rc == 124 )); then
    FETCH_LIMIT="$(raise_limit "${limit}")"
    reason="Pulling from '${remote}' takes too long"
    details="No result after ${limit}s; the next try gets ${FETCH_LIMIT}s. ${details}"
  else
    reason="Cannot pull from '${remote}': $(push_error_summary "${details}")"
  fi
  FETCH_FAILS=$(( FETCH_FAILS + 1 ))
  if [[ "${reason}" != "${LAST_FETCH_ERROR}" ]]; then
    LAST_FETCH_ERROR="${reason}"
    log "▲ ${reason}. Will keep trying."
    printf '%s\n' "${details}" 2>/dev/null >> "${LOG_FILE}"
  fi
  if (( FETCH_FAILS == 3 )) && ! grep -qsF -- "${reason}" "${FAIL_REPORT_FILE}"; then
    trigger_failure_alert "GIT FETCH (${remote}/${branch})" "${reason}" "${details}" "${remote}" "${branch}"
  fi
  return 3
}

add_path_in_the_way() {
  case ", ${PATHS_IN_THE_WAY}, " in *", $1, "*) return 0 ;; esac
  PATHS_IN_THE_WAY="${PATHS_IN_THE_WAY:+${PATHS_IN_THE_WAY}, }$1"
  PATHS_KEY="${PATHS_KEY}$1:$(git rev-parse -q --verify "HEAD:$1" 2>/dev/null) "
}

# paths_in_the_way <tree> [range]: fills PATHS_IN_THE_WAY with local files that moving the working tree from HEAD to
# <tree> would overwrite: edited ones, and ones git does not track. Git itself protects neither ignored files nor, in a
# rebase, files that only a commit in between touches; <range> adds the paths of such commits.
paths_in_the_way() {
  local target="$1" range="${2:-}" dirty path parent ignorecase
  PATHS_IN_THE_WAY="" PATHS_KEY=""
  ignorecase="$(git config --bool core.ignorecase 2>/dev/null || true)"
  dirty=$'\002'"$(git diff --no-renames --ignore-submodules=dirty --name-only -z HEAD -- 2>/dev/null | LC_ALL=C tr '\000' '\002')"
  if [[ "${dirty}" != $'\002' ]]; then
    while IFS= read -r -d '' path; do
      [[ "${dirty}" == *$'\002'"${path}"$'\002'* ]] || continue
      # Moved, but its new name is held back, and now there is a newer version of it: back to its old place
      if [[ "${MOVES_TOLD}" == *$'\002'"${path}"$'\002'* && ! -e "${path}" && ! -L "${path}" ]] \
        && git --literal-pathspecs checkout -q HEAD -- "${path}" 2>/dev/null; then
        log "↺ '$(printable "${path}")' is back: another computer changed it, and its new name here is held back."
        continue
      fi
      add_path_in_the_way "${path}"
    done < <(git diff --no-renames --name-only -z HEAD "${target}" --)
  fi

  while IFS= read -r -d '' path; do
    if [[ -d "${path}" && ! -L "${path}" ]]; then
      [[ -n "$(git --literal-pathspecs ls-files --others -- "${path}" | head -n 1)" ]] && add_path_in_the_way "${path}/"
    elif [[ -e "${path}" || -L "${path}" ]]; then
      # README.md and readme.md are one file here, and git tracks it
      [[ "${ignorecase}" == "true" && -n "$(git ls-files -- ":(icase,literal)${path}")" ]] && continue
      # The same content on both sides: nothing to lose
      [[ ! -L "${path}" && "$(git hash-object -- "${path}" 2>/dev/null)" == "$(git rev-parse -q --verify "${target}:${path}" 2>/dev/null)" ]] && continue
      add_path_in_the_way "${path}"
    else
      # A local file where a folder has to go
      parent="${path}"
      while [[ "${parent}" == */* ]]; do
        parent="${parent%/*}"
        if [[ -L "${parent}" || ( -e "${parent}" && ! -d "${parent}" ) ]]; then
          git cat-file -e "HEAD:${parent}" 2>/dev/null || add_path_in_the_way "${parent}"
          break
        fi
      done
    fi
  done < <(
    git diff --no-renames --name-only --diff-filter=A -z HEAD "${target}" --
    [[ -n "${range}" ]] && git log --no-show-signature -m --no-renames --format= --name-only -z "${range}" -- \
      | while IFS= read -r -d '' path; do
        path="${path#$'\n'}"
        [[ -n "${path}" && ( -e "${path}" || -L "${path}" ) ]] || continue
        git cat-file -e "HEAD:${path}" 2>/dev/null || printf '%s\0' "${path}"
      done
  )
  [[ -n "${PATHS_IN_THE_WAY}" ]]
}

# Is a commit in <base>..HEAD already on some remote (another remote, a PR branch, a second push URL)? Such commits must
# keep their ids, or that remote rejects every later push.
range_is_published() {
  local all new
  all="$(git rev-list --count HEAD "^$1" 2>/dev/null)" || return 0
  new="$(git rev-list --count HEAD "^$1" --not --remotes '--glob=refs/syncalibur/pushed/*' 2>/dev/null)" || return 0
  [[ "${all}" != "${new}" ]]
}

has_merges() { [[ -n "$(git rev-list --merges --max-count=1 HEAD "$@")" ]]; }

tracked_files_clean() { git diff --quiet --ignore-submodules=dirty HEAD -- 2>/dev/null; }

# Marks a merge, rebase or reset as ours, so that recover_interrupted_sync can clean up after a crash or power cut
# begin_history_change <kind> <branch> [commit]: with <commit>, only the files and the branch move there, in one step
begin_history_change() {
  git update-ref refs/syncalibur/pre-pull HEAD 2>/dev/null || true
  atomic_write_file "${MERGE_MARKER_FILE}" "$1|$(date +%s)|$(git rev-parse HEAD)|$2|$$|$(process_start_id "$$")|${3:-}"
}

end_history_change() { rm -f "${MERGE_MARKER_FILE}" 2>/dev/null || true; }

merge_or_rebase_open() {
  [[ -e "${GIT_DIR}/MERGE_HEAD" || -d "${GIT_DIR}/rebase-merge" || -d "${GIT_DIR}/rebase-apply" ]]
}

# Saves edited tracked files in a commit that only a ref points to, and prints that ref: an --abort resets them.
rescue_worktree() {
  local index="${GIT_DIR}/syncalibur.rescue-index.$$" tree ref
  tree="$(GIT_INDEX_FILE="${index}" git read-tree HEAD 2>/dev/null \
    && GIT_INDEX_FILE="${index}" git add -u . 2>/dev/null \
    && GIT_INDEX_FILE="${index}" git write-tree 2>/dev/null)"
  rm -f "${index}"
  [[ -n "${tree}" && "${tree}" != "$(git rev-parse 'HEAD^{tree}')" ]] || return 1
  ref="refs/syncalibur/rescue/$(date +%s)"
  git update-ref "${ref}" "$(git commit-tree "${tree}" -p HEAD -m "Files as they were when Syncalibur undid a merge or rebase")" || return 1
  printf '%s\n' "${ref}"
}

commit_tree() {
  local -a sign=()
  [[ "$(git config --bool commit.gpgSign 2>/dev/null)" == "true" ]] && sign=(-S)
  git commit-tree ${sign[@]+"${sign[@]}"} "$@"
}

# replay_commits <onto> <base> <head>: rebases <base>..<head> onto <onto> without touching the working tree, so there is
# nothing to clean up after a crash and nothing to lose when a file is saved meanwhile. The new tip is in REPLAY_TIP.
# 1 = conflict, 2 = can't be done this way (git < 2.40, signing failed)
replay_commits() {
  local tip="$1" commit tree rc name email date message
  REPLAY_TIP=""
  while IFS= read -r commit; do
    rc=0
    tree="$(git merge-tree --write-tree --no-messages --merge-base="${commit}^" "${tip}" "${commit}" 2>/dev/null)" || rc=$?
    (( rc == 1 )) && return 1
    [[ "${rc}" == 0 && "${tree}" =~ ^[0-9a-f]+$ ]] || return 2
    # The other side already has this change
    if [[ "${tree}" == "$(git rev-parse "${tip}^{tree}")" ]] && ! git diff --quiet "${commit}^" "${commit}" --; then
      continue
    fi
    IFS=$'\x1f' read -r name email date <<< "$(git log -1 --no-show-signature --date=raw --format='%an%x1f%ae%x1f%ad' "${commit}")"
    message="$(git log -1 --no-show-signature --format=%B "${commit}")"
    tip="$(printf '%s\n' "${message}" \
      | GIT_AUTHOR_NAME="${name}" GIT_AUTHOR_EMAIL="${email}" GIT_AUTHOR_DATE="${date}" commit_tree "${tree}" -p "${tip}" -F - 2>/dev/null)"
    [[ -n "${tip}" ]] || return 2
  done < <(git rev-list --reverse --topo-order "$3" "^$2" "^$1")
  REPLAY_TIP="${tip}"
}

# starts_like <path> <commit>: is the file the one of that commit, or the beginning of it?
starts_like() (
  set +o pipefail # git is cut off on purpose
  [[ -f "$1" && ! -L "$1" ]] || return 1
  size="$(file_size_bytes "./$1")"
  git cat-file --filters "$2:$1" 2>/dev/null | head -c "${size}" | cmp -s - "./$1"
)

# Did somebody save a folder where this file belongs, or a file where one of its folders belongs? git would delete that.
path_is_taken() {
  local path="$1"
  [[ -d "${path}" && ! -L "${path}" ]] && return 0
  while [[ "${path}" == */* ]]; do
    path="${path%/*}"
    [[ -d "${path}" ]] && return 1
    [[ -e "${path}" || -L "${path}" ]] && return 0
  done
  return 1
}

# undo_half_move <old commit> <target>: git died while it was writing the files of <target> (stopped, full disk), and the
# branch never moved there. What it had written would look like edits, and would be committed and pushed. A file goes back
# when it is gone, or holds the new version or only the beginning of it; anything else was saved by somebody and stays.
# 1 = it can't be done yet, 2 = never: the commit can't be read
undo_half_move() {
  local old="$1" target="$2" dir="${GIT_DIR}/syncalibur.undo" tried_file="${GIT_DIR}/syncalibur.undo-files"
  local meta path side head not_old="" not_new="" differs_old differs_new names="" tried="" sparse="" unsure=0 count=0 rescued
  local -a f=()
  head="$(git rev-parse -q --verify HEAD)" || return 0
  rm -rf "${dir:?}"
  mkdir "${dir}" 2>/dev/null || return 1
  if ! git diff --raw --no-renames --no-abbrev --ignore-submodules=none -z "${head}" "${target}" -- > "${dir}/raw" 2>/dev/null; then
    git diff --raw "${head}" "${target}" -- > /dev/null 2>&1 && return 1
    rm -rf "${dir:?}"
    return 2
  fi
  # Somebody committed or switched the branch since: only what git was going to write then
  if [[ "${head}" != "${old}" ]]; then
    git diff --name-only --no-renames -z "${old}" "${target}" -- > "${dir}/names" 2>/dev/null || return 1
    names=$'\001'
    while IFS= read -r -d '' path; do names="${names}${path}"$'\001'; done < "${dir}/names"
  fi
  # Files that the last try was putting back may be cut off as well
  if [[ -s "${tried_file}" ]]; then
    tried=$'\001'
    while IFS= read -r -d '' path; do tried="${tried}${path}"$'\001'; done < "${tried_file}"
  fi

  # Which files differ from what is in HEAD, and which from the new version? An index with only these files tells at once
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    # shellcheck disable=SC2206
    f=(${meta#:}) # old mode, new mode, old sha, new sha, status
    [[ "${f[0]}" == 160000 || "${f[1]}" == 160000 ]] && continue
    [[ -z "${names}" || "${names}" == *$'\001'"${path}"$'\001'* ]] || continue
    printf '%s\0%s\0' "${f[4]}" "${path}" >&3
    [[ "${f[4]}" == A ]] || printf '%s %s\t%s\0' "${f[0]}" "${f[2]}" "${path}" >&4
    [[ "${f[4]}" == D ]] || printf '%s %s\t%s\0' "${f[1]}" "${f[3]}" "${path}" >&5
  done < "${dir}/raw" 3> "${dir}/files" 4> "${dir}/old" 5> "${dir}/new"
  for side in old new; do
    : > "${dir}/not_${side}"
    [[ -s "${dir}/${side}" ]] || continue
    set_index_entries "${dir}/${side}" "${dir}/index_${side}" 2>/dev/null || return 1
    GIT_INDEX_FILE="${dir}/index_${side}" git update-index -q --refresh > /dev/null 2>&1
    GIT_INDEX_FILE="${dir}/index_${side}" git diff-files --name-only -z > "${dir}/not_${side}" 2>/dev/null || return 1
  done

  # All lists are in the same order, so each of them is read once
  {
    IFS= read -r -d '' not_old <&7
    IFS= read -r -d '' not_new <&8
    while IFS= read -r -d '' side && IFS= read -r -d '' path; do
      differs_old=0 differs_new=0
      if [[ "${path}" == "${not_old}" ]]; then
        differs_old=1 not_old=""
        IFS= read -r -d '' not_old <&7
      fi
      if [[ "${path}" == "${not_new}" ]]; then
        differs_new=1 not_new=""
        IFS= read -r -d '' not_new <&8
      fi
      [[ -e "${path}" || -L "${path}" ]] || continue
      if [[ "${side}" == A ]]; then
        (( ! differs_new )) || starts_like "${path}" "${target}" || continue
        printf '%s\0' "${path}" >&3
        continue
      fi
      (( differs_old )) || continue
      if [[ "${side}" == D ]] || (( differs_new )); then
        if ! { [[ "${side}" != D ]] && starts_like "${path}" "${target}"; }; then
          [[ "${tried}" == *$'\001'"${path}"$'\001'* ]] && starts_like "${path}" HEAD || continue
        fi
        unsure=1
      fi
      printf '%s\0' "${path}" >&4
    done
  } < "${dir}/files" 3> "${dir}/remove" 4> "${dir}/restore" 7< "${dir}/not_old" 8< "${dir}/not_new"

  # "The beginning of it" may also be what somebody left of it
  if (( unsure )) && [[ -z "${tried}" ]] && rescued="$(rescue_worktree)"; then
    log "▲ Files that look half-written were copied to ${rescued} before cleaning up (see: git show --stat ${rescued})."
  fi
  # First the new files: a folder may have taken the place of a file, or the other way round
  if [[ -s "${dir}/remove" ]]; then
    xargs -0 rm -f -- < "${dir}/remove" 2>/dev/null
    while IFS= read -r -d '' path; do
      count=$(( count + 1 ))
      while [[ "${path}" == */* ]]; do
        path="${path%/*}"
        rmdir "./${path}" 2>/dev/null || break
      done
    done < "${dir}/remove"
    # The index comes last, but it may have been that far
    git update-index --force-remove -z --stdin < "${dir}/remove" > /dev/null 2>&1 || return 1
  fi

  # Now everything of HEAD that is gone (or was, where README and readme are the same file)
  while IFS= read -r -d '' side && IFS= read -r -d '' path; do
    [[ "${side}" == A || -e "${path}" || -L "${path}" ]] || printf '%s\0' "${path}"
  done < "${dir}/files" > "${dir}/gone"
  if [[ -s "${dir}/gone" && "$(git config --bool core.sparseCheckout 2>/dev/null)" == true ]]; then
    while IFS= read -r -d '' path; do
      [[ "${path}" == "S "* ]] && sparse="${sparse:-$'\001'}${path#S }"$'\001'
    done < <(xargs -0 git --literal-pathspecs ls-files -t -z -- < "${dir}/gone" 2>/dev/null)
  fi
  while IFS= read -r -d '' path; do
    [[ "${sparse}" == *$'\001'"${path}"$'\001'* ]] && continue
    path_is_taken "${path}" && continue
    count=$(( count + 1 ))
    printf '%s\0' "${path}"
  done < <(cat "${dir}/restore" "${dir}/gone") > "${dir}/checkout"
  if [[ -s "${dir}/checkout" ]]; then
    mv "${dir}/checkout" "${tried_file}" 2>/dev/null || return 1
    xargs -0 git --literal-pathspecs checkout -q HEAD -- < "${tried_file}" > /dev/null 2>&1 || return 1
  fi
  rm -rf "${dir:?}" "${tried_file:?}"
  (( count == 0 )) || log "✓ Undid a pull that was cut off (stopped, or the disk was full): ${count} file(s) are back as they were; it is pulled again."
  return 0
}

# put_back <commit> <current HEAD> <branch>: takes the branch back to a commit that somebody made while we moved it
put_back() {
  local commit="$1" now="$2" ref unlocked=0
  ref="refs/syncalibur/rescue/$(date +%s)"
  git update-ref "${ref}" "${commit}"
  for _ in {1..20}; do
    # Or is somebody further already?
    on_branch "$3" && [[ "$(git rev-parse HEAD)" == "${now}" ]] || break
    if git reset -q --keep "${commit}" 2>/dev/null; then
      git update-ref -d "${ref}"
      return 0
    fi
    # Only a lock goes away by itself; it may have done so since
    [[ -e "${GIT_DIR}/index.lock" ]] || (( ++unlocked < 3 )) || break
    sleep 0.5
  done
  log "✕ A commit made during the pull could not be put back; it is saved in ${ref}. To take it over: git cherry-pick ${commit:0:12}"
  trigger_failure_alert "BIDIRECTIONAL SYNC" "A commit made during the pull could not be put back; it is saved in ${ref}" "git cherry-pick ${commit:0:12}"
  return 1
}

# move_branch_to <commit> <branch> <head>: moves the branch, index and files to a commit that already contains everything
# up to <head>. Files edited since, or a commit made since, stop it. RUN_OUTPUT has git's message.
move_branch_to() {
  local target="$1" branch="$2" before="$3" rc=0 theirs
  if [[ "$(git rev-parse HEAD)" != "${before}" ]]; then
    RUN_OUTPUT="error: a new commit appeared meanwhile"
    return 1
  fi
  begin_history_change merge "${branch}" "${target}"
  if git merge-base --is-ancestor HEAD "${target}"; then
    RUN_OUTPUT="$(LANGUAGE=en git merge --ff-only --no-overwrite-ignore "${target}" 2>&1)" || rc=1
  else
    RUN_OUTPUT="$(LANGUAGE=en GIT_REFLOG_ACTION="syncalibur pull" git reset -q --keep "${target}" 2>&1)" || rc=1
    # Somebody committed between our last look and the reset: put that commit back, the next round takes it along
    theirs="$(git rev-parse -q --verify ORIG_HEAD)"
    if (( rc == 0 )) && [[ "${theirs}" != "${before}" ]]; then
      put_back "${theirs}" "$(git rev-parse HEAD)" "${branch}"
      RUN_OUTPUT="error: a new commit appeared meanwhile"
      rc=1
    fi
  fi
  # Did it give up halfway (and not before it began)? Without that answer nothing may be committed, see
  # recover_interrupted_sync
  if (( rc )) && [[ "$(git rev-parse HEAD)" == "${before}" ]] \
    && ! grep -qiE "would be (overwritten|removed|lost)|not uptodate|index\.lock|unmerged files|not possible to fast-forward" <<< "${RUN_OUTPUT}"; then
    undo_half_move "${before}" "${target}"
    (( $? != 1 )) || return 1
  fi
  end_history_change
  (( rc == 0 )) && update_submodules "${before}"
  return "${rc}"
}

# Follow new submodule commits, or the old ones look like a local change and get committed again
update_submodules() {
  local meta path old_sha
  [[ -f .gitmodules ]] || return 0
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    [[ "${meta}" == :160000\ 160000\ * ]] || continue
    old_sha="$(git rev-parse -q --verify "$1:${path}")"
    # Only where the submodule was just what the old commit said
    [[ -e "${path}/.git" && "$(git -C "${path}" rev-parse HEAD 2>/dev/null)" == "${old_sha}" ]] || continue
    net_git "${PUSH_TIMEOUT}" submodule update --recursive -- "${path}" \
      || log "▲ Submodule '${path}' could not be updated: $(push_error_summary "${RUN_OUTPUT}")"
  done < <(git diff --raw --no-renames --ignore-submodules=none -z "$1" HEAD --)
}

# git_operation <rebase|merge> <branch> <git arguments...>: the ordinary command, for git versions that can't do it in
# memory. Undone completely when it fails.
git_operation() {
  local kind="$1" branch="$2" rc=0 rescued
  shift 2
  CONFLICT_FILES=""
  begin_history_change "${kind}" "${branch}"
  RUN_OUTPUT="$(LANGUAGE=en git "$@" 2>&1)" || rc=1
  if (( rc )) && merge_or_rebase_open; then
    CONFLICT_FILES="$(git -c core.quotePath=false diff --name-only --diff-filter=U 2>/dev/null)"
    # Changed but not in conflict: saved by an editor meanwhile
    if [[ -n "$(comm -13 <(git diff --name-only --diff-filter=U 2>/dev/null | sort -u) <(git diff --name-only 2>/dev/null | sort -u))" ]] \
      && rescued="$(rescue_worktree)"; then
      log "▲ Files were saved during a ${kind} that had to be undone; a copy is in ${rescued} (see: git show --stat ${rescued})."
    fi
    git "${kind}" --abort > /dev/null 2>&1 || true
  fi
  # Still in progress: leave the marker for recover_interrupted_sync
  merge_or_rebase_open || end_history_change
  return "${rc}"
}

# 0 = a git process works in this repository, or we can't tell
git_is_running_here() {
  local dir exe line sub pid=""
  if [[ -e /proc/self/cwd ]]; then
    for dir in /proc/[0-9]*; do
      exe="$(readlink "${dir}/exe" 2>/dev/null)" || continue
      [[ "${exe##*/}" == git || "${exe##*/}" == git-* ]] || continue
      [[ "$(readlink "${dir}/cwd" 2>/dev/null)/" == "${REPO_ROOT}/"* ]] || continue
      # shellcheck disable=SC2046
      sub="$(set -f; git_subcommand $(tr '\0' ' ' < "${dir}/cmdline" 2>/dev/null))"
      git_changes_files "${sub}" && return 0
    done
    return 1
  fi
  if command -v lsof >/dev/null 2>&1; then
    while IFS= read -r line; do
      case "${line}" in
        p*) pid="${line#p}" ;;
        n*)
          [[ "${line#n}/" == "${REPO_ROOT}/"* ]] || continue
          # shellcheck disable=SC2046
          sub="$(set -f; git_subcommand $(ps -o args= -p "${pid}" 2>/dev/null))"
          git_changes_files "${sub}" && return 0
          ;;
      esac
    done < <(lsof -a -c git -d cwd -Fpn 2>/dev/null)
    return 1
  fi
  # No way to ask where it runs
  while IFS= read -r line; do
    case "${line}" in
      git\ * | */git\ * | git-* | */git-*) ;;
      *) continue ;;
    esac
    # shellcheck disable=SC2086
    sub="$(set -f; git_subcommand ${line})"
    git_changes_files "${sub}" && return 0
  done < <(ps -A -o args= 2>/dev/null)
  return 1
}
# Not 'git log' in a pager, or an editor's 'git cat-file --batch'
git_changes_files() {
  case "$1" in
    rebase | merge | reset | checkout | commit | pull | switch | restore | stash | am | apply | cherry-pick | revert | read-tree | add | rm | mv | clean) return 0 ;;
  esac
  return 1
}

# A daemon killed in the middle of its own merge or rebase leaves the repository on a detached HEAD. Undo exactly that
# operation (which also brings back a rebase's autostash). 1 = it is still running, or can't be undone.
RECOVER_PROBLEM=""
recover_interrupted_sync() {
  local rc=0 lock="${GIT_DIR}/syncalibur.recover"
  [[ -f "${MERGE_MARKER_FILE}" ]] || return 0
  RECOVER_PROBLEM="Another Syncalibur command is cleaning up after a pull that was cut off"
  lock_commits "${lock}" 50 || rc=$?
  if (( rc )); then
    (( rc == 2 )) && RECOVER_PROBLEM="A pull was cut off and its files can't be put back yet (is the disk full?)"
    return 1
  fi
  recover_locked || rc=$?
  rm -rf "${lock:?}"
  return "${rc}"
}

recover_locked() {
  local kind epoch head branch pid start target in_progress="" rescued lock out dir rc=0
  RECOVER_PROBLEM="Another Syncalibur command is pulling"
  [[ -f "${MERGE_MARKER_FILE}" ]] || return 0
  IFS='|' read -r kind epoch head branch pid start target < "${MERGE_MARKER_FILE}"
  [[ "${epoch}" =~ ^[0-9]+$ ]] || epoch=0
  if [[ -n "${pid}" && "${pid}" != "$$" ]] && kill -0 "${pid}" 2>/dev/null && (( $(date +%s) - epoch < 3600 )) \
    && [[ -z "${start}" || "$(process_start_id "${pid}")" == "${start}" ]]; then
    return 1
  fi
  RECOVER_PROBLEM="A pull was cut off, and a git command is still running here"
  git_is_running_here && return 1

  # Locks our dead git left behind
  for lock in index.lock HEAD.lock "refs/heads/${branch:-HEAD}.lock"; do
    if [[ -e "${GIT_DIR}/${lock}" ]] && (( $(file_mtime_epoch "${GIT_DIR}/${lock}") + 1 >= epoch )); then
      rm -f "${GIT_DIR:?}/${lock:?}"
    fi
  done
  # Is it that same operation? A person may have started one of their own since.
  for dir in rebase-merge rebase-apply; do
    [[ -d "${GIT_DIR}/${dir}" && "$(cat "${GIT_DIR}/${dir}/orig-head" 2>/dev/null)" == "${head}" ]] && in_progress="rebase"
  done
  if [[ "${kind}" == "merge" && -e "${GIT_DIR}/MERGE_HEAD" && "$(git rev-parse HEAD 2>/dev/null)" == "${head}" ]]; then
    in_progress="merge"
  fi
  if [[ -z "${in_progress}" ]]; then
    RECOVER_PROBLEM="A pull was cut off and its files can't be put back yet (is the disk full?)"
    if [[ -n "${target}" ]] && ! git merge-base --is-ancestor "${target}" HEAD 2>/dev/null; then
      undo_half_move "${head}" "${target}" || rc=$?
      (( rc != 1 )) || return 1
      (( rc == 0 )) || log "▲ A pull was cut off, and the commit it was getting can't be read any more. Some files may be half-written; compare them with 'git diff ${head:0:7}'."
    fi
    end_history_change
    return 0
  fi
  RECOVER_PROBLEM="An interrupted ${in_progress} can't be undone"

  if rescued="$(rescue_worktree)"; then
    log "▲ Edited files were copied to ${rescued} before cleaning up (see: git show --stat ${rescued})."
  fi
  if out="$(git "${in_progress}" --abort 2>&1)" && on_branch "${branch}"; then
    log "✓ Undid a ${in_progress} that was interrupted (crash or power cut); back on '${branch}'."
    end_history_change
    return 0
  fi
  if [[ "${LAST_BLOCKED}" != "recover" ]]; then
    LAST_BLOCKED="recover"
    log "✕ Could not undo an interrupted ${in_progress}: ${out}"
    trigger_failure_alert "INTERRUPTED SYNC" "An interrupted ${in_progress} could not be undone. Run: git ${in_progress} --abort" "${out}"
  fi
  return 1
}

# safe_bidirectional_sync <remote> <branch> [1 = now | 2 = now, and without waiting until nobody writes]: brings in what the remote has. Never loses local work, never
# leaves an operation half done, never changes a commit that is on any remote.
#   0 = up to date, pulled, or not due yet
#   1 = blocked: a person has to act (conflict, a local file in the way, ...). PULL_BLOCKED is 1; nothing may be pushed.
#   3 = could not check: offline, fetch failed, git busy, branch switched meanwhile
safe_bidirectional_sync() {
  if [[ "${BIDIRECTIONAL_SYNC}" != "true" ]]; then
    pull_is_clear
    return 0
  fi
  local remote="$1" branch="${2#heads/}" force_now="${3:-0}" now
  now="$(date +%s)"
  if (( ! force_now )) && (( now - LAST_BI_SYNC_TS < PULL_INTERVAL )); then
    return "${PULL_BLOCKED}"
  fi
  LAST_BI_SYNC_TS="${now}"

  recover_interrupted_sync || return 3
  repo_busy > /dev/null && return 3
  git rev-parse -q --verify HEAD > /dev/null 2>&1 || return 0
  on_branch "${branch}" || return 3

  local fetch_remote tracking seen_ref old seen rc=0
  fetch_remote="$(get_fetch_remote "${remote}")"
  if [[ -z "${fetch_remote}" ]] || ! git remote get-url -- "${fetch_remote}" > /dev/null 2>&1; then
    pull_is_clear
    return 0
  fi
  tracking="refs/remotes/${fetch_remote}/${branch}"
  # The last remote state we took in. Our own note, because anybody's 'git fetch' moves the tracking ref.
  seen_ref="refs/syncalibur/upstream/${fetch_remote}/${branch}"
  old="$(git rev-parse -q --verify "${tracking}" 2>/dev/null || true)"
  seen="$(git rev-parse -q --verify "${seen_ref}" 2>/dev/null || true)"

  fetch_branch "${fetch_remote}" "${branch}" || rc=$?
  if (( rc == 2 )); then
    pull_is_clear
    return 0
  elif (( rc )); then
    # Come back soon after an outage instead of waiting a whole interval
    (( PULL_INTERVAL > 20 )) && LAST_BI_SYNC_TS=$(( now - PULL_INTERVAL + 20 ))
    return 3
  fi

  local upstream name="${fetch_remote}/${branch}" rewritten=0 behind url
  upstream="$(git rev-parse -q --verify "${tracking}")" || return 3
  # Another URL is another repository: that it lacks commits does not mean somebody removed them
  url="$(probe_state_file "$(git remote get-url -- "${fetch_remote}")")"
  if [[ "$(git config --get "syncalibur.${fetch_remote}.seenurl")" != "${url##*/}" ]]; then
    old="" seen=""
    git update-ref -d "${seen_ref}" 2>/dev/null
    git config "syncalibur.${fetch_remote}.seenurl" "${url##*/}" 2>/dev/null
  fi
  if [[ -n "${old}" ]] && ! git merge-base --is-ancestor "${old}" "${upstream}"; then
    rewritten=1
  elif [[ -n "${seen}" ]] && ! git merge-base --is-ancestor "${seen}" "${upstream}"; then
    old="${seen}"
    rewritten=1
  fi
  if (( rewritten )); then
    if [[ "$(git merge-base "${old}" HEAD)" == "$(git merge-base "${old}" "${upstream}")" ]]; then
      # We don't have the removed commits (or it was rewritten from here)
      rewritten=0
    elif git merge-base --is-ancestor "${upstream}" HEAD && ! git merge-base --is-ancestor "${upstream}" "${old}"; then
      # Somebody merged the old and the new history here on purpose
      rewritten=0
    fi
  fi

  behind="$(git rev-list --count "HEAD..${upstream}" 2>/dev/null || echo 0)"
  if (( behind == 0 && ! rewritten )); then
    git update-ref "${seen_ref}" "${upstream}" 2>/dev/null
    pull_is_clear
    return 0
  fi

  # Commit local edits first. What stays uncommitted (held back files, a failing hook) is protected below.
  if has_changes_in_scope; then
    (( force_now == 2 )) || wait_for_quiet
    if ! on_branch "${branch}" || repo_busy > /dev/null; then return 3; fi
    commit_changes || true
  fi
  if ! on_branch "${branch}" || repo_busy > /dev/null; then return 3; fi

  if ! git merge-base HEAD "${upstream}" > /dev/null 2>&1; then
    block_pull "FAILED" "GIT PULL (${name})" "'${name}' and the local branch have no common history" \
      "Is this the right remote? Was its history rewritten from the start? Nothing is pulled or pushed until this is settled by hand." "${remote}" "${branch}"
    rc=1
  elif (( rewritten )); then
    take_rewritten_upstream "${old}" "${upstream}" "${name}" "${remote}" "${branch}" || rc=$?
  else
    take_upstream "${upstream}" "${name}" "${remote}" "${branch}" || rc=$?
  fi
  (( rc )) && return "${rc}"
  git update-ref "${seen_ref}" "${upstream}" 2>/dev/null
  pull_is_clear
  # With commits left to push, the push decides whether an earlier problem is over
  if (( $(unpushed_count "${remote}" "${branch}") == 0 )); then clear_sync_failure; fi
  return 0
}

# Usually the file was saved a moment ago and the next round commits it: the daemon asks for a person only when the same
# files are in the way twice and nobody has committed them in between, or when it goes on like that. Returns what the pull returns.
block_paths_in_the_way() {
  if [[ -n "${DAEMON_RUNNING:-}" && "${LAST_BLOCKED}" != "Pull from '$1' would overwrite local file(s): ${PATHS_IN_THE_WAY}" \
    && "${PATHS_SEEN_IN_THE_WAY}" != "${PATHS_KEY}" ]] && (( ++PATHS_ROUNDS <= 5 )); then
    PATHS_SEEN_IN_THE_WAY="${PATHS_KEY}"
    LAST_BI_SYNC_TS=0
    return 3
  fi
  block_pull "BLOCKED_CONFLICT" "BIDIRECTIONAL SYNC (LOCAL FILE)" \
    "Pull from '$1' would overwrite local file(s): ${PATHS_IN_THE_WAY}" \
    "These files are edited but not committed, or not tracked by git, and '$1' has its own version. Commit, move or rename them; the next sync then continues." "$2" "$3"
  return 1
}

# block_conflict <files, one per line> <name> <remote> <branch> <details>
block_conflict() {
  block_pull "BLOCKED_CONFLICT" "BIDIRECTIONAL SYNC (CONFLICT)" "Merge conflict with '$2' in: ${1//$'\n'/, }" "$5" "$3" "$4"
}

# take_upstream <commit> <name> <remote> <branch>
REFUSED_UPSTREAM=""
take_upstream() {
  local upstream="$1" name="$2" remote="$3" branch="$4" ahead behind rc=0 merged="" details="" target="" how="" keep_ids=0 head
  # Working all this out takes a while; everything below is about this commit, whatever somebody commits meanwhile
  head="$(git rev-parse HEAD)"
  behind="$(git rev-list --count "${head}..${upstream}")"
  ahead="$(git rev-list --count "${upstream}..${head}")"
  # Somebody else pulled while we waited for a quiet moment
  (( behind == 0 )) && return 0

  if (( ahead == 0 )); then
    if paths_in_the_way "${upstream}"; then
      block_paths_in_the_way "${name}" "${remote}" "${branch}"
      return $?
    fi
    log "↙ Bidirectional Sync: Remote '${name}' has ${behind} new commit(s). Fast-forwarding..."
    if move_branch_to "${upstream}" "${branch}" "${head}"; then
      log "✓ Fast-forward pull succeeded (HEAD @ $(git rev-parse --short HEAD))."
      return 0
    fi
    [[ "$(git rev-parse HEAD)" == "${head}" ]] || return 3
    # Usually a file that was saved just now; the next round commits it
    if [[ -n "${DAEMON_RUNNING:-}" && "${REFUSED_UPSTREAM}" != "${upstream}" ]] \
      && grep -qiE 'would be overwritten|not uptodate|index\.lock' <<< "${RUN_OUTPUT}"; then
      REFUSED_UPSTREAM="${upstream}" LAST_BI_SYNC_TS=0
      log "▲ Could not take in '${name}' this time: $(push_error_summary "${RUN_OUTPUT}")"
      return 3
    fi
    block_pull "FAILED" "GIT PULL (${name})" "Cannot pull '${name}': $(push_error_summary "${RUN_OUTPUT}")" "${RUN_OUTPUT}" "${remote}" "${branch}"
    return 1
  fi

  # Do the end results merge? Computed without touching a file. Only 1 means conflict; git before 2.38 can't do this.
  merged="$(git -c core.quotePath=false merge-tree --write-tree --name-only "${head}" "${upstream}" 2>&1)" || rc=$?
  if (( rc == 1 )); then
    block_conflict "$(sed -n '2,/^$/p' <<< "${merged}" | sed '/^$/d')" "${name}" "${remote}" "${branch}" "${merged#*$'\n'}"
    return 1
  elif (( rc )); then
    merged=""
  else
    merged="${merged%%$'\n'*}"
    if paths_in_the_way "${merged}"; then
      block_paths_in_the_way "${name}" "${remote}" "${branch}"
      return $?
    fi
  fi

  log "⇄ Bidirectional Sync: Divergent history (${ahead} local, ${behind} remote)."
  # A rebase drops what a local merge commit resolved, and published commits must keep their ids
  if has_merges "^${upstream}" || range_is_published "${upstream}"; then keep_ids=1; fi
  if (( ! keep_ids )); then
    rc=0
    replay_commits "${upstream}" "${upstream}" "${head}" || rc=$?
    if (( rc == 0 )); then
      target="${REPLAY_TIP}"
      how="✓ Rebase succeeded! Replayed ${ahead} local commit(s) onto '${name}'."
    elif (( rc == 2 )) && tracked_files_clean && ! paths_in_the_way "${upstream}" "${upstream}..HEAD"; then
      if git_operation rebase "${branch}" rebase --no-autostash "${upstream}"; then
        log "✓ Rebase succeeded! Replayed ${ahead} local commit(s) onto '${name}'."
        return 0
      fi
      details="${RUN_OUTPUT}"
    fi
  fi

  if [[ -z "${target}" && -n "${merged}" ]]; then
    details="$(commit_tree "${merged}" -p "${head}" -p "${upstream}" -m "Merge remote-tracking branch '${name}'" 2>&1)"
    target="${details##*$'\n'}"
    if ! git cat-file -e "${target}^{commit}" 2>/dev/null; then
      block_pull "FAILED" "GIT PULL (${name})" "Cannot merge '${name}': $(push_error_summary "${details}")" "${details}" "${remote}" "${branch}"
      return 1
    fi
    how="✓ Merged '${name}' (${ahead} local, ${behind} remote commit(s))."
  fi
  if [[ -n "${target}" ]]; then
    on_branch "${branch}" || return 3
    if paths_in_the_way "${target}"; then
      block_paths_in_the_way "${name}" "${remote}" "${branch}"
      return $?
    fi
    if move_branch_to "${target}" "${branch}" "${head}"; then
      log "${how}"
      return 0
    fi
    # Usually a file that was saved just now; the next round commits it
    log "▲ Could not take in '${name}' this time: $(push_error_summary "${RUN_OUTPUT}")"
    return 3
  fi

  # Old git
  if paths_in_the_way "${upstream}"; then
    block_paths_in_the_way "${name}" "${remote}" "${branch}"
    return $?
  fi
  if git_operation merge "${branch}" merge --no-edit --no-ff "${upstream}"; then
    log "✓ Merged '${name}' (${ahead} local, ${behind} remote commit(s))."
    return 0
  fi
  if [[ -n "${CONFLICT_FILES}" ]]; then
    block_conflict "${CONFLICT_FILES}" "${name}" "${remote}" "${branch}" "${RUN_OUTPUT}"
  else
    block_pull "FAILED" "GIT PULL (${name})" "Cannot merge '${name}': $(push_error_summary "${RUN_OUTPUT}")" "${RUN_OUTPUT}"$'\n'"${details}" "${remote}" "${branch}"
  fi
  return 1
}

# take_rewritten_upstream <old tip> <new tip> <name> <remote> <branch>
# Commits were removed or replaced on the remote (force-push). Follow it: pushing the old ones back would undo what may
# be the removal of a leaked secret.
take_rewritten_upstream() {
  local old="$1" new="$2" name="$3" remote="$4" branch="$5" own target rc=0 backup head
  head="$(git rev-parse HEAD)"
  own="$(git rev-list --count "${head}" "^${old}" "^${new}")"
  target="${new}"
  backup="refs/syncalibur/before-rewrite/$(date +%s)"
  if (( own > 0 )); then
    if has_merges "^${old}" "^${new}"; then rc=1; else replay_commits "${new}" "${old}" "${head}" || rc=$?; fi
    target="${REPLAY_TIP:-}"
    if (( rc == 2 )) && tracked_files_clean && ! paths_in_the_way "${new}" "${old}..HEAD"; then
      git update-ref "${backup}" HEAD
      git_operation rebase "${branch}" rebase --no-autostash --onto "${new}" "${old}" && rc=0
      target=""
    fi
    if (( rc )); then
      block_pull "BLOCKED_CONFLICT" "HISTORY REWRITTEN (${name})" \
        "History of '${name}' was rewritten and ${own} local commit(s) don't fit on the new one" \
        "To move them by hand: git rebase --onto ${name} $(git rev-parse --short "${old}")" "${remote}" "${branch}"
      return 1
    fi
  fi
  if [[ -n "${target}" ]]; then
    if paths_in_the_way "${target}"; then
      block_paths_in_the_way "${name}" "${remote}" "${branch}"
      return $?
    fi
    on_branch "${branch}" || return 3
    git update-ref "${backup}" HEAD
    if ! move_branch_to "${target}" "${branch}" "${head}"; then
      log "▲ Could not follow the rewritten '${name}' this time: $(push_error_summary "${RUN_OUTPUT}")"
      return 3
    fi
  fi
  log "⇄ History of '${name}' was rewritten on the remote; followed it and kept ${own} local commit(s). The state before is in ${backup}."
}

# ==============================================================================
# Automated Pull Request Template Generator (`render_auto_pr_body` & `syncalibur pr`)
# ==============================================================================

render_auto_pr_body() {
  local repo_dir="$1" base_branch="$2" head_branch="$3" pr_title="$4" trigger_reason="${5:-Protected Branch Auto-PR (\`GH006\`)}"
  local remote="origin" base_ref diff_range stat_summary file_line total=0
  git -C "${repo_dir}" remote 2>/dev/null | grep -qx "origin" || remote="$(get_remote "${repo_dir}")"
  base_ref="refs/remotes/${remote}/${base_branch}"
  # Three dots: what this branch changed, not what happened on the base meanwhile
  if git -C "${repo_dir}" merge-base "${base_ref}" HEAD >/dev/null 2>&1; then
    diff_range="${base_ref}...HEAD"
  else
    base_ref=""
    diff_range="HEAD~1..HEAD"
  fi
  stat_summary="$(git -C "${repo_dir}" diff --shortstat "${diff_range}" 2>/dev/null || true)"
  stat_summary="${stat_summary#"${stat_summary%%[![:space:]]*}"}"

  local -a log_range=(--max-count=1)
  [[ -n "${base_ref}" ]] && log_range=("${base_ref}..HEAD")

  cat << EOT
## ◈ Summary

**${pr_title}**

| Field | Details |
| :--- | :--- |
| **Trigger** | ${trigger_reason} |
| **Branches** | \`${head_branch}\` → \`${base_branch}\` |
| **Changes** | ${stat_summary:-none} |

## ◆ Commits

$(git -C "${repo_dir}" log --max-count=50 --pretty=format:'- %h %s' "${log_range[@]}" 2>/dev/null)

## ◆ Changed Files

EOT
  while IFS= read -r file_line; do
    total=$(( total + 1 ))
    (( total <= 100 )) && printf -- '- `%s`\n' "${file_line}"
  done < <(git -C "${repo_dir}" -c core.quotePath=false diff --name-only "${diff_range}" 2>/dev/null)
  (( total > 100 )) && printf -- '- ... and %s more\n' "$(( total - 100 ))"
  printf '\n_Opened by Syncalibur. No tests or builds were run for this pull request._\n'
}

cmd_pr() {
  local dry_run=0 base_branch="" arg
  for arg in "$@"; do
    case "${arg}" in
      "") ;;
      --dry-run | --preview) dry_run=1 ;;
      -*) usage_error "'pr' does not know '${arg}'."; return 2 ;;
      *)
        if is_repo_path_arg "${arg}"; then
          continue
        elif [[ -n "${base_branch}" ]]; then
          usage_error "'pr' takes one base branch."
          return 2
        fi
        base_branch="${arg}"
        ;;
    esac
  done
  cd "${REPO_ROOT}" || return 1
  assert_git_operable "${REPO_ROOT}" || return 1

  local remote cur_branch pr_branch="" pr_title pr_body out ref ahead rc=0
  remote="$(sync_remote)"
  cur_branch="$(get_branch)" || return 1
  if [[ -z "${remote}" ]]; then
    echo -e "${C_RED}✕ This repository has no remote to open a pull request on.${C_RESET}" >&2
    return 1
  fi
  if [[ -z "${base_branch}" ]]; then
    base_branch="$(git symbolic-ref -q --short "refs/remotes/${remote}/HEAD" 2>/dev/null || true)"
    base_branch="${base_branch#"${remote}"/}"
    if [[ -z "${base_branch}" ]]; then
      base_branch="$(run_with_timeout 15 git ls-remote --symref -- "${remote}" HEAD 2>/dev/null | sed -n 's|^ref: refs/heads/\(.*\)[[:space:]]HEAD$|\1|p' | head -n 1)"
    fi
    if [[ -z "${base_branch}" ]]; then
      echo -e "${C_RED}✕ Could not find out the default branch of '${remote}'.${C_RESET} Name it: syncalibur pr <base branch>" >&2
      return 1
    fi
  fi

  if git rev-parse -q --verify "refs/remotes/${remote}/${base_branch}" >/dev/null 2>&1; then
    ahead="$(git rev-list --count "refs/remotes/${remote}/${base_branch}..HEAD" 2>/dev/null || echo 0)"
    if (( ahead == 0 )); then
      echo -e "${C_AMBER}▲ No commits that '${base_branch}' does not have already; there is nothing to propose.${C_RESET}"
      [[ -n "$(git status --porcelain 2>/dev/null)" ]] && echo "  Your changes are not committed yet: syncalibur commit"
      return 1
    fi
  fi

  if [[ "${cur_branch}" == "${base_branch}" ]]; then
    # Update a request that is still open instead of opening another one for the same commits
    while IFS= read -r ref; do
      git merge-base --is-ancestor "${ref}" HEAD 2>/dev/null || continue
      git merge-base --is-ancestor "${ref}" "refs/remotes/${remote}/${base_branch}" 2>/dev/null && continue
      pr_branch="${ref#"refs/remotes/${remote}/"}"
      break
    done < <(git for-each-ref --sort=-refname --format='%(refname)' "refs/remotes/${remote}/sync/pr-*" 2>/dev/null)
    [[ -n "${pr_branch}" ]] || pr_branch="sync/pr-$(date '+%Y%m%d-%H%M%S')"
  else
    pr_branch="${cur_branch}"
  fi
  pr_title="$(git log -1 --pretty=%s)"
  pr_body="$(render_auto_pr_body "${REPO_ROOT}" "${base_branch}" "${pr_branch}" "${pr_title}" "\`syncalibur pr\`")"

  if (( dry_run )); then
    printf '%s\n' "${pr_body}"
    return 0
  fi
  if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then
    echo -e "${C_AMBER}▲ You have uncommitted changes; they are not part of this pull request.${C_RESET}"
  fi

  echo "↗ Pushing to branch '${pr_branch}' on ${remote}..."
  # No -u: it would make the current branch pull from the request's branch from now on
  if ! run_with_timeout "${PUSH_TIMEOUT}" git push --recurse-submodules=on-demand -- "${remote}" "HEAD:refs/heads/${pr_branch}"; then
    echo -e "${C_RED}✕ The push failed; no pull request was opened.${C_RESET}" >&2
    return 1
  fi

  local tool=""
  if command -v gh >/dev/null 2>&1 && ! [[ "$(git remote get-url -- "${remote}" 2>/dev/null)" == *gitlab* ]]; then
    tool="gh"
    out="$(gh pr create --base "${base_branch}" --head "${pr_branch}" --title "${pr_title}" --body "${pr_body}" 2>&1)" || rc=$?
  elif command -v glab >/dev/null 2>&1; then
    tool="glab"
    out="$(glab mr create --target-branch "${base_branch}" --source-branch "${pr_branch}" --title "${pr_title}" --description "${pr_body}" --yes 2>&1)" || rc=$?
  else
    echo -e "${C_AMBER}▲ The branch is pushed, but no pull request was opened: 'gh' (GitHub) or 'glab' (GitLab) is not installed.${C_RESET}"
    echo "  Open it on the website: '${pr_branch}' into '${base_branch}'. This text is ready to paste:"
    printf '\n%s\n' "${pr_body}"
    return 1
  fi
  if (( rc != 0 )) && grep -qi 'already exists' <<< "${out}"; then
    echo "✓ Updated the open pull request for '${pr_branch}'."
    return 0
  elif (( rc != 0 )); then
    printf '%s\n' "${out}" >&2
    echo -e "${C_RED}✕ The branch '${pr_branch}' is pushed, but '${tool}' could not open the pull request (see above).${C_RESET}" >&2
    return 1
  fi
  echo "✓ Pull request opened: ${out}"
  send_webhook_notification "summary" "⇄ Pull Request Opened ($(basename "${REPO_ROOT}"))" "${pr_title}" "${out}"
  return 0
}

# ==============================================================================
# Self-Repo Watcher & Automatic Self-Updater (Rebuilds Go Engine + Hot-Reloads)
# ==============================================================================

LAST_SELF_CHECK_TS=0

# What this daemon runs: script and engine file. Another daemon's self-update, install.sh or a manual pull changes it.
installed_version_id() {
  printf '%s|%s\n' "$(file_signature "${SCRIPT_PATH}")" "$(file_signature "${GO_ENGINE_BIN}")"
}

# Starts the daemon again with the script that is on disk now, in the same process (the supervisor stays the same)
reload_daemon() {
  stop_self_update
  stop_watcher
  trap - EXIT INT TERM
  cd / || true
  exec -a syncalibur bash "${SCRIPT_PATH}" run
}

RUNNING_VERSION_ID=""
LAST_VERSION_CHECK_TS=0
reload_if_version_changed() {
  local now id
  now="$(date +%s)"
  (( now - LAST_VERSION_CHECK_TS >= 10 )) || return 0
  LAST_VERSION_CHECK_TS="${now}"
  id="$(installed_version_id)"
  [[ -n "${RUNNING_VERSION_ID}" ]] || RUNNING_VERSION_ID="${id}"
  [[ "${id}" != "${RUNNING_VERSION_ID}" ]] || return 0
  # Half an update (another daemon is at it) or somebody's unfinished edit: look again later
  [[ ! -d "${SELF_REPO_ROOT:-/nonexistent}/.git/syncalibur.updating" ]] || return 0
  bash -n "${SCRIPT_PATH}" 2>/dev/null || return 0
  if [[ -n "${SELF_REPO_ROOT}" ]] && ! git -C "${SELF_REPO_ROOT}" diff --quiet HEAD -- "${SCRIPT_PATH}" 2>/dev/null; then
    return 0
  fi
  log "⟳ Syncalibur was updated on this computer; hot-reloading daemon..."
  reload_daemon
}

# build_engine <git tree-ish of the Syncalibur clone> <output file>: builds that version aside and tries it out
build_engine() {
  local src rc=0
  src="$(mktemp -d "${TMPDIR:-/tmp}/syncalibur-build.XXXXXX")" || return 1
  RUN_OUTPUT="could not unpack the new version"
  if git -C "${SELF_REPO_ROOT}" archive "$1" 2>/dev/null | tar -x -C "${src}" 2>/dev/null && [[ -f "${src}/go.mod" ]]; then
    # shellcheck disable=SC2016
    run_captured 600 bash -c 'cd "$1" && exec go build -ldflags="-s -w" -o "$2" ./cmd/syncalibur-engine' _ "${src}" "$2" || rc=1
    if (( rc == 0 )); then
      run_captured 20 "$2" version || rc=1
    fi
  else
    rc=1
  fi
  rm -rf "${src:?}"
  (( rc == 0 )) || rm -f "$2"
  return "${rc}"
}

install_engine() {
  chmod +x "$1" 2>/dev/null || true
  if ! mv -f "$1" "${GO_ENGINE_BIN}" 2>/dev/null; then
    # Windows can't replace a running program, but it can rename it
    mv -f "${GO_ENGINE_BIN}" "${GO_ENGINE_BIN}.old" 2>/dev/null
    mv -f "$1" "${GO_ENGINE_BIN}" 2>/dev/null || { mv -f "${GO_ENGINE_BIN}.old" "${GO_ENGINE_BIN}" 2>/dev/null; return 1; }
  fi
  # ensure_go_engine compares it with the source file, which the update has just written
  touch "${GO_ENGINE_BIN}" 2>/dev/null || true
  ln -sf "$(basename "${GO_ENGINE_BIN}")" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null \
    || cp -f "${GO_ENGINE_BIN}" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null || true
}

SELF_UPDATE_LOCK=""
SELF_UPDATE_PID=""
SELF_UPDATE_NOTE_FILE="${GIT_DIR}/syncalibur.update-problem"

# self_update_problem <new version> <text> [details, raises an alert]: once per problem, restarts included
self_update_problem() {
  [[ "$(cat "${SELF_UPDATE_NOTE_FILE}" 2>/dev/null)" != "$1 $2" ]] || return 0
  printf '%s\n' "$1 $2" 2>/dev/null > "${SELF_UPDATE_NOTE_FILE}"
  log "▲ Self-Update: $2"
  [[ -z "${3:-}" ]] || trigger_failure_alert "SELF-UPDATE (${SELF_REPO_ROOT})" "$2" "$3"
}

stop_self_update() {
  [[ -n "${SELF_UPDATE_PID}" ]] || return 0
  if kill -0 "${SELF_UPDATE_PID}" 2>/dev/null && [[ "$(process_parent "${SELF_UPDATE_PID}")" == "$$" ]]; then
    kill_process_tree TERM "${SELF_UPDATE_PID}"
    rmdir "${SELF_UPDATE_LOCK}" 2>/dev/null
  fi
  SELF_UPDATE_PID=""
}

SELF_UPDATE_PENDING=0

sync_and_update_self_repo() {
  local now force_upd=0
  # Consume the trigger even when updates are off: a leftover file makes wait_for_fs_change spin
  if [[ -f "${UPD_TRIGGER_FILE}" ]]; then
    rm -f "${UPD_TRIGGER_FILE}" 2>/dev/null || true
    SELF_UPDATE_PENDING=1
  fi
  reload_if_version_changed
  if [[ "${SELF_AUTO_UPDATE}" != "true" || -z "${SELF_REPO_ROOT}" || ! -d "${SELF_REPO_ROOT}/.git" || "${SELF_REPO_ROOT}" == "${REPO_ROOT}" ]]; then
    SELF_UPDATE_PENDING=0
    return 0
  fi
  force_upd="${SELF_UPDATE_PENDING}"
  now="$(date +%s)"
  if (( ! force_upd )) && (( now - LAST_SELF_CHECK_TS < SELF_CHECK_INTERVAL )); then
    return 0
  fi

  local self_branch self_remote="origin"
  self_branch="$(git -C "${SELF_REPO_ROOT}" symbolic-ref --quiet HEAD 2>/dev/null || echo "")"
  self_branch="${self_branch#refs/heads/}"
  if [[ -z "${self_branch}" ]] || ! git -C "${SELF_REPO_ROOT}" remote get-url "${self_remote}" >/dev/null 2>&1; then
    SELF_UPDATE_PENDING=0
    LAST_SELF_CHECK_TS="${now}"
    return 0
  fi

  # One daemon of a fleet does the work, the others reload when it is done. If another check is still in flight,
  # keep SELF_UPDATE_PENDING so an explicit trigger is retried once the lock clears.
  SELF_UPDATE_LOCK="${SELF_REPO_ROOT}/.git/syncalibur.updating"
  if ! mkdir "${SELF_UPDATE_LOCK}" 2>/dev/null; then
    local lock_mtime
    lock_mtime="$(file_mtime_epoch "${SELF_UPDATE_LOCK}")"
    (( lock_mtime > 0 && now - lock_mtime > 1800 )) || return 0
    if mv "${SELF_UPDATE_LOCK}" "${SELF_UPDATE_LOCK}.stale.$$" 2>/dev/null; then
      rm -rf "${SELF_UPDATE_LOCK:?}.stale.$$" 2>/dev/null || true
    fi
    mkdir "${SELF_UPDATE_LOCK}" 2>/dev/null || return 0
  fi
  SELF_UPDATE_PENDING=0
  LAST_SELF_CHECK_TS="${now}"
  # In the background: a build can take minutes. reload_if_version_changed notices the result.
  (
    RUN_ID="-update"
    RUNNING_CHILD_PID=""
    update_self_repo "${self_remote}" "${self_branch}" "${force_upd}"
    rmdir "${SELF_UPDATE_LOCK}" 2>/dev/null
  ) < /dev/null > /dev/null 2>&1 &
  SELF_UPDATE_PID=$!
}

# update_self_repo <remote> <branch> <try again>: 0 = updated. The new engine is built and tried out before anything is replaced; when
# that fails, the old script and the old engine stay.
update_self_repo() {
  local upstream="refs/remotes/$1/$2" name="$1/$2" local_sha remote_sha behind new_engine="" self_ssh out
  self_ssh="$(ssh_command_for "${SELF_REPO_ROOT}")"
  run_captured 60 env LANGUAGE=en ${self_ssh:+GIT_SSH_COMMAND="${self_ssh}"} \
    git -C "${SELF_REPO_ROOT}" fetch -q -- "$1" "+refs/heads/$2:${upstream}" || return 1

  local_sha="$(git -C "${SELF_REPO_ROOT}" rev-parse -q --verify HEAD 2>/dev/null || echo "")"
  remote_sha="$(git -C "${SELF_REPO_ROOT}" rev-parse -q --verify "${upstream}" 2>/dev/null || echo "")"
  [[ -n "${local_sha}" && -n "${remote_sha}" && "${local_sha}" != "${remote_sha}" ]] || return 1
  behind="$(git -C "${SELF_REPO_ROOT}" rev-list --count "HEAD..${upstream}" 2>/dev/null || echo 0)"
  (( behind > 0 )) || return 1
  if ! git -C "${SELF_REPO_ROOT}" merge-base --is-ancestor HEAD "${upstream}"; then
    self_update_problem "${remote_sha}" "'${SELF_REPO_ROOT}' has commits of its own, so it is not updated automatically. Merge '${name}' there yourself."
    return 1
  fi

  if ! git -C "${SELF_REPO_ROOT}" diff --quiet HEAD "${upstream}" -- cmd go.mod go.sum 2>/dev/null; then
    if command -v go >/dev/null 2>&1; then
      # Don't build a version again that failed already
      (( $3 )) || ! grep -qs "^${remote_sha} .*does not build" "${SELF_UPDATE_NOTE_FILE}" || return 1
      local eng_ext=""
      [[ "${GO_ENGINE_BIN}" == *.exe ]] && eng_ext=".exe"
      new_engine="${GO_ENGINE_BIN%.exe}.new.$$${eng_ext}"
      mkdir -p "$(dirname "${GO_ENGINE_BIN}")" 2>/dev/null || true
      log "⇄ Self-Update: ${behind} new commit(s) (${local_sha:0:7} -> ${remote_sha:0:7}). Building the new engine..."
      if ! build_engine "${upstream}" "${new_engine}"; then
        self_update_problem "${remote_sha}" "The engine of version ${remote_sha:0:7} does not build here; staying on ${local_sha:0:7}." "${RUN_OUTPUT}"
        return 1
      fi
    elif [[ -x "${GO_ENGINE_BIN}" ]]; then
      self_update_problem "${remote_sha}" "Version ${remote_sha:0:7} needs a new engine, and Go is not installed; staying on ${local_sha:0:7}." \
        "Install Go (https://go.dev/dl), then the update runs by itself."
      return 1
    fi
  fi

  # Fast-forward only: it either happens completely or not at all
  if ! out="$(LANGUAGE=en git -C "${SELF_REPO_ROOT}" merge --ff-only "${upstream}" 2>&1)"; then
    [[ -z "${new_engine}" ]] || rm -f "${new_engine}"
    self_update_problem "${remote_sha}" "Cannot update '${SELF_REPO_ROOT}' to ${remote_sha:0:7}: $(push_error_summary "${out}")" "${out}"
    return 1
  fi
  chmod +x "${SCRIPT_PATH}" 2>/dev/null || true
  if [[ -n "${new_engine}" ]] && ! install_engine "${new_engine}"; then
    log "▲ Self-Update: could not replace '${GO_ENGINE_BIN}'; it is rebuilt on the next start."
    rm -f "${new_engine}"
  fi
  rm -f "${LOGO_ANSI_FILE}" "${SELF_UPDATE_NOTE_FILE}" 2>/dev/null || true
  ensure_logo_ansi || true
  log "✓ Self-Update: Syncalibur updated to ${remote_sha:0:7}."
  [[ "$(sed -n '2p' "${FAIL_REPORT_FILE}" 2>/dev/null)" == "SELF-UPDATE"* ]] && clear_sync_failure
  send_webhook_notification "summary" "⟳ Syncalibur Self-Updated (${local_sha:0:7} → ${remote_sha:0:7})" "Pulled ${behind} upstream commit(s) and reloaded the daemon." "${out}"
  return 0
}

# ==============================================================================
# Domain 1.4: Native Filesystem Event Watcher (`inotifywait` / `fswatch` Hybrid)
# ==============================================================================

NAP_PID=""
nap() {
  sleep "${1:-${POLL_INTERVAL}}" &
  NAP_PID=$!
  wait "${NAP_PID}" 2>/dev/null || true
  NAP_PID=""
}

WATCHER_ERRORS=0
# watcher_failed <exit code> <error output>: a watcher that can't watch must not look like "nothing changed"
watcher_failed() {
  WATCHER_ERRORS=$(( WATCHER_ERRORS + 1 ))
  if grep -qiE 'max_user_watches|upper limit|No space left|too many open files' <<< "$2"; then
    WATCHER_ERRORS=3
    log "▲ Too many folders to watch; checking every ${POLL_INTERVAL}s instead. To fix: sudo sysctl fs.inotify.max_user_watches=524288"
  elif (( WATCHER_ERRORS >= 3 )); then
    log "▲ ${FS_WATCHER} does not work here (exit code $1: $(head -n 1 <<< "$2")); checking every ${POLL_INTERVAL}s instead."
  fi
  if (( WATCHER_ERRORS >= 3 )); then
    FS_WATCHER="polling"
  fi
  nap "${POLL_INTERVAL}"
}

# One inotifywait for as long as the daemon runs: starting it for every wait costs a walk over all folders, and between
# two of them nobody watches. It writes a line for each event into a pipe that only the daemon has open (fd 8).
WATCHER_PID="" WATCHER_READY=0 WATCHER_TEXT=""
start_watcher() {
  local pipe="${GIT_DIR}/syncalibur.events.$$"
  [[ -z "${WATCHER_PID}" ]] || return 0
  # Not for a subfolder: when it is deleted and comes back, nobody would watch the new one. macOS' bash 3.2 can't wait
  # for a line and say whether one came.
  (( BASH_VERSINFO[0] >= 4 )) && [[ "${SCOPE}" == "." && -n "${DAEMON_RUNNING:-}" ]] || return 1
  mkfifo -m 600 "${pipe}" 2>/dev/null || return 1
  { exec 8<> "${pipe}"; } 2>/dev/null || { rm -f "${pipe}"; return 1; }
  # Only for writing: a watcher that outlives a killed daemon has to notice that nobody reads any more
  { exec 7> "${pipe}"; } 2>/dev/null || { exec 8>&-; rm -f "${pipe}"; return 1; }
  rm -f "${pipe}"
  WATCHER_READY=0 WATCHER_TEXT=""
  inotifywait -m -r --format x -e modify,close_write,move,create,delete,attrib --exclude "$1" -- . >&7 2>&1 7>&- 8>&- &
  WATCHER_PID=$!
  exec 7>&-
}

stop_watcher() {
  [[ -n "${WATCHER_PID}" ]] || return 0
  kill "${WATCHER_PID}" 2>/dev/null
  WATCHER_PID="" WATCHER_READY=0
  exec 8>&-
}

# Takes what is in the pipe already: one look at the files answers all of it
drain_events() {
  local line n=0
  [[ -n "${WATCHER_PID}" ]] || return 0
  while (( n < 20000 )) && read -r -t 0 -u 8 && IFS= read -r -t 1 -u 8 line; do
    n=$(( n + 1 ))
    [[ "${line}" == "Watches established"* ]] && WATCHER_READY=1
  done
  # The kernel's queue is as long as that. It may have lost a new folder, which then is not watched.
  (( n < 16000 )) || stop_watcher
}

# wait_for_event <seconds>: 0 = something changed, 1 = nothing did
wait_for_event() {
  local line rc=0 left="$1" end=$(( SECONDS + $1 ))
  while (( left > 0 )) && IFS= read -r -t "${left}" -u 8 line; do
    case "${line}" in
      "Setting up watches"*) ;;
      "Watches established"*)
        # Nobody saw what happened until now
        WATCHER_READY=1
        return 0
        ;;
      *)
        if [[ "${line}" != x ]]; then
          (( ${#WATCHER_TEXT} < 2000 )) || WATCHER_TEXT=""
          WATCHER_TEXT="${WATCHER_TEXT}${line}"$'\n'
        fi
        if (( WATCHER_READY )); then
          drain_events
          return 0
        fi
        ;;
    esac
    left=$(( end - SECONDS ))
  done
  if ! kill -0 "${WATCHER_PID}" 2>/dev/null; then
    wait "${WATCHER_PID}" 2>/dev/null || rc=$?
    while read -r -t 0 -u 8 && IFS= read -r -t 1 -u 8 line; do WATCHER_TEXT="${WATCHER_TEXT}${line}"$'\n'; done
    stop_watcher
    watcher_failed "${rc}" "${WATCHER_TEXT}"
    return 0
  fi
  (( WATCHER_READY )) && WATCHER_ERRORS=0
  return 1
}

# read_marks: everything besides the files that a cycle of the daemon goes by, in MARKS. Without starting a process.
MARKS=""
read_marks() {
  local file text ref=""
  MARKS=""
  for file in "${GIT_DIR}/HEAD" ref "${GIT_COMMON_DIR}/config" "${GIT_DIR}/config.worktree" \
    "${REPO_ROOT}/.syncalibur" "${REPO_ROOT}/.syncalibur.env" "${REPO_ROOT}/syncalibur.env" "${GIT_DIR}/syncalibur.noshield" \
    "${FLEET_LIST_FILE}" "${CONFIG_FILE}"; do
    [[ "${file}" == ref ]] && file="${GIT_COMMON_DIR}/${ref:-HEAD}"
    text="-"
    [[ -f "${file}" ]] && { IFS= read -r -d '' text < "${file}"; } 2>/dev/null
    [[ -n "${ref}" ]] || ref="${text#ref: }" ref="${ref%$'\n'}"
    MARKS="${MARKS}|${text}"
  done
}

if (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 402 )); then
  read_clock() { printf -v CLOCK '%(%s)T' -1; }
else
  read_clock() { CLOCK="$(date +%s)"; }
fi

# wait_for_work <seconds> <marks>: 0 = a file changed, 1 = the time is up or something else has to be looked at. While
# nothing happens it starts no process: there may be a daemon for each of twenty repositories.
wait_for_work() {
  local seconds="$1" marks="$2" waited=0 step begin id=""
  read_clock
  begin="${CLOCK}"
  while (( waited < seconds )); do
    [[ ! -f "${SYNC_TRIGGER_FILE}" && ! -f "${UPD_TRIGGER_FILE}" && ! -f "${PAUSE_FILE}" ]] || return 1
    [[ ! -e "${GIT_DIR}/index.lock" && ! -e "${GIT_DIR}/MERGE_HEAD" && ! -e "${GIT_DIR}/rebase-merge" && ! -e "${GIT_DIR}/rebase-apply" ]] || return 1
    [[ ! -e "${GIT_DIR}/CHERRY_PICK_HEAD" && ! -e "${GIT_DIR}/REVERT_HEAD" && ! -e "${GIT_DIR}/BISECT_LOG" ]] || return 1
    (( ! watch_supervisor )) || kill -0 "${SYNCALIBUR_SUPERVISOR_PID}" 2>/dev/null || return 1
    # reload_if_version_changed looks every ten seconds, and an edit that is not committed yet stays newer
    if [[ "${SCRIPT_PATH}" -nt "${DAEMON_ID_FILE}" || "${GO_ENGINE_BIN}" -nt "${DAEMON_ID_FILE}" ]] && (( CLOCK - LAST_VERSION_CHECK_TS >= 10 )); then
      return 1
    fi
    [[ . -ef "${REPO_ROOT}" ]] && { IFS= read -r id < "${DAEMON_ID_FILE}"; } 2>/dev/null && [[ "${id}" == "${DAEMON_ID}" ]] || return 1
    read_marks
    [[ "${MARKS}" == "${marks}" ]] || return 1

    step=$(( seconds - waited < POLL_INTERVAL ? seconds - waited : POLL_INTERVAL ))
    wait_for_fs_change "${step}" && return 0
    waited=$(( waited + step ))
    # The computer slept, or somebody set the clock
    read_clock
    (( CLOCK >= begin && CLOCK - begin < seconds )) || return 1
  done
  return 1
}


# wait_for_fs_change [seconds]: 0 = look at the files, 1 = the time passed without an event. Events only make things
# faster: what the watcher misses is found by the daemon's own regular check.
wait_for_fs_change() {
  local timeout="${1:-${POLL_INTERVAL}}" rc=0 err_file="${GIT_DIR}/syncalibur.watch.$$" err ignored root
  [[ -f "${SYNC_TRIGGER_FILE}" || -f "${UPD_TRIGGER_FILE}" ]] && return 0
  # Below the watched folder only: the repository itself may live in a folder with one of these names
  ignored='/(.*/)?((\.git|node_modules)(/|$)|\.#|4913$|\.DS_Store$|[^/]*(~|\.sw[a-z])$)'

  case "${FS_WATCHER}" in
    inotifywait)
      if start_watcher "^\.${ignored}"; then
        wait_for_event "${timeout}"
        return $?
      fi
      # Relative to the repository, the current folder: the exclude pattern sees the path as given
      root="."
      [[ "${SCOPE}" == "." ]] || root="./${SCOPE}"
      run_with_timeout "$(( timeout + 10 ))" inotifywait -r -q -t "${timeout}" \
        -e modify,close_write,move,create,delete,attrib --exclude "^\.${ignored}" -- "${root}" > /dev/null 2> "${err_file}" || rc=$?
      # 2 = no event in time, 1 = error
      (( rc == 2 )) && rc=124
      ;;
    fswatch)
      root="$(printf '%s' "${WATCH_PATH}" | sed 's/[][\.*^$()+?{}|]/\\&/g')"
      run_with_timeout "${timeout}" fswatch -1 -r -E -e "^${root}${ignored}" "${WATCH_PATH}" > /dev/null 2> "${err_file}" || rc=$?
      ;;
    *)
      nap "${timeout}"
      return 0
      ;;
  esac
  err="$(cat "${err_file}" 2>/dev/null)"
  rm -f "${err_file}" 2>/dev/null || true
  case "${rc}" in
    0) WATCHER_ERRORS=0; return 0 ;;
    124) WATCHER_ERRORS=0; return 1 ;;
  esac
  watcher_failed "${rc}" "${err}"
  return 0
}

# ==============================================================================
# Logging & Repository Commit/Push Helpers (Go Engine Semantic Commits)
# ==============================================================================

log() {
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  # stderr first: the folder may be gone
  printf '%s\n' "${line}" 2>/dev/null >> "${LOG_FILE}"
  if [[ "${SYNCALIBUR_BACKGROUND:-0}" != "1" ]]; then
    if [[ -t 1 ]]; then
      format_log_line "${line}"
    else
      printf '%s\n' "${line}"
    fi
  fi
}

LAST_NOTICE=""
notice() {
  [[ "$*" == "${LAST_NOTICE}" ]] && return 0
  LAST_NOTICE="$*"
  log "$@"
}

# warn_blocked <file>: "path NUL reason NUL" records of everything blocked right now; logs each file once while it stays blocked
warn_blocked() {
  local path reason now="" new=0
  while IFS= read -r -d '' path && IFS= read -r -d '' reason; do
    now="${now}"$'\002'"${path}"
    [[ "${WARNED_PATHS}"$'\002' == *$'\002'"${path}"$'\002'* ]] && continue
    new=$(( new + 1 ))
    (( new <= 20 )) && log "▲ Not committing '$(printable "${path}")': ${reason}. Add it to .gitignore to silence this warning."
  done < "$1"
  (( new > 20 )) && log "▲ Not committing $(( new - 20 )) more file(s) for reasons like these; 'syncalibur status' lists them."
  WARNED_PATHS="${now}"
}

trim_log() {
  local max_bytes=$(( LOG_MAX_KB * 1024 )) size tmp
  [[ -f "${LOG_FILE}" ]] || return 0
  size="$(file_size_bytes "${LOG_FILE}")"
  (( size > max_bytes )) || return 0
  tmp="$(mktemp "${TMPDIR:-/tmp}/syncalibur-log.XXXXXX")" || return 0
  if tail -c "$(( max_bytes / 2 ))" "${LOG_FILE}" | tail -n +2 > "${tmp}"; then
    cat "${tmp}" > "${LOG_FILE}"
  fi
  rm -f "${tmp}"
}

# printable <name>: a file name as one harmless line
printable() { printf '%s' "$1" | LC_ALL=C tr '\000-\037\177' '?'; }

# git_subcommand <argv...>: which git command a process runs ("" if unclear)
git_subcommand() {
  local word seen=0 skip=0
  for word in "$@"; do
    if (( ! seen )); then
      case "${word##*/}" in
        git) seen=1 ;;
        git-*) printf '%s\n' "${word##*/git-}"; return 0 ;;
      esac
      continue
    fi
    if (( skip )); then skip=0; continue; fi
    case "${word}" in
      -C | -c | --git-dir | --work-tree | --namespace | --config-env) skip=1 ;;
      -*) ;;
      *) printf '%s\n' "${word}"; return 0 ;;
    esac
  done
}

# git_process_matters <cwd> <subcommand> <roots...>: could this git process hold a lock in one of the roots?
git_process_matters() {
  local cwd="$1" root
  case "$2" in
    # Readers, often left open for hours in a pager or by an editor plugin
    log | show | diff | blame | annotate | grep | shortlog | whatchanged | cat-file | ls-files | ls-tree | rev-list | help \
      | daemon | fsmonitor--daemon | credential-cache--daemon | upload-pack | http-backend | instaweb) return 1 ;;
  esac
  shift 2
  for root in "$@"; do
    [[ "${cwd}" == "${root}" || "${cwd}" == "${root}/"* ]] && return 0
  done
  return 1
}

# Is a git command that may hold a lock working in this repository? 'git commit -a' closes index.lock while the editor
# is open, so looking for a process that has the file open is not enough.
git_process_in_repo() {
  local dir pid="" comm cwd word
  local -a roots=("${REPO_ROOT}" "${GIT_DIR}" "${GIT_COMMON_DIR:-${GIT_DIR}}") argv=()

  case "${OS_KERNEL:-}" in
    MINGW* | MSYS* | CYGWIN*)
      # No way to ask for its directory: any running git counts
      ps -W 2>/dev/null | grep -qiE '[\\/]git\.exe'
      return $?
      ;;
  esac

  while IFS= read -r dir; do
    [[ "${dir}" == "worktree "* ]] && roots+=("${dir#worktree }")
  done < <(git -C "${REPO_ROOT}" worktree list --porcelain 2>/dev/null)

  if [[ -r /proc/self/comm ]]; then
    for dir in /proc/[0-9]*; do
      { IFS= read -r comm < "${dir}/comm"; } 2>/dev/null || continue
      [[ "${comm}" == git || "${comm}" == git-* ]] || continue
      cwd="$(readlink "${dir}/cwd" 2>/dev/null)" || continue
      argv=()
      { while IFS= read -r -d '' word; do argv+=("${word}"); done < "${dir}/cmdline"; } 2>/dev/null
      git_process_matters "${cwd}" "$(git_subcommand ${argv[@]+"${argv[@]}"})" ${roots[@]+"${roots[@]}"} && return 0
    done
  elif command -v lsof >/dev/null 2>&1; then
    while IFS= read -r word; do
      case "${word}" in
        p*) pid="${word#p}" ;;
        n*)
          read -r -a argv <<< "$(ps -o args= -p "${pid}" 2>/dev/null)"
          git_process_matters "${word#n}" "$(git_subcommand ${argv[@]+"${argv[@]}"})" ${roots[@]+"${roots[@]}"} && return 0
          ;;
      esac
    done < <(lsof -a -c git -d cwd -Fpn 2>/dev/null)
  fi
  return 1
}

is_lock_held_by_process() {
  local lock_file="$1" fd real_lock
  [[ -e "${lock_file}" ]] || return 1
  git_process_in_repo && return 0
  # Not fuser on macOS: it exits 0 there even when nobody has the file open
  if [[ "${OS_KERNEL:-}" != Darwin* ]] && command -v fuser >/dev/null 2>&1; then
    fuser "${lock_file}" >/dev/null 2>&1
    return $?
  fi
  if command -v lsof >/dev/null 2>&1; then
    lsof -t "${lock_file}" >/dev/null 2>&1
    return $?
  fi
  if [[ -d "/proc/self/fd" ]]; then
    real_lock="$(resolve_path "${lock_file}")"
    for fd in /proc/[0-9]*/fd/*; do
      [[ "$(readlink "${fd}" 2>/dev/null)" == "${real_lock}" ]] && return 0
    done
    return 1
  fi
  # If no inspection tool exists on this platform, assume lock is held (do not delete)
  return 0
}

# heal_stale_index_lock [lock file]: removes a lock left behind by a git process that died (power loss, kill -9).
# Ten minutes, because a commit message editor or a hook can keep a lock for a while.
heal_stale_index_lock() {
  local lock="${1:-${GIT_DIR}/index.lock}" mtime age
  [[ -e "${lock}" ]] || return 0
  mtime="$(file_mtime_epoch "${lock}")"
  # 0 = the lock is already gone: a live git just finished, and the next lock belongs to someone else
  (( mtime > 0 )) || return 0
  age=$(( $(date +%s) - mtime ))
  (( age > 600 )) || return 0
  is_lock_held_by_process "${lock}" && return 0
  # Looking for its owner took a moment: the file may be a new, live lock by now
  [[ "$(file_mtime_epoch "${lock}")" == "${mtime}" ]] || return 0
  rm -f "${lock:?}" 2>/dev/null || return 0
  log "▲ Removed the stale lock '${lock}' (${age}s old, no git process is using this repository)."
}

# A leftover HEAD.lock or ref lock stops every commit or fetch the same way
heal_stale_ref_locks() {
  local dir lock nullglob_state
  local -a locks=()
  nullglob_state="$(shopt -p nullglob || true)"
  shopt -s nullglob
  for dir in "${GIT_DIR}" "${GIT_COMMON_DIR:-${GIT_DIR}}"; do
    locks+=("${dir}/HEAD.lock" "${dir}/packed-refs.lock"
      "${dir}/refs/"*.lock "${dir}/refs/"*/*.lock "${dir}/refs/"*/*/*.lock "${dir}/refs/"*/*/*/*.lock "${dir}/refs/"*/*/*/*/*.lock)
    [[ "${GIT_COMMON_DIR:-${GIT_DIR}}" == "${GIT_DIR}" ]] && break
  done
  eval "${nullglob_state}"
  for lock in "${locks[@]}"; do
    [[ -e "${lock}" ]] && heal_stale_index_lock "${lock}"
  done
  return 0
}

# Does this git output say that another git process holds a lock?
is_lock_error() {
  [[ "$1" == *"index.lock"* || "$1" == *"HEAD.lock"* || "$1" == *"packed-refs.lock"* || "$1" == *"Another git process"* ]] && return 0
  [[ "$1" =~ /refs/[^[:space:]]*\.lock ]]
}

run_git_with_backoff() {
  local max_attempts=5 delay=1 attempt=1 rc err_msg err_file
  err_file="$(mktemp "${TMPDIR:-/tmp}/syncalibur-git-err.XXXXXX" 2>/dev/null)" || err_file="${GIT_DIR}/syncalibur.git-err.$$"
  while true; do
    rc=0
    "$@" 2>"${err_file}" || rc=$?
    err_msg="$(cat "${err_file}" 2>/dev/null)"
    if (( rc == 0 || attempt >= max_attempts )) || ! is_lock_error "${err_msg}"; then
      rm -f "${err_file:?}"
      (( rc == 0 )) && return 0
      printf '%s\n' "${err_msg}" >&2
      return 1
    fi
    heal_stale_index_lock
    heal_stale_ref_locks
    sleep "${delay}"
    delay=$(( delay * 2 ))
    attempt=$(( attempt + 1 ))
  done
}

# merge_config <base> <ours> <theirs>: prints a three-way merge of Syncalibur config files, key by key. Comments, order
# and every key survive. If both sides changed the same key, theirs wins, except that MODE=manual beats any other mode.
merge_config() {
  local union
  # All lines of both sides in one text; duplicate keys in it are settled below
  union="$(git merge-file -p --union "$2" "$1" "$3" 2>/dev/null)" || return 1
  printf '%s\n' "${union}" | CFG_BASE="$1" CFG_OURS="$2" CFG_THEIRS="$3" awk '
    function key_of(line) {
      sub(/\r$/, "", line)
      if (line !~ /^[ \t]*(export[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*=/) return ""
      sub(/^[ \t]*(export[ \t]+)?/, "", line)
      sub(/[ \t]*=.*/, "", line)
      sub(/^SYNCALIBUR_/, "", line)
      return line
    }
    function value_of(line) {
      sub(/\r$/, "", line)
      sub(/^[^=]*=[ \t]*/, "", line)
      sub(/[ \t]+$/, "", line)
      return "=" line
    }
    function load(file, lines,    line, k) {
      while ((getline line < file) > 0) {
        k = key_of(line)
        if (k != "") lines[k] = line
      }
      close(file)
    }
    function settle(k,    b, o, t) {
      b = (k in base) ? value_of(base[k]) : ""
      o = (k in ours) ? value_of(ours[k]) : ""
      t = (k in theirs) ? value_of(theirs[k]) : ""
      if (o == t || t == b) return o == "" ? "" : ours[k]
      if (o == b) return t == "" ? "" : theirs[k]
      if (t == "" || (k == "MODE" && o ~ /^=["\047]?manual/)) return ours[k]
      return theirs[k]
    }
    BEGIN { load(ENVIRON["CFG_BASE"], base); load(ENVIRON["CFG_OURS"], ours); load(ENVIRON["CFG_THEIRS"], theirs) }
    {
      k = key_of($0)
      if (k == "") { print; next }
      if (k in settled) next
      settled[k] = 1
      line = settle(k)
      if (line != "") print line
    }
  '
}

# auto_resolve_config_conflicts [repo] [force]: finishes a merge or rebase that conflicts only in Syncalibur's own config
# files. Without 'force' only one that Syncalibur itself started: a merge the user is working on is theirs to finish.
# Returns 0 only when the merge or rebase is really over.
auto_resolve_config_conflicts() {
  local target_repo="${1:-${REPO_ROOT}}" force="${2:-}" g_dir work file stage round ok
  local -a files=()
  [[ -d "${target_repo}" ]] || return 1
  g_dir="$(git_dir_of "${target_repo}")"
  [[ -n "${force}" || -e "${g_dir}/syncalibur.merging" ]] || return 1

  # A rebase can stop once per replayed commit
  for (( round = 0; round < 100; round++ )); do
    files=()
    while IFS= read -r -d '' file; do
      case "${file}" in
        .syncalibur | .syncalibur.env | syncalibur.env) files+=("${file}") ;;
        *) return 1 ;; # Contains code/docs conflict, cannot auto-resolve
      esac
    done < <(git -C "${target_repo}" diff --name-only -z --diff-filter=U 2>/dev/null)
    (( ${#files[@]} > 0 )) || return 1

    work="$(mktemp -d "${TMPDIR:-/tmp}/syncalibur-cfg.XXXXXX")" || return 1
    ok=1
    for file in "${files[@]}"; do
      for stage in 1 2 3; do
        git -C "${target_repo}" show ":${stage}:${file}" > "${work}/${stage}" 2>/dev/null || : > "${work}/${stage}"
      done
      # Deleted on one side, changed on the other: keep the settings
      git -C "${target_repo}" cat-file -e ":2:${file}" 2>/dev/null || cp "${work}/3" "${work}/2"
      git -C "${target_repo}" cat-file -e ":3:${file}" 2>/dev/null || cp "${work}/2" "${work}/3"
      merge_config "${work}/1" "${work}/2" "${work}/3" > "${work}/merged" &&
        cat "${work}/merged" > "${target_repo}/${file}" &&
        git -C "${target_repo}" add -f -- "${file}" 2>/dev/null || ok=0
    done
    rm -rf "${work:?}"
    (( ok )) || return 1

    if [[ -f "${g_dir}/MERGE_HEAD" ]]; then
      git -C "${target_repo}" commit -m "chore(sync): auto-resolve configuration conflict" >/dev/null 2>&1 < /dev/null || return 1
    elif [[ -d "${g_dir}/rebase-merge" || -d "${g_dir}/rebase-apply" ]]; then
      GIT_EDITOR=true git -C "${target_repo}" rebase --continue >/dev/null 2>&1 < /dev/null || true
    fi
    if [[ ! -f "${g_dir}/MERGE_HEAD" && ! -d "${g_dir}/rebase-merge" && ! -d "${g_dir}/rebase-apply" ]]; then
      rm -f "${g_dir:?}/syncalibur.push_state" "${g_dir:?}/syncalibur.failure" 2>/dev/null || true
      log "✓ Merged both sides' settings in ${files[*]}."
      return 0
    fi
  done
  return 1
}

assert_git_operable() {
  local repo_dir="${1:-${REPO_ROOT}}" busy
  if ! git -C "${repo_dir}" rev-parse --git-dir >/dev/null 2>&1; then
    echo -e "${C_RED}✕ Not a git repository: '${repo_dir}'${C_RESET}" >&2
    return 1
  fi
  # Before the branch check: HEAD is detached during a rebase, and 'go back to a branch' would be the wrong advice
  if busy="$(repo_busy)"; then
    case "${busy}" in
      MERGE_HEAD | rebase-merge | rebase-apply)
        echo -e "${C_AMBER}▲ Git ${busy} in progress in '$(basename "${repo_dir}")'.${C_RESET}" >&2
        echo -e "  ${C_CYAN}• To cancel: run 'syncalibur abort'${C_RESET}" >&2
        echo -e "  ${C_CYAN}• To resolve: run 'syncalibur resolve' (or 'syncalibur resolve --ours' / '--theirs')${C_RESET}" >&2
        ;;
      *.lock)
        echo -e "${C_AMBER}▲ Another git command is running in '$(basename "${repo_dir}")' (${busy}). Try again when it is done.${C_RESET}" >&2
        ;;
      *)
        echo -e "${C_AMBER}▲ A git operation is unfinished in '$(basename "${repo_dir}")' (${busy}). Finish or abort it with git first.${C_RESET}" >&2
        ;;
    esac
    return 1
  fi
  if ! git -C "${repo_dir}" symbolic-ref -q HEAD >/dev/null 2>&1; then
    echo -e "${C_RED}✕ No branch is checked out in '${repo_dir}' (detached HEAD): commits made now could get lost.${C_RESET}" >&2
    echo -e "  ${C_CYAN}• Go back to a branch ('git checkout main'), or make one here ('git checkout -b my-branch')${C_RESET}" >&2
    return 1
  fi
  return 0
}

# While a git operation is unfinished in this repository, prints what is in the way and returns 0
repo_busy() {
  local marker nullglob_state common="${GIT_COMMON_DIR:-${GIT_DIR}}"
  heal_stale_index_lock
  heal_stale_ref_locks

  # Orphaned AUTO_MERGE left behind by git pull/rebase when nothing is in progress any more
  if [[ -f "${GIT_DIR}/AUTO_MERGE" && ! -e "${GIT_DIR}/MERGE_HEAD" && ! -e "${GIT_DIR}/CHERRY_PICK_HEAD" &&
    ! -e "${GIT_DIR}/REVERT_HEAD" && ! -d "${GIT_DIR}/rebase-merge" && ! -d "${GIT_DIR}/rebase-apply" ]]; then
    rm -f "${GIT_DIR:?}/AUTO_MERGE" 2>/dev/null || true
  fi

  # A merge of ours that conflicts only in Syncalibur's config files
  if [[ -e "${GIT_DIR}/syncalibur.merging" ]]; then
    auto_resolve_config_conflicts "${REPO_ROOT}" >/dev/null 2>&1 || true
  fi

  local -a markers=(
    "${GIT_DIR}/index.lock"
    "${GIT_DIR}/HEAD.lock"
    "${GIT_DIR}/MERGE_HEAD"
    "${GIT_DIR}/CHERRY_PICK_HEAD"
    "${GIT_DIR}/REVERT_HEAD"
    "${GIT_DIR}/BISECT_LOG"
    "${GIT_DIR}/BISECT_START"
    "${GIT_DIR}/rebase-merge"
    "${GIT_DIR}/rebase-apply"
    "${GIT_DIR}/sequencer"
    "${GIT_DIR}/AUTO_MERGE"
  )
  nullglob_state="$(shopt -p nullglob || true)"
  shopt -s nullglob
  markers+=("${common}/refs/heads/"*.lock "${common}/refs/heads/"*/*.lock "${common}/refs/heads/"*/*/*.lock)
  eval "${nullglob_state}"

  for marker in "${markers[@]}"; do
    if [[ -e "${marker}" ]]; then
      basename "${marker}"
      return 0
    fi
  done
  return 1
}

unpushed_count() {
  local remote="$1" branch="$2" target_repo="${3:-.}" base
  for base in "${remote}/${branch}" "origin/${branch}" "${remote}/HEAD" "origin/main" "origin/master"; do
    if git -C "${target_repo}" rev-parse -q --verify "refs/remotes/${base}" >/dev/null 2>&1; then
      git -C "${target_repo}" rev-list --count "refs/remotes/${base}..HEAD" 2>/dev/null || echo 0
      return 0
    fi
  done
  git -C "${target_repo}" rev-list --count HEAD 2>/dev/null || echo 0
}

has_changes_in_scope() {
  [[ -n "$(git --literal-pathspecs status --porcelain -uall -- "${SCOPE}" 2>/dev/null)" ]] && return 0
  # Nothing changed also means that nothing is held back any more: the file was deleted, restored or ignored
  end_holds
  return 1
}

# stat_paths: reads NUL-separated paths, prints size and modification time of each, from one process
stat_paths() {
  local path
  while IFS= read -r -d '' path; do
    printf './%s\0' "${path}"
  done | if [[ "${STAT_FLAVOR}" == "gnu" ]]; then
    xargs -0 stat -c '%s %y %n' -- 2>/dev/null
  else
    xargs -0 stat -f '%z %Fm %N' -- 2>/dev/null
  fi
}

# A fingerprint of everything that is not committed yet. It holds size and time of each file, because its status line
# stays the same while a file is still being written and when it is edited again.
snapshot() {
  {
    are_shields_disabled && echo "shields off" # held files may go once they are switched off
    git --literal-pathspecs status --porcelain -z -uall -- "${SCOPE}" 2>/dev/null
    changed_paths | stat_paths
  } | git hash-object --stdin
}


NEVER_QUIET=0
wait_for_quiet() {
  local previous current waited=0
  NEVER_QUIET=0
  previous="$(snapshot)"
  while (( waited < MAX_DEBOUNCE )); do
    nap "${DEBOUNCE_WAIT}"
    waited=$(( waited + DEBOUNCE_WAIT ))
    current="$(snapshot)"
    [[ "${current}" == "${previous}" ]] && return 0
    previous="${current}"
  done
  NEVER_QUIET=1
  log "▲ Files still changing after ${MAX_DEBOUNCE}s; committing anyway."
}

changed_paths() {
  local entry xy
  while IFS= read -r -d '' entry; do
    xy="${entry:0:2}"
    if [[ "${xy}" == R* || "${xy}" == C* ]]; then
      IFS= read -r -d '' _
    fi
    [[ "${xy}" == *D* ]] && continue
    printf '%s\0' "${entry:3}"
  done < <(git --literal-pathspecs status --porcelain -z -uall -- "${SCOPE}" 2>/dev/null)
}

# looks_sensitive <name> <pattern>, for one name in a path. A pattern without wildcards also counts as part of a name:
# '.env' means prod.env too, and 'credentials.json' gcp-credentials.json, but not a document about it.
looks_sensitive() {
  # shellcheck disable=SC2053
  [[ "$1" == $2 ]] && return 0
  [[ "$2" == *[*?[/]* || "$1" != *"$2"* ]] && return 1
  case "$1" in *.md | *.markdown | *.rst) return 1 ;; esac
  # Angular's app.environment.ts
  [[ "$2" != ".env" || "$1" != *.environment*.[jt]s ]]
}

# matches_sensitive <path> <pattern>: the same for a path. A plain word that somebody added to SENSITIVE_PATTERNS, like
# 'private', counts anywhere in it.
matches_sensitive() {
  # shellcheck disable=SC2053
  looks_sensitive "${1##*/}" "$2" || [[ "$1" == $2 ]] && return 0
  case "$2" in
    */*) [[ "$1" == ${2%/}/* || "$1" == *"$2"* ]] ;;
    *[*?[]*) return 1 ;;
    *) [[ " ${DEFAULT_SENSITIVE_PATTERNS} " != *" $2 "* && "$1" == *"$2"* ]] ;;
  esac
}

# blocked_by_name <path>: sets BLOCK_REASON if the name alone keeps a file out of git: its own, or that of a folder
# above it for sensitive ones.
BLOCK_REASON=""
blocked_by_name() {
  local path="$1" name="${1##*/}" pattern
  BLOCK_REASON=""
  if [[ "${name}" == "syncalibur.env" || "${name}" == "repos.list" ]]; then
    BLOCK_REASON="personal Syncalibur config file (gitignored)"
    return 0
  fi
  if (( ${#SENSITIVE_PATTERNS[@]} > 0 )) && ! are_shields_disabled; then
    case "${name}" in
      *.example | *.sample | *.template | *.dist | *.default | *.skel) ;;
      *)
        for pattern in "${SENSITIVE_PATTERNS[@]}"; do
          # Most don't match, and calling a function for each file and pattern takes seconds with thousands of files
          # shellcheck disable=SC2053
          [[ "${name}" == ${pattern} || "${path}" == ${pattern} || "${path}" == *"${pattern}"* ||
            ( "${pattern}" == */* && "${path}" == ${pattern%/}/* ) ]] || continue
          matches_sensitive "${path}" "${pattern}" || continue
          # The texts of a login page, not Composer's or a CLI's saved login
          [[ "${pattern}" == auth.json && "${name}" == *auth.json && "/${path}" =~ /(locales?|i18n|langs?|languages|translations|messages)/ ]] && continue
          BLOCK_REASON="looks sensitive (matches '${pattern}')"
          return 0
        done
        if [[ "${path}" == */* ]] && in_sensitive_folder "${path%/*}"; then
          BLOCK_REASON="is in a folder that looks sensitive (matches '${SENSITIVE_FOLDER_PATTERN}')"
          return 0
        fi
        ;;
    esac
  fi
  if (( ${#BINARY_PATTERNS[@]} > 0 )); then
    for pattern in "${BINARY_PATTERNS[@]}"; do
      # shellcheck disable=SC2053
      if [[ "${name}" == ${pattern} || "${path}" == ${pattern} ]]; then
        BLOCK_REASON="binary/archive file (matches '${pattern}')"
        return 0
      fi
    done
  fi
  return 1
}

# in_sensitive_folder <folder>: files come sorted, so the answer for the last folder is usually the one for the next file
SENSITIVE_FOLDER="" SENSITIVE_FOLDER_PATTERN=""
in_sensitive_folder() {
  local rest="$1/" segment pattern
  if [[ "$1" != "${SENSITIVE_FOLDER}" ]]; then
    SENSITIVE_FOLDER="$1" SENSITIVE_FOLDER_PATTERN=""
    while [[ -n "${rest}" && -z "${SENSITIVE_FOLDER_PATTERN}" ]]; do
      segment="${rest%%/*}"
      rest="${rest#*/}"
      for pattern in "${SENSITIVE_PATTERNS[@]}"; do
        # shellcheck disable=SC2053
        [[ "${segment}" == ${pattern} || "${segment}" == *"${pattern}"* ]] && looks_sensitive "${segment}" "${pattern}" && { SENSITIVE_FOLDER_PATTERN="${pattern}"; break; }
      done
    done
  fi
  [[ -n "${SENSITIVE_FOLDER_PATTERN}" ]]
}

# Null bytes near the start of stdin? UTF-16 text has them too, and says so with its first two bytes.
stdin_is_binary() {
  local LC_ALL=C head_bytes=""
  IFS= read -r -d '' -n 8000 head_bytes || return 1
  (( ${#head_bytes} < 8000 )) || return 1
  [[ "${head_bytes}" != $'\xff\xfe'* && "${head_bytes}" != $'\xfe\xff'* ]]
}

too_large_reason() {
  printf 'too large (%s MiB > %s MiB limit)' "$(( ($1 + 1048575) / 1048576 ))" "${MAX_FILE_SIZE_MB}"
}

NULL_BYTES_REASON="binary file (contains null bytes; SYNCALIBUR_SYNC_BINARY=\"true\" syncs these)"

block_reason() {
  local path="$1" size
  if blocked_by_name "${path}"; then
    echo "${BLOCK_REASON}"
    return 0
  fi
  [[ -f "${path}" && ! -L "${path}" ]] || return 1
  if [[ "${SYNC_BINARY}" != "true" ]] && { stdin_is_binary < "${path}"; } 2>/dev/null; then
    echo "${NULL_BYTES_REASON}"
    return 0
  fi
  if (( MAX_FILE_BYTES > 0 )); then
    size="$(file_size_bytes "${path}")"
    if (( size > MAX_FILE_BYTES )); then
      too_large_reason "${size}"
      echo
      return 0
    fi
  fi
  return 1
}

# list_blocked <file with NUL-separated paths> <scratch file>: block_reason for many files of the working tree, with a
# fixed number of processes. Prints "path NUL reason NUL" for each blocked one.
list_blocked() {
  local path
  while IFS= read -r -d '' path; do
    if blocked_by_name "${path}"; then
      printf '%s\0%s\0' "${path}" "${BLOCK_REASON}"
    elif [[ "${path}" == */ ]]; then # git lists a folder only when it is a repository of its own
      is_submodule_path "${path%/}" || printf '%s\0%s\0' "${path}" "${NESTED_REPO_REASON}"
    elif [[ -f "${path}" && ! -L "${path}" ]]; then
      printf './%s\0' "${path}" >&3
    fi
  done < "$1" 3> "$2"
  [[ -s "$2" ]] || return 0

  if (( MAX_FILE_BYTES > 0 )); then
    # shellcheck disable=SC2016
    xargs -0 sh -c 'max="$1"; shift; exec find "$@" -maxdepth 0 -type f -size "+${max}c" -print0' sh "${MAX_FILE_BYTES}" < "$2" 2>/dev/null |
      while IFS= read -r -d '' path; do
        printf '%s\0%s\0' "${path#./}" "$(too_large_reason "$(file_size_bytes "${path}")")"
      done
  fi

  [[ "${SYNC_BINARY}" == "true" ]] && return 0
  # grep only narrows it down (it looks at more than the first 8000 bytes, and lists empty files).
  # Probe with a file containing a NUL byte: BSD grep -IL skips binary files instead of listing them.
  local grep_ok=0
  if printf 'a\n\0b' > "$2.probe" 2>/dev/null \
    && [[ "$(LC_ALL=C grep -IL --null '' "$2.probe" 2>/dev/null | tr '\0' '!')" == "$2.probe!" ]]; then
    grep_ok=1
  fi
  rm -f "$2.probe"
  if (( grep_ok )); then
    LC_ALL=C xargs -0 grep -IL --null '' < "$2" 2>/dev/null
  else
    cat "$2"
  fi | while IFS= read -r -d '' path; do
    { stdin_is_binary < "${path}"; } 2>/dev/null && printf '%s\0%s\0' "${path#./}" "${NULL_BYTES_REASON}"
  done
  return 0
}

record_timeline_checkpoint() {
  local head_sha epoch_ts ref_name
  head_sha="$(git rev-parse -q --verify HEAD 2>/dev/null)" || return 0
  local raw_ts
  raw_ts="$(date +%s%N 2>/dev/null || echo "")"
  if [[ "${raw_ts}" =~ ^[0-9]{10,}$ ]]; then
    epoch_ts="${raw_ts}"
  else
    epoch_ts="$(date +%s)-${RANDOM}"
  fi
  ref_name="refs/syncalibur/timeline/${epoch_ts}"
  git update-ref "${ref_name}" "${head_sha}" 2>/dev/null || true

  # Prune timeline checkpoints: keep newest 50
  local all_refs=()
  while IFS= read -r r; do
    [[ -n "${r}" ]] && all_refs+=("${r}")
  done < <(git for-each-ref --sort=-creatordate --format='%(refname)' 'refs/syncalibur/timeline/*' 2>/dev/null)

  if (( ${#all_refs[@]} > 50 )); then
    local old_ref
    for old_ref in "${all_refs[@]:50}"; do
      git update-ref -d "${old_ref}" 2>/dev/null || true
    done
  fi
}

# Globals that commit_changes leaves for its callers:
#   QUARANTINED    secret files held back
#   HELD           half-written files and files with conflict markers held back
#   SKIPPED_PATHS  all of these plus the blocked ones (size, type, name), each between \002 characters
QUARANTINED=()
HELD=()
SKIPPED_PATHS=""
HOLDS_KNOWN=0     # 1 once this process has looked for itself
ANNOUNCED_HOLD="" # the hold that is already logged, so that an unchanged one stays quiet
WARNED_PATHS=""
COMMIT_PROBLEM="" COMMIT_PROBLEM_TS=0

hold_state() {
  if (( ${#QUARANTINED[@]} > 0 )); then echo "BLOCKED_SHIELD"; else echo "BLOCKED_SYNTAX"; fi
}

# "2 file(s) held back, the rest syncs: a.conf, b.py"
hold_details() {
  local f names="" n=0 total=$(( ${#QUARANTINED[@]} + ${#HELD[@]} ))
  for f in ${QUARANTINED[@]+"${QUARANTINED[@]}"} ${HELD[@]+"${HELD[@]}"}; do
    n=$(( n + 1 ))
    (( n > 3 )) && break
    names="${names:+${names}, }$(printable "${f}")"
  done
  (( total > 3 )) && names="${names} (+$(( total - 3 )) more)"
  printf '%s file(s) held back, the rest syncs: %s\n' "${total}" "${names}"
}

# Nothing is held back any more: take back the state and the report that say so
end_holds() {
  local state="" stage=""
  QUARANTINED=()
  HELD=()
  ANNOUNCED_HOLD=""
  if [[ -f "${PUSH_STATE_FILE}" ]]; then
    IFS='|' read -r state _ < "${PUSH_STATE_FILE}" || true
    case "${state}" in BLOCKED_SHIELD | BLOCKED_SYNTAX) rm -f "${PUSH_STATE_FILE:?}" ;; esac
  fi
  if [[ -f "${FAIL_REPORT_FILE}" ]]; then
    { IFS= read -r _; IFS= read -r stage; } < "${FAIL_REPORT_FILE}" || true
    case "${stage}" in "SECRET SHIELD"* | "SYNTAX HOLD"* | "SCAN UNAVAILABLE"*) clear_sync_failure ;; esac
  fi
  return 0
}

# announce_holds <scan output>: log, state file and alert, once per change of what is held back
announce_holds() {
  local f key detail state details previous=""
  if (( ${#QUARANTINED[@]} + ${#HELD[@]} == 0 )); then
    end_holds
    return 0
  fi
  key="$(printf '%s\002' ${QUARANTINED[@]+"${QUARANTINED[@]}"} "|" ${HELD[@]+"${HELD[@]}"})"
  [[ "${key}" == "${ANNOUNCED_HOLD}" ]] && return 0
  ANNOUNCED_HOLD="${key}"

  for f in ${QUARANTINED[@]+"${QUARANTINED[@]}"}; do
    f="$(printable "${f}")"
    detail="credential detected"
    grep -qsF -- "${f}: could not be scanned" "$1" && detail="it cannot be read, so it could not be scanned"
    log "⛨ [SECRET SHIELD] Quarantined '${f}' (${detail}; excluded from commit, other files keep syncing)"
  done
  for f in ${HELD[@]+"${HELD[@]}"}; do
    f="$(printable "${f}")"
    detail="$(LC_ALL=C sed $'s/\x1b\\[[0-9;]*m//g' "$1" 2>/dev/null | grep -F -m 1 -- "${f}:")"
    detail="${detail#*"${f}:"}"
    [[ "${detail}" != [0-9]* ]] || detail="line ${detail}"
    log "▲ [SYNTAX HOLD] '${f}' looks unfinished${detail:+ (${detail# })}; holding it back, other files keep syncing"
  done

  state="$(hold_state)"
  details="$(hold_details)"
  [[ -f "${PUSH_STATE_FILE}" ]] && IFS= read -r previous < "${PUSH_STATE_FILE}"
  record_push_state "${state}" "${details}"
  # Same hold as before a restart, or as the daemon already reported
  [[ "${previous%%|*}" == "${state}" && "${previous}" == *"|${details}" && -f "${FAIL_REPORT_FILE}" ]] && return 0
  if [[ "${state}" == "BLOCKED_SHIELD" ]]; then
    trigger_failure_alert "SECRET SHIELD (FILE QUARANTINED)" "Detected credentials: ${details}" "${details}"
  else
    trigger_failure_alert "SYNTAX HOLD (FILE HELD BACK)" "Incomplete syntax or conflict markers: ${details}" "${details}"
  fi
}

# hold_everything <why> [output]: the scan did not run, so nothing at all may be committed
hold_everything() {
  local why="$1" output="${2:-}"
  [[ "${ANNOUNCED_HOLD}" == "all:${why}" ]] && return 0
  ANNOUNCED_HOLD="all:${why}"
  log "⛨ [SECRET SHIELD] Nothing is committed: ${why}"
  record_push_state "BLOCKED_SHIELD" "nothing is committed: ${why}"
  trigger_failure_alert "SCAN UNAVAILABLE" "Nothing is committed: ${why}" "${output:-${why}}"
}

# commit_problem <stage> <reason> <output> [key]: a failed git add or git commit. The same problem again is only reported
# after the alert cooldown.
commit_problem() {
  local stage="$1" reason="$2" output="$3" key="$1|${4:-$2}|$3" now
  now="$(date +%s)"
  [[ "${key}" == "${COMMIT_PROBLEM}" ]] && (( now - COMMIT_PROBLEM_TS < ALERT_COOLDOWN )) && return 0
  COMMIT_PROBLEM="${key}" COMMIT_PROBLEM_TS="${now}"
  output="$(mask_sensitive_text "${output}")"
  log "✕ ${reason}"
  [[ -n "${output}" ]] && log "  $(tail -n 5 <<< "${output}" | tr '\n' ' ')"
  trigger_failure_alert "${stage}" "${reason}" "${output}"
}

# in_list <item> <items...>
in_list() {
  local item="$1" other
  shift
  for other in "$@"; do
    [[ "${other}" == "${item}" ]] && return 0
  done
  return 1
}

# Only one commit_changes at a time per repository ('save' in a terminal next to the daemon). The directory is both the
# lock and the place for its scratch files. 1 = somebody else keeps it, 2 = it can't be written.
lock_commits() {
  local dir="$1" max="${2:-300}" waited=0 owner start age stale
  until mkdir "${dir}" 2>/dev/null; do
    if [[ -d "${dir}" ]]; then
      owner="" start="" stale=0
      [[ -f "${dir}/pid" ]] && IFS='|' read -r owner start < "${dir}/pid"
      age=$(( $(date +%s) - $(file_mtime_epoch "${dir}") ))
      if [[ -z "${owner}" ]]; then
        # Its owner is just starting, or was killed right there
        (( age > 60 )) && stale=1
      elif [[ "${owner}" == "$$" ]] || (( age > COMMIT_TIMEOUT + 3600 )); then
        # Our own number: left by an earlier process, which is common in containers
        stale=1
      elif ! kill -0 "${owner}" 2>/dev/null && ! ps -p "${owner}" >/dev/null 2>&1; then
        stale=1
      elif [[ -n "${start}" && "$(process_start_id "${owner}")" != "${start}" ]]; then
        stale=1
      fi
      if (( stale )) && mv "${dir}" "${dir}.stale.$$" 2>/dev/null; then
        rm -rf "${dir:?}.stale.$$"
        continue
      fi
      (( stale && waited >= 5 )) && [[ ! -w "${dir%/*}" ]] && return 2
      (( waited >= max )) && return 1
    else
      # Not there and still impossible to make. Not at once: its owner may have removed it this very moment
      (( waited >= 5 )) && return 2
    fi
    waited=$(( waited + 1 ))
    sleep 0.2
  done
  if ! printf '%s|%s\n' "$$" "$(process_start_id "$$")" 2>/dev/null > "${dir}/pid"; then
    rm -rf "${dir:?}"
    return 2
  fi
}

# git_commit <index file> <message> <output file>: 'git commit' of exactly that index. A hook or signing prompt that waits
# for input gets none, and is stopped after COMMIT_TIMEOUT seconds (returns 124).
git_commit() {
  local index="$1" message="$2" out="$3" pid watchdog rc=0
  GIT_INDEX_FILE="${index}" git commit -m "${message}" > "${out}" 2>&1 < /dev/null &
  pid=$!
  (
    n=0
    while (( COMMIT_TIMEOUT == 0 || n < COMMIT_TIMEOUT )); do
      sleep 1
      kill -0 "${pid}" 2>/dev/null || exit 0
      n=$(( n + 1 ))
    done
    : > "${out}.timeout"
    victims="${pid} $(descendants_of "${pid}")"
    # git removes its lock files on SIGTERM
    # shellcheck disable=SC2086
    kill -TERM ${victims}
    sleep 2
    # shellcheck disable=SC2086
    kill -KILL ${victims}
  ) > /dev/null 2>&1 < /dev/null &
  watchdog=$!
  { wait "${pid}"; } 2>/dev/null || rc=$?
  if [[ -e "${out}.timeout" ]]; then
    { wait "${watchdog}"; } 2>/dev/null
    return 124
  fi
  kill "${watchdog}" 2>/dev/null
  { wait "${watchdog}"; } 2>/dev/null
  return "${rc}"
}

# git_add_all <file with NUL-separated pathspecs>: stages every change they select. One unreadable file, or a folder that is
# an empty git repository, must not keep the others out: hence --ignore-errors, which still reports failure.
GIT_ADD_FROM_FILE=""
git_add_all() {
  local spec
  local -a specs=()
  if [[ -z "${GIT_ADD_FROM_FILE}" ]]; then # git >= 2.26
    GIT_ADD_FROM_FILE=0
    [[ "$(git --version)" =~ ([0-9]+)\.([0-9]+) ]] &&
      (( BASH_REMATCH[1] > 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] >= 26) )) && GIT_ADD_FROM_FILE=1
  fi
  if (( GIT_ADD_FROM_FILE )); then
    git add -A --ignore-errors --pathspec-from-file="$1" --pathspec-file-nul
    return $?
  fi
  while IFS= read -r -d '' spec; do specs+=("${spec}"); done < "$1"
  (( ${#specs[@]} > 0 )) || return 0
  git add -A --ignore-errors -- ${specs[@]+"${specs[@]}"}
}

# set_index_entries <file with 'git update-index -z --index-info' records> [index file]
set_index_entries() {
  [[ -s "$1" ]] || return 0
  if [[ -n "${2:-}" ]]; then
    GIT_INDEX_FILE="$2" git update-index -z --index-info < "$1"
  else
    git update-index -z --index-info < "$1"
  fi
}

# A git repository inside this one that is no submodule: git would commit a link that means nothing to anybody else
NESTED_REPO_REASON="is a git repository of its own, so the other computers would get an empty folder"
is_submodule_path() {
  local entry
  while IFS= read -r -d '' entry; do
    [[ "${entry#*$'\n'}" == "$1" ]] && return 0
  done < <(git config -z -f .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null)
  return 1
}

# A submodule commit that exists only here makes 'git push' refuse the whole repository. git pushes it along when it is on
# a branch with a remote; otherwise only the user can, so the pointer waits.
unpushable_submodule_commit() {
  local path="$1" sha="$2"
  [[ -e "${path}/.git" ]] || return 1
  [[ -n "$(git -C "${path}" rev-list -n 1 "${sha}" --not --remotes 2>/dev/null)" ]] || return 1
  if [[ -z "$(git -C "${path}" remote 2>/dev/null)" ]]; then
    BLOCK_REASON="is a git repository of its own, without a remote"
  elif ! git -C "${path}" symbolic-ref -q HEAD >/dev/null 2>&1; then
    BLOCK_REASON="submodule commit ${sha:0:7} is not on its remote; push it with 'git -C ${path} push origin HEAD:<branch>'"
  else
    return 1
  fi
}

# blocked_link <path> <old mode> <commit>: must this submodule (or other link to a repository) wait? Sets BLOCK_REASON.
blocked_link() {
  if [[ "$2" != 160000 ]] && ! is_submodule_path "$1"; then
    BLOCK_REASON="${NESTED_REPO_REASON}"
    return 0
  fi
  unpushable_submodule_commit "$1" "$3"
}

# commit_changes [message]: commits what changed in SCOPE, scanned, as smart groups or, with a message, as one commit.
# Returns 0 = committed something, 2 = nothing to commit (what is left is held back or blocked; see the globals above),
# 1 = nothing was committed because something went wrong or the scan could not run.
# shellcheck disable=SC2120
# COMMIT_AGAIN = 1: something is left only because somebody else committed in between.
COMMIT_AGAIN=0
commit_changes() {
  COMMIT_AGAIN=0
  local rc=0 work="${GIT_DIR}/syncalibur.commit" started="${SECONDS}"
  cd "${REPO_ROOT}" || return 1
  # The daemon may be in the middle of a pull, or git of a commit
  until recover_interrupted_sync; do
    if (( SECONDS - started >= 10 )) || [[ "${RECOVER_PROBLEM}" == *"(is the disk full?)" ]]; then
      log "▲ Nothing is committed now: ${RECOVER_PROBLEM}."
      return 1
    fi
    sleep 0.2
  done
  lock_commits "${work}" || rc=$?
  if (( rc == 2 )); then
    commit_problem "GIT STAGE" "Nothing can be committed: '${GIT_DIR}' can't be written (disk full, read-only, or another owner)" \
      "$(df -h "${GIT_DIR}" 2>/dev/null; ls -ld "${GIT_DIR}" 2>/dev/null)"
    return 1
  elif (( rc )); then
    log "▲ Another Syncalibur command is still committing in this repository; try again in a moment."
    return 1
  fi
  commit_changes_locked "${work}" "${1:-}" || rc=$?
  rm -rf "${work:?}"
  return "${rc}"
}

# file_sizes <file...>: the size of each, one per line
file_sizes() {
  local out
  if [[ "${STAT_FLAVOR}" == "gnu" ]]; then
    out="$(printf './%s\0' "$@" | xargs -0 stat -c '%s' 2>/dev/null)"
  else
    out="$(printf './%s\0' "$@" | xargs -0 stat -f '%z' 2>/dev/null)"
  fi
  if (( $(grep -c . <<< "${out}") == $# )); then
    printf '%s\n' "${out}"
  else # one is gone: the lines would no longer fit
    for out in "$@"; do file_size_bytes "./${out}"; done
  fi
}

# hash_files <file...>: the blob id of each, one per line; "-" for one that can't be read
hash_files() {
  local out path
  out="$(for path in "$@"; do [[ "${path}" == '"'* ]] && path="./${path}"; printf '%s\n' "${path}"; done | git hash-object --stdin-paths 2>/dev/null)"
  if (( $(grep -c . <<< "${out}") == $# )); then
    printf '%s\n' "${out}"
  else # git stopped at the first one it could not read
    for path in "$@"; do git hash-object -- "./${path}" 2>/dev/null || echo "-"; done
  fi
}

# mostly_the_same <blob> <file>: does the file still have half of the lines? One that was moved and edited has. If nobody
# can tell, it has.
mostly_the_same() {
  local all common
  [[ -r "$2" ]] || return 0
  all="$(git cat-file blob "$1" 2>/dev/null | distinct_lines | wc -l)"
  common="$(LC_ALL=C comm -12 <(git cat-file blob "$1" 2>/dev/null | distinct_lines) <(distinct_lines < "$2") | wc -l)"
  (( all > 0 && common * 2 >= all ))
}

distinct_lines() {
  head -c 1000000 | LC_ALL=C tr -d '\r\000' | LC_ALL=C sed '/^[[:space:]]*$/d' | LC_ALL=C sort -u
}

# hold_moved_files <work folder> <base commit>: a file was moved, and its new name is held back or blocked. With only the
# deletion the other computers would lose the file. Works on paths, olds, news, outs and n of commit_changes_locked.
# MOVES_TOLD = the files that wait.
MOVES_TOLD=$'\002'
hold_moved_files() {
  local work="$1" base="$2" told="${MOVES_TOLD}" i j=0 path size line names=$'\002' wanted=" " wanted_names=$'\002' moved candidate looked=0 waiting=0
  local -a held=() gone=() sizes=() files=() near=() tracked=() news_held=() same=()
  MOVES_TOLD=$'\002'
  for (( i = 0; i < n; i++ )); do
    # Gone from git only ('git rm --cached') is no move
    [[ "${news[i]}" == 000000* && ! -e "${paths[i]}" && ! -L "${paths[i]}" ]] && gone+=("${i}")
  done
  (( ${#gone[@]} > 0 )) || return 0
  while IFS= read -r -d '' path && IFS= read -r -d '' _; do held+=("${path}"); done < "${work}/blocked"
  held+=(${QUARANTINED[@]+"${QUARANTINED[@]}"} ${HELD[@]+"${HELD[@]}"})
  for path in ${held[@]+"${held[@]}"}; do
    [[ -f "${path}" && ! -L "${path}" && "${path}" != *$'\n'* ]] && files+=("${path}")
  done
  (( ${#files[@]} > 0 )) || return 0

  while read -r size _; do
    [[ "${size}" =~ ^[0-9]+$ ]] || size=0
    sizes+=("${size}")
    wanted="${wanted}${size} "
  done < <(for i in "${gone[@]}"; do printf '%s\n' "${olds[i]#* }"; done | git cat-file --batch-check='%(objectsize)' 2>/dev/null)
  for i in "${gone[@]}"; do wanted_names="${wanted_names}${paths[i]##*/}"$'\002'; done

  # Which of the held files can it be? One with the size or the name of a file that is gone, and new itself
  while read -r size; do
    path="${files[j]}" j=$(( j + 1 ))
    [[ "${wanted}" == *" ${size} "* || "${wanted_names}" == *$'\002'"${path##*/}"$'\002'* ]] && near+=("${path}")
  done < <(file_sizes "${files[@]}")
  (( ${#near[@]} > 0 )) || return 0
  while IFS= read -r line; do tracked+=("${line}"); done < <(printf "${base}:%s\n" "${near[@]}" | git cat-file --batch-check='%(objectname)' 2>/dev/null)
  for (( j = 0; j < ${#near[@]}; j++ )); do
    [[ "${tracked[j]:-}" == *" missing" ]] && news_held+=("${near[j]}")
  done
  (( ${#news_held[@]} > 0 )) || return 0
  for path in "${news_held[@]}"; do names="${names}${path##*/}"$'\002'; done
  # The same content. Many small files are the same by chance
  while read -r j i; do same[j]="${i}"; done < <(awk 'NR == FNR { if (!($1 in at)) at[$1] = NR - 1; next } $3 >= 32 && $1 in at { print $2, at[$1] }' \
    <(hash_files "${news_held[@]}") \
    <(for (( j = 0; j < ${#gone[@]}; j++ )); do printf '%s %s %s\n' "${olds[${gone[j]}]#* }" "${j}" "${sizes[j]:-0}"; done))

  : > "${work}/out"
  for (( j = 0; j < ${#gone[@]}; j++ )); do
    i="${gone[j]}"
    path="${paths[i]}" moved=""
    if [[ -n "${same[j]:-}" ]]; then
      moved="${news_held[${same[j]}]}"
    elif [[ "${names}" == *$'\002'"${path##*/}"$'\002'* ]]; then
      for candidate in "${news_held[@]}"; do
        [[ "${candidate##*/}" == "${path##*/}" ]] || continue
        (( ++looked <= 200 )) || break
        if mostly_the_same "${olds[i]#* }" "${candidate}"; then moved="${candidate}"; break; fi
      done
    fi
    [[ -n "${moved}" ]] || continue
    outs[i]=1
    printf '%s\t%s\0' "${olds[i]}" "${path}" >> "${work}/out"
    SKIPPED_PATHS="${SKIPPED_PATHS}${path}"$'\002'
    MOVES_TOLD="${MOVES_TOLD}${path}"$'\002'
    if [[ "${told}" != *$'\002'"${path}"$'\002'* ]] && (( ++waiting <= 5 )); then
      log "▲ '$(printable "${path}")' stays on the other computers for now: it was moved to '$(printable "${moved}")', which is held back. If you add that one to .gitignore, the others lose the file."
    fi
  done
  (( waiting <= 5 )) || log "  The same goes for $(( waiting - 5 )) more file(s)."
  set_index_entries "${work}/out" "${work}/full"
}

commit_changes_locked() {
  local work="$1" message="$2"
  local path reason meta mode sha size err rc i n base_i base head head_ref engine=0 shield=1 add_failed=0
  local -a flags=() fields=() outs=() paths=() news=() olds=()
  QUARANTINED=()
  HELD=()
  SKIPPED_PATHS=$'\002'
  HOLDS_KNOWN=1

  # --- 1) Scan the working tree -----------------------------------------------------------------------------------------
  ensure_go_engine && engine=1
  are_shields_disabled && shield=0
  if (( shield && ! engine )); then
    if command -v go >/dev/null 2>&1; then
      hold_everything "the Go engine, which scans the files, could not be built; it is tried again every 10 minutes" "$(head -n 20 "${GO_ENGINE_BIN%/*}/.build-failed" 2>/dev/null)"
    else
      hold_everything "the file scan needs the Go engine, which is missing. Install Go (https://go.dev/dl), or sync without the scan: 'syncalibur shield off'"
    fi
    return 1
  fi
  : > "${work}/scan.out"
  if (( shield )); then
    [[ "${SCOPE}" == "." ]] || flags+=(--scope "${SCOPE}")
    [[ "${SYNCALIBUR_PROTECT_SYNTAX:-true}" == "false" ]] && flags+=(--no-syntax)
    rc=0
    "${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" ${flags[@]+"${flags[@]}"} --quarantine-file "${work}/quarantined" --hold-file "${work}/held" \
      > "${work}/scan.out" 2>&1 < /dev/null || rc=$?
    # An engine that was killed, or is too old to know these options, has scanned nothing
    if ! in_list "${rc}" 0 2 3 4 || [[ ! -f "${work}/quarantined" || ! -f "${work}/held" ]] ||
      { (( rc == 3 )) && [[ ! -s "${work}/quarantined" ]]; } || { (( rc == 2 )) && [[ ! -s "${work}/held" ]]; }; then
      hold_everything "the file scan failed (exit ${rc}). See 'syncalibur check'" "$(tail -n 20 "${work}/scan.out")"
      return 1
    fi
    while IFS= read -r -d '' path; do QUARANTINED+=("${path}"); done < "${work}/quarantined"
    while IFS= read -r -d '' path; do HELD+=("${path}"); done < "${work}/held"
    if (( rc == 4 )); then
      notice "☸ [DEVOPS ADVISORY] Infrastructure lint warnings (non-blocking); run 'syncalibur check' to see them."
    fi
  fi

  # --- 2) Stage everything else -----------------------------------------------------------------------------------------
  # What stays out is named, not what goes in: a file that vanishes in the meantime would fail the whole 'git add'
  changed_paths > "${work}/changed"
  list_blocked "${work}/changed" "${work}/scratch" > "${work}/blocked"
  if [[ "${SCOPE}" == "." ]]; then printf '.\0'; else printf ':(literal)%s\0' "${SCOPE}"; fi > "${work}/pathspecs"
  for path in ${QUARANTINED[@]+"${QUARANTINED[@]}"} ${HELD[@]+"${HELD[@]}"}; do
    printf ':(exclude,literal)%s\0' "${path}"
  done >> "${work}/pathspecs"
  while IFS= read -r -d '' path && IFS= read -r -d '' reason; do
    printf ':(exclude,literal)%s\0' "${path}"
  done < "${work}/blocked" >> "${work}/pathspecs"
  if ! err="$(run_git_with_backoff git_add_all "${work}/pathspecs" 2>&1)"; then
    add_failed=1
    commit_problem "GIT STAGE (git add)" "'git add' failed for part of '${SCOPE}'" "${err}"
    repo_busy >/dev/null && return 1
  fi

  # --- 3) Take a copy of the index; from here on only its content counts ------------------------------------------------
  # Commits are made from copies. The real index keeps everything staged, so a crash loses nothing, and what somebody
  # stages meanwhile can't slip in unscanned.
  [[ -f "${GIT_DIR}/index" ]] || { announce_holds "${work}/scan.out"; return $(( add_failed ? 1 : 2 )); }
  # HEAD first: a commit made after this is noticed (head_moved). One that is just being made has moved HEAD already but
  # not the index, which is locked until then; that copy would take it back.
  head_ref="$(git symbolic-ref -q HEAD || true)"
  if head="$(git rev-parse -q --verify HEAD 2>/dev/null)"; then base="${head}"; else base="$(git hash-object -t tree /dev/null)"; fi
  # Nothing of the daemon's once it is paused: 'undo' moves HEAD right after it has written this file
  [[ -z "${DAEMON_RUNNING:-}" || ! -f "${PAUSE_FILE}" ]] || return 1
  for (( i = 0; i < 50; i++ )); do
    [[ -e "${GIT_DIR}/index.lock" ]] || break
    sleep 0.1
  done
  if (( i == 50 )); then
    log "▲ Someone else is using git here (index.lock); committing in the next round."
    return 1
  fi
  cp "${GIT_DIR}/index" "${work}/full" || return 1
  if ! GIT_INDEX_FILE="${work}/full" git diff-index --cached --raw -z --no-renames --no-abbrev --ignore-submodules=none "${base}" -- > "${work}/raw" 2> "${work}/err"; then
    commit_problem "GIT STAGE" "Could not read what is staged" "$(cat "${work}/err")"
    return 1
  fi

  # Sort out what must not go: files the user staged himself got past the checks above
  : > "${work}/out"       # index records that take a path back to HEAD, for the copy
  : > "${work}/out.real"  # the same for the real index: only files that are held back or blocked
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    # shellcheck disable=SC2206
    fields=(${meta#:}) # old mode, new mode, old sha, new sha, status
    if [[ "${SCOPE}" != "." && "${path}" != "${SCOPE}" && "${path}" != "${SCOPE}/"* ]]; then
      printf '%s %s\t%s\0' "${fields[0]}" "${fields[2]}" "${path}" >> "${work}/out"
      [[ "${fields[4]}" == U ]] && git --literal-pathspecs ls-tree -z "${base}" -- "${path}" >> "${work}/out"
      continue
    fi
    case "${fields[4]}" in
      U) # an unresolved conflict
        printf '0 %s\t%s\0' "${fields[2]}" "${path}" >> "${work}/out"
        git --literal-pathspecs ls-tree -z "${base}" -- "${path}" >> "${work}/out"
        SKIPPED_PATHS="${SKIPPED_PATHS}${path}"$'\002'
        continue
        ;;
      D) ;; # always goes, also for a secret file that was taken out of git
      *)
        reason=""
        if in_list "${path}" ${QUARANTINED[@]+"${QUARANTINED[@]}"} ${HELD[@]+"${HELD[@]}"}; then
          reason="held"
        elif blocked_by_name "${path}" || { [[ "${fields[1]}" == 160000 ]] && blocked_link "${path}" "${fields[0]}" "${fields[3]}"; }; then
          reason="blocked"
          printf '%s\0%s\0' "${path}" "${BLOCK_REASON}" >> "${work}/blocked"
        fi
        if [[ -n "${reason}" ]]; then
          printf '%s %s\t%s\0' "${fields[0]}" "${fields[2]}" "${path}" >> "${work}/out.real"
          continue
        fi
        ;;
    esac
    paths+=("${path}")
    olds+=("${fields[0]} ${fields[2]}")
    news+=("${fields[1]} ${fields[3]}")
  done < "${work}/raw"
  n=${#paths[@]}

  # Size and null bytes of the staged content itself
  if (( n > 0 && MAX_FILE_BYTES > 0 )); then
    i=0
    while read -r size; do
      if [[ "${size}" =~ ^[0-9]+$ ]] && (( size > MAX_FILE_BYTES )); then
        printf '%s\0%s\0' "${paths[i]}" "$(too_large_reason "${size}")" >> "${work}/blocked"
        outs[i]=1
      fi
      i=$(( i + 1 ))
    done < <(for (( i = 0; i < n; i++ )); do printf '%s\n' "${news[i]#* }"; done | git cat-file --batch-check='%(objectsize)' 2>/dev/null)
  fi
  if (( n > 0 )) && [[ "${SYNC_BINARY}" != "true" ]]; then
    GIT_INDEX_FILE="${work}/full" git diff-index --cached --numstat -z --no-renames --no-ext-diff --no-textconv "${base}" -- 2>/dev/null > "${work}/numstat"
    base_i=0
    while IFS= read -r -d '' meta; do
      [[ "${meta}" == "-"* ]] || continue
      path="${meta#*$'\t'}"
      path="${path#*$'\t'}"
      # Both listings are in the same order, so the search goes on where the last one ended
      for (( i = base_i; i < n; i++ )); do [[ "${paths[i]}" == "${path}" ]] && break; done
      (( i < n )) || continue
      base_i="${i}" mode="${news[i]%% *}" sha="${news[i]#* }"
      if [[ "${mode}" == 100* ]] && git cat-file blob "${sha}" 2>/dev/null | stdin_is_binary; then
        printf '%s\0%s\0' "${path}" "${NULL_BYTES_REASON}" >> "${work}/blocked"
        outs[i]=1
      fi
    done < "${work}/numstat"
  fi
  drop_outs

  while IFS= read -r -d '' path && IFS= read -r -d '' reason; do
    SKIPPED_PATHS="${SKIPPED_PATHS}${path}"$'\002'
    # Said by the shield already
    in_list "${path}" ${QUARANTINED[@]+"${QUARANTINED[@]}"} || printf '%s\0%s\0' "${path}" "${reason}"
  done < "${work}/blocked" > "${work}/blocked.new"
  warn_blocked "${work}/blocked.new"

  if ! err="$({ set_index_entries "${work}/out" "${work}/full" && set_index_entries "${work}/out.real" "${work}/full"; } 2>&1)"; then
    commit_problem "GIT STAGE" "Could not leave out the files that are held back" "${err}"
    return 1
  fi

  # --- 4) Scan the copy until it is clean: this is what gets committed --------------------------------------------------
  if (( shield && n > 0 )); then
    local round=0 found
    while true; do
      round=$(( round + 1 ))
      rc=0
      GIT_INDEX_FILE="${work}/full" "${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" --staged-only --secrets-only ${flags[@]+"${flags[@]}"} \
        --quarantine-file "${work}/quarantined" > "${work}/scan2.out" 2>&1 < /dev/null || rc=$?
      (( rc == 0 )) && break
      found=0
      : > "${work}/out"
      if (( rc == 3 && round <= 3 )); then
        while IFS= read -r -d '' path; do
          for (( i = 0; i < n; i++ )); do
            [[ "${paths[i]}" == "${path}" ]] || continue
            outs[i]=1
            found=1
            printf '%s\t%s\0' "${olds[i]}" "${path}" | tee -a "${work}/out" >> "${work}/out.real"
            in_list "${path}" ${QUARANTINED[@]+"${QUARANTINED[@]}"} || QUARANTINED+=("${path}")
          done
        done < "${work}/quarantined"
      fi
      if (( ! found )) || ! set_index_entries "${work}/out" "${work}/full" 2>/dev/null; then
        hold_everything "the scan of the staged files failed (exit ${rc}). See 'syncalibur check'" "$(tail -n 20 "${work}/scan2.out")"
        return 1
      fi
      drop_outs
    done
  fi

  if (( n > 0 )); then
    hold_moved_files "${work}" "${base}"
    drop_outs
  fi

  # Take what is held back out of the real index too, so that a plain 'git commit' does not carry it along
  if ! err="$(run_git_with_backoff set_index_entries "${work}/out.real" 2>&1)"; then
    commit_problem "GIT STAGE" "Could not unstage the files that are held back" "${err}"
  fi
  for path in ${QUARANTINED[@]+"${QUARANTINED[@]}"} ${HELD[@]+"${HELD[@]}"}; do
    SKIPPED_PATHS="${SKIPPED_PATHS}${path}"$'\002'
  done
  announce_holds "${work}/scan.out"
  (( n == 0 )) && return $(( add_failed ? 1 : 2 ))

  # --- 5) Commit the copy, group by group -------------------------------------------------------------------------------
  local groups=0 planned=0 g committed=0 failed=0 scope="" label
  if [[ -z "${message}" && "${SMART_STAGING}" == "true" ]] && (( engine )); then
    if GIT_INDEX_FILE="${work}/full" "${GO_ENGINE_BIN}" smart-stage "${REPO_ROOT}" --staged -z > "${work}/plan" 2>/dev/null < /dev/null; then
      while IFS= read -r -d '' path; do
        [[ "${path}" == G ]] && IFS= read -r -d '' scope && IFS= read -r -d '' _ && IFS= read -r -d '' size && [[ "${size}" =~ ^[0-9]+$ ]] || { groups=0; break; }
        (( size > 0 )) || continue
        groups=$(( groups + 1 ))
        planned=$(( planned + size ))
        printf '%s' "${scope}" > "${work}/group.${groups}.scope"
        for (( i = 0; i < size; i++ )); do
          IFS= read -r -d '' path || break
          printf '%s\0' "${path}"
        done > "${work}/group.${groups}"
      done < "${work}/plan"
    fi
  fi

  # The copy without any of the changes; each group is added to it in turn
  for (( i = 0; i < n; i++ )); do printf '%s\t%s\0' "${olds[i]}" "${paths[i]}"; done > "${work}/undo"
  if (( groups > 1 )) && cp "${work}/full" "${work}/next" && set_index_entries "${work}/undo" "${work}/next" 2>/dev/null; then
    if (( planned != n )); then
      # Whatever no group has makes up the last one
      cat "${work}/group."*[0-9] | tr '\0' '\002' > "${work}/planned"
      reason=$'\002'"$(cat "${work}/planned")"
      groups=$(( groups + 1 ))
      for (( i = 0; i < n; i++ )); do
        [[ "${reason}" == *$'\002'"${paths[i]}"$'\002'* ]] || printf '%s\0' "${paths[i]}"
      done > "${work}/group.${groups}"
      printf 'rest' > "${work}/group.${groups}.scope"
    fi
    for (( g = 1; g <= groups; g++ )); do
      [[ -s "${work}/group.${g}" ]] || continue
      cp "${work}/next" "${work}/before" || { failed=1; break; }
      # A deleted path is in no index, so every path is removed first and then added back if it is still there
      {
        while IFS= read -r -d '' path; do printf '0 %s\t%s\0' "${olds[0]#* }" "${path}"; done < "${work}/group.${g}"
        GIT_INDEX_FILE="${work}/full" xargs -0 git --literal-pathspecs ls-files -s -z -- < "${work}/group.${g}"
      } > "${work}/records" 2>/dev/null
      IFS= read -r label < "${work}/group.${g}.scope" || true
      rc=1
      if set_index_entries "${work}/records" "${work}/next" 2>/dev/null; then
        rc=0
        commit_index "${work}/next" "" "[Smart Stage: ${label}] " || rc=$?
      fi
      case "${rc}" in
        0) committed=$(( committed + 1 )) ;;
        2) ;;
        3) failed=1; break ;;
        *) failed=1; cp "${work}/before" "${work}/next" || break ;;
      esac
    done
  else
    rc=0
    commit_index "${work}/full" "${message}" "" || rc=$?
    case "${rc}" in
      0) committed=1 ;;
      2) ;;
      *) failed=1 ;;
    esac
  fi

  # A commit hook may have changed what was committed (a formatter). Where the index still has the version from before the
  # hook, it would undo that.
  if (( committed && ! failed )) && git diff-index --cached --raw -z --no-renames --no-abbrev HEAD -- > "${work}/raw" 2>/dev/null; then
    while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
      # shellcheck disable=SC2206
      fields=(${meta#:})
      for (( i = 0; i < n; i++ )); do
        if [[ "${paths[i]}" == "${path}" && "${news[i]}" == "${fields[1]} ${fields[3]}" ]]; then
          printf '%s %s\t%s\0' "${fields[0]}" "${fields[2]}" "${path}"
        fi
      done
    done < "${work}/raw" > "${work}/out"
    set_index_entries "${work}/out" 2>/dev/null
  fi

  (( failed || add_failed )) || COMMIT_PROBLEM=""
  (( committed )) && return 0
  return $(( failed || add_failed ? 1 : 2 ))
}

# Removes the entries marked in 'outs' from paths/olds/news of commit_changes_locked, and lists them in out.real
drop_outs() {
  local i kept=0
  for (( i = 0; i < n; i++ )); do
    if [[ -n "${outs[i]:-}" ]]; then
      printf '%s\t%s\0' "${olds[i]}" "${paths[i]}" >> "${work}/out.real"
      continue
    fi
    if (( kept != i )); then
      paths[kept]="${paths[i]}" olds[kept]="${olds[i]}" news[kept]="${news[i]}"
    fi
    kept=$(( kept + 1 ))
  done
  n="${kept}"
  outs=()
}

# commit_index <index file> <message or ""> <log label>: one commit, made on top of the last one.
# 0 = done, 2 = nothing in it, 1 = failed, 3 = failed and so would the next one. Uses the variables of commit_changes_locked.
# The copy was made for "head": once somebody else has committed or switched branches, committing it would take that back
head_moved() {
  [[ "$(git rev-parse -q --verify HEAD 2>/dev/null)" != "${head}" || "$(git symbolic-ref -q HEAD || true)" != "${head_ref}" ]]
}

# made_from_index <commit>: does it hold exactly what we committed?
made_from_index() {
  [[ "$(git rev-parse -q --verify "$1^{tree}" 2>/dev/null)" == "$(GIT_INDEX_FILE="${index}" git write-tree 2>/dev/null)" ]]
}

# Between that look and git's own there are still some milliseconds. Is our commit on top of somebody else's, it undoes
# theirs: take ours off again. Only the commit goes, the files and the index stay as they are.
took_back_another() {
  local ours theirs made
  ours="$(git rev-parse HEAD)"
  theirs="$(git rev-parse -q --verify HEAD^ 2>/dev/null)" || return 1
  [[ "${theirs}" != "${head}" ]] || return 1
  # A hook may have committed something on top of ours. git names our commit after the hooks: "[main 1a2b3c4] message"
  made="$(LC_ALL=C sed -n 's/^\[[^]]* \([0-9a-f]\{4,\}\)\] .*/\1/p' "${out}" | tail -n 1)"
  [[ -n "${made}" && "${ours}" == "${made}"* ]] || return 1
  git update-ref -m "syncalibur: commit again on top of the new one" HEAD "${theirs}" "${ours}" 2>/dev/null
}

commit_index() {
  local index="$1" msg="$2" label="$3" count first="" second="" rc=0 attempt out="${work}/commit.out" busy="" why
  # A lock is usually gone in a moment ('git status' takes one too)
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    busy="$(repo_busy)" || busy=""
    [[ "${busy}" == *.lock ]] || break
    sleep 0.5
  done
  head_moved && COMMIT_AGAIN=1
  if [[ -n "${busy}" ]] || (( COMMIT_AGAIN )); then
    log "▲ Someone else is using git here (${busy:-new commit}); committing the rest in the next round."
    return 3
  fi
  touch "${work}"
  GIT_INDEX_FILE="${index}" git diff-index --cached --name-only -z --no-renames "${head:-${base}}" -- > "${work}/files" 2>/dev/null
  [[ -s "${work}/files" ]] || return 2
  count="$(tr -dc '\0' < "${work}/files" | wc -c)"
  count=$(( count ))

  if [[ -z "${msg}" && "${SEMANTIC_COMMITS}" == "true" ]] && (( engine )); then
    msg="$(GIT_INDEX_FILE="${index}" SYNCALIBUR_AI_COMMIT="${AI_COMMIT}" SYNCALIBUR_OLLAMA_MODEL="${OLLAMA_MODEL}" "${GO_ENGINE_BIN}" commit-msg "${REPO_ROOT}" 2>/dev/null < /dev/null || true)"
  fi
  if [[ -z "${msg}" ]]; then
    { IFS= read -r -d '' first; IFS= read -r -d '' second; } < "${work}/files"
    msg="auto: $(printable "${first}")"
    [[ -n "${second}" ]] && msg+=", $(printable "${second}")"
    (( count > 2 )) && msg+=" (+$(( count - 2 )) more)"
    msg+=" ($(date '+%H:%M:%S'))"
  fi

  for attempt in 1 2 3; do
    # Again: writing the message (with AI) and waiting for a lock take seconds
    if head_moved; then
      COMMIT_AGAIN=1
      log "▲ Someone else is using git here (new commit); committing the rest in the next round."
      return 3
    fi
    rc=0
    git_commit "${index}" "${msg}" "${out}" || rc=$?
    (( rc == 0 || rc == 124 )) && break
    is_lock_error "$(tail -n 20 "${out}")" || break
    heal_stale_index_lock
    heal_stale_ref_locks
    sleep "${attempt}"
  done
  if (( rc == 0 )) && took_back_another; then
    COMMIT_AGAIN=1
    log "▲ Someone else is using git here (new commit); committing the rest in the next round."
    return 3
  fi
  if (( rc == 0 )); then
    head="$(git rev-parse -q --verify HEAD 2>/dev/null)"
    # Something else is on top already, of a hook or another program. The copies for the next groups don't have it.
    made_from_index "${head}" || head="moved"
    log "✓ ${label}Committed ${count} file(s): ${msg%%$'\n'*}"
    record_timeline_checkpoint
    return 0
  fi

  cat "${out}" >> "${LOG_FILE}" 2>/dev/null
  if (( rc == 124 )); then
    why="'git commit' was stopped after ${COMMIT_TIMEOUT}s: a commit hook or a signing prompt is waiting. Nothing is lost; it is tried again later"
  else
    why="'git commit' failed; a commit hook refused it, or git needs attention"
  fi
  commit_problem "GIT COMMIT" "${why}" "$(tail -n 20 "${out}")" "$(tr '\0' '\002' < "${work}/files")"
  (( rc == 124 )) && return 3
  return 1
}


push_error_summary() {
  local line summary="" count=0 submodule
  submodule="$(awk '/not be found on any remote/{found=1; next} found && /^$/{exit} found && /^  /{sub(/^  */, ""); print; exit}' <<< "$1")"
  [[ -n "${submodule}" ]] || submodule="$(sed -n "s/.*[Uu]nable to push submodule '\(.*\)'.*/\1/p" <<< "$1" | head -n 1)"
  if [[ -n "${submodule}" ]]; then
    echo "submodule '${submodule}' has commits that are not on its own remote; check out a branch there and push it first"
    return 0
  fi
  while IFS= read -r line; do
    line="${line#remote:}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "${line}" ]] && continue
    if [[ -z "${summary}" ]]; then
      summary="${line}"
    else
      summary="${summary} | ${line}"
    fi
    count=$(( count + 1 ))
    (( count >= 3 )) && break
  done < <(grep -iE 'rejected|error|fatal|denied|exceed|too large|LFS|could not|cannot|not found' <<< "$1")
  if [[ -z "${summary}" ]]; then
    summary="$(sed '/^[[:space:]]*$/d' <<< "$1" | tail -n 1)"
  fi
  echo "${summary:-unknown error, see ${LOG_FILE}}"
}

PUSH_LIMITS=$'\n' # "<remote or url> <seconds>" for those that need longer
NO_REMOTE_TOLD=0

describe_url() {
  local parsed slug
  parsed="$(parse_remote_url "$1")"
  slug="${parsed#*|}"
  echo "${parsed%%|*}: ${slug%%|*}"
}

# Remembers per push URL what it has (only used when a remote has several)
pushed_ref() {
  local id
  id="$(printf '%s' "$1" | git hash-object --stdin)"
  echo "refs/syncalibur/pushed/${id:0:16}/$2"
}

# The push state while files are held back; 1 = none are
record_held_files() {
  (( ${#QUARANTINED[@]} + ${#HELD[@]} > 0 )) || return 1
  record_push_state "$(hold_state)" "$(hold_details)"
}

# push_to <remote or url> <branch>: one git push
push_to() {
  local limit="${PUSH_TIMEOUT}" rest rc=0 started="${SECONDS}" nl=$'\n'
  if [[ "${PUSH_LIMITS}" == *"${nl}$1 "* ]]; then
    rest=${PUSH_LIMITS#*"${nl}$1 "}
    limit=${rest%%"${nl}"*}
  fi
  net_git "${limit}" push --recurse-submodules=on-demand -- "$1" "refs/heads/$2:refs/heads/$2" || rc=$?
  printf '%s\n' "${RUN_OUTPUT}" 2>/dev/null >> "${LOG_FILE}"
  if (( rc == 0 )); then
    network_result "$1" ok
    CONNECTION_CUTS=${CONNECTION_CUTS//"${nl}$1${nl}"/${nl}}
    (( (SECONDS - started) * 2 >= PUSH_TIMEOUT )) || PUSH_LIMITS=${PUSH_LIMITS//"${nl}$1 ${limit}${nl}"/${nl}}
  elif (( rc == 124 )); then
    rest="$(raise_limit "${limit}")"
    PUSH_LIMITS=${PUSH_LIMITS//"${nl}$1 ${limit}${nl}"/${nl}}"$1 ${rest}${nl}"
    log "▲ Push took longer than ${limit}s; the next try gets ${rest}s."
  fi
  return "${rc}"
}

# The branch is protected: push it under another name and open a pull request. The branch keeps its own upstream.
push_as_pull_request() {
  local remote="$1" branch="$2" pr_title="$3" pr_branch pr_body
  pr_branch="sync/auto-$(date '+%Y%m%d-%H%M%S')"
  pr_body="$(render_auto_pr_body "${REPO_ROOT}" "${branch}" "${pr_branch}" "${pr_title}" "Protected Branch Auto-PR (\`GH006\`)")"
  log "⇄ Branch '${branch}' is protected; pushing to '${pr_branch}' and opening templated Pull Request..."
  net_git "$(( PUSH_TIMEOUT * 2 ))" push --recurse-submodules=on-demand -- "${remote}" "refs/heads/${branch}:refs/heads/${pr_branch}" || return 1
  if command -v gh > /dev/null 2>&1; then
    run_captured 60 gh pr create --base "${branch}" --head "${pr_branch}" --title "${pr_title}" --body "${pr_body}" || true
  elif command -v glab > /dev/null 2>&1; then
    run_captured 60 glab mr create --target-branch "${branch}" --source-branch "${pr_branch}" --title "${pr_title}" --description "${pr_body}" --yes || true
  fi
  printf '%s\n' "${RUN_OUTPUT}" 2>/dev/null >> "${LOG_FILE}"
  git update-ref "refs/syncalibur/pr/${branch}" "refs/heads/${branch}" 2>/dev/null || true
  clear_sync_failure
  log "✓ Opened templated Pull Request '${pr_branch}' -> '${branch}'."
  send_webhook_notification "summary" "⇄ Auto-Opened Pull Request ($(basename "${REPO_ROOT}"))" "${pr_title} (${pr_branch} -> ${branch})" "${pr_body}"
}

# What git says when the remote has moved on, also between its own look and the push
SOMEBODY_WAS_FASTER='fetch first|non-fast-forward|cannot lock ref .* is at [0-9a-f]+ but expected|incorrect old value'

# push_changes <remote> <branch> [1]: pushes to every push URL of the remote and records the push state; with 1 only to the
# one it pulls from, because the others have just failed and wait for their next try (MIRROR_BEHIND).
#   0 = every target has the branch (or a pull request was opened)
#   1 = failed or blocked, alert raised
#   3 = offline, commits stay queued
#   4 = there is no remote: commits stay local, which is not an error
MIRROR_BEHIND=0
push_changes() {
  local remote="$1" branch="${2#heads/}" only_main="${3:-0}" main_ok=0 url urls targets_desc last_commit_msg fetch_url="" sha rc tries pull_rc
  urls="$(get_push_urls "${remote}")"
  if [[ -z "${urls}" ]]; then
    auto_create_or_bind_remote "" "" || true
    remote="$(get_remote)"
    urls="$(get_push_urls "${remote}")"
  fi
  if [[ -z "${urls}" ]]; then
    (( NO_REMOTE_TOLD )) || log "ℹ No remote to push to; commits stay on this computer. To add one: git remote add origin <url>"
    NO_REMOTE_TOLD=1
    rm -f "${PUSH_STATE_FILE}" 2>/dev/null || true
    return 4
  fi
  NO_REMOTE_TOLD=0

  if [[ "$(git rev-parse -q --verify "refs/syncalibur/pr/${branch}")" == "$(git rev-parse -q --verify "refs/heads/${branch}")" ]]; then
    record_push_state "IN_SYNC" "waiting in a pull request"
    return 0
  fi

  # Look at the remote first: it decides who has to rebase, and it may have dropped commits that must not come back
  if (( $(date +%s) - LAST_BI_SYNC_TS > 5 )); then
    safe_bidirectional_sync "${remote}" "${branch}" 1 || true
  fi
  if (( PULL_BLOCKED )); then
    log "▲ Not pushing: ${LAST_BLOCKED}."
    return 1
  fi

  # The URL we pull from goes first. If it refuses because somebody was faster, no other one may get our version.
  local -a dests=() rest=()
  local by_url=0
  fetch_url="$(git remote get-url -- "$(get_fetch_remote "${remote}")" 2>/dev/null || true)"
  while IFS= read -r url; do
    [[ -n "${url}" ]] || continue
    if [[ "${url}" == "${fetch_url}" ]]; then dests+=("${url}"); else rest+=("${url}"); fi
  done <<< "${urls}"
  dests=(${dests[@]+"${dests[@]}"} ${rest[@]+"${rest[@]}"})
  if (( ${#dests[@]} > 1 )); then by_url=1; else dests=("${remote}"); fi

  targets_desc="$(describe_push_targets_inline "${remote}")"
  last_commit_msg="$(git log -1 --no-show-signature --pretty=%s "refs/heads/${branch}" 2>/dev/null || echo "auto-sync")"

  (( by_url )) || only_main=0
  MIRROR_BEHIND=0
  local dest first=1 name failed="" offline="" fail_output="" summary="" failed_count=0 announced="${only_main}"
  for dest in "${dests[@]}"; do
    (( only_main && ! first )) && break
    sha="$(git rev-parse -q --verify "refs/heads/${branch}")"
    name="${targets_desc}"
    if (( by_url )); then
      name="$(describe_url "${dest}")"
      if [[ "$(git rev-parse -q --verify "$(pushed_ref "${dest}" "${branch}")")" == "${sha}" ]]; then
        (( first )) && main_ok=1
        first=0
        continue
      fi
    fi
    if ! check_network_liveness "${dest}"; then
      offline="${offline:+${offline}, }${name}"
      first=0
      continue
    fi
    if (( ! announced )); then
      announced=1
      record_push_state "PUSHING" "${targets_desc}" "${REPO_ROOT}"
    fi
    log "↗ Pushing '${branch}' -> ${name}..."
    rc=0
    push_to "${dest}" "${branch}" || rc=$?

    if (( rc && first )); then
      if grep -qiE 'GH006|protected branch|Required status check|At least 1 approving review' <<< "${RUN_OUTPUT}"; then
        if push_as_pull_request "$(get_fetch_remote "${remote}")" "${branch}" "${last_commit_msg}"; then
          record_push_state "IN_SYNC" "Pull Request for '${branch}' opened"
          return 0
        fi
      elif [[ "${BIDIRECTIONAL_SYNC}" == "true" ]] && grep -qiE "${SOMEBODY_WAS_FASTER}" <<< "${RUN_OUTPUT}"; then
        # Take in what came first and push again, without waiting for a quiet moment: whoever types next to a busy
        # computer would lose every time
        summary="${RUN_OUTPUT}" tries=0
        while (( rc && ++tries <= 4 )) && grep -qiE "${SOMEBODY_WAS_FASTER}" <<< "${RUN_OUTPUT}"; do
          summary="${RUN_OUTPUT}" pull_rc=0
          safe_bidirectional_sync "${remote}" "${branch}" 2 || pull_rc=$?
          RUN_OUTPUT="${summary}"
          (( PULL_BLOCKED )) && return 1
          if (( pull_rc )); then
            # Usually a file that was saved in that moment
            (( FETCH_FAILS == 0 )) && [[ ! -f "${OFFLINE_FLAG_FILE}" ]] || break
            sleep 1
            continue
          fi
          # Nothing new came in: then it is not about who was faster
          (( tries > 1 )) && [[ "$(git rev-parse -q --verify "refs/heads/${branch}")" == "${sha}" ]] && break
          sha="$(git rev-parse -q --verify "refs/heads/${branch}")"
          rc=0
          push_to "${dest}" "${branch}" || rc=$?
        done
      elif [[ "${AUTO_CREATE_REMOTE}" == "true" ]] \
        && grep -qiE 'Repository not found|project you were looking for could not be found|does not appear to be a git repository' <<< "${RUN_OUTPUT}"; then
        summary="${RUN_OUTPUT}"
        if create_missing_remotes "${remote}"; then
          rc=0
          push_to "${dest}" "${branch}" || rc=$?
        else
          RUN_OUTPUT="${summary}"
        fi
      fi
    fi

    if (( rc == 0 )); then
      if (( by_url )); then
        git update-ref "$(pushed_ref "${dest}" "${branch}")" "${sha}" 2>/dev/null || true
        (( first )) && main_ok=1
      fi
      note_pushed "${dest}" "${branch}" "${sha}" "${remote}" "${fetch_url}"
    elif (( rc != 124 )) && { is_offline_error "${RUN_OUTPUT}" || connection_was_cut "${RUN_OUTPUT}" "${dest}"; }; then
      network_result "${dest}" offline
      offline="${offline:+${offline}, }${name}"
    else
      if (( rc == 124 )); then
        summary="the push takes too long"
      elif (( by_url && ! first )) && grep -qiE "${SOMEBODY_WAS_FASTER}" <<< "${RUN_OUTPUT}"; then
        summary="it has commits that the others don't have"
      else
        summary="$(push_error_summary "${RUN_OUTPUT}")"
      fi
      if [[ "${BIDIRECTIONAL_SYNC}" != "true" ]] && grep -qiE "${SOMEBODY_WAS_FASTER}" <<< "${RUN_OUTPUT}"; then
        summary="another computer pushed first, and pulling is switched off here; 'syncalibur pull' gets those commits"
      fi
      failed="${failed:+${failed}; }${name}: ${summary}"
      failed_count=$(( failed_count + 1 ))
      fail_output="${fail_output:+${fail_output}$'\n'}${RUN_OUTPUT}"
      # Refused by the one we pull from: wait until that is settled
      if (( first && by_url )) && grep -qiE "${SOMEBODY_WAS_FASTER}" <<< "${RUN_OUTPUT}"; then
        break
      fi
    fi
    first=0
  done

  if (( only_main && main_ok )); then
    MIRROR_BEHIND=1
    log "✓ Push succeeded (${name}). The other targets wait for their next try."
    return 0
  fi
  [[ -n "${failed}${offline}" ]] && MIRROR_BEHIND="${main_ok}"

  if [[ -n "${failed}" ]]; then
    if (( by_url )); then
      summary="Push failed for ${failed_count} of ${#dests[@]} targets: ${failed}"
    else
      summary="Push failed: ${summary}"
    fi
    log "▲ ${summary}"
    record_push_state "FAILED" "${summary//$'\n'/ }" "${REPO_ROOT}"
    grep -qsF -- "${summary}" "${FAIL_REPORT_FILE}" \
      || trigger_failure_alert "GIT PUSH (${remote}/${branch})" "${summary}" "${fail_output}" "${remote}" "${branch}"
    return 1
  fi

  if [[ -n "${offline}" ]]; then
    if (( by_url )) && [[ "${offline}" != "${targets_desc}" ]]; then
      notice "☁ Not reachable: ${offline}. It gets the commits as soon as it is back."
      record_push_state_once "OFFLINE" "not reachable: ${offline}"
    else
      went_offline "${remote}" "${branch}"
    fi
    return 3
  fi

  back_online
  if (( by_url )); then
    # Only now: unpushed_count looks at this ref, and it must not say 0 while one URL is behind
    git update-ref "refs/remotes/${remote}/${branch}" "${sha}" 2>/dev/null || true
  fi
  if [[ -z "$(git config --get "branch.${branch}.remote")" ]]; then
    git config "branch.${branch}.remote" "${remote}"
    git config "branch.${branch}.merge" "refs/heads/${branch}"
  fi
  clear_sync_failure
  record_push_state "IN_SYNC" "${targets_desc}"
  log "✓ Push succeeded (${targets_desc})."
  send_webhook_notification "success" "✓ Syncalibur Push Succeeded ($(basename "${REPO_ROOT}"))" "${last_commit_msg}" "Target: ${targets_desc} (${branch})"
  return 0
}

# note_pushed <remote or url> <branch> <commit> <remote> <fetch url>: after a push to the place we pull from, that is
# also the last remote state we know
note_pushed() {
  local fetch_remote push_url="$1"
  fetch_remote="$(get_fetch_remote "$4")"
  [[ "$1" == "$4" ]] && push_url="$(get_push_urls "$4" | head -n 1)"
  [[ "$1" == "${fetch_remote}" || "${push_url}" == "$5" ]] || return 0
  git update-ref "refs/remotes/${fetch_remote}/$2" "$3" 2>/dev/null || true
  git update-ref "refs/syncalibur/upstream/${fetch_remote}/$2" "$3" 2>/dev/null || true
}

create_missing_remotes() {
  local url parsed slug created=1
  while IFS= read -r url; do
    [[ -n "${url}" ]] || continue
    parsed="$(parse_remote_url "${url}")"
    slug="${parsed#*|}"
    auto_create_or_bind_remote "${slug%%|*}" "${parsed%%|*}" && created=0
  done < <(get_push_urls "$1")
  return "${created}"
}

# ==============================================================================
# Domain 1.0: Developer Push Ergonomics, Safety Checks & History Hygiene
# ==============================================================================

usage_error() {
  echo "✕ $1" >&2
  echo "  See 'syncalibur --help'." >&2
  return 2
}

# True for an argument that resolve_command_repo took as the repository
is_repo_arg() {
  [[ "$1" != -* && -d "$(normalize_path_input "$1")" ]]
}

# Same, for commands whose bare words are a message: only something written as a path counts
is_repo_path_arg() {
  # shellcheck disable=SC2088 # a literal ~ is meant
  case "$1" in
    /* | . | .. | ./* | ../* | "~" | "~/"*) is_repo_arg "$1" ;;
    *) return 1 ;;
  esac
}

# The remote two-way sync pulls from
sync_remote() {
  if git remote 2>/dev/null | grep -qx "origin"; then echo "origin"; else get_remote; fi
}

# The remote-tracking ref of the current branch; fails when there is none (never pushed, no remote)
upstream_ref() {
  local branch ref
  branch="$(get_branch)" || return 1
  ref="refs/remotes/$(sync_remote)/${branch}"
  git rev-parse -q --verify "${ref}^{commit}" >/dev/null 2>&1 || return 1
  printf '%s\n' "${ref}"
}

# Creates a new ref <prefix><epoch>-<n>. Names sort by age, also within one second. Prints the name.
create_backup_ref() {
  local prefix="$1" target="$2" now n=0 ref
  now="$(date +%s)"
  while (( n < 1000 )); do
    ref="$(printf '%s%s-%03d' "${prefix}" "${now}" "${n}")"
    n=$(( n + 1 ))
    git rev-parse -q --verify "${ref}" >/dev/null 2>&1 && continue
    # The empty old value makes git refuse a ref that someone else created just now
    if git update-ref "${ref}" "${target}" "" 2>/dev/null; then
      printf '%s\n' "${ref}"
      return 0
    fi
    git rev-parse -q --verify "${ref}" >/dev/null 2>&1 || return 1
  done
  return 1
}

# create_commit <tree> <parent> <message>...: a commit without touching HEAD, index or files; prints its id
create_commit() {
  local tree="$1" parent="$2" part
  shift 2
  local -a args=()
  for part in "$@"; do args+=(-m "${part}"); done
  [[ "$(git config --bool commit.gpgsign 2>/dev/null)" == "true" ]] && args+=(-S)
  git commit-tree "${tree}" -p "${parent}" ${args[@]+"${args[@]}"}
}

# 'undo' pauses auto-sync; whatever ends the undo ends that pause too, but never one the user asked for
lift_undo_pause() {
  [[ "$(cat "${PAUSE_FILE}" 2>/dev/null)" == "undo" ]] || return 1
  rm -f "${PAUSE_FILE}"
}

# 'undo' of commits that are already on the remote leaves the branch behind it. Committing there would either bring
# the undone work back through a pull or end in a conflict, so go back to the undone commit first (files stay as they
# are, new edits become a normal commit on top). Returns 0 only when HEAD moved.
reattach_undone() {
  local undone_file="${GIT_DIR}/syncalibur.undone" at_file="${GIT_DIR}/syncalibur.undone_at"
  local tip branch upstream head
  [[ -f "${undone_file}" ]] || return 1
  repo_busy >/dev/null && return 1
  tip="$(head -n 1 "${undone_file}" 2>/dev/null)"
  head="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"
  branch="$(get_branch || true)"

  if [[ "${tip}" =~ ^[0-9a-f]{40,64}$ && "$(cat "${at_file}" 2>/dev/null)" == "${head} ${branch}" ]] \
    && upstream="$(upstream_ref)" \
    && git merge-base --is-ancestor "${head}" "${tip}" 2>/dev/null \
    && git merge-base --is-ancestor "${tip}" "${upstream}" 2>/dev/null; then
    if ! git reset -q --soft "${tip}" 2>/dev/null; then
      log "✕ Could not move '${branch}' back to $(git rev-parse --short "${tip}"); will try again."
      return 1
    fi
    rm -f "${undone_file}" "${at_file}"
    log "↺ The undone commit(s) are already on the remote: '${branch}' is back at $(git rev-parse --short "${tip}"). Edits made since then stay as they are."
    return 0
  fi
  rm -f "${undone_file}" "${at_file}"
  return 1
}

# Names the files the last commit_changes left out, and why. HELD_BACK = how many, HELD_LEFT = changed files it
# should have committed but did not.
HELD_BACK=0
HELD_LEFT=0
report_held_files() {
  local path reason known item
  local -a secrets=() broken=()
  secrets=(${QUARANTINED[@]+"${QUARANTINED[@]}"})
  broken=(${HELD[@]+"${HELD[@]}"})
  HELD_BACK=$(( ${#secrets[@]} + ${#broken[@]} ))
  HELD_LEFT=0

  for path in ${secrets[@]+"${secrets[@]}"}; do
    printf '  %s⛨ Held back: %s (looks like it contains a password or key)%s\n' "${C_RED}" "${path}" "${C_RESET}"
  done
  for path in ${broken[@]+"${broken[@]}"}; do
    printf '  %s▲ Held back: %s (syntax error or conflict markers)%s\n' "${C_AMBER}" "${path}" "${C_RESET}"
  done
  while IFS= read -r -d '' path; do
    known=0
    for item in ${secrets[@]+"${secrets[@]}"} ${broken[@]+"${broken[@]}"}; do
      [[ "${item}" == "${path}" ]] && { known=1; break; }
    done
    (( known )) && continue
    if reason="$(block_reason "${path}")"; then
      HELD_BACK=$(( HELD_BACK + 1 ))
      printf '  %s▲ Held back: %s (%s)%s\n' "${C_AMBER}" "${path}" "${reason}" "${C_RESET}"
    else
      HELD_LEFT=$(( HELD_LEFT + 1 ))
    fi
  done < <(changed_paths)

  (( HELD_BACK > 0 )) || return 0
  echo -e "  ${C_AMBER}${C_BOLD}${HELD_BACK} file(s) held back${C_RESET} and not committed. Fix them or add them to .gitignore."
  if (( ${#secrets[@]} + ${#broken[@]} > 0 )); then
    echo -e "  ${C_SLATE}False alarm? 'syncalibur save --no-shield' commits them anyway, this one time.${C_RESET}"
  fi
}

# The commit step of 'save' and 'commit'. COMMIT_RESULT becomes:
#   clean      nothing to commit
#   committed  something was committed (HELD_BACK may still be > 0)
#   held       nothing was committed, because every changed file was held back
#   failed     git add or git commit failed
COMMIT_RESULT=""
commit_for_user() {
  local rc=0 changes committed=0
  HELD_BACK=0
  if ! changes="$(git status --porcelain -uall -- "${SCOPE}")"; then
    COMMIT_RESULT="failed"
    return 0
  fi
  if [[ -z "${changes}" ]]; then
    COMMIT_RESULT="clean"
    return 0
  fi
  # There is no next round here
  for _ in {1..20}; do
    rc=0
    commit_changes "$@" || rc=$?
    (( rc )) || committed=1
    (( COMMIT_AGAIN )) || break
  done
  report_held_files
  if (( committed )); then
    COMMIT_RESULT="committed"
  elif (( HELD_BACK > 0 )) && (( rc == 2 || HELD_LEFT == 0 )); then
    COMMIT_RESULT="held"
  elif (( rc == 2 )); then
    COMMIT_RESULT="clean"
    [[ ! -f .gitmodules ]] || echo -e "  ${C_SLATE}• Nothing to commit here. Changes inside a submodule have to be committed in the submodule.${C_RESET}"
  else
    COMMIT_RESULT="failed"
  fi
}

# Options shared by 'save' and 'commit'; sets ARG_*
parse_save_args() {
  ARG_MESSAGE="" ARG_TIDY=0 ARG_DRY_RUN=0 ARG_NO_SHIELD=0
  local repo_seen=0 words_only=0
  while (( $# > 0 )); do
    if (( ! words_only )); then
      case "$1" in
        --) words_only=1; shift; continue ;;
        --tidy) ARG_TIDY=1; shift; continue ;;
        --dry-run) ARG_DRY_RUN=1; shift; continue ;;
        --no-shield | --skip-shield | --noshield) ARG_NO_SHIELD=1; shift; continue ;;
        -m | --message)
          if (( $# < 2 )); then usage_error "'$1' needs a message."; return 2; fi
          ARG_MESSAGE="${ARG_MESSAGE:+${ARG_MESSAGE} }$2"
          shift 2
          continue
          ;;
        --message=*) ARG_MESSAGE="${ARG_MESSAGE:+${ARG_MESSAGE} }${1#--message=}"; shift; continue ;;
        -*[[:space:]]*) ;; # a message like "- fix the list"
        -*) usage_error "Unknown option '$1'."; return 2 ;;
      esac
      if (( ! repo_seen )) && is_repo_path_arg "$1"; then
        repo_seen=1
        shift
        continue
      fi
    fi
    ARG_MESSAGE="${ARG_MESSAGE:+${ARG_MESSAGE} }$1"
    shift
  done
}

cmd_check() {
  local no_shield=0 staged=0 repo_seen=0
  while (( $# > 0 )); do
    case "$1" in
      --no-shield | --skip-shield | --noshield) no_shield=1 ;;
      --staged | --staged-only) staged=1 ;;
      *)
        if (( ! repo_seen )) && is_repo_arg "$1"; then
          repo_seen=1
        else
          usage_error "'check' does not know '$1'."
          return 2
        fi
        ;;
    esac
    shift
  done
  cd "${REPO_ROOT}" || return 1
  (( no_shield )) && export SYNCALIBUR_DISABLE_SHIELDS="true"

  if (( staged )); then
    check_staged
    return $?
  fi

  echo -e "${C_CYAN}◈ Syncalibur Preflight & Safety Inspection${C_RESET} [$(basename "${REPO_ROOT}") @ $(get_branch || echo "detached HEAD")]"
  echo "────────────────────────────────────────────────────────────────────────"

  # 1. Secrets, syntax and conflict markers
  local pf_rc=0
  if ensure_go_engine; then
    local pf_raw
    pf_raw="$(run_preflight 2>&1)" || pf_rc=$?
    if (( pf_rc == 0 )) && are_shields_disabled; then
      echo -e "  ${C_AMBER}⛨ Secret Shield : OFF (test mode, nothing is scanned; 'syncalibur shield on' turns it on)${C_RESET}"
      echo -e "  ${C_AMBER}▲ Syntax Hold   : OFF${C_RESET}"
    elif (( pf_rc == 0 )); then
      echo -e "  ${C_GREEN}⛨ Secret Shield : Clean${C_RESET}"
      echo -e "  ${C_GREEN}▲ Syntax Hold   : Valid${C_RESET}"
    else
      printf '%s\n' "${pf_raw}"
    fi
  else
    pf_rc=5
    echo -e "  ${C_RED}⛨ Secret scan unavailable: the Syncalibur engine is missing. Install Go or run 'syncalibur install'.${C_RESET}"
  fi

  # 2. Changed files, and those that never get committed
  local changed_cnt line path reason
  changed_cnt="$(git status --porcelain -uall -- "${SCOPE}" 2>/dev/null | wc -l | tr -d ' ')"
  echo -e "  ${C_CYAN}✦ Working Tree  : ${changed_cnt} changed file(s)${C_RESET}"
  git -c core.quotePath=false status --short -uall -- "${SCOPE}" 2>/dev/null | head -n 8 | while IFS= read -r line; do
    printf '    %s• %s%s\n' "${C_SLATE}" "${line}" "${C_RESET}"
  done
  (( changed_cnt > 8 )) && echo -e "    ${C_SLATE}... and $(( changed_cnt - 8 )) more file(s)${C_RESET}"
  while IFS= read -r -d '' path; do
    if reason="$(block_reason "${path}")"; then
      printf '    %s▲ will be left out: %s (%s)%s\n' "${C_AMBER}" "${path}" "${reason}" "${C_RESET}"
    fi
  done < <(changed_paths)

  # 3. Proposed commit message
  if (( changed_cnt > 0 )) && ensure_go_engine; then
    local proposed_msg
    proposed_msg="$("${GO_ENGINE_BIN}" commit-msg "${REPO_ROOT}" 2>/dev/null | head -n 1)"
    [[ -n "${proposed_msg}" ]] && printf '  %s✦ Proposed Msg  : %s%s\n' "${C_GOLD}" "${proposed_msg}" "${C_RESET}"
  fi

  # 4. Remote
  local remote branch upstream ahead=0 behind=0
  remote="$(get_remote)"
  branch="$(get_branch || echo HEAD)"
  ahead="$(unpushed_count "${remote}" "${branch}")"
  if upstream="$(upstream_ref)"; then
    behind="$(git rev-list --count "HEAD..${upstream}" 2>/dev/null || echo 0)"
    echo -e "  ${C_CYAN}⇄ Remote Status : Behind: ${behind} | Ahead: ${ahead} commit(s), as of the last fetch${C_RESET}"
  else
    echo -e "  ${C_CYAN}⇄ Remote Status : '${branch}' is not on a remote yet | Ahead: ${ahead} commit(s)${C_RESET}"
  fi
  echo -e "  ${C_CYAN}↗ Push Targets  : $(describe_push_targets_inline "${remote}")${C_RESET}"
  echo "────────────────────────────────────────────────────────────────────────"

  case "${pf_rc}" in
    0 | 4) ;;
    2) echo -e "  ${C_AMBER}Status: files with syntax errors or conflict markers will be held back.${C_RESET}"; return 2 ;;
    3) echo -e "  ${C_RED}Status: files that look like they contain secrets will be held back.${C_RESET}"; return 3 ;;
    *) echo -e "  ${C_RED}Status: the scan could not run, so nothing would be committed.${C_RESET}"; return 1 ;;
  esac
  if (( behind > 0 && ahead > 0 )); then
    echo -e "  ${C_AMBER}Status: this branch and the remote both have new commits.${C_RESET} 'syncalibur save' combines them."
  elif (( changed_cnt > 0 || ahead > 0 )); then
    echo -e "  ${C_GREEN}Status: Ready to sync.${C_RESET} 'syncalibur save' commits and pushes."
  elif (( behind > 0 )); then
    echo -e "  ${C_AMBER}Status: the remote has ${behind} new commit(s).${C_RESET} 'syncalibur pull' gets them."
  else
    echo -e "  ${C_GREEN}Status: All files are committed and pushed.${C_RESET}"
  fi
}

# The engine's scan with this repository's settings
run_preflight() {
  local -a args=()
  are_shields_disabled && args+=("--no-shield")
  [[ "${SYNCALIBUR_PROTECT_SYNTAX:-true}" == "false" ]] && args+=("--no-syntax")
  [[ "${SCOPE}" != "." ]] && args+=("--scope" "${SCOPE}")
  "${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" ${args[@]+"${args[@]}"} "$@"
}

# What the pre-commit hook runs: only what is about to be committed, quiet when it is fine.
# 127 = no engine, so the hook can tell "not scanned" from "found something".
check_staged() {
  local rc=0 out path pattern name found=0
  ensure_go_engine || return 127
  # 'git commit' takes the whole index, also outside a watched subfolder
  local SCOPE="."
  out="$(run_preflight --staged-only 2>&1)" || rc=$?
  if (( rc != 0 )); then
    printf '%s\n' "${out}"
  fi
  # The engine does not know the user's own SYNCALIBUR_SENSITIVE_PATTERNS
  if (( rc == 0 || rc == 2 || rc == 4 )) && ! are_shields_disabled && [[ "${EFFECTIVE_SENSITIVE}${REPO_SENSITIVE_PATTERNS}" != "${DEFAULT_SENSITIVE_PATTERNS}" ]]; then
    while IFS= read -r -d '' path; do
      name="${path##*/}"
      case "${name}" in *.example | *.sample | *.template | *.dist | *.default | *.skel) continue ;; esac
      for pattern in ${SENSITIVE_PATTERNS[@]+"${SENSITIVE_PATTERNS[@]}"}; do
        if matches_sensitive "${path}" "${pattern}"; then
          printf '⛨ %s: looks sensitive (matches %s)\n' "${path}" "${pattern}"
          found=1
          break
        fi
      done
    done < <(git diff --cached --name-only -z --no-renames --diff-filter=d)
    (( found )) && return 3
  fi
  return "${rc}"
}

cmd_save() {
  cmd_push "$@"
}

cmd_push() {
  parse_save_args "$@" || return $?
  cd "${REPO_ROOT}" || return 1
  assert_git_operable "${REPO_ROOT}" || return 1

  local branch remote targets_desc unpushed sync_rc=0 reachable=1
  branch="$(get_branch)" || return 1
  remote="$(get_remote)"
  echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Quicksave & Push${C_RESET} [$(basename "${REPO_ROOT}") @ ${branch}]"
  # Exported, so that the pre-commit hook of this one commit knows as well
  (( ARG_NO_SHIELD )) && export SYNCALIBUR_DISABLE_SHIELDS="true"

  if (( ARG_DRY_RUN )); then
    echo -e "  ${C_AMBER}✦ --dry-run: nothing is committed or pushed${C_RESET}"
    cmd_check
    return $?
  fi
  are_shields_disabled && echo -e "  ${C_AMBER}⚠ Shields are off: files are not checked for secrets or syntax errors${C_RESET}"

  # 1. Commit
  reattach_undone || true
  commit_for_user ${ARG_MESSAGE:+"${ARG_MESSAGE}"}
  case "${COMMIT_RESULT}" in
    failed)
      record_push_state "FAILED" "commit failed"
      echo -e "  ${C_RED}✕ Committing failed, so nothing was pushed. Details: ${LOG_FILE}${C_RESET}"
      return 1
      ;;
    clean)
      if [[ "${SCOPE}" != "." && -n "$(git status --porcelain -uall 2>/dev/null | head -n 1)" ]]; then
        echo -e "  ${C_AMBER}▲ Nothing new in '${SCOPE}', and that is the only folder that is synced here. There are changes outside it.${C_RESET}"
      else
        echo -e "  ${C_SLATE}• Working tree clean (no new changes to commit)${C_RESET}"
      fi
      ;;
  esac

  if [[ -z "${remote}" && "${AUTO_CREATE_REMOTE}" != "true" ]]; then
    echo -e "  ${C_RED}✕ Not pushed: this repository has no remote.${C_RESET} Add one: git remote add origin <url>"
    return 1
  fi

  # 2. Get the other machines' commits
  if [[ "${BIDIRECTIONAL_SYNC}" == "true" && -n "${remote}" ]]; then
    safe_bidirectional_sync "${remote}" "${branch}" 1 || sync_rc=$?
    case "${sync_rc}" in
      0) ;;
      3) reachable=0 ;; # the push says what is wrong, if there is something to push
      *)
        echo -e "  ${C_RED}✕ Not pushed: the remote has new commits that could not be combined with yours.${C_RESET}"
        echo -e "    ${C_CYAN}syncalibur resolve${C_RESET} shows the files and lets you choose. Your commits are safe."
        return 1
        ;;
    esac
  fi

  if (( ARG_TIDY )); then
    cmd_tidy || echo -e "  ${C_AMBER}▲ Commits were not squashed; pushing them as they are.${C_RESET}"
  fi

  # 3. Push
  unpushed="$(unpushed_count "${remote}" "${branch}")"
  targets_desc="$(describe_push_targets_inline "${remote}")"
  if (( unpushed > 0 )); then
    echo -e "  ${C_CYAN}↗ Pushing ${unpushed} commit(s) -> ${targets_desc}...${C_RESET}"
    record_push_state "PUSHING" "${targets_desc}"
    if ! push_changes "${remote}" "${branch}"; then
      if grep -qs '^PUSHING|' "${PUSH_STATE_FILE}"; then
        record_push_state "FAILED" "push to ${remote} failed"
      fi
      echo -e "  ${C_RED}✕ PUSH FAILED   : your work is committed on this machine, but not on the remote.${C_RESET}"
      return 1
    fi
    record_push_state "IN_SYNC" "${targets_desc}"
    echo -e "  ${C_GREEN}✓ PUSH SUCCESS  : ${branch} -> ${targets_desc}${C_RESET}"
  elif (( reachable )); then
    clear_sync_failure
    record_push_state "IN_SYNC" "${targets_desc}"
    echo -e "  ${C_GREEN}✓ IN SYNC       : nothing to push ('${branch}' is on ${targets_desc}).${C_RESET}"
  else
    echo -e "  ${C_AMBER}▲ Nothing to push. '${remote}' could not be reached to look for new commits.${C_RESET}"
  fi

  if lift_undo_pause; then
    echo -e "  ${C_GREEN}▶ Auto-sync is on again (it was paused by 'undo').${C_RESET}"
  fi
  if [[ "${COMMIT_RESULT}" == "held" ]]; then
    echo -e "  ${C_RED}✕ Nothing new was committed: every changed file was held back.${C_RESET}"
    return 1
  fi
  return 0
}

cmd_commit() {
  parse_save_args "$@" || return $?
  if (( ARG_TIDY )); then
    usage_error "'commit' has no --tidy; run 'syncalibur tidy' afterwards."
    return 2
  fi
  cd "${REPO_ROOT}" || return 1
  assert_git_operable "${REPO_ROOT}" || return 1

  echo -e "${C_CYAN}◈ Syncalibur Local Commit${C_RESET} [$(basename "${REPO_ROOT}") @ $(get_branch)]"
  (( ARG_NO_SHIELD )) && export SYNCALIBUR_DISABLE_SHIELDS="true"
  if (( ARG_DRY_RUN )); then
    cmd_check
    return $?
  fi
  are_shields_disabled && echo -e "  ${C_AMBER}⚠ Shields are off: files are not checked for secrets or syntax errors${C_RESET}"

  reattach_undone || true
  commit_for_user ${ARG_MESSAGE:+"${ARG_MESSAGE}"}
  case "${COMMIT_RESULT}" in
    clean)
      if [[ "${SCOPE}" == "." ]]; then
        echo -e "  ${C_SLATE}• No changes to commit${C_RESET}"
      else
        echo -e "  ${C_SLATE}• No changes to commit in '${SCOPE}', the folder Syncalibur watches${C_RESET}"
      fi
      ;;
    committed) echo -e "  ${C_GREEN}✓ Committed: $(git log -1 --pretty=%h) (not pushed)${C_RESET}" ;;
    held)
      echo -e "  ${C_RED}✕ Nothing was committed: every changed file was held back.${C_RESET}"
      return 1
      ;;
    *)
      echo -e "  ${C_RED}✕ Committing failed. Details: ${LOG_FILE}${C_RESET}"
      return 1
      ;;
  esac
  return 0
}

cmd_tidy() {
  if (( $# > 1 )) || { [[ -n "${1:-}" ]] && ! is_repo_arg "$1"; }; then
    usage_error "'tidy' takes no options."
    return 2
  fi
  cd "${REPO_ROOT}" || return 1
  assert_git_operable "${REPO_ROOT}" || return 1

  local branch
  branch="$(get_branch)" || return 1
  if ! upstream_ref >/dev/null; then
    echo -e "${C_AMBER}▲ '${branch}' is not on a remote yet, so it is unclear which commits may be squashed. Push it once first.${C_RESET}"
    return 1
  fi

  # Only commits that no remote has, whatever branch they are on there. Everything older stays as it is.
  local count old base
  old="$(git rev-parse HEAD)"
  count="$(git rev-list --count HEAD --not --remotes 2>/dev/null)" || return 1
  if (( count <= 1 )); then
    echo -e "  ${C_SLATE}• ${count} unpushed commit(s); nothing to squash.${C_RESET}"
    return 0
  fi
  if [[ -n "$(git rev-list --merges --max-count=1 HEAD --not --remotes)" ]]; then
    echo -e "${C_AMBER}▲ Not squashed: there is a merge among the ${count} unpushed commits. Nothing was changed.${C_RESET}"
    return 1
  fi
  if ! base="$(git rev-parse -q --verify "HEAD~${count}^{commit}")"; then
    echo -e "${C_AMBER}▲ Not squashed: '${branch}' shares no history with the remote. Nothing was changed.${C_RESET}"
    return 1
  fi
  if ! git diff --cached --quiet; then
    echo -e "${C_AMBER}▲ Not squashed: there are staged changes that would end up in the squashed commit. Commit or unstage them first.${C_RESET}"
    return 1
  fi

  echo -e "${C_CYAN}◈ Syncalibur Tidy Squash${C_RESET} [${count} unpushed commits -> 1]"
  local backup
  if ! backup="$(create_backup_ref "refs/syncalibur/backup-HEAD-" HEAD)"; then
    echo -e "  ${C_RED}✕ Could not save a backup of the commits. Nothing was changed.${C_RESET}"
    return 1
  fi

  # The engine writes the message from what is staged, so HEAD has to step back while it looks
  local title body new
  body="$(printf 'Squashed %d commits:\n%s' "${count}" "$(git log --pretty=format:'- %s' "${base}..HEAD")")"
  title="$(
    trap 'git reset -q --soft "${old}" 2>/dev/null; exit 1' INT TERM HUP
    if ensure_go_engine && git reset -q --soft "${base}" 2>/dev/null; then
      "${GO_ENGINE_BIN}" commit-msg "${REPO_ROOT}" 2>/dev/null | head -n 1
      # Only if nobody (the daemon) committed in between
      [[ "$(git rev-parse HEAD)" == "${base}" ]] && git reset -q --soft "${old}"
    fi
  )"
  [[ -n "${title}" ]] || title="chore: ${count} small commits"
  if ! new="$(create_commit "${old}^{tree}" "${base}" "${title}" "${body}")" \
    || ! git update-ref -m "syncalibur tidy" HEAD "${new}" "${old}"; then
    echo -e "  ${C_RED}✕ Not squashed: git could not write the new commit. Your commits are at ${backup}${C_RESET}"
    return 1
  fi
  echo -e "  ${C_GREEN}✓ Squashed ${count} commits -> ${title}${C_RESET}"
  echo -e "  ${C_SLATE}To get the single commits back before the push: git reset --soft ${backup}${C_RESET}"
}

cmd_checkpoint() {
  local action="list" arg
  for arg in "$@"; do
    case "${arg}" in
      save | create) action="save" ;;
      list | --list) action="list" ;;
      *) is_repo_arg "${arg}" || { usage_error "'checkpoint' does not know '${arg}' (list, save)."; return 2; } ;;
    esac
  done
  cd "${REPO_ROOT}" || return 1

  if [[ "${action}" == "save" ]]; then
    local ref
    if ! git rev-parse -q --verify HEAD >/dev/null 2>&1; then
      echo -e "${C_RED}✕ No commit yet, so there is nothing to save a checkpoint of.${C_RESET}" >&2
      return 1
    fi
    if ! ref="$(create_backup_ref "refs/syncalibur/checkpoint-" HEAD)"; then
      echo -e "${C_RED}✕ Could not create the checkpoint.${C_RESET}" >&2
      return 1
    fi
    echo -e "${C_GREEN}✓ Checkpoint created:${C_RESET} ${ref} [$(git log -1 --pretty=format:'%h - %s' HEAD)]"
    [[ -n "$(git status --porcelain 2>/dev/null)" ]] \
      && echo -e "  ${C_SLATE}It holds the last commit, not your uncommitted changes.${C_RESET}"
    return 0
  fi

  echo -e "${C_CYAN}◈ Syncalibur Safety Checkpoints (Time Machine)${C_RESET} [$(basename "${REPO_ROOT}")]"
  # Commit dates say nothing about when a checkpoint was made; the names start with the time
  local -a rows=()
  local row name stamp sha subject kind shown=0
  while IFS= read -r row; do
    [[ -n "${row}" ]] && rows+=("${row}")
  done < <(
    git for-each-ref --format='%(refname) %(objectname:short) %(contents:subject)' refs/syncalibur/ 2>/dev/null \
      | while IFS=' ' read -r name sha subject; do
        # Bookkeeping, not a state somebody would want back
        if [[ "${name}" == refs/syncalibur/pushed/* || "${name}" == refs/syncalibur/upstream/* \
          || "${name}" == refs/syncalibur/pr/* || "${name}" == refs/syncalibur/pre-pull ]]; then
          continue
        fi
        stamp="${name##*/}"
        stamp="${stamp#checkpoint-}" stamp="${stamp#backup-HEAD-}" stamp="${stamp#backup-resolve-}" stamp="${stamp#redo-}"
        printf '%s %s %s %s\n' "${stamp:0:10}" "${name}" "${sha}" "${subject}"
      done | sort -s -k1,1rn -k2,2r
  )
  if (( ${#rows[@]} == 0 )); then
    echo -e "  ${C_SLATE}• No checkpoints yet. Every auto-commit, 'tidy', 'undo' and 'syncalibur checkpoint save' makes one.${C_RESET}"
    return 0
  fi
  for row in "${rows[@]}"; do
    shown=$(( shown + 1 ))
    (( shown > 15 )) && break
    IFS=' ' read -r stamp name sha subject <<< "${row}"
    case "${name}" in
      */timeline/*) kind="auto-commit" ;;
      */checkpoint-*) kind="saved by you" ;;
      */backup-HEAD-*) kind="before tidy" ;;
      */backup-resolve-*) kind="before resolve" ;;
      */redo-*) kind="undone" ;;
      */rescue/*) kind="rescued files" ;;
      */before-rewrite/*) kind="before force-push" ;;
      *) kind="other" ;;
    esac
    printf '  [%s] %s %-17s %s %s\n' "${shown}" "$(epoch_to_text "${stamp}")" "${kind}" "${sha}" "${subject}"
  done
  (( ${#rows[@]} > 15 )) && echo -e "  ${C_SLATE}... and $(( ${#rows[@]} - 15 )) older${C_RESET}"
  echo -e "  ${C_SLATE}Look at one: git show <id>. Get a file back from it: git checkout <id> -- <file>${C_RESET}"
}

epoch_to_text() {
  date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || date -r "$1" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$1"
}

cmd_undo() {
  local steps="" revert=0 arg
  for arg in "$@"; do
    case "${arg}" in
      --revert) revert=1 ;;
      *)
        if [[ "${arg}" =~ ^[0-9]{1,6}$ ]] && [[ -z "${steps}" ]] && (( 10#${arg} > 0 )); then
          steps=$(( 10#${arg} ))
        elif [[ "${arg}" =~ ^[0-9]+$ ]] || ! is_repo_arg "${arg}"; then
          usage_error "'undo' takes a number of commits (1 or more) and --revert, not '${arg}'."
          return 2
        fi
        ;;
    esac
  done
  cd "${REPO_ROOT}" || return 1
  assert_git_operable "${REPO_ROOT}" || return 1

  if (( revert )); then
    undo_with_revert "${steps}"
    return $?
  fi
  steps="${steps:-1}"

  local old target upstream="" base paused_here=0 redo_ref
  # Pause first: the daemon must not commit between looking at HEAD and moving it
  if [[ ! -f "${PAUSE_FILE}" ]]; then
    printf 'undo\n' > "${PAUSE_FILE}" && paused_here=1
  fi
  old="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"
  if ! target="$(git rev-parse -q --verify "HEAD~${steps}^{commit}" 2>/dev/null)"; then
    (( paused_here )) && rm -f "${PAUSE_FILE}"
    echo -e "${C_AMBER}▲ Cannot undo ${steps} commit(s): the history has no commit before that. Nothing was changed.${C_RESET}"
    return 1
  fi

  echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Time Machine Undo${C_RESET} [${steps} commit(s): $(git rev-parse --short "${old}") ➔ $(git rev-parse --short "${target}")]"
  git log --pretty=format:'  - %h %s' "${target}..${old}" | head -n 10
  echo

  if ! redo_ref="$(create_backup_ref "refs/syncalibur/redo-" "${old}")" || ! git reset -q --soft "${target}"; then
    [[ -n "${redo_ref}" ]] && git update-ref -d "${redo_ref}" 2>/dev/null
    (( paused_here )) && rm -f "${PAUSE_FILE}"
    echo -e "  ${C_RED}✕ Undo failed. Nothing was changed.${C_RESET}"
    return 1
  fi

  # The undone commits that are on the remote: the newest one is where 'resume' has to go back to
  local undone_file="${GIT_DIR}/syncalibur.undone" on_remote=""
  if upstream="$(upstream_ref)" && base="$(git merge-base "${old}" "${upstream}" 2>/dev/null)"; then
    if [[ "${base}" != "${target}" ]] && git merge-base --is-ancestor "${target}" "${base}"; then
      on_remote="${base}"
    fi
    # A second undo: the first one's commit is newer, keep it
    local earlier
    earlier="$(head -n 1 "${undone_file}" 2>/dev/null || true)"
    if [[ -n "${earlier}" ]] && git merge-base --is-ancestor "${old}" "${earlier}" 2>/dev/null \
      && git merge-base --is-ancestor "${earlier}" "${upstream}" 2>/dev/null; then
      on_remote="${earlier}"
    fi
  fi
  if [[ -n "${on_remote}" ]]; then
    atomic_write_file "${undone_file}" "${on_remote}"
    atomic_write_file "${GIT_DIR}/syncalibur.undone_at" "${target} $(get_branch)"
  else
    rm -f "${undone_file}" "${GIT_DIR}/syncalibur.undone_at"
  fi

  echo -e "  ${C_GREEN}✓ Rolled back. Your files are unchanged; the undone changes are staged.${C_RESET}"
  echo -e "  ${C_SLATE}'syncalibur redo' brings the commit(s) back.${C_RESET}"
  if [[ -n "${on_remote}" ]]; then
    echo -e "  ${C_AMBER}▲ These commits are already on the remote, and this undo does not remove them there.${C_RESET}"
    echo -e "    'syncalibur resume' goes back to them and commits your new edits on top."
    echo -e "    'syncalibur undo --revert' takes them back everywhere, with a new commit."
  fi
  echo -e "  ${C_AMBER}⏸ Auto-sync is paused.${C_RESET} 'syncalibur resume' turns it on again."
}

# Takes the last N commits back with a new commit, so the other machines get it too.
undo_with_revert() {
  local steps="$1" old target new count subject tip
  if ! git diff --cached --quiet && [[ ! -f "${GIT_DIR}/syncalibur.undone" ]]; then
    echo -e "${C_AMBER}▲ There are staged changes. Run 'syncalibur save' or unstage them first. Nothing was changed.${C_RESET}"
    return 1
  fi

  # After a plain undo, "take them back" means the commits that were undone
  if [[ -f "${GIT_DIR}/syncalibur.undone" ]]; then
    old="$(git rev-parse HEAD)"
    tip="$(head -n 1 "${GIT_DIR}/syncalibur.undone")"
    count="$(git rev-list --count --first-parent "${old}..${tip}" 2>/dev/null || echo 0)"
    if ! git diff --cached --quiet "${tip}" 2>/dev/null; then
      echo -e "${C_AMBER}▲ There are staged changes besides the undone commits. Run 'syncalibur redo' first, then 'syncalibur undo --revert N'. Nothing was changed.${C_RESET}"
      return 1
    fi
    if reattach_undone; then
      steps="${steps:-${count}}"
      (( steps > 0 )) || steps=1
    fi
    if ! git diff --cached --quiet; then
      echo -e "${C_AMBER}▲ There are staged changes. Run 'syncalibur save' or unstage them first.${C_RESET}"
      return 1
    fi
  fi
  steps="${steps:-1}"

  old="$(git rev-parse -q --verify HEAD)" || return 1
  if ! target="$(git rev-parse -q --verify "HEAD~${steps}^{commit}" 2>/dev/null)"; then
    echo -e "${C_AMBER}▲ Cannot take back ${steps} commit(s): the history has no commit before that. Nothing was changed.${C_RESET}"
    return 1
  fi
  echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Undo (new commit)${C_RESET} [taking back ${steps} commit(s)]"
  git log --first-parent --pretty=format:'  - %h %s' "${target}..${old}" | head -n 10
  echo

  if (( steps == 1 )); then
    subject="Revert \"$(git log -1 --pretty=%s "${old}")\""
  else
    subject="Revert the last ${steps} commits"
  fi
  # Taking back the newest N commits gives exactly the files of HEAD~N. A fast-forward to that commit is all or
  # nothing: git refuses if it would overwrite an uncommitted edit.
  local out
  if ! new="$(create_commit "${target}^{tree}" "${old}" "${subject}" \
    "$(printf 'This takes back:\n%s' "$(git log --first-parent --pretty=format:'- %h %s' "${target}..${old}")")")"; then
    echo -e "  ${C_RED}✕ Git could not write the new commit. Nothing was changed.${C_RESET}"
    return 1
  fi
  if ! out="$(git merge --ff-only "${new}" 2>&1)"; then
    printf '%s\n' "${out}" | sed 's/^/    /'
    echo -e "  ${C_RED}✕ Not taken back: you have uncommitted edits in the same files. Run 'syncalibur save' first.${C_RESET}"
    return 1
  fi
  record_timeline_checkpoint 2>/dev/null || true
  echo -e "  ${C_GREEN}✓ Taken back in commit $(git rev-parse --short HEAD): ${subject}${C_RESET}"

  lift_undo_pause || true
  if [[ -f "${PAUSE_FILE}" ]]; then
    echo -e "  ${C_AMBER}⏸ Auto-sync is paused, so it is not pushed yet.${C_RESET} 'syncalibur save' pushes it now."
  elif daemon_pid >/dev/null && [[ "$(resolve_current_repo_mode "${REPO_ROOT}")" == "autopilot" ]]; then
    touch "${SYNC_TRIGGER_FILE}"
    echo -e "  ${C_SLATE}The running daemon pushes it now.${C_RESET}"
  else
    echo -e "  ${C_AMBER}▲ Not pushed yet.${C_RESET} 'syncalibur save' pushes it."
  fi
}

cmd_redo() {
  local list_mode=0 steps="" arg
  for arg in "$@"; do
    case "${arg}" in
      --list | -l | list) list_mode=1 ;;
      *)
        if [[ "${arg}" =~ ^[0-9]{1,6}$ ]] && [[ -z "${steps}" ]] && (( 10#${arg} > 0 )); then
          steps=$(( 10#${arg} ))
        elif [[ "${arg}" =~ ^[0-9]+$ ]] || ! is_repo_arg "${arg}"; then
          usage_error "'redo' takes a number (1 or more) or --list, not '${arg}'."
          return 2
        fi
        ;;
    esac
  done
  steps="${steps:-1}"
  cd "${REPO_ROOT}" || return 1

  # Newest undo first. Refs that HEAD already contains are done with.
  local -a refs=()
  local ref head
  head="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"
  while IFS= read -r ref; do
    [[ -z "${ref}" ]] && continue
    [[ -n "${head}" ]] && git merge-base --is-ancestor "${ref}" "${head}" 2>/dev/null && continue
    refs+=("${ref}")
  done < <(git for-each-ref --sort=-refname --format='%(refname)' 'refs/syncalibur/redo-*' 2>/dev/null)

  if (( list_mode )); then
    echo -e "${C_CYAN}${C_BOLD}◈ Undone commits, newest undo first:${C_RESET}"
    local count=0
    for ref in ${refs[@]+"${refs[@]}"}; do
      count=$(( count + 1 ))
      printf '  [%s] %s\n' "${count}" "$(git log -1 --pretty=format:'%h - %s' "${ref}")"
    done
    (( count > 0 )) || echo -e "  ${C_SLATE}(nothing to redo)${C_RESET}"
    return 0
  fi

  assert_git_operable "${REPO_ROOT}" || return 1
  if (( ${#refs[@]} < steps )); then
    echo -e "${C_AMBER}▲ Cannot redo: there are ${#refs[@]} undo(s) to bring back.${C_RESET} 'syncalibur redo --list' shows them."
    return 1
  fi
  local target_ref="${refs[steps - 1]}" target_sha
  target_sha="$(git rev-parse --short "${target_ref}")"
  if ! git merge-base --is-ancestor "${head}" "${target_ref}" 2>/dev/null; then
    echo -e "${C_AMBER}▲ Not redone: there are new commits since that undo, and going back would drop them.${C_RESET}"
    echo -e "  The undone work is safe in commit ${target_sha}. To bring it in as well: git merge ${target_sha}"
    return 1
  fi

  echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Time Machine Redo${C_RESET} [$(git rev-parse --short HEAD) ➔ ${target_sha}]"
  if ! git reset -q --soft "${target_ref}"; then
    echo -e "${C_RED}✕ Redo failed. Nothing was changed.${C_RESET}"
    return 1
  fi
  local i
  for (( i = 0; i < steps; i++ )); do
    git update-ref -d "${refs[i]}" 2>/dev/null || true
  done
  record_timeline_checkpoint 2>/dev/null || true
  echo -e "  ${C_GREEN}✓ Back at ${target_sha}. Your files are unchanged.${C_RESET}"

  local undone_file="${GIT_DIR}/syncalibur.undone" undone
  undone="$(head -n 1 "${undone_file}" 2>/dev/null || true)"
  if [[ -n "${undone}" ]]; then
    if git merge-base --is-ancestor "${undone}" HEAD 2>/dev/null; then
      rm -f "${undone_file}" "${GIT_DIR}/syncalibur.undone_at"
    else
      atomic_write_file "${GIT_DIR}/syncalibur.undone_at" "$(git rev-parse HEAD) $(get_branch)"
    fi
  fi

  if (( ${#refs[@]} > steps )) && git merge-base --is-ancestor HEAD "${refs[steps]}" 2>/dev/null; then
    echo -e "  ${C_SLATE}There is an earlier undo as well; 'syncalibur redo' brings that back too.${C_RESET}"
    if [[ -f "${PAUSE_FILE}" ]]; then
      echo -e "  ${C_AMBER}⏸ Auto-sync stays paused.${C_RESET} 'syncalibur resume' turns it on."
    fi
  elif lift_undo_pause; then
    echo -e "  ${C_GREEN}▶ Auto-sync is on again (it was paused by 'undo').${C_RESET}"
  elif [[ -f "${PAUSE_FILE}" ]]; then
    echo -e "  ${C_AMBER}⏸ Auto-sync is still paused, as you asked.${C_RESET} 'syncalibur resume' turns it on."
  fi
  return 0
}

cmd_prompt() {
  # Outside a repository a shell prompt has nothing to show
  local arg
  for arg in "$@"; do
    [[ "${arg}" == --repo=* ]] && COMMAND_REPO="${arg#--repo=}"
  done
  [[ -n "${COMMAND_REPO}" ]] || return 0
  if ensure_go_engine 2>/dev/null; then
    local -a args=()
    for arg in "$@"; do
      [[ "${arg}" == -* ]] && args+=("${arg}")
    done
    "${GO_ENGINE_BIN}" prompt "${REPO_ROOT}" ${args[@]+"${args[@]}"}
  else
    echo "[⚡]"
  fi
}

cmd_pull() {
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --abort | abort) cmd_abort; return $? ;;
      *) is_repo_arg "${arg}" || { usage_error "'pull' does not know '${arg}'."; return 2; } ;;
    esac
  done
  cd "${REPO_ROOT}" || return 1

  # A conflict that is only about .syncalibur itself is merged automatically
  auto_resolve_config_conflicts "${REPO_ROOT}" >/dev/null 2>&1 || true
  assert_git_operable "${REPO_ROOT}" || return 1

  local remote source branch before started_at rc=0 upstream got=0
  remote="$(get_remote)"
  branch="$(get_branch)" || return 1
  echo -e "${C_CYAN}◈ Syncalibur Safe Pull${C_RESET} [$(basename "${REPO_ROOT}") @ ${branch}]"
  if [[ -z "${remote}" ]]; then
    echo -e "  ${C_RED}✕ Nothing to pull from: this repository has no remote.${C_RESET} Add one: git remote add origin <url>"
    return 1
  fi
  source="$(sync_remote)/${branch}"
  before="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"
  if [[ -z "${before}" ]]; then
    echo -e "  ${C_RED}✕ This repository has no commits yet.${C_RESET} Get the first ones with: git pull ${source/\// }"
    return 1
  fi

  # One-way mode is about the background sync; this was asked for
  BIDIRECTIONAL_SYNC="true"
  # Again when a commit was made meanwhile
  for _ in 1 2 3; do
    rc=0
    started_at="$(git rev-parse HEAD)"
    safe_bidirectional_sync "${remote}" "${branch}" 1 || rc=$?
    (( rc == 3 )) && [[ "$(git rev-parse HEAD)" != "${started_at}" ]] || break
  done
  if (( rc == 1 )) && auto_resolve_config_conflicts "${REPO_ROOT}"; then
    rc=0
  fi
  case "${rc}" in
    0) ;;
    3)
      echo -e "  ${C_RED}✕ Could not check for new commits: '${source%%/*}' is not reachable, or refused the login. Nothing was changed.${C_RESET}"
      return 1
      ;;
    *)
      echo -e "  ${C_RED}✕ Not pulled: the remote has new commits that could not be combined with yours.${C_RESET}"
      echo -e "    ${C_CYAN}syncalibur resolve${C_RESET} shows the files and lets you choose. Your commits are safe."
      return 1
      ;;
  esac

  if ! upstream="$(upstream_ref)"; then
    echo -e "  ${C_SLATE}• '${branch}' is not on the remote yet; nothing to pull.${C_RESET}"
    return 0
  fi
  if ! git merge-base --is-ancestor "${upstream}" HEAD; then
    echo -e "  ${C_RED}✕ Not pulled: '${source}' has commits that are not here yet. Details: ${LOG_FILE}${C_RESET}"
    return 1
  fi
  got="$(git rev-list --count "${before}..${upstream}" 2>/dev/null || echo 0)"
  if (( got == 0 )); then
    echo -e "  ${C_GREEN}✓ Up to date with '${source}'.${C_RESET}"
    return 0
  fi
  if [[ -f "${REPO_ROOT}/.gitmodules" ]] && ! git submodule update --init --recursive >/dev/null 2>&1; then
    echo -e "  ${C_AMBER}▲ Pulled, but updating the submodules failed. Run: git submodule update --init --recursive${C_RESET}"
    return 1
  fi
  echo -e "  ${C_GREEN}✓ Pulled ${got} commit(s) from '${source}'.${C_RESET}"
}

cmd_shield() {
  local action="" arg
  for arg in "$@"; do
    case "${arg}" in
      on | enable | arm) action="on" ;;
      off | disable | disarm) action="off" ;;
      toggle) action="toggle" ;;
      status) action="status" ;;
      *) is_repo_arg "${arg}" || { usage_error "'shield' does not know '${arg}' (on, off, toggle, status)."; return 2; } ;;
    esac
  done

  local name
  name="$(basename "${REPO_ROOT}")"
  if [[ "${action}" == "toggle" ]]; then
    if [[ -f "${SHIELD_DISABLE_FILE}" ]]; then action="on"; else action="off"; fi
  fi
  case "${action}" in
    off)
      if ! : > "${SHIELD_DISABLE_FILE}"; then
        echo -e "${C_RED}✕ Could not write ${SHIELD_DISABLE_FILE}${C_RESET}" >&2
        return 1
      fi
      echo -e "${C_AMBER}⚠  Shields are OFF for ${name}${C_RESET}"
      echo -e "   Files are committed and pushed without looking for passwords, keys or syntax errors."
      echo -e "   ${C_SLATE}'syncalibur shield on' turns them on again. For a single commit, use 'syncalibur save --no-shield'.${C_RESET}"
      ;;
    on)
      rm -f "${SHIELD_DISABLE_FILE}"
      if are_shields_disabled "${REPO_ROOT}"; then
        echo -e "${C_AMBER}⚠  Shields are still OFF for ${name}: a setting in ${CONFIG_FILE:-the environment} (SYNCALIBUR_SECRET_SHIELD, SYNCALIBUR_SHIELD or SYNCALIBUR_DISABLE_SHIELDS) turns them off.${C_RESET}"
        return 1
      fi
      echo -e "${C_GREEN}⛨  Shields are ON for ${name}${C_RESET}"
      echo -e "   ${C_SLATE}Files with passwords, keys or syntax errors are held back; the others keep syncing.${C_RESET}"
      ;;
    *)
      if are_shields_disabled "${REPO_ROOT}"; then
        echo -e "${C_AMBER}⚠  Shields: OFF${C_RESET} [${name}] ${C_SLATE}(files are not checked for secrets or syntax errors)${C_RESET}"
      else
        echo -e "${C_GREEN}⛨  Shields: ON${C_RESET} [${name}] ${C_SLATE}(files with secrets or syntax errors are held back)${C_RESET}"
      fi
      ;;
  esac
}

# The MODE value in a config file, as written; empty when there is none
config_file_mode() {
  local file="$1" line found=""
  [[ -f "${file}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?(SYNCALIBUR_)?[Mm][Oo][Dd][Ee][[:space:]]*=[[:space:]]*[\"\']?([A-Za-z0-9_-]+) ]]; then
      found="${BASH_REMATCH[3]}"
    fi
  done < "${file}"
  printf '%s' "${found}"
}

# Prints "<value>|<where it comes from>". First match wins: this machine's own setting (.git/config), the
# repository's file, repos.list, the environment, the global config.
find_repo_mode() {
  local repo="$1" value cfg
  value="$(git -C "${repo}" config --local --get syncalibur.mode 2>/dev/null || true)"
  [[ -n "${value}" ]] && { printf '%s|%s\n' "${value}" "this machine only (.git/config)"; return 0; }
  for cfg in .syncalibur .syncalibur.env syncalibur.env; do
    value="$(config_file_mode "${repo}/${cfg}")"
    [[ -n "${value}" ]] && { printf '%s|%s\n' "${value}" "${cfg} in the repository"; return 0; }
  done
  fleet_lookup "${repo}" && value="${FLEET_MODE}"
  [[ -n "${value}" ]] && { printf '%s|%s\n' "${value}" "${FLEET_LIST_FILE}"; return 0; }
  # Exported = really from the environment. Otherwise it is a copy of a config file from when this process started.
  if [[ -n "${SYNCALIBUR_MODE:-}" && "$(declare -p SYNCALIBUR_MODE 2>/dev/null)" =~ ^declare\ -[a-z]*x ]]; then
    printf '%s|%s\n' "${SYNCALIBUR_MODE}" "the environment (SYNCALIBUR_MODE)"
    return 0
  fi
  value="$(config_file_mode "${CONFIG_FILE:-/dev/null}")"
  [[ -n "${value}" ]] && { printf '%s|%s\n' "${value}" "${CONFIG_FILE}"; return 0; }
  printf 'autopilot|default\n'
}

resolve_current_repo_mode() {
  local found
  found="$(find_repo_mode "${1:-${REPO_ROOT}}")"
  case "${found%%|*}" in
    [Mm][Aa][Nn][Uu][Aa][Ll] | idle | sentinel) printf '%s\n' "manual" ;;
    *) printf '%s\n' "autopilot" ;;
  esac
}

cmd_mode() {
  local target="" where="repo" show=0 arg
  for arg in "$@"; do
    case "${arg}" in
      --global | -g) where="global" ;;
      --local) where="local" ;;
      status) show=1 ;;
      autopilot) target="autopilot" ;;
      manual | idle | sentinel) target="manual" ;;
      *)
        is_repo_path_arg "${arg}" && continue
        usage_error "'${arg}' is not a mode. Use: syncalibur mode autopilot | manual | status"
        return 2
        ;;
    esac
  done
  cd "${REPO_ROOT}" || return 1

  local found value
  if [[ -z "${target}" ]] || (( show )); then
    found="$(find_repo_mode "${REPO_ROOT}")"
    value="${found%%|*}"
    echo -e "${C_CYAN}◈ Syncalibur Mode${C_RESET} [$(basename "${REPO_ROOT}")]"
    echo -e "  Mode : ${C_BOLD}$(resolve_current_repo_mode "${REPO_ROOT}")${C_RESET} ${C_SLATE}(from: ${found#*|})${C_RESET}"
    case "${value}" in
      autopilot | manual | idle | sentinel) ;;
      *) echo -e "  ${C_AMBER}▲ '${value}' is not a mode that exists, so autopilot is used.${C_RESET}" ;;
    esac
    echo ""
    echo "  autopilot  commits and pushes on its own, and pulls what other machines pushed"
    echo "  manual     does nothing in the background; 'syncalibur save [msg]' commits and pushes"
    echo ""
    echo -e "  Change it : ${C_GOLD}syncalibur mode autopilot | manual${C_RESET}   for this repository, on all your machines"
    echo -e "              ${C_GOLD}  ... --local${C_RESET}                     on this machine only"
    echo -e "              ${C_GOLD}  ... --global${C_RESET}                    the default for repositories without their own setting"
    return 0
  fi

  case "${where}" in
    global)
      if [[ -z "${CONFIG_FILE}" || ! -f "${CONFIG_FILE}" || "$(basename "${CONFIG_FILE}")" == "syncalibur.env.example" ]]; then
        echo -e "${C_RED}✕ There is no global config file yet. Run 'syncalibur install' first.${C_RESET}" >&2
        return 1
      fi
      write_config_mode "${CONFIG_FILE}" "SYNCALIBUR_MODE" "${target}" || return 1
      echo -e "${C_GREEN}✓ Default mode is now '${target}' (${CONFIG_FILE}).${C_RESET}"
      ;;
    local)
      git config --local syncalibur.mode "${target}" || return 1
      echo -e "${C_GREEN}✓ Mode is now '${target}' for $(basename "${REPO_ROOT}"), on this machine only.${C_RESET}"
      ;;
    *)
      write_config_mode "${REPO_ROOT}/.syncalibur" "MODE" "${target}" || return 1
      echo -e "${C_GREEN}✓ Mode is now '${target}' for $(basename "${REPO_ROOT}") (.syncalibur).${C_RESET}"
      if git config --local --get syncalibur.mode >/dev/null 2>&1; then
        git config --local --unset-all syncalibur.mode
        echo -e "  ${C_SLATE}This machine's own setting (--local) was removed, so that the new one counts.${C_RESET}"
      fi
      if ! git check-ignore -q .syncalibur 2>/dev/null; then
        echo -e "  ${C_AMBER}▲ .syncalibur is synced like any other file, so this changes your other machines too.${C_RESET}"
        echo -e "    ${C_SLATE}Only here? 'syncalibur mode ${target} --local', and undo the change to .syncalibur.${C_RESET}"
      fi
      ;;
  esac
  found="$(find_repo_mode "${REPO_ROOT}")"
  if [[ "$(resolve_current_repo_mode "${REPO_ROOT}")" != "${target}" ]]; then
    echo -e "  ${C_AMBER}▲ $(basename "${REPO_ROOT}") stays in '${found%%|*}': that comes from ${found#*|}.${C_RESET}"
  elif daemon_is_running; then
    echo -e "  ${C_SLATE}The running daemon picks it up within a few seconds.${C_RESET}"
  fi
}

# Sets the mode in a config file: replaces the line that is there, or adds one
write_config_mode() {
  local file="$1" key="$2" value="$3" line content="" written=0
  if [[ -f "${file}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?(SYNCALIBUR_)?[Mm][Oo][Dd][Ee][[:space:]]*= ]]; then
        (( written )) && continue
        line="${key}=\"${value}\""
        written=1
      fi
      content+="${line}"$'\n'
    done < "${file}"
  else
    content="# Syncalibur per-repository configuration"$'\n'
  fi
  (( written )) || content+="${key}=\"${value}\""$'\n'
  # Written in place: the file may be a symlink, and its permissions matter (it can hold tokens)
  if ! printf '%s' "${content}" > "${file}"; then
    echo -e "${C_RED}✕ Could not write ${file}${C_RESET}" >&2
    return 1
  fi
}

# Prints a hook file without Syncalibur's own part. Prints nothing if nothing else is in there.
hook_without_ours() {
  awk '
    /^# --- BEGIN SYNCALIBUR / { ours = 1 }
    ! ours { text = text $0 "\n"; if ($0 !~ /^#!/ && $0 !~ /^[[:space:]]*$/) other = 1 }
    /^# --- END SYNCALIBUR / { ours = 0 }
    END { if (other) printf "%s", text }
  ' "$1"
}

hook_is_ours() { grep -qs '^# --- BEGIN SYNCALIBUR ' "$1"; }

print_hook() {
  local name="$1" known_path="$2"
  cat << 'HOOK_EOF'
#!/usr/bin/env bash
HOOK_EOF
  printf '# --- BEGIN SYNCALIBUR %s HOOK ---\n' "$(printf '%s' "${name}" | tr '[:lower:]' '[:upper:]')"
  cat << 'HOOK_EOF'
# Written by 'syncalibur hook install'; 'syncalibur hook uninstall' removes it and restores the previous hook.
previous="$0.pre-syncalibur"
if [ -x "${previous}" ]; then
  "${previous}" "$@" || exit $?
fi
HOOK_EOF
  printf 'syncalibur=%q\n' "${known_path}"
  cat << 'HOOK_EOF'
[ -x "${syncalibur}" ] || syncalibur="$(command -v syncalibur 2>/dev/null)"
[ -x "${syncalibur}" ] || syncalibur="${HOME}/.local/bin/syncalibur"
HOOK_EOF
  if [[ "${name}" == "pre-commit" ]]; then
    cat << 'HOOK_EOF'
if [ -x "${syncalibur}" ]; then
  "${syncalibur}" check --staged >&2
  result=$?
else
  result=127
fi
case "${result}" in
  0 | 4) ;;
  126 | 127) echo "▲ Syncalibur was not found: this commit was NOT checked for secrets." >&2 ;;
  2 | 3)
    echo "✕ Commit stopped by Syncalibur: fix the files above, or skip the check with 'git commit --no-verify'." >&2
    exit 1
    ;;
  *)
    echo "✕ Commit stopped: Syncalibur could not check the files (see above). Skip the check with 'git commit --no-verify'." >&2
    exit 1
    ;;
esac
HOOK_EOF
  else
    cat << 'HOOK_EOF'
# Only for a commit without a message of its own (-m, a merge, a template...)
if [ -z "$2" ] && [ -x "${syncalibur}" ]; then
  if suggestion="$("${syncalibur}" commit-msg 2>/dev/null)" && [ -n "${suggestion}" ]; then
    template="$(cat "$1")"
    printf '%s\n%s\n' "${suggestion}" "${template}" > "$1"
  fi
fi
HOOK_EOF
  fi
  printf '# --- END SYNCALIBUR %s HOOK ---\n' "$(printf '%s' "${name}" | tr '[:lower:]' '[:upper:]')"
}

# Puts our hook in place. A hook that is there already is kept as <hook>.pre-syncalibur and still runs first.
install_hook() {
  local file="$1" known_path="$2" previous="$1.pre-syncalibur" tmp others
  if [[ -e "${file}" || -L "${file}" ]]; then
    if ! hook_is_ours "${file}"; then
      if [[ -e "${previous}" || -L "${previous}" ]]; then
        echo -e "  ${C_RED}✕ $(basename "${file}"): there is a hook of yours and an older one kept as $(basename "${previous}"). Combine them into one, then try again.${C_RESET}" >&2
        return 1
      fi
      mv "${file}" "${previous}" || return 1
      echo -e "  ${C_SLATE}Your own $(basename "${file}") hook is kept as $(basename "${previous}") and runs first.${C_RESET}"
    else
      # Older versions wrote only the marked part; anything else in the file is the user's
      others="$(hook_without_ours "${file}")"
      if [[ -n "${others}" && ! -e "${previous}" ]]; then
        printf '%s\n' "${others}" > "${previous}" && chmod +x "${previous}" || return 1
      fi
    fi
  fi
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  # mv, not a write into the file: it may be a symlink to a script of the user's
  if print_hook "$(basename "${file}")" "${known_path}" > "${tmp}" && chmod 755 "${tmp}" && mv -f "${tmp}" "${file}"; then
    return 0
  fi
  rm -f "${tmp}"
  return 1
}

uninstall_hook() {
  local file="$1" previous="$1.pre-syncalibur" others
  if [[ ! -e "${file}" && ! -L "${file}" ]]; then
    echo -e "  ${C_SLATE}○ $(basename "${file}"): not installed${C_RESET}"
  elif ! hook_is_ours "${file}"; then
    echo -e "  ${C_AMBER}▲ $(basename "${file}"): not Syncalibur's, left alone${C_RESET}"
    return 0
  else
    others="$(hook_without_ours "${file}")"
    rm -f "${file}" || return 1
    if [[ -n "${others}" && ! -e "${previous}" ]]; then
      printf '%s\n' "${others}" > "${file}" && chmod +x "${file}" || return 1
    fi
    echo -e "  ${C_GREEN}✓ $(basename "${file}"): removed${C_RESET}"
  fi
  if [[ -e "${previous}" || -L "${previous}" ]] && [[ ! -e "${file}" ]]; then
    mv "${previous}" "${file}" || return 1
    echo -e "  ${C_GREEN}✓ $(basename "${file}"): your own hook is back${C_RESET}"
  fi
}

cmd_hook() {
  local action="status" force=0 arg
  for arg in "$@"; do
    case "${arg}" in
      install | uninstall | status) action="${arg}" ;;
      --force) force=1 ;;
      *) is_repo_path_arg "${arg}" || { usage_error "'hook' does not know '${arg}' (install, uninstall, status)."; return 2; } ;;
    esac
  done
  cd "${REPO_ROOT}" || return 1

  local hooks_dir common inside=0 name rc=0
  hooks_dir="$(git rev-parse --git-path hooks)" || return 1
  [[ "${hooks_dir}" == /* ]] || hooks_dir="${REPO_ROOT}/${hooks_dir}"
  hooks_dir="$(resolve_path "${hooks_dir}")"
  common="$(resolve_path "${GIT_COMMON_DIR}")"
  case "${hooks_dir}/" in
    "${common}"/*) inside=2 ;;
    "${REPO_ROOT}"/*) inside=1 ;;
  esac
  if [[ "${action}" != "status" ]] && (( ! inside && ! force )); then
    echo -e "${C_RED}✕ Git takes this repository's hooks from ${hooks_dir:-another folder} (core.hooksPath), which other repositories may use too.${C_RESET}" >&2
    echo "  Nothing was changed. To do it anyway: syncalibur hook ${action} --force" >&2
    return 1
  fi

  case "${action}" in
    install)
      mkdir -p "${hooks_dir}" || return 1
      # A hooks folder that is part of the repository gets shared: keep this machine's paths out of it
      local known_path="${SCRIPT_PATH}"
      (( inside == 1 )) && known_path=""
      for name in pre-commit prepare-commit-msg; do
        install_hook "${hooks_dir}/${name}" "${known_path}" || rc=1
      done
      if (( rc != 0 )); then
        echo -e "${C_RED}✕ The hooks are not (all) installed.${C_RESET}" >&2
        return 1
      fi
      echo -e "${C_GREEN}✓ Git hooks installed in ${hooks_dir}${C_RESET}"
      echo -e "  • ${C_CYAN}pre-commit${C_RESET}          stops a commit with secrets, syntax errors or conflict markers"
      echo -e "  • ${C_CYAN}prepare-commit-msg${C_RESET}  suggests a commit message"
      ;;
    uninstall)
      echo -e "${C_CYAN}◈ Removing Syncalibur's Git hooks${C_RESET} [${hooks_dir}]"
      for name in pre-commit prepare-commit-msg; do
        uninstall_hook "${hooks_dir}/${name}" || rc=1
      done
      return "${rc}"
      ;;
    *)
      echo -e "${C_CYAN}◈ Syncalibur Git Hook Status${C_RESET} [${hooks_dir}]"
      for name in pre-commit prepare-commit-msg; do
        if hook_is_ours "${hooks_dir}/${name}" && [[ -x "${hooks_dir}/${name}" ]]; then
          echo -e "  ${C_GREEN}✓ ${name}${C_RESET}: active"
          grep -qs 'pre-syncalibur' "${hooks_dir}/${name}" \
            || echo -e "    ${C_AMBER}▲ From an old version that lets secrets through. Run 'syncalibur hook install' again.${C_RESET}"
        elif [[ -e "${hooks_dir}/${name}" ]]; then
          echo -e "  ${C_SLATE}○ ${name}: a hook that is not Syncalibur's${C_RESET}"
        else
          echo -e "  ${C_SLATE}○ ${name}: not installed${C_RESET}"
        fi
      done
      echo -e "  ${C_SLATE}'syncalibur hook install' protects every 'git commit' in this repository.${C_RESET}"
      ;;
  esac
}

# A suggested message for what is staged; used by the prepare-commit-msg hook
cmd_commit_msg() {
  local arg
  for arg in "$@"; do
    is_repo_arg "${arg}" || { usage_error "'commit-msg' takes no options."; return 2; }
  done
  ensure_go_engine || { echo "✕ 'commit-msg' needs the Syncalibur engine." >&2; return 1; }
  "${GO_ENGINE_BIN}" commit-msg "${REPO_ROOT}"
}

# For commands that take nothing but a repository
only_repo_args() {
  local cmd="$1" arg
  shift
  for arg in "$@"; do
    is_repo_arg "${arg}" || { usage_error "'${cmd}' does not know '${arg}'."; return 2; }
  done
}

cmd_pause() {
  only_repo_args pause "$@" || return $?
  # Replaces the mark 'undo' leaves, so that redo or save do not end a pause the user asked for
  if ! printf 'user\n' > "${PAUSE_FILE}"; then
    echo -e "${C_RED}✕ Could not write ${PAUSE_FILE}${C_RESET}" >&2
    return 1
  fi
  echo -e "${C_AMBER}▲  Syncalibur paused for $(basename "${REPO_ROOT}"). Run 'syncalibur resume' to continue.${C_RESET}"
}

cmd_resume() {
  only_repo_args resume "$@" || return $?
  cd "${REPO_ROOT}" || return 1
  # Before the pause ends, so the daemon starts from the right commit
  reattach_undone || true
  if ! rm -f "${PAUSE_FILE}"; then
    echo -e "${C_RED}✕ Could not remove ${PAUSE_FILE}${C_RESET}" >&2
    return 1
  fi
  echo -e "${C_GREEN}▶  Syncalibur resumed for $(basename "${REPO_ROOT}").${C_RESET}"
  if ! daemon_pid >/dev/null; then
    echo -e "   ${C_AMBER}▲ No daemon is running here, so nothing syncs on its own. 'syncalibur save' syncs once; this starts it: $(start_command)${C_RESET}"
  fi
}

cmd_sync() {
  only_repo_args sync "$@" || return $?
  local name
  name="$(basename "${REPO_ROOT}")"
  if ! daemon_pid >/dev/null; then
    echo -e "${C_RED}✕ Nothing was synced: no daemon is running for ${name}.${C_RESET}" >&2
    echo "  'syncalibur save' commits and pushes right now; this starts the daemon: $(start_command)" >&2
    return 1
  fi
  if [[ -f "${PAUSE_FILE}" ]]; then
    echo -e "${C_RED}✕ Nothing was synced: auto-sync is paused for ${name}.${C_RESET} 'syncalibur resume' turns it on." >&2
    return 1
  fi
  if ! touch "${SYNC_TRIGGER_FILE}"; then
    echo -e "${C_RED}✕ Could not write ${SYNC_TRIGGER_FILE}${C_RESET}" >&2
    return 1
  fi
  echo -e "${C_CYAN}✦  Asked the daemon to sync ${name} now.${C_RESET}"
}

# The git operation that is in progress here; empty when there is none. Rebase comes first: it leaves
# CHERRY_PICK_HEAD or MERGE_HEAD behind as well.
operation_in_progress() {
  if [[ -f "${GIT_DIR}/rebase-apply/applying" ]]; then echo "am"
  elif [[ -d "${GIT_DIR}/rebase-merge" || -d "${GIT_DIR}/rebase-apply" ]]; then echo "rebase"
  elif [[ -f "${GIT_DIR}/MERGE_HEAD" ]]; then echo "merge"
  elif [[ -f "${GIT_DIR}/CHERRY_PICK_HEAD" ]]; then echo "cherry-pick"
  elif [[ -f "${GIT_DIR}/REVERT_HEAD" ]]; then echo "revert"
  elif [[ -d "${GIT_DIR}/sequencer" ]]; then
    if grep -qs '^revert' "${GIT_DIR}/sequencer/todo"; then echo "revert"; else echo "cherry-pick"; fi
  elif [[ -f "${GIT_DIR}/BISECT_LOG" ]]; then echo "bisect"
  fi
}

clear_conflict_state() {
  clear_sync_failure
  rm -f "${PUSH_STATE_FILE}"
}

cmd_abort() {
  only_repo_args abort "$@" || return $?
  cd "${REPO_ROOT}" || return 1
  local op out name upstream
  name="$(basename "${REPO_ROOT}")"
  op="$(operation_in_progress)"
  case "${op}" in
    "")
      if upstream="$(upstream_ref)" && ! git merge-base --is-ancestor "${upstream}" HEAD 2>/dev/null \
        && ! git merge-base --is-ancestor HEAD "${upstream}" 2>/dev/null; then
        echo -e "${C_CYAN}ℹ Nothing to abort in ${name}: a sync stops before it changes your files.${C_RESET}"
        echo "  Your branch and the remote both have new commits. 'syncalibur resolve' shows what is in the way."
      else
        echo -e "${C_CYAN}ℹ Nothing to abort: no merge or rebase is in progress in ${name}.${C_RESET}"
      fi
      return 0
      ;;
    bisect)
      echo -e "${C_AMBER}▲ A 'git bisect' is running in ${name}; Syncalibur waits until it is over.${C_RESET}"
      echo "  End it with: git bisect reset"
      return 1
      ;;
  esac
  if ! out="$(git "${op}" --abort 2>&1)" || [[ "$(operation_in_progress)" == "${op}" ]]; then
    printf '%s\n' "${out}" >&2
    echo -e "${C_RED}✕ Git could not abort the ${op} (see above). It is still in progress.${C_RESET}" >&2
    return 1
  fi
  clear_conflict_state
  echo -e "${C_GREEN}✓ The ${op} in ${name} was aborted; your files are as they were before it.${C_RESET}"
}

# Unmerged paths, NUL-terminated, each once
unmerged_paths() {
  local entry path last=""
  while IFS= read -r -d '' entry; do
    path="${entry#*$'\t'}"
    [[ "${path}" == "${last}" ]] && continue
    last="${path}"
    printf '%s\0' "${path}"
  done < <(git ls-files --full-name -u -z)
}

has_unmerged() { [[ -n "$(git ls-files -u | head -n 1)" ]]; }

# In a rebase git replays your commits onto the remote's, so there "ours" is the remote's side
stage_of_side() {
  local op="$1" side="$2"
  if [[ "${side}" == "both" ]]; then
    echo both
  elif [[ "${op}" == "rebase" ]]; then
    if [[ "${side}" == "ours" ]]; then echo 3; else echo 2; fi
  else
    if [[ "${side}" == "ours" ]]; then echo 2; else echo 3; fi
  fi
}

# both_versions <path> <base> <ours> <theirs>: prints the id of a text with the lines of both where they clash.
# Returns 2 when this is no text, 1 when it failed.
both_versions() {
  local path="$1" dir sha="" i=0 blob rc=0
  shift
  dir="$(mktemp -d "${GIT_DIR}/syncalibur.both.XXXXXX")" || return 1
  for blob in "$@"; do
    if [[ -z "${blob}" ]]; then : > "${dir}/${i}"; else git cat-file blob "${blob}" > "${dir}/${i}" || rc=1; fi
    # Without a line break at the end the last line of one would run into the first of the other
    if (( rc == 0 )) && [[ -s "${dir}/${i}" ]] && { [[ -n "$(tail -c 1 "${dir}/${i}")" ]]; } 2>/dev/null; then
      echo >> "${dir}/${i}" || rc=1
    fi
    i=$(( i + 1 ))
  done
  if (( rc == 0 )); then
    case "${path}" in
      .syncalibur | .syncalibur.env | syncalibur.env) merge_config "${dir}/0" "${dir}/1" "${dir}/2" > "${dir}/new" || rc=1 ;;
      *)
        if ! LC_ALL=C git merge-file -p --union "${dir}/1" "${dir}/0" "${dir}/2" > "${dir}/new" 2> "${dir}/err"; then
          rc=1
          if grep -qi binary "${dir}/err"; then rc=2; else cat "${dir}/err" >&2; fi
        fi
        ;;
    esac
  fi
  if (( rc == 0 )); then sha="$(git hash-object -w --stdin < "${dir}/new")" || rc=1; fi
  rm -rf "${dir:?}"
  (( rc == 0 )) || return "${rc}"
  printf '%s\n' "${sha}"
}

# Unmerged files that only look like text, or that have a merge program of their own (Git LFS): \002 between the names
not_for_both() {
  local path attr value
  while IFS= read -r -d '' path && IFS= read -r -d '' attr && IFS= read -r -d '' value; do
    case "${attr}=${value}" in
      filter=lfs) printf '%s\002' "${path}" ;;
      merge=unspecified | merge=set | merge=text | merge=union | filter=*) ;;
      *) printf '%s\002' "${path}" ;;
    esac
  done < <(unmerged_paths | git check-attr --stdin -z filter merge 2>/dev/null)
}

# take_side <stage>: every unmerged path gets that stage's version, or goes away if that side has none. Works on the
# index entries, because 'git checkout --ours' fails for all files at once when one of them has no such side.
# With "both", the lines of both; a file that only one side still has stays, and of a picture or link this side's.
# The index comes last: until then 'git merge --abort' can take everything back.
take_side() {
  local stage="$1" dir entry path last="" kept="" mode sha note rc=0 i exotic=$'\002'
  local -a modes=() shas=()
  dir="$(mktemp -d "${GIT_DIR}/syncalibur.side.XXXXXX")" || return 1
  for i in info files files-info gone said; do : > "${dir}/${i}"; done
  [[ "${stage}" != both ]] || exotic="${exotic}$(not_for_both)"

  while true; do
    IFS= read -r -d '' entry || entry=""
    path="${entry#*$'\t'}"
    if [[ -n "${last}" && "${path}" != "${last}" ]]; then
      note=""
      if [[ "${stage}" != both ]]; then
        mode="${modes[stage]:-}" sha="${shas[stage]:-}"
      elif [[ -z "${modes[2]:-}" || -z "${modes[3]:-}" ]]; then
        mode="${modes[2]:-${modes[3]:-}}" sha="${shas[2]:-${shas[3]:-}}"
      else
        mode="${modes[2]}" i=2
        if [[ "${modes[2]}" == 100* && "${modes[3]}" == 100* && "${exotic}" != *$'\002'"${last}"$'\002'* ]]; then
          i=0
          sha="$(both_versions "${last}" "${shas[1]:-}" "${shas[2]}" "${shas[3]}")" || i=$?
        fi
        if (( i == 1 )); then
          rc=1
          break
        elif (( i == 2 )); then
          sha="${shas[2]}" note=" (not text: your version)"
        elif [[ "${modes[1]:-}" == "${modes[2]}" ]]; then
          mode="${modes[3]}" # only the other side made it executable
        fi
      fi
      if [[ -n "${mode}" && -n "${kept}" && "${last}" == "${kept}/"* ]]; then
        echo "  '${kept}' is a file on one side and a folder on the other. Choose one: --ours or --theirs." >&2
        # git before 2.34 writes the file under this name, and nobody would take it away
        if [[ -f "${kept}~HEAD" && "$(git hash-object -- "${kept}~HEAD")" == "$(git rev-parse -q --verify "HEAD:${kept}")" ]]; then
          rm -f -- "${kept}~HEAD"
        fi
        rc=1
        break
      fi
      if [[ -n "${mode}" ]]; then
        # Sorted by name: a folder comes after the file of that name, perhaps with "name-x" or "name.x" in between
        [[ -n "${kept}" && "${last}" == "${kept}"[-.,+\ ]* ]] || kept="${last}"
        printf '%s %s 0\t%s\0' "${mode}" "${sha}" "${last}" >> "${dir}/info"
        if [[ "${mode}" != "160000" ]]; then
          printf '%s %s 0\t%s\0' "${mode}" "${sha}" "${last}" >> "${dir}/files-info"
          printf '%s\0' "${last}" >> "${dir}/files"
        fi
      else
        note=" (deleted)"
        for sha in "${shas[@]}"; do break; done # mode 0 removes it; the id only has to look like one
        printf '0 %s\t%s\0' "${sha}" "${last}" >> "${dir}/info"
        printf '%s\0' "${last}" >> "${dir}/gone"
      fi
      printf '    %s• %s%s%s\n' "${C_SLATE}" "${last}" "${note}" "${C_RESET}" >> "${dir}/said"
      modes=() shas=()
    fi
    [[ -n "${entry}" ]] || break
    last="${path}" entry="${entry%%$'\t'*}"
    i="${entry##* }" mode="${entry%% *}" entry="${entry#* }"
    modes[i]="${mode}" shas[i]="${entry%% *}"
  done < <(git ls-files --full-name -u -z)

  while (( rc == 0 )) && IFS= read -r -d '' path; do
    # Submodule folders stay: they can hold work that is nowhere else
    if [[ -L "${path}" || ! -d "${path}" ]]; then rm -f -- "${path}" || rc=1; fi
  done < "${dir}/gone"
  if (( rc == 0 )) && [[ -s "${dir}/files" ]]; then
    GIT_INDEX_FILE="${dir}/index" git update-index -z --index-info < "${dir}/files-info" \
      && GIT_INDEX_FILE="${dir}/index" git checkout-index -q -f -z --stdin < "${dir}/files" || rc=1
  fi
  if (( rc == 0 )) && [[ -s "${dir}/info" ]]; then
    git update-index -z --index-info < "${dir}/info" || rc=1
    git update-index -q --refresh > /dev/null 2>&1 || true
  fi
  (( rc )) || cat "${dir}/said"
  rm -rf "${dir:?}"
  (( rc == 0 )) || return 1
  ! has_unmerged
}

# Staged files that still have conflict markers (all of them, so a line of ======= in a text is fine)
files_with_markers() {
  local path
  while IFS= read -r -d '' path; do
    git show ":${path}" 2>/dev/null \
      | awk '/^<<<<<<< /{a=1} a && /^=======$/{b=1} b && /^>>>>>>> /{found=1; exit} END{exit !found}' && printf '%s\n' "${path}"
  done < <(git diff --cached --name-only -z --no-renames --diff-filter=d)
}

side_name() {
  case "$1" in
    ours) echo "your version" ;;
    theirs) echo "the remote's version" ;;
    both) echo "the lines of both versions" ;;
  esac
}

# Lists the unmerged files with what happened on each side
print_unmerged() {
  local op="$1" path stages mine theirs what
  mine="$(stage_of_side "${op}" ours)"
  theirs="$(stage_of_side "${op}" theirs)"
  while IFS= read -r -d '' path; do
    stages=" $(git --literal-pathspecs ls-files -u -- "${path}" | sed 's/^[^ ]* [^ ]* \([123]\).*/\1/' | tr '\n' ' ')"
    what="changed on both sides"
    [[ "${stages}" == *" ${mine} "* ]] || what="deleted or renamed by you, changed on the other side"
    [[ "${stages}" == *" ${theirs} "* ]] || what="changed by you, deleted or renamed on the other side"
    printf '    %s✕ %s%s (%s)\n' "${C_RED}" "${path}" "${C_RESET}" "${what}"
  done < <(unmerged_paths)
}

print_resolve_choices() {
  echo ""
  echo "  syncalibur resolve --ours     keep your version of these files"
  echo "  syncalibur resolve --theirs   take the remote's version of these files"
  echo "  syncalibur resolve --both     keep the lines of both, one after the other (good for notes and lists)"
  echo "  Changes in all other files are kept from both sides, and the version you don't take stays in the history."
}

# Files that a merge of HEAD and $1 cannot combine, one per line; returns 1 when there are none
clashing_files() {
  local upstream="$1" out rc=0 base
  out="$(git -c core.quotePath=false merge-tree --write-tree --name-only --no-messages HEAD "${upstream}" 2>/dev/null)" || rc=$?
  if (( rc == 0 )); then
    return 1
  elif (( rc == 1 )); then
    printf '%s\n' "${out}" | sed 1d | sort -u
    return 0
  fi
  # git < 2.38 cannot tell without merging: name everything both sides touched
  base="$(git merge-base HEAD "${upstream}" 2>/dev/null)" || return 1
  out="$(comm -12 \
    <(git -c core.quotePath=false diff --no-renames --name-only "${base}" HEAD | sort) \
    <(git -c core.quotePath=false diff --no-renames --name-only "${base}" "${upstream}" | sort))"
  [[ -n "${out}" ]] || return 1
  printf '%s\n' "${out}"
}

# Finishes the operation in progress. With a side, further conflicts on the way get the same answer.
finish_operation() {
  local op="$1" side="$2" out markers before
  before="$(git rev-parse -q --verify HEAD)"
  while true; do
    if has_unmerged; then
      [[ -n "${side}" ]] || return 1
      if ! take_side "$(stage_of_side "${op}" "${side}")"; then
        echo -e "  ${C_RED}✕ Git could not put that version in place (see above). The ${op} is still in progress.${C_RESET}" >&2
        return 1
      fi
    fi
    markers="$(files_with_markers)"
    if [[ -n "${markers}" ]]; then
      echo -e "  ${C_RED}✕ These files still have conflict markers (<<<<<<<). Edit them, run 'git add', then 'syncalibur resolve' again:${C_RESET}" >&2
      printf '%s\n' "${markers}" | sed 's/^/    /' >&2
      return 1
    fi
    if [[ "${op}" == "merge" ]]; then
      if ! out="$(git commit --no-edit --cleanup=strip 2>&1)"; then
        printf '%s\n' "${out}" >&2
        echo -e "  ${C_RED}✕ Git could not commit the merge (see above). It is still in progress.${C_RESET}" >&2
        return 1
      fi
      update_submodules "${before}"
      return 0
    fi
    if ! out="$(GIT_EDITOR=true git "${op}" --continue 2>&1)"; then
      if has_unmerged; then
        [[ -n "${side}" ]] || return 1
        continue
      fi
      # The chosen side made this commit empty: there is nothing left of it to apply
      if [[ -n "$(operation_in_progress)" ]] && git diff --cached --quiet && git diff --quiet; then
        if out="$(GIT_EDITOR=true git "${op}" --skip 2>&1)"; then
          [[ -z "$(operation_in_progress)" ]] && return 0
          continue
        fi
        has_unmerged && [[ -n "${side}" ]] && continue
      fi
      printf '%s\n' "${out}" >&2
      echo -e "  ${C_RED}✕ Git could not finish the ${op} (see above). It is still in progress.${C_RESET}" >&2
      return 1
    fi
    grep -i 'stash' <<< "${out}" | sed 's/^/  /'
    [[ -z "$(operation_in_progress)" ]] && return 0
    # An interactive rebase that stops on purpose (edit, break) is the user's to continue
    has_unmerged || {
      echo -e "  ${C_AMBER}▲ The ${op} stopped again without a conflict. Continue it with: git ${op} --continue${C_RESET}"
      return 1
    }
  done
}

cmd_resolve() {
  local side="" arg
  for arg in "$@"; do
    case "${arg}" in
      --ours | ours | --theirs | theirs | --both | both)
        [[ -z "${side}" || "${side}" == "${arg#--}" ]] || { usage_error "Choose one: --ours, --theirs or --both."; return 2; }
        side="${arg#--}"
        ;;
      --abort | abort) cmd_abort; return $? ;;
      *) is_repo_arg "${arg}" || { usage_error "'resolve' does not know '${arg}' (--ours, --theirs, --both, --abort)."; return 2; } ;;
    esac
  done
  cd "${REPO_ROOT}" || return 1

  local op name
  name="$(basename "${REPO_ROOT}")"
  op="$(operation_in_progress)"
  case "${op}" in
    "")
      if has_unmerged; then
        op="merge" # left over from 'git stash pop' or 'git checkout -m': same sides, no commit to make
        echo -e "${C_AMBER}▲ Unmerged files in ${name}, but no merge in progress (from 'git stash pop'?):${C_RESET}"
        print_unmerged "${op}"
        echo "  Edit them and run 'git add', or 'git checkout HEAD -- <file>' for the committed version."
        return 1
      fi
      resolve_diverged "${side}"
      return $?
      ;;
    am | bisect)
      echo -e "${C_AMBER}▲ A 'git ${op}' is in progress in ${name}. Finish or abort it with git first.${C_RESET}"
      return 1
      ;;
  esac

  if [[ -z "${side}" ]] && has_unmerged && auto_resolve_config_conflicts "${REPO_ROOT}" >/dev/null 2>&1 && [[ -z "$(operation_in_progress)" ]]; then
    clear_conflict_state
    echo -e "${C_GREEN}✓ Only .syncalibur was in conflict; the two versions were combined.${C_RESET}"
    return 0
  fi

  if [[ -z "${side}" ]] && has_unmerged; then
    echo -e "${C_AMBER}▲ A ${op} is in progress in ${name}, and these files are in conflict:${C_RESET}"
    print_unmerged "${op}"
    print_resolve_choices
    echo "  syncalibur abort              cancel the ${op}"
    echo "  Or edit the files yourself, run 'git add' on them, then 'syncalibur resolve'."
    return 1
  fi

  if [[ "${side}" == "both" && "${op}" != "merge" ]] && has_unmerged; then
    echo -e "${C_AMBER}▲ --both works in a merge. In a ${op} the lines would come in again with every commit.${C_RESET}"
    echo "  Choose --ours or --theirs, or cancel the ${op} with 'syncalibur abort' and then 'syncalibur resolve --both'."
    return 1
  fi

  local start backup=""
  start="$(cat "${GIT_DIR}/rebase-merge/orig-head" 2>/dev/null || cat "${GIT_DIR}/rebase-apply/orig-head" 2>/dev/null || git rev-parse HEAD)"
  backup="$(create_backup_ref "refs/syncalibur/backup-resolve-" "${start}")" || backup=""
  [[ -n "${side}" ]] && has_unmerged && echo -e "${C_CYAN}Keeping $(side_name "${side}") of:${C_RESET}"
  if ! finish_operation "${op}" "${side}"; then
    if [[ -z "${side}" ]] && has_unmerged; then
      echo -e "${C_AMBER}▲ The next commit of the ${op} has conflicts too:${C_RESET}"
      print_unmerged "${op}"
      print_resolve_choices
    fi
    return 1
  fi
  if has_unmerged || [[ -n "$(operation_in_progress)" ]]; then
    echo -e "${C_RED}✕ Not everything is resolved yet; see 'git status'.${C_RESET}" >&2
    return 1
  fi
  clear_conflict_state
  echo -e "${C_GREEN}✓ The ${op} is finished.${C_RESET}"
  [[ -n "${backup}" ]] && echo -e "  ${C_SLATE}Your commits from before are kept: git show ${backup}${C_RESET}"
  if [[ -f "${PAUSE_FILE}" ]] || ! daemon_pid >/dev/null; then
    echo "  'syncalibur save' pushes the result."
  fi
  return 0
}

# After the Clash Shield stopped a sync nothing is in progress in git: the branch and the remote just both have
# commits that touch the same lines. Merge them here, with the chosen side for the files that clash.
resolve_diverged() {
  local side="$1" name remote branch upstream files out backup
  name="$(basename "${REPO_ROOT}")"
  if ! branch="$(get_branch)"; then
    echo -e "${C_RED}✕ No branch is checked out in ${name} (detached HEAD).${C_RESET}" >&2
    return 1
  fi
  remote="$(sync_remote)"
  if [[ -z "${remote}" ]]; then
    echo -e "${C_GREEN}✓ Nothing to resolve: ${name} has no remote and no merge in progress.${C_RESET}"
    return 0
  fi
  if ! out="$(run_with_timeout 30 git fetch -q -- "${remote}" 2>&1)"; then
    printf '%s\n' "${out}" >&2
    echo -e "${C_RED}✕ Could not reach '${remote}', so there is nothing to compare with. Try again when it is back.${C_RESET}" >&2
    return 1
  fi
  if ! upstream="$(upstream_ref)" || git merge-base --is-ancestor "${upstream}" HEAD; then
    # A report about something else, like a refused login, is still true
    grep -qs '^BLOCKED_CONFLICT|' "${PUSH_STATE_FILE}" && clear_conflict_state
    echo -e "${C_GREEN}✓ Nothing to resolve: '${branch}' already has everything that is on '${remote}'.${C_RESET}"
    return 0
  fi

  if [[ -z "${side}" ]]; then
    if files="$(clashing_files "${upstream}")"; then
      echo -e "${C_AMBER}▲ '${branch}' and '${remote}/${branch}' both changed these files, in ways that don't fit together:${C_RESET}"
      printf '%s\n' "${files}" | while IFS= read -r out; do printf '    %s✕ %s%s\n' "${C_RED}" "${out}" "${C_RESET}"; done
      print_resolve_choices
      echo "  Or combine them by hand: git merge ${remote}/${branch}, edit the files, 'git add' them, then 'syncalibur resolve'."
    else
      echo -e "${C_CYAN}ℹ The committed changes on both sides fit together; 'syncalibur pull' combines them.${C_RESET}"
      echo "  If that stops because of a file you have not committed: commit it, move it or add it to .gitignore."
    fi
    return 1
  fi

  # Edits that are not committed yet are part of "your version"
  reattach_undone || true
  commit_for_user
  if [[ "${COMMIT_RESULT}" == "failed" ]]; then
    echo -e "${C_RED}✕ Your uncommitted changes could not be committed first. Nothing was merged. Details: ${LOG_FILE}${C_RESET}" >&2
    return 1
  fi
  if ! backup="$(create_backup_ref "refs/syncalibur/backup-resolve-" HEAD)"; then
    echo -e "${C_RED}✕ Could not save a backup of your commits. Nothing was merged.${C_RESET}" >&2
    return 1
  fi
  if [[ "${side}" == "both" ]]; then
    echo -e "${C_CYAN}Combining '${branch}' with '${remote}/${branch}', with the lines of both where they clash...${C_RESET}"
  else
    echo -e "${C_CYAN}Combining '${branch}' with '${remote}/${branch}', $(side_name "${side}") wins where they clash...${C_RESET}"
  fi
  if ! out="$(git -c rerere.enabled=false merge --no-edit "${upstream}" 2>&1)"; then
    if [[ "$(operation_in_progress)" != "merge" ]]; then
      printf '%s\n' "${out}" >&2
      echo -e "${C_RED}✕ Git could not start the merge (see above). Nothing was changed.${C_RESET}" >&2
      return 1
    fi
    echo "  $(side_name "${side}") of:"
    # --no-verify: every file comes from a commit that exists already, so a hook has nothing new to judge
    if ! take_side "$(stage_of_side merge "${side}")" || ! out="$(git commit --no-verify --no-edit --cleanup=strip 2>&1)"; then
      printf '%s\n' "${out}" >&2
      if git merge --abort 2>/dev/null; then
        echo -e "${C_RED}✕ The merge did not work out and was taken back. Your files are as before.${C_RESET}" >&2
      else
        echo -e "${C_RED}✕ The merge did not work out and is still in progress. 'syncalibur abort' cancels it.${C_RESET}" >&2
      fi
      return 1
    fi
  fi
  # Or the next commit would take the submodules back to what they were
  update_submodules "${backup}"
  clear_conflict_state
  echo -e "${C_GREEN}✓ Combined in commit $(git rev-parse --short HEAD).${C_RESET}"
  [[ "${side}" != "both" ]] || echo "  Look through these files when you have a moment: lines that say the same in two ways are both there."
  echo -e "  ${C_SLATE}Both versions stay in the history. Yours: git show ${backup}:<file>   The remote's: git show $(git rev-parse --short "${upstream}"):<file>${C_RESET}"

  if push_changes "$(get_remote)" "${branch}"; then
    record_push_state "IN_SYNC" "$(describe_push_targets_inline "$(get_remote)")"
    echo -e "${C_GREEN}✓ Pushed; the other machines get it with their next sync.${C_RESET}"
    return 0
  fi
  echo -e "${C_AMBER}▲ The conflict is solved, but the push failed. 'syncalibur save' tries again.${C_RESET}"
  return 1
}

# ==============================================================================
# Domain 1.1: Multi-Repository Fleet Supervisor (`syncalibur fleet`)
# ==============================================================================

fleet_usage() {
  cat << 'EOF'
Usage: syncalibur fleet <command>
  status                                             show all repositories (default)
  add <path> [--mode=autopilot|manual] [--remote=NAME]
  remove <path>
  scan [folder]                                      add every git repository below a folder
  start | stop                                       start or stop the daemon of each repository
EOF
}

# The path as the list stores it; also works for a folder that no longer exists, so that it can be removed
fleet_target() {
  local path
  path="$(normalize_path_input "$1")"
  resolve_path "${path}" 2>/dev/null && return 0
  [[ "${path}" == /* ]] || path="${PWD}/${path}"
  printf '%s\n' "${path%/}"
}

# Rewrites one entry ($2 = new line, empty = drop it). Comments, order and file permissions stay.
fleet_rewrite() {
  local target="$1" entry="$2" line text="" done_once=0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if parse_fleet_line "${line}" && same_path "${FLEET_PATH}" "${target}"; then
      (( done_once )) && continue
      done_once=1
      [[ -n "${entry}" ]] || continue
      line="${entry}"
    fi
    text="${text}${line}"$'\n'
  done < "${FLEET_LIST_FILE}"
  printf '%s' "${text}" > "${FLEET_LIST_FILE}"
}

fleet_append() {
  # The last line may lack its newline
  if [[ -s "${FLEET_LIST_FILE}" && -n "$(tail -c 1 "${FLEET_LIST_FILE}")" ]]; then
    printf '\n' >> "${FLEET_LIST_FILE}" || return 1
  fi
  printf '%s\n' "$1" >> "${FLEET_LIST_FILE}"
}

fleet_add() {
  local path="" target mode="" remote="" entry old_mode old_remote known=0
  while (( $# > 0 )); do
    case "$1" in
      --mode=*) mode="${1#*=}" ;;
      --remote=*) remote="${1#*=}" ;;
      --mode | --remote)
        [[ -n "${2:-}" ]] || { echo "✕ $1 needs a value." >&2; return 2; }
        [[ "$1" == "--mode" ]] && mode="$2" || remote="$2"
        shift
        ;;
      -*) echo "✕ Unknown option '$1'." >&2; fleet_usage >&2; return 2 ;;
      *) if [[ -z "${path}" ]]; then path="$1"; else mode="$1"; fi ;;
    esac
    shift
  done
  [[ -n "${path}" ]] || { fleet_usage >&2; return 2; }
  case "${mode}" in
    "" | autopilot | manual) ;;
    idle | sentinel) mode="manual" ;;
    # Names from older versions
    instant-push | instant | stream | continuous | commit-generator | commit-gen | developer | pro | team | devops | infra | k8s | iac | pr | review) mode="autopilot" ;;
    *) echo "✕ Unknown mode '${mode}': use autopilot or manual." >&2; return 2 ;;
  esac

  target="$(fleet_target "${path}")"
  if [[ ! -d "${target}" ]]; then
    echo "✕ '${path}' does not exist. Nothing was added." >&2
    return 1
  fi
  if is_too_broad_to_watch "${target}"; then
    echo "✕ Not adding '${target}': everything below it would be committed. Add single projects instead." >&2
    return 1
  fi
  if ! git -C "${target}" rev-parse --show-toplevel >/dev/null 2>&1; then
    git -C "${target}" init -b main >/dev/null 2>&1 || git -C "${target}" init >/dev/null 2>&1 \
      || { echo "✕ '${target}' is not a git repository and 'git init' failed there." >&2; return 1; }
    echo "✦ '${target}' was not a git repository; ran 'git init'."
  fi
  if [[ -n "${remote}" ]] && ! is_known_remote "${remote}" "${target}"; then
    echo "✕ '${target}' has no remote called '${remote}'." >&2
    return 1
  fi

  fleet_lookup "${target}" && known=1
  old_mode="${FLEET_MODE}" old_remote="${FLEET_REMOTE}"
  mode="${mode:-${old_mode}}"
  remote="${remote:-${old_remote}}"
  entry="${target}${mode:+ [mode=${mode}]}${remote:+ [remote=${remote}]}"
  if ! parse_fleet_line "${entry}" || [[ "${FLEET_PATH}" != "${target}" || "${entry}" == *$'\n'* ]]; then
    echo "✕ The fleet list can't store this path: ${target}" >&2
    return 1
  fi
  if (( known )); then
    if [[ "${mode}${remote}" == "${old_mode}${old_remote}" ]]; then
      echo "✓ '${target}' is already in the fleet${mode:+ (${mode})}."
      return 0
    fi
    fleet_rewrite "${target}" "${entry}" || { echo "✕ Could not write '${FLEET_LIST_FILE}'." >&2; return 1; }
    echo "✓ Updated: ${entry}"
  else
    fleet_append "${entry}" || { echo "✕ Could not write '${FLEET_LIST_FILE}'." >&2; return 1; }
    echo "✓ Added: ${entry}"
    echo "  Start it with: syncalibur fleet start"
  fi
}

fleet_scan() {
  local scan_dir="$1" count=0 repo
  scan_dir="$(resolve_path "$(normalize_path_input "${scan_dir}")")"
  [[ -d "${scan_dir}" ]] || { echo "✕ '$1' is not a folder." >&2; return 1; }
  echo "◇ Looking for git repositories in '${scan_dir}'..."
  while IFS= read -r repo; do
    [[ -n "${repo}" ]] || continue
    # Syncalibur's own clone updates itself; as a synced project it would commit your local changes to it
    [[ -n "${SELF_REPO_ROOT}" && "${repo}" -ef "${SELF_REPO_ROOT}" ]] && continue
    is_too_broad_to_watch "${repo}" && continue
    fleet_lookup "${repo}" && continue
    parse_fleet_line "${repo}" && [[ "${FLEET_PATH}" == "${repo}" ]] || continue
    fleet_append "${repo}" || { echo "✕ Could not write '${FLEET_LIST_FILE}'." >&2; return 1; }
    echo "  + ${repo}"
    count=$(( count + 1 ))
  done < <(
    if ensure_go_engine; then
      "${GO_ENGINE_BIN}" fleet-scan "${scan_dir}"
    else
      find "${scan_dir}" -maxdepth 4 -name ".git" -type d -prune 2>/dev/null | sed 's#/\.git$##'
    fi
  )
  if (( count )); then
    echo "✓ Added ${count} to the fleet. Remove what you don't want synced (syncalibur fleet remove <path>), then: syncalibur fleet start"
  else
    echo "✓ No new repositories found."
  fi
}

# Runs 'syncalibur start' or 'stop' for each repository; each one decides itself whether the installed service or a
# daemon of its own is meant.
fleet_each() {
  local action="$1" line ok=0 failed=0 i
  local -a repos=()
  while IFS= read -r line || [[ -n "${line}" ]]; do
    parse_fleet_line "${line}" && repos+=("${FLEET_PATH}")
  done < "${FLEET_LIST_FILE}"
  if (( ${#repos[@]} == 0 )); then
    echo "  The fleet is empty. Add a repository: syncalibur fleet add <path>"
    return 0
  fi
  for (( i = 0; i < ${#repos[@]}; i++ )); do
    if [[ ! -d "${repos[$i]}" ]]; then
      echo "✕ Missing folder, skipped: ${repos[$i]}" >&2
      failed=$(( failed + 1 ))
    elif SYNCALIBUR_REPO_PATH="${repos[$i]}" SYNCALIBUR_CONFIG="${CONFIG_FILE}" SYNCALIBUR_FLEET_LIST="${FLEET_LIST_FILE}" \
      "${BASH}" "${SCRIPT_PATH}" "${action}" </dev/null; then
      ok=$(( ok + 1 ))
    else
      failed=$(( failed + 1 ))
    fi
  done
  if [[ "${action}" == "start" ]]; then
    echo "◈ Fleet: ${ok} running, ${failed} not."
  else
    echo "◈ Fleet: ${ok} stopped, ${failed} not."
  fi
  (( failed == 0 ))
}

cmd_fleet() {
  local subcmd="${1:-status}" target
  shift || true
  case "${subcmd}" in
    add)
      fleet_add "$@"
      ;;
    remove | rm)
      [[ -n "${1:-}" ]] || { fleet_usage >&2; return 2; }
      target="$(fleet_target "$1")"
      if ! fleet_lookup "${target}"; then
        echo "✕ '${target}' is not in the fleet." >&2
        return 1
      fi
      fleet_rewrite "${target}" "" || { echo "✕ Could not write '${FLEET_LIST_FILE}'." >&2; return 1; }
      echo "✓ Removed '${target}' from the fleet. A daemon that is running for it keeps running until you stop it:"
      echo "  syncalibur stop $(printf '%q' "${target}")"
      ;;
    scan)
      fleet_scan "${1:-${HOME}}"
      ;;
    start)
      [[ -f "${FLEET_LIST_FILE}" ]] || { echo "▲  No fleet list yet. Run 'syncalibur fleet scan' or 'syncalibur fleet add <path>' first." >&2; return 1; }
      fleet_each start
      ;;
    stop)
      [[ -f "${FLEET_LIST_FILE}" ]] || { echo "  No fleet list, nothing to stop."; return 0; }
      fleet_each stop
      ;;
    status | list | ls)
      print_syncalibur_dashboard
      if [[ ! -f "${FLEET_LIST_FILE}" ]]; then
        echo "  No repositories enrolled in Fleet yet. Run: syncalibur fleet scan ~"
      elif ensure_go_engine; then
        "${GO_ENGINE_BIN}" fleet-status "${FLEET_LIST_FILE}"
      else
        cat "${FLEET_LIST_FILE}"
      fi
      ;;
    *)
      echo "✕ Unknown fleet command '${subcmd}'." >&2
      fleet_usage >&2
      return 2
      ;;
  esac
}

# ==============================================================================
# Domain 3.1 & 3.3: Interactive TUI (`ui`) & 10-Point System Doctor (`doctor`)
# ==============================================================================

cmd_ui() {
  cmd_status "$@"
}

cmd_watch() {
  local plain_flag="" arg
  for arg in "$@"; do
    if [[ "${arg}" == "--plain" ]]; then
      plain_flag="--plain"
    elif ! is_repo_arg "${arg}"; then
      echo "syncalibur watch: ${arg} is not a git repository" >&2
      return 2
    fi
  done
  ensure_go_engine || { echo "syncalibur watch needs the Go engine" >&2; return 1; }
  SYNCALIBUR_MODE="$(resolve_current_repo_mode "${REPO_ROOT}")" SYNCALIBUR_BIDIRECTIONAL="${BIDIRECTIONAL_SYNC}" \
    SYNCALIBUR_PULL_INTERVAL="${PULL_INTERVAL}" "${GO_ENGINE_BIN}" watch "${SCRIPT_PATH}" "${REPO_ROOT}" ${plain_flag}
}

cmd_doctor() {
  print_syncalibur_dashboard
  printf '  %s╭────────────────────────────────────────────────────────────────────────────────────────╮%s\n' "${C_GOLD}" "${C_RESET}"
  printf '  %s│%s  %s%s%-84s%s  %s│%s\n' "${C_GOLD}" "${C_RESET}" "${C_GOLD}" "${C_BOLD}" "✚  S Y N C A L I B U R   D O C T O R   —   1 2 - P O I N T   D I A G N O S T I C S" "${C_RESET}" "${C_GOLD}" "${C_RESET}"
  printf '  %s╰────────────────────────────────────────────────────────────────────────────────────────╯%s\n\n' "${C_GOLD}" "${C_RESET}"

  local pass=0 warn=0 fail=0
  check_item() {
    local st="$1" name="$2" msg="$3"
    case "${st}" in
      OK)   printf '    %s[✓]%s %-26s : %s%s%s\n' "${C_GREEN}" "${C_RESET}" "${name}" "${C_WHITE}" "${msg}" "${C_RESET}"; pass=$((pass+1)) ;;
      WARN) printf '    %s[▲]%s %-26s : %s%s%s\n' "${C_AMBER}" "${C_RESET}" "${name}" "${C_AMBER}" "${msg}" "${C_RESET}"; warn=$((warn+1)) ;;
      FAIL) printf '    %s[✕]%s %-26s : %s%s%s\n' "${C_RED}" "${C_RESET}" "${name}" "${C_RED}" "${msg}" "${C_RESET}"; fail=$((fail+1)) ;;
    esac
  }

  # 1. Go Engine
  if ! ensure_go_engine; then
    if command -v go >/dev/null 2>&1; then
      check_item "FAIL" "Go Native Engine" "Build failed, commits are held: $(head -n 2 "${GO_ENGINE_BIN%/*}/.build-failed" 2>/dev/null | tr '\n' ' ')"
    else
      check_item "FAIL" "Go Native Engine" "Missing: no secret scan, commits are held. Install Go: $(go_install_hint)"
    fi
  elif engine_is_stale; then
    check_item "WARN" "Go Native Engine" "Older than its source; the last build failed or Go is missing (see bin/.build-failed)"
  else
    check_item "OK" "Go Native Engine" "Built and up to date (${GO_ENGINE_BIN##*/})"
  fi

  # 2. Filesystem Watcher
  if [[ "${FS_WATCHER}" != "polling" ]]; then
    check_item "OK" "Filesystem Event Watcher" "${FS_WATCHER} (reacts to a save at once)"
  else
    check_item "OK" "Filesystem Event Watcher" "Polling every ${POLL_INTERVAL}s (install inotify-tools or fswatch to react at once)"
  fi

  # 3. Git Binary & Lock State
  if [[ -f "${GIT_DIR}/index.lock" ]]; then
    local lock_age=$(( $(date +%s) - $(file_mtime_epoch "${GIT_DIR}/index.lock") ))
    if (( lock_age > 600 )); then
      check_item "FAIL" "Git Repository State" "${GIT_DIR}/index.lock is $(( lock_age / 60 )) minutes old. If no git command or editor is open: rm '${GIT_DIR}/index.lock'"
    else
      check_item "WARN" "Git Repository State" "A git command is running right now (index.lock, ${lock_age}s old)"
    fi
  elif ! git -C "${REPO_ROOT}" var GIT_AUTHOR_IDENT >/dev/null 2>&1; then
    check_item "WARN" "Git Repository State" "No author set, git refuses to commit: git config --global user.name / user.email"
  else
    check_item "OK" "Git Repository State" "$(git --version) • Working tree unlocked"
  fi

  # 4. Daemon Process
  local pid
  if pid="$(daemon_pid)"; then
    if [[ -f "${PAUSE_FILE}" ]]; then
      check_item "WARN" "Daemon Process" "Running but paused (PID ${pid}); continue with 'syncalibur resume'"
    else
      check_item "OK" "Daemon Process" "Running (PID ${pid}) $(daemon_resource_badge "${pid}")"
    fi
  else
    check_item "WARN" "Daemon Process" "Not running for this repository (start with: $(start_command))"
  fi

  # 5. Native OS Auto-Start
  if is_service_installed; then
    check_item "OK" "OS Auto-Start Service" "${SERVICE_BACKEND} (${SERVICE_NAME}) registered for $(configured_repo_path)"
  else
    check_item "WARN" "OS Auto-Start Service" "Nothing starts Syncalibur after a reboot (run 'syncalibur install')"
  fi

  # 6. Provider Authentication
  local auth_line gh_u gh_v gl_u gl_v
  auth_line="$(probe_provider_auth)"
  IFS='|' read -r gh_u gh_v gl_u gl_v <<< "${auth_line}"
  if [[ -n "${gh_u}" || -n "${gl_u}" ]]; then
    check_item "OK" "Provider Authentication" "GitHub: @${gh_u:-none} (${gh_v:-n/a}) • GitLab: @${gl_u:-none} (${gl_v:-n/a})"
  else
    if provider_in_use github || provider_in_use gitlab; then
      check_item "WARN" "Provider Authentication" "Could not confirm a GitHub/GitLab login (gh, glab, token or SSH)"
    else
      check_item "OK" "Provider Authentication" "Not checked: no GitHub or GitLab remote here"
    fi
  fi

  # 7. Push Destinations
  local remote
  remote="$(get_remote)"
  if [[ -n "$(get_push_urls "${remote}")" ]]; then
    check_item "OK" "Push Destinations" "$(describe_push_targets_inline "${remote}")"
  else
    check_item "WARN" "Push Destinations" "No remote: commits stay on this computer (auto-create on first push: ${AUTO_CREATE_REMOTE})"
  fi

  local links="" entry
  while IFS= read -r -d '' entry; do
    [[ "${entry}" == "160000 "* ]] && ! is_submodule_path "${entry#*$'\t'}" && links="${links:+${links}, }${entry#*$'\t'}"
  done < <(git -C "${REPO_ROOT}" ls-files -s -z 2>/dev/null)
  [[ -z "${links}" ]] \
    || check_item "WARN" "Nested Repositories" "$(printable "${links}"): the files in there are not synced, only a link that other computers can't follow. Remove its .git folder to sync them, or add it to .gitignore and run 'git rm --cached'"

  # 8. Self-Updater
  if [[ "${SELF_AUTO_UPDATE}" == "true" && -n "${SELF_REPO_ROOT}" && -s "${SELF_UPDATE_NOTE_FILE}" ]]; then
    local note
    note="$(head -n 1 "${SELF_UPDATE_NOTE_FILE}")"
    check_item "WARN" "Self-Watching Updater" "The update to ${note:0:7} is not installed: ${note#* }"
  elif [[ "${SELF_AUTO_UPDATE}" == "true" && -n "${SELF_REPO_ROOT}" ]]; then
    check_item "OK" "Self-Watching Updater" "Active on ${SELF_REPO_ROOT} (every ${SELF_CHECK_INTERVAL}s)"
  else
    check_item "WARN" "Self-Watching Updater" "Disabled"
  fi

  # 9. Global CLI Symlink
  if command -v syncalibur >/dev/null 2>&1; then
    check_item "OK" "Global CLI Command" "$(command -v syncalibur)"
  else
    check_item "WARN" "Global CLI Command" "Not in PATH (run 'syncalibur install')"
  fi

  # 10. Telegram Bot & Multi-Channel Webhooks
  if [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" && -n "${WEBHOOK_URL}" ]]; then
    check_item "OK" "Telegram & Webhooks" "Telegram Bot (chat ${TELEGRAM_CHAT_ID}) + Webhook (${WEBHOOK_EVENTS}) active"
  elif [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" ]]; then
    check_item "OK" "Telegram & Webhooks" "Telegram Bot active (chat ${TELEGRAM_CHAT_ID} • events: ${WEBHOOK_EVENTS})"
  elif [[ -n "${WEBHOOK_URL}" ]]; then
    check_item "OK" "Telegram & Webhooks" "Webhook active (${WEBHOOK_EVENTS})"
  elif [[ "${ALERT_TERMINAL}" == "true" ]]; then
    check_item "OK" "Telegram & Webhooks" "Desktop & terminal popup only (set SYNCALIBUR_TELEGRAM_BOT_TOKEN in syncalibur.env for Telegram)"
  else
    check_item "WARN" "Telegram & Webhooks" "All alerts are off: a failed sync only shows in 'syncalibur status'"
  fi

  # 11. Pre-flight Syntax & Shannon Entropy Secret Shield
  local pf_rc=0
  if are_shields_disabled; then
    check_item "WARN" "Syntax & Secret Shield" "Switched off: secrets are committed and pushed (turn on: syncalibur shield on)"
  elif ensure_go_engine; then
    "${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" >/dev/null 2>&1 || pf_rc=$?
    case "${pf_rc}" in
      0 | 4) check_item "OK" "Syntax & Secret Shield" "Active, nothing found in the current changes" ;;
      2) check_item "WARN" "Syntax & Secret Shield" "Active; a changed file has a syntax error (see 'syncalibur check')" ;;
      3) check_item "WARN" "Syntax & Secret Shield" "Active; a changed file holds a credential and is kept back (see 'syncalibur check')" ;;
      *) check_item "FAIL" "Syntax & Secret Shield" "The scan could not run (exit code ${pf_rc}); commits are held" ;;
    esac
  else
    check_item "FAIL" "Syntax & Secret Shield" "Not running: the Go engine is missing"
  fi

  # 12. Kubernetes, Helm, Dockerfile and Terraform hints for the current changes
  if ensure_go_engine; then
    local devops_out devops_cnt
    devops_out="$(SYNCALIBUR_MODE=devops "${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" --no-shield --json 2>/dev/null || true)"
    devops_cnt="$(grep -c '"severity"' <<< "${devops_out}")"
    if [[ -z "${devops_out}" ]]; then
      check_item "WARN" "DevOps Hints" "The check gave no result"
    elif (( devops_cnt > 0 )); then
      check_item "WARN" "DevOps Hints" "${devops_cnt} in the changed Kubernetes, Docker or Terraform files; first: $(sed -n 's/^ *"message": "\(.*\)",*$/\1/p' <<< "${devops_out}" | head -n 1)"
    else
      check_item "OK" "DevOps Hints" "Nothing to say about the changed Kubernetes, Docker or Terraform files"
    fi
  fi

  printf '\n  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
  printf '  %sSummary:%s %s%d Passed%s  •  %s%d Warnings%s  •  %s%d Failures%s\n\n' \
    "${C_BOLD}" "${C_RESET}" "${C_GREEN}" "${pass}" "${C_RESET}" "${C_AMBER}" "${warn}" "${C_RESET}" "${C_RED}" "${fail}" "${C_RESET}"
  (( fail == 0 ))
}

# ==============================================================================
# Daemon Loop
# ==============================================================================

# ------------------------------------------------------------------------------
# Who is the daemon? With flock, a held lock means "running" and nothing else does: PID files outlive crashes and
# reboots, and their number then belongs to a stranger. The files only say whom to signal, and every PID is
# checked against its start time or command line first.
# ------------------------------------------------------------------------------

process_alive() {
  # EPERM would mean a live process of another user, which can't be our daemon
  [[ "$1" =~ ^[0-9]+$ ]] && (( $1 > 1 )) && kill -0 "$1" 2>/dev/null
}

# Something that differs between two processes that had the same number. Empty when this system can't tell.
process_start_id() {
  local stat_line
  if [[ -r "/proc/$1/stat" ]] && stat_line="$(cat "/proc/$1/stat" 2>/dev/null)" && [[ "${stat_line}" == *") "* ]]; then
    # shellcheck disable=SC2086 # split into fields; the name before the last ')' may contain spaces
    set -- ${stat_line##*) }
    printf '%s-%s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" "${20:-}"
    return 0
  fi
  # Without TZ=UTC0 it would depend on the time zone of whoever asks
  TZ=UTC0 LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' '_' || true
}

process_command() {
  if [[ -r "/proc/$1/cmdline" ]]; then
    tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null
  else
    ps -o args= -p "$1" 2>/dev/null || true
  fi
}

process_parent() {
  local stat_line
  if [[ -r "/proc/$1/stat" ]] && stat_line="$(cat "/proc/$1/stat" 2>/dev/null)"; then
    # shellcheck disable=SC2086
    set -- ${stat_line##*) }
    printf '%s\n' "${2:-}"
  else
    ps -o ppid= -p "$1" 2>/dev/null | tr -d ' '
  fi
}

# All children, grandchildren, ... of the given processes
descendants_of() {
  {
    ps -A -o pid=,ppid= 2>/dev/null || awk '{ pid = $1; sub(/^.*\) /, ""); print pid, $2 }' /proc/[0-9]*/stat 2>/dev/null
  } | awk -v roots="$*" '
    { parent[$1] = $2 }
    END {
      n = split(roots, r, " ")
      for (i = 1; i <= n; i++) wanted[r[i]] = 1
      do {
        found = 0
        for (p in parent) if (!(p in wanted) && (parent[p] in wanted)) { wanted[p] = 1; print p; found = 1 }
      } while (found)
    }'
}

# 0 = running, 1 = not running. Never changes anything.
daemon_is_running() {
  local rc=0
  if command -v flock >/dev/null 2>&1; then
    [[ -e "${LOCK_FILE}" ]] || return 1
    # Shared, so that two of these checks don't take each other for a daemon
    flock -n -s "${LOCK_FILE}" true 2>/dev/null || rc=$?
    (( rc == 1 ))
    return
  fi
  find_daemon
  [[ -n "${DAEMON_BASH_PID}${DAEMON_SUPERVISOR_PID}" ]]
}

has_lock_file_open() {
  local fd
  for fd in "/proc/$1/fd"/*; do
    [[ "${fd}" -ef "${LOCK_FILE}" ]] && return 0
  done
  return 1
}

# Sets DAEMON_BASH_PID (holds the lock, does the work) and DAEMON_SUPERVISOR_PID (the engine that started it);
# either is empty when unknown or gone.
find_daemon() {
  local pid sup pid_start sup_start fd
  DAEMON_BASH_PID="" DAEMON_SUPERVISOR_PID=""
  if IFS='|' read -r pid pid_start sup sup_start 2>/dev/null < "${DAEMON_FILE}"; then
    if process_alive "${pid}" && [[ -n "${pid_start}" && "$(process_start_id "${pid}")" == "${pid_start}" ]]; then
      DAEMON_BASH_PID="${pid}"
    fi
    if process_alive "${sup}" && [[ -n "${sup_start}" && "$(process_start_id "${sup}")" == "${sup_start}" ]]; then
      DAEMON_SUPERVISOR_PID="${sup}"
    fi
    [[ -n "${DAEMON_BASH_PID}" ]] && return 0
  fi

  # Started by an older version, or the file is gone: on Linux ask who has the lock file open
  if command -v flock >/dev/null 2>&1 && [[ -d /proc/self/fd && -e "${LOCK_FILE}" ]]; then
    for fd in /proc/[0-9]*/fd/*; do
      if [[ "${fd}" -ef "${LOCK_FILE}" ]]; then
        pid="${fd#/proc/}"
        pid="${pid%%/*}"
        if [[ "${pid}" != "$$" && "$(process_command "${pid}")" == *syncalibur* ]]; then
          # Subshells of the daemon have the file open as well: go up to the one that opened it
          while sup="$(process_parent "${pid}")" && [[ -n "${sup}" ]] && has_lock_file_open "${sup}"; do
            pid="${sup}"
          done
          process_alive "${pid}" || continue
          DAEMON_BASH_PID="${pid}"
          break
        fi
      fi
    done
  fi

  pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
  if [[ -z "${DAEMON_SUPERVISOR_PID}" ]] && process_alive "${pid}" && [[ "$(process_command "${pid}")" == *syncalibur* ]]; then
    if [[ -z "${DAEMON_BASH_PID}" || "$(process_parent "${DAEMON_BASH_PID}")" == "${pid}" ]]; then
      DAEMON_SUPERVISOR_PID="${pid}"
    fi
  fi
}

# Prints the PID to show and to signal; returns 1 when no daemon runs for this repository
daemon_pid() {
  daemon_is_running || return 1
  find_daemon
  if [[ -n "${DAEMON_SUPERVISOR_PID}${DAEMON_BASH_PID}" ]]; then
    printf '%s\n' "${DAEMON_SUPERVISOR_PID:-${DAEMON_BASH_PID}}"
  else
    echo "unknown"
  fi
}


acquire_single_instance_lock() {
  if command -v flock >/dev/null 2>&1; then
    # Older versions hand their lock down through self-update; drop it or we would wait on ourselves
    flock -u 9 2>/dev/null || true
    exec 9> "${LOCK_FILE}"
    flock -w 5 9 || return 1
  else
    find_daemon
    if [[ -n "${DAEMON_BASH_PID}" && "${DAEMON_BASH_PID}" != "$$" ]] \
      || [[ -n "${DAEMON_SUPERVISOR_PID}" && "${DAEMON_SUPERVISOR_PID}" != "$$" && "${DAEMON_SUPERVISOR_PID}" != "${SYNCALIBUR_SUPERVISOR_PID:-}" ]]; then
      return 1
    fi
  fi
  local supervisor="${SYNCALIBUR_SUPERVISOR_PID:-}"
  atomic_write_file "${DAEMON_FILE}" "$$|$(process_start_id "$$")|${supervisor}|${supervisor:+$(process_start_id "${supervisor}")}"
  return 0
}

on_exit() {
  local owner
  [[ -n "${NAP_PID}" ]] && kill "${NAP_PID}" 2>/dev/null
  stop_running_child
  stop_self_update
  stop_watcher
  # After a slow stop the files may already belong to the next daemon
  owner="$(cat "${PID_FILE}" 2>/dev/null || true)"
  [[ "${owner}" == "$$" || "${owner}" == "${SYNCALIBUR_SUPERVISOR_PID:-$$}" ]] && rm -f "${PID_FILE}"
  owner="$(cat "${DAEMON_FILE}" 2>/dev/null || true)"
  [[ "${owner}" == "$$|"* ]] && rm -f "${DAEMON_FILE}"
  log "○ Syncalibur stopped."
}

# The daemon's TERM/INT trap: bash runs it at once, because everything slow is waited for with `wait`
stop_daemon() {
  stop_running_child
  stop_self_update
  stop_watcher
  rm -f "${GIT_DIR}/syncalibur.out.$$" "${GIT_DIR}/syncalibur.out.$$-update" "${GIT_DIR}/syncalibur.watch.$$" 2>/dev/null
  exit 0
}

# Waits while the repository folder is gone; starts over when another one is in its place (restored backup, new clone).
# This process still sits in the old folder, and git would go on working there.
check_repo_in_place() {
  local id=""
  if [[ . -ef "${REPO_ROOT}" ]]; then
    [[ -f "${DAEMON_ID_FILE}" ]] && IFS= read -r id < "${DAEMON_ID_FILE}"
    [[ "${id}" == "${DAEMON_ID}" ]] && return 0
  fi
  if [[ -e "${REPO_ROOT}/.git" ]] && git -C "${REPO_ROOT}" rev-parse --absolute-git-dir > /dev/null 2>&1; then
    log "⟳ The repository folder was replaced; starting over with the new one..."
    reload_daemon
  fi
  if (( ! REPO_GONE )); then
    REPO_GONE=1
    # The log file went with the folder
    echo "▲ '${REPO_ROOT}' is gone (moved, deleted or not mounted). Waiting for it..." >&2
  fi
  return 1
}

# sync_is_stalled <reason>: git is busy or no branch is checked out. Normal for a moment; after 10 minutes somebody
# should know, because nothing is synced meanwhile.
STALLED_SINCE=0
STALL_ALERTED=0
sync_is_stalled() {
  local now
  now="$(date +%s)"
  notice "▲  $1; paused."
  (( STALLED_SINCE > 0 )) || STALLED_SINCE="${now}"
  if (( ! STALL_ALERTED && now - STALLED_SINCE >= ${SYNCALIBUR_STALL_ALERT_SECONDS:-600} )); then
    STALL_ALERTED=1
    record_push_state "PAUSED" "$1" "${REPO_ROOT}"
    trigger_failure_alert "SYNC PAUSED" "Nothing is synced: $1" \
      "This has lasted for $(( (now - STALLED_SINCE) / 60 )) minutes. Finish or cancel it (git status shows how), or check out a branch."
  fi
}

sync_is_not_stalled() {
  (( STALLED_SINCE > 0 )) && LAST_NOTICE=""
  STALLED_SINCE=0
  (( STALL_ALERTED )) || return 0
  STALL_ALERTED=0
  rm -f "${PUSH_STATE_FILE}" 2>/dev/null || true
  [[ "$(sed -n '2p' "${FAIL_REPORT_FILE}" 2>/dev/null)" == "SYNC PAUSED" ]] && clear_sync_failure
  return 0
}

# settle_push_state <unpushed commits>: removes a state whose reason is gone (pushed by hand, conflict resolved, ...)
settle_push_state() {
  local state=""
  [[ -f "${PUSH_STATE_FILE}" ]] && IFS='|' read -r state _ < "${PUSH_STATE_FILE}"
  case "${state}" in
    BLOCKED_SHIELD | BLOCKED_SYNTAX) [[ -z "${QUARANTINED[*]-}${HELD[*]-}" ]] || return 0 ;;
    FAILED | OFFLINE | PUSHING) (( $1 == 0 )) || return 0 ;;
    BLOCKED_CONFLICT | PAUSED) ;;
    *) return 0 ;;
  esac
  rm -f "${PUSH_STATE_FILE}" 2>/dev/null || true
  record_held_files || true
  if (( $1 == 0 )) && [[ -f "${FAIL_REPORT_FILE}" ]]; then
    case "$(sed -n '2p' "${FAIL_REPORT_FILE}")" in
      "GIT FETCH"* | "SELF-UPDATE"*) ;;
      *) clear_sync_failure ;;
    esac
  fi
}

# commits_to_push <remote> <branch>: 0 = something has to go out. The number is in UNPUSHED.
UNPUSHED=0
commits_to_push() {
  local urls url sha
  UNPUSHED="$(unpushed_count "$1" "$2")"
  sha="$(git rev-parse -q --verify "refs/heads/$2")" || return 1
  if [[ "$(git rev-parse -q --verify "refs/syncalibur/pr/$2")" == "${sha}" ]]; then
    # Waiting in a pull request
    UNPUSHED=0
    return 1
  fi
  (( UNPUSHED > 0 )) && return 0
  urls="$(get_push_urls "$1")"
  [[ "${urls}" == *$'\n'* ]] || return 1
  # Several push URLs: is one of them behind?
  while IFS= read -r url; do
    [[ -n "${url}" ]] || continue
    if ! git merge-base --is-ancestor "${sha}" "$(pushed_ref "${url}" "$2")" 2>/dev/null; then
      UNPUSHED=1
      return 0
    fi
  done <<< "${urls}"
  return 1
}

run_daemon() {
  cd "${REPO_ROOT}" || exit 1
  ensure_go_engine || true

  # Re-exec under native `bin/syncalibur daemon-exec` if invoked via `bash syncalibur.sh run`
  # so `top`, `htop`, `ps`, Activity Monitor, and Task Manager show `syncalibur` as the process name!
  if [[ -z "${SYNCALIBUR_WRAPPED:-}" ]] && [[ -x "${GO_ENGINE_BIN}" ]]; then
    exec "${GO_ENGINE_BIN}" daemon-exec "${SCRIPT_PATH}" run
  fi
  if [[ -w "/proc/$$/comm" ]]; then
    printf 'syncalibur' > "/proc/$$/comm" 2>/dev/null || true
  fi

  if ! acquire_single_instance_lock; then
    log "✕ Another Syncalibur instance is already running for ${REPO_ROOT}."
    exit 1
  fi
  echo "${SYNCALIBUR_SUPERVISOR_PID:-$$}" > "${PID_FILE}"
  DAEMON_RUNNING=1
  trap on_exit EXIT
  trap stop_daemon INT TERM

  # Lets check_repo_in_place notice that .git was replaced
  DAEMON_ID_FILE="${GIT_DIR}/syncalibur.daemon-id"
  DAEMON_ID="$$ ${RANDOM}${RANDOM}"
  REPO_GONE=0
  printf '%s\n' "${DAEMON_ID}" > "${DAEMON_ID_FILE}"
  RUNNING_VERSION_ID="$(installed_version_id)"

  # Windows process ids of the supervisor may mean nothing to this shell: only watch one that can be seen
  local watch_supervisor=0
  if [[ -n "${SYNCALIBUR_SUPERVISOR_PID:-}" ]] && kill -0 "${SYNCALIBUR_SUPERVISOR_PID}" 2>/dev/null; then
    watch_supervisor=1
  fi

  if [[ "${SYNCALIBUR_BACKGROUND:-0}" != "1" && -t 1 ]]; then
    print_syncalibur_dashboard
  fi

  local remote branch busy id_raw git_user git_email sys_ident ssh_cred gh_user gh_via gl_user gl_via now rc
  # look_again: check the files in this cycle (an event, or the last cycle did something). Without it they are still
  # checked every full_check seconds, so an edit can't stay unseen for long, whatever the daemon was doing.
  # noop_looks: so many events in a row had nothing to do with what is synced.
  local look_again=1 last_look=0 full_check=15 cycle_marks="" noop_looks=0
  # idle_snapshot: files that can't be committed and were left alone; hold_snapshot: the last commit failed on these
  local idle_snapshot="" hold_snapshot="" next_hold_retry=0 hold_delay=15 snap commit_rc fs_event=1
  local push_pending=0 next_retry=0 retry_delay="${RETRY_BASE}" took checked="" blocked_head="" force_sync=0 was_paused=1
  local last_commit_ts=0 first_commit_ts=0 last_cycle=0 only_main=0 tried_head="" last_pull=0 was_offline=0 wait_secs offline_delay=20
  (( RETRY_BASE < offline_delay )) && offline_delay="${RETRY_BASE}"

  id_raw="$(detect_user_identity)"
  IFS='|' read -r git_user git_email sys_ident ssh_cred gh_user gh_via gl_user gl_via <<< "${id_raw}"

  remote="$(get_remote)"
  if [[ -z "$(get_push_urls "${remote}")" ]]; then
    auto_create_or_bind_remote "" "" || true
    remote="$(get_remote)"
  fi

  log "● Syncalibur started. Repo: ${REPO_ROOT} (scope: ${SCOPE}, watcher: ${FS_WATCHER})"
  log "◆ Targets: $(describe_push_targets_inline "${remote}")"
  if [[ -n "${REMOTE_OVERRIDE}" && "${REMOTE_OVERRIDE}" != "${remote}" ]]; then
    log "▲ SYNCALIBUR_REMOTE='${REMOTE_OVERRIDE}' is not a remote name; using '${remote}'."
  fi
  log "◆ Identity: ${git_user} <${git_email}> (GitHub: ${gh_user:-n/a}, GitLab: ${gl_user:-n/a}, Key: ${ssh_cred})"
  if [[ "${SELF_AUTO_UPDATE}" == "true" && -n "${SELF_REPO_ROOT}" ]]; then
    log "⇄ Self-Update: Watching Syncalibur repo (${SELF_REPO_ROOT}) for local & upstream updates every ${SELF_CHECK_INTERVAL}s."
  fi
  if [[ -n "${CONFIG_WARNED}" ]]; then
    local config_problem
    while IFS= read -r config_problem; do [[ -z "${config_problem}" ]] || log "▲ ${config_problem}"; done <<< "${CONFIG_WARNED}"
  fi
  log "◆  Poll: ${POLL_INTERVAL}s | Debounce: ${DEBOUNCE_WAIT}s | Burst Cooldown: ${BURST_COOLDOWN}s (auto-tidy: ${AUTO_TIDY}, auto-pr: ${AUTO_PR})"

  while true; do
    if (( watch_supervisor )) && ! kill -0 "${SYNCALIBUR_SUPERVISOR_PID}" 2>/dev/null; then
      log "✕ The supervisor process (${SYNCALIBUR_SUPERVISOR_PID}) is gone; stopping, so that a new daemon can start."
      exit 1
    fi
    if ! check_repo_in_place; then
      nap "${POLL_INTERVAL}"
      continue
    fi
    trim_log
    # The clock was set back (a wrong one at boot, for example): every waiting time would last that much longer
    now="$(date +%s)"
    if (( now < last_cycle )); then
      LAST_BI_SYNC_TS=0 STALLED_SINCE=0 last_look=0 next_retry=0 next_hold_retry=0 last_commit_ts=0 first_commit_ts=0
    fi
    last_cycle="${now}"
    read_marks
    cycle_marks="${MARKS}"

    # --- 0) Watch & auto-update Syncalibur's own repository ------------------
    sync_and_update_self_repo

    # Every `continue` below means "not now": look at everything again in the next cycle

    # Honor interactive pause toggle from `syncalibur status` / `syncalibur pause`
    if [[ -f "${PAUSE_FILE}" ]]; then
      was_paused=1 look_again=1 checked="" idle_snapshot="" hold_snapshot="" next_retry=0
      notice "▲  Paused by user. Run 'syncalibur resume' or press [p] in 'syncalibur status' to resume."
      for rc in 1 2 3 4 5; do
        nap "${POLL_INTERVAL}"
        [[ -f "${PAUSE_FILE}" && ! -f "${UPD_TRIGGER_FILE}" ]] || break
      done
      continue
    fi

    # Until then the files may be half of something that nobody wrote
    if ! recover_interrupted_sync; then
      look_again=1 checked=""
      sync_is_stalled "${RECOVER_PROBLEM}"
      nap "${POLL_INTERVAL}"
      continue
    fi
    if ! branch="$(get_branch)"; then
      look_again=1 checked=""
      sync_is_stalled "Detached HEAD, no branch is checked out"
      nap "${POLL_INTERVAL}"
      continue
    fi
    branch="${branch#heads/}"
    if busy="$(repo_busy)"; then
      look_again=1 checked=""
      sync_is_stalled "Git operation in progress (${busy})"
      nap "${POLL_INTERVAL}"
      continue
    fi
    sync_is_not_stalled

    if (( was_paused )); then
      was_paused=0
      LAST_NOTICE=""
      if declare -F reattach_undone > /dev/null; then reattach_undone || true; fi
    fi

    # The trigger is gone only now that this cycle can act on it
    if [[ -f "${SYNC_TRIGGER_FILE}" ]]; then
      rm -f "${SYNC_TRIGGER_FILE}" 2>/dev/null || true
      force_sync=1
    fi

    # Dynamically resolve current repository mode on every iteration so mode changes
    # from 'syncalibur mode', TUI [m], or .syncalibur/repos.list take effect immediately.
    MODE="$(resolve_current_repo_mode "${REPO_ROOT}")"
    remote="$(get_remote)"

    # Strict Manual Mode Barrier: In manual mode, background auto-sync, auto-commit,
    # and auto-push are completely disabled. The daemon only acts when force_sync is
    # explicitly triggered (via 'syncalibur sync', 'syncalibur save', or [s] in TUI cockpit).
    if [[ "${MODE}" == "manual" ]] && (( ! force_sync )); then
      look_again=1 checked="" push_pending=0 idle_snapshot=""
      local unpushed_now=0
      unpushed_now="$(unpushed_count "${remote}" "${branch}" 2>/dev/null || echo 0)"
      if has_changes_in_scope; then
        notice "⏸  Manual mode active; uncommitted changes detected. Run 'syncalibur save [msg]' or press [s] to sync."
      elif (( unpushed_now > 0 )); then
        notice "⏸  Manual mode active; ${unpushed_now} unpushed commit(s). Run 'syncalibur save' or press [s] to push."
      else
        notice "⏸  Manual mode active (idle • on-demand quicksave only)."
      fi
      (( noop_looks < 2 )) || nap "$(( noop_looks < POLL_INTERVAL ? noop_looks : POLL_INTERVAL ))"
      drain_events
      if wait_for_work 15 "${cycle_marks}" && [[ "${FS_WATCHER}" != "polling" ]]; then noop_looks=$(( noop_looks + 1 )); else noop_looks=0; fi
      continue
    fi

    # --- 1) Bidirectional Sync (fetch remote & fast-forward / rebase) --------
    # A new commit may be the solution of what blocks the pull: don't wait for the interval
    rc="${force_sync}"
    last_pull="${LAST_BI_SYNC_TS}" was_offline=0
    [[ -f "${OFFLINE_FLAG_FILE}" ]] && was_offline=1
    if (( PULL_BLOCKED )) && [[ "$(git rev-parse -q --verify HEAD)" != "${blocked_head}" ]]; then rc=1; fi
    safe_bidirectional_sync "${remote}" "${branch}" "${rc}" && rc=0 || rc=$?
    # 1 = blocked: go on committing local edits, so that nothing stays uncommitted for days, but push nothing
    if ! on_branch "${branch}"; then
      look_again=1 checked=""
      continue
    fi
    # Without a watcher that runs all the time nobody looked meanwhile
    [[ "${last_pull}" == "${LAST_BI_SYNC_TS}" ]] || (( WATCHER_READY )) || look_again=1
    if (( was_offline )) && [[ ! -f "${OFFLINE_FLAG_FILE}" ]]; then next_retry=0; fi

    # --- 2) Stage & commit local file changes --------------------------------
    now="$(date +%s)"
    (( WATCHER_READY )) && full_check=60 || full_check=15
    if (( look_again || force_sync || now - last_look >= full_check )); then
      look_again=0
      last_look="${now}"
      if (( fs_event )) && [[ "${FS_WATCHER}" != "polling" ]]; then noop_looks=$(( noop_looks + 1 )); else noop_looks=0; fi
      drain_events
      if has_changes_in_scope; then
        snap="$(snapshot)"
        if (( ! force_sync )) && [[ "${snap}" == "${idle_snapshot}" ]]; then
          : # Nothing in it that can be committed
        elif (( ! force_sync )) && [[ "${snap}" == "${hold_snapshot}" ]] && (( now < next_hold_retry )); then
          : # The last commit failed; try again later
        else
          if [[ "${snap}" != "${hold_snapshot}" ]]; then
            hold_delay=15
            log "✦ Changes detected; waiting for writes to settle..."
          fi
          (( force_sync )) || wait_for_quiet
          look_again=1
          # 'undo' pauses first, and then puts files back that look like new ones
          if [[ -f "${PAUSE_FILE}" ]] || ! on_branch "${branch}" || repo_busy > /dev/null; then
            checked=""
            continue
          fi
          # Taken before the commit: an edit made while it runs has to look like something new
          snap="$(snapshot)"
          commit_rc=0
          commit_changes || commit_rc=$?
          case "${commit_rc}" in
            0)
              noop_looks=0
              idle_snapshot="" hold_snapshot=""
              last_commit_ts="$(date +%s)"
              (( first_commit_ts )) || first_commit_ts="${last_commit_ts}"
              # It won't get quiet before the push either
              (( ! NEVER_QUIET )) || first_commit_ts=$(( last_commit_ts - MAX_DEBOUNCE ))
              ;;
            2) idle_snapshot="${snap}" hold_snapshot="" ;;
            *)
              idle_snapshot="" hold_snapshot="${snap}"
              next_hold_retry=$(( $(date +%s) + hold_delay ))
              # Without a new edit it will hardly work next time either
              if (( ! fs_event && hold_delay < 240 )); then hold_delay=$(( hold_delay * 2 )); fi
              ;;
          esac
        fi
      else
        idle_snapshot="" hold_snapshot="" QUARANTINED=() HELD=()
      fi

      # --- 3) Anything to push? Also finds commits made by hand, before a pause or while a pull was blocked
      if commits_to_push "${remote}" "${branch}"; then
        push_pending=1
      else
        push_pending=0
      fi
      if (( ! PULL_BLOCKED )) && [[ -z "${hold_snapshot}" ]]; then settle_push_state "${UNPUSHED}"; fi
    fi
    if [[ "${checked}" != "${remote}/${branch}@$(git rev-parse -q --verify HEAD)" ]]; then
      checked="${remote}/${branch}@$(git rev-parse -q --verify HEAD)"
      if commits_to_push "${remote}" "${branch}"; then push_pending=1; else push_pending=0; fi
    fi
    (( PULL_BLOCKED )) && blocked_head="$(git rev-parse -q --verify HEAD)"
    (( force_sync )) && next_retry=0

    # --- 4) Push to remote, batching rapid bursts and auto-squashing/auto-PR --
    wait_secs="${POLL_INTERVAL}"
    now="$(date +%s)"
    # A backup URL that refuses must not hold up the one that the other computers pull from
    only_main=0
    if (( push_pending && MIRROR_BEHIND && now < next_retry )) && [[ "$(git rev-parse -q --verify HEAD)" != "${tried_head}" ]]; then
      only_main=1
    fi
    if (( push_pending && ! PULL_BLOCKED && (only_main || now >= next_retry) )) && [[ ! -f "${PAUSE_FILE}" ]]; then
      local remaining=$(( BURST_COOLDOWN - (now - last_commit_ts) ))
      # Not forever: somebody may be writing all day
      if (( ! force_sync && BURST_COOLDOWN > 0 && last_commit_ts > 0 && remaining > 0 && now - first_commit_ts < MAX_DEBOUNCE )); then
        notice "⏳ Batching rapid edits before the push (${BURST_COOLDOWN}s cooldown)..."
        (( remaining < wait_secs )) && wait_secs="${remaining}"
      else
        local was_burst=0
        if (( UNPUSHED >= TIDY_THRESHOLD )); then
          was_burst=1
        fi

        # Squashing rewrites commits: not when one of them is on a remote already
        if (( was_burst )) && [[ "${AUTO_TIDY}" == "true" ]] && ! range_is_published "refs/remotes/$(get_fetch_remote "${remote}")/${branch}"; then
          log "◈ Adaptive Auto-Tidy: Squashing ${UNPUSHED} burst micro-commits (threshold: ${TIDY_THRESHOLD}) into 1 clean conventional commit..."
          cmd_tidy "${REPO_ROOT}" >> "${LOG_FILE}" 2>&1 || true
          commits_to_push "${remote}" "${branch}" || true
        fi

        # Determine target: Pull Request vs Direct Remote Push
        local should_open_pr=0
        if [[ "${AUTO_PR}" == "true" ]]; then
          should_open_pr=1
        elif [[ "${AUTO_PR}" == "burst" ]] && (( was_burst )); then
          should_open_pr=1
        fi

        rc=0 took="${SECONDS}"
        if (( only_main )); then
          should_open_pr=0
        fi
        if (( should_open_pr )); then
          log "⇄ Auto-PR triggered (${UNPUSHED} commit(s)); opening/updating Pull Request for '${branch}'..."
          cmd_pr "${branch}" >> "${LOG_FILE}" 2>&1 || rc=1
          if (( rc == 0 )); then
            git update-ref "refs/syncalibur/pr/${branch}" "refs/heads/${branch}" 2>/dev/null || true
          fi
        else
          push_changes "${remote}" "${branch}" "${only_main}" || rc=$?
        fi
        tried_head="$(git rev-parse -q --verify HEAD)"

        look_again=1 checked=""
        if (( only_main && rc == 0 )); then
          last_commit_ts=0 first_commit_ts=0
        elif (( only_main )); then
          next_retry=$(( $(date +%s) + offline_delay ))
        fi
        (( only_main )) || case "${rc}" in
          0)
            push_pending=0 last_commit_ts=0 first_commit_ts=0 next_retry=0 retry_delay="${RETRY_BASE}"
            LAST_NOTICE=""
            ;;
          3) next_retry=$(( $(date +%s) + offline_delay )) ;;
          *)
            # Blocked: the pull decides when it goes on
            if (( ! PULL_BLOCKED )); then
              # A backup that says nothing costs its whole time limit, and nothing else happens meanwhile
              took=$(( (SECONDS - took) * 5 ))
              (( took <= PUSH_TIMEOUT * 5 )) || took=$(( PUSH_TIMEOUT * 5 )) # the computer may have slept
              (( MIRROR_BEHIND && took > retry_delay )) || took="${retry_delay}"
              next_retry=$(( $(date +%s) + took ))
              (( rc == 4 )) || log "↻ Retrying the push in ${took}s."
              retry_delay=$(( retry_delay * 2 > RETRY_MAX ? RETRY_MAX : retry_delay * 2 ))
            fi
            ;;
        esac
      fi
    fi
    force_sync=0

    # Until when is there nothing to do, unless something changes?
    if (( wait_secs == POLL_INTERVAL && ! look_again )); then
      now="$(date +%s)"
      wait_secs=$(( last_look + full_check - now ))
      [[ "${BIDIRECTIONAL_SYNC}" != "true" ]] || wait_secs=$(( LAST_BI_SYNC_TS + PULL_INTERVAL - now < wait_secs ? LAST_BI_SYNC_TS + PULL_INTERVAL - now : wait_secs ))
      [[ "${SELF_AUTO_UPDATE}" != "true" ]] || wait_secs=$(( LAST_SELF_CHECK_TS + SELF_CHECK_INTERVAL - now < wait_secs ? LAST_SELF_CHECK_TS + SELF_CHECK_INTERVAL - now : wait_secs ))
      [[ -z "${hold_snapshot}" ]] || wait_secs=$(( next_hold_retry - now < wait_secs ? next_hold_retry - now : wait_secs ))
      (( ! push_pending || PULL_BLOCKED )) || wait_secs=$(( next_retry - now < wait_secs ? next_retry - now : wait_secs ))
      (( wait_secs > POLL_INTERVAL )) || wait_secs="${POLL_INTERVAL}"
    fi
    # Something writes all the time, but nothing that is synced (an ignored log file)
    (( noop_looks < 3 )) || nap "$(( noop_looks < POLL_INTERVAL ? noop_looks : POLL_INTERVAL ))"

    fs_event=0
    if wait_for_work "${wait_secs}" "${cycle_marks}"; then
      fs_event=1
      look_again=1
    fi
  # Hides the lock from every child (alert windows, webhooks, git gc) and from the self-update exec;
  # bash itself keeps holding it on a private close-on-exec copy.
  done 9>&-
}

# ==============================================================================
# Cross-Platform Service Management & Global CLI Wiring
# ==============================================================================

# Desktop autostart entries only do something where a desktop session logs in
has_desktop_session() {
  [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}${XDG_CURRENT_DESKTOP:-}" || -d /usr/share/xsessions || -d /usr/share/wayland-sessions ]]
}

# The user's crontab without this service's line. The marker must end the line: "syncalibur" is also the beginning
# of "syncalibur-work".
crontab_without_us() {
  CRON_TAG="# syncalibur:${SERVICE_NAME}" awk '
    { tag = ENVIRON["CRON_TAG"]; line = $0; sub(/[ \t]+$/, "", line) }
    substr(line, length(line) - length(tag) + 1) != tag { print }' <<< "$1"
}

# read_crontab: sets CRONTAB_TEXT; returns 1 when the crontab exists but can't be read, so nobody overwrites it
read_crontab() {
  local err
  CRONTAB_TEXT=""
  command -v crontab >/dev/null 2>&1 || return 1
  CRONTAB_TEXT="$(crontab -l 2>/dev/null)" && return 0
  CRONTAB_TEXT=""
  err="$(crontab -l 2>&1 >/dev/null || true)"
  [[ -z "${err}" || "${err}" == *"no crontab"* ]]
}

write_crontab() {
  if [[ -n "$1" ]]; then
    printf '%s\n' "$1" | crontab - 2>/dev/null
  else
    crontab -r 2>/dev/null || printf '' | crontab - 2>/dev/null
  fi
}

is_service_installed() {
  case "${SERVICE_BACKEND}" in
    systemd)         [[ -f "${UNIT_FILE}" ]] ;;
    launchd)         [[ -f "${PLIST_FILE}" ]] ;;
    windows-startup) [[ -f "$(win_startup_vbs_path)" ]] ;;
    cron)
      if read_crontab && [[ -n "${CRONTAB_TEXT}" && "$(crontab_without_us "${CRONTAB_TEXT}")" != "${CRONTAB_TEXT}" ]]; then
        return 0
      fi
      [[ -f "${DESKTOP_FILE}" ]] && has_desktop_session
      ;;
  esac
}

# There is one systemd/launchd service, for the repository in the config file. Every other repository (fleet) has
# a daemon of its own.
service_is_for_this_repo() {
  local top
  case "${SERVICE_BACKEND}" in systemd | launchd) ;; *) return 1 ;; esac
  is_service_installed || return 1
  top="$(git -C "$(configured_repo_path)" rev-parse --show-toplevel 2>/dev/null)" || return 1
  same_path "${top}" "${REPO_ROOT}"
}

# wait_for_daemon <seconds>
wait_for_daemon() {
  local tries=$(( $1 * 5 ))
  while (( tries-- > 0 )); do
    daemon_is_running && return 0
    sleep 0.2
  done
  return 1
}

install_global_cli_and_completions() {
  mkdir -p "${HOME}/.local/bin" 2>/dev/null || true
  ln -sf "${SCRIPT_PATH}" "${HOME}/.local/bin/syncalibur" 2>/dev/null \
    || echo "▲  Could not link ${HOME}/.local/bin/syncalibur; run ${SCRIPT_PATH} directly." >&2

  local bash_comp_dir="${HOME}/.local/share/bash-completion/completions"
  mkdir -p "${bash_comp_dir}" 2>/dev/null || true
  cat > "${bash_comp_dir}/syncalibur" 2>/dev/null << 'EOF' || true
_syncalibur_completions() {
  local cur="${COMP_WORDS[COMP_CWORD]}" words=""
  local cmds="save push commit check commit-msg undo redo pull sync status watch logs pause resume mode shield checkpoint tidy \
    resolve abort pr release hook prompt fleet doctor notify alert install uninstall start stop restart version help"
  COMPREPLY=()
  if (( COMP_CWORD == 1 )); then
    COMPREPLY=( $(compgen -W "${cmds}" -- "${cur}") )
    return
  fi
  case "${COMP_WORDS[1]}" in
    fleet)
      if (( COMP_CWORD == 2 )); then
        COMPREPLY=( $(compgen -W "status add remove scan start stop" -- "${cur}") )
        return
      fi
      [[ "${COMP_WORDS[2]}" == "add" ]] && words="--mode=autopilot --mode=manual --remote="
      ;;
    status)     words="--static" ;;
    watch)      words="--plain" ;;
    install)    words="--force" ;;
    save|push|commit) words="-m --tidy --no-shield --dry-run" ;;
    undo)       words="--revert" ;;
    mode)       COMPREPLY=( $(compgen -W "autopilot manual status --local --global" -- "${cur}") ); return ;;
    release)    COMPREPLY=( $(compgen -W "auto patch minor major --dry-run --draft" -- "${cur}") ); return ;;
    shield)     COMPREPLY=( $(compgen -W "on off toggle status" -- "${cur}") ); return ;;
    hook)       COMPREPLY=( $(compgen -W "install uninstall status" -- "${cur}") ); return ;;
    resolve)    words="--ours --theirs --both" ;;
    checkpoint) COMPREPLY=( $(compgen -W "list save" -- "${cur}") ); return ;;
    alert)      words="--test --wait" ;;
    pr)         COMPREPLY=( $(compgen -W "main --dry-run --preview" -- "${cur}") ); return ;;
  esac
  local IFS=$'\n'
  if [[ "${cur}" == -* ]]; then
    IFS=$' \t\n'
    COMPREPLY=( $(compgen -W "${words}" -- "${cur}") )
  else
    compopt -o filenames 2>/dev/null
    COMPREPLY=( $(compgen -d -- "${cur}") )
  fi
}
complete -F _syncalibur_completions syncalibur
EOF
}

start_background_nohup() {
  local pid child tries=75
  if pid="$(daemon_pid)"; then
    echo "▲  Syncalibur is already running for ${REPO_ROOT} (PID ${pid})."
    return 0
  fi
  ensure_go_engine || true
  if [[ -x "${GO_ENGINE_BIN}" ]]; then
    SYNCALIBUR_BACKGROUND=1 SYNCALIBUR_CONFIG="${CONFIG_FILE}" \
      nohup "${GO_ENGINE_BIN}" daemon-exec "${SCRIPT_PATH}" run </dev/null >> "${LOG_FILE}" 2>&1 &
  else
    # shellcheck disable=SC2016 # expanded by the inner bash
    SYNCALIBUR_BACKGROUND=1 SYNCALIBUR_CONFIG="${CONFIG_FILE}" \
      nohup bash -c 'exec -a syncalibur bash "$1" run' _ "${SCRIPT_PATH}" </dev/null >> "${LOG_FILE}" 2>&1 &
  fi
  child=$!
  # Up to 15 s: a daemon waits 5 s for the lock before it gives up
  while (( tries-- > 0 )) && kill -0 "${child}" 2>/dev/null; do
    if daemon_is_running; then
      # The lock may still be the old daemon's, on its way out
      sleep 0.5
      if kill -0 "${child}" 2>/dev/null && pid="$(daemon_pid)"; then
        echo "✓ Syncalibur started for ${REPO_ROOT} (PID ${pid})."
        echo "  Status: syncalibur status   Log: syncalibur logs"
        return 0
      fi
    fi
    sleep 0.2
  done
  echo "✕ Failed to start for ${REPO_ROOT}. Last log lines (${LOG_FILE}):" >&2
  tail -n 3 "${LOG_FILE}" 2>/dev/null | sed 's/^/    /' >&2
  return 1
}

# wait_for_lock_release <seconds>
wait_for_lock_release() {
  local tries=$(( $1 * 5 ))
  while (( tries-- > 0 )); do
    daemon_is_running || return 0
    sleep 0.2
  done
  return 1
}

# Returns 1, with the daemon left alone, when it can't be stopped
stop_background_pid() {
  local pids pid group
  if ! daemon_is_running; then
    echo "ℹ  Syncalibur is not running for ${REPO_ROOT}."
    rm -f "${PID_FILE}" "${DAEMON_FILE}"
    return 0
  fi
  find_daemon
  # Unquoted on purpose below: either may be empty
  pids="${DAEMON_SUPERVISOR_PID} ${DAEMON_BASH_PID}"
  if [[ -z "${pids// /}" ]]; then
    echo "✕ A daemon is running for ${REPO_ROOT}, but its process could not be identified; it was left alone." >&2
    echo "  Find it with 'ps -ef | grep syncalibur' and stop it with 'kill <PID>'." >&2
    return 1
  fi
  echo "○ Stopping Syncalibur for ${REPO_ROOT} (PID ${DAEMON_SUPERVISOR_PID:-${DAEMON_BASH_PID}})..."
  # shellcheck disable=SC2086
  kill ${pids} 2>/dev/null || true
  if ! wait_for_lock_release 4; then
    # bash runs its exit handler only when the command it waits for ends: end a push or fetch that is still going
    find_daemon
    if [[ -n "${DAEMON_BASH_PID}" ]]; then
      for pid in $(descendants_of "${DAEMON_BASH_PID}"); do kill "${pid}" 2>/dev/null; done
    fi
    if ! wait_for_lock_release 6; then
      find_daemon
      for pid in ${DAEMON_BASH_PID} ${DAEMON_SUPERVISOR_PID}; do
        group="$(descendants_of "${pid}")"
        # shellcheck disable=SC2086
        kill -9 "${pid}" ${group} 2>/dev/null || true
      done
      if ! wait_for_lock_release 3; then
        echo "✕ Could not stop it; it is still running." >&2
        return 1
      fi
    fi
  fi
  rm -f "${PID_FILE}" "${DAEMON_FILE}"
  echo "✓ Syncalibur stopped."
}

# launchd wants XML
xml_text() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<< "$1"
}

cmd_install() {
  local arg program="" autostart=1
  ensure_go_engine || warn_no_engine
  # There is one service, and it has one repository
  if [[ -n "${REPLACED_REPO:-}" && -d "${REPLACED_REPO}" ]] && is_service_installed && ! [[ "${REPLACED_REPO}" -ef "${WATCH_PATH}" ]]; then
    echo -e "${C_AMBER}▲ The service was for ${REPLACED_REPO}. It is for ${REPO_ROOT} now, and nothing syncs the other one any more.${C_RESET}"
    echo "  To sync both: syncalibur fleet add $(shell_quote "${REPLACED_REPO}"); syncalibur fleet start"
  fi
  install_global_cli_and_completions

  if [[ ! -f "${CONFIG_FILE}" || "${CONFIG_FILE}" == "$(resolve_path "${EXAMPLE_ENV_FILE}")" ]]; then
    save_repo_path_to_env "${WATCH_PATH}"
    echo "✦ Created local config file: ${CONFIG_FILE} (watching ${WATCH_PATH})"
  fi

  # A daemon started by hand would keep the service waiting for its lock
  if daemon_is_running && ! { [[ "${SERVICE_BACKEND}" == "systemd" ]] && systemctl --user is-active --quiet "${SERVICE_NAME}"; }; then
    [[ "${SERVICE_BACKEND}" == "launchd" && -f "${PLIST_FILE}" ]] && launchctl unload "${PLIST_FILE}" >/dev/null 2>&1
    stop_background_pid || return 1
  fi

  case "${SERVICE_BACKEND}" in
    systemd)
      local exec_start_cmd="/usr/bin/env bash \"${SCRIPT_PATH}\" run"
      if [[ -x "${GO_ENGINE_BIN}" ]]; then
        exec_start_cmd="\"${GO_ENGINE_BIN}\" daemon-exec \"${SCRIPT_PATH}\" run"
      fi
      mkdir -p "$(dirname "${UNIT_FILE}")"
      # %% because systemd expands %x; BACKGROUND=1 because the log file already has every line the journal would get
      cat > "${UNIT_FILE}" << EOF || { echo "✕ Could not write '${UNIT_FILE}'." >&2; return 1; }
[Unit]
Description=Syncalibur - Git Auto-Sync Daemon for $(basename "${REPO_ROOT//%/%%}")
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${REPO_ROOT//%/%%}
Environment="SYNCALIBUR_CONFIG=${CONFIG_FILE//%/%%}"
Environment="SYNCALIBUR_BACKGROUND=1"
ExecStart=${exec_start_cmd//%/%%}
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
      systemctl --user daemon-reload \
        && systemctl --user enable "${SERVICE_NAME}" >/dev/null 2>&1 \
        && systemctl --user restart "${SERVICE_NAME}" \
        || { echo "✕ Could not enable/start systemd service '${SERVICE_NAME}'." >&2; return 1; }
      command -v loginctl >/dev/null 2>&1 && loginctl enable-linger "${USER:-$(id -un)}" 2>/dev/null || true
      ;;

    launchd)
      mkdir -p "$(dirname "${PLIST_FILE}")"
      if [[ -x "${GO_ENGINE_BIN}" ]]; then
        set -- "${GO_ENGINE_BIN}" daemon-exec "${SCRIPT_PATH}" run
      else
        set -- /bin/bash "${SCRIPT_PATH}" run
      fi
      for arg in "$@"; do
        program="${program}    <string>$(xml_text "${arg}")</string>"$'\n'
      done
      cat > "${PLIST_FILE}" << EOF || { echo "✕ Could not write '${PLIST_FILE}'." >&2; return 1; }
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
${program}  </array>
  <key>WorkingDirectory</key>
  <string>$(xml_text "${REPO_ROOT}")</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$(xml_text "${HOME}")/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>SYNCALIBUR_CONFIG</key>
    <string>$(xml_text "${CONFIG_FILE}")</string>
    <key>SYNCALIBUR_BACKGROUND</key>
    <string>1</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$(xml_text "${LOG_FILE}")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_text "${LOG_FILE}")</string>
</dict>
</plist>
EOF
      launchctl unload "${PLIST_FILE}" >/dev/null 2>&1 || true
      launchctl load -w "${PLIST_FILE}" || { echo "✕ launchctl load failed." >&2; return 1; }
      ;;

    windows-startup)
      local vbs_file bash_win script_win config_win
      vbs_file="$(win_startup_vbs_path)"
      mkdir -p "$(dirname "${vbs_file}")"
      if command -v cygpath >/dev/null 2>&1; then
        bash_win="$(cygpath -w "$(command -v bash)")"
        script_win="$(cygpath -w "${SCRIPT_PATH}")"
        config_win="$(cygpath -w "${CONFIG_FILE}")"
      else
        bash_win="bash.exe"
        script_win="${SCRIPT_PATH}"
        config_win="${CONFIG_FILE}"
      fi
      cat > "${vbs_file}" << EOF || autostart=0
Set WshShell = CreateObject("WScript.Shell")
Set WshEnv = WshShell.Environment("PROCESS")
WshEnv("SYNCALIBUR_CONFIG") = "${config_win}"
WshShell.Run """${bash_win}"" ""${script_win}"" start", 0, False
EOF
      start_background_nohup || return 1
      ;;

    cron)
      autostart=0
      if read_crontab; then
        # % starts a new line in a crontab
        local cron_line="@reboot SYNCALIBUR_CONFIG=\"${CONFIG_FILE}\" \"${SCRIPT_PATH}\" start >/dev/null 2>&1"
        local others
        others="$(crontab_without_us "${CRONTAB_TEXT}")"
        write_crontab "${others}${others:+$'\n'}${cron_line//%/\\%} # syncalibur:${SERVICE_NAME}" && autostart=1
      fi
      if has_desktop_session && mkdir -p "$(dirname "${DESKTOP_FILE}")" 2>/dev/null; then
        cat > "${DESKTOP_FILE}" 2>/dev/null << EOF && autostart=1
[Desktop Entry]
Type=Application
Name=Syncalibur (${SERVICE_NAME})
Exec=/usr/bin/env "SYNCALIBUR_CONFIG=${CONFIG_FILE}" "${SCRIPT_PATH}" start
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
      fi
      start_background_nohup || return 1
      ;;
  esac

  wait_for_daemon 10 || true
  print_syncalibur_dashboard
  if ! daemon_is_running; then
    echo "  ${C_AMBER}${C_BOLD}▲ Installed, but the daemon is not running yet.${C_RESET} See why: syncalibur logs" >&2
    return 1
  fi
  echo "  ${C_GREEN}${C_BOLD}✓ Syncalibur is installed and watching ${WATCH_PATH}.${C_RESET}"
  if (( ! autostart )); then
    echo "  ${C_AMBER}▲ Nothing starts it after a reboot here (no crontab, no desktop session). Then run: syncalibur start${C_RESET}"
  fi
  if ! ensure_go_engine; then
    echo "  ${C_AMBER}▲ Without Go there is no secret scan, so commits are held until you install it: $(go_install_hint)${C_RESET}"
  fi
  if [[ -z "$(get_push_urls "$(get_remote)")" && "${AUTO_CREATE_REMOTE}" != "true" ]]; then
    echo "  ${C_AMBER}▲ This repository has no remote yet, so nothing leaves this computer: git remote add origin <url>${C_RESET}"
  fi
  echo ""
}

cmd_uninstall() {
  local rc=0
  case "${SERVICE_BACKEND}" in
    systemd)
      if [[ -f "${UNIT_FILE}" ]]; then
        systemctl --user disable --now "${SERVICE_NAME}" >/dev/null 2>&1 || true
        rm -f "${UNIT_FILE}"
        systemctl --user daemon-reload 2>/dev/null || true
        echo "✓ Removed systemd service '${SERVICE_NAME}'."
      fi
      ;;
    launchd)
      if [[ -f "${PLIST_FILE}" ]]; then
        launchctl unload -w "${PLIST_FILE}" >/dev/null 2>&1 || true
        rm -f "${PLIST_FILE}"
        echo "✓ Removed macOS LaunchAgent '${PLIST_LABEL}'."
      fi
      ;;
    windows-startup)
      rm -f "$(win_startup_vbs_path)"
      echo "✓ Removed Windows Startup launcher."
      ;;
    cron)
      if read_crontab; then
        local others
        others="$(crontab_without_us "${CRONTAB_TEXT}")"
        if [[ "${others}" != "${CRONTAB_TEXT}" ]]; then
          write_crontab "${others}" || { echo "✕ Could not change the crontab; remove the '# syncalibur:${SERVICE_NAME}' line with 'crontab -e'." >&2; rc=1; }
        fi
      fi
      rm -f "${DESKTOP_FILE}"
      (( rc == 0 )) && echo "✓ Removed autostart entries."
      ;;
  esac
  stop_background_pid || rc=1
  return "${rc}"
}

cmd_start() {
  local pid
  ensure_go_engine || warn_no_engine
  if service_is_for_this_repo; then
    if pid="$(daemon_pid)"; then
      echo "▲  Syncalibur is already running for ${REPO_ROOT} (PID ${pid})."
      return 0
    fi
    case "${SERVICE_BACKEND}" in
      systemd) systemctl --user start "${SERVICE_NAME}" || { echo "✕ systemd could not start '${SERVICE_NAME}'." >&2; return 1; } ;;
      launchd) launchctl start "${PLIST_LABEL}" 2>/dev/null || launchctl load -w "${PLIST_FILE}" 2>/dev/null \
        || { echo "✕ launchd could not start '${PLIST_LABEL}'." >&2; return 1; } ;;
    esac
    report_service_start "Started"
    return 0
  fi
  start_background_nohup
}

warn_no_engine() {
  echo "▲  No secret scan: the engine is not built, so commits are held back." >&2
  if command -v go >/dev/null 2>&1; then
    echo "   Building it failed: $(head -n 3 "${GO_ENGINE_BIN%/*}/.build-failed" 2>/dev/null | tr '\n' ' ')" >&2
  else
    echo "   Install Go, the daemon picks it up by itself: $(go_install_hint)" >&2
  fi
}

report_service_start() {
  if wait_for_daemon 8; then
    echo "✓ $1 ${SERVICE_BACKEND} service '${SERVICE_NAME}' (${REPO_ROOT})."
  else
    echo "▲  $1 ${SERVICE_BACKEND} service '${SERVICE_NAME}', but its daemon is not up yet. Look at: syncalibur logs"
  fi
}

cmd_stop() {
  if service_is_for_this_repo; then
    case "${SERVICE_BACKEND}" in
      systemd)
        if systemctl --user is-active --quiet "${SERVICE_NAME}"; then
          systemctl --user stop "${SERVICE_NAME}" || { echo "✕ systemd could not stop '${SERVICE_NAME}'." >&2; return 1; }
          # One started by hand may be running next to a service that waits for its lock
          daemon_is_running && { stop_background_pid || return 1; }
          echo "✓ Stopped systemd user service '${SERVICE_NAME}' (${REPO_ROOT})."
          return 0
        fi
        ;;
      launchd)
        # Without unload, KeepAlive would start it again
        launchctl unload "${PLIST_FILE}" >/dev/null 2>&1 || true
        daemon_is_running && { stop_background_pid || return 1; }
        echo "✓ Stopped macOS LaunchAgent '${PLIST_LABEL}' (${REPO_ROOT})."
        return 0
        ;;
    esac
  fi
  stop_background_pid
}

cmd_restart() {
  ensure_go_engine || warn_no_engine
  # Nothing has recovered yet: drop the report without the "recovered" message. If it still fails, it comes back.
  rm -f "${FAIL_REPORT_FILE}"
  if service_is_for_this_repo; then
    case "${SERVICE_BACKEND}" in
      systemd)
        if ! systemctl --user is-active --quiet "${SERVICE_NAME}" && daemon_is_running; then
          stop_background_pid || return 1
        fi
        systemctl --user restart "${SERVICE_NAME}" || { echo "✕ systemd could not restart '${SERVICE_NAME}'." >&2; return 1; }
        ;;
      launchd)
        launchctl unload "${PLIST_FILE}" >/dev/null 2>&1 || true
        daemon_is_running && { stop_background_pid || return 1; }
        launchctl load -w "${PLIST_FILE}" || { echo "✕ launchd could not start '${PLIST_LABEL}'." >&2; return 1; }
        ;;
    esac
    report_service_start "Restarted"
    return 0
  fi
  if ! stop_background_pid; then
    echo "  The old daemon keeps syncing; no second one was started." >&2
    return 1
  fi
  start_background_nohup
}

cmd_status() {
  local is_static=false target_arg="" a
  for a in "$@"; do
    case "${a}" in
      --static) is_static=true ;;
      -*) echo "✕ Unknown option '${a}'. Usage: syncalibur status [--static] [path]" >&2; return 2 ;;
      *) [[ -n "${target_arg}" ]] || target_arg="${a}" ;;
    esac
  done
  if [[ -n "${target_arg}" && ! -d "$(normalize_path_input "${target_arg}")" ]]; then
    echo "✕ '${target_arg}' is not a folder." >&2
    return 2
  fi

  if [[ -t 0 && -t 1 ]] && [[ "${is_static}" != "true" ]] && ensure_go_engine; then
    "${GO_ENGINE_BIN}" status "${SCRIPT_PATH}" "${REPO_ROOT}"
    return $?
  fi

  cd "${REPO_ROOT}" || return 1
  print_syncalibur_dashboard

  if [[ -f "${FAIL_REPORT_FILE}" ]]; then
    local f_ts f_stage f_reason f_hint
    f_ts="$(sed -n '1p' "${FAIL_REPORT_FILE}")"
    f_stage="$(sed -n '2p' "${FAIL_REPORT_FILE}")"
    f_reason="$(sed -n '4p' "${FAIL_REPORT_FILE}")"
    f_hint="$(sed -n '5p' "${FAIL_REPORT_FILE}")"
    printf '  %s%s✕ Active Sync Failure Alert (%s — %s):%s\n' "${C_RED}" "${C_BOLD}" "${f_stage}" "${f_ts}" "${C_RESET}"
    printf '    %sReason :%s %s\n' "${C_RED}" "${C_RESET}" "${f_reason}"
    printf '    %sFix    :%s %s\n\n' "${C_AMBER}" "${C_RESET}" "${f_hint}"
  fi

  local path reason
  local -a blocked=()
  while IFS= read -r -d '' path; do
    reason="$(block_reason "${path}")" && blocked+=("    ${C_AMBER}⛨ ${path}${C_RESET} ${C_SLATE}— ${reason}${C_RESET}")
  done < <(changed_paths)
  if (( ${#blocked[@]} > 0 )); then
    printf '  %s%sSkipped Files (%d):%s\n' "${C_AMBER}" "${C_BOLD}" "${#blocked[@]}" "${C_RESET}"
    printf '%s\n' "${blocked[@]}"
    printf '\n'
  fi

  if [[ -f "${LOG_FILE}" ]]; then
    printf '  %s%sRecent Activity%s\n' "${C_GOLD}" "${C_BOLD}" "${C_RESET}"
    printf '  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
    local line
    while IFS= read -r line; do
      printf '  '
      format_log_line "${line}"
    done < <(tail -n 10 "${LOG_FILE}")
    printf '\n'
  fi
  return 0
}

cmd_logs() {
  print_syncalibur_dashboard
  if [[ ! -f "${LOG_FILE}" ]]; then
    # Not created here: the file is also the sign that a repository is being synced
    echo "  No log yet: Syncalibur has never run for ${REPO_ROOT}."
    return 1
  fi
  printf '  %s%s◈ Live Syncalibur Telemetry%s %s(Press Ctrl+C to exit)%s\n' "${C_GOLD}" "${C_BOLD}" "${C_RESET}" "${C_SLATE}" "${C_RESET}"
  printf '  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
  local line
  tail -n 20 -f "${LOG_FILE}" | while IFS= read -r line; do
    printf '  '
    format_log_line "${line}"
  done
}

cmd_version() {
  if ensure_go_engine; then
    # From its own folder: the engine reads the commit there, not that of the project you are in
    (cd "${SCRIPT_DIR}" && "${GO_ENGINE_BIN}" version)
  else
    echo "Syncalibur ${SYNCALIBUR_PLATFORM_VERSION}"
    warn_no_engine
  fi
}

cmd_release() {
  local bump="" dry_run="" draft="" arg
  for arg in "$@"; do
    case "${arg}" in
      auto | major | minor | patch)
        [[ -z "${bump}" ]] || { usage_error "'release' takes one of auto, major, minor, patch."; return 2; }
        bump="${arg}"
        ;;
      --dry-run) dry_run="--dry-run" ;;
      --draft) draft="--draft" ;;
      *) is_repo_path_arg "${arg}" || { usage_error "'release' does not know '${arg}' (auto, major, minor, patch, --dry-run, --draft)."; return 2; } ;;
    esac
  done
  if ! ensure_go_engine; then
    echo "✕ Go engine required for automated release calculation." >&2
    return 1
  fi
  cd "${REPO_ROOT}" || return 1
  if [[ -z "${dry_run}" ]]; then
    assert_git_operable "${REPO_ROOT}" || return 1
    if ! git diff --cached --quiet; then
      echo -e "${C_RED}✕ There are staged changes, and they would end up in the release commit. Commit or unstage them first.${C_RESET}" >&2
      return 1
    fi
  fi
  "${GO_ENGINE_BIN}" release "${bump:-auto}" ${dry_run} ${draft} "${REPO_ROOT}"
}

# Plain text: --help must not probe the network or touch the repository
usage() {
  cat << EOF

  ${C_GOLD}${C_BOLD}Syncalibur${C_RESET} ${SYNCALIBUR_PLATFORM_VERSION} ${C_SLATE}- git autopilot, one way or both${C_RESET}

  ${C_GOLD}${C_BOLD}Usage:${C_RESET} syncalibur ${C_CYAN}<command> [options] [repo path]${C_RESET}
  Without a path, a command is about the repository you are in, else about the configured one.

  ${C_GOLD}${C_BOLD}Save and sync:${C_RESET}
    ${C_CYAN}save | push [msg]${C_RESET}         Commit what is safe to commit, pull, push
    ${C_CYAN}${C_RESET}                            -m <msg>, --tidy (squash first), --no-shield (skip the checks once), --dry-run
    ${C_CYAN}commit [msg]${C_RESET}              Commit only, no push (same options, without --tidy)
    ${C_CYAN}pull${C_RESET}                      Get the remote's new commits, without overwriting your work
    ${C_CYAN}sync${C_RESET}                      Ask the running daemon to sync now
    ${C_CYAN}pause | resume${C_RESET}            Stop and restart auto-sync without stopping the daemon
    ${C_CYAN}mode [autopilot|manual]${C_RESET}   Show or set the mode (--local: only on this machine, --global: the default)

  ${C_GOLD}${C_BOLD}Check and protect:${C_RESET}
    ${C_CYAN}check${C_RESET}                     What would be committed, and what is held back (exit code 2: syntax, 3: secrets)
    ${C_CYAN}shield [on|off|status]${C_RESET}    Secret and syntax checks of this repository
    ${C_CYAN}hook [install|uninstall]${C_RESET}  Run the same check on every 'git commit'

  ${C_GOLD}${C_BOLD}Go back:${C_RESET}
    ${C_CYAN}undo [N]${C_RESET}                  Take the last N commits off this branch and pause auto-sync; your files stay as they are
    ${C_CYAN}undo --revert [N]${C_RESET}         Take the last N commits back with a new commit, also on the other machines
    ${C_CYAN}redo [N|--list]${C_RESET}           Bring undone commits back
    ${C_CYAN}resolve${C_RESET}                   Show conflicting files; keep --ours, --theirs (the remote's) or --both
    ${C_CYAN}abort${C_RESET}                     Cancel a merge or rebase that is in progress
    ${C_CYAN}checkpoint [list|save]${C_RESET}    List or create safety checkpoints
    ${C_CYAN}tidy${C_RESET}                      Squash the commits that are not pushed yet into one

  ${C_GOLD}${C_BOLD}Publish:${C_RESET}
    ${C_CYAN}pr [base] [--preview]${C_RESET}     Push a branch and open a pull request
    ${C_CYAN}release [bump]${C_RESET}            Version, changelog and tag; bump: auto, major, minor, patch (--dry-run)

  ${C_GOLD}${C_BOLD}Look:${C_RESET}
    ${C_CYAN}status [--static]${C_RESET}         Live dashboard (--static: print it once)
    ${C_CYAN}watch [--plain]${C_RESET}           Live list of pushes, pulls and conflicts
    ${C_CYAN}logs${C_RESET}                      Follow the log
    ${C_CYAN}prompt${C_RESET}                    Short status for a shell prompt (--format=zsh|bash|tmux|raw, --short)
    ${C_CYAN}doctor${C_RESET}                    Check the installation (exit code 1 when something is broken)
    ${C_CYAN}alert [--test]${C_RESET}            Show the last failure, or try the alert out
    ${C_CYAN}notify [msg]${C_RESET}              Send a test notification to Telegram or a webhook

  ${C_GOLD}${C_BOLD}Service:${C_RESET}
    ${C_CYAN}install [path]${C_RESET}            Watch a repository and start with the system
    ${C_CYAN}start | stop | restart${C_RESET}    The daemon of the installed repository, or of [repo path]
    ${C_CYAN}fleet <command>${C_RESET}           Several repositories: status, add <path>, remove <path>, scan [dir], start, stop
    ${C_CYAN}uninstall${C_RESET}                 Stop and remove the service
    ${C_CYAN}version${C_RESET}                   Print the version

EOF
}

if (( HELP_REQUESTED )); then
  usage
  exit 0
fi

# 'syncalibur undo | head': when the reader leaves, the command still has to finish what it began
case "${1:-}" in
  save | quicksave | push | commit | undo | recover | redo | tidy | pull | resolve | abort | pr | release | install | uninstall | start | stop | restart | fleet | mode | shield | hook)
    if (( BASH_VERSINFO[0] >= 4 )); then
      trap 'exec > /dev/null' PIPE
    elif [[ -p /dev/stdout ]]; then
      # This bash keeps text that it could not write, and puts it into the next pipe, which may be git's
      relay_output() {
        local line
        trap '' PIPE
        while IFS= read -r line || [[ -n "${line}" ]]; do printf '%s\n' "${line}" 2> /dev/null || break; done
        cat > /dev/null
      }
      if [[ /dev/stdout -ef /dev/stderr ]]; then exec > >(relay_output) 2>&1; else exec > >(relay_output); fi
    fi
    ;;
esac

case "${1:-}" in
  save | quicksave) shift; cmd_save "$@" ;;
  push)       shift; cmd_push "$@" ;;
  commit)     shift; cmd_commit "$@" ;;
  check | preflight) shift; cmd_check "$@" ;;
  commit-msg) shift; cmd_commit_msg "$@" ;;
  shield | shields) shift; cmd_shield "$@" ;;
  noshield)   shift; cmd_shield off "$@" ;;
  undo | recover) shift; cmd_undo "$@" ;;
  redo)       shift; cmd_redo "$@" ;;
  prompt)     shift; cmd_prompt "$@" ;;
  checkpoint | checkpoints) shift; cmd_checkpoint "$@" ;;
  release)    shift; cmd_release "$@" ;;
  version | --version | -v) cmd_version ;;
  tidy)       shift; cmd_tidy "$@" ;;
  mode)       shift; cmd_mode "$@" ;;
  hook)       shift; cmd_hook "$@" ;;
  install)    shift; cmd_install "$@" ;;
  uninstall)  shift; cmd_uninstall "$@" ;;
  start)      shift; cmd_start "$@" ;;
  stop)       shift; cmd_stop "$@" ;;
  restart)    shift; cmd_restart "$@" ;;
  status)     shift; cmd_status "$@" ;;
  logs | log) shift; cmd_logs "$@" ;;
  ui)         shift; cmd_ui "$@" ;;
  watch)      shift; cmd_watch "$@" ;;
  fleet)      shift; cmd_fleet "$@" ;;
  doctor)     shift; cmd_doctor "$@" ;;
  notify | telegram-test | webhook-test)
    shift
    cmd_notify "$@"
    ;;
  pr)         shift; cmd_pr "$@" ;;
  pull)       shift; cmd_pull "$@" ;;
  sync)       shift; cmd_sync "$@" ;;
  pause)      shift; cmd_pause "$@" ;;
  resume)     shift; cmd_resume "$@" ;;
  abort)      shift; cmd_abort "$@" ;;
  resolve)    shift; cmd_resolve "$@" ;;
  alert)      shift; cmd_alert "$@" ;;
  run)        run_daemon ;;
  *)
    echo "✕ Unknown command '${1}'. Run 'syncalibur --help' for the list." >&2
    exit 2
    ;;
esac
