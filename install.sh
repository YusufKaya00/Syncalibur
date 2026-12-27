#!/usr/bin/env bash
# ==============================================================================
# Syncalibur One-Liner Public Installer (install.sh)
# ------------------------------------------------------------------------------
# Install or update Syncalibur, and sync the repository you name:
#   curl -fsSL https://raw.githubusercontent.com/YusufKaya00/Syncalibur/main/install.sh | bash -s -- /path/to/repo
#
# Without a path it syncs the git repository you are in; outside of one it only installs the command:
#   curl -fsSL https://raw.githubusercontent.com/YusufKaya00/Syncalibur/main/install.sh | bash
#
#   SYNCALIBUR_HOME       install folder (default: ~/Syncalibur)
#   SYNCALIBUR_REPO_URL   clone from somewhere else
# ==============================================================================

set -euo pipefail

ORIGINAL_PATH="${PATH}"
export PATH="${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"
for go_dir in /usr/local/go/bin "${HOME}/go/bin" "${HOME}/.local/go/bin" "${HOME}"/sdk/go*/bin /snap/bin; do
  [[ -d "${go_dir}" ]] && PATH="${PATH}:${go_dir}"
done

INSTALL_DIR="${SYNCALIBUR_HOME:-${HOME}/Syncalibur}"
[[ "${INSTALL_DIR}" == /* ]] || INSTALL_DIR="$(pwd)/${INSTALL_DIR}"
INSTALL_DIR="${INSTALL_DIR%/}"
BIN_DIR="${HOME}/.local/bin"
REPO_URL="${SYNCALIBUR_REPO_URL:-https://github.com/YusufKaya00/Syncalibur.git}"

C_RESET=$'\033[0m'
C_BOLD=$'\033[1m'
C_GOLD=$'\033[38;2;245;194;66m'
C_CYAN=$'\033[38;2;56;189;248m'
C_GREEN=$'\033[38;2;52;211;153m'
C_SLATE=$'\033[38;2;148;163;184m'
if [[ -n "${NO_COLOR+x}" || ! -t 1 ]]; then
  C_RESET='' C_BOLD='' C_GOLD='' C_CYAN='' C_GREEN='' C_SLATE=''
fi

NEW_DIR=""
cleanup() {
  # Only ever the temporary clone made below
  if [[ -n "${NEW_DIR}" ]]; then rm -rf "${NEW_DIR}"; fi
}

fail() {
  printf '✕ %s\n' "$1" >&2
  shift
  if (( $# )); then printf '  %s\n' "$@" >&2; fi
  exit 1
}

go_hint() {
  case "$(uname -s 2>/dev/null)" in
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

# build_engine <folder>: replaces bin/syncalibur only by a build that works
build_engine() {
  local dir="$1" ext="" out new
  case "$(uname -s 2>/dev/null)" in MINGW* | MSYS* | CYGWIN*) ext=".exe" ;; esac
  new="${dir}/bin/syncalibur.install$$${ext}"
  mkdir -p "${dir}/bin"
  if ! out="$(cd "${dir}" && { go build -ldflags="-s -w" -o "${new}" ./cmd/syncalibur-engine 2>/dev/null \
    || go build -buildvcs=false -ldflags="-s -w" -o "${new}" ./cmd/syncalibur-engine; } 2>&1)" \
    || ! "${new}" version >/dev/null 2>&1; then
    rm -f "${new}"
    printf '▲ Building the engine with %s failed:\n' "$(go version 2>/dev/null || echo go)" >&2
    printf '%s\n' "${out:-the new engine did not start}" | head -n 15 | sed 's/^/    /' >&2
    return 1
  fi
  if ! mv -f "${new}" "${dir}/bin/syncalibur${ext}" 2>/dev/null; then
    mv -f "${dir}/bin/syncalibur${ext}" "${dir}/bin/syncalibur.old${ext}" 2>/dev/null || true
    mv -f "${new}" "${dir}/bin/syncalibur${ext}" || { rm -f "${new}"; return 1; }
  fi
  ln -sf "syncalibur${ext}" "${dir}/bin/syncalibur-engine${ext}" 2>/dev/null || true
  printf '  %s✓ Built the engine%s\n' "${C_GREEN}" "${C_RESET}"
}

fresh_install() {
  local parent
  if [[ -e "${INSTALL_DIR}" && ! -d "${INSTALL_DIR}" ]]; then
    fail "'${INSTALL_DIR}' exists and is not a folder."
  fi
  if [[ -d "${INSTALL_DIR}" && -n "$(ls -A "${INSTALL_DIR}")" ]]; then
    fail "'${INSTALL_DIR}' already exists and is not a Syncalibur clone, so nothing was touched." \
      "Move it away, or install somewhere else: SYNCALIBUR_HOME=/other/folder"
  fi
  printf '  %s✦ Cloning Syncalibur into %s...%s\n' "${C_CYAN}" "${INSTALL_DIR}" "${C_RESET}"
  parent="$(dirname "${INSTALL_DIR}")"
  mkdir -p "${parent}"
  NEW_DIR="$(mktemp -d "${parent}/.syncalibur-install.XXXXXX")"
  git clone --quiet --depth 1 -- "${REPO_URL}" "${NEW_DIR}/clone" || fail "Could not download Syncalibur (git's message is above). Nothing was installed."
  if (( HAVE_GO )); then build_engine "${NEW_DIR}/clone" || BUILD_FAILED=1; fi
  # Only works when it is empty
  if [[ -d "${INSTALL_DIR}" ]]; then rmdir "${INSTALL_DIR}"; fi
  mv "${NEW_DIR}/clone" "${INSTALL_DIR}"
}

update_install() {
  local old new ext=""
  case "$(uname -s 2>/dev/null)" in MINGW* | MSYS* | CYGWIN*) ext=".exe" ;; esac
  if [[ ! -f "${INSTALL_DIR}/syncalibur.sh" || ! -d "${INSTALL_DIR}/cmd/syncalibur-engine" ]]; then
    fail "'${INSTALL_DIR}' is a different git repository, so nothing was touched." \
      "Install somewhere else: SYNCALIBUR_HOME=/other/folder"
  fi
  printf '  %s⟳ Updating Syncalibur in %s...%s\n' "${C_CYAN}" "${INSTALL_DIR}" "${C_RESET}"
  old="$(git -C "${INSTALL_DIR}" rev-parse HEAD)"
  # --ff-only: no merge, no rebase, no stash. It either works or changes nothing
  if ! git -C "${INSTALL_DIR}" pull --quiet --ff-only; then
    printf '▲ Could not update (git'\''s message is above). Kept the current version %s.\n' "${old:0:7}" >&2
    UPDATE_FAILED=1
    # The version that is there still needs an engine
    if (( HAVE_GO )) && [[ ! -x "${INSTALL_DIR}/bin/syncalibur${ext}" ]]; then
      build_engine "${INSTALL_DIR}" || BUILD_FAILED=1
    fi
    return 0
  fi
  new="$(git -C "${INSTALL_DIR}" rev-parse HEAD)"
  if (( HAVE_GO )); then
    build_engine "${INSTALL_DIR}" && { printf '  %s✓ Now at %s%s\n' "${C_GREEN}" "${new:0:7}" "${C_RESET}"; return 0; }
  elif [[ ! -x "${INSTALL_DIR}/bin/syncalibur${ext}" ]] || git -C "${INSTALL_DIR}" diff --quiet "${old}" "${new}" -- cmd go.mod; then
    return 0
  else
    printf '▲ The new version needs its engine rebuilt, and Go is not installed: %s\n' "$(go_hint)" >&2
  fi
  # A new script with an old engine is a combination nobody tested. --keep leaves local edits alone
  UPDATE_FAILED=1
  if [[ "${old}" == "${new}" ]]; then
    BUILD_FAILED=1
  elif git -C "${INSTALL_DIR}" reset --quiet --keep "${old}"; then
    # The old sources were just written again, which would make the old engine look outdated
    if [[ -x "${INSTALL_DIR}/bin/syncalibur${ext}" ]]; then touch "${INSTALL_DIR}/bin/syncalibur${ext}"; else BUILD_FAILED=1; fi
    printf '▲ Went back to the version that worked (%s).\n' "${old:0:7}" >&2
  fi
}

# Makes 'syncalibur' findable in new terminals of the user's own shell
setup_path() {
  local rc line="export PATH=\"\$HOME/.local/bin:\$PATH\""
  case ":${ORIGINAL_PATH}:" in *":${BIN_DIR}:"*) return 0 ;; esac
  case "$(basename "${SHELL:-bash}")" in
    zsh) rc="${ZDOTDIR:-${HOME}}/.zshrc" ;;
    fish)
      rc="${XDG_CONFIG_HOME:-${HOME}/.config}/fish/conf.d/syncalibur.fish"
      line='fish_add_path "$HOME/.local/bin"'
      ;;
    bash)
      rc="${HOME}/.bashrc"
      # macOS terminals start login shells, which read this one
      if [[ "$(uname -s)" == Darwin* ]]; then rc="${HOME}/.bash_profile"; fi
      ;;
    *) rc="${HOME}/.profile" ;;
  esac
  if ! grep -qE '^[^#]*\.local/bin' "${rc}" 2>/dev/null; then
    mkdir -p "$(dirname "${rc}")"
    if printf '\n# Syncalibur CLI\n%s\n' "${line}" >> "${rc}"; then
      printf '  %s✓ Added ~/.local/bin to PATH in %s%s\n' "${C_GREEN}" "${rc}" "${C_RESET}"
    fi
  fi
  PATH_LINE="${line}"
}

# In a function that runs on the last line, so a download that breaks off halfway does nothing
main() {
  local target="" force="" arg script current configured
  for arg in "$@"; do
    case "${arg}" in
      --force) force="--force" ;;
      -h | --help) printf 'Usage: install.sh [--force] [/path/to/repo]\n'; exit 0 ;;
      -*) fail "Unknown option '${arg}'." "Usage: install.sh [--force] [/path/to/repo]" ;;
      *) if [[ -z "${target}" ]]; then target="${arg}"; fi ;;
    esac
  done

  printf '\n%s%s◈ S Y N C A L I B U R   I N S T A L L E R%s\n' "${C_GOLD}" "${C_BOLD}" "${C_RESET}"
  printf '%sKeeps git repositories in sync in the background%s\n\n' "${C_SLATE}" "${C_RESET}"

  command -v git >/dev/null 2>&1 || fail "Git is required but not installed."
  export GIT_TERMINAL_PROMPT=0
  HAVE_GO=0 BUILD_FAILED=0 UPDATE_FAILED=0 PATH_LINE=""
  if command -v go >/dev/null 2>&1; then HAVE_GO=1; fi
  trap cleanup EXIT

  # Asked while the current folder is still the user's
  current="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE

  if [[ -d "${INSTALL_DIR}/.git" ]]; then update_install; else fresh_install; fi

  script="${INSTALL_DIR}/syncalibur.sh"
  chmod +x "${script}"
  mkdir -p "${BIN_DIR}"
  ln -sf "${script}" "${BIN_DIR}/syncalibur"
  printf '  %s✓ Linked the command: %s/syncalibur%s\n' "${C_GREEN}" "${BIN_DIR}" "${C_RESET}"
  setup_path

  if (( ! HAVE_GO )); then
    printf '\n▲ Go is not installed. The secret scan is written in Go, so it can'\''t run,\n' >&2
    printf '  and Syncalibur holds all commits back until it can. Install Go: %s\n' "$(go_hint)" >&2
  elif (( BUILD_FAILED )); then
    printf '\n▲ Without the engine there is no secret scan, so commits are held back until it builds.\n' >&2
  fi

  if [[ -z "${target}" ]]; then
    configured="$(sed -n 's/^[[:space:]]*SYNCALIBUR_REPO_PATH="\(.*\)"[[:space:]]*$/\1/p' "${INSTALL_DIR}/syncalibur.env" 2>/dev/null | tail -n 1 || true)"
    if [[ -n "${configured}" && "${configured}" != "." ]]; then
      # Running the installer again to update must not switch to whatever folder the terminal is in
      printf '\n  Still syncing: %s\n  Use the new version now: %s%s restart%s\n' "${configured}" "${C_CYAN}" "${PATH_LINE:+${BIN_DIR}/}syncalibur" "${C_RESET}"
    elif [[ -n "${current}" && ! "${current}" -ef "${INSTALL_DIR}" && ! "${current}" -ef "${HOME}" && "${current}" != "/" && "${HOME}" != "${current}/"* ]]; then
      target="${current}"
    else
      printf '\n  Nothing is synced yet. Choose a repository:\n    %s%s install /path/to/your/repo%s\n' "${C_CYAN}" "${PATH_LINE:+${BIN_DIR}/}syncalibur" "${C_RESET}"
    fi
  fi

  if [[ -n "${PATH_LINE}" ]]; then
    printf '\n  This terminal doesn'\''t know the command yet. Open a new one, or run:\n    %s%s%s\n' "${C_CYAN}" "${PATH_LINE}" "${C_RESET}"
  fi

  if [[ -n "${target}" ]]; then
    # ${force:+...}: an empty argument would be taken for a path
    "${script}" install ${force:+"${force}"} "${target}" </dev/null
  fi
  printf '\n'
  if (( UPDATE_FAILED )); then
    printf '▲ Finished, but the update itself did not work; see above.\n' >&2
    return 1
  fi
}

main "$@"
