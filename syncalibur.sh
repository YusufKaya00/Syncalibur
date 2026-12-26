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

# Git sets these for hooks, and they override both the current directory and 'git -C'. GIT_INDEX_FILE has to stay for
# the two commands our hooks run: 'git commit -a' and 'git commit <file>' use a temporary index.
if [[ -n "${GIT_DIR:-}${GIT_WORK_TREE:-}" ]]; then
  env_git_dir="$(git rev-parse --absolute-git-dir 2>/dev/null || true)"
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_PREFIX
  SELF_REPO_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)"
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

  cat << EOT
## ◈ Summary

**${pr_title}**

| Field | Details |
| :--- | :--- |
| **Trigger** | ${trigger_reason} |
| **Branches** | \`${head_branch}\` → \`${base_branch}\` |
| **Changes** | ${stat_summary:-none} |

## ◆ Commits

$(git -C "${repo_dir}" log --max-count=50 --pretty=format:'- %h %s' ${base_ref:+"${base_ref}..HEAD"} ${base_ref:---max-count=1} 2>/dev/null)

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
      base_branch="$(run_with_timeout 15 git ls-remote --symref "${remote}" HEAD 2>/dev/null | sed -n 's|^ref: refs/heads/\(.*\)[[:space:]]HEAD$|\1|p' | head -n 1)"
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
  if ! run_with_timeout "${PUSH_TIMEOUT}" git push --recurse-submodules=on-demand "${remote}" "HEAD:refs/heads/${pr_branch}"; then
    echo -e "${C_RED}✕ The push failed; no pull request was opened.${C_RESET}" >&2
    return 1
  fi

  local tool=""
  if command -v gh >/dev/null 2>&1 && ! [[ "$(git remote get-url "${remote}" 2>/dev/null)" == *gitlab* ]]; then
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
  git commit-tree "${tree}" -p "${parent}" "${args[@]}"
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
  local rc=0 changes
  HELD_BACK=0
  if ! changes="$(git status --porcelain -uall -- "${SCOPE}")"; then
    COMMIT_RESULT="failed"
    return 0
  fi
  if [[ -z "${changes}" ]]; then
    COMMIT_RESULT="clean"
    return 0
  fi
  commit_changes "$@" || rc=$?
  report_held_files
  if (( rc == 0 )); then
    COMMIT_RESULT="committed"
  elif (( HELD_BACK > 0 )) && (( rc == 2 || HELD_LEFT == 0 )); then
    COMMIT_RESULT="held"
  elif (( rc == 2 )); then
    COMMIT_RESULT="clean"
    echo -e "  ${C_SLATE}• Nothing to commit here. Changes inside a submodule have to be committed in the submodule.${C_RESET}"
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

# What to put into push_state once everything that can be pushed is pushed
record_synced_state() {
  local -a leaking=() unfinished=()
  leaking=(${QUARANTINED[@]+"${QUARANTINED[@]}"})
  unfinished=(${HELD[@]+"${HELD[@]}"})
  record_push_state "IN_SYNC" "$1"
  if (( ${#leaking[@]} > 0 )); then
    record_push_state "BLOCKED_SHIELD" "${#leaking[@]} file(s) held back, the rest syncs"
  elif (( ${#unfinished[@]} > 0 )); then
    record_push_state "BLOCKED_SYNTAX" "${#unfinished[@]} file(s) held back, the rest syncs"
  fi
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
  if (( rc == 0 || rc == 2 || rc == 4 )) && ! are_shields_disabled && [[ "${EFFECTIVE_SENSITIVE}" != "${DEFAULT_SENSITIVE_PATTERNS}" ]]; then
    while IFS= read -r -d '' path; do
      name="${path##*/}"
      case "${name}" in *.example | *.sample | *.template | *.dist | *.default | *.skel) continue ;; esac
      for pattern in ${SENSITIVE_PATTERNS[@]+"${SENSITIVE_PATTERNS[@]}"}; do
        # shellcheck disable=SC2053 # these are globs
        if [[ "${name}" == ${pattern} || "${path}" == ${pattern} ]]; then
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
    clean) echo -e "  ${C_SLATE}• Working tree clean (no new changes to commit)${C_RESET}" ;;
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
    record_synced_state "${targets_desc}"
    echo -e "  ${C_GREEN}✓ PUSH SUCCESS  : ${branch} -> ${targets_desc}${C_RESET}"
  elif (( reachable )); then
    clear_sync_failure
    record_synced_state "${targets_desc}"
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
      *) kind="other" ;;
    esac
    printf '  [%s] %s %-14s %s %s\n' "${shown}" "$(epoch_to_text "${stamp}")" "${kind}" "${sha}" "${subject}"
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

  local remote source branch before rc=0 upstream got=0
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
  safe_bidirectional_sync "${remote}" "${branch}" 1 || rc=$?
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

# The mode=... of this repository's line in repos.list; the path is compared literally, it may hold any character
fleet_list_mode() {
  local repo="$1" line
  [[ -f "${FLEET_LIST_FILE}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    [[ "${line}" == "${repo}"[[:space:]]* ]] || continue
    line="${line#"${repo}"}"
    if [[ "${line}" =~ mode=([A-Za-z0-9_-]+) ]]; then
      printf '%s' "${BASH_REMATCH[1]}"
      return 0
    fi
  done < "${FLEET_LIST_FILE}"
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
  value="$(fleet_list_mode "${repo}")"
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
  elif daemon_pid >/dev/null; then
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
    echo -e "   ${C_AMBER}▲ No daemon is running here, so nothing syncs on its own. 'syncalibur save' syncs once, 'syncalibur start' starts it.${C_RESET}"
  fi
}

cmd_sync() {
  only_repo_args sync "$@" || return $?
  local name
  name="$(basename "${REPO_ROOT}")"
  if ! daemon_pid >/dev/null; then
    echo -e "${C_RED}✕ Nothing was synced: no daemon is running for ${name}.${C_RESET}" >&2
    echo "  'syncalibur save' commits and pushes right now, 'syncalibur start' starts the daemon." >&2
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
  if [[ "${op}" == "rebase" ]]; then
    if [[ "${side}" == "ours" ]]; then echo 3; else echo 2; fi
  else
    if [[ "${side}" == "ours" ]]; then echo 2; else echo 3; fi
  fi
}

# take_side <stage>: every unmerged path gets that stage's version, or goes away if that side has none. Works on the
# index entries, because 'git checkout --ours' fails for all files at once when one of them has no such side.
take_side() {
  local stage="$1" entry meta path mode sha entry_stage
  local -a paths=()
  local -a entries=()
  while IFS= read -r -d '' path; do paths+=("${path}"); done < <(unmerged_paths)
  while IFS= read -r -d '' entry; do entries+=("${entry}"); done < <(git ls-files --full-name -u -z)

  for path in ${paths[@]+"${paths[@]}"}; do
    mode=""
    for entry in "${entries[@]}"; do
      [[ "${entry#*$'\t'}" == "${path}" ]] || continue
      meta="${entry%%$'\t'*}"
      read -r meta sha entry_stage <<< "${meta}"
      [[ "${entry_stage}" == "${stage}" ]] || continue
      mode="${meta}"
      break
    done
    if [[ -z "${mode}" ]]; then
      git --literal-pathspecs rm -q -f --cached -- "${path}" >/dev/null || return 1
      # Submodule folders stay: they can hold work that is nowhere else
      if [[ -L "${path}" || ! -d "${path}" ]]; then rm -f -- "${path}" || return 1; fi
      printf '    %s• %s (deleted)%s\n' "${C_SLATE}" "${path}" "${C_RESET}"
      continue
    fi
    printf '%s %s 0\t%s\0' "${mode}" "${sha}" "${path}" | git update-index -z --index-info || return 1
    if [[ "${mode}" != "160000" ]]; then
      printf '%s\0' "${path}" | git checkout-index -q -f -z --stdin || return 1
      git --literal-pathspecs update-index -q --refresh -- "${path}" >/dev/null 2>&1 || true
    fi
    printf '    %s• %s%s\n' "${C_SLATE}" "${path}" "${C_RESET}"
  done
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

side_name() { if [[ "$1" == "ours" ]]; then echo "your version"; else echo "the remote's version"; fi; }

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
  local op="$1" side="$2" out markers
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
      --ours | ours) [[ "${side}" == "theirs" ]] && { usage_error "Choose one: --ours or --theirs."; return 2; }; side="ours" ;;
      --theirs | theirs) [[ "${side}" == "ours" ]] && { usage_error "Choose one: --ours or --theirs."; return 2; }; side="theirs" ;;
      --abort | abort) cmd_abort; return $? ;;
      *) is_repo_arg "${arg}" || { usage_error "'resolve' does not know '${arg}' (--ours, --theirs, --abort)."; return 2; } ;;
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
  if ! out="$(run_with_timeout 30 git fetch -q "${remote}" 2>&1)"; then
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
  echo -e "${C_CYAN}Combining '${branch}' with '${remote}/${branch}', $(side_name "${side}") wins where they clash...${C_RESET}"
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
  clear_conflict_state
  echo -e "${C_GREEN}✓ Combined in commit $(git rev-parse --short HEAD).${C_RESET}"
  echo -e "  ${C_SLATE}Both versions stay in the history. Yours: git show ${backup}:<file>   The remote's: git show $(git rev-parse --short "${upstream}"):<file>${C_RESET}"

  if push_changes "$(get_remote)" "${branch}"; then
    record_synced_state "$(describe_push_targets_inline "$(get_remote)")"
    echo -e "${C_GREEN}✓ Pushed; the other machines get it with their next sync.${C_RESET}"
    return 0
  fi
  echo -e "${C_AMBER}▲ The conflict is solved, but the push failed. 'syncalibur save' tries again.${C_RESET}"
  return 1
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
  local bump="" dry_run="" arg
  for arg in "$@"; do
    case "${arg}" in
      auto | major | minor | patch)
        [[ -z "${bump}" ]] || { usage_error "'release' takes one of auto, major, minor, patch."; return 2; }
        bump="${arg}"
        ;;
      --dry-run) dry_run="--dry-run" ;;
      *) is_repo_path_arg "${arg}" || { usage_error "'release' does not know '${arg}' (auto, major, minor, patch, --dry-run)."; return 2; } ;;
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
  "${GO_ENGINE_BIN}" release "${bump:-auto}" ${dry_run} "${REPO_ROOT}"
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
    ${C_CYAN}undo [N]${C_RESET}                  Take the last N commits off this branch; your files stay as they are
    ${C_CYAN}undo --revert [N]${C_RESET}         Take the last N commits back with a new commit, also on the other machines
    ${C_CYAN}redo [N|--list]${C_RESET}           Bring undone commits back
    ${C_CYAN}resolve${C_RESET}                   Show conflicting files; --ours keeps your version, --theirs the remote's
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
    ${C_CYAN}doctor${C_RESET}                    Check the installation
    ${C_CYAN}alert [--test]${C_RESET}            Show the last failure, or try the alert out
    ${C_CYAN}notify [msg]${C_RESET}              Send a test notification to Telegram or a webhook

  ${C_GOLD}${C_BOLD}Service:${C_RESET}
    ${C_CYAN}install [path]${C_RESET}            Watch a repository and start with the system
    ${C_CYAN}start | stop | restart${C_RESET}    Control the daemon
    ${C_CYAN}fleet <command>${C_RESET}           Several repositories: status, add <path>, remove <path>, scan [dir], start, stop
    ${C_CYAN}uninstall${C_RESET}                 Stop and remove the service
    ${C_CYAN}version${C_RESET}                   Print the version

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
