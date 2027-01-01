#!/usr/bin/env bash
# Config, engine build, daemon lifecycle, service, fleet, alerts and status. See tests/sandbox.sh for options.
source "$(dirname "${BASH_SOURCE[0]}")/sandbox.sh"

# ------------------------------------------------------------------ config

test_config_untrusted_remote() {
  app; repo "${S}/r"; config "${S}/r"; cd "${S}/r" || die cd
  git remote add origin "${S}/o.git"
  git remote add backup "${S}/b.git"
  local out bad
  for bad in "--receive-pack=touch ${S}/pwned;false" "git://127.0.0.1:1/evil.git" "../evil" "nosuch"; do
    printf 'REMOTE="%s"\n' "${bad}" > .syncalibur
    out="$(in_script 'echo "remote=$(get_remote)"' 2>&1)"
    expect "REMOTE=${bad} was accepted" has "${out}" "remote=origin"
    expect "no warning for ${bad}" has "${out}" "REMOTE must be"
  done
  echo 'REMOTE=backup' > .syncalibur
  expect "an existing remote was refused" has "$(in_script 'echo "remote=$(get_remote)"' 2>&1)" "remote=backup"
}

test_config_repo_allow_list() {
  app; repo "${S}/r"; config "${S}/r"; cd "${S}/r" || die cd
  cat > .syncalibur <<'EOT'
MODE=manual
SYNCALIBUR_PULL_INTERVAL=77
PULL_INTERVAL=78
SYNCALIBUR_SENSITIVE_PATTERNS=""
SYNCALIBUR_AUTO_CREATE_REMOTE=true
SYNCALIBUR_REPO_VISIBILITY=public
SYNCALIBUR_SERVICE_NAME=other
SYNCALIBUR_PUSH_TIMEOUT=1
SYNCALIBUR_SECRET_SHIELD=false
SYNCALIBUR_WEBHOOK_URL=http://127.0.0.1:1/x
EOT
  local out
  out="$(in_script 'echo "[${MODE} ${PULL_INTERVAL} ${AUTO_CREATE_REMOTE} ${REPO_VISIBILITY} ${SERVICE_NAME} ${PUSH_TIMEOUT} ${WEBHOOK_URL}]"
    echo "patterns=${#SENSITIVE_PATTERNS[@]}"; are_shields_disabled && echo shields-off' 2>/dev/null)"
  expect "settings" has "${out}" "[manual 78 false private syncalibur-a 120 ]"
  expect "patterns were emptied" lacks "${out}" "patterns=0"
  expect "the shield was switched off" lacks "${out}" "shields-off"
}

test_config_values() {
  app; repo "${S}/r"; config "${S}/r"
  printf '%s\r\n' 'SYNCALIBUR_REMOTE=   # leave empty' 'SYNCALIBUR_OLLAMA_MODEL="a:b" # was "c"' \
    "export SYNCALIBUR_SERVICE_NAME='x y#z'   # note" 'SYNCALIBUR_WEBHOOK_URL=http://h/p?a=b#frag # note' \
    'SYNCALIBUR_MODE=manual' 'SYNCALIBUR_MODE=autopilot' >> "${SYNCALIBUR_CONFIG}"
  cd "${S}/r" || die cd
  local out
  out="$(in_script 'echo "[${REMOTE_OVERRIDE}|${OLLAMA_MODEL}|${SERVICE_NAME}|${WEBHOOK_URL}|${MODE}]"' 2>&1)"
  expect "values" has "${out}" "[|a:b|x y#z|http://h/p?a=b#frag|manual]"
  expect "no word about the second MODE" has "${out}" "'SYNCALIBUR_MODE' is already set further up"
}

test_config_bad_numbers() {
  app; repo "${S}/r"; config "${S}/r" SYNCALIBUR_PUSH_TIMEOUT=0 SYNCALIBUR_MAX_FILE_SIZE_MB=0
  printf 'POLL_INTERVAL=fast\nDEBOUNCE_WAIT=08\n' > "${S}/r/.syncalibur"
  cd "${S}/r" || die cd
  local out
  out="$(in_script 'echo "[${POLL_INTERVAL} ${DEBOUNCE_WAIT} ${PUSH_TIMEOUT} ${MAX_FILE_SIZE_MB}]"' 2>&1)"
  expect "values" has "${out}" "[3 8 0 0]"
  expect "one warning" test "$(grep -c "POLL_INTERVAL='fast'" <<< "${out}")" -eq 1
  sc start || die "the daemon did not start"
  expect "not running" running "${S}/r"
  expect "the daemon's log does not say it" grep -qF "POLL_INTERVAL='fast'" "${S}/r/.git/syncalibur.log"
}

test_config_repo_may_be_stricter() {
  app; repo "${S}/r"; config "${S}/r" SYNCALIBUR_MAX_FILE_SIZE_MB=5; cd "${S}/r" || die cd
  local out show='echo "[${MAX_FILE_SIZE_MB}]"; for f in x.private notes/diary/a.md .env ok.md; do block_reason "$f" > /dev/null && echo "held $f"; done'
  printf 'MAX_FILE_SIZE_MB=1\nSENSITIVE_PATTERNS="*.private diary"\n' > .syncalibur
  out="$(in_script "${show}" 2>&1)"
  expect "smaller: ${out}" test "${out}" = $'[1]\nheld x.private\nheld notes/diary/a.md\nheld .env'
  printf 'SYNCALIBUR_MAX_FILE_SIZE_MB=99\n' > .syncalibur
  expect "larger" has "$(in_script "${show}" 2>&1)" "[5]"
  printf 'SYNCALIBUR_MAX_FILE_SIZE_MB=0\n' > .syncalibur
  expect "no limit" has "$(in_script "${show}" 2>&1)" "[5]"
}

test_config_example_is_quiet() {
  app; repo "${S}/r"; cd "${S}/r" || die cd
  local err
  err="$(sc version 2>&1 >/dev/null)"
  expect "warnings with the shipped config: ${err}" test -z "${err}"
  expect "the config is readable by others" test "$(file_mode "${APP}/syncalibur.env")" = 600
}

# ------------------------------------------------------------------ start-up of the script

test_old_bash_uses_newer_one() {
  app
  stub bash 'if [[ "$1" == "-c" ]]; then exit 0; fi; echo "newer bash runs: $*"'
  # Pretend every bash is too old; the first candidates are the system's, the stub is in HOME
  sed_in_place 's/BASH_VERSINFO\[0\]:-0} < 4/BASH_VERSINFO[0]:-0} < 99/' "${APP}/syncalibur.sh"
  expect "not re-run" has "$(/bin/bash "${APP}/syncalibur.sh" status 'a b' 2>&1)" "newer bash runs: ${APP}/syncalibur.sh status a b"
}

test_symlink_chain() {
  app; mkdir "${S}/l1" "${S}/l2"
  ln -s ../app/syncalibur.sh "${S}/l1/x"
  ln -s ../l1/x "${S}/l2/y"
  sed_in_place 's/^SCRIPT_DIR=.*/&; echo "dir=${SCRIPT_DIR}"/' "${APP}/syncalibur.sh"
  expect "install folder" has "$(bash "${S}/l2/y" --help)" "dir=${APP}"$'\n'
}

test_version_is_not_the_projects() {
  app; repo "${S}/r"; config "${S}/r"; cd "${S}/r" || die cd
  git tag v99.9.9
  rm -rf "${APP:?}/bin" "${APP:?}/cmd"
  expect "the project's tag" lacks "$(sc version 2>&1; sc --help)" "v99.9.9"
  # An unpacked copy inside somebody's repository
  mkdir vendor && mv "${APP}" vendor/app && APP="${S}/r/vendor/app"
  expect "the outer project's tag" lacks "$(sc --help)" "v99.9.9"
}

test_engine_survives_failed_build() {
  app; repo "${S}/r"; config "${S}/r"; cd "${S}/r" || die cd
  echo 'broken(' > "${APP}/cmd/syncalibur-engine/zz.go"
  local before
  before="$(cksum < "${APP}/bin/syncalibur")"
  sc version >/dev/null 2>&1
  expect "the working engine is gone" test "$(cksum < "${APP}/bin/syncalibur")" = "${before}"
  expect "no reason kept" grep -q "zz.go" "${APP}/bin/.build-failed"
  # Not again for every command
  stub go 'echo x >> "$HOME/go-calls"; exit 1'
  sc version >/dev/null 2>&1
  expect "built again without a change" test ! -e "${HOME}/go-calls"
  expect "doctor is silent about it" has "$(sc doctor 2>&1)" "Older than its source"
}

test_engine_rebuilt_for_any_source() {
  app; repo "${S}/r"; config "${S}/r"; cd "${S}/r" || die cd
  touch_ago 3600 "${APP}/bin/syncalibur"
  touch "${APP}/cmd/syncalibur-engine/watch.go"
  touch_ago 7200 "${APP}/cmd/syncalibur-engine/main.go"
  stub go "echo x >> \"\$HOME/go-calls\"; exec $(command -v go) \"\$@\""
  local _
  for _ in 1 2 3; do sc version >/dev/null 2>&1 & done
  wait
  expect "not rebuilt" test "${APP}/bin/syncalibur" -nt "${APP}/cmd/syncalibur-engine/watch.go"
  expect "$(wc -l < "${HOME}/go-calls") builds instead of 1" test "$(wc -l < "${HOME}/go-calls")" -eq 1
  expect "leftovers in bin" test -z "$(find "${APP}/bin" -name '*.new.*' -o -name '.build*')"
}

# ------------------------------------------------------------------ daemon identity

test_stale_pid_file() {
  app; repo "${S}/r"; config "${S}/r"
  bash -c 'sleep 60; :' &
  local victim=$!
  echo "${victim}" > "${S}/r/.git/syncalibur.pid"
  expect "status" has "$(sc status --static 2>&1)" "OFFLINE"
  sc stop
  expect "stop killed a stranger" kill -0 "${victim}"
  echo "${victim}" > "${S}/r/.git/syncalibur.pid"
  sc start || die "start refused"
  expect "not running" running "${S}/r"
  sc stop || die "stop"
  expect "still running" not running "${S}/r"
  expect "stop killed a stranger" kill -0 "${victim}"
}

start_status_stop() {
  local out
  sc start || die "start failed"
  out="$(sc status --static 2>&1)"
  expect "status" has "${out}" "ONLINE"
  out="$(sc start 2>&1)"
  expect "second start" has "${out}" "already running"
  sc stop || die "stop failed"
  sleep 0.5
  expect "status after stop" has "$(sc status --static 2>&1)" "OFFLINE"
  expect "processes left" test -z "$(pgrep_daemon)"
}

pgrep_daemon() {
  local pid cmdline
  for pid in $(sandbox_pids); do
    if [[ -r "/proc/${pid}/cmdline" ]]; then
      cmdline="$(tr '\0' ' ' 2>/dev/null < "/proc/${pid}/cmdline")"
    else
      cmdline="$(ps -ww -o args= -p "${pid}" 2>/dev/null || true)"
    fi
    [[ "${cmdline}" == *"syncalibur.sh run"* ]] && echo "${pid}"
  done
}

test_without_ps() {
  # Without ps, process inspection relies on /proc or flock (Linux containers); stock macOS ships /bin/ps and has neither
  [[ -d /proc ]] || command -v flock >/dev/null 2>&1 || return 0
  app; repo "${S}/r"; config "${S}/r"
  path_without ps pgrep pkill
  start_status_stop
}

test_without_flock() {
  app; repo "${S}/r"; config "${S}/r"
  path_without flock
  sleep 60 &
  local victim=$!
  echo "${victim}" > "${S}/r/.git/syncalibur.pid"
  start_status_stop
  expect "a stranger was killed" kill -0 "${victim}"
}

test_supervisor_killed() {
  app; repo "${S}/r"; config "${S}/r"
  sc start || die start
  local sup bash_pid
  sup="$(cat "${S}/r/.git/syncalibur.pid")"
  bash_pid="$(ps -A -o pid=,ppid= | awk -v p="${sup}" '$2 == p { print $1; exit }')"
  # Stopped, so that it can't notice and end by itself
  kill -STOP "${bash_pid}"
  kill -9 "${sup}"
  expect "status hides the running daemon" has "$(sc status --static 2>&1)" "ONLINE"
  kill -CONT "${bash_pid}"
  sc stop || die "stop failed"
  expect "still running" not running "${S}/r"
  sc start || die "start after that failed"
}

test_daemon_of_older_version() {
  app; repo "${S}/r"; config "${S}/r"
  sc start || die start
  # Older versions wrote only the PID file, and killing the supervisor left nothing that names the daemon
  local sup
  sup="$(cat "${S}/r/.git/syncalibur.pid")"
  rm "${S}/r/.git/syncalibur.daemon"
  expect "status" has "$(sc status --static 2>&1)" "ONLINE (PID ${sup})"
  if command -v flock >/dev/null 2>&1 && [[ -d /proc/self/fd ]]; then
    rm "${S}/r/.git/syncalibur.pid"
  fi
  sc stop || die "stop failed"
  expect "still running" not running "${S}/r"
}

test_unidentified_lock_holder_is_left_alone() {
  command -v flock >/dev/null 2>&1 || return 0
  app; repo "${S}/r"; config "${S}/r"
  # The command line has no "syncalibur" in it
  (cd "${S}/r/.git" && exec 9> syncalibur.lock && flock 9 && exec sleep 60) &
  wait_for 5 lock running "${S}/r"
  local out rc=0
  out="$(sc restart 2>&1)" || rc=$?
  expect "restart claims success: ${out}" test "${rc}" -ne 0
  expect "message" has "${out}" "left alone"
  expect "the lock holder was killed" running "${S}/r"
}

PORT=""
serve() {
  git init -q --bare "${S}/srv/r.git"
  PORT=$(( 20000 + RANDOM % 30000 ))
  git daemon --reuseaddr --listen=127.0.0.1 --port="${PORT}" --base-path="${S}/srv" --export-all --enable=receive-pack \
    "${S}/srv" >/dev/null 2>&1 &
  wait_for 5 "git daemon" git ls-remote "git://127.0.0.1:${PORT}/r.git" >/dev/null 2>&1
}

test_restart_during_push() {
  app; repo "${S}/r"; config "${S}/r"
  mkdir -p "${S}/srv"; serve
  git -C "${S}/r" remote add origin "git://127.0.0.1:${PORT}/r.git"
  printf '#!/bin/sh\ntouch "%s/pushing"\nsleep 40\n' "${S}" > "${S}/r/.git/hooks/pre-push"
  chmod +x "${S}/r/.git/hooks/pre-push"
  sc start || die start
  wait_for 20 "the push" test -e "${S}/pushing"
  local old
  old="$(cat "${S}/r/.git/syncalibur.pid")"
  sc restart || die "restart failed"
  expect "same daemon" test "$(cat "${S}/r/.git/syncalibur.pid")" != "${old}"
  sleep 3
  expect "$(daemon_count) daemons" test "$(daemon_count)" -eq 1
  expect "status" has "$(sc status --static 2>&1)" "ONLINE"
}

test_log_lines_once() {
  app; repo "${S}/r"; config "${S}/r"
  # As launchd services of older versions do
  (cd "${S}/r" && exec bash "${APP}/syncalibur.sh" run >> .git/syncalibur.log 2>&1) &
  wait_for 15 "log" grep -q "Poll:" "${S}/r/.git/syncalibur.log"
  expect "logged twice" test "$(grep -c "Syncalibur started" "${S}/r/.git/syncalibur.log")" -eq 1
  # An inherited JOURNAL_STREAM from a parent service (e.g. CI runner) must not silence piped stdout
  local out rc=0
  out="$(cd "${S}/r" && JOURNAL_STREAM=999:999 bash "${APP}/syncalibur.sh" run 2>&1 < /dev/null)" || rc=$?
  expect "second daemon exited 0" test "${rc}" -ne 0
  expect "stale JOURNAL_STREAM silenced output" has "${out}" "Another Syncalibur instance"
}

test_start_with_hanging_ssh() {
  app; repo "${S}/r"; config "${S}/r"
  git -C "${S}/r" remote add origin git@github.com:someone/r.git
  stub ssh 'exec sleep 300'
  sc start || die start
  wait_for 14 "the first log line" grep -q "Syncalibur started" "${S}/r/.git/syncalibur.log"
}

# ------------------------------------------------------------------ identity

test_status_leaves_config_alone() {
  app; repo "${S}/r"; config "${S}/r"
  printf '[user]\n\tuseConfigOnly = true\n' > "${HOME}/.gitconfig"
  local before
  before="$(cat "${S}/r/.git/config")"
  expect "author" has "$(sc status --static 2>&1)" "not set"
  sc doctor >/dev/null 2>&1
  expect "the repository's config changed" test "$(cat "${S}/r/.git/config")" = "${before}"
  sc start || die start
  wait_for 10 "daemon start" grep -q "Identity:" "${S}/r/.git/syncalibur.log"
  local mail
  mail="$(git -C "${S}/r" config user.email)"
  expect "the daemon has no identity to commit with" test -n "${mail}"
  expect "somebody else's address: ${mail}" lacks "${mail}" "noreply.github.com"
}

# ------------------------------------------------------------------ alerts

# The engine is replaced by one that writes down what it is asked to send
record_webhooks() {
  mv "${APP}/bin/syncalibur" "${APP}/bin/real"
  printf '#!/bin/bash\nif [[ "$1" == webhook ]]; then shift; line="$(printf "%%s" "$*" | tr "\\n" " ")"; printf "%%s\\n" "${line}" >> "%s/sent"; exit 0; fi\nexec "%s/bin/real" "$@"\n' \
    "${S}" "${APP}" > "${APP}/bin/syncalibur"
  chmod +x "${APP}/bin/syncalibur"
}

sent() {
  sleep 0.3
  grep -c "^[^ ]* $1 " "${S}/sent" 2>/dev/null || true
}

test_alert_once_recovery_once() {
  app; repo "${S}/r"; config "${S}/r" SYNCALIBUR_WEBHOOK_URL=http://127.0.0.1:9/x; cd "${S}/r" || die cd
  record_webhooks
  in_script 'clear_sync_failure; trigger_failure_alert "GIT PUSH (origin/main)" "rejected" "x"; clear_sync_failure' || die run
  expect "$(sent failure) failures, $(sent recovery) recoveries" test "$(sent failure)-$(sent recovery)" = 1-1

  : > "${S}/sent"
  in_script 'for i in 1 2 3 4 5; do trigger_failure_alert "BIDIRECTIONAL SYNC (CONFLICT)" "conflict in a.md" "d"; done' || die run
  in_script 'trigger_failure_alert "BIDIRECTIONAL SYNC (CONFLICT)" "conflict in a.md" "d"' || die run
  expect "same failure sent $(sent failure) times" test "$(sent failure)" -eq 1
  in_script 'trigger_failure_alert "BIDIRECTIONAL SYNC (CONFLICT)" "conflict in b.md" "d"' || die run
  expect "a different failure was not sent" test "$(sent failure)" -eq 2

  # The remote this repository doesn't have keeps the daemon from recovering by itself
  : > .git/syncalibur.pause
  sc restart >/dev/null 2>&1
  expect "restart announced a recovery" test "$(sent recovery)" -eq 0
  sc stop >/dev/null 2>&1
  in_script 'clear_sync_failure; clear_sync_failure' || die run
  expect "$(sent recovery) recoveries" test "$(sent recovery)" -eq 1

  # Six hours later it is worth a reminder
  in_script 'trigger_failure_alert "GIT PUSH (o)" "rejected" "d"' || die run
  sed_in_place 's/^[0-9]*|open/1000|open/' .git/syncalibur.alert_sent
  in_script 'trigger_failure_alert "GIT PUSH (o)" "rejected" "d"' || die run
  expect "no reminder" test "$(sent failure)" -eq 4
}

test_alert_has_no_file_contents() {
  app; repo "${S}/r"; config "${S}/r" SYNCALIBUR_WEBHOOK_URL=http://127.0.0.1:9/x; cd "${S}/r" || die cd
  record_webhooks
  in_script 'trigger_failure_alert "SYNTAX HOLD (PUSH BLOCKED)" "Incomplete syntax in a.sh: my private line" "a.sh: line 2: my private line"
    trigger_failure_alert "SYNTAX HOLD (PUSH BLOCKED)" "Incomplete syntax in a.sh: my private line and more" "x"
    trigger_failure_alert "GIT COMMIT" "git commit failed for x" "hook says: my private line"' || die run
  expect "$(sent failure) messages" test "$(sent failure)" -eq 2
  expect "a source line was sent" not grep -q private "${S}/sent"
  expect "the file name is missing; sent: $(cat "${S}/sent" 2>/dev/null)" grep -qF 'a.sh' "${S}/sent"
}

test_masking() {
  app; repo "${S}/r"; config "${S}/r"; cd "${S}/r" || die cd
  local a="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" t
  export RAW
  for t in "https://u:hunter2@h/r" "ssh://u:hunter2@h/r" "gh""o_${a}" "gh""p_${a}" "gl""pat-${a}" "sk_""live_${a}" "xox""b-1-${a}" \
    "AK""IA${a:0:16}" "Authorization: Basic ${a}" "password=hunter2" "api_key: ${a}" "sk""-${a}" "12345678:${a}"; do
    RAW="fatal ${t} end"
    t="$(in_script 'mask_sensitive_text "${RAW}"' 2>/dev/null)"
    expect "not masked: ${RAW} -> ${t}" lacks "${t}" "hunter2"
    expect "not masked: ${RAW} -> ${t}" lacks "${t}" "AAAAAAAA"
    expect "too much masked: ${RAW} -> ${t}" test "${t:0:6}${t: -4}" = "fatal  end"
  done
  RAW="fatal: unable to access 'https://github.com/a/b.git/': Could not resolve host"
  expect "changed harmless text" test "$(in_script 'mask_sensitive_text "${RAW}"' 2>/dev/null)" = "${RAW}"
}

test_notify_without_engine() {
  app; repo "${S}/r"; config "${S}/r" SYNCALIBUR_WEBHOOK_URL=http://127.0.0.1:9/x; cd "${S}/r" || die cd
  rm -rf "${APP:?}/bin" "${APP:?}/cmd"
  local out rc=0
  out="$(sc notify 'he said "hi" \ there' 2>&1)" || rc=$?
  expect "rc ${rc}" test "${rc}" -ne 0
  expect "claims delivery" lacks "${out}" "delivered"
  stub curl 'cat > "$HOME/curl-config"; while (( $# )); do [[ "$1" == --data-raw ]] && printf "%s" "$2" > "$HOME/body"; shift; done; exit 0'
  out="$(sc notify 'he said "hi" \ there' 2>&1)" || die "notify failed: ${out}"
  expect "message" has "${out}" "delivered"
  expect "address" grep -q '127.0.0.1:9' "${HOME}/curl-config"
  python3 -c 'import json,sys; assert "he said \"hi\" \\ there" in json.load(open(sys.argv[1]))["text"]' "${HOME}/body" || die "body: $(cat "${HOME}/body")"
}

# ------------------------------------------------------------------ status

test_dashboard_shows_real_settings() {
  app; repo "${S}/r"; config "${S}/r" SYNCALIBUR_BIDIRECTIONAL=false; cd "${S}/r" || die cd
  local out
  echo MODE=manual > .syncalibur
  out="$(sc status --static 2>&1)"
  expect "mode" has "${out}" "⏸ manual"
  expect "mode" lacks "${out}" "⚡ autopilot"
  expect "direction" has "${out}" "One-way"
  expect "auto-repo" lacks "${out}" "Auto-Repo"
  expect "remote" has "${out}" "commits stay on this machine"
  expect "remote" lacks "${out}" "(in sync)"
  expect "popup" lacks "${out}" "✓ Alert Popup"
}

test_status_bad_argument() {
  app; repo "${S}/r"; config "${S}/r"; cd "${S}/r" || die cd
  local arg
  for arg in /nope nope --statik; do
    if sc status --static "${arg}" >/dev/null 2>&1; then die "status ${arg} worked"; fi
  done
  if run_timeout 5 bash "${APP}/syncalibur.sh" logs >/dev/null 2>&1; then die "logs worked without a log"; fi
  expect "logs created a log" test ! -e .git/syncalibur.log
}

test_completions_cover_commands() {
  app; repo "${S}/r"; config "${S}/r"
  in_script install_global_cli_and_completions
  # shellcheck disable=SC1091
  source "${HOME}/.local/share/bash-completion/completions/syncalibur"
  local cmd COMP_CWORD=1 COMP_WORDS
  for cmd in save push commit check undo redo tidy checkpoint shield mode hook watch prompt abort resolve release version fleet status; do
    COMP_WORDS=(syncalibur "${cmd}")
    _syncalibur_completions
    expect "no completion for ${cmd}" test "${COMPREPLY[0]:-}" = "${cmd}"
  done
  mkdir "${S}/my notes"
  COMP_WORDS=(syncalibur fleet add "${S}/my") COMP_CWORD=3
  _syncalibur_completions
  expect "folder" test "${COMPREPLY[0]:-}" = "${S}/my notes"
}

# ------------------------------------------------------------------ fleet

test_fleet_names() {
  app; repo "${S}/main"; config "${S}/main"
  export SYNCALIBUR_FLEET_LIST="${S}/repos.list"
  printf '# my list\n' > "${SYNCALIBUR_FLEET_LIST}"
  chmod 640 "${SYNCALIBUR_FLEET_LIST}"
  local n out
  local -a names=("my notes" "c#proj" "notes #1" "a+b" "[x]" "old [archive]" "oth.r" "other")
  for n in "${names[@]}"; do
    repo "${S}/f/${n}"
    sc fleet add "${S}/f/${n}" --mode=manual || die "add '${n}'"
    expect "mode of '${n}'" test "$(cd "${S}/f/${n}" && in_script 'resolve_current_repo_mode "${REPO_ROOT}"' 2>/dev/null)" = manual
    sc fleet add "${S}/f/${n}" >/dev/null || die "add '${n}' again"
  done
  expect "lines: $(cat "${S}/repos.list")" test "$(wc -l < "${S}/repos.list")" -eq 9
  out="$(sc fleet scan "${S}/f")"
  expect "scan found known repositories" has "${out}" "No new"
  sc fleet remove "${S}/f/oth.r" || die remove
  expect "removed the wrong one" grep -q "/other " "${S}/repos.list"
  if sc fleet remove "${S}/f/oth.r" 2>/dev/null; then die "removed a missing entry"; fi
  mv "${S}/f/a+b" "${S}/elsewhere"
  sc fleet remove "${S}/f/a+b" || die "remove a deleted folder"
  expect "still there" not grep -qF 'a+b' "${S}/repos.list"
  expect "comment lost" grep -q "# my list" "${S}/repos.list"
  expect "permissions" test "$(file_mode "${S}/repos.list")" = 640
}

test_fleet_add_checks() {
  app; repo "${S}/main"; config "${S}/main"; repo "${S}/x"
  export SYNCALIBUR_FLEET_LIST="${S}/repos.list"
  expect "typo accepted" not sc fleet add "${S}/typo dir"
  expect "typo created" test ! -e "${S}/typo dir"
  expect "unknown mode accepted" not sc fleet add "${S}/x" --mode=turbo
  expect "home accepted" not sc fleet add "${HOME}"
  expect "unknown remote accepted" not sc fleet add "${S}/x" --remote=nope
  expect "unknown command accepted" not sc fleet strat
  expect "list written" test ! -s "${S}/repos.list"
  sc fleet add "${S}/x" || die add
  expect "a mode nobody asked for: $(cat "${S}/repos.list")" test "$(cat "${S}/repos.list")" = "${S}/x"
  # So the global setting applies
  echo SYNCALIBUR_MODE=manual >> "${SYNCALIBUR_CONFIG}"
  expect "global mode" test "$(cd "${S}/x" && in_script 'resolve_current_repo_mode "${REPO_ROOT}"' 2>/dev/null)" = manual
  sc fleet add "${S}/x" --mode=developer || die "old mode name"
  expect "old name" grep -qF "${S}/x [mode=autopilot]" "${S}/repos.list"
  git -C "${S}/x" remote add origin "${S}/o.git"
  git -C "${S}/x" remote add upstream "${S}/u.git"
  sc fleet add "${S}/x" --remote upstream || die "remote"
  expect "entry: $(cat "${S}/repos.list")" grep -qxF "${S}/x [mode=autopilot] [remote=upstream]" "${S}/repos.list"
  expect "remote ignored" test "$(cd "${S}/x" && in_script get_remote 2>/dev/null)" = upstream
}

# A systemd that knows one service, for the repository in a.env
fake_systemd() {
  stub uname 'echo Linux'
  mkdir -p "${HOME}/.config/systemd/user"
  printf 'ExecStart=x\n' > "${HOME}/.config/systemd/user/syncalibur-a.service"
  stub systemctl "echo \"\$*\" >> '${S}/systemctl.log'
    case \"\$2\" in
      start | restart) env -u SYNCALIBUR_REPO_PATH SYNCALIBUR_BACKGROUND=1 nohup bash '${APP}/syncalibur.sh' run >/dev/null 2>&1 & ;;
      stop) kill \"\$(cat '${S}/main/.git/syncalibur.pid')\"; sleep 2 ;;
      is-active) [[ -e '${S}/main/.git/syncalibur.pid' ]] ;;
    esac"
}

test_fleet_start_with_service() {
  app; repo "${S}/main"; config "${S}/main"; repo "${S}/my notes"; repo "${S}/two"
  export SYNCALIBUR_FLEET_LIST="${S}/repos.list"
  fake_systemd
  sc fleet add "${S}/main"; sc fleet add "${S}/my notes"; sc fleet add "${S}/two"
  echo "${S}/gone" >> "${S}/repos.list"
  local out r
  out="$(sc fleet start 2>&1)"
  for r in main "my notes" two; do expect "no daemon for ${r}: ${out}" running "${S}/${r}"; done
  expect "service starts: $(cat "${S}/systemctl.log")" test "$(grep -c -- '--user start syncalibur-a' "${S}/systemctl.log")" -eq 1
  expect "missing folder" has "${out}" "Missing folder, skipped: ${S}/gone"
  expect "summary" has "${out}" "3 running, 1 not"
  sc fleet start >/dev/null 2>&1
  expect "$(daemon_count) daemons after a second start" test "$(daemon_count)" -eq 3
  sc fleet stop
  for r in main "my notes" two; do expect "still running: ${r}" not running "${S}/${r}"; done
}

# ------------------------------------------------------------------ service installation

test_start_and_stop_with_a_path() {
  app; repo "${S}/main"; config "${S}/main"; repo "${S}/other notes"; mkdir "${S}/plain"
  sc start "${S}/other notes" >/dev/null 2>&1
  expect "the named repository has no daemon" running "${S}/other notes"
  expect "the configured one was started" not running "${S}/main"
  sc stop "${S}/other notes" >/dev/null 2>&1
  expect "still running" not running "${S}/other notes"
  local bad
  for bad in "start --foo" "start ${S}/plain" "start ${S}/nowhere" "stop a b" "uninstall --foo" "uninstall ${S}/main"; do
    # shellcheck disable=SC2086
    sc ${bad} >/dev/null 2>&1
    expect "'${bad}' is accepted" test $? -eq 2
  done
}

test_vanished_repository_leaves_nothing_behind() {
  app; repo "${S}/r"; config "${S}/r"
  in_script 'mv "${REPO_ROOT}" "${REPO_ROOT}.away"; record_push_state FAILED x; record_sync_failure a b c origin main; ensure_go_engine'
  expect "a lone .git folder was created" not test -e "${S}/r"
}

test_install_cron() {
  app; repo "${S}/r"
  stub uname 'echo Linux'
  echo '@reboot x start # syncalibur:syncalibur-work' > "${HOME}/crontab"
  sc install "${S}/r" >/dev/null || die "install failed"
  expect "not running" running "${S}/r"
  expect "own line" grep -q '# syncalibur:syncalibur$' "${HOME}/crontab"
  expect "autostart" has "$(sc status --static 2>&1)" "✓ Enabled"
  sc uninstall || die uninstall
  expect "another service's line is gone" grep -q 'syncalibur-work$' "${HOME}/crontab"
  expect "own line left" not grep -q '# syncalibur:syncalibur$' "${HOME}/crontab"
  expect "still running" not running "${S}/r"
  # An unreadable crontab must not be replaced
  stub crontab '[[ "$1" == - ]] && touch "$HOME/overwritten"; echo "permission denied" >&2; exit 1'
  local out
  out="$(sc install "${S}/r" 2>&1)"
  expect "overwritten" test ! -e "${HOME}/overwritten"
  expect "claims autostart" has "${out}" "Nothing starts it after a reboot"
}

test_install_reports_failure() {
  app; repo "${S}/r"
  if command -v flock >/dev/null 2>&1; then
    stub uname 'echo Linux'
    (cd "${S}/r/.git" && exec 9> syncalibur.lock && flock 9 && exec sleep 60) &
    wait_for 5 lock running "${S}/r"
  fi
  local out rc=0
  out="$(sc install "${S}/r" 2>&1)" || rc=$?
  expect "rc" test "${rc}" -ne 0
  expect "claims success" lacks "${out}" "✓ Syncalibur install"
}

test_install_refuses_home() {
  app
  local d out
  for d in "${HOME}" "${S}" / "${HOME}/."; do
    if out="$(sc install "${d}" 2>&1)"; then die "install ${d} worked"; fi
    expect "message" has "${out}" "Not watching"
  done
  expect "git init in home" test ! -e "${HOME}/.git"
  expect "config" not grep -q "REPO_PATH=\"${HOME}" "${APP}/syncalibur.env"
  cd "${HOME}" || die cd
  expect "install without a path" has "$(sc install 2>&1)" "No repository chosen"
  sc install --help >/dev/null || die help
  expect "a folder called --help" test ! -e ./--help
}

test_install_systemd() {
  app; repo "${S}/r 100%"
  stub uname 'echo Linux'
  stub systemctl 'case "$2" in restart) SYNCALIBUR_BACKGROUND=1 nohup bash "$S/app/syncalibur.sh" run >/dev/null 2>&1 & ;; is-active) exit 1 ;; esac'
  sc install "${S}/r 100%" >/dev/null || die "install failed"
  local unit="${HOME}/.config/systemd/user/syncalibur.service"
  expect "background" grep -q 'Environment="SYNCALIBUR_BACKGROUND=1"' "${unit}"
  expect "percent sign" grep -qF "WorkingDirectory=${S}/r 100%%" "${unit}"
}

# The service has one repository: whoever installs a second one has to know what happens to the first
test_install_another_repository() {
  app; repo "${S}/one"; repo "${S}/number two"
  stub uname 'echo Linux'
  stub systemctl 'case "$2" in is-active) exit 1 ;; esac'
  local out
  out="$(sc install "${S}/one" 2>&1)" || true
  expect "warns about nothing" not has "${out}" "nothing syncs the other one"
  expect "the command has a path that it does not need" has "$(cd "${S}/one" && sc doctor 2>&1)" "start with: syncalibur start)"
  expect "no command for the other repository" has "$(cd "${S}/number two" && sc doctor 2>&1)" "start with: syncalibur start '${S}/number two')"
  out="$(sc install "${S}/number two" 2>&1)" || true
  expect "says nothing about the first one" has "${out}" "The service was for ${S}/one."
  expect "no way to sync both" has "${out}" "syncalibur fleet add ${S}/one; syncalibur fleet start"
  out="$(sc install "${S}/number two" 2>&1)" || true
  expect "the same repository again" not has "${out}" "nothing syncs the other one"
}

test_doctor_names_a_failed_update() {
  app; repo "${S}/r"; config "${S}/r"
  git init -q "${APP}"
  echo "0123456789abcdef0123456789abcdef01234567 it does not build" > "${S}/r/.git/syncalibur.update-problem"
  expect "not named" has "$(SYNCALIBUR_SELF_AUTO_UPDATE=true sc doctor 2>&1)" "The update to 0123456 is not installed: it does not build"
}

test_install_launchd() {
  app; repo "${S}/r&d"
  stub uname 'echo Darwin'
  stub launchctl 'echo "$*" >> "$HOME/launchctl.log"
    [[ "$1" == load ]] && { SYNCALIBUR_BACKGROUND=1 nohup bash "$S/app/syncalibur.sh" run >/dev/null 2>&1 & }; exit 0'
  sc install "${S}/r&d" >/dev/null || die "install failed"
  python3 - "${HOME}/Library/LaunchAgents/com.syncalibur.syncalibur.plist" "${S}/r&d" <<'EOT' || die "plist"
import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
assert p["WorkingDirectory"] == sys.argv[2], p
assert p["EnvironmentVariables"]["SYNCALIBUR_BACKGROUND"] == "1", p
assert p["ProgramArguments"][-1] == "run", p
EOT
  sc restart || die restart
  expect "$(daemon_count) daemons" test "$(daemon_count)" -eq 1
}

run_tests "${BASH_SOURCE[0]}" "$@"
