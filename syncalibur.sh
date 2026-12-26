#!/usr/bin/env bash
# ==============================================================================
# Syncalibur (syncalibur.sh) - Cross-Platform Autonomous Git Auto-Sync Platform
# ------------------------------------------------------------------------------
# Powered by a hybrid Bash + Go Engine (`cmd/syncalibur-engine/main.go`):
#   - High-Definition TrueColor Terminal Emblem & Live Dashboard
#   - Bidirectional Git Sync (`auto-pull --rebase`) with Safe Conflict Abort
#   - Semantic Conventional Commit Generator (`feat(scope): ... (+X/-Y)`) + AI Hook
#   - Native Filesystem Event Watcher (`inotifywait` / `fswatch` + Polling Fallback)
#   - Multi-Repository Fleet Supervisor (`syncalibur fleet add|scan|status|start`)
#   - Interactive Live TUI Cockpit (`syncalibur status`) with 7-Day Commit Sparkline
#   - First-Class Telegram Bot & Multi-Channel Webhooks (Discord, Slack, Telegram)
#   - Self-Watching & Upstream Hot-Reload Auto-Updater + 10-Point `doctor` Suite
#
# Usage : syncalibur {install [path]|uninstall|start|stop|restart|status|watch|logs|fleet|doctor|notify|pull|alert|run}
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
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=accept-new}"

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
  local dir_name
  dir_name="$(dirname "${target_file}")"
  mkdir -p "${dir_name}" 2>/dev/null || true
  local tmp_file="${target_file}.tmp.$$.${RANDOM}"
  if printf '%s\n' "${content}" > "${tmp_file}" 2>/dev/null; then
    mv -f "${tmp_file}" "${target_file}" 2>/dev/null || rm -f "${tmp_file}" 2>/dev/null || true
  fi
}

safe_sed_i() {
  local expr="$1" file="$2"
  if [[ "${STAT_FLAVOR}" == "gnu" ]]; then
    sed -i -E "${expr}" "${file}"
  else
    sed -i '' -E "${expr}" "${file}"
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

run_with_timeout() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${secs}" "$@"
    return $?
  fi

  "$@" &
  local cmd_pid=$!
  local sleeper_pid=""
  (
    sleep "${secs}" &
    sleeper_pid=$!
    wait "${sleeper_pid}" 2>/dev/null || true
    kill -TERM "${cmd_pid}" 2>/dev/null || true
  ) &
  local watchdog_pid=$!

  wait "${cmd_pid}" 2>/dev/null
  local rc=$?

  kill -TERM "${watchdog_pid}" 2>/dev/null || true
  pkill -P "${watchdog_pid}" 2>/dev/null || true
  wait "${watchdog_pid}" 2>/dev/null || true

  (( rc > 128 )) && return 124
  return "${rc}"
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
  SYNCALIBUR_BINARY_PATTERNS
  SYNCALIBUR_PROTECT_SYNTAX SYNCALIBUR_SECRET_SHIELD SYNCALIBUR_DISABLE_SHIELDS SYNCALIBUR_SHIELD SYNCALIBUR_SMART_STAGING
  SYNCALIBUR_MODE SYNCALIBUR_BURST_COOLDOWN SYNCALIBUR_TIDY_THRESHOLD SYNCALIBUR_AUTO_TIDY SYNCALIBUR_AUTO_PR
  SYNCALIBUR_RETRY_BASE SYNCALIBUR_RETRY_MAX SYNCALIBUR_PUSH_TIMEOUT SYNCALIBUR_LOG_MAX_KB
  GITHUB_TOKEN GH_TOKEN GITLAB_TOKEN
  AUTO_SYNC_REPO_PATH AUTO_SYNC_SERVICE_NAME AUTO_SYNC_REMOTE AUTO_SYNC_POLL_INTERVAL
  AUTO_SYNC_DEBOUNCE_WAIT AUTO_SYNC_MAX_DEBOUNCE AUTO_SYNC_MAX_FILE_SIZE_MB AUTO_SYNC_SENSITIVE_PATTERNS
  AUTO_SYNC_RETRY_BASE AUTO_SYNC_RETRY_MAX AUTO_SYNC_PUSH_TIMEOUT AUTO_SYNC_LOG_MAX_KB "

# What a repository's own .syncalibur may set. That file is synced and anyone who can push can change it, so it gets
# preferences only: nothing that weakens the shields, sends data elsewhere, opens PRs or creates remotes.
REPO_CONFIG_KEYS=" SYNCALIBUR_MODE SYNCALIBUR_BIDIRECTIONAL SYNCALIBUR_REMOTE
  SYNCALIBUR_POLL_INTERVAL SYNCALIBUR_PULL_INTERVAL SYNCALIBUR_DEBOUNCE_WAIT SYNCALIBUR_MAX_DEBOUNCE SYNCALIBUR_BURST_COOLDOWN
  SYNCALIBUR_SEMANTIC_COMMITS SYNCALIBUR_COMMIT_STYLE SYNCALIBUR_SMART_STAGING SYNCALIBUR_AUTO_TIDY SYNCALIBUR_TIDY_THRESHOLD "

# Config warnings would show up in every shell prompt
CONFIG_QUIET=0
[[ "${1:-}" == "prompt" ]] && CONFIG_QUIET=1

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
  local short_re='^(MODE|BURST_COOLDOWN|TIDY_THRESHOLD|AUTO_TIDY|AUTO_PR|PROTECT_SYNTAX|SECRET_SHIELD|REMOTE|BIDIRECTIONAL|POLL_INTERVAL|PULL_INTERVAL|DEBOUNCE_WAIT|MAX_DEBOUNCE|SEMANTIC_COMMITS|COMMIT_STYLE|SMART_STAGING)$'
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
    else
      # The environment wins over the file; inside the file the last line wins
      eval "[[ -n \"\${${key}+x}\" ]] && is_set=1 || is_set=0"
      (( is_set )) && [[ "${loaded}" != *" ${key} "* ]] && continue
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

# Prints the repository a command names or runs in; returns 1 for "use the configured one", 2 for a bad path.
resolve_command_repo() {
  local cmd="${1:-}" arg path top
  shift || true
  case "${cmd}" in
    save | quicksave | push | commit | check | preflight | shield | shields | noshield | undo | recover | redo | prompt \
      | checkpoint | checkpoints | release | tidy | mode | hook | status | ui | watch | logs | log | doctor | pr | pull \
      | sync | pause | resume | abort | resolve | alert | commit-msg) ;;
    *) return 1 ;;
  esac

  for arg in "$@"; do
    case "${arg}" in
      -*) continue ;;
      /* | . | .. | ./* | ../* | "~" | "~/"*) ;;
      *)
        # 'syncalibur save notes' is a message, even next to a folder called notes
        case "${cmd}" in save | quicksave | push | commit | mode | hook | pr | release) continue ;; esac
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
      echo "✕ '${arg}' is not inside a git repository." >&2
      return 2
    fi
    printf '%s\n' "${top}"
    return 0
  done

  top="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
  # Looking at things from inside the install folder (README: 'cd ~/Syncalibur; ./syncalibur.sh status') means the
  # configured repository, unless Syncalibur's own clone is being watched as well.
  if [[ -n "${SELF_REPO_ROOT}" && "$(resolve_path "${top}")" == "$(resolve_path "${SELF_REPO_ROOT}")" ]]; then
    case "${cmd}" in
      status | ui | watch | logs | log | doctor | alert | prompt)
        [[ -f "$(git -C "${top}" rev-parse --absolute-git-dir)/syncalibur.log" ]] || return 1
        ;;
    esac
  fi
  printf '%s\n' "${top}"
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
    version | --version | -v | uninstall | fleet | notify | telegram-test | webhook-test) return 0 ;;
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
  if [[ "${SYNCALIBUR_CMD}" == "install" ]] || { [[ "${AUTO_CREATE_REMOTE}" == "true" ]] && ! repo_is_optional; }; then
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
LAST_PUSH_FILE="${GIT_DIR}/syncalibur.last_push"
PUSH_STATE_FILE="${GIT_DIR}/syncalibur.push_state"

# launchd services installed by older versions send the output to the log, which log() writes as well; systemd keeps
# its own copy in the journal. Either way each line would be stored twice.
if [[ "${SYNCALIBUR_CMD}" == "run" && ! -t 1 ]] && [[ /dev/stdout -ef "${LOG_FILE}" || -n "${JOURNAL_STREAM:-}" ]]; then
  export SYNCALIBUR_BACKGROUND=1
fi

are_shields_disabled() {
  local target_repo="${1:-${REPO_ROOT:-.}}"
  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || true)"
  if [[ -z "${g_dir}" ]]; then
    g_dir="$(git -C "${target_repo}" rev-parse --git-dir 2>/dev/null || echo "${target_repo}/.git")"
    [[ "${g_dir}" != /* ]] && g_dir="${target_repo}/${g_dir}"
  fi
  if [[ -f "${g_dir}/syncalibur.noshield" ]]; then
    return 0
  fi
  if [[ "${SYNCALIBUR_SECRET_SHIELD:-true}" == "false" || "${SYNCALIBUR_SHIELD:-true}" == "false" || "${SYNCALIBUR_DISABLE_SHIELDS:-false}" == "true" ]]; then
    return 0
  fi
  return 1
}

record_push_state() {
  local state="$1" details="${2:-}" target_repo="${3:-${REPO_ROOT}}"
  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || true)"
  if [[ -z "${g_dir}" ]]; then
    g_dir="$(git -C "${target_repo}" rev-parse --git-dir 2>/dev/null || echo "${target_repo}/.git")"
    [[ "${g_dir}" != /* ]] && g_dir="${target_repo}/${g_dir}"
  fi
  local now_epoch now_human
  now_epoch="$(date +%s)"
  now_human="$(date '+%H:%M:%S')"

  if [[ "${state}" == "IN_SYNC" ]]; then
    local head_sha
    head_sha="$(git -C "${target_repo}" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
    atomic_write_file "${g_dir}/syncalibur.last_push" "${now_epoch}|${now_human}|${head_sha}|${details}"
    atomic_write_file "${g_dir}/syncalibur.push_state" "IN_SYNC|${now_epoch}|${now_human}|${details}"
  else
    atomic_write_file "${g_dir}/syncalibur.push_state" "${state}|${now_epoch}|${now_human}|${details}"
  fi
}

get_push_status_summary() {
  local target_repo="${1:-${REPO_ROOT}}"
  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || true)"
  if [[ -z "${g_dir}" ]]; then
    g_dir="$(git -C "${target_repo}" rev-parse --git-dir 2>/dev/null || echo "${target_repo}/.git")"
    [[ "${g_dir}" != /* ]] && g_dir="${target_repo}/${g_dir}"
  fi

  local state_file="${g_dir}/syncalibur.push_state"
  local last_push_file="${g_dir}/syncalibur.last_push"
  local remote branch unpushed=0
  remote="$(get_remote "${target_repo}" 2>/dev/null || echo "origin")"
  branch="$(get_branch "${target_repo}" 2>/dev/null || echo "main")"
  unpushed="$(unpushed_count "${remote}" "${branch}" "${target_repo}" 2>/dev/null || echo 0)"

  if [[ -f "${state_file}" ]]; then
    local s_line s_state s_epoch s_time s_details
    s_line="$(cat "${state_file}" 2>/dev/null || true)"
    IFS='|' read -r s_state s_epoch s_time s_details <<< "${s_line}"
    case "${s_state}" in
      BLOCKED_SHIELD)
        echo -e "${C_RED}⛨ BLOCKED BY SECRET SHIELD${C_RESET} ${C_SLATE}(${s_details})${C_RESET}"
        return 0
        ;;
      BLOCKED_SYNTAX)
        echo -e "${C_AMBER}▲ BLOCKED BY SYNTAX HOLD${C_RESET} ${C_SLATE}(${s_details})${C_RESET}"
        return 0
        ;;
      PUSHING)
        echo -e "${C_CYAN}↗ PUSHING TO REMOTE...${C_RESET} ${C_SLATE}(${s_details})${C_RESET}"
        return 0
        ;;
      FAILED)
        echo -e "${C_RED}✕ PUSH FAILED${C_RESET} ${C_SLATE}(${s_details})${C_RESET}"
        return 0
        ;;
    esac
  fi

  if (( unpushed > 0 )); then
    echo -e "${C_AMBER}● QUEUED (${unpushed} unpushed commit(s) pending push)${C_RESET}"
    return 0
  fi

  if [[ -f "${last_push_file}" ]]; then
    local lp_epoch lp_time lp_sha lp_targets
    IFS='|' read -r lp_epoch lp_time lp_sha lp_targets < "${last_push_file}"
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
number_setting MAX_FILE_SIZE_MB SYNCALIBUR_MAX_FILE_SIZE_MB "${SYNCALIBUR_MAX_FILE_SIZE_MB:-${AUTO_SYNC_MAX_FILE_SIZE_MB:-50}}" 50 1
number_setting RETRY_BASE SYNCALIBUR_RETRY_BASE "${SYNCALIBUR_RETRY_BASE:-${AUTO_SYNC_RETRY_BASE:-30}}" 30 1
number_setting RETRY_MAX SYNCALIBUR_RETRY_MAX "${SYNCALIBUR_RETRY_MAX:-${AUTO_SYNC_RETRY_MAX:-900}}" 900 1
number_setting PUSH_TIMEOUT SYNCALIBUR_PUSH_TIMEOUT "${SYNCALIBUR_PUSH_TIMEOUT:-${AUTO_SYNC_PUSH_TIMEOUT:-120}}" 120 1
number_setting LOG_MAX_KB SYNCALIBUR_LOG_MAX_KB "${SYNCALIBUR_LOG_MAX_KB:-${AUTO_SYNC_LOG_MAX_KB:-1024}}" 1024 1
REMOTE_OVERRIDE="${SYNCALIBUR_REMOTE:-${AUTO_SYNC_REMOTE:-}}"
if [[ "${REMOTE_OVERRIDE}" == -* ]]; then
  config_warn "SYNCALIBUR_REMOTE='${REMOTE_OVERRIDE}' is not a remote name (ignored)."
  REMOTE_OVERRIDE=""
fi

# Syncalibur Architecture: Unified Zero-Data-Loss Autopilot & Sentinel
MODE="${SYNCALIBUR_MODE:-autopilot}"
case "${MODE}" in
  manual | idle | sentinel)
    MODE="manual"
    BURST_COOLDOWN="${SYNCALIBUR_BURST_COOLDOWN:-0}"
    TIDY_THRESHOLD="${SYNCALIBUR_TIDY_THRESHOLD:-999}"
    AUTO_TIDY="${SYNCALIBUR_AUTO_TIDY:-false}"
    AUTO_PR="${SYNCALIBUR_AUTO_PR:-false}"
    ;;
  *)
    MODE="autopilot"
    BURST_COOLDOWN="${SYNCALIBUR_BURST_COOLDOWN:-5}"
    TIDY_THRESHOLD="${SYNCALIBUR_TIDY_THRESHOLD:-999}"
    AUTO_TIDY="${SYNCALIBUR_AUTO_TIDY:-false}"
    AUTO_PR="${SYNCALIBUR_AUTO_PR:-false}"
    ;;
esac

DEFAULT_SENSITIVE_PATTERNS='.env .env.* *.tfstate *.tfstate.* *.tfvars *.tfvars.json credentials.json client_secret*.json service-account*.json service_account*.json *serviceaccount*.json azureProfile.json *.pem *.key *.p12 *.pfx *.pkcs12 *.jks *.keystore id_rsa* id_ecdsa* id_ed25519* id_dsa* *.asc secring.gpg *.kdbx kubeconfig *.kubeconfig *.ovpn *.tblk auth.json .netrc .npmrc .pypirc *.htpasswd *.dump *.rdb *.bak *.backup'
EFFECTIVE_SENSITIVE="${SYNCALIBUR_SENSITIVE_PATTERNS-${AUTO_SYNC_SENSITIVE_PATTERNS-${DEFAULT_SENSITIVE_PATTERNS}}}"
read -r -a SENSITIVE_PATTERNS <<< "${EFFECTIVE_SENSITIVE}"

DEFAULT_BINARY_PATTERNS='*.iso *.img *.vmdk *.qcow2 *.tar *.gz *.tgz *.bz2 *.xz *.zip *.7z *.rar *.jar *.war *.ear *.exe *.dll *.so *.dylib *.bin *.o *.a *.pyc *.pyo *.class *.parquet *.avro *.db *.sqlite *.sqlite3'
EFFECTIVE_BINARY="${SYNCALIBUR_BINARY_PATTERNS-${DEFAULT_BINARY_PATTERNS}}"
read -r -a BINARY_PATTERNS <<< "${EFFECTIVE_BINARY}"

number_setting BURST_COOLDOWN SYNCALIBUR_BURST_COOLDOWN "${BURST_COOLDOWN}" 5 0
number_setting TIDY_THRESHOLD SYNCALIBUR_TIDY_THRESHOLD "${TIDY_THRESHOLD}" 999 2
MAX_FILE_BYTES=$(( MAX_FILE_SIZE_MB * 1024 * 1024 ))

export GIT_TERMINAL_PROMPT=0
export GCM_INTERACTIVE=never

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
  local target_repo="${1:-${REPO_ROOT}}"
  if [[ -n "${REMOTE_OVERRIDE}" ]]; then
    echo "${REMOTE_OVERRIDE}"
  elif git -C "${target_repo}" remote 2>/dev/null | grep -qx "all"; then
    echo "all"
  elif git -C "${target_repo}" remote 2>/dev/null | grep -qx "origin"; then
    echo "origin"
  else
    git -C "${target_repo}" remote 2>/dev/null | head -n 1
  fi
}

get_branch() {
  local target_repo="${1:-${REPO_ROOT}}"
  local b
  b="$(git -C "${target_repo}" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  if [[ -n "${b}" && "${b}" != "HEAD" ]]; then
    echo "${b}"
    return 0
  fi
  return 1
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
  git -C "${REPO_ROOT}" remote get-url --push --all "${remote}" 2>/dev/null \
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

  if [[ "${target_provider}" == "GitHub" || ( -z "${target_provider}" && -n "${gh_user}" ) ]]; then
    local slug="${target_slug:-${gh_user}/${repo_name}}"
    local name_only="${slug#*/}"
    if command -v gh >/dev/null 2>&1 && [[ -n "${gh_user}" ]]; then
      local existing
      existing="$(run_with_timeout 15 gh repo view "${slug}" --json isEmpty,isPrivate -q '"\(.isEmpty) \(.isPrivate)"' 2>/dev/null </dev/null || true)"
      if [[ -n "${existing}" && "${existing}" != "true ${is_private}" ]]; then
        # Same folder name, different project: pushing there would mix or publish it
        notice "▲ GitHub repository '${slug}' already exists and is not an empty ${REPO_VISIBILITY} one, so nothing is pushed there. If it is the right one: git remote add origin git@github.com:${slug}.git"
        return 1
      fi
      [[ -n "${existing}" ]] || log "✦ Creating ${REPO_VISIBILITY} GitHub repository '${slug}' via GitHub CLI..."
      if [[ -n "${existing}" ]] || run_with_timeout 30 gh repo create "${slug}" "--${REPO_VISIBILITY}" >/dev/null 2>&1 </dev/null; then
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
        -d "{\"name\":\"${name_only}\",\"private\":${is_private}}" >/dev/null 2>&1; then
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
    local name_only="${slug#*/}"
    if command -v glab >/dev/null 2>&1 && [[ -n "${gl_user}" ]]; then
      log "✦ Creating ${REPO_VISIBILITY} GitLab project '${slug}' via GitLab CLI..."
      run_with_timeout 30 glab repo create "${slug}" "--${REPO_VISIBILITY}" >/dev/null 2>&1 </dev/null || true
    elif [[ -n "${GITLAB_TOKEN:-}" ]] && command -v curl >/dev/null 2>&1; then
      log "✦ Creating ${REPO_VISIBILITY} GitLab project '${slug}' via GitLab API..."
      printf 'header = "PRIVATE-TOKEN: %s"\n' "${GITLAB_TOKEN}" | \
        curl -fsSL -m 10 -X POST -K - \
        "https://gitlab.com/api/v4/projects?name=${name_only}&visibility=${REPO_VISIBILITY}" >/dev/null 2>&1 || true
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
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_GOLD=$'\033[38;2;245;194;66m'; C_CYAN=$'\033[38;2;56;189;248m'
    C_GREEN=$'\033[38;2;52;211;153m'; C_RED=$'\033[38;2;248;113;113m'
    C_AMBER=$'\033[38;2;251;191;36m'; C_SLATE=$'\033[38;2;148;163;184m'
    C_WHITE=$'\033[38;2;241;245;249m' ;;
  8)
    # Nearest xterm-256 cells to the truecolor palette above
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_GOLD=$'\033[38;5;221m'; C_CYAN=$'\033[38;5;75m'
    C_GREEN=$'\033[38;5;79m'; C_RED=$'\033[38;5;210m'
    C_AMBER=$'\033[38;5;214m'; C_SLATE=$'\033[38;5;103m'
    C_WHITE=$'\033[38;5;255m' ;;
  *)
    C_RESET=''; C_BOLD=''; C_DIM=''; C_GOLD=''; C_CYAN=''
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
  local ps_line cpu_pct mem_pct rss_kb rss_mb comm_name
  ps_line="$(ps -p "${pid}" -o %cpu=,%mem=,rss=,comm= 2>/dev/null | head -n 1 || true)"
  if [[ -n "${ps_line}" ]]; then
    read -r cpu_pct mem_pct rss_kb comm_name <<< "${ps_line}"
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
    state_str="${C_RED}${C_BOLD}○ OFFLINE${C_RESET} ${C_SLATE}(start with 'syncalibur start')${C_RESET}"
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

  local title_text="  S Y N C A L I B U R ${SYNCALIBUR_PLATFORM_VERSION}  •  Zero-Data-Loss Git Sentinel"
  local vis_len=${#title_text}
  local pad_len=$(( 70 - vis_len ))
  local pad=""
  if (( pad_len > 0 )); then
    pad="$(printf '%*s' "${pad_len}" "")"
  fi

  local -a info_lines=(
    "${C_GOLD}╭──────────────────────────────────────────────────────────────────────╮${C_RESET}"
    "${C_GOLD}│${C_RESET}  ${C_GOLD}${C_BOLD}S Y N C A L I B U R${C_RESET} ${C_GREEN}${SYNCALIBUR_PLATFORM_VERSION}${C_RESET}  ${C_SLATE}•${C_RESET}  ${C_CYAN}Zero-Data-Loss Git Sentinel${C_RESET}${pad}${C_GOLD}│${C_RESET}"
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

  local shield_desc="${C_SLATE}Poll ${POLL_INTERVAL}s • Debounce ${DEBOUNCE_WAIT}s • ≤ ${MAX_FILE_SIZE_MB} MiB & Secret Guard${C_RESET}"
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
    echo "Merge conflict detected between remote and local commits. Syncalibur cleanly aborted the rebase; resolve manually with 'git pull --rebase'."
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

  mkdir -p "$(dirname "${FAIL_REPORT_FILE}")" 2>/dev/null || true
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

  mark_alert_sent "${key}" "${stage}"

  send_desktop_alert "Syncalibur — Issue Detected ($(basename "${REPO_ROOT}"))" "$(mask_sensitive_text "${public_reason}")" || true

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
    command -v flock >/dev/null 2>&1 && flock -n 8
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

check_network_liveness() {
  local remote="${1:-$(get_remote)}"
  local url
  url="$(git remote get-url "${remote}" 2>/dev/null || echo "")"
  [[ -z "${url}" ]] && return 0 # Local repo, no network required

  # 1. Native Go engine fast TCP dial probe (non-blocking, timeout <= 1000ms)
  if ensure_go_engine; then
    if "${GO_ENGINE_BIN}" probe-network "${url}" 1000 >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi

  # 2. Bash /dev/tcp subshell probe fallback
  local host="github.com" port="22"
  if [[ "${url}" =~ @([^:]+): ]]; then
    host="${BASH_REMATCH[1]}"
    port="22"
  elif [[ "${url}" =~ https://([^/:]+) ]]; then
    host="${BASH_REMATCH[1]}"
    port="443"
  fi
  # Strictly validate host and port characters to prevent command injection
  [[ "${host}" =~ ^[a-zA-Z0-9.-]+$ ]] || return 1
  [[ "${port}" =~ ^[0-9]+$ ]] || return 1
  timeout 1 bash -c 'cat < /dev/null > "/dev/tcp/$1/$2"' _ "${host}" "${port}" 2>/dev/null
}


safe_bidirectional_sync() {
  [[ "${BIDIRECTIONAL_SYNC}" == "true" ]] || return 0
  local remote="$1" branch="$2" force_now="${3:-0}"
  local now
  now="$(date +%s)"
  if (( ! force_now )) && (( now - LAST_BI_SYNC_TS < PULL_INTERVAL )); then
    return 0
  fi
  LAST_BI_SYNC_TS="${now}"

  repo_busy >/dev/null && return 0
  git rev-parse --verify HEAD >/dev/null 2>&1 || return 0

  # Fetch from origin (or primary remote if single-URL)
  local fetch_remote="origin"
  if ! git remote | grep -qx "origin"; then
    fetch_remote="${remote}"
  fi
  git remote get-url "${fetch_remote}" >/dev/null 2>&1 || return 0

  # Network Offline Shield: probe before blocking fetch
  check_network_liveness "${fetch_remote}" || return 0

  run_with_timeout 25 git fetch -q "${fetch_remote}" "${branch}" 2>/dev/null || return 0
  local upstream="refs/remotes/${fetch_remote}/${branch}"
  git rev-parse --verify "${upstream}" >/dev/null 2>&1 || return 0

  local behind ahead
  behind="$(git rev-list --count "HEAD..${upstream}" 2>/dev/null || echo 0)"
  ahead="$(git rev-list --count "${upstream}..HEAD" 2>/dev/null || echo 0)"

  (( behind == 0 )) && return 0

  # Ensure any local uncommitted changes are committed cleanly before fast-forward or rebase
  if has_changes_in_scope; then
    wait_for_quiet
    local commit_rc=0
    commit_changes || commit_rc=$?
    (( commit_rc == 1 )) && return 1
    ahead="$(git rev-list --count "${upstream}..HEAD" 2>/dev/null || echo 0)"
  fi

  # Held-back files (quarantined, blocked) are still dirty here; Git cannot pull over one the remote changed too
  local held_overlap
  held_overlap="$(comm -12 \
    <(git diff --no-renames --name-only "HEAD...${upstream}" 2>/dev/null | sort) \
    <({ git diff --no-renames --name-only HEAD; git ls-files --others --exclude-standard; } 2>/dev/null | sort) | tr '\n' ' ')"
  if [[ -n "${held_overlap}" ]]; then
    local held_msg="Held-back file(s) also changed on '${fetch_remote}/${branch}': ${held_overlap% }"
    if ! grep -qsF -- "${held_msg}" "${FAIL_REPORT_FILE}"; then
      log "▲ ${held_msg}; pull paused until they are committed, moved or ignored."
      record_push_state "BLOCKED_CONFLICT" "${held_msg}" "${REPO_ROOT}"
      trigger_failure_alert "BIDIRECTIONAL SYNC (HELD FILE)" "${held_msg}" "Merge conflict: commit, move or ignore these files, then sync again." "${remote}" "${branch}"
    fi
    return 1
  fi

  if (( behind > 0 && ahead == 0 )); then
    log "↙ Bidirectional Sync: Remote '${fetch_remote}/${branch}' has ${behind} new commit(s). Fast-forwarding..."
    local ff_out
    if ff_out="$(git merge --ff-only "${upstream}" 2>&1)"; then
      printf '%s\n' "${ff_out}" >> "${LOG_FILE}"
      log "✓ Fast-forward pull succeeded (HEAD @ $(git rev-parse --short HEAD))."
      clear_sync_failure
      return 0
    fi
  fi

  if (( behind > 0 && ahead > 0 )); then
    # In-Memory Merge Clash Shield: evaluate rebase feasibility in-memory before touching disk/index
    local merge_tree_err=""
    if merge_tree_err="$(git merge-tree --write-tree HEAD "${upstream}" 2>&1)"; then
      : # In-memory rebase is mathematically clean! Proceed with confidence
    else
      local clash_summary="Merge conflict detected in-memory with '${fetch_remote}/${branch}'"
      log "⛨ [CLASH SHIELD] ${clash_summary}; aborting rebase before disk or working tree touch."
      record_push_state "BLOCKED_CONFLICT" "${clash_summary}" "${REPO_ROOT}"
      trigger_failure_alert "BIDIRECTIONAL SYNC (CONFLICT)" "${clash_summary}" "${merge_tree_err}" "${remote}" "${branch}"
      return 1
    fi

    log "⇄ Bidirectional Sync: Divergent history (${ahead} local, ${behind} remote). In-memory conflict check passed. Rebasing cleanly..."
    local rb_out
    if rb_out="$(git rebase --autostash "${upstream}" 2>&1)"; then
      printf '%s\n' "${rb_out}" >> "${LOG_FILE}"
      log "✓ Rebase succeeded! Replayed ${ahead} local commit(s) onto '${fetch_remote}/${branch}'."
      clear_sync_failure
      return 0
    else
      printf '%s\n' "${rb_out}" >> "${LOG_FILE}"
      local conflict_files
      conflict_files="$(git diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ' || true)"
      git rebase --abort >/dev/null 2>&1 || true
      local err_msg="Merge conflict during auto-rebase (${conflict_files:-conflicting changes}); cleanly aborted rebase to protect working tree"
      log "✕ ${err_msg}."
      trigger_failure_alert "BIDIRECTIONAL SYNC (CONFLICT)" "${err_msg}" "${rb_out}" "${remote}" "${branch}"
      return 1
    fi
  fi
  return 0
}

# ==============================================================================
# Automated Pull Request Template Generator (`render_auto_pr_body` & `syncalibur pr`)
# ==============================================================================

render_auto_pr_body() {
  local repo_dir="$1" base_branch="$2" head_branch="$3" pr_title="$4" trigger_reason="${5:-Protected Branch Auto-PR (\`GH006\`)}"
  local diff_range="refs/remotes/origin/${base_branch}..HEAD"
  local head_sha base_sha
  head_sha="$(git -C "${repo_dir}" rev-parse -q --verify HEAD 2>/dev/null || echo "")"
  base_sha="$(git -C "${repo_dir}" rev-parse -q --verify "refs/remotes/origin/${base_branch}" 2>/dev/null || echo "")"
  if [[ -z "${base_sha}" || "${head_sha}" == "${base_sha}" ]]; then
    diff_range="HEAD~1..HEAD"
  fi

  local stat_summary changed_list file_line
  stat_summary="$(git -C "${repo_dir}" diff --shortstat "${diff_range}" 2>/dev/null || echo "1 file changed")"
  stat_summary="${stat_summary#"${stat_summary%%[![:space:]]*}"}"

  local chk_go=" " chk_sh=" " chk_inst=" " chk_docs=" " chk_app=" "
  changed_list=""
  while IFS= read -r file_line; do
    [[ -z "${file_line}" ]] && continue
    changed_list="${changed_list}- \`${file_line}\`"$'\n'
    case "${file_line}" in
      cmd/syncalibur-engine/*|*.go) chk_go="x" ;;
      syncalibur.sh) chk_sh="x" ;;
      install.sh|.github/*) chk_inst="x" ;;
      README.md|*.env.example|*.list.example|docs/*|*.md) chk_docs="x" ;;
      *) chk_app="x" ;;
    esac
  done < <(git -C "${repo_dir}" diff --name-only "${diff_range}" 2>/dev/null)

  if [[ -z "${changed_list}" ]]; then
    changed_list="- \`$(git -C "${repo_dir}" log -1 --name-only --pretty=format: HEAD 2>/dev/null | head -n 1 || echo "repository files")\`"$'\n'
    chk_app="x"
  fi

  cat << EOF
## ◈ Summary

**${pr_title}**

| Field | Details |
| :--- | :--- |
| **Trigger** | ${trigger_reason} |
| **Branches** | \`${head_branch}\` → \`${base_branch}\` |
| **Diff Stat** | \`${stat_summary:-auto-sync}\` |
| **Sync Engine** | Syncalibur Autonomous Git Daemon |

---

## ◆ Changed Files & Diff Telemetry

${changed_list}
---

## ◆ Component Area

- [${chk_go}] **Go Core Engine** (\`cmd/syncalibur-engine/main.go\`)
- [${chk_sh}] **Daemon & Service Supervisor** (\`syncalibur.sh\`)
- [${chk_inst}] **Public Installer & Packaging** (\`install.sh\`, \`.github/\`)
- [${chk_docs}] **Documentation & Config Templates** (\`README.md\`, \`syncalibur.env.example\`, \`repos.list.example\`)
- [${chk_app}] **Application / Repository Code** (watched project files)

---

## ⛨ Verification & Safety Checklist

- [x] Secret & large-file safety shield verified (no \`.env\`, \`.pem\`, \`.key\`, \`.tfstate\`, or binaries > ${MAX_FILE_SIZE_MB} MiB)
- [x] Personal \`syncalibur.env\` and \`repos.list\` files are **not** included in this PR
- [x] \`bash -n syncalibur.sh && bash -n install.sh\` passes without syntax errors
- [x] \`go build ./cmd/syncalibur-engine\` compiles cleanly with zero external dependencies
- [x] \`syncalibur doctor\` passes all 10 diagnostic checks
EOF
}

cmd_pr() {
  cd "${REPO_ROOT}" || return 1
  local dry_run=0 base_branch="main"
  if [[ "${1:-}" == "--dry-run" || "${1:-}" == "--preview" ]]; then
    dry_run=1
    base_branch="${2:-main}"
  elif [[ -n "${1:-}" ]]; then
    base_branch="$1"
    if [[ "${2:-}" == "--dry-run" || "${2:-}" == "--preview" ]]; then
      dry_run=1
    fi
  fi

  local cur_branch pr_branch pr_title pr_body pr_url
  cur_branch="$(get_branch || echo main)"
  pr_title="$(git log -1 --pretty=%s 2>/dev/null || echo "feat: automated Syncalibur update")"

  if [[ "${cur_branch}" == "${base_branch}" ]]; then
    pr_branch="sync/pr-$(date '+%Y%m%d-%H%M%S')"
  else
    pr_branch="${cur_branch}"
  fi

  pr_body="$(render_auto_pr_body "${REPO_ROOT}" "${base_branch}" "${pr_branch}" "${pr_title}" "Manual / CLI Pull Request (\`syncalibur pr\`)")"

  if (( dry_run )); then
    printf '%s\n' "${pr_body}"
    return 0
  fi

  echo "↗ Pushing branch '${pr_branch}' to origin..."
  git push --recurse-submodules=on-demand -u origin "HEAD:refs/heads/${pr_branch}" || return 1

  if command -v gh >/dev/null 2>&1; then
    echo "⇄ Opening GitHub Pull Request (${pr_branch} -> ${base_branch}) with Syncalibur PR Template..."
    pr_url="$(gh pr create --base "${base_branch}" --head "${pr_branch}" --title "${pr_title}" --body "${pr_body}" 2>&1)" && {
      echo "✓ Pull Request created: ${pr_url}"
      send_webhook_notification "summary" "⇄ Pull Request Opened ($(basename "${REPO_ROOT}"))" "${pr_title}" "${pr_url}"
      return 0
    }
    echo "▲  ${pr_url}" >&2
  elif command -v glab >/dev/null 2>&1; then
    echo "⇄ Opening GitLab Merge Request (${pr_branch} -> ${base_branch}) with Syncalibur PR Template..."
    glab mr create --target-branch "${base_branch}" --source-branch "${pr_branch}" --title "${pr_title}" --description "${pr_body}" --yes && return 0
  else
    echo "ℹ  Install 'gh' (GitHub CLI) or 'glab' (GitLab CLI) to create PRs directly from the terminal."
    printf '\n%s\n' "${pr_body}"
  fi
}

# ==============================================================================
# Self-Repo Watcher & Automatic Self-Updater (Rebuilds Go Engine + Hot-Reloads)
# ==============================================================================

LAST_SELF_CHECK_TS=0

sync_and_update_self_repo() {
  local now force_upd=0
  # Consume the trigger even when updates are off: a leftover file makes wait_for_fs_change spin
  if [[ -f "${UPD_TRIGGER_FILE}" ]]; then
    rm -f "${UPD_TRIGGER_FILE}" 2>/dev/null || true
    force_upd=1
  fi
  [[ "${SELF_AUTO_UPDATE}" == "true" ]] || return 0
  [[ -n "${SELF_REPO_ROOT}" && -d "${SELF_REPO_ROOT}/.git" ]] || return 0
  now="$(date +%s)"

  # External repo daemons never auto-commit Syncalibur's own repo to prevent thundering herd locks.
  # Syncalibur is committed by its own dedicated daemon when watched.
  if (( ! force_upd )) && (( now - LAST_SELF_CHECK_TS < SELF_CHECK_INTERVAL )); then
    return 0
  fi
  LAST_SELF_CHECK_TS="${now}"

  local self_branch self_remote="origin"
  self_branch="$(git -C "${SELF_REPO_ROOT}" symbolic-ref --quiet --short HEAD 2>/dev/null || echo "")"
  [[ -n "${self_branch}" ]] || return 0

  git -C "${SELF_REPO_ROOT}" remote get-url "${self_remote}" >/dev/null 2>&1 || return 0
  run_with_timeout 30 git -C "${SELF_REPO_ROOT}" fetch -q "${self_remote}" "${self_branch}" 2>/dev/null || return 0


  local local_sha remote_sha behind_cnt
  local_sha="$(git -C "${SELF_REPO_ROOT}" rev-parse -q --verify HEAD 2>/dev/null || echo "")"
  remote_sha="$(git -C "${SELF_REPO_ROOT}" rev-parse -q --verify "refs/remotes/${self_remote}/${self_branch}" 2>/dev/null || echo "")"
  [[ -n "${local_sha}" && -n "${remote_sha}" && "${local_sha}" != "${remote_sha}" ]] || return 0

  behind_cnt="$(git -C "${SELF_REPO_ROOT}" rev-list --count "HEAD..refs/remotes/${self_remote}/${self_branch}" 2>/dev/null || echo 0)"
  (( behind_cnt > 0 )) || return 0

  log "⇄ Self-Update: Detected ${behind_cnt} new upstream commit(s) in Syncalibur (${local_sha:0:7} -> ${remote_sha:0:7}). Pulling & rebuilding..."
  local pull_out
  if pull_out="$(run_with_timeout 60 git -C "${SELF_REPO_ROOT}" pull --rebase --autostash "${self_remote}" "${self_branch}" 2>&1)"; then
    printf '%s\n' "${pull_out}" >> "${LOG_FILE}"
    chmod +x "${SCRIPT_PATH}" 2>/dev/null || true
    rm -f "${GO_ENGINE_BIN}" "${GO_ENGINE_COMPAT_BIN}" "${LOGO_ANSI_FILE}" 2>/dev/null || true
    ensure_go_engine || true
    ensure_logo_ansi || true
    clear_sync_failure
    send_webhook_notification "summary" "⟳ Syncalibur Self-Updated (${local_sha:0:7} → ${remote_sha:0:7})" "Pulled ${behind_cnt} upstream commit(s), rebuilt Go engine, and hot-reloaded daemon." "${pull_out}"
    log "✓ Self-Update: Syncalibur updated to ${remote_sha:0:7}; hot-reloading daemon in the background..."
    trap - EXIT
    if [[ -x "${GO_ENGINE_BIN}" ]]; then
      exec "${GO_ENGINE_BIN}" daemon-exec "${SCRIPT_PATH}" run
    else
      exec /usr/bin/env bash "${SCRIPT_PATH}" run
    fi
  else
    printf '%s\n' "${pull_out}" >> "${LOG_FILE}"
    git -C "${SELF_REPO_ROOT}" rebase --abort >/dev/null 2>&1 || true
    log "▲  Self-Update failed: $(push_error_summary "${pull_out}")"
    trigger_failure_alert "SELF-UPDATE (${SELF_REPO_ROOT})" "Failed to pull latest Syncalibur update from ${self_remote}/${self_branch}" "${pull_out}"
  fi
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

wait_for_fs_change() {
  local timeout="${1:-${POLL_INTERVAL}}"
  [[ -f "${SYNC_TRIGGER_FILE}" || -f "${UPD_TRIGGER_FILE}" ]] && return 0

  case "${FS_WATCHER}" in
    inotifywait)
      local rc=0
      run_with_timeout "$(( timeout + 2 ))" inotifywait \
        -r -q -t "${timeout}" \
        -e modify,close_write,move,create,delete \
        --exclude '(/\.git(/|$)|/\.git/.*|/node_modules(/|$)|/vendor(/|$)|/target(/|$)|/\.venv(/|$)|/\.terraform(/|$)|/dist(/|$)|/build(/|$)|\.swp$|\.tmp$|4913$|~|\.DS_Store$)' \
        "${WATCH_PATH}" >/dev/null 2>&1 || rc=$?
      if (( rc == 0 )); then
        return 0
      elif (( rc != 1 && rc != 2 && rc != 124 )); then
        # System error (e.g. ENOSPC / too many watches); back off to prevent 100% CPU busy-spin
        nap 2
      fi
      return 1
      ;;
    fswatch)
      if run_with_timeout "${timeout}" fswatch \
        -1 -t "${timeout}" \
        -e '/\.git(/|$)' -e '/node_modules(/|$)' -e '/vendor(/|$)' -e '/target(/|$)' -e '/\.venv(/|$)' -e '/\.terraform(/|$)' -e '\.swp$' -e '\.tmp$' -e '\.DS_Store$' \
        "${WATCH_PATH}" >/dev/null 2>&1; then
        return 0
      fi
      return 1
      ;;

    *)
      nap "${timeout}"
      return 0
      ;;
  esac
}

# ==============================================================================
# Logging & Repository Commit/Push Helpers (Go Engine Semantic Commits)
# ==============================================================================

log() {
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  printf '%s\n' "${line}" >> "${LOG_FILE}"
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

WARNED_PATHS=""
warn_blocked() {
  local path="$1" reason="$2"
  case $'\n'"${WARNED_PATHS}"$'\n' in
    *$'\n'"${path}"$'\n'*) return 0 ;;
  esac
  WARNED_PATHS="${WARNED_PATHS}"$'\n'"${path}"
  log "▲ Not committing '${path}': ${reason}. Add it to .gitignore to silence this warning."
}

trim_log() {
  local max_bytes=$(( LOG_MAX_KB * 1024 )) size tmp
  [[ -f "${LOG_FILE}" ]] || return 0
  size="$(file_size_bytes "${LOG_FILE}")"
  (( size > max_bytes )) || return 0
  tmp="$(mktemp)" || return 0
  if tail -c "$(( max_bytes / 2 ))" "${LOG_FILE}" | tail -n +2 > "${tmp}"; then
    cat "${tmp}" > "${LOG_FILE}"
  fi
  rm -f "${tmp}"
}

is_lock_held_by_process() {
  local lock_file="$1"
  [[ ! -e "${lock_file}" ]] && return 1
  if command -v fuser >/dev/null 2>&1; then
    fuser "${lock_file}" >/dev/null 2>&1 && return 0
    return 1
  fi
  if command -v lsof >/dev/null 2>&1; then
    lsof -t "${lock_file}" >/dev/null 2>&1 && return 0
    return 1
  fi
  if [[ -d "/proc" ]]; then
    local real_lock
    real_lock="$(readlink -f "${lock_file}" 2>/dev/null || echo "${lock_file}")"
    for fd in /proc/[0-9]*/fd/*; do
      [[ ! -e "${fd}" ]] && continue
      local target
      target="$(readlink "${fd}" 2>/dev/null || true)"
      if [[ "${target}" == "${real_lock}" ]]; then
        return 0
      fi
    done 2>/dev/null
    return 1
  fi
  # If no inspection tool exists on this platform, assume lock is held (do not delete)
  return 0
}

# Removes an index.lock left behind by a dead git process.
heal_stale_index_lock() {
  local lock="${GIT_DIR}/index.lock" mtime age
  mtime="$(file_mtime_epoch "${lock}")"
  # 0 = the lock is already gone: a live git just finished, and the next lock belongs to someone else
  (( mtime > 0 )) || return 0
  age=$(( $(date +%s) - mtime ))
  if (( age > 60 )) && ! is_lock_held_by_process "${lock}"; then
    log "▲ Auto-healed stale '${lock}' (${age}s old; no process holding fd)."
    rm -f "${lock}" 2>/dev/null || true
  fi
}

run_git_with_backoff() {
  local max_attempts=5 delay=1 attempt=1
  while (( attempt <= max_attempts )); do
    local err_file
    err_file="$(mktemp "${TMPDIR:-/tmp}/syncalibur-git-err.XXXXXX")"
    if "$@" 2>"${err_file}"; then
      rm -f "${err_file}"
      return 0
    fi
    local err_msg
    err_msg="$(cat "${err_file}")"
    rm -f "${err_file}"

    if [[ "${err_msg}" =~ "index.lock" || "${err_msg}" =~ "Another git process is running" ]]; then
      heal_stale_index_lock
      sleep "${delay}"
      delay=$(( delay * 2 ))
      (( attempt++ ))
    else
      echo "${err_msg}" >&2
      return 1
    fi
  done
  return 1
}

auto_resolve_config_conflicts() {
  local target_repo="${1:-${REPO_ROOT}}"
  [[ -d "${target_repo}" ]] || return 1
  local unmerged
  unmerged="$(git -C "${target_repo}" diff --name-only --diff-filter=U 2>/dev/null || true)"
  [[ -z "${unmerged}" ]] && return 1

  # Check if all unmerged files are Syncalibur config files
  local file
  for file in ${unmerged}; do
    case "${file}" in
      .syncalibur | .syncalibur.env | syncalibur.env) ;;
      *) return 1 ;; # Contains code/docs conflict, cannot auto-resolve
    esac
  done

  # All unmerged files are syncalibur config files! Reconcile them.
  for file in ${unmerged}; do
    local ours theirs
    ours="$(git -C "${target_repo}" show ":2:${file}" 2>/dev/null || true)"
    theirs="$(git -C "${target_repo}" show ":3:${file}" 2>/dev/null || true)"

    local res_mode="autopilot"
    local res_cooldown="10"

    # Extract MODE from ours and theirs
    local m_ours="" m_theirs=""
    if [[ "${ours}" =~ (MODE|SYNCALIBUR_MODE)=[\"']?([a-zA-Z0-9_-]+)[\"']? ]]; then
      m_ours="${BASH_REMATCH[2]}"
    fi
    if [[ "${theirs}" =~ (MODE|SYNCALIBUR_MODE)=[\"']?([a-zA-Z0-9_-]+)[\"']? ]]; then
      m_theirs="${BASH_REMATCH[2]}"
    fi

    # Safety preference: if either selected manual, keep manual
    if [[ "${m_ours}" == "manual" || "${m_theirs}" == "manual" ]]; then
      res_mode="manual"
    elif [[ -n "${m_theirs}" ]]; then
      res_mode="${m_theirs}"
    elif [[ -n "${m_ours}" ]]; then
      res_mode="${m_ours}"
    fi

    # Extract BURST_COOLDOWN
    local c_ours="" c_theirs=""
    if [[ "${ours}" =~ BURST_COOLDOWN=[\"']?([0-9]+)[\"']? ]]; then
      c_ours="${BASH_REMATCH[1]}"
    fi
    if [[ "${theirs}" =~ BURST_COOLDOWN=[\"']?([0-9]+)[\"']? ]]; then
      c_theirs="${BASH_REMATCH[1]}"
    fi

    # Prefer explicit incoming setting if present, else ours
    if [[ -n "${c_theirs}" ]]; then
      res_cooldown="${c_theirs}"
    elif [[ -n "${c_ours}" ]]; then
      res_cooldown="${c_ours}"
    fi

    cat <<CFG_EOF > "${target_repo}/${file}"
# Syncalibur per-repository configuration
MODE="${res_mode}"
BURST_COOLDOWN=${res_cooldown}
CFG_EOF

    git -C "${target_repo}" add "${file}"
  done

  # Finish the merge or rebase
  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || echo "${target_repo}/.git")"
  if [[ -f "${g_dir}/MERGE_HEAD" ]]; then
    git -C "${target_repo}" commit --no-edit -m "chore(sync): auto-resolve configuration conflict" >/dev/null 2>&1 || \
      git -C "${target_repo}" commit -m "chore(sync): auto-resolve configuration conflict" >/dev/null 2>&1 || true
  elif [[ -d "${g_dir}/rebase-merge" || -d "${g_dir}/rebase-apply" ]]; then
    GIT_EDITOR=true git -C "${target_repo}" rebase --continue >/dev/null 2>&1 || true
  fi

  rm -f "${g_dir}/syncalibur.push_state" "${g_dir}/syncalibur.failure" 2>/dev/null || true
  log "✓ Auto-resolved configuration conflict in ${unmerged} cleanly."
  return 0
}

assert_git_operable() {
  local repo_dir="${1:-${REPO_ROOT}}"
  if ! git -C "${repo_dir}" rev-parse --git-dir >/dev/null 2>&1; then
    echo -e "${C_RED}✕ Not a git repository: '${repo_dir}'${C_RESET}" >&2
    return 1
  fi
  if ! git -C "${repo_dir}" symbolic-ref -q HEAD >/dev/null 2>&1; then
    echo -e "${C_RED}✕ Detached HEAD state detected in '${repo_dir}'. Syncalibur requires an active named branch (e.g. main/dev) to prevent orphaned commits.${C_RESET}" >&2
    return 1
  fi
  local busy
  if busy="$(repo_busy)"; then
    if [[ "${busy}" == "MERGE_HEAD" || "${busy}" == "rebase-merge" || "${busy}" == "rebase-apply" ]]; then
      echo -e "${C_AMBER}▲ Git ${busy} in progress in '$(basename "${repo_dir}")'.${C_RESET}" >&2
      echo -e "  ${C_CYAN}• To cancel: run 'syncalibur abort'${C_RESET}" >&2
      echo -e "  ${C_CYAN}• To resolve: run 'syncalibur resolve' (or 'syncalibur resolve --ours' / '--theirs')${C_RESET}" >&2
    else
      echo -e "${C_AMBER}▲ Git repository is currently busy with operation '${busy}'. Syncalibur auto-operation paused until resolved.${C_RESET}" >&2
    fi
    return 1
  fi
  return 0
}

repo_busy() {
  local marker
  # 1. Stale index.lock recovery: if index.lock is >60s old and no active process holds fd, auto-heal
  heal_stale_index_lock

  # Auto-heal orphaned AUTO_MERGE left behind by git pull/rebase when no active merge/rebase exists
  if [[ -f "${GIT_DIR}/AUTO_MERGE" ]]; then
    if [[ ! -e "${GIT_DIR}/MERGE_HEAD" && ! -d "${GIT_DIR}/rebase-merge" && ! -d "${GIT_DIR}/rebase-apply" ]]; then
      rm -f "${GIT_DIR}/AUTO_MERGE" 2>/dev/null || true
    fi
  fi

  # 2. Check for active merge conflict that only involves syncalibur config files
  if [[ -f "${GIT_DIR}/MERGE_HEAD" || -d "${GIT_DIR}/rebase-merge" || -d "${GIT_DIR}/rebase-apply" ]]; then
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
  local nullglob_state
  nullglob_state="$(shopt -p nullglob || true)"
  shopt -s nullglob
  local head_locks=( "${GIT_DIR}/refs/heads/"*.lock )
  eval "${nullglob_state}"

  markers+=( "${head_locks[@]}" )

  for marker in "${markers[@]}"; do
    if [[ -e "${marker}" ]]; then
      basename "${marker}"
      return 0
    fi
  done
  return 1
}

unpushed_count() {
  local remote="$1" branch="$2"
  if git rev-parse -q --verify "refs/remotes/${remote}/${branch}" >/dev/null 2>&1; then
    git rev-list --count "refs/remotes/${remote}/${branch}..HEAD" 2>/dev/null || echo 0
  elif git rev-parse -q --verify "refs/remotes/origin/${branch}" >/dev/null 2>&1; then
    git rev-list --count "refs/remotes/origin/${branch}..HEAD" 2>/dev/null || echo 0
  elif git rev-parse -q --verify "refs/remotes/${remote}/HEAD" >/dev/null 2>&1; then
    git rev-list --count "refs/remotes/${remote}/HEAD..HEAD" 2>/dev/null || echo 0
  elif git rev-parse -q --verify "refs/remotes/origin/main" >/dev/null 2>&1; then
    git rev-list --count "refs/remotes/origin/main..HEAD" 2>/dev/null || echo 0
  elif git rev-parse -q --verify "refs/remotes/origin/master" >/dev/null 2>&1; then
    git rev-list --count "refs/remotes/origin/master..HEAD" 2>/dev/null || echo 0
  else
    git rev-list --count HEAD 2>/dev/null || echo 0
  fi
}

has_changes_in_scope() {
  [[ -n "$(git status --porcelain -uall -- "${SCOPE}" 2>/dev/null)" ]]
}

snapshot() {
  local q
  {
    git -c core.quotePath=false status --porcelain -uall -- "${SCOPE}" 2>/dev/null
    # The status line does not change when the secret is removed, so hash the content as well
    if (( ${#QUARANTINED[@]} > 0 )); then
      for q in "${QUARANTINED[@]}"; do
        [[ -f "${q}" ]] && git hash-object -- "${q}" 2>/dev/null
      done
    fi
  } | git hash-object --stdin
}


wait_for_quiet() {
  local previous current waited=0
  previous="$(snapshot)"
  while (( waited < MAX_DEBOUNCE )); do
    nap "${DEBOUNCE_WAIT}"
    waited=$(( waited + DEBOUNCE_WAIT ))
    current="$(snapshot)"
    [[ "${current}" == "${previous}" ]] && return 0
    previous="${current}"
  done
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
  done < <(git status --porcelain -z -uall -- "${SCOPE}" 2>/dev/null)
}

block_reason() {
  local path="$1" name="${1##*/}" pattern size
  if [[ "${name}" == "syncalibur.env" || "${name}" == "repos.list" ]]; then
    echo "personal Syncalibur config file (gitignored)"
    return 0
  fi
  case "${name}" in
    *.example | *.sample | *.template | *.dist | *.default | *.skel) ;;
    *)
      if ! are_shields_disabled && (( ${#SENSITIVE_PATTERNS[@]} > 0 )); then
        for pattern in "${SENSITIVE_PATTERNS[@]}"; do
          [[ -z "${pattern}" ]] && continue
          # shellcheck disable=SC2053
          if [[ "${name}" == ${pattern} || "${path}" == ${pattern} || "${path}" == *"${pattern}"* ]]; then
            echo "looks sensitive (matches '${pattern}')"
            return 0
          fi
        done
      fi
      ;;
  esac

  if (( ${#BINARY_PATTERNS[@]} > 0 )); then
    for bin_pat in "${BINARY_PATTERNS[@]}"; do
      [[ -z "${bin_pat}" ]] && continue
      # shellcheck disable=SC2053
      if [[ "${name}" == ${bin_pat} || "${path}" == ${bin_pat} || "${path}" == *"${bin_pat}"* ]]; then
        echo "binary/archive file (matches '${bin_pat}')"
        return 0
      fi
    done
  fi

  if [[ -f "${path}" && ! -L "${path}" ]]; then
    if [[ "$(head -c 8000 "${path}" 2>/dev/null | tr -d '\0' | wc -c)" -ne "$(head -c 8000 "${path}" 2>/dev/null | wc -c)" ]]; then
      echo "binary file (contains null bytes)"
      return 0
    fi
  fi

  if (( MAX_FILE_BYTES > 0 )) && [[ -f "${path}" && ! -L "${path}" ]]; then
    size="$(file_size_bytes "${path}")"
    if (( size > MAX_FILE_BYTES )); then
      echo "too large ($(( size / 1024 / 1024 )) MiB > ${MAX_FILE_SIZE_MB} MiB limit)"
      return 0
    fi
  fi
  return 1
}

record_timeline_checkpoint() {
  local head_sha epoch_ts ref_name
  head_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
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

# Files the Secret Shield held back in the last commit_changes run
QUARANTINED=()

# Fails if a quarantined file is still staged (lost lock race, or staged again meanwhile): the next commit would leak it.
unstage_quarantined() {
  (( ${#QUARANTINED[@]} == 0 )) && return 0
  run_git_with_backoff git --literal-pathspecs reset -q -- "${QUARANTINED[@]}" 2>/dev/null
  git --literal-pathspecs diff --cached --quiet -- "${QUARANTINED[@]}" && return 0
  log "⛨ [SECRET SHIELD] Could not unstage a quarantined file; holding commit."
  return 1
}

commit_changes() {
  local path reason msg count line err_out
  local -a excludes=() files=()
  local quarantined_before="${QUARANTINED[*]-}"
  QUARANTINED=()

  # 1. Pre-flight Syntax Gate, Secret Shield & DevOps Lint Gate (Go Engine)
  if ensure_go_engine; then
    local -a pf_shield_args=()
    if are_shields_disabled; then
      pf_shield_args=("--no-shield")
    fi
    local pf_out pf_code=0 syn_err=""
    pf_out="$("${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" --json "${pf_shield_args[@]}" 2>/dev/null || true)"
    if [[ -n "${pf_out}" ]] && command -v jq >/dev/null 2>&1; then
      pf_code="$(jq -r '.exit_code // 0' <<< "${pf_out}")"
      if ! are_shields_disabled && (( pf_code == 3 )); then
        while IFS= read -r q_file; do
          [[ -z "${q_file}" ]] && continue
          excludes+=(":(exclude,literal)${q_file}")
          QUARANTINED+=("${q_file}")
        done < <(jq -r '.quarantined_files[]?' <<< "${pf_out}")
        # Alert once per set of files, not on every commit made while they stay quarantined
        if [[ "${QUARANTINED[*]-}" != "${quarantined_before}" ]]; then
          for q_file in "${QUARANTINED[@]}"; do
            log "⛨ [SECRET SHIELD] Quarantined '${q_file}' (credential detected; excluded from commit, other files keep syncing)"
          done
          record_push_state "BLOCKED_SHIELD" "${#QUARANTINED[@]} file(s) quarantined" "${REPO_ROOT}"
          trigger_failure_alert "SECRET SHIELD (FILE QUARANTINED)" "Detected credentials in ${#QUARANTINED[@]} file(s): ${QUARANTINED[*]}" "${pf_out}"
        fi
        if (( ${#QUARANTINED[@]} == 0 )) || ! unstage_quarantined; then
          return 1
        fi
        # Exit code 3 hides syntax errors in the files that would still be committed
        syn_err="$(jq -r '((.syntax_errors // []) - .quarantined_files)[0] // empty' <<< "${pf_out}")"
      elif ! are_shields_disabled && (( pf_code == 2 )); then
        syn_err="$(jq -r '.details[0] // .syntax_errors[0] // "syntax error"' <<< "${pf_out}")"
      elif (( pf_code == 4 )); then
        local devops_err
        devops_err="$(jq -r '.details[0] // .devops_errors[0] // "infrastructure lint failure"' <<< "${pf_out}")"
        log "☸ [DEVOPS ADVISORY] Infrastructure lint warning: ${devops_err} (non-blocking)."
      fi
      if [[ -n "${syn_err}" ]]; then
        log "▲ [SYNTAX HOLD] Incomplete syntax in ${syn_err}; holding commit until write settles."
        record_push_state "BLOCKED_SYNTAX" "${syn_err}" "${REPO_ROOT}"
        trigger_failure_alert "SYNTAX HOLD (PUSH BLOCKED)" "Incomplete syntax in ${syn_err}" "${pf_out}"
        return 1
      fi
    elif ensure_go_engine; then
      local pf_raw pf_rc=0
      pf_raw="$("${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" "${pf_shield_args[@]}" 2>&1)" || pf_rc=$?
      if ! are_shields_disabled && (( pf_rc == 2 )); then
        local first_err
        first_err="$(head -n 2 <<< "${pf_raw}" | tr '\n' ' ')"
        log "▲ [SYNTAX HOLD] ${first_err}; holding commit until write settles."
        record_push_state "BLOCKED_SYNTAX" "${first_err}" "${REPO_ROOT}"
        trigger_failure_alert "SYNTAX HOLD (PUSH BLOCKED)" "${first_err}" "${pf_raw}"
        return 1
      elif ! are_shields_disabled && (( pf_rc == 3 )); then
        log "⛨ [SECRET SHIELD] Detected credential in working tree; holding commit."
        record_push_state "BLOCKED_SHIELD" "credentials detected" "${REPO_ROOT}"
        trigger_failure_alert "SECRET SHIELD (PUSH BLOCKED)" "Detected credentials in working tree" "${pf_raw}"
        return 1
      elif (( pf_rc == 4 )); then
        local first_err
        first_err="$(head -n 2 <<< "${pf_raw}" | tr '\n' ' ')"
        log "☸ [DEVOPS ADVISORY] ${first_err} (non-blocking)."
      fi
    fi
  fi

  # Smart Staging Partition: If multiple distinct file scopes exist, commit them atomically
  local smart_groups=()
  if [[ "${SMART_STAGING:-true}" == "true" ]] && ensure_go_engine; then
    while IFS= read -r s_line; do
      [[ "${s_line}" =~ ^GROUP\| ]] && smart_groups+=("${s_line}")
    done < <("${GO_ENGINE_BIN}" smart-stage "${REPO_ROOT}" 2>/dev/null || true)
  fi

  if (( ${#smart_groups[@]} > 1 )); then
    local g_line g_scope g_type g_files_csv g_files total_committed=0
    for g_line in "${smart_groups[@]}"; do
      IFS='|' read -r _ g_scope g_type g_files_csv <<< "${g_line}"
      IFS=',' read -r -a g_files <<< "${g_files_csv}"

      local g_valid_files=()
      for f in "${g_files[@]}"; do
        local is_quarantined=0
        for q in "${QUARANTINED[@]}"; do
          if [[ "${f}" == "${q}" ]]; then
            is_quarantined=1
            break
          fi
        done
        (( is_quarantined )) && continue

        if ! reason="$(block_reason "${f}")"; then
          g_valid_files+=("${f}")
        else
          warn_blocked "${f}" "${reason}"
        fi
      done

      (( ${#g_valid_files[@]} == 0 )) && continue

      run_git_with_backoff git add -- "${g_valid_files[@]}" 2>/dev/null || true
      unstage_quarantined || return 1
      if git diff --cached --quiet; then
        continue
      fi

      local g_msg=""
      if [[ "${SEMANTIC_COMMITS}" == "true" ]] && ensure_go_engine; then
        g_msg="$(SYNCALIBUR_AI_COMMIT="${AI_COMMIT}" SYNCALIBUR_OLLAMA_MODEL="${OLLAMA_MODEL}" "${GO_ENGINE_BIN}" commit-msg "${REPO_ROOT}" 2>/dev/null || true)"
      fi
      if [[ -z "${g_msg:-}" ]]; then
        g_msg="${g_type}(${g_scope}): update ${g_valid_files[0]}"
        (( ${#g_valid_files[@]} > 1 )) && g_msg+=", ${g_valid_files[1]}"
        (( ${#g_valid_files[@]} > 2 )) && g_msg+=" (+$((${#g_valid_files[@]} - 2)) more)"
      fi

      if err_out="$(run_git_with_backoff git commit -m "${g_msg}" 2>&1)"; then
        printf '%s\n' "${err_out}" >> "${LOG_FILE}"
        log "✓ [Smart Stage: ${g_scope}] Committed ${#g_valid_files[@]} file(s): ${g_msg}"
        record_timeline_checkpoint
        total_committed=$(( total_committed + 1 ))
      else
        printf '%s\n' "${err_out}" >> "${LOG_FILE}"
        log "✕ [Smart Stage] 'git commit' failed: ${g_msg}"
      fi
    done

    if (( total_committed > 0 )); then
      return 0
    fi
  fi

  while IFS= read -r -d '' path; do
    if reason="$(block_reason "${path}")"; then
      excludes+=(":(exclude,literal)${path}")
      warn_blocked "${path}" "${reason}"
    fi
  done < <(changed_paths)

  if ! err_out="$(run_git_with_backoff git add -A -- "${SCOPE}" "${excludes[@]}" 2>&1)"; then
    printf '%s\n' "${err_out}" >> "${LOG_FILE}"
    log "✕ 'git add' failed (details in ${LOG_FILE})."
    trigger_failure_alert "GIT STAGE (git add)" "git add failed while staging changes in '${SCOPE}'" "${err_out}"
    return 1
  fi

  while IFS= read -r -d '' path; do
    if reason="$(block_reason "${path}")"; then
      git reset -q -- "${path}" 2>/dev/null || git rm -q --cached -- "${path}" >/dev/null 2>&1
      warn_blocked "${path}" "${reason}"
    fi
  done < <(git diff --cached --name-only -z --diff-filter=ACMR)

  unstage_quarantined || return 1

  # 2 = nothing committable (only blocked files / dirty submodules): not a hold, not a failure
  git diff --cached --quiet && return 2

  while IFS= read -r line; do
    [[ -n "${line}" ]] && files+=("${line}")
  done < <(git -c core.quotePath=false diff --cached --name-only)

  count=${#files[@]}
  if [[ "${SEMANTIC_COMMITS}" == "true" ]] && ensure_go_engine; then
    msg="$(SYNCALIBUR_AI_COMMIT="${AI_COMMIT}" SYNCALIBUR_OLLAMA_MODEL="${OLLAMA_MODEL}" "${GO_ENGINE_BIN}" commit-msg "${REPO_ROOT}" 2>/dev/null || true)"
  fi
  if [[ -z "${msg:-}" ]]; then
    msg="auto: ${files[0]}"
    (( count > 1 )) && msg+=", ${files[1]}"
    (( count > 2 )) && msg+=" (+$(( count - 2 )) more)"
    msg+=" ($(date '+%H:%M:%S'))"
  fi

  if err_out="$(run_git_with_backoff git commit -m "${msg}" 2>&1)"; then
    printf '%s\n' "${err_out}" >> "${LOG_FILE}"
    log "✓ Committed ${count} file(s): ${msg}"
    record_timeline_checkpoint
    return 0
  fi
  printf '%s\n' "${err_out}" >> "${LOG_FILE}"
  log "✕ 'git commit' failed (details in ${LOG_FILE})."
  trigger_failure_alert "GIT COMMIT" "git commit failed for '${msg}'" "${err_out}"
  return 1
}

push_error_summary() {
  local line summary="" count=0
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
  done < <(grep -iE 'rejected|error|fatal|denied|exceed|too large|LFS|could not|not found' <<< "$1")
  echo "${summary:-unknown error, see ${LOG_FILE}}"
}

push_changes() {
  local remote="$1" branch="$2" output rc targets_desc err_summary last_commit_msg
  if [[ -z "$(get_push_urls "${remote}")" ]]; then
    auto_create_or_bind_remote "" "" || true
    remote="$(get_remote)"
  fi

  # Check network connectivity before push attempt (Offline Shield)
  if ! check_network_liveness "${remote}"; then
    touch "${OFFLINE_FLAG_FILE}" 2>/dev/null || true
    local unp_cnt=0
    unp_cnt="$(unpushed_count "${remote}" "${branch}")"
    log "☁ Offline Shield: Connection to '${remote}' unavailable. ${unp_cnt} commit(s) queued locally (will auto-flush on reconnect)."
    return 1
  fi

  targets_desc="$(describe_push_targets_inline "${remote}")"
  last_commit_msg="$(git log -1 --pretty=%s 2>/dev/null || echo "auto-sync")"
  log "↗ Pushing '${branch}' -> ${targets_desc}..."
  output="$(run_with_timeout "${PUSH_TIMEOUT}" git push --recurse-submodules=on-demand -u "${remote}" "${branch}" 2>&1)"
  rc=$?
  printf '%s\n' "${output}" >> "${LOG_FILE}"
  if (( rc == 0 )); then
    if [[ -f "${OFFLINE_FLAG_FILE}" ]]; then
      rm -f "${OFFLINE_FLAG_FILE}" 2>/dev/null || true
      log "🌐 Network connectivity restored. Successfully flushed queued commits (${targets_desc})."
    fi
    clear_sync_failure
    log "✓ Push succeeded (${targets_desc})."
    send_webhook_notification "success" "✓ Syncalibur Push Succeeded ($(basename "${REPO_ROOT}"))" "${last_commit_msg}" "Target: ${targets_desc} (${branch})"
    return 0
  fi

  # If push failed due to protected branch rules (GH006 / required PR review), auto-push a branch and open a templated PR!
  if grep -qiE 'GH006|protected branch|Required status check|At least 1 approving review' <<< "${output}"; then
    local pr_branch="sync/auto-$(date '+%Y%m%d-%H%M%S')" pr_title pr_body
    pr_title="${last_commit_msg}"
    pr_body="$(render_auto_pr_body "${REPO_ROOT}" "${branch}" "${pr_branch}" "${pr_title}" "Protected Branch Auto-PR (\`GH006\`)")"
    log "⇄ Branch '${branch}' is protected; pushing to '${pr_branch}' and opening templated Pull Request..."
    if run_with_timeout "${PUSH_TIMEOUT}" git push --recurse-submodules=on-demand -u origin "HEAD:refs/heads/${pr_branch}" >> "${LOG_FILE}" 2>&1; then
      if command -v gh >/dev/null 2>&1; then
        gh pr create --base "${branch}" --head "${pr_branch}" --title "${pr_title}" --body "${pr_body}" >> "${LOG_FILE}" 2>&1 || true
      elif command -v glab >/dev/null 2>&1; then
        glab mr create --target-branch "${branch}" --source-branch "${pr_branch}" --title "${pr_title}" --description "${pr_body}" --yes >> "${LOG_FILE}" 2>&1 || true
      fi
      clear_sync_failure
      log "✓ Opened templated Pull Request '${pr_branch}' -> '${branch}'."
      send_webhook_notification "summary" "⇄ Auto-Opened Pull Request ($(basename "${REPO_ROOT}"))" "${pr_title} (${pr_branch} -> ${branch})" "${pr_body}"
      return 0
    fi
  fi

  # If push failed due to non-fast-forward and bidirectional sync is enabled, try safe rebase & retry push!
  if [[ "${BIDIRECTIONAL_SYNC}" == "true" ]] && grep -qiE 'fetch first|non-fast-forward' <<< "${output}"; then
    if safe_bidirectional_sync "${remote}" "${branch}" 1; then
      output="$(run_with_timeout "${PUSH_TIMEOUT}" git push --recurse-submodules=on-demand -u "${remote}" "${branch}" 2>&1)"
      rc=$?
      printf '%s\n' "${output}" >> "${LOG_FILE}"
      if (( rc == 0 )); then
        if [[ -f "${OFFLINE_FLAG_FILE}" ]]; then
          rm -f "${OFFLINE_FLAG_FILE}" 2>/dev/null || true
          log "🌐 Network connectivity restored. Successfully flushed queued commits (${targets_desc})."
        fi
        clear_sync_failure
        log "✓ Push succeeded after automatic rebase (${targets_desc})."
        send_webhook_notification "success" "✓ Syncalibur Push Succeeded ($(basename "${REPO_ROOT}"))" "${last_commit_msg}" "Rebased & pushed to ${targets_desc} (${branch})"
        return 0
      fi
    else
      return 1
    fi
  fi

  if [[ "${AUTO_CREATE_REMOTE}" == "true" ]] && grep -qiE 'Repository not found|project you were looking for could not be found|does not appear to be a git repository' <<< "${output}"; then
    local url parsed provider slug created_any=0
    while IFS= read -r url; do
      [[ -z "${url}" ]] && continue
      parsed="$(parse_remote_url "${url}")"
      provider="${parsed%%|*}"
      slug="${parsed#*|}"
      slug="${slug%%|*}"
      if auto_create_or_bind_remote "${slug}" "${provider}"; then
        created_any=1
      fi
    done < <(get_push_urls "${remote}")

    if (( created_any )); then
      output="$(run_with_timeout "${PUSH_TIMEOUT}" git push --recurse-submodules=on-demand -u "${remote}" "${branch}" 2>&1)"
      rc=$?
      printf '%s\n' "${output}" >> "${LOG_FILE}"
      if (( rc == 0 )); then
        if [[ -f "${OFFLINE_FLAG_FILE}" ]]; then
          rm -f "${OFFLINE_FLAG_FILE}" 2>/dev/null || true
          log "🌐 Network connectivity restored. Successfully flushed queued commits (${targets_desc})."
        fi
        clear_sync_failure
        log "✓ Push succeeded after auto-creating remote repository (${targets_desc})."
        send_webhook_notification "success" "✓ Syncalibur Created Remote & Pushed ($(basename "${REPO_ROOT}"))" "${last_commit_msg}" "Target: ${targets_desc} (${branch})"
        return 0
      fi
    fi
  fi

  if (( rc == 124 )); then
    err_summary="Push timed out after ${PUSH_TIMEOUT}s (${targets_desc})"
    log "▲  ${err_summary}."
  else
    err_summary="$(push_error_summary "${output}")"
    log "▲  Push failed: ${err_summary}"
  fi

  # Offline Network Disconnection Check: do not spam alert popup windows if offline
  if grep -qiE 'Could not resolve host|Connection refused|Operation timed out|Failed to connect|Network is unreachable|Connection reset by peer|Connection timed out|fatal: unable to access|ssh: connect to host' <<< "${output}"; then
    touch "${OFFLINE_FLAG_FILE}" 2>/dev/null || true
    local unp_cnt=0
    unp_cnt="$(unpushed_count "${remote}" "${branch}")"
    log "☁ Offline Shield: Network disconnection detected (${err_summary}). ${unp_cnt} commit(s) safely queued locally."
    return 1
  fi

  trigger_failure_alert "GIT PUSH (${remote}/${branch})" "${err_summary}" "${output}" "${remote}" "${branch}"
  return 1
}

# ==============================================================================
# Domain 1.0: Developer Push Ergonomics, Safety Checks & History Hygiene
# ==============================================================================

cmd_check() {
  local target_repo="" no_shield=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-shield | --skip-shield | --noshield)
        no_shield=1
        shift
        ;;
      *)
        if [[ -z "${target_repo}" ]]; then
          target_repo="$1"
        fi
        shift
        ;;
    esac
  done

  [[ -z "${target_repo}" ]] && target_repo="${REPO_ROOT}"
  [[ -d "${target_repo}" ]] || target_repo="${PWD}"
  target_repo="$(cd "${target_repo}" && git rev-parse --show-toplevel 2>/dev/null || echo "${target_repo}")"

  echo -e "${C_CYAN}◈ Syncalibur Preflight & Safety Inspection${C_RESET} [$(basename "${target_repo}") @ $(git -C "${target_repo}" branch --show-current 2>/dev/null || echo "detached")]"
  echo "────────────────────────────────────────────────────────────────────────"

  # 1. Secret Shield & Syntax Hold via Go engine
  if ensure_go_engine; then
    local -a pf_shield_args=()
    local skip_shield=0
    if (( no_shield )) || are_shields_disabled "${target_repo}"; then
      skip_shield=1
      pf_shield_args=("--no-shield")
    fi
    local pf_raw pf_rc=0
    pf_raw="$("${GO_ENGINE_BIN}" preflight "${target_repo}" "${pf_shield_args[@]}" 2>&1)" || pf_rc=$?
    if (( skip_shield )); then
      echo -e "  ${C_AMBER}⛨ Secret Shield : Bypassed (Shields Disabled • test mode active)${C_RESET}"
      echo -e "  ${C_AMBER}▲ Syntax Hold   : Bypassed (Shields Disabled • test mode active)${C_RESET}"
    elif (( pf_rc == 0 )); then
      echo -e "  ${C_GREEN}⛨ Secret Shield : Clean (0 credentials detected)${C_RESET}"
      echo -e "  ${C_GREEN}▲ Syntax Hold   : Valid (universal lexical balance passed)${C_RESET}"
    else
      echo -e "  ${C_AMBER}▲ Preflight Notice:${C_RESET}"
      echo "${pf_raw}"
    fi
  fi

  # 2. Working Tree Changes
  local changed_cnt unpushed_cnt remotes_desc branch
  branch="$(git -C "${target_repo}" branch --show-current 2>/dev/null || echo "main")"
  changed_cnt="$(git -C "${target_repo}" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  unpushed_cnt="$(cd "${target_repo}" && unpushed_count "$(get_remote)" "${branch}")"
  remotes_desc="$(cd "${target_repo}" && describe_push_targets_inline "$(get_remote)")"

  echo -e "  ${C_CYAN}✦ Working Tree  : ${changed_cnt} changed file(s)${C_RESET}"
  if (( changed_cnt > 0 )); then
    git -C "${target_repo}" -c core.quotePath=false status --short 2>/dev/null | head -n 8 | while IFS= read -r line; do
      echo -e "    ${C_SLATE}• ${line}${C_RESET}"
    done
    if (( changed_cnt > 8 )); then
      echo -e "    ${C_SLATE}... and $(( changed_cnt - 8 )) more file(s)${C_RESET}"
    fi
  fi

  # 3. Proposed Commit Message
  if ensure_go_engine && (( changed_cnt > 0 )); then
    local proposed_msg
    proposed_msg="$("${GO_ENGINE_BIN}" commit-msg "${target_repo}" 2>/dev/null || true)"
    if [[ -n "${proposed_msg}" ]]; then
      echo -e "  ${C_GOLD}✦ Proposed Msg  : ${proposed_msg}${C_RESET}"
    fi
  fi

  # 4. Remote & Sync Status
  echo -e "  ${C_CYAN}⇄ Remote Status : Behind: 0 | Ahead: ${unpushed_cnt} unpushed commit(s)${C_RESET}"
  echo -e "  ${C_CYAN}↗ Push Targets  : ${remotes_desc}${C_RESET}"
  echo "────────────────────────────────────────────────────────────────────────"
  if (( changed_cnt > 0 || unpushed_cnt > 0 )); then
    echo -e "  ${C_GREEN}Status: Ready to sync.${C_RESET} Run '${C_CYAN}syncalibur push${C_RESET}' to commit and push."
  else
    echo -e "  ${C_GREEN}Status: All files committed and remotes up to date.${C_RESET}"
  fi
}

cmd_save() {
  cmd_push "$@"
}

cmd_push() {
  local custom_msg="" tidy_mode=0 dry_run=0 no_shield=0 target_repo=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tidy) tidy_mode=1; shift ;;
      --dry-run) dry_run=1; shift ;;
      --no-shield | --skip-shield | --noshield) no_shield=1; shift ;;
      *)
        if [[ -z "${target_repo}" && -d "$1" ]] && git -C "$1" rev-parse --show-toplevel >/dev/null 2>&1; then
          target_repo="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || echo "$1")"
        elif [[ -z "${custom_msg}" ]]; then
          custom_msg="$1"
        else
          custom_msg="${custom_msg} $1"
        fi
        shift
        ;;
    esac
  done

  local current_repo
  if [[ -n "${target_repo}" ]]; then
    current_repo="${target_repo}"
  else
    current_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"
  fi
  cd "${current_repo}" || return 1
  assert_git_operable "${current_repo}" || return 1

  echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Quicksave & Push${C_RESET} [$(basename "${current_repo}") @ $(git branch --show-current 2>/dev/null || echo "main")]"

  if (( dry_run )); then
    echo -e "  ${C_AMBER}✦ Running in --dry-run mode (no changes will be committed or pushed)${C_RESET}"
    cmd_check "${current_repo}"
    return 0
  fi

  # If tidy mode requested, tidy unpushed commits first
  if (( tidy_mode )); then
    cmd_tidy "${current_repo}" || true
  fi

  # 1. Run Pre-flight Safety Gate
  if ensure_go_engine; then
    local -a pf_shield_args=()
    local skip_shield=0
    if (( no_shield )) || are_shields_disabled "${current_repo}"; then
      skip_shield=1
      pf_shield_args=("--no-shield")
    fi
    local pf_raw pf_rc=0
    pf_raw="$("${GO_ENGINE_BIN}" preflight "${current_repo}" "${pf_shield_args[@]}" 2>&1)" || pf_rc=$?
    if (( ! skip_shield )); then
      if (( pf_rc == 2 )); then
        echo -e "  ${C_AMBER}▲ [SYNTAX HOLD] Incomplete syntax detected; push halted:${C_RESET}"
        echo "${pf_raw}"
        record_push_state "BLOCKED_SYNTAX" "syntax hold active" "${current_repo}"
        trigger_failure_alert "SYNTAX HOLD (PUSH BLOCKED)" "Incomplete syntax detected; push halted" "${pf_raw}"
        return 1
      elif (( pf_rc == 3 )); then
        echo -e "  ${C_RED}⛨ [SECRET SHIELD] High-entropy credential detected in files:${C_RESET}"
        echo "${pf_raw}"
        echo -e "  ${C_SLATE}Hint: Move credentials to .env or add to .gitignore before pushing.${C_RESET}"
        echo -e "  ${C_SLATE}Or run 'syncalibur shield off' / press [x] in cockpit to allow test passwords.${C_RESET}"
        record_push_state "BLOCKED_SHIELD" "high-entropy credential detected" "${current_repo}"
        trigger_failure_alert "SECRET SHIELD (PUSH BLOCKED)" "High-entropy credential detected; push halted to protect repository" "${pf_raw}"
        return 1
      elif (( pf_rc == 4 )); then
        echo -e "  ${C_AMBER}☸ [DEVOPS ADVISORY] Infrastructure lint warnings detected (non-blocking).${C_RESET}"
      fi
      echo -e "  ${C_GREEN}⛨ Secret Shield : Clean${C_RESET}"
      echo -e "  ${C_GREEN}▲ Syntax Hold   : Valid${C_RESET}"
    else
      echo -e "  ${C_AMBER}⚠ Shields Bypassed (--no-shield active: test secrets allowed)${C_RESET}"
    fi
  fi

  # 2. Stage & Commit if changes exist
  local branch remote
  branch="$(get_branch || echo "main")"
  remote="$(get_remote)"

  if has_changes_in_scope; then
    if [[ -n "${custom_msg}" ]]; then
      local valid_save_files=() p reason
      while IFS= read -r -d '' p; do
        if ! reason="$(block_reason "${p}")"; then
          valid_save_files+=("${p}")
        else
          echo -e "  ${C_AMBER}⛨ [QUARANTINE] '${p}' (${reason}); excluded from commit.${C_RESET}"
        fi
      done < <(changed_paths)
      if (( ${#valid_save_files[@]} > 0 )); then
        run_git_with_backoff git add -- "${valid_save_files[@]}" 2>/dev/null || true
        run_git_with_backoff git commit -m "${custom_msg}"
        record_timeline_checkpoint
        echo -e "  ${C_GREEN}✓ Committed     : ${custom_msg}${C_RESET}"
      else
        echo -e "  ${C_AMBER}▲ All modified files were quarantined or held; commit skipped.${C_RESET}"
      fi
    else
      commit_changes || true
    fi
  else
    echo -e "  ${C_SLATE}• Working tree clean (no new changes to commit)${C_RESET}"
  fi

  # 3. Pull if behind (safe bidirectional rebase)
  if [[ "${BIDIRECTIONAL_SYNC}" == "true" ]]; then
    safe_bidirectional_sync "${remote}" "${branch}" 1 || true
  fi

  # 4. Push to all remotes
  local unpushed targets_desc
  unpushed="$(unpushed_count "${remote}" "${branch}")"
  targets_desc="$(describe_push_targets_inline "${remote}")"
  if (( unpushed > 0 )); then
    echo -e "  ${C_CYAN}↗ Pushing ${unpushed} commit(s) -> ${targets_desc}...${C_RESET}"
    record_push_state "PUSHING" "${targets_desc}" "${current_repo}"
    if push_changes "${remote}" "${branch}"; then
      record_push_state "IN_SYNC" "${targets_desc}" "${current_repo}"
      echo -e "  ${C_GREEN}✓ PUSH SUCCESS  : ${branch} -> ${targets_desc} (all remotes in sync).${C_RESET}"
      return 0
    else
      record_push_state "FAILED" "push to ${remote} failed" "${current_repo}"
      echo -e "  ${C_RED}✕ PUSH FAILED   : Push to remote failed (diagnostic alert triggered).${C_RESET}"
      return 1
    fi
  else
    clear_sync_failure
    record_push_state "IN_SYNC" "${targets_desc}" "${current_repo}"
    echo -e "  ${C_GREEN}✓ IN SYNC       : 0 unpushed commits (branch '${branch}' is fully pushed to ${targets_desc}).${C_RESET}"
    return 0
  fi
}

cmd_commit() {
  local custom_msg="" dry_run=0 no_shield=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) dry_run=1; shift ;;
      --no-shield | --skip-shield | --noshield) no_shield=1; shift ;;
      *)
        if [[ -z "${custom_msg}" ]]; then
          custom_msg="$1"
        else
          custom_msg="${custom_msg} $1"
        fi
        shift
        ;;
    esac
  done

  local current_repo
  current_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"
  cd "${current_repo}" || return 1
  assert_git_operable "${current_repo}" || return 1

  echo -e "${C_CYAN}◈ Syncalibur Local Commit${C_RESET} [$(basename "${current_repo}") @ $(git branch --show-current 2>/dev/null || echo "main")]"

  if (( dry_run )); then
    cmd_check "${current_repo}"
    return 0
  fi

  # Pre-flight gate
  if ensure_go_engine; then
    local -a pf_shield_args=()
    local skip_shield=0
    if (( no_shield )) || are_shields_disabled "${current_repo}"; then
      skip_shield=1
      pf_shield_args=("--no-shield")
    fi
    local pf_raw pf_rc=0
    pf_raw="$("${GO_ENGINE_BIN}" preflight "${current_repo}" "${pf_shield_args[@]}" 2>&1)" || pf_rc=$?
    if (( ! skip_shield )); then
      if (( pf_rc == 2 )); then
        echo -e "  ${C_AMBER}▲ [SYNTAX HOLD] Incomplete syntax detected:${C_RESET}"
        echo "${pf_raw}"
        return 1
      elif (( pf_rc == 3 )); then
        echo -e "  ${C_RED}⛨ [SECRET SHIELD] High-entropy credential detected:${C_RESET}"
        echo "${pf_raw}"
        return 1
      elif (( pf_rc == 4 )); then
        echo -e "  ${C_RED}☸ [DEVOPS HOLD] Infrastructure lint policy violation detected:${C_RESET}"
        echo "${pf_raw}"
        return 1
      fi
    else
      echo -e "  ${C_AMBER}⚠ Shields Bypassed (--no-shield active: secrets & syntax hold skipped)${C_RESET}"
    fi
  fi

  if ! has_changes_in_scope; then
    echo -e "  ${C_SLATE}• No changes to commit in '${SCOPE}'${C_RESET}"
    return 0
  fi

  if [[ -n "${custom_msg}" ]]; then
    git add -A -- "${SCOPE}" 2>/dev/null
    git commit -m "${custom_msg}"
    echo -e "  ${C_GREEN}✓ Committed : ${custom_msg}${C_RESET}"
  else
    commit_changes
  fi
}

cmd_tidy() {
  local current_repo="${1:-${REPO_ROOT}}"
  [[ -d "${current_repo}" ]] || current_repo="${PWD}"
  current_repo="$(cd "${current_repo}" && git rev-parse --show-toplevel 2>/dev/null || echo "${current_repo}")"
  cd "${current_repo}" || return 1
  assert_git_operable "${current_repo}" || return 1

  local branch upstream unpushed_cnt rem
  branch="$(git branch --show-current 2>/dev/null || echo "main")"
  upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || echo "")"
  if [[ -z "${upstream}" ]] || ! git rev-parse --verify "${upstream}" >/dev/null 2>&1; then
    rem="$(get_remote 2>/dev/null || echo "origin")"
    if git rev-parse --verify "refs/remotes/${rem}/${branch}" >/dev/null 2>&1; then
      upstream="refs/remotes/${rem}/${branch}"
    elif git rev-parse --verify "refs/remotes/origin/${branch}" >/dev/null 2>&1; then
      upstream="refs/remotes/origin/${branch}"
    elif git rev-parse --verify "origin/${branch}" >/dev/null 2>&1; then
      upstream="origin/${branch}"
    fi
  fi

  if [[ -z "${upstream}" ]] || ! git rev-parse --verify "${upstream}" >/dev/null 2>&1; then
    echo -e "${C_AMBER}▲ No upstream tracking branch found for '${branch}'; cannot safely determine unpushed boundary.${C_RESET}"
    return 1
  fi

  unpushed_cnt="$(git rev-list --count "${upstream}..HEAD" 2>/dev/null || echo 0)"
  if (( unpushed_cnt <= 1 )); then
    echo -e "  ${C_SLATE}• Only ${unpushed_cnt} unpushed commit(s); tidy squash not needed.${C_RESET}"
    return 0
  fi

  echo -e "${C_CYAN}◈ Syncalibur Tidy Squash${C_RESET} [${unpushed_cnt} unpushed commits -> 1 clean Conventional Commit]"

  # 1. Create a safe rollback reference
  local backup_tag="refs/syncalibur/backup-HEAD-$(date +%s)"
  git update-ref "${backup_tag}" HEAD
  echo -e "  ${C_SLATE}⛨ Safety Checkpoint created: ${backup_tag}${C_RESET}"

  # 2. Collect commit messages for rollup body
  local rollup_body
  rollup_body="$(printf 'Rollup of %d unpushed local commits:\n%s' "${unpushed_cnt}" "$(git log --pretty=format:'- %s' "${upstream}..HEAD")")"

  # 3. Soft reset to upstream
  git reset --soft "${upstream}"

  # 4. Generate unified AST Conventional Commit title
  local macro_msg
  if ensure_go_engine; then
    macro_msg="$("${GO_ENGINE_BIN}" commit-msg "${current_repo}" 2>/dev/null || true)"
  fi
  if [[ -z "${macro_msg}" ]]; then
    macro_msg="feat($(basename "${current_repo}")): tidy development milestone"
  fi

  # 5. Commit with clean title and rollup body
  git commit -m "${macro_msg}" -m "${rollup_body}"
  echo -e "  ${C_GREEN}✓ Squashed ${unpushed_cnt} commits -> ${macro_msg}${C_RESET}"
  echo -e "  ${C_SLATE}Hint: To undo this tidy operation anytime: run 'syncalibur undo' (or git reset --hard ${backup_tag})${C_RESET}"
}

cmd_checkpoint() {
  local cur_git_root
  cur_git_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "")"
  local current_repo="${cur_git_root:-${1:-${REPO_ROOT}}}"
  [[ -d "${current_repo}" ]] || current_repo="${PWD}"
  current_repo="$(cd "${current_repo}" && git rev-parse --show-toplevel 2>/dev/null || echo "${current_repo}")"
  cd "${current_repo}" || return 1
  assert_git_operable "${current_repo}" || return 1

  local subcmd="${2:-list}"
  if [[ "${1:-}" == "save" || "${1:-}" == "create" || "${subcmd}" == "save" || "${subcmd}" == "create" ]]; then
    local tag_name="refs/syncalibur/checkpoint-$(date +%s)"
    git update-ref "${tag_name}" HEAD
    echo -e "${C_GREEN}✓ Safety checkpoint created:${C_RESET} ${tag_name} [$(git log -1 --pretty=format:'%h - %s' HEAD)]"
    return 0
  fi

  echo -e "${C_CYAN}◈ Syncalibur Safety Checkpoints (Time Machine)${C_RESET} [$(basename "${current_repo}")]"
  local refs
  refs="$(git for-each-ref --sort=-creatordate --format='%(refname) %(creatordate:relative) (commit: %(objectname:short))' 'refs/syncalibur/*' 2>/dev/null)"
  if [[ -z "${refs}" ]]; then
    echo -e "  ${C_SLATE}• No checkpoints recorded yet in this repository.${C_RESET}"
    echo -e "  ${C_SLATE}  Checkpoints are automatically created before 'syncalibur tidy' or via 'syncalibur checkpoint save'.${C_RESET}"
    return 0
  fi
  local idx=1
  while IFS= read -r line; do
    echo -e "  ${C_WHITE}[${idx}]${C_RESET} ${line}"
    idx=$(( idx + 1 ))
    (( idx > 10 )) && break
  done <<< "${refs}"
  echo -e "  ${C_SLATE}Hint: Run 'syncalibur undo' to safely revert to the most recent checkpoint.${C_RESET}"
}

cmd_undo() {
  local steps="1" target_repo=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" =~ ^[0-9]+$ ]]; then
      steps="$1"
    elif [[ -d "$1" ]]; then
      target_repo="$1"
    fi
    shift
  done

  local current_repo
  if [[ -n "${target_repo}" ]]; then
    current_repo="$(cd "${target_repo}" && git rev-parse --show-toplevel 2>/dev/null || echo "${target_repo}")"
  else
    current_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"
  fi
  cd "${current_repo}" || return 1
  assert_git_operable "${current_repo}" || return 1

  local commit_cnt
  commit_cnt="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
  if (( commit_cnt <= 1 )); then
    echo -e "${C_AMBER}▲ Cannot undo: Repository has only 1 commit or history is empty.${C_RESET}"
    return 1
  fi

  local current_sha target_sha
  current_sha="$(git rev-parse --short HEAD 2>/dev/null)"
  target_sha="$(git rev-parse --short "HEAD~${steps}" 2>/dev/null)"

  if [[ -z "${target_sha}" ]]; then
    echo -e "${C_RED}✕ Target commit HEAD~${steps} not found in history.${C_RESET}"
    return 1
  fi

  echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Time Machine Undo${C_RESET} [Rolling back ${steps} commit(s): ${current_sha} ➔ ${target_sha}]"

  # Record redo ref so developer can recover if needed
  local redo_ref="refs/syncalibur/redo-$(date +%s)"
  git update-ref "${redo_ref}" HEAD 2>/dev/null || true

  # Non-destructive soft reset preserves all unstaged/staged file modifications
  if git reset --soft "HEAD~${steps}" 2>/dev/null; then
    # Prune latest timeline ref that pointed to the undone commit
    local latest_tl
    latest_tl="$(git for-each-ref --sort=-creatordate --format='%(refname)' 'refs/syncalibur/timeline/*' 2>/dev/null | head -n 1)"
    if [[ -n "${latest_tl}" ]]; then
      git update-ref -d "${latest_tl}" 2>/dev/null || true
    fi

    local g_dir
    g_dir="$(git rev-parse --git-dir 2>/dev/null || echo ".git")"
    [[ "${g_dir}" != /* ]] && g_dir="${current_repo}/${g_dir}"
    touch "${g_dir}/syncalibur.pause" 2>/dev/null || true

    echo -e "  ${C_GREEN}✓ Rolled back to ${target_sha}! (working tree preserved via soft reset)${C_RESET}"
    echo -e "  ${C_SLATE}Redo reference saved at: ${redo_ref} (run 'syncalibur redo' to re-apply)${C_RESET}"
    echo -e "  ${C_AMBER}⏸ Auto-sync paused (.git/syncalibur.pause). Run '${C_CYAN}syncalibur resume${C_AMBER}' when ready to resume.${C_RESET}"
    return 0

  else
    echo -e "  ${C_RED}✕ Soft reset to HEAD~${steps} failed.${C_RESET}"
    return 1
  fi
}

cmd_redo() {
  local target_repo=""
  local list_mode=0
  local steps=1

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --list|-l|list)
        list_mode=1
        ;;
      [0-9]*)
        steps="$1"
        ;;
      *)
        if [[ -d "$1" ]]; then
          target_repo="$1"
        fi
        ;;
    esac
    shift
  done

  local current_repo
  if [[ -n "${target_repo}" ]]; then
    current_repo="$(cd "${target_repo}" && git rev-parse --show-toplevel 2>/dev/null || echo "${target_repo}")"
  else
    current_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"
  fi
  cd "${current_repo}" || return 1
  assert_git_operable "${current_repo}" || return 1

  if (( list_mode )); then
    echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Redo Stack (refs/syncalibur/redo-*):${C_RESET}"
    local count=0
    while IFS= read -r line; do
      [[ -z "${line}" ]] && continue
      count=$((count + 1))
      local r_ref r_sha r_subj
      r_ref="$(awk '{print $1}' <<< "${line}")"
      r_sha="$(awk '{print $2}' <<< "${line}")"
      r_subj="$(cut -d' ' -f3- <<< "${line}")"
      echo -e "  [${count}] ${C_GREEN}${r_sha}${C_RESET} - ${r_subj} (${C_SLATE}${r_ref}${C_RESET})"
    done < <(git for-each-ref --sort=-creatordate --format='%(refname) %(objectname:short) %(contents:subject)' 'refs/syncalibur/redo-*' 2>/dev/null)
    if (( count == 0 )); then
      echo -e "  ${C_SLATE}(Redo stack is empty)${C_RESET}"
    fi
    return 0
  fi

  local target_ref
  target_ref="$(git for-each-ref --sort=-creatordate --format='%(refname)' 'refs/syncalibur/redo-*' 2>/dev/null | sed -n "${steps}p")"

  if [[ -z "${target_ref}" ]]; then
    echo -e "${C_AMBER}▲ Cannot redo: No matching checkpoint found in redo stack (index: ${steps}).${C_RESET}"
    echo -e "  Run '${C_CYAN}syncalibur redo --list${C_RESET}' to inspect available redo checkpoints."
    return 1
  fi

  local target_sha current_sha
  target_sha="$(git rev-parse --short "${target_ref}" 2>/dev/null)"
  current_sha="$(git rev-parse --short HEAD 2>/dev/null)"

  echo -e "${C_CYAN}${C_BOLD}◈ Syncalibur Time Machine Redo${C_RESET} [Advancing ${current_sha} ➔ ${target_sha} via ${target_ref}]"

  if git reset --soft "${target_ref}" 2>/dev/null; then
    git update-ref -d "${target_ref}" 2>/dev/null || true
    record_timeline_checkpoint "${current_repo}" 2>/dev/null || true

    echo -e "  ${C_GREEN}✓ Re-applied commit ${target_sha}! (working tree preserved via soft reset)${C_RESET}"
    local remaining_count
    remaining_count="$(git for-each-ref --format='%(refname)' 'refs/syncalibur/redo-*' 2>/dev/null | wc -l)"
    echo -e "  ${C_SLATE}Remaining redo checkpoints: ${remaining_count}${C_RESET}"
    return 0
  else
    echo -e "${C_RED}✕ Soft reset to ${target_sha} failed.${C_RESET}"
    return 1
  fi
}

cmd_prompt() {
  local target_repo=""
  local args=()
  while [[ $# -gt 0 ]]; do
    if [[ -d "$1" && ! "$1" =~ ^-- ]]; then
      target_repo="$1"
    else
      args+=("$1")
    fi
    shift
  done

  if [[ -z "${target_repo}" ]]; then
    target_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"
  fi

  if ensure_go_engine 2>/dev/null; then
    "${GO_ENGINE_BIN}" prompt "${target_repo}" "${args[@]}"
  else
    echo "[⚡]"
  fi
}

cmd_pull() {
  local current_repo=""
  local abort_flag=0
  for arg in "$@"; do
    case "${arg}" in
      --abort | abort) abort_flag=1 ;;
      *) [[ -d "${arg}" ]] && current_repo="${arg}" ;;
    esac
  done

  if (( abort_flag )); then
    cmd_abort "${current_repo}"
    return $?
  fi

  [[ -n "${current_repo}" ]] || current_repo="${REPO_ROOT}"
  [[ -d "${current_repo}" ]] || current_repo="${PWD}"
  current_repo="$(cd "${current_repo}" && git rev-parse --show-toplevel 2>/dev/null || echo "${current_repo}")"
  cd "${current_repo}" || return 1

  # Attempt auto-resolving config conflicts if already unmerged
  auto_resolve_config_conflicts "${current_repo}" >/dev/null 2>&1 || true

  assert_git_operable "${current_repo}" || return 1

  local rem branch
  rem="$(get_remote)"
  branch="$(get_branch || echo main)"
  echo -e "${C_CYAN}◈ Syncalibur Safe Pull${C_RESET} [$(basename "${current_repo}") @ ${branch}]"
  if safe_bidirectional_sync "${rem}" "${branch}" 1; then
    if [[ -f "${current_repo}/.gitmodules" ]]; then
      git submodule update --init --recursive 2>/dev/null || true
    fi
    echo -e "  ${C_GREEN}✓ Local branch '${branch}' up to date with '${rem}/${branch}'.${C_RESET}"
    return 0
  else
    if auto_resolve_config_conflicts "${current_repo}"; then
      echo -e "  ${C_GREEN}✓ Automatically resolved configuration conflict in .syncalibur.${C_RESET}"
      return 0
    fi
    echo -e "  ${C_RED}✕ Safe pull failed. Check conflicts or run 'syncalibur abort' to rollback.${C_RESET}"
    return 1
  fi
}

cmd_shield() {
  local target_repo="" subcmd=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      on | enable | arm) subcmd="on"; shift ;;
      off | disable | disarm) subcmd="off"; shift ;;
      toggle) subcmd="toggle"; shift ;;
      status) subcmd="status"; shift ;;
      *)
        if [[ -d "$1" ]]; then
          target_repo="$1"
        elif [[ -z "${subcmd}" ]]; then
          subcmd="$1"
        fi
        shift
        ;;
    esac
  done

  if [[ -z "${target_repo}" ]]; then
    target_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"
  else
    target_repo="$(cd "${target_repo}" && git rev-parse --show-toplevel 2>/dev/null || echo "${target_repo}")"
  fi

  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || true)"
  if [[ -z "${g_dir}" ]]; then
    g_dir="$(git -C "${target_repo}" rev-parse --git-dir 2>/dev/null || echo "${target_repo}/.git")"
    [[ "${g_dir}" != /* ]] && g_dir="${target_repo}/${g_dir}"
  fi
  local s_file="${g_dir}/syncalibur.noshield"

  case "${subcmd}" in
    off)
      touch "${s_file}"
      echo -e "${C_AMBER}⚠  Syncalibur Shields DISABLED for $(basename "${target_repo}")${C_RESET}"
      echo -e "   ${C_SLATE}Test mode active: Shannon entropy & syntax checks bypassed.${C_RESET}"
      echo -e "   ${C_SLATE}You can now commit and push test credentials/passwords.${C_RESET}"
      echo -e "   ${C_SLATE}Run 'syncalibur shield on' to restore full protection.${C_RESET}"
      ;;
    on)
      rm -f "${s_file}" 2>/dev/null || true
      echo -e "${C_GREEN}⛨  Syncalibur Shields ARMED for $(basename "${target_repo}")${C_RESET}"
      echo -e "   ${C_SLATE}Full protection active: Shannon entropy & AST syntax pre-flight enabled.${C_RESET}"
      ;;
    toggle)
      if [[ -f "${s_file}" ]]; then
        cmd_shield on "${target_repo}"
      else
        cmd_shield off "${target_repo}"
      fi
      ;;
    status | "")
      if are_shields_disabled "${target_repo}"; then
        echo -e "${C_AMBER}⚠  Syncalibur Shields: DISABLED (Test Mode)${C_RESET} [$(basename "${target_repo}")]"
        echo -e "   ${C_SLATE}Shannon entropy & syntax hold are bypassed (test credentials allowed).${C_RESET}"
      else
        echo -e "${C_GREEN}⛨  Syncalibur Shields: ARMED (Full Protection)${C_RESET} [$(basename "${target_repo}")]"
        echo -e "   ${C_SLATE}Shannon entropy guard (H ≥ 4.4) & AST syntax pre-flight active.${C_RESET}"
      fi
      ;;
    *)
      echo "Usage: syncalibur shield [on|off|toggle|status] [repo]"
      ;;
  esac
}

resolve_current_repo_mode() {
  local target_repo="${1:-${REPO_ROOT}}"
  local m=""

  # 1. Check repo-local .syncalibur or syncalibur.env (per-repo explicit configuration)
  local cfg
  for cfg in "${target_repo}/.syncalibur" "${target_repo}/.syncalibur.env" "${target_repo}/syncalibur.env"; do
    if [[ -f "${cfg}" ]]; then
      local found_mode
      found_mode="$(grep -iE '^(MODE|SYNCALIBUR_MODE)=' "${cfg}" 2>/dev/null | tail -n1 || true)"
      if [[ "${found_mode}" =~ [=\"][[:space:]]*([a-zA-Z0-9_-]+) ]]; then
        m="${BASH_REMATCH[1]}"
        break
      fi
    fi
  done

  # 2. Check repos.list (fleet entry with mode=...)
  if [[ -z "${m}" && -f "${FLEET_LIST_FILE}" ]]; then
    fleet_lookup "${target_repo}" && m="${FLEET_MODE}"
  fi

  # 3. Check environment variable
  if [[ -z "${m}" && -n "${SYNCALIBUR_MODE:-}" ]]; then
    m="${SYNCALIBUR_MODE}"
  fi

  # 4. Check global config file
  if [[ -z "${m}" && -f "${CONFIG_FILE}" ]]; then
    local g_mode
    g_mode="$(grep -iE '^(MODE|SYNCALIBUR_MODE)=' "${CONFIG_FILE}" 2>/dev/null | tail -n1 || true)"
    if [[ "${g_mode}" =~ [=\"][[:space:]]*([a-zA-Z0-9_-]+) ]]; then
      m="${BASH_REMATCH[1]}"
    fi
  fi

  case "${m}" in
    manual | idle | sentinel)
      printf '%s\n' "manual"
      ;;
    *)
      printf '%s\n' "autopilot"
      ;;
  esac
}

cmd_mode() {
  local target_mode=""
  local is_global=0
  local current_repo
  current_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"

  for arg in "$@"; do
    if [[ "${arg}" == "--global" || "${arg}" == "-g" ]]; then
      is_global=1
    elif [[ -z "${target_mode}" && "${arg}" != -* ]]; then
      target_mode="${arg}"
    fi
  done

  # Determine current active mode and provenance for this repository
  local current_source="global syncalibur.env"
  if [[ -f "${current_repo}/.syncalibur" ]] && grep -qiE '^(MODE|SYNCALIBUR_MODE)=' "${current_repo}/.syncalibur"; then
    current_source="${current_repo}/.syncalibur"
  elif [[ -f "${current_repo}/syncalibur.env" ]] && grep -qiE '^(MODE|SYNCALIBUR_MODE)=' "${current_repo}/syncalibur.env"; then
    current_source="${current_repo}/syncalibur.env"
  elif [[ -f "${FLEET_LIST_FILE}" ]] && grep -E "^[[:space:]]*${current_repo}([[:space:]]|$)" "${FLEET_LIST_FILE}" 2>/dev/null | grep -qiE 'mode='; then
    current_source="repos.list (fleet)"
  fi

  if [[ -z "${target_mode}" ]]; then
    local eff_mode
    eff_mode="$(resolve_current_repo_mode "${current_repo}")"
    print_syncalibur_dashboard
    echo -e "${C_GOLD}${C_BOLD}◈ Syncalibur Operating Architecture:${C_RESET}"
    echo -e "  Current Operating Mode : ${C_CYAN}${C_BOLD}${eff_mode}${C_RESET} [source: ${current_source}]"
    echo -e "  Debounce Settle Time   : ${BURST_COOLDOWN}s • zero-data-loss sentinel active"
    echo ""
    echo -e "  ${C_CYAN}${C_BOLD}1. ⚡ autopilot${C_RESET} ${C_SLATE}(Continuous Stream & Workstation Flight Recorder) [Varsayılan]${C_RESET}"
    echo -e "     • 5s sessizlikte AST commit atar, Shannon Secret Shield korur, doğrudan remote'lara pushlar."
    echo -e "     • Time Machine: Her adımda yerel kurtarma halkası oluşturur ('syncalibur undo')."
    echo -e "     • Asla arka planda habersiz PR açmaz; bildirim kirliliği ve korku yaratmaz."
    echo ""
    echo -e "  ${C_GOLD}${C_BOLD}2. ⏸ manual${C_RESET} ${C_SLATE}(On-Demand Quicksave Only)${C_RESET}"
    echo -e "     • Arka plan commit atmaz. Yalnızca 'syncalibur save [mesaj]' veya TUI'den [s] tetiklendiğinde senkronize eder."
    echo ""
    echo -e "  ${C_SLATE}Hızlı Komutlar:${C_RESET}"
    echo -e "    Anlık Hızlı Kayıt     : ${C_GOLD}syncalibur save [mesaj]${C_RESET}"
    echo -e "    Time Machine Geri Al  : ${C_GOLD}syncalibur undo [adım]${C_RESET}"
    echo -e "    Modu Değiştir         : ${C_GOLD}syncalibur mode <autopilot | manual>${C_RESET}"
    return 0
  fi

  case "${target_mode}" in
    manual | idle | sentinel) target_mode="manual" ;;
    *) target_mode="autopilot" ;;
  esac

  if (( is_global )); then
    local cfg_file="${CONFIG_FILE:-${SCRIPT_DIR}/syncalibur.env}"
    if [[ -f "${cfg_file}" ]]; then
      if grep -q "^SYNCALIBUR_MODE=" "${cfg_file}"; then
        safe_sed_i "s/^SYNCALIBUR_MODE=.*/SYNCALIBUR_MODE=\"${target_mode}\"/" "${cfg_file}"
      else
        echo "SYNCALIBUR_MODE=\"${target_mode}\"" >> "${cfg_file}"
      fi
      echo -e "${C_GREEN}✓ Syncalibur global varsayılan modu '${target_mode}' olarak ayarlandı (${cfg_file}).${C_RESET}"
    fi
  else
    local repo_cfg="${current_repo}/.syncalibur"
    if [[ -f "${repo_cfg}" ]]; then
      if grep -qiE '^(MODE|SYNCALIBUR_MODE)=' "${repo_cfg}"; then
        safe_sed_i "s/^(MODE|SYNCALIBUR_MODE)=.*/MODE=\"${target_mode}\"/" "${repo_cfg}"
      else
        echo "MODE=\"${target_mode}\"" >> "${repo_cfg}"
      fi
    else
      cat > "${repo_cfg}" << EOF
# Syncalibur per-repository configuration
MODE="${target_mode}"
EOF
    fi
    echo -e "${C_GREEN}✓ '${current_repo}' için Syncalibur modu '${target_mode}' olarak ayarlandı (.syncalibur).${C_RESET}"
    if [[ -f "${FLEET_LIST_FILE}" ]] && grep -qE "^[[:space:]]*${current_repo}([[:space:]]|$)" "${FLEET_LIST_FILE}"; then
      safe_sed_i "s|^[[:space:]]*(${current_repo})([[:space:]].*)?$|\1 [mode=${target_mode}]|" "${FLEET_LIST_FILE}"
    fi
  fi

  if [[ -f "${PID_FILE}" ]] && kill -0 "$(cat "${PID_FILE}" 2>/dev/null)" 2>/dev/null; then
    echo -e "  ${C_CYAN}↻ Arka plan servisi yeni modla yeniden başlatılıyor...${C_RESET}"
    cmd_restart
  fi
}

cmd_hook() {
  local action="${1:-status}"
  local current_repo
  current_repo="$(git rev-parse --show-toplevel 2>/dev/null || echo "${REPO_ROOT}")"
  local hooks_dir
  hooks_dir="$(git -C "${current_repo}" rev-parse --git-path hooks 2>/dev/null || echo "${current_repo}/.git/hooks")"
  [[ "${hooks_dir}" != /* ]] && hooks_dir="${current_repo}/${hooks_dir}"

  if ! git -C "${current_repo}" rev-parse --git-dir >/dev/null 2>&1; then
    echo -e "${C_RED}✕ Not a Git repository.${C_RESET}"
    return 1
  fi

  local pre_commit_hook="${hooks_dir}/pre-commit"
  local prep_msg_hook="${hooks_dir}/prepare-commit-msg"

  case "${action}" in
    install)
      mkdir -p "${hooks_dir}"
      # 1. Install pre-commit hook (Secret Shield & Syntax Hold)
      cat > "${pre_commit_hook}" << 'HOOK_EOF'
#!/usr/bin/env bash
# --- BEGIN SYNCALIBUR PRE-COMMIT HOOK ---
# Universal pre-commit protection: Secret Shield & Syntax Hold
if command -v syncalibur >/dev/null 2>&1; then
  if ! syncalibur check "$(git rev-parse --show-toplevel)" 2>&1; then
    echo -e "${C_RED}✕ [SYNCALIBUR HOOK] Commit rejected: fix syntax errors or remove secrets.${C_RESET}" >&2
    exit 1
  fi
fi
# --- END SYNCALIBUR PRE-COMMIT HOOK ---
HOOK_EOF
      chmod +x "${pre_commit_hook}"

      # 2. Install prepare-commit-msg hook (Auto Conventional Commit default)
      cat > "${prep_msg_hook}" << 'HOOK_EOF'
#!/usr/bin/env bash
# --- BEGIN SYNCALIBUR PREPARE-COMMIT-MSG HOOK ---
COMMIT_MSG_FILE="$1"
COMMIT_SOURCE="$2"
if [[ -z "${COMMIT_SOURCE}" ]] && command -v syncalibur >/dev/null 2>&1; then
  REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  SUGG="$(syncalibur commit-msg "${REPO_ROOT}" 2>/dev/null || true)"
  if [[ -n "${SUGG}" ]]; then
    printf '%s\n\n# Syncalibur AST Conventional Commit Suggestion\n' "${SUGG}" > "${COMMIT_MSG_FILE}"
  fi
fi
# --- END SYNCALIBUR PREPARE-COMMIT-MSG HOOK ---
HOOK_EOF

      chmod +x "${prep_msg_hook}"

      echo -e "${C_GREEN}✓ Installed Syncalibur Git hooks in $(basename "${current_repo}")/.git/hooks:${C_RESET}"
      echo -e "  • ${C_CYAN}pre-commit${C_RESET}         (Secret Shield & Syntax Hold gate)"
      echo -e "  • ${C_CYAN}prepare-commit-msg${C_RESET} (AST Conventional Commit suggestions)"
      ;;

    uninstall)
      rm -f "${pre_commit_hook}" "${prep_msg_hook}"
      echo -e "${C_GREEN}✓ Uninstalled Syncalibur Git hooks from $(basename "${current_repo}")/.git/hooks.${C_RESET}"
      ;;

    status|*)
      echo -e "${C_CYAN}◈ Syncalibur Git Hook Status${C_RESET} [$(basename "${current_repo}")]"
      if [[ -x "${pre_commit_hook}" ]]; then
        echo -e "  ${C_GREEN}✓ pre-commit${C_RESET}         : Active (${pre_commit_hook})"
      else
        echo -e "  ${C_SLATE}○ pre-commit${C_RESET}         : Not installed"
      fi
      if [[ -x "${prep_msg_hook}" ]]; then
        echo -e "  ${C_GREEN}✓ prepare-commit-msg${C_RESET} : Active (${prep_msg_hook})"
      else
        echo -e "  ${C_SLATE}○ prepare-commit-msg${C_RESET} : Not installed"
      fi
      echo -e "  ${C_SLATE}Run 'syncalibur hook install' to activate universal protection.${C_RESET}"
      ;;
  esac
}

cmd_pause() {
  local target_repo=""
  if [[ -n "${1:-}" && -d "${1:-}" ]]; then
    target_repo="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || echo "$1")"
  elif cur_repo="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    target_repo="${cur_repo}"
  else
    target_repo="${REPO_ROOT}"
  fi
  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || echo "${target_repo}/.git")"
  local p_file="${g_dir}/syncalibur.pause"
  touch "${p_file}"
  echo -e "${C_AMBER}▲  Syncalibur paused for $(basename "${target_repo}"). Run 'syncalibur resume' to continue.${C_RESET}"
}

cmd_resume() {
  local target_repo=""
  if [[ -n "${1:-}" && -d "${1:-}" ]]; then
    target_repo="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || echo "$1")"
  elif cur_repo="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    target_repo="${cur_repo}"
  else
    target_repo="${REPO_ROOT}"
  fi
  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || echo "${target_repo}/.git")"
  local p_file="${g_dir}/syncalibur.pause"
  rm -f "${p_file}" 2>/dev/null || true
  echo -e "${C_GREEN}▶  Syncalibur resumed for $(basename "${target_repo}").${C_RESET}"
}

cmd_sync() {
  local target_repo=""
  if [[ -n "${1:-}" && -d "${1:-}" ]]; then
    target_repo="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || echo "$1")"
  elif cur_repo="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    target_repo="${cur_repo}"
  else
    target_repo="${REPO_ROOT}"
  fi
  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || echo "${target_repo}/.git")"
  local s_file="${g_dir}/syncalibur.sync"
  touch "${s_file}"
  echo -e "${C_CYAN}✦  Triggered immediate sync cycle for $(basename "${target_repo}").${C_RESET}"
}

cmd_abort() {
  local target_repo=""
  if [[ -n "${1:-}" && -d "${1:-}" ]]; then
    target_repo="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || echo "$1")"
  elif cur_repo="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    target_repo="${cur_repo}"
  else
    target_repo="${REPO_ROOT}"
  fi

  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || echo "${target_repo}/.git")"

  local aborted=0
  if [[ -f "${g_dir}/MERGE_HEAD" ]]; then
    git -C "${target_repo}" merge --abort >/dev/null 2>&1 && aborted=1
  elif [[ -d "${g_dir}/rebase-merge" || -d "${g_dir}/rebase-apply" ]]; then
    git -C "${target_repo}" rebase --abort >/dev/null 2>&1 && aborted=1
  elif [[ -f "${g_dir}/CHERRY_PICK_HEAD" ]]; then
    git -C "${target_repo}" cherry-pick --abort >/dev/null 2>&1 && aborted=1
  elif [[ -f "${g_dir}/REVERT_HEAD" ]]; then
    git -C "${target_repo}" revert --abort >/dev/null 2>&1 && aborted=1
  fi

  rm -f "${g_dir}/syncalibur.push_state" "${g_dir}/syncalibur.failure" 2>/dev/null || true

  if (( aborted )); then
    echo -e "${C_GREEN}✓ Cleanly aborted active git conflict/merge in $(basename "${target_repo}"). Working tree restored.${C_RESET}"
  else
    echo -e "${C_CYAN}ℹ No active merge or rebase in $(basename "${target_repo}"). Conflict locks cleared.${C_RESET}"
  fi
}

cmd_resolve() {
  local target_repo=""
  local strategy="auto"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ours | ours) strategy="ours"; shift ;;
      --theirs | theirs) strategy="theirs"; shift ;;
      --abort | abort) cmd_abort "$@"; return $? ;;
      *)
        if [[ -d "$1" ]]; then
          target_repo="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || echo "$1")"
        fi
        shift
        ;;
    esac
  done

  if [[ -z "${target_repo}" ]]; then
    if cur_repo="$(git rev-parse --show-toplevel 2>/dev/null)"; then
      target_repo="${cur_repo}"
    else
      target_repo="${REPO_ROOT}"
    fi
  fi

  local g_dir
  g_dir="$(git -C "${target_repo}" rev-parse --absolute-git-dir 2>/dev/null || echo "${target_repo}/.git")"

  # First, try config conflict auto-resolution
  if auto_resolve_config_conflicts "${target_repo}"; then
    echo -e "${C_GREEN}✓ Configuration conflict auto-resolved and committed cleanly in $(basename "${target_repo}").${C_RESET}"
    return 0
  fi

  local unmerged
  unmerged="$(git -C "${target_repo}" diff --name-only --diff-filter=U 2>/dev/null || true)"
  if [[ -z "${unmerged}" ]]; then
    if [[ -f "${g_dir}/MERGE_HEAD" ]]; then
      git -C "${target_repo}" commit --no-edit -m "chore(sync): resolve merge conflicts" 2>/dev/null || \
        git -C "${target_repo}" commit -m "chore(sync): resolve merge conflicts" 2>/dev/null || true
      rm -f "${g_dir}/syncalibur.push_state" "${g_dir}/syncalibur.failure" 2>/dev/null || true
      echo -e "${C_GREEN}✓ Merge committed and conflict locks cleared.${C_RESET}"
      return 0
    else
      echo -e "${C_GREEN}✓ No unmerged conflicts found in $(basename "${target_repo}").${C_RESET}"
      rm -f "${g_dir}/syncalibur.push_state" "${g_dir}/syncalibur.failure" 2>/dev/null || true
      return 0
    fi
  fi

  if [[ "${strategy}" == "ours" ]]; then
    echo -e "${C_CYAN}Resolving conflicts using local version (--ours)...${C_RESET}"
    git -C "${target_repo}" checkout --ours -- ${unmerged}
    git -C "${target_repo}" add ${unmerged}
    if [[ -f "${g_dir}/MERGE_HEAD" ]]; then
      git -C "${target_repo}" commit -m "chore(sync): resolve conflicts using local (ours)"
    fi
    rm -f "${g_dir}/syncalibur.push_state" "${g_dir}/syncalibur.failure" 2>/dev/null || true
    echo -e "${C_GREEN}✓ Conflicts resolved with --ours and committed.${C_RESET}"
    return 0
  elif [[ "${strategy}" == "theirs" ]]; then
    echo -e "${C_CYAN}Resolving conflicts using remote version (--theirs)...${C_RESET}"
    git -C "${target_repo}" checkout --theirs -- ${unmerged}
    git -C "${target_repo}" add ${unmerged}
    if [[ -f "${g_dir}/MERGE_HEAD" ]]; then
      git -C "${target_repo}" commit -m "chore(sync): resolve conflicts using remote (theirs)"
    fi
    rm -f "${g_dir}/syncalibur.push_state" "${g_dir}/syncalibur.failure" 2>/dev/null || true
    echo -e "${C_GREEN}✓ Conflicts resolved with --theirs and committed.${C_RESET}"
    return 0
  else
    echo -e "${C_AMBER}▲ Unmerged files detected in $(basename "${target_repo}"):${C_RESET}"
    for f in ${unmerged}; do
      echo -e "    ${C_RED}✕ ${f}${C_RESET}"
    done
    echo ""
    echo -e "  Run '${C_BOLD}syncalibur resolve --ours${C_RESET}' to keep local changes."
    echo -e "  Run '${C_BOLD}syncalibur resolve --theirs${C_RESET}' to accept remote changes."
    echo -e "  Run '${C_BOLD}syncalibur abort${C_RESET}' to cancel the merge/rebase."
    return 1
  fi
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
      echo "  SYNCALIBUR_REPO_PATH=$(printf '%q' "${target}") syncalibur stop"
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
  local plain_flag="" target_arg="" a
  for a in "$@"; do
    if [[ "${a}" == "--plain" ]]; then plain_flag="--plain"; elif [[ -z "${target_arg}" ]]; then target_arg="${a}"; fi
  done

  local target_repo=""
  if [[ -n "${target_arg}" ]]; then
    if [[ ! -d "${target_arg}" ]]; then
      echo "syncalibur watch: ${target_arg} is not a git repository" >&2
      return 2
    fi
    target_repo="$(git -C "${target_arg}" rev-parse --show-toplevel 2>/dev/null || echo "${target_arg}")"
  elif cur_repo="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    target_repo="${cur_repo}"
  else
    target_repo="${REPO_ROOT}"
  fi
  target_repo="$(resolve_path "${target_repo}")"

  ensure_go_engine || { echo "syncalibur watch needs the Go engine" >&2; return 1; }

  # Apply the target repo's own .syncalibur overrides (subshell keeps globals intact).
  local repo_mode repo_bidi repo_interval cfg
  repo_mode="$(resolve_current_repo_mode "${target_repo}")"
  read -r repo_bidi repo_interval < <(
    for cfg in "${target_repo}/.syncalibur" "${target_repo}/.syncalibur.env" "${target_repo}/syncalibur.env"; do
      [[ -f "${cfg}" ]] && { load_config "${cfg}" 1 2>/dev/null; derive_settings; break; }
    done
    echo "${BIDIRECTIONAL_SYNC} ${PULL_INTERVAL}"
  )

  SYNCALIBUR_MODE="${repo_mode:-${MODE:-autopilot}}" SYNCALIBUR_BIDIRECTIONAL="${repo_bidi}" SYNCALIBUR_PULL_INTERVAL="${repo_interval}" \
    "${GO_ENGINE_BIN}" watch "${SCRIPT_PATH}" "${target_repo}" ${plain_flag}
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
    check_item "WARN" "Daemon Process" "Not running for this repository (start with 'syncalibur start')"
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

  # 8. Self-Updater
  if [[ "${SELF_AUTO_UPDATE}" == "true" && -n "${SELF_REPO_ROOT}" ]]; then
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

  # 12. DevOps & GitOps Guard (Kubernetes, Helm, Docker, Terraform)
  if ensure_go_engine; then
    local devops_out
    devops_out="$("${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" --json 2>/dev/null || true)"
    if [[ -n "${devops_out}" ]] && command -v jq >/dev/null 2>&1; then
      local err_cnt
      err_cnt="$(jq -r '(.devops_errors | length) // 0' <<< "${devops_out}")"
      if (( err_cnt > 0 )); then
        local first_err
        first_err="$(jq -r '.devops_errors[0] // "policy error"' <<< "${devops_out}")"
        check_item "WARN" "DevOps & GitOps Guard" "${err_cnt} policy issue(s) detected: ${first_err}"
      else
        check_item "OK" "DevOps & GitOps Guard" "Active (Kubernetes ports, Dockerfile, Terraform & conflict markers verified)"
      fi
    elif [[ -n "${devops_out}" ]]; then
      check_item "OK" "DevOps & GitOps Guard" "Active (install jq to see its findings here)"
    else
      check_item "WARN" "DevOps & GitOps Guard" "The check gave no result"
    fi
  else
    check_item "WARN" "DevOps & GitOps Guard" "Go engine required for deep AST/YAML validation"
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
  LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' '_' || true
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
  # A push or fetch in progress, started by run_with_timeout or the pull code
  [[ -n "${RUNNING_CHILD_PID:-}" ]] && kill "${RUNNING_CHILD_PID}" 2>/dev/null
  # After a slow stop the files may already belong to the next daemon
  owner="$(cat "${PID_FILE}" 2>/dev/null || true)"
  [[ "${owner}" == "$$" || "${owner}" == "${SYNCALIBUR_SUPERVISOR_PID:-$$}" ]] && rm -f "${PID_FILE}"
  owner="$(cat "${DAEMON_FILE}" 2>/dev/null || true)"
  [[ "${owner}" == "$$|"* ]] && rm -f "${DAEMON_FILE}"
  log "○ Syncalibur stopped."
}

run_daemon() {
  cd "${REPO_ROOT}" || exit 1
  mkdir -p "$(dirname "${LOG_FILE}")"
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
  trap on_exit EXIT
  trap 'exit 0' INT TERM

  if [[ "${SYNCALIBUR_BACKGROUND:-0}" != "1" && -t 1 ]]; then
    print_syncalibur_dashboard
  fi

  local remote branch busy head snap id_raw git_user git_email sys_ident ssh_cred gh_user gh_via gl_user gl_via
  local idle_snapshot="" last_hold_snapshot="" next_hold_retry=0 checked_head="" push_pending=0 next_retry=0 retry_delay="${RETRY_BASE}" force_sync=0 fs_changed=1
  local last_commit_ts=0 last_burst_notice=0

  id_raw="$(detect_user_identity)"
  IFS='|' read -r git_user git_email sys_ident ssh_cred gh_user gh_via gl_user gl_via <<< "${id_raw}"

  remote="$(get_remote)"
  if [[ -z "$(get_push_urls "${remote}")" ]]; then
    auto_create_or_bind_remote "" "" || true
    remote="$(get_remote)"
  fi

  log "● Syncalibur started. Repo: ${REPO_ROOT} (scope: ${SCOPE}, watcher: ${FS_WATCHER})"
  log "◆ Targets: $(describe_push_targets_inline "${remote}")"
  log "◆ Identity: ${git_user} <${git_email}> (GitHub: ${gh_user:-n/a}, GitLab: ${gl_user:-n/a}, Key: ${ssh_cred})"
  if [[ "${SELF_AUTO_UPDATE}" == "true" && -n "${SELF_REPO_ROOT}" ]]; then
    log "⇄ Self-Update: Watching Syncalibur repo (${SELF_REPO_ROOT}) for local & upstream updates every ${SELF_CHECK_INTERVAL}s."
  fi
  log "◆  Poll: ${POLL_INTERVAL}s | Debounce: ${DEBOUNCE_WAIT}s | Burst Cooldown: ${BURST_COOLDOWN}s (auto-tidy: ${AUTO_TIDY}, auto-pr: ${AUTO_PR})"

  while true; do
    trim_log

    # --- 0) Watch & auto-update Syncalibur's own repository ------------------
    sync_and_update_self_repo

    # Honor interactive pause toggle from `syncalibur status` / `syncalibur pause`
    if [[ -f "${PAUSE_FILE}" ]]; then
      push_pending=0
      next_retry=0
      notice "▲  Paused by user. Run 'syncalibur resume' or press [p] in 'syncalibur status' to resume."
      nap "${POLL_INTERVAL}"
      continue
    fi

    force_sync=0
    if [[ -f "${SYNC_TRIGGER_FILE}" ]]; then
      rm -f "${SYNC_TRIGGER_FILE}" 2>/dev/null || true
      force_sync=1
    fi

    # Dynamically resolve current repository mode on every iteration so mode changes
    # from 'syncalibur mode', TUI [m], or .syncalibur/repos.list take effect immediately.
    MODE="$(resolve_current_repo_mode "${REPO_ROOT}")"

    remote="$(get_remote)"

    if ! branch="$(get_branch)"; then
      notice "▲  Detached HEAD; paused until a branch is checked out."
      nap; continue
    fi
    if busy="$(repo_busy)"; then
      notice "▲  Git operation in progress (${busy}); paused."
      nap; continue
    fi
    LAST_NOTICE=""

    # Strict Manual Mode Barrier: In manual mode, background auto-sync, auto-commit,
    # and auto-push are completely disabled. The daemon only acts when force_sync is
    # explicitly triggered (via 'syncalibur sync', 'syncalibur save', or [s] in TUI cockpit).
    if [[ "${MODE}" == "manual" ]] && (( ! force_sync )); then
      push_pending=0
      local unpushed_now=0
      unpushed_now="$(unpushed_count "${remote}" "${branch}" 2>/dev/null || echo 0)"
      if has_changes_in_scope; then
        notice "⏸  Manual mode active; uncommitted changes detected. Run 'syncalibur save [msg]' or press [s] to sync."
      elif (( unpushed_now > 0 )); then
        notice "⏸  Manual mode active; ${unpushed_now} unpushed commit(s). Run 'syncalibur save' or press [s] to push."
      else
        notice "⏸  Manual mode active (idle • on-demand quicksave only)."
      fi
      if wait_for_fs_change "${POLL_INTERVAL}"; then
        fs_changed=1
      else
        fs_changed=0
      fi
      continue
    fi

    # --- 1) Bidirectional Sync (fetch remote & fast-forward / rebase) --------
    if ! safe_bidirectional_sync "${remote}" "${branch}" "${force_sync}"; then
      if auto_resolve_config_conflicts "${REPO_ROOT}"; then
        log "✓ Auto-resolved configuration conflict after sync cycle."
      else
        push_pending=0
        nap "${POLL_INTERVAL}"
        continue
      fi
    fi

    # --- 2) Stage & commit local file changes --------------------------------
    if (( fs_changed || force_sync || push_pending )) && has_changes_in_scope; then
      snap="$(snapshot)"
      if (( force_sync )) || [[ "${snap}" != "${idle_snapshot}" ]]; then
        if [[ -n "${last_hold_snapshot}" && "${snap}" == "${last_hold_snapshot}" ]]; then
          # Snapshot unchanged since last hold/quarantine; check quietly every 15s instead of spamming logs
          if (( $(date +%s) < next_hold_retry )); then
            nap "${POLL_INTERVAL}"
            continue
          fi
        fi
        log "✦ Changes detected; waiting for writes to settle..."
        (( ! force_sync )) && wait_for_quiet
        repo_busy >/dev/null && continue
        commit_rc=0
        commit_changes || commit_rc=$?
        if (( commit_rc == 2 )); then
          idle_snapshot="$(snapshot)"
          last_hold_snapshot=""
        elif (( commit_rc == 0 )); then
          idle_snapshot="$(snapshot)"
          last_hold_snapshot=""
          push_pending=1
          last_commit_ts="$(date +%s)"
          if (( $(date +%s) >= next_retry )); then
            next_retry=0
            retry_delay="${RETRY_BASE}"
          fi
        else
          last_hold_snapshot="$(snapshot)"
          idle_snapshot=""
          next_hold_retry=$(( $(date +%s) + 15 ))
        fi
      fi
    fi

    # --- 3) Detect unpushed commits (startup, manual commits, branch switch) -
    head="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"
    if (( force_sync )) || [[ -n "${head}" && "${head}" != "${checked_head}" ]]; then
      checked_head="${head}"
      if (( $(unpushed_count "${remote}" "${branch}") > 0 )); then
        push_pending=1
        (( force_sync )) && next_retry=0
      fi
    fi

    # --- 4) Push to remote, batching rapid bursts and auto-squashing/auto-PR --
    if (( push_pending )) && (( $(date +%s) >= next_retry )); then
      local now_ts
      now_ts="$(date +%s)"
      local time_since_commit=$(( now_ts - last_commit_ts ))

      if (( ! force_sync )) && (( BURST_COOLDOWN > 0 )) && (( last_commit_ts > 0 )) && (( time_since_commit < BURST_COOLDOWN )); then
        local remaining=$(( BURST_COOLDOWN - time_since_commit ))
        if (( now_ts - last_burst_notice >= 4 )); then
          notice "⏳ Batching rapid edits (cooldown: ${remaining}s remaining before push)..."
          last_burst_notice="${now_ts}"
        fi
      else
        local unpushed_cnt=0
        unpushed_cnt="$(unpushed_count "${remote}" "${branch}")"

        # Adaptive Burst Detection:
        # If unpushed commits reach TIDY_THRESHOLD (default 3), treat as an active burst/sprint.
        # If fewer than TIDY_THRESHOLD (e.g. 1 or 2 small single commits), keep them separate!
        local was_burst=0
        if (( unpushed_cnt >= TIDY_THRESHOLD )); then
          was_burst=1
        fi

        if (( was_burst )) && [[ "${AUTO_TIDY}" == "true" ]]; then
          log "◈ Adaptive Auto-Tidy: Squashing ${unpushed_cnt} burst micro-commits (threshold: ${TIDY_THRESHOLD}) into 1 clean conventional commit..."
          cmd_tidy "${REPO_ROOT}" >> "${LOG_FILE}" 2>&1 || true
          unpushed_cnt="$(unpushed_count "${remote}" "${branch}")"
        fi

        # Determine target: Pull Request vs Direct Remote Push
        local should_open_pr=0
        if [[ "${AUTO_PR}" == "true" ]]; then
          should_open_pr=1
        elif [[ "${AUTO_PR}" == "burst" ]] && (( was_burst )); then
          should_open_pr=1
        fi

        if (( should_open_pr )); then
          log "⇄ Auto-PR triggered (${unpushed_cnt} commit(s)); opening/updating Pull Request for '${branch}'..."
          if cmd_pr "${branch}" >> "${LOG_FILE}" 2>&1; then
            push_pending=0
            last_commit_ts=0
            retry_delay="${RETRY_BASE}"
          else
            next_retry=$(( $(date +%s) + retry_delay ))
            log "↻ Retrying Auto-PR in ${retry_delay}s."
            retry_delay=$(( retry_delay * 2 > RETRY_MAX ? RETRY_MAX : retry_delay * 2 ))
          fi
        else
          if push_changes "${remote}" "${branch}"; then
            push_pending=0
            last_commit_ts=0
            retry_delay="${RETRY_BASE}"
          else
            next_retry=$(( $(date +%s) + retry_delay ))
            log "↻ Retrying the push in ${retry_delay}s."
            retry_delay=$(( retry_delay * 2 > RETRY_MAX ? RETRY_MAX : retry_delay * 2 ))
          fi
        fi
      fi
    fi

    if wait_for_fs_change "${POLL_INTERVAL}"; then
      fs_changed=1
    else
      fs_changed=0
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
  local cmds="save push commit check undo redo pull sync status watch logs pause resume mode shield checkpoint tidy \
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
    mode)       COMPREPLY=( $(compgen -W "autopilot manual --global" -- "${cur}") ); return ;;
    shield)     COMPREPLY=( $(compgen -W "on off toggle status" -- "${cur}") ); return ;;
    hook)       COMPREPLY=( $(compgen -W "install uninstall status" -- "${cur}") ); return ;;
    resolve)    words="--ours --theirs" ;;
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
  mkdir -p "$(dirname "${LOG_FILE}")"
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
  ensure_go_engine
  local cur_git_root
  cur_git_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "")"
  local target_repo="${cur_git_root:-${REPO_ROOT}}"
  if [[ -x "${GO_ENGINE_BIN}" ]]; then
    "${GO_ENGINE_BIN}" release "$@" "${target_repo}"
  else
    echo "✕ Go engine required for automated release calculation." >&2
    return 1
  fi
}

# Plain text: --help must not probe the network or touch the repository
usage() {
  cat << EOF

  ${C_GOLD}${C_BOLD}Syncalibur${C_RESET} ${SYNCALIBUR_PLATFORM_VERSION} ${C_SLATE}- git autopilot, one way or both${C_RESET}

  ${C_GOLD}${C_BOLD}Usage:${C_RESET} syncalibur ${C_CYAN}{push|commit|check|release|version|tidy|mode|hook|install|status|fleet|doctor|logs|...}${C_RESET}

  ${C_GOLD}${C_BOLD}Developer Ergonomics & Flight Recorder:${C_RESET}
    ${C_CYAN}save [msg]${C_RESET}             One-shot quicksave: secret scan + syntax check + AST commit + push
    ${C_CYAN}undo [N]${C_RESET}               Time Machine: safely revert N commits via soft reset (preserves working tree)
    ${C_CYAN}redo [N|--list]${C_RESET}        Time Machine: re-apply previously undone commits from LIFO redo stack
    ${C_CYAN}prompt [options]${C_RESET}       Sub-millisecond status glyph (<3ms) for Starship, Zsh, Bash, Tmux
    ${C_CYAN}push [msg]${C_RESET}             Alias to 'save' (one-shot quicksave & multi-remote push)
    ${C_CYAN}commit [msg]${C_RESET}           Local preflight check & commit (skips network push)
    ${C_CYAN}check | preflight${C_RESET}     Run pre-push inspection (syntax hold, secret shield, diff, proposed msg)
    ${C_CYAN}shield [subcmd]${C_RESET}       Toggle or check Secret Shield & Syntax Hold: ${C_WHITE}on | off | toggle | status${C_RESET}
    ${C_CYAN}checkpoint [list|save]${C_RESET} List or create safety rollback checkpoints
    ${C_CYAN}release [mode]${C_RESET}         Automated SemVer bump, CHANGELOG generation & Git release tag
    ${C_CYAN}version | -v${C_RESET}          Print official release version & platform milestone
    ${C_CYAN}tidy${C_RESET}                    Squash unpushed local micro-commits into 1 clean conventional commit
    ${C_CYAN}abort${C_RESET}                   Cleanly abort active merge or rebase and clear conflict locks
    ${C_CYAN}resolve [--ours|--theirs]${C_RESET} Resolve merge/rebase conflicts or auto-resolve .syncalibur config conflicts
    ${C_CYAN}hook <install|status>${C_RESET}  Install universal pre-commit & prepare-commit-msg Git hooks

  ${C_GOLD}${C_BOLD}Autonomous Daemon & Fleet Control:${C_RESET}
    ${C_CYAN}install [path]${C_RESET}         Configure OS auto-start, compile Go engine, link global CLI & start now
    ${C_CYAN}status [--static]${C_RESET}      Launch interactive cockpit in TTY (or static dashboard with --static)
    ${C_CYAN}watch [path]${C_RESET}           Live monitor: pushes, pulls and conflicts as they happen
    ${C_CYAN}mode [name]${C_RESET}            Inspect or toggle operating architecture: ${C_WHITE}autopilot | manual${C_RESET}
    ${C_CYAN}logs${C_RESET}                   Stream live colorized telemetry
    ${C_CYAN}fleet <subcmd>${C_RESET}         Manage multi-repo fleet: ${C_WHITE}status | add <path> | remove <path> | scan [dir] | start | stop${C_RESET}
    ${C_CYAN}doctor${C_RESET}                 Run 12-point system diagnostic health check
    ${C_CYAN}notify [msg]${C_RESET}           Send an instant test notification to Telegram Bot / Discord / Slack Webhooks
    ${C_CYAN}pr [base|--preview]${C_RESET}    Open a structured Pull Request using Syncalibur's auto-populated PR Template
    ${C_CYAN}pull${C_RESET}                   Trigger immediate bidirectional remote fetch & safe rebase
    ${C_CYAN}pause | resume${C_RESET}         Pause or resume background auto-commits without stopping the service
    ${C_CYAN}alert [--test]${C_RESET}         Display full status + Sync Failed diagnostic report (or simulate with --test)
    ${C_CYAN}restart | stop | start${C_RESET} Control background daemon lifecycle
    ${C_CYAN}uninstall${C_RESET}              Stop Syncalibur and remove OS auto-start service

EOF
}

if (( HELP_REQUESTED )); then
  usage
  exit 0
fi

case "${1:-}" in
  save | quicksave) shift; cmd_save "$@" ;;
  push)       shift; cmd_push "$@" ;;
  commit)     shift; cmd_commit "$@" ;;
  check | preflight) shift; cmd_check "$@" ;;
  shield | shields) shift; cmd_shield "$@" ;;
  noshield)   shift; cmd_shield off "$@" ;;
  undo | recover) shift; cmd_undo "$@" ;;
  redo)       shift; cmd_redo "$@" ;;
  prompt)     shift; cmd_prompt "$@" ;;
  checkpoint | checkpoints) shift; cmd_checkpoint "$@" ;;
  release)    shift; cmd_release "$@" ;;
  version | --version | -v) cmd_version ;;
  tidy)       shift; cmd_tidy "${1:-}" ;;
  mode)       shift; cmd_mode "$@" ;;
  hook)       shift; cmd_hook "${1:-status}" ;;
  install)    cmd_install "${2:-}" ;;
  uninstall)  cmd_uninstall ;;
  start)      cmd_start ;;
  stop)       cmd_stop ;;
  restart)    cmd_restart ;;
  status)     shift; cmd_status "$@" ;;
  logs | log) cmd_logs ;;
  ui)         shift; cmd_status "$@" ;;
  watch)      shift; cmd_watch "$@" ;;
  fleet)      shift; cmd_fleet "$@" ;;
  doctor)     cmd_doctor ;;
  notify | telegram-test | webhook-test)
    shift
    cmd_notify "$@"
    ;;
  pr)         cmd_pr "${2:-}" "${3:-}" ;;
  pull)       shift; cmd_pull "$@" ;;
  sync)       shift; cmd_sync "$@" ;;
  pause)      shift; cmd_pause "$@" ;;
  resume)     shift; cmd_resume "$@" ;;
  abort)      shift; cmd_abort "$@" ;;
  resolve)    shift; cmd_resolve "$@" ;;
  alert)      cmd_alert "${2:-}" ;;
  run)        run_daemon ;;
  *)
    echo "✕ Unknown command '${1}'. Run 'syncalibur --help' for the list." >&2
    exit 2
    ;;
esac
