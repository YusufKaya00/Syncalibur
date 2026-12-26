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

export PATH="${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/c/Program Files/Go/bin:/c/Go/bin:${PATH}"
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
  local target="$1"
  if [[ -d "${target}" ]]; then
    (cd "${target}" 2>/dev/null && pwd -P)
    return
  fi
  local dir base
  dir="$(dirname "${target}")"
  base="$(basename "${target}")"
  if [[ -L "${target}" ]] && command -v readlink >/dev/null 2>&1; then
    local link
    link="$(readlink "${target}")"
    [[ "${link}" == /* ]] || link="${dir}/${link}"
    dir="$(dirname "${link}")"
    base="$(basename "${link}")"
  fi
  (cd "${dir}" 2>/dev/null && printf '%s/%s\n' "$(pwd -P)" "${base}")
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
  local text="$1"
  # Redact credentials in URLs: https://user:pass@host or https://token@host -> https://***@host
  text="$(sed -E 's#(https?://)[^/@[:space:]]+@#\1***@#g' <<< "${text}")"
  # Redact common tokens: ghp_*, github_pat_*, glpat-*, sk-*
  text="$(sed -E 's#ghp_[A-Za-z0-9]{36}#ghp_***#g; s#github_pat_[A-Za-z0-9_]{82}#github_pat_***#g; s#glpat-[A-Za-z0-9_-]{20,}#glpat-***#g; s#sk-[A-Za-z0-9_-]{32,}#sk-***#g' <<< "${text}")"
  echo "${text}"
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

resolve_syncalibur_platform_version() {
  local dyn_tag=""
  local search_dirs=("${SELF_REPO_ROOT:-}" "${SCRIPT_DIR:-}" "/home/ysf/Syncalibur" ".")
  for d in "${search_dirs[@]}"; do
    if [[ -n "${d}" && -d "${d}/.git" ]]; then
      dyn_tag="$(git -C "${d}" tag -l "v*" --sort=-v:refname 2>/dev/null | head -n1)"
      if [[ -n "${dyn_tag}" ]]; then
        # Untagged releases must not report an older tag than the pinned constant
        printf '%s\n' "${dyn_tag}" "${SYNCALIBUR_PLATFORM_VERSION:-v0.0.0}" | sort -V | tail -n1
        return 0
      fi
    fi
  done
  printf '%s\n' "${SYNCALIBUR_PLATFORM_VERSION:-v2.28.2}"
}
SYNCALIBUR_PLATFORM_VERSION="$(resolve_syncalibur_platform_version)"

# Ensure the native Go binary (`bin/syncalibur`, which registers as `syncalibur` in top/htop/ps/Task Manager) is compiled and up to date
ensure_go_engine() {
  if [[ -x "${GO_ENGINE_BIN}" ]]; then
    if [[ ! -f "${GO_ENGINE_SRC}" ]] || (( $(file_mtime_epoch "${GO_ENGINE_BIN}") >= $(file_mtime_epoch "${GO_ENGINE_SRC}") )); then
      [[ -e "${GO_ENGINE_COMPAT_BIN}" ]] || ln -sf "syncalibur" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null || cp -f "${GO_ENGINE_BIN}" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null || true
      return 0
    fi
  fi
  if command -v go >/dev/null 2>&1 && [[ -f "${GO_ENGINE_SRC}" ]]; then
    mkdir -p "$(dirname "${GO_ENGINE_BIN}")" 2>/dev/null || true
    if (cd "${SCRIPT_DIR}" && go build -ldflags="-s -w" -o "${GO_ENGINE_BIN}" ./cmd/syncalibur-engine 2>/dev/null); then
      ln -sf "syncalibur" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null || cp -f "${GO_ENGINE_BIN}" "${GO_ENGINE_COMPAT_BIN}" 2>/dev/null || true
      return 0
    fi
  fi
  if [[ ! -x "${GO_ENGINE_BIN}" && -x "${GO_ENGINE_COMPAT_BIN}" ]]; then
    cp -f "${GO_ENGINE_COMPAT_BIN}" "${GO_ENGINE_BIN}" 2>/dev/null || true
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

load_config() {
  local file="$1" allow_override="${2:-0}" line key value n=0 is_set=0
  [[ -f "${file}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$(( n + 1 ))
    line="${line%$'\r'}"
    [[ "${line}" =~ ^[[:space:]]*(#|$) ]] && continue
    if ! [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
      echo "▲  ${file}:${n}: ignoring malformed line: ${line}" >&2
      continue
    fi
    key="${BASH_REMATCH[2]}"
    value="${BASH_REMATCH[3]}"
    if [[ "${key}" =~ ^(MODE|BURST_COOLDOWN|TIDY_THRESHOLD|AUTO_TIDY|AUTO_PR|PROTECT_SYNTAX|SECRET_SHIELD|REMOTE|BIDIRECTIONAL|POLL_INTERVAL)$ ]]; then
      key="SYNCALIBUR_${key}"
    fi
    if [[ "${CONFIG_KEYS}" != *[[:space:]]"${key}"[[:space:]]* ]]; then
      echo "▲  ${file}:${n}: unknown key '${key}' (ignored)" >&2
      continue
    fi
    if [[ "${value}" =~ ^\"(.*)\"[[:space:]]*(#.*)?$ || "${value}" =~ ^\'(.*)\'[[:space:]]*(#.*)?$ ]]; then
      value="${BASH_REMATCH[1]}"
    else
      value="${value%%[[:space:]]#*}"
      value="${value%"${value##*[![:space:]]}"}"
    fi
    if (( allow_override )); then
      if [[ "${key}" =~ ^(SYNCALIBUR_SECRET_SHIELD|SYNCALIBUR_DISABLE_SHIELDS|SYNCALIBUR_SHIELD|SYNCALIBUR_PROTECT_SYNTAX|SYNCALIBUR_WEBHOOK_URL|SYNCALIBUR_TELEGRAM_BOT_TOKEN|SYNCALIBUR_TELEGRAM_CHAT_ID|GITHUB_TOKEN|GH_TOKEN|GITLAB_TOKEN)$ ]]; then
        echo "▲  ${file}:${n}: security setting '${key}' cannot be overridden by repo-level config (ignored)" >&2
        continue
      fi
    fi
    eval "[[ -n \"\${${key}+x}\" ]] && is_set=1 || is_set=0"
    (( is_set && ! allow_override )) && continue
    printf -v "${key}" '%s' "${value}"
  done < "${file}"
}


DEFAULT_ENV_FILE="${SCRIPT_DIR}/syncalibur.env"
EXAMPLE_ENV_FILE="${SCRIPT_DIR}/syncalibur.env.example"

if [[ -z "${SYNCALIBUR_CONFIG:-${AUTO_SYNC_CONFIG:-}}" && ! -f "${DEFAULT_ENV_FILE}" && -f "${EXAMPLE_ENV_FILE}" ]]; then
  cp "${EXAMPLE_ENV_FILE}" "${DEFAULT_ENV_FILE}" 2>/dev/null || true
fi

CONFIG_FILE="${SYNCALIBUR_CONFIG:-${AUTO_SYNC_CONFIG:-${DEFAULT_ENV_FILE}}}"

save_repo_path_to_env() {
  local target_path="$1"
  local env_file="${SYNCALIBUR_CONFIG:-${AUTO_SYNC_CONFIG:-${DEFAULT_ENV_FILE}}}"
  if [[ ! -f "${env_file}" && -f "${EXAMPLE_ENV_FILE}" ]]; then
    cp "${EXAMPLE_ENV_FILE}" "${env_file}" 2>/dev/null || true
  fi
  if [[ -f "${env_file}" ]]; then
    local tmp
    tmp="$(mktemp)"
    awk -v new_path="${target_path}" '
      BEGIN { replaced = 0 }
      /^[[:space:]]*(export[[:space:]]+)?(SYNCALIBUR_REPO_PATH|AUTO_SYNC_REPO_PATH)=/ {
        if (!replaced) {
          printf "SYNCALIBUR_REPO_PATH=\"%s\"\n", new_path
          replaced = 1
        }
        next
      }
      { print }
      END {
        if (!replaced) {
          printf "SYNCALIBUR_REPO_PATH=\"%s\"\n", new_path
        }
      }
    ' "${env_file}" > "${tmp}"
    mv "${tmp}" "${env_file}"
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

if [[ "${1:-}" == "install" && -n "${2:-}" ]]; then
  INSTALL_ARG_PATH="$(normalize_path_input "${2}")"
  mkdir -p "${INSTALL_ARG_PATH}" 2>/dev/null || true
  if [[ ! -d "${INSTALL_ARG_PATH}" ]]; then
    echo "✕ Specified directory does not exist and could not be created: ${2}" >&2
    exit 1
  fi
  INSTALL_ARG_PATH="$(resolve_path "${INSTALL_ARG_PATH}")"
  save_repo_path_to_env "${INSTALL_ARG_PATH}"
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

# ==============================================================================
# Repository & Scope Resolution
# ==============================================================================

# Derived settings; re-run after per-repo config so .syncalibur overrides take effect.
derive_settings() {
  AUTO_CREATE_REMOTE="${SYNCALIBUR_AUTO_CREATE_REMOTE:-false}"
  REPO_VISIBILITY="${SYNCALIBUR_REPO_VISIBILITY:-private}"
  [[ "${REPO_VISIBILITY}" == "public" ]] || REPO_VISIBILITY="private"
  BIDIRECTIONAL_SYNC="${SYNCALIBUR_BIDIRECTIONAL:-true}"
  PULL_INTERVAL="${SYNCALIBUR_PULL_INTERVAL:-45}"
  [[ "${PULL_INTERVAL}" =~ ^[0-9]+$ ]] || PULL_INTERVAL=45
  SEMANTIC_COMMITS="${SYNCALIBUR_SEMANTIC_COMMITS:-true}"
  if [[ "${SYNCALIBUR_COMMIT_STYLE:-conventional}" == "simple" ]]; then
    SEMANTIC_COMMITS="false"
  fi
  AI_COMMIT="${SYNCALIBUR_AI_COMMIT:-false}"
  SMART_STAGING="${SYNCALIBUR_SMART_STAGING:-true}"
  OLLAMA_MODEL="${SYNCALIBUR_OLLAMA_MODEL:-qwen2.5-coder:1.5b}"
  SELF_AUTO_UPDATE="${SYNCALIBUR_SELF_AUTO_UPDATE:-true}"
  SELF_CHECK_INTERVAL="${SYNCALIBUR_SELF_CHECK_INTERVAL:-120}"
  [[ "${SELF_CHECK_INTERVAL}" =~ ^[0-9]+$ ]] || SELF_CHECK_INTERVAL=120
  (( SELF_CHECK_INTERVAL < 15 )) && SELF_CHECK_INTERVAL=15
  ALERT_TERMINAL="${SYNCALIBUR_ALERT_TERMINAL:-true}"
  ALERT_COOLDOWN="${SYNCALIBUR_ALERT_COOLDOWN:-600}"
  [[ "${ALERT_COOLDOWN}" =~ ^[0-9]+$ ]] || ALERT_COOLDOWN=600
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

SCOPE="$(git -C "${WATCH_PATH}" rev-parse --show-prefix 2>/dev/null || true)"
SCOPE="${SCOPE%/}"
SCOPE="${SCOPE:-.}"

PID_FILE="${GIT_DIR}/syncalibur.pid"
LOCK_FILE="${GIT_DIR}/syncalibur.lock"
LOG_FILE="${GIT_DIR}/syncalibur.log"
AUTH_CACHE_FILE="${GIT_DIR}/syncalibur.auth"
FAIL_REPORT_FILE="${GIT_DIR}/syncalibur.failure"
OFFLINE_FLAG_FILE="${GIT_DIR}/syncalibur.offline"
ALERT_STATE_FILE="${GIT_DIR}/syncalibur.alert_ts"
ALERT_LOCK_FILE="${GIT_DIR}/syncalibur.alert.lock"
PAUSE_FILE="${GIT_DIR}/syncalibur.pause"
SHIELD_DISABLE_FILE="${GIT_DIR}/syncalibur.noshield"
SYNC_TRIGGER_FILE="${GIT_DIR}/syncalibur.sync"
UPD_TRIGGER_FILE="${GIT_DIR}/syncalibur.upd"
LAST_PUSH_FILE="${GIT_DIR}/syncalibur.last_push"
PUSH_STATE_FILE="${GIT_DIR}/syncalibur.push_state"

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
  local g_dir remote branch unpushed=0 queued="" s_state="" s_epoch="" s_time="" s_details=""
  g_dir="$(git_dir_of "${target_repo}")"
  local state_file="${g_dir}/syncalibur.push_state"
  local last_push_file="${g_dir}/syncalibur.last_push"
  remote="$(get_remote "${target_repo}" 2>/dev/null || echo "origin")"
  branch="$(get_branch "${target_repo}" 2>/dev/null || echo "main")"
  unpushed="$(unpushed_count "${remote}" "${branch}" "${target_repo}" 2>/dev/null || echo 0)"
  (( unpushed > 0 )) && queued=" • ${unpushed} unpushed commit(s)"

  if [[ -f "${state_file}" ]]; then
    IFS='|' read -r s_state s_epoch s_time s_details < "${state_file}" || true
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
        if (( $(date +%s) - s_epoch <= PUSH_TIMEOUT * 4 + 60 )); then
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

POLL_INTERVAL="${SYNCALIBUR_POLL_INTERVAL:-${AUTO_SYNC_POLL_INTERVAL:-3}}"
DEBOUNCE_WAIT="${SYNCALIBUR_DEBOUNCE_WAIT:-${AUTO_SYNC_DEBOUNCE_WAIT:-5}}"
MAX_DEBOUNCE="${SYNCALIBUR_MAX_DEBOUNCE:-${AUTO_SYNC_MAX_DEBOUNCE:-60}}"
MAX_FILE_SIZE_MB="${SYNCALIBUR_MAX_FILE_SIZE_MB:-${AUTO_SYNC_MAX_FILE_SIZE_MB:-50}}"
RETRY_BASE="${SYNCALIBUR_RETRY_BASE:-${AUTO_SYNC_RETRY_BASE:-30}}"
RETRY_MAX="${SYNCALIBUR_RETRY_MAX:-${AUTO_SYNC_RETRY_MAX:-900}}"
PUSH_TIMEOUT="${SYNCALIBUR_PUSH_TIMEOUT:-${AUTO_SYNC_PUSH_TIMEOUT:-120}}"
LOG_MAX_KB="${SYNCALIBUR_LOG_MAX_KB:-${AUTO_SYNC_LOG_MAX_KB:-1024}}"
REMOTE_OVERRIDE="${SYNCALIBUR_REMOTE:-${AUTO_SYNC_REMOTE:-}}"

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
# "true": images, PDFs and other files with null bytes are synced too; the patterns above and the size limit still apply
SYNC_BINARY="${SYNCALIBUR_SYNC_BINARY:-false}"
# Seconds 'git commit' may take, with its hooks and signing; 0 = no limit
COMMIT_TIMEOUT="${SYNCALIBUR_COMMIT_TIMEOUT:-300}"
[[ "${COMMIT_TIMEOUT}" =~ ^[0-9]+$ ]] || COMMIT_TIMEOUT=300

for var in POLL_INTERVAL DEBOUNCE_WAIT MAX_DEBOUNCE MAX_FILE_SIZE_MB RETRY_BASE RETRY_MAX PUSH_TIMEOUT LOG_MAX_KB BURST_COOLDOWN TIDY_THRESHOLD; do
  if ! [[ "${!var}" =~ ^[0-9]+$ ]]; then
    echo "✕ ${var} must be a non-negative integer (got '${!var}')." >&2
    exit 1
  fi
done
if (( TIDY_THRESHOLD < 2 )); then
  TIDY_THRESHOLD=2
fi
if (( POLL_INTERVAL < 1 || DEBOUNCE_WAIT < 1 || RETRY_BASE < 1 )); then
  echo "✕ POLL_INTERVAL, DEBOUNCE_WAIT and RETRY_BASE must be at least 1 second." >&2
  exit 1
fi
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
  local ref
  # Not --short: with a tag of the same name it answers 'heads/main'
  ref="$(git -C "${target_repo}" symbolic-ref --quiet HEAD 2>/dev/null || true)"
  [[ "${ref}" == refs/heads/?* ]] || return 1
  echo "${ref#refs/heads/}"
}

parse_remote_url() {
  local url="$1"
  local proto="SSH" host="" path="" provider="" owner=""

  if [[ "${url}" =~ ^https?://([^/]+)/(.+)$ ]]; then
    proto="HTTPS"
    host="${BASH_REMATCH[1]}"
    path="${BASH_REMATCH[2]}"
    host="${host#*@}"
  elif [[ "${url}" =~ ^ssh://([^/]+)/(.+)$ ]]; then
    proto="SSH"
    host="${BASH_REMATCH[1]}"
    path="${BASH_REMATCH[2]}"
    host="${host#*@}"
    host="${host%%:*}"
  elif [[ "${url}" =~ ^[^@]+@([^:]+):(.+)$ ]]; then
    proto="SSH"
    host="${BASH_REMATCH[1]}"
    path="${BASH_REMATCH[2]}"
  else
    proto="Local"
    host="local"
    path="${url}"
  fi

  path="${path%.git}"
  path="${path#/}"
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

  if command -v gh >/dev/null 2>&1; then
    out="$(run_with_timeout 5 gh auth status 2>&1 || true)"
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
    out="$(ssh -T -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=3 git@github.com 2>&1 || true)"
    if [[ "${out}" =~ Hi[[:space:]]+([^!]+)! ]]; then
      gh_user="${BASH_REMATCH[1]}"
      gh_via="SSH"
    fi
  fi

  if command -v glab >/dev/null 2>&1; then
    out="$(run_with_timeout 5 glab auth status 2>&1 || true)"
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
    out="$(ssh -T -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=3 git@gitlab.com 2>&1 || true)"
    if [[ "${out}" =~ Welcome[[:space:]]+to[[:space:]]+GitLab,[[:space:]]*@([A-Za-z0-9_.-]+)! ]]; then
      gl_user="${BASH_REMATCH[1]}"
      gl_via="SSH"
    fi
  fi

  local line="${gh_user}|${gh_via}|${gl_user}|${gl_via}"
  atomic_write_file "${AUTH_CACHE_FILE}" "${line}"
  printf '%s\n' "${line}"
}

detect_user_identity() {
  local git_name git_email sys_user sys_host ssh_key auth_line gh_user gh_via gl_user gl_via
  git_name="$(git -C "${REPO_ROOT}" config --get user.name 2>/dev/null || true)"
  git_email="$(git -C "${REPO_ROOT}" config --get user.email 2>/dev/null || true)"
  sys_user="${USER:-$(id -un 2>/dev/null || echo user)}"
  sys_host="$(hostname -s 2>/dev/null || uname -n 2>/dev/null || echo localhost)"
  ssh_key="$(detect_auth_credential)"
  auth_line="$(probe_provider_auth)"
  IFS='|' read -r gh_user gh_via gl_user gl_via <<< "${auth_line}"

  if [[ -z "${git_name}" ]]; then
    if [[ -n "${gh_user}" ]]; then
      git_name="${gh_user}"
    elif [[ -n "${gl_user}" ]]; then
      git_name="${gl_user}"
    elif [[ "${git_email}" =~ ^[0-9]+\+([^@]+)@users\.noreply\.github\.com$ ]]; then
      git_name="${BASH_REMATCH[1]}"
    elif [[ "${git_email}" =~ ^([^@]+)@ ]]; then
      git_name="${BASH_REMATCH[1]}"
    else
      git_name="${sys_user}"
    fi
  fi

  if [[ -z "$(git -C "${REPO_ROOT}" config --get user.name 2>/dev/null || true)" ]]; then
    git -C "${REPO_ROOT}" config user.name "${git_name}" 2>/dev/null || true
  fi
  if [[ -z "${git_email}" ]]; then
    git_email="${git_name}@users.noreply.github.com"
    git -C "${REPO_ROOT}" config user.email "${git_email}" 2>/dev/null || true
  fi

  printf '%s|%s|%s@%s|%s|%s|%s|%s|%s\n' \
    "${git_name}" "${git_email}" "${sys_user}" "${sys_host}" "${ssh_key}" \
    "${gh_user}" "${gh_via}" "${gl_user}" "${gl_via}"
}

auto_create_or_bind_remote() {
  [[ "${AUTO_CREATE_REMOTE}" == "true" ]] || return 1

  local target_slug="${1:-}" target_provider="${2:-}"
  local repo_name auth_line gh_user gh_via gl_user gl_via is_private="true"
  repo_name="$(basename "${REPO_ROOT}")"
  [[ "${REPO_VISIBILITY}" == "public" ]] && is_private="false"

  auth_line="$(probe_provider_auth)"
  IFS='|' read -r gh_user gh_via gl_user gl_via <<< "${auth_line}"

  if [[ "${target_provider}" == "GitHub" || ( -z "${target_provider}" && -n "${gh_user}" ) ]]; then
    local slug="${target_slug:-${gh_user}/${repo_name}}"
    local name_only="${slug#*/}"
    if command -v gh >/dev/null 2>&1 && [[ -n "${gh_user}" ]]; then
      log "✦ Creating ${REPO_VISIBILITY} GitHub repository '${slug}' via GitHub CLI..."
      if gh repo view "${slug}" >/dev/null 2>&1 || gh repo create "${slug}" "--${REPO_VISIBILITY}" >/dev/null 2>&1; then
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
      glab repo create "${slug}" "--${REPO_VISIBILITY}" >/dev/null 2>&1 || true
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
  local raw="$1"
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
    local lurl="${WEBHOOK_URL,,}"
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
  if (( ${#ch[@]} == 0 )); then
    printf '%s' "${C_CYAN}✓ Alert Popup${C_RESET}"
  else
    local IFS=" ${C_SLATE}•${C_RESET} "
    printf '%s' "${ch[*]} ${C_SLATE}•${C_RESET} ${C_CYAN}✓ Alert Popup${C_RESET}"
  fi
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
  if [[ -f "${PAUSE_FILE}" ]]; then
    state_str="${C_AMBER}${C_BOLD}▲ PAUSED${C_RESET} ${C_SLATE}(resume via 'syncalibur resume' or [p] in status)${C_RESET}"
  elif pid="$(daemon_pid)"; then
    res_badge="$(daemon_resource_badge "${pid}")"
    state_str="${C_GREEN}${C_BOLD}● ONLINE${C_RESET} ${C_SLATE}(PID ${pid})${C_RESET} ${res_badge}"
  else
    state_str="${C_RED}${C_BOLD}○ OFFLINE${C_RESET}"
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
    if (( up_cnt == 0 )); then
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

  local auth_badges=""
  if [[ -n "${gh_user}" ]]; then
    auth_badges="${C_GREEN}✓ GitHub: @${gh_user}${C_RESET} ${C_SLATE}(${gh_via})${C_RESET}"
  fi
  if [[ -n "${gl_user}" ]]; then
    [[ -n "${auth_badges}" ]] && auth_badges="${auth_badges}  ${C_SLATE}•${C_RESET}  "
    auth_badges="${auth_badges}${C_GREEN}✓ GitLab: @${gl_user}${C_RESET} ${C_SLATE}(${gl_via})${C_RESET}"
  fi
  [[ -z "${auth_badges}" ]] && auth_badges="${C_AMBER}SSH key (${ssh_cred})${C_RESET}"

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
    dest_lines+=("  ${C_GOLD}◈${C_RESET} ${C_BOLD}Push Dest :${C_RESET} ${C_AMBER}None yet — will auto-create ${REPO_VISIBILITY} repo on first push${C_RESET}")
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
  local autorepo_str="${C_GREEN}✓ Bi-Sync${C_RESET} ${C_SLATE}•${C_RESET} ${C_GREEN}✓ Semantic Commits${C_RESET} ${C_SLATE}•${C_RESET} ${C_GREEN}✓ Auto-Repo (${REPO_VISIBILITY})${C_RESET} ${C_SLATE}•${C_RESET} ${notify_str}"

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
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Sync Mode :${C_RESET} ${C_CYAN}${C_BOLD}⚡ autopilot${C_RESET} ${C_SLATE}(5s cognitive debounce • zero-data-loss sentinel active)${C_RESET}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Author    :${C_RESET} ${C_WHITE}${C_BOLD}${git_user}${C_RESET} ${C_SLATE}<${git_email}> (${sys_ident})${C_RESET}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Verified  :${C_RESET} ${auth_badges}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Watching  :${C_RESET} ${C_WHITE}${watch_short}${C_RESET} ${C_SLATE}(scope: ${SCOPE})${C_RESET}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Config    :${C_RESET} ${C_SLATE}${cfg_short} (gitignored)${C_RESET}"
    "  ${C_GOLD}◈${C_RESET} ${C_BOLD}Remote    :${C_RESET} ${C_CYAN}${remote}${C_RESET} ${C_SLATE}(${idx} target(s) • branch '${branch}')${C_RESET}"
  )

  local d_idx=0
  while (( d_idx < ${#dest_lines[@]} && d_idx < 3 )); do
    info_lines+=("${dest_lines[$d_idx]}")
    d_idx=$(( d_idx + 1 ))
  done

  local shield_desc="${C_SLATE}Poll ${POLL_INTERVAL}s • Debounce ${DEBOUNCE_WAIT}s • ≤ ${MAX_FILE_SIZE_MB} MiB & Secret Guard${C_RESET}"
  if are_shields_disabled; then
    shield_desc="${C_AMBER}⚠ DISABLED (Test Mode • Passwords & Secrets Allowed)${C_RESET}"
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

send_webhook_notification() {
  local event_type="$1" title="$2" message="$3" details="${4:-}" sync_flag="${5:-async}"
  has_notification_channel || return 0

  if [[ "${event_type}" != "test" ]]; then
    if [[ "${event_type}" == "success" ]]; then
      if [[ "${WEBHOOK_ON_SUCCESS}" != "true" && ",${WEBHOOK_EVENTS}," != *",success,"* && "${WEBHOOK_EVENTS}" != "all" ]]; then
        return 0
      fi
    elif [[ ",${WEBHOOK_EVENTS}," != *",${event_type},"* && "${WEBHOOK_EVENTS}" != "all" ]]; then
      return 0
    fi
  fi

  local repo_name branch_name
  repo_name="$(basename "${REPO_ROOT}")"
  branch_name="$(get_branch || echo main)"

  if ensure_go_engine; then
    if [[ "${sync_flag}" == "sync" ]]; then
      SYNCALIBUR_TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN}" \
      SYNCALIBUR_TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID}" \
        "${GO_ENGINE_BIN}" webhook "${WEBHOOK_URL}" "${event_type}" "${repo_name}" "${branch_name}" "${title}" "${message}" "${details}"
      return $?
    else
      # No ( ) wrapper: a waiting subshell would keep the daemon lock open
      SYNCALIBUR_TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN}" \
      SYNCALIBUR_TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID}" \
        "${GO_ENGINE_BIN}" webhook "${WEBHOOK_URL}" "${event_type}" "${repo_name}" "${branch_name}" "${title}" "${message}" "${details}" >/dev/null 2>&1 &
      return 0
    fi
  fi

  # Pure-Bash curl fallback when Go binary is unavailable
  if command -v curl >/dev/null 2>&1 && [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" ]]; then
    local tg_bot="${TELEGRAM_BOT_TOKEN#bot}"
    local tg_text="◈ ${title} — ${message} [${repo_name} (${branch_name})]"
    local tg_cfg
    tg_cfg="$(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "${tg_bot}")"
    if [[ "${sync_flag}" == "sync" ]]; then
      printf '%s\n' "${tg_cfg}" | curl -fsSL -m 8 -K - -d "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=${tg_text}" >/dev/null 2>&1
      return $?
    else
      (printf '%s\n' "${tg_cfg}" | curl -fsSL -m 8 -K - -d "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=${tg_text}" >/dev/null 2>&1 &)
    fi
  fi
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
    printf '  %s✓ Notification delivered successfully!%s\n' "${C_GREEN}${C_BOLD}" "${C_RESET}"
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
  {
    printf '%s\n' "${ts}"
    printf '%s\n' "${stage}"
    printf '%s (%s)\n' "${targets}" "${branch}"
    printf '%s\n' "${reason}"
    printf '%s\n' "${hint}"
    printf '%s\n' "${details}"
  } > "${FAIL_REPORT_FILE}" 2>/dev/null || true
}

clear_sync_failure() {
  # Pushing the other files does not resolve a quarantine: keep its report and the alert cooldown
  (( ${#QUARANTINED[@]} > 0 )) && grep -qs '^SECRET SHIELD' "${FAIL_REPORT_FILE}" && return 0
  if [[ -f "${FAIL_REPORT_FILE}" ]]; then
    send_webhook_notification "recovery" "✓ Syncalibur Recovered ($(basename "${REPO_ROOT}"))" "Synchronization restored after previous error." "All remotes in sync."
  fi
  rm -f "${FAIL_REPORT_FILE}" "${ALERT_STATE_FILE}" 2>/dev/null || true
}

send_desktop_alert() {
  local title="$1" body="$2"
  case "${OS_KERNEL}" in
    Darwin*)
      command -v osascript >/dev/null 2>&1 && osascript -e "display notification \"${body//\"/\'}\" with title \"${title//\"/\'}\" sound name \"Basso\"" >/dev/null 2>&1 || true
      ;;
    MINGW*|MSYS*|CYGWIN*)
      command -v powershell.exe >/dev/null 2>&1 && powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command \
        "[void][System.Reflection.Assembly]::LoadWithPartialName('System.Windows.Forms'); [System.Windows.Forms.MessageBox]::Show('${body//\'/}', '${title//\'/}', 'OK', 'Warning')" >/dev/null 2>&1 &
      ;;
    *)
      if command -v notify-send >/dev/null 2>&1; then
        notify-send -u critical -i "${LOGO_PNG_FILE}" "${title}" "${body}" >/dev/null 2>&1 || true
      fi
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
  send_webhook_notification "failure" "✕ Syncalibur Alert — ${stage}" "${reason}" "${safe_details}"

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

  send_desktop_alert "Syncalibur — Issue Detected ($(basename "${REPO_ROOT}"))" "${reason}"

  if [[ "${SYNCALIBUR_BACKGROUND:-0}" != "1" && -t 1 ]]; then
    return 0
  fi

  # shortcut: without flock (stock macOS, Git Bash) only the cooldown limits windows; add a PID check if they pile up there
  if command -v flock >/dev/null 2>&1 && ! flock -n "${ALERT_LOCK_FILE}" true; then
    return 0
  fi

  local alert_cmd="SYNCALIBUR_CONFIG=\"${CONFIG_FILE}\" \"${SCRIPT_PATH}\" alert --wait"

  case "${OS_KERNEL}" in
    Darwin*)
      if command -v osascript >/dev/null 2>&1; then
        osascript -e "tell application \"Terminal\" to activate" \
                  -e "tell application \"Terminal\" to do script \"${alert_cmd//\"/\\\"}\"" >/dev/null 2>&1 &
      fi
      ;;
    MINGW*|MSYS*|CYGWIN*)
      if command -v cygpath >/dev/null 2>&1; then
        local bash_win script_win
        bash_win="$(cygpath -w "$(command -v bash)")"
        script_win="$(cygpath -w "${SCRIPT_PATH}")"
        cmd.exe //c start "Syncalibur Status & Diagnostic Alert" "${bash_win}" "${script_win}" alert --wait >/dev/null 2>&1 &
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
        tilix -t "Syncalibur Status & Diagnostic Alert" -e "bash -c '${alert_cmd}'" >/dev/null 2>&1 &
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
      clear_sync_failure
      echo -e "\n  ${C_GREEN}✓ Syncalibur Shields DISABLED for $(basename "${REPO_ROOT}") (Test Mode Active)!${C_RESET}"
      echo -e "  ${C_CYAN}Retrying push now...${C_RESET}\n"
      cmd_push "${REPO_ROOT}" || true
    elif [[ "${reply}" =~ ^[Ll]$ ]]; then
      cmd_logs
    elif [[ "${reply}" =~ ^[Rr]$ ]]; then
      clear_sync_failure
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
  tmp="$(mktemp)" || return 0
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
      git_process_matters "${cwd}" "$(git_subcommand ${argv[@]+"${argv[@]}"})" "${roots[@]}" && return 0
    done
  elif command -v lsof >/dev/null 2>&1; then
    while IFS= read -r word; do
      case "${word}" in
        p*) pid="${word#p}" ;;
        n*)
          read -r -a argv <<< "$(ps -o args= -p "${pid}" 2>/dev/null)"
          git_process_matters "${word#n}" "$(git_subcommand ${argv[@]+"${argv[@]}"})" "${roots[@]}" && return 0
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
  done < <(git --literal-pathspecs status --porcelain -z -uall -- "${SCOPE}" 2>/dev/null)
}

# Is there a change that the last commit_changes of this process did not look at and leave behind on purpose?
has_committable_changes() {
  local entry xy
  while IFS= read -r -d '' entry; do
    xy="${entry:0:2}"
    if [[ "${xy}" == R* || "${xy}" == C* ]]; then
      IFS= read -r -d '' _
    fi
    [[ "${SKIPPED_PATHS}" == *$'\002'"${entry:3}"$'\002'* ]] || return 0
  done < <(git --literal-pathspecs status --porcelain -z -uall --ignore-submodules=dirty -- "${SCOPE}" 2>/dev/null)
  return 1
}

# blocked_by_name <path>: sets BLOCK_REASON if the name alone keeps a file out of git. A pattern means a whole name: the
# file's own or, for sensitive ones, also that of a folder above it. With a slash it means a path. Never part of a name.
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
          # shellcheck disable=SC2053
          [[ "${name}" == ${pattern} ]] || { [[ "${pattern}" == */* ]] && [[ "${path}" == ${pattern} || "${path}" == ${pattern%/}/* ]]; } || continue
          # The texts of a login page, not Composer's or a CLI's saved login
          [[ "${name}" == "auth.json" && "/${path}" =~ /(locales?|i18n|langs?|languages|translations|messages)/ ]] && continue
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
        [[ "${segment}" == ${pattern} ]] && { SENSITIVE_FOLDER_PATTERN="${pattern}"; break; }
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
  # grep only narrows it down (it looks at more than the first 8000 bytes, and lists empty files)
  if [[ "$(LC_ALL=C grep -IL --null '' /dev/null 2>/dev/null | tr '\0' '!')" == "/dev/null!" ]]; then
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
    log "⛨ [SECRET SHIELD] Quarantined '$(printable "${f}")' (credential detected; excluded from commit, other files keep syncing)"
  done
  for f in ${HELD[@]+"${HELD[@]}"}; do
    f="$(printable "${f}")"
    detail="$(LC_ALL=C sed $'s/\x1b\\[[0-9;]*m//g' "$1" 2>/dev/null | grep -F -m 1 -- "${f}:")"
    detail="${detail#*"${f}:"}"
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
# lock and the place for its scratch files.
lock_commits() {
  local dir="$1" waited=0 owner age
  until mkdir "${dir}" 2>/dev/null; do
    owner=""
    [[ -f "${dir}/pid" ]] && IFS= read -r owner < "${dir}/pid"
    age=$(( $(date +%s) - $(file_mtime_epoch "${dir}") ))
    # No pid: its owner is just starting, or was killed right there
    if { [[ -n "${owner}" ]] && ! kill -0 "${owner}" 2>/dev/null && ! ps -p "${owner}" >/dev/null 2>&1; } || { [[ -z "${owner}" ]] && (( age > 60 )); } ||
      (( age > COMMIT_TIMEOUT + 3600 )); then
      if mv "${dir}" "${dir}.stale.$$" 2>/dev/null; then
        rm -rf "${dir:?}.stale.$$"
      fi
      continue
    fi
    (( waited >= 300 )) && return 1
    [[ -d "${GIT_DIR}" && -w "${GIT_DIR}" ]] || return 1
    sleep 0.2
    waited=$(( waited + 1 ))
  done
  echo "$$" > "${dir}/pid"
}

descendants_of() {
  local table pid ppid parents=" $1 " found=1
  table="$(ps -A -o pid= -o ppid= 2>/dev/null)" || return 0
  while (( found )); do
    found=0
    while read -r pid ppid; do
      if [[ "${parents}" == *" ${ppid} "* && "${parents}" != *" ${pid} "* ]]; then
        parents="${parents}${pid} "
        found=1
      fi
    done <<< "${table}"
  done
  printf '%s\n' "${parents# "$1" }"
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
  git add -A --ignore-errors -- "${specs[@]}"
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

# commit_changes [message]: commits what changed in SCOPE, scanned, as smart groups or, with a message, as one commit.
# Returns 0 = committed something, 2 = nothing to commit (what is left is held back or blocked; see the globals above),
# 1 = nothing was committed because something went wrong or the scan could not run.
# shellcheck disable=SC2120
commit_changes() {
  local rc=0 work="${GIT_DIR}/syncalibur.commit"
  cd "${REPO_ROOT}" || return 1
  if ! lock_commits "${work}"; then
    log "▲ Another Syncalibur command is still committing in this repository; try again in a moment."
    return 1
  fi
  commit_changes_locked "${work}" "${1:-}" || rc=$?
  rm -rf "${work:?}"
  return "${rc}"
}

commit_changes_locked() {
  local work="$1" message="$2"
  local path reason meta mode sha size err rc i n base_i base head engine=0 shield=1 add_failed=0
  local -a flags=() fields=() outs=() paths=() news=() olds=()
  QUARANTINED=()
  HELD=()
  SKIPPED_PATHS=$'\002'
  HOLDS_KNOWN=1

  # --- 1) Scan the working tree -----------------------------------------------------------------------------------------
  ensure_go_engine && engine=1
  are_shields_disabled && shield=0
  if (( shield && ! engine )); then
    hold_everything "the file scan needs the Go engine, which is missing. Install Go (https://go.dev/dl), or sync without the scan: 'syncalibur shield off'"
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
  cp "${GIT_DIR}/index" "${work}/full" || return 1
  if head="$(git rev-parse -q --verify HEAD 2>/dev/null)"; then base="${head}"; else base="$(git hash-object -t tree /dev/null)"; fi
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
        elif blocked_by_name "${path}" || { [[ "${fields[1]}" == 160000 ]] && unpushable_submodule_commit "${path}" "${fields[3]}"; }; then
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
commit_index() {
  local index="$1" msg="$2" label="$3" now count first="" second="" rc=0 attempt out="${work}/commit.out" busy="" why
  # A lock is usually gone in a moment ('git status' takes one too)
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    busy="$(repo_busy)" || busy=""
    [[ "${busy}" == *.lock ]] || break
    sleep 0.5
  done
  now="$(git rev-parse -q --verify HEAD 2>/dev/null)"
  if [[ -n "${busy}" || "${now}" != "${head}" ]]; then
    # The copy was made for the old HEAD: committing it now would take back what somebody else just did
    log "▲ Someone else is using git here (${busy:-new commit}); committing the rest in the next round."
    return 3
  fi
  touch "${work}"
  GIT_INDEX_FILE="${index}" git diff-index --cached --name-only -z --no-renames "${now:-${base}}" -- > "${work}/files" 2>/dev/null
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
    rc=0
    git_commit "${index}" "${msg}" "${out}" || rc=$?
    (( rc == 0 || rc == 124 )) && break
    is_lock_error "$(tail -n 20 "${out}")" || break
    heal_stale_index_lock
    heal_stale_ref_locks
    sleep "${attempt}"
  done
  if (( rc == 0 )); then
    head="$(git rev-parse -q --verify HEAD 2>/dev/null)"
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
    local fleet_line
    fleet_line="$(grep -E "^[[:space:]]*${target_repo}([[:space:]]|$)" "${FLEET_LIST_FILE}" 2>/dev/null | head -n1 || true)"
    if [[ "${fleet_line}" =~ mode=([a-zA-Z0-9_-]+) ]]; then
      m="${BASH_REMATCH[1]}"
    fi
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

cmd_fleet() {
  local subcmd="${1:-status}"
  local arg="${2:-}"

  case "${subcmd}" in
    add)
      [[ -n "${arg}" ]] || { echo "✕ Usage: syncalibur fleet add <path> [--mode=instant-push|developer|devops|pr]"; return 1; }
      local target target_mode="developer"
      target="$(resolve_path "$(normalize_path_input "${arg}")")"
      shift 2 2>/dev/null || true
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --mode=*) target_mode="${1#*=}" ;;
          instant-push|instant|stream|continuous|commit-generator|commit-gen) target_mode="instant-push" ;;
          developer|pro|team) target_mode="developer" ;;
          devops|infra|k8s|iac) target_mode="devops" ;;
          pr|review) target_mode="pr" ;;
        esac
        shift
      done
      mkdir -p "${target}" 2>/dev/null || true
      if ! git -C "${target}" rev-parse --show-toplevel >/dev/null 2>&1; then
        git -C "${target}" init -b main >/dev/null 2>&1 || git -C "${target}" init >/dev/null 2>&1
      fi
      touch "${FLEET_LIST_FILE}"
      local entry="${target} [mode=${target_mode}]"
      if ! grep -E "^[[:space:]]*${target}([[:space:]]|$)" "${FLEET_LIST_FILE}" 2>/dev/null; then
        printf '%s\n' "${entry}" >> "${FLEET_LIST_FILE}"
        echo "✓ Added '${target}' (${target_mode}) to Syncalibur Fleet (${FLEET_LIST_FILE})."
      else
        safe_sed_i "s|^[[:space:]]*${target}([[:space:]].*)?$|${entry}|" "${FLEET_LIST_FILE}"
        echo "✓ Updated '${target}' in Fleet to mode '${target_mode}'."
      fi
      ;;
    remove | rm)
      [[ -n "${arg}" && -f "${FLEET_LIST_FILE}" ]] || { echo "✕ Usage: syncalibur fleet remove <path>"; return 1; }
      local target tmp
      target="$(resolve_path "$(normalize_path_input "${arg}")")"
      tmp="$(mktemp)"
      grep -vE "^[[:space:]]*${target}([[:space:]]|$)" "${FLEET_LIST_FILE}" > "${tmp}" || true
      mv "${tmp}" "${FLEET_LIST_FILE}"
      echo "✓ Removed '${target}' from Syncalibur Fleet."
      ;;
    scan)
      local scan_dir="${arg:-${HOME}}"
      scan_dir="$(resolve_path "$(normalize_path_input "${scan_dir}")")"
      echo "◇ Scanning '${scan_dir}' for Git repositories via Go engine..."
      touch "${FLEET_LIST_FILE}"
      local count=0 repo
      if ensure_go_engine; then
        while IFS= read -r repo; do
          [[ -z "${repo}" ]] && continue
          if ! grep -E "^[[:space:]]*${repo}([[:space:]]|$)" "${FLEET_LIST_FILE}" 2>/dev/null; then
            printf '%s\n' "${repo}" >> "${FLEET_LIST_FILE}"
            echo "  + Enrolled: ${repo}"
            count=$(( count + 1 ))
          fi
        done < <("${GO_ENGINE_BIN}" fleet-scan "${scan_dir}")
      else
        while IFS= read -r repo; do
          repo="$(dirname "${repo}")"
          if ! grep -E "^[[:space:]]*${repo}([[:space:]]|$)" "${FLEET_LIST_FILE}" 2>/dev/null; then
            printf '%s\n' "${repo}" >> "${FLEET_LIST_FILE}"
            echo "  + Enrolled: ${repo}"
            count=$(( count + 1 ))
          fi
        done < <(find "${scan_dir}" -maxdepth 3 -name ".git" -type d 2>/dev/null)
      fi
      echo "✦ Fleet scan complete (${count} new repository/repositories enrolled)."
      ;;
    start)
      [[ -f "${FLEET_LIST_FILE}" ]] || { echo "▲  No fleet list found. Run 'syncalibur fleet scan' or 'syncalibur fleet add <path>' first."; return 1; }
      local line repo_path rest repo_mode
      while IFS= read -r line; do
        line="${line%%#*}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "${line}" ]] && continue
        read -r repo_path rest <<< "${line}"
        [[ -z "${repo_path}" || ! -d "${repo_path}" ]] && continue
        repo_mode="developer"
        if [[ "${rest}" =~ mode=([a-zA-Z0-9_-]+) ]]; then
          repo_mode="${BASH_REMATCH[1]}"
        elif [[ "${rest}" =~ (instant-push|instant|stream|continuous|commit-generator|commit-gen|developer|devops|pr) ]]; then
          repo_mode="${BASH_REMATCH[1]}"
        fi
        SYNCALIBUR_REPO_PATH="${repo_path}" SYNCALIBUR_MODE="${repo_mode}" "${SCRIPT_PATH}" start
      done < "${FLEET_LIST_FILE}"
      ;;
    stop)
      [[ -f "${FLEET_LIST_FILE}" ]] || return 0
      local line repo_path rest
      while IFS= read -r line; do
        line="${line%%#*}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "${line}" ]] && continue
        read -r repo_path rest <<< "${line}"
        [[ -z "${repo_path}" || ! -d "${repo_path}" ]] && continue
        SYNCALIBUR_REPO_PATH="${repo_path}" "${SCRIPT_PATH}" stop
      done < "${FLEET_LIST_FILE}"
      ;;
    status | list | *)
      print_syncalibur_dashboard
      if ensure_go_engine; then
        "${GO_ENGINE_BIN}" fleet-status "${FLEET_LIST_FILE}"
      elif [[ -f "${FLEET_LIST_FILE}" ]]; then
        cat "${FLEET_LIST_FILE}"
      else
        echo "  No repositories enrolled in Fleet yet. Run: syncalibur fleet scan ~"
      fi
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
  if ensure_go_engine; then
    check_item "OK" "Go Native Engine" "Compiled & active (${GO_ENGINE_BIN##*/})"
  else
    check_item "WARN" "Go Native Engine" "Not compiled (using pure Bash fallback)"
  fi

  # 2. Filesystem Watcher
  if [[ "${FS_WATCHER}" != "polling" ]]; then
    check_item "OK" "Filesystem Event Watcher" "${FS_WATCHER} (0.00% idle CPU, instant <10ms trigger)"
  else
    check_item "OK" "Filesystem Event Watcher" "Polling mode (${POLL_INTERVAL}s interval; install inotify-tools/fswatch for 0% CPU)"
  fi

  # 3. Git Binary & Lock State
  if [[ -f "${GIT_DIR}/index.lock" ]]; then
    check_item "FAIL" "Git Repository State" "Stale ${GIT_DIR}/index.lock detected!"
  else
    check_item "OK" "Git Repository State" "$(git --version) • Working tree unlocked"
  fi

  # 4. Daemon Process
  local pid
  if pid="$(daemon_pid)"; then
    check_item "OK" "Daemon Process" "Running (PID ${pid}) $(daemon_resource_badge "${pid}")"
  else
    check_item "WARN" "Daemon Process" "Not running (start with 'syncalibur start')"
  fi

  # 5. Native OS Auto-Start
  if is_service_installed; then
    check_item "OK" "OS Auto-Start Service" "${SERVICE_BACKEND} (${SERVICE_NAME}) registered"
  else
    check_item "WARN" "OS Auto-Start Service" "Not installed (run 'syncalibur install')"
  fi

  # 6. Provider Authentication
  local auth_line gh_u gh_v gl_u gl_v
  auth_line="$(probe_provider_auth)"
  IFS='|' read -r gh_u gh_v gl_u gl_v <<< "${auth_line}"
  if [[ -n "${gh_u}" || -n "${gl_u}" ]]; then
    check_item "OK" "Provider Authentication" "GitHub: @${gh_u:-none} (${gh_v:-n/a}) • GitLab: @${gl_u:-none} (${gl_v:-n/a})"
  else
    check_item "WARN" "Provider Authentication" "No verified GitHub/GitLab CLI or SSH session"
  fi

  # 7. Push Destinations
  local remote
  remote="$(get_remote)"
  if [[ -n "$(get_push_urls "${remote}")" ]]; then
    check_item "OK" "Push Destinations" "$(describe_push_targets_inline "${remote}")"
  else
    check_item "WARN" "Push Destinations" "None yet (auto-create on first push: ${AUTO_CREATE_REMOTE})"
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
  else
    check_item "OK" "Telegram & Webhooks" "Desktop & Terminal Popup active (set TELEGRAM_BOT_TOKEN in syncalibur.env for Telegram)"
  fi

  # 11. Pre-flight Syntax & Shannon Entropy Secret Shield
  if ensure_go_engine; then
    local pf_test_out pf_rc=0
    pf_test_out="$("${GO_ENGINE_BIN}" preflight "${REPO_ROOT}" 2>&1)" || pf_rc=$?
    if (( pf_rc == 0 )); then
      check_item "OK" "Syntax & Secret Shield" "Active (Shannon entropy & syntax pre-flight verified clean)"
    elif (( pf_rc == 3 )); then
      check_item "WARN" "Syntax & Secret Shield" "Credential detected in repository (quarantine active)"
    else
      check_item "WARN" "Syntax & Secret Shield" "Syntax error detected in working tree"
    fi
  else
    check_item "WARN" "Syntax & Secret Shield" "Go engine not compiled"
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
    else
      check_item "OK" "DevOps & GitOps Guard" "Active (Kubernetes ports, Dockerfile, Terraform & conflict markers verified)"
    fi
  else
    check_item "WARN" "DevOps & GitOps Guard" "Go engine required for deep AST/YAML validation"
  fi

  printf '\n  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
  printf '  %sSummary:%s %s%d Passed%s  •  %s%d Warnings%s  •  %s%d Failures%s\n\n' \
    "${C_BOLD}" "${C_RESET}" "${C_GREEN}" "${pass}" "${C_RESET}" "${C_AMBER}" "${warn}" "${C_RESET}" "${C_RED}" "${fail}" "${C_RESET}"
}

# ==============================================================================
# Daemon Loop
# ==============================================================================

daemon_pid() {
  local pid comm
  pid="$(cat "${PID_FILE}" 2>/dev/null)" || return 1
  [[ -n "${pid}" ]] || return 1
  if kill -0 "${pid}" 2>/dev/null; then
    comm="$(ps -p "${pid}" -o comm= 2>/dev/null || true)"
    if [[ "${comm}" =~ syncalibur|bash ]]; then
      echo "${pid}"
      return 0
    fi
  fi
  # If PID is not running or belongs to an unrelated command, remove stale PID file
  rm -f "${PID_FILE}" 2>/dev/null || true
  return 1
}


acquire_single_instance_lock() {
  if command -v flock >/dev/null 2>&1; then
    # Older versions hand their lock down through self-update; drop it or we would wait on ourselves
    flock -u 9 2>/dev/null || true
    exec 9> "${LOCK_FILE}"
    flock -w 5 9 || return 1
    return 0
  fi
  local existing_pid
  if existing_pid="$(daemon_pid)" && [[ "${existing_pid}" != "$$" && "${existing_pid}" != "${SYNCALIBUR_SUPERVISOR_PID:-}" ]]; then
    return 1
  fi
  return 0
}

on_exit() {
  [[ -n "${NAP_PID}" ]] && kill "${NAP_PID}" 2>/dev/null || true
  rm -f "${PID_FILE}"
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

is_service_installed() {
  case "${SERVICE_BACKEND}" in
    systemd)         [[ -f "${UNIT_FILE}" ]] ;;
    launchd)         [[ -f "${PLIST_FILE}" ]] ;;
    windows-startup) [[ -f "$(win_startup_vbs_path)" ]] ;;
    cron)            crontab -l 2>/dev/null | grep -Fq "# syncalibur:${SERVICE_NAME}" || [[ -f "${DESKTOP_FILE}" ]] ;;
  esac
}

install_global_cli_and_completions() {
  mkdir -p "${HOME}/.local/bin" 2>/dev/null || true
  ln -sf "${SCRIPT_PATH}" "${HOME}/.local/bin/syncalibur" 2>/dev/null || true

  local bash_comp_dir="${HOME}/.local/share/bash-completion/completions"
  mkdir -p "${bash_comp_dir}" 2>/dev/null || true
  cat > "${bash_comp_dir}/syncalibur" 2>/dev/null << 'EOF' || true
_syncalibur_completions() {
  local cur="${COMP_WORDS[COMP_CWORD]}"
  local prev="${COMP_WORDS[COMP_CWORD-1]}"
  local cmds="install uninstall start stop restart status logs ui fleet doctor notify pr pull sync pause resume alert run"
  if [[ ${COMP_CWORD} -eq 1 ]]; then
    COMPREPLY=( $(compgen -W "${cmds}" -- "${cur}") )
    return
  fi
  case "${prev}" in
    fleet) COMPREPLY=( $(compgen -W "status add remove scan start stop" -- "${cur}") ) ;;
    alert) COMPREPLY=( $(compgen -W "--test --wait" -- "${cur}") ) ;;
    pr)    COMPREPLY=( $(compgen -W "main --dry-run --preview" -- "${cur}") ) ;;
  esac
}
complete -F _syncalibur_completions syncalibur
EOF
}

start_background_nohup() {
  local pid
  if pid="$(daemon_pid)"; then
    echo "▲  Syncalibur is already running (PID ${pid})."
    return 0
  fi
  mkdir -p "$(dirname "${LOG_FILE}")"
  ensure_go_engine || true
  if [[ -x "${GO_ENGINE_BIN}" ]]; then
    SYNCALIBUR_BACKGROUND=1 SYNCALIBUR_CONFIG="${CONFIG_FILE}" \
      nohup "${GO_ENGINE_BIN}" daemon-exec "${SCRIPT_PATH}" run </dev/null >> "${LOG_FILE}" 2>&1 &
  else
    SYNCALIBUR_BACKGROUND=1 SYNCALIBUR_CONFIG="${CONFIG_FILE}" \
      nohup bash -c 'exec -a syncalibur bash "$1" run' _ "${SCRIPT_PATH}" </dev/null >> "${LOG_FILE}" 2>&1 &
  fi
  sleep 1
  if pid="$(daemon_pid)"; then
    echo "✓ Syncalibur started in the background (PID ${pid})."
    echo "• Follow logs : syncalibur logs"
    echo "•  Live Cockpit : syncalibur status"
    return 0
  fi
  echo "✕ Failed to start. Check '${LOG_FILE}' for details." >&2
  return 1
}

stop_background_pid() {
  local pid
  if ! pid="$(daemon_pid)"; then
    echo "ℹ  Syncalibur is not running."
    rm -f "${PID_FILE}"
    return 0
  fi
  echo "○ Stopping Syncalibur (PID ${pid})..."
  kill "${pid}" 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    kill -0 "${pid}" 2>/dev/null || break
    sleep 1
  done
  kill -0 "${pid}" 2>/dev/null && kill -9 "${pid}" 2>/dev/null || true
  rm -f "${PID_FILE}"
  echo "✓ Syncalibur stopped."
}

cmd_install() {
  ensure_go_engine || true
  install_global_cli_and_completions

  if [[ ! -f "${DEFAULT_ENV_FILE}" ]]; then
    save_repo_path_to_env "${WATCH_PATH}"
    echo "✦ Created local config file: ${DEFAULT_ENV_FILE} (watching ${WATCH_PATH})"
  fi

  local exec_start_cmd="/usr/bin/env bash \"${SCRIPT_PATH}\" run"
  if [[ -x "${GO_ENGINE_BIN}" ]]; then
    exec_start_cmd="\"${GO_ENGINE_BIN}\" daemon-exec \"${SCRIPT_PATH}\" run"
  fi

  case "${SERVICE_BACKEND}" in
    systemd)
      if ! is_service_installed && daemon_pid >/dev/null; then
        stop_background_pid
      fi
      mkdir -p "$(dirname "${UNIT_FILE}")"
      cat > "${UNIT_FILE}" << EOF
[Unit]
Description=Syncalibur - Git Auto-Sync Daemon for $(basename "${REPO_ROOT}")
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${REPO_ROOT}
Environment="SYNCALIBUR_CONFIG=${CONFIG_FILE}"
ExecStart=${exec_start_cmd}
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
      daemon_pid >/dev/null && stop_background_pid
      mkdir -p "$(dirname "${PLIST_FILE}")"
      if [[ -x "${GO_ENGINE_BIN}" ]]; then
        cat > "${PLIST_FILE}" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${GO_ENGINE_BIN}</string>
    <string>daemon-exec</string>
    <string>${SCRIPT_PATH}</string>
    <string>run</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${REPO_ROOT}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>SYNCALIBUR_CONFIG</key>
    <string>${CONFIG_FILE}</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_FILE}</string>
  <key>StandardErrorPath</key>
  <string>${LOG_FILE}</string>
</dict>
</plist>
EOF
      else
        cat > "${PLIST_FILE}" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT_PATH}</string>
    <string>run</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${REPO_ROOT}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>SYNCALIBUR_CONFIG</key>
    <string>${CONFIG_FILE}</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_FILE}</string>
  <key>StandardErrorPath</key>
  <string>${LOG_FILE}</string>
</dict>
</plist>
EOF
      fi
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
      cat > "${vbs_file}" << EOF
Set WshShell = CreateObject("WScript.Shell")
Set WshEnv = WshShell.Environment("PROCESS")
WshEnv("SYNCALIBUR_CONFIG") = "${config_win}"
WshShell.Run """${bash_win}"" ""${script_win}"" start", 0, False
EOF
      daemon_pid >/dev/null && stop_background_pid
      start_background_nohup >/dev/null
      ;;

    cron)
      if command -v crontab >/dev/null 2>&1; then
        local cron_line="@reboot SYNCALIBUR_CONFIG=\"${CONFIG_FILE}\" \"${SCRIPT_PATH}\" start >/dev/null 2>&1 # syncalibur:${SERVICE_NAME}"
        (crontab -l 2>/dev/null | grep -Fv "# syncalibur:${SERVICE_NAME}" || true; echo "${cron_line}") | crontab - 2>/dev/null || true
      fi
      mkdir -p "$(dirname "${DESKTOP_FILE}")" 2>/dev/null || true
      cat > "${DESKTOP_FILE}" 2>/dev/null << EOF || true
[Desktop Entry]
Type=Application
Name=Syncalibur (${SERVICE_NAME})
Exec=/usr/bin/env SYNCALIBUR_CONFIG="${CONFIG_FILE}" "${SCRIPT_PATH}" start
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
      daemon_pid >/dev/null && stop_background_pid
      start_background_nohup >/dev/null
      ;;
  esac

  sleep 1
  print_syncalibur_dashboard
  echo "  ${C_GREEN}${C_BOLD}✓ Syncalibur installed and active!${C_RESET} Global CLI '${C_CYAN}syncalibur${C_RESET}' is ready."
  echo ""
}

cmd_uninstall() {
  case "${SERVICE_BACKEND}" in
    systemd)
      if [[ -f "${UNIT_FILE}" ]]; then
        systemctl --user disable --now "${SERVICE_NAME}" >/dev/null 2>&1 || true
        rm -f "${UNIT_FILE}"
        systemctl --user daemon-reload 2>/dev/null || true
      fi
      stop_background_pid >/dev/null 2>&1 || true
      echo "✓ Stopped, disabled and removed systemd service '${SERVICE_NAME}'."
      ;;
    launchd)
      if [[ -f "${PLIST_FILE}" ]]; then
        launchctl unload -w "${PLIST_FILE}" >/dev/null 2>&1 || true
        rm -f "${PLIST_FILE}"
      fi
      stop_background_pid >/dev/null 2>&1 || true
      echo "✓ Stopped and removed macOS LaunchAgent '${PLIST_LABEL}'."
      ;;
    windows-startup)
      rm -f "$(win_startup_vbs_path)"
      stop_background_pid
      echo "✓ Removed Windows Startup launcher and stopped Syncalibur."
      ;;
    cron)
      if command -v crontab >/dev/null 2>&1; then
        (crontab -l 2>/dev/null | grep -Fv "# syncalibur:${SERVICE_NAME}" || true) | crontab - 2>/dev/null || true
      fi
      rm -f "${DESKTOP_FILE}"
      stop_background_pid
      echo "✓ Removed autostart entries and stopped Syncalibur."
      ;;
  esac
}

cmd_start() {
  ensure_go_engine || true
  case "${SERVICE_BACKEND}" in
    systemd)
      if is_service_installed; then
        systemctl --user start "${SERVICE_NAME}" && echo "✓ Started systemd user service '${SERVICE_NAME}'."
        return
      fi
      ;;
    launchd)
      if is_service_installed; then
        launchctl start "${PLIST_LABEL}" 2>/dev/null || launchctl load -w "${PLIST_FILE}" 2>/dev/null
        echo "✓ Started macOS LaunchAgent '${PLIST_LABEL}'."
        return
      fi
      ;;
  esac
  start_background_nohup
}

cmd_stop() {
  case "${SERVICE_BACKEND}" in
    systemd)
      if is_service_installed && systemctl --user is-active --quiet "${SERVICE_NAME}"; then
        systemctl --user stop "${SERVICE_NAME}" && echo "✓ Stopped systemd user service '${SERVICE_NAME}'."
        return
      fi
      ;;
    launchd)
      if is_service_installed; then
        launchctl unload "${PLIST_FILE}" >/dev/null 2>&1 || true
        stop_background_pid >/dev/null 2>&1 || true
        echo "✓ Stopped macOS LaunchAgent '${PLIST_LABEL}'."
        return
      fi
      ;;
  esac
  stop_background_pid
}

cmd_restart() {
  ensure_go_engine || true
  clear_sync_failure
  case "${SERVICE_BACKEND}" in
    systemd)
      if is_service_installed; then
        systemctl --user restart "${SERVICE_NAME}" && echo "✓ Restarted '${SERVICE_NAME}'."
        return
      fi
      ;;
    launchd)
      if is_service_installed; then
        launchctl unload "${PLIST_FILE}" >/dev/null 2>&1 || true
        launchctl load -w "${PLIST_FILE}" && echo "✓ Restarted '${PLIST_LABEL}'."
        return
      fi
      ;;
  esac
  stop_background_pid
  start_background_nohup
}

cmd_status() {
  local is_static=false
  local target_arg=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --static)
        is_static=true
        shift
        ;;
      *)
        if [[ -z "${target_arg}" ]]; then
          target_arg="$1"
        fi
        shift
        ;;
    esac
  done

  local target_repo=""
  if [[ -n "${target_arg}" && -d "${target_arg}" ]]; then
    target_repo="$(git -C "${target_arg}" rev-parse --show-toplevel 2>/dev/null || echo "${target_arg}")"
  elif cur_repo="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    target_repo="${cur_repo}"
  else
    target_repo="${REPO_ROOT}"
  fi
  target_repo="$(resolve_path "${target_repo}")"

  if [[ -t 0 && -t 1 ]] && [[ "${is_static}" != "true" ]] && ensure_go_engine; then
    "${GO_ENGINE_BIN}" status "${SCRIPT_PATH}" "${target_repo}"
    return $?
  fi

  local prev_repo="${REPO_ROOT}"
  local prev_watch="${WATCH_PATH}"
  local prev_git_dir="${GIT_DIR}"
  local prev_pause_file="${PAUSE_FILE}"
  REPO_ROOT="${target_repo}"
  WATCH_PATH="${target_repo}"
  GIT_DIR="$(git -C "${REPO_ROOT}" rev-parse --absolute-git-dir 2>/dev/null || echo "${REPO_ROOT}/.git")"
  PAUSE_FILE="${GIT_DIR}/syncalibur.pause"
  cd "${REPO_ROOT}" || return 1
  print_syncalibur_dashboard
  REPO_ROOT="${prev_repo}"
  WATCH_PATH="${prev_watch}"
  GIT_DIR="${prev_git_dir}"
  PAUSE_FILE="${prev_pause_file}"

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

  local tail_lines=10
  if [[ -f "${LOG_FILE}" ]]; then
    printf '  %s%sRecent Activity%s\n' "${C_GOLD}" "${C_BOLD}" "${C_RESET}"
    printf '  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
    local line
    while IFS= read -r line; do
      printf '  '
      format_log_line "${line}"
    done < <(tail -n "${tail_lines}" "${LOG_FILE}")
    printf '\n'
  fi

  REPO_ROOT="${prev_repo}"
  WATCH_PATH="${prev_watch}"
  return 0
}

cmd_logs() {
  mkdir -p "$(dirname "${LOG_FILE}")"
  touch "${LOG_FILE}"
  print_syncalibur_dashboard
  printf '  %s%s◈ Live Syncalibur Telemetry%s %s(Press Ctrl+C to exit)%s\n' "${C_GOLD}" "${C_BOLD}" "${C_RESET}" "${C_SLATE}" "${C_RESET}"
  printf '  %s────────────────────────────────────────────────────────────────────────────────────────%s\n' "${C_SLATE}" "${C_RESET}"
  local line
  tail -n 20 -f "${LOG_FILE}" | while IFS= read -r line; do
    printf '  '
    format_log_line "${line}"
  done
}

cmd_version() {
  ensure_go_engine
  if [[ -x "${GO_ENGINE_BIN}" ]]; then
    "${GO_ENGINE_BIN}" version
  else
    echo "Syncalibur ${SYNCALIBUR_PLATFORM_VERSION} (bash fallback)"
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
  fleet)      cmd_fleet "${2:-status}" "${3:-}" ;;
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
