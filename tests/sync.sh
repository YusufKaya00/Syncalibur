#!/usr/bin/env bash
# Pull, push, daemon loop and self-update tests. Same harness, options and requirements as tests/e2e.sh.
#
#   tests/sync.sh [name...] | --list
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck disable=SC2034
SELF="${ROOT}/tests/$(basename "${BASH_SOURCE[0]}")"
# The self-update tests build the engine: not from scratch in every sandbox
GOCACHE="${GOCACHE:-$(go env GOCACHE)}"
export GOCACHE

# e2e.sh is harness, tests, runner, each under a "# ---- <name>" line: take the first and the last part from there
harness="$(sed -n '1,/^# -* tests$/p' "${ROOT}/tests/e2e.sh" | grep -vE '^(ROOT|SELF)=')"
runner="$(sed -n '/^# -* runner$/,$p' "${ROOT}/tests/e2e.sh")"
[[ -n "${harness}" && -n "${runner}" ]] || { echo "tests/e2e.sh has changed: harness not found" >&2; exit 2; }
eval "${harness}"

# ------------------------------------------------------------------ helpers

G() { git -C "${DIR[$1]}" "${@:2}"; }

# commit <machine> <file> <text> [message]
commit() {
  mkdir -p "$(dirname "${DIR[$1]}/$2")"
  printf '%s\n' "$3" > "${DIR[$1]}/$2"
  G "$1" add -f -- "$2"
  G "$1" commit -qm "${4:-$2}"
}
push() { G "$1" push -q origin HEAD:main 2> /dev/null || die "test setup: push from $1 failed"; }

pull() { sync "$1" pull > "${S}/pull.out" 2>&1; }
save() { sync "$1" save > "${S}/save.out" 2>&1; }
show() { sed 's/^/    > /' "$1"; }

synced_with() { [[ "$(head_of "${DIR[$1]}")" == "$(head_of "${2:-${R}}" main)" ]]; }
state_is() { [[ "$(cat "${DIR[$1]}/.git/syncalibur.push_state" 2> /dev/null)" == "$2"* ]]; }
times_logged() { grep -cF -- "$2" "$(log_of "$1")"; }
no_operation() { [[ ! -e "${DIR[$1]}/.git/MERGE_HEAD" && ! -d "${DIR[$1]}/.git/rebase-merge" && ! -e "${DIR[$1]}/.git/syncalibur.merging" ]]; }

# change_cfg <machine> <key> <value>: for a key that the sandbox sets already
change_cfg() {
  grep -v "^SYNCALIBUR_$2=" "${S}/$1.env" > "${S}/$1.env.new"
  printf 'SYNCALIBUR_%s=%s\n' "$2" "$3" >> "${S}/$1.env.new"
  mv "${S}/$1.env.new" "${S}/$1.env"
}

# wrap_git <shell code>: a git in front of the real one; the code sees the arguments and may exit or fall through
wrap_git() {
  local real
  real="$(command -v git)"
  printf '#!/bin/bash\n%s\nexec %q "$@"\n' "$1" "${real}" > "${HOME}/.local/bin/git"
  chmod +x "${HOME}/.local/bin/git"
}
# Git before 2.38: no 'merge-tree --write-tree'
old_git() { wrap_git 'case " $* " in *" merge-tree "*) echo "usage: git merge-tree <base-tree> <branch1> <branch2>" >&2; exit 129 ;; esac'; }

# Functions of syncalibur.sh on their own
script_function() { sed -n "/^$1() {\$/,/^}\$/p" "${E2E_APP}/syncalibur.sh"; }

# ------------------------------------------------------------------ pull

# A rebase drops what a local merge commit added or resolved
test_pull_keeps_merge_commit() {
  G a checkout -qb feat
  commit a f.md feat
  G a checkout -q main
  commit a m.md main
  G a merge -q --no-commit --no-ff feat > /dev/null 2>&1
  echo extra > "${DIR[a]}/merged-extra.md"
  G a add merged-extra.md
  G a commit -qm "merge feat"
  commit b b.md b
  push b
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "the content of the merge commit is gone" file_is a merged-extra.md extra
  expect "b.md did not arrive" file_is a b.md b
  expect "merged-extra.md is not on the remote" remote_is merged-extra.md extra
}

# The end results merge, but a commit in between conflicts
test_pull_intermediate_conflict() {
  seed base.md $'one\ntwo\nthree'
  commit b base.md $'one\ntheirs\nthree'
  push b
  commit a base.md $'one\nmine\nthree'
  commit a base.md $'one\ntheirs\nthree'
  commit a a.md a
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "a and the remote differ" synced_with a
  expect "a.md is not on the remote" remote_is a.md a
}

test_pull_replays_linear() {
  commit b b.md b
  push b
  G a config user.name "Someone Else"
  commit a a1.md 1 $'first\n\nbody line'
  commit a a2.md 2 "second ü"
  G a config --unset user.name
  local date
  date="$(G a log -1 --format=%ad)"
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "the history is not linear" test -z "$(G a rev-list --merges HEAD)"
  expect "messages changed" test "$(G a log -2 --format=%B)" = $'second ü\n\nfirst\n\nbody line'
  expect "author changed" test "$(G a log -1 --format=%an)" = "Someone Else"
  expect "author date changed" test "$(G a log -1 --format=%ad)" = "${date}"
  expect "the tree is dirty" clean a
  expect "no ref to the state before" test -n "$(head_of "${DIR[a]}" refs/syncalibur/pre-pull)"
}

# The daemon was killed in the middle of its own rebase: detached HEAD, edits only in the autostash
test_interrupted_rebase_recovers() {
  seed held.md $'1\n2\n3'
  commit b b.md b
  push b
  commit a a.md a
  local head
  head="$(head_of "${DIR[a]}")"
  printf '1\n2\n3\nnot committed\n' > "${DIR[a]}/held.md"
  G a fetch -q
  printf '#!/bin/sh\nkill -9 $PPID\n' > "${DIR[a]}/.git/hooks/post-checkout"
  chmod +x "${DIR[a]}/.git/hooks/post-checkout"
  G a rebase --autostash origin/main > /dev/null 2>&1
  rm "${DIR[a]}/.git/hooks/post-checkout"
  expect "test setup: no rebase in progress" test -d "${DIR[a]}/.git/rebase-merge"
  expect "test setup: HEAD is not detached" not G a symbolic-ref -q HEAD
  echo "rebase|$(date +%s)|${head}|main|999999999" > "${DIR[a]}/.git/syncalibur.merging"
  start a
  wait_for 25 "the edit that was in the autostash on the remote" remote_is held.md $'1\n2\n3\nnot committed'
  expect "a.md is not on the remote" remote_is a.md a
  expect "main is not checked out" test "$(G a symbolic-ref HEAD)" = refs/heads/main
  expect "an operation is still open" no_operation a
}

# The power goes, or the service stops, while git writes the files of a pull
test_cut_off_pull_is_undone() {
  local text=$'1\n2\n3\n4\n5\n6\n7\n8' f target
  seed changed.md "${text}"
  seed edited.md "${text}"
  seed untouched.md "${text}"
  commit a gone/gone.md "${text}"
  push a
  G b pull -q
  seed shape "${text}"
  for f in changed.md edited.md untouched.md; do sed -i.bak 's/^1$/one/' "${DIR[b]}/${f}" && rm "${DIR[b]}/${f}.bak"; done
  printf '%s\n' "${text}" > "${DIR[b]}/new.md"
  printf '%s\n' "${text}" > "${DIR[b]}/half.md"
  rm -r "${DIR[b]}/gone" "${DIR[b]}/shape"
  mkdir "${DIR[b]}/shape"
  echo in > "${DIR[b]}/shape/inside.md"
  G b add -A
  G b commit -qm "new version"
  push b
  G a fetch -q
  target="$(G a rev-parse origin/main)"

  head -c 9 "${DIR[b]}/changed.md" > "${DIR[a]}/changed.md"
  printf '%s\nmine\n' "${text}" > "${DIR[a]}/edited.md"
  cp "${DIR[b]}/new.md" "${DIR[a]}/new.md"
  head -c 5 "${DIR[b]}/half.md" > "${DIR[a]}/half.md"
  rm -r "${DIR[a]}/gone" "${DIR[a]}/shape"
  mkdir "${DIR[a]}/shape"
  echo in > "${DIR[a]}/shape/inside.md"
  echo "merge|$(date +%s)|$(head_of "${DIR[a]}")|main|999999999||${target}" > "${DIR[a]}/.git/syncalibur.merging"
  start a
  wait_for 40 "the edit on the remote" eval 'git -C "${R}" show main:edited.md 2> /dev/null | grep -qx mine'
  wait_for 10 "a to be in sync" eval 'synced_with a && clean a'
  expect "git's leftovers were committed as edits" test "$(git -C "${R}" log --format= --name-only "${target}..main" | sort -u | xargs)" = edited.md
  expect "the new version of changed.md is not there" remote_is changed.md $'one\n2\n3\n4\n5\n6\n7\n8'
  expect "the edit lost what the other computer changed" grep -qx one "${DIR[a]}/edited.md"
  expect "half.md is not whole" file_is a half.md "${text}"
  expect "shape is not a folder" file_is a shape/inside.md in
  expect "gone.md is back" gone a gone/gone.md
  expect "an operation is still open" no_operation a
}

# cut_off: as if the daemon on a had died while it brought in what is on the remote
cut_off() {
  G a fetch -q
  echo "merge|$(date +%s)|$(head_of "${DIR[a]}")|main|999999999||${1:-$(G a rev-parse origin/main)}" > "${DIR[a]}/.git/syncalibur.merging"
}

test_cut_off_pull_keeps_edits() {
  local f text
  text="$(seq 30)"
  for f in a b c d; do seed "${f}.md" "${text}"; done
  for f in a b c d; do printf 'top\n%s\n' "${text}" > "${DIR[b]}/${f}.md"; done
  G b commit -qam "new versions"
  push b
  cut_off
  # Git was done with d only; the others were edited since, or not touched at all
  cp "${DIR[b]}/d.md" "${DIR[a]}/d.md"
  echo "a paragraph" >> "${DIR[a]}/b.md"
  seq 20 > "${DIR[a]}/c.md"
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "the paragraph is gone" grep -qx "a paragraph" "${DIR[a]}/b.md"
  expect "the shorter c.md is long again" not grep -qx 25 "${DIR[a]}/c.md"
  expect "b.md lost the other computer's line" grep -qx top "${DIR[a]}/b.md"
  expect "the paragraph is not on the remote" eval 'git -C "${R}" show main:b.md | grep -qx "a paragraph"'
  expect "d.md was committed again" test -z "$(git -C "${R}" log --format= --name-only "$(head_of "${DIR[b]}")..main" -- d.md)"
}

test_cut_off_pull_after_a_commit() {
  seed gone.md gone
  seed kept.md kept
  rm "${DIR[b]}/gone.md"
  echo new > "${DIR[b]}/kept.md"
  echo same > "${DIR[b]}/same.md"
  G b add -A
  G b commit -qm "new versions"
  push b
  cut_off
  rm "${DIR[a]}/gone.md"
  G a add -A
  G a commit -qm "somebody's commit takes the deletion along"
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "a is not in sync" eval 'synced_with a && clean a && file_is a kept.md new'

  # Another branch by now, which has the same new file
  commit b other.md other
  push b
  G a checkout -qb feat
  commit a other.md other
  commit a feat.md feat
  G a checkout -q main
  cut_off
  G a checkout -q feat
  save a || { show "${S}/save.out"; die "'save' on feat failed"; }
  expect "other.md was taken out of feat" file_is a other.md other
  expect "a commit took it out" git -C "${R}" cat-file -e feat:other.md
  expect "the marker is still there" no_operation a
}

test_cut_off_pull_odd_cases() {
  seq 400000 > "${DIR[a]}/big.md"
  printf '%s\n' 1 2 3 > "${DIR[a]}/-n.md"
  printf '%s\n' 1 2 3 > "${DIR[a]}/outside.md"
  G a add -A
  G a commit -qm seed
  push a
  G b pull -q
  (echo top; seq 400000) > "${DIR[b]}/big.md"
  printf '%s\n' top 1 2 3 > "${DIR[b]}/-n.md"
  printf '%s\n' top 1 2 3 > "${DIR[b]}/outside.md"
  G b commit -qam "new versions"
  push b
  cut_off
  head -c 200000 "${DIR[b]}/big.md" > "${DIR[a]}/big.md"
  head -c 5 "${DIR[b]}/-n.md" > "${DIR[a]}/-n.md"
  G a config core.sparseCheckout true
  printf '/*\n!/outside.md\n' > "${DIR[a]}/.git/info/sparse-checkout"
  G a update-index --skip-worktree outside.md
  rm "${DIR[a]}/outside.md"
  # An editor keeps one of these open all day
  (cd "${DIR[a]}" && exec git cat-file --batch > /dev/null < <(sleep 60)) &
  PIDS+=("$!")
  # Two at once
  save a &
  local first=$!
  sync a save > "${S}/save2.out" 2>&1
  wait "${first}"
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "a is not in sync" eval 'synced_with a && clean a'
  expect "half a file was committed" test "$(G a rev-parse HEAD)" = "$(head_of "${DIR[b]}")"

  # What it was getting was lost in the power cut
  cut_off 0123456789012345678901234567890123456789
  echo x > "${DIR[a]}/x.md"
  save a || { show "${S}/save.out"; die "'save' without the commit failed"; }
  expect "x.md is not on the remote" remote_is x.md x
}

# A full disk: git stops halfway, and the files can't be put back either
test_pull_that_fails_halfway() {
  local text=$'1\n2\n3\n4\n5\n6\n7\n8' i
  for i in 1 2 3 4 5 6; do seed "n${i}.md" "${text}"; done
  for i in 1 2 3 4 5 6; do echo "new ${i}" >> "${DIR[b]}/n${i}.md"; done
  G b commit -qam "new version"
  push b
  # The third file that is written does not work, and nothing after it
  printf '#!/bin/sh\n[ -e "%s/full" ] || exec cat\necho x >> "%s/written"\n[ "$(wc -l < "%s/written")" -lt 3 ] && exec cat\nexit 1\n' "${S}" "${S}" "${S}" > "${S}/smudge"
  chmod +x "${S}/smudge"
  G a config filter.disk.smudge "${S}/smudge"
  G a config filter.disk.clean cat
  G a config filter.disk.required true
  echo '*.md filter=disk' > "${DIR[a]}/.git/info/attributes"
  touch "${S}/full"
  local head
  head="$(head_of "${DIR[a]}")"
  start a
  wait_for 20 "the pull to stop halfway" logged a "can't be put back yet"
  expect "test setup: nothing was half done" not clean a
  echo mine > "${DIR[a]}/mine.md"
  holds_for 5 "half a pull was committed" test "$(head_of "${DIR[a]}")" = "${head}"
  save a && die "'save' says it worked"
  expect "'save' committed half a pull" test "$(head_of "${DIR[a]}")" = "${head}"
  rm "${S}/full"
  wait_for 25 "mine.md on the remote" remote_is mine.md mine
  wait_for 10 "a to be in sync" eval 'synced_with a && clean a'
  expect "git's leftovers were committed as edits" test "$(git -C "${R}" log --format= --name-only "$(head_of "${DIR[b]}")..main" | sort -u | xargs)" = mine.md
  expect "n6.md is not the new one" file_is a n6.md "${text}"$'\nnew 6'
}

# Somebody's own rebase is none of our business
test_user_rebase_left_alone() {
  seed s.md x
  commit b s.md theirs
  push b
  commit a s.md mine
  G a fetch -q
  G a rebase origin/main > /dev/null 2>&1
  start a
  wait_for 15 "the daemon to pause" logged a "paused"
  holds_for 5 "the rebase stays" test -d "${DIR[a]}/.git/rebase-merge"
}

# origin is somebody else's project, 'mine' is the fork we push to
test_configured_remote_only() {
  git init -q --bare "${S}/srv/mine.git"
  G a remote add mine "${S}/srv/mine.git"
  G a push -q mine main
  set_cfg a 'SYNCALIBUR_REMOTE="mine"'
  commit a a.md a
  save a || { show "${S}/save.out"; die "'save' failed"; }
  local pushed
  pushed="$(head_of "${DIR[a]}")"
  commit b b.md foreign
  push b
  commit a a2.md a2
  save a || { show "${S}/save.out"; die "the second 'save' failed"; }
  expect "a pushed commit was rewritten" G a merge-base --is-ancestor "${pushed}" HEAD
  expect "a commit from origin was pulled" gone a b.md
  expect "'mine' does not have a's work" synced_with a "${S}/srv/mine.git"
}

# Commits that are on any other remote keep their ids
test_published_commits_not_rewritten() {
  git init -q --bare "${S}/srv/other.git"
  G a remote add other "${S}/srv/other.git"
  commit a a.md a
  G a push -q other main
  local pushed
  pushed="$(head_of "${DIR[a]}")"
  commit b b.md b
  push b
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "a published commit was rewritten" G a merge-base --is-ancestor "${pushed}" HEAD
  expect "not on the remote" synced_with a
}

test_local_urls() {
  local url
  for url in "${R}" "file://${R}" "../srv/notes.git"; do
    G a remote set-url origin "${url}"
    commit a "a.md" "${url}"
    save a || { show "${S}/save.out"; die "'save' to ${url} failed"; }
    expect "${url} did not get the commit" synced_with a
    G b pull -q 2> /dev/null
    commit b b.md "${url}"
    push b
    pull a || { show "${S}/pull.out"; die "'pull' from ${url} failed"; }
    expect "nothing pulled from ${url}" file_is a b.md "${url}"
  done
}

test_pull_failure_is_reported() {
  G a remote set-url origin "${S}/srv/not-there.git"
  pull a && { show "${S}/pull.out"; die "'pull' from a missing repository succeeded"; }
  expect "'pull' does not say what is wrong" grep -q "Cannot pull from 'origin': .*does not appear to be a git repository" "${S}/pull.out"
  start a
  wait_for 25 "an alert after repeated failures" test -f "${DIR[a]}/.git/syncalibur.failure"
  holds_for 4 "the same error is logged once per process" test "$(times_logged a "Cannot pull from 'origin'")" -le 2
  G a remote set-url origin "${REMOTE_URL}"
  wait_for 15 "the alert to be cleared" not test -f "${DIR[a]}/.git/syncalibur.failure"
}

# A download that needs more than the time limit gets more time on the next try
test_slow_fetch_gets_through() {
  wrap_git 'case " $* " in *" fetch "*) sleep 4 ;; esac'
  set_cfg a 'SYNCALIBUR_PUSH_TIMEOUT=2'
  commit b b.md b
  push b
  start a
  wait_for 40 "b.md on a" file_is a b.md b
}

# One slow fetch must not give every later connection that hangs all that time
test_fetch_limit_comes_down() {
  wrap_git 'case " $* " in *" fetch "*) [[ ! -e "'"${S}"'/slow" ]] || sleep 10 ;; esac'
  set_cfg a 'SYNCALIBUR_PUSH_TIMEOUT=6'
  commit b b.md b
  push b
  touch "${S}/slow"
  start a
  wait_for 40 "b.md on a" file_is a b.md b
  rm "${S}/slow"
  commit b c.md c
  push b
  wait_for 20 "c.md on a" file_is a c.md c
  mark a
  touch "${S}/slow"
  wait_for 25 "the short limit" logged_new a "No result after 6s"
}

test_pull_keeps_ignored_file() {
  local how
  for how in ff diverged; do
    echo "${how}.md" >> "${DIR[a]}/.git/info/exclude"
    echo "MY LOCAL NOTES" > "${DIR[a]}/${how}.md"
    [[ "${how}" == ff ]] || commit a a.md a
    commit b "${how}.md" remote
    push b
    pull a && { show "${S}/pull.out"; die "${how}: 'pull' says it worked"; }
    expect "${how}: the local file was overwritten" file_is a "${how}.md" "MY LOCAL NOTES"
    expect "${how}: the message does not name the file" grep -qF "would overwrite local file(s): ${how}.md" "${S}/pull.out"
    expect "${how}: no alert" grep -qF "${how}.md" "${DIR[a]}/.git/syncalibur.failure"
    mv "${DIR[a]}/${how}.md" "${DIR[a]}/.git/kept.md"
    pull a || { show "${S}/pull.out"; die "${how}: 'pull' fails after the file was moved"; }
    expect "${how}: nothing pulled" file_is a "${how}.md" remote
  done
}

# An ignored file in the place of a new folder
test_pull_keeps_ignored_file_for_folder() {
  echo "foo" >> "${DIR[a]}/.git/info/exclude"
  echo "local" > "${DIR[a]}/foo"
  commit b foo/x.md remote
  push b
  pull a && die "'pull' says it worked"
  expect "the local file is gone" file_is a foo local
  expect "the message does not name the file" grep -q "local file(s): foo" "${S}/pull.out"
}

# Untracked again and ignored here: a rebase would write the old version over it on the way
test_pull_keeps_file_untracked_by_local_commit() {
  seed .local.md old
  G a rm -q --cached .local.md
  echo .local.md > "${DIR[a]}/.gitignore"
  G a add .gitignore
  G a commit -qm "stop tracking .local.md"
  echo "new local text" > "${DIR[a]}/.local.md"
  commit b b.md b
  push b
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "the ignored file changed" file_is a .local.md "new local text"
  expect "b.md did not arrive" file_is a b.md b
}

test_branch_switch_during_pull() {
  sed -i.orig 's/DEBOUNCE_WAIT=1/DEBOUNCE_WAIT=4/' "${S}/a.env"
  G a branch feat
  commit b b.md b
  push b
  echo edit >> "${DIR[a]}/README.md"
  local feat
  feat="$(head_of "${DIR[a]}" feat)"
  sync a pull > "${S}/pull.out" 2>&1 &
  PIDS+=("$!")
  local job=$!
  sleep 3
  G a checkout -q feat || die "test setup: checkout failed"
  wait "${job}"
  expect "feat was changed" test "$(head_of "${DIR[a]}" feat)" = "${feat}"
  expect "feat is not checked out" test "$(G a symbolic-ref --short HEAD)" = feat
  expect "'pull' says main is up to date" not grep -q "✓" "${S}/pull.out"
}

# commit_during_pull <what git is doing>: commits agent.md in a's repository at that moment
commit_during_pull() {
  local real
  real="$(command -v git)"
  wrap_git 'case " $* " in *" '"$1"' "*)
    if [ ! -e "'"${S}"'/once" ]; then
      : > "'"${S}"'/once"
      cd "'"${DIR[a]}"'" || exit 1
      ( unset GIT_INDEX_FILE GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE
        echo mine > agent.md; echo edited >> README.md
        "'"${real}"'" add agent.md README.md; "'"${real}"'" commit -qm "made during the pull" )
    elif [ -e "'"${DIR[a]}"'/.git/lock-next-time" ]; then
      cd "'"${DIR[a]}"'/.git" && rm lock-next-time && touch index.lock && { (sleep 1; rm index.lock) > /dev/null 2>&1 & }
      cd ..
    fi ;;
  esac'
  sync a pull > "${S}/pull.out" 2>&1
  expect "test setup: nothing was committed during the pull" test -e "${S}/once"
  expect "the commit made during the pull is gone" grep -qF "made during the pull" <<< "$(G a log --format=%s)"
  expect "agent.md is gone" test -s "${DIR[a]}/agent.md"
  save a
  expect "a could not finish" synced_with a
  expect "the commit is not on the remote" grep -qF "made during the pull" <<< "$(git -C "${R}" log --format=%s main)"
  expect "README.md lost the edit" grep -qx edited <<< "$(git -C "${R}" show main:README.md)"
  expect "b's file is missing" grep -qx b.md <<< "$(git -C "${R}" ls-tree -r --name-only main)"
}

test_commit_during_replay() {
  commit b b.md b
  push b
  commit a a1.md 1
  commit a a2.md 2
  commit_during_pull commit-tree
}

test_commit_during_merge() {
  commit b b.md b
  push b
  G a checkout -qb side
  commit a side.md 1
  G a checkout -q main
  commit a a1.md 1
  G a merge -q --no-ff -m "merge side" side
  commit_during_pull merge-tree
}

test_commit_during_fast_forward() {
  commit b b.md b
  push b
  commit_during_pull "merge --ff-only"
}

test_commit_during_reset() {
  commit b b.md b
  push b
  commit a a1.md 1
  commit_during_pull "reset -q --keep"
}

# The same, and a lock keeps us from going back at once
test_commit_during_reset_with_a_lock() {
  commit b b.md b
  push b
  commit a a1.md 1
  touch "${DIR[a]}/.git/lock-next-time"
  commit_during_pull "reset -q --keep"
  expect "test setup: nothing was locked" test ! -e "${DIR[a]}/.git/lock-next-time"
}

# ... or for too long
test_commit_during_reset_is_saved() {
  local put_back rc=0
  put_back="$(script_function put_back)"
  [[ -n "${put_back}" ]] || die "put_back not found"
  commit a a1.md 1
  local commit now
  commit="$(head_of "${DIR[a]}")"
  G a reset -q --hard HEAD~1
  now="$(head_of "${DIR[a]}")"
  touch "${DIR[a]}/.git/index.lock"
  (cd "${DIR[a]}" && bash -c "log() { echo \"\$1\"; }; trigger_failure_alert() { echo ALERT; }; sleep() { :; }; on_branch() { :; }; GIT_DIR=.git; ${put_back}"'; put_back "$1" "$2" main' _ "${commit}" "${now}") > "${S}/out" 2>&1 || rc=$?
  expect "it says that it worked" test "${rc}" = 1
  expect "no alert" grep -qx ALERT "${S}/out"
  expect "the commit is not saved" test "$(G a for-each-ref --format='%(objectname)' refs/syncalibur/rescue)" = "${commit}"
}

test_commit_during_rewritten_history() {
  commit a a0.md 0
  push a
  G b pull -q origin main
  G b reset -q --hard HEAD~1
  commit b b.md b
  G b push -qf origin main 2> /dev/null || die "test setup: push failed"
  commit a a1.md 1
  commit_during_pull commit-tree
}

test_pull_tag_named_like_branch() {
  G a tag main
  commit b b.md b
  push b
  pull a || { show "${S}/pull.out"; die "'pull' failed"; }
  expect "b.md did not arrive" file_is a b.md b
}

test_old_git_rebases() {
  old_git
  commit b b.md b
  push b
  commit a a.md a
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "b.md did not arrive" file_is a b.md b
  expect "not on the remote" synced_with a
  expect "the history is not linear" test -z "$(G a rev-list --merges HEAD)"
}

test_old_git_intermediate_conflict() {
  old_git
  test_pull_intermediate_conflict
  expect "an operation is still open" no_operation a
}

test_old_git_conflict() {
  old_git
  seed s.md x
  commit b s.md theirs
  push b
  commit a s.md mine
  local head
  head="$(head_of "${DIR[a]}")"
  pull a && die "'pull' says it worked"
  expect "the conflict is not reported" grep -q "Merge conflict with 'origin/main' in: s.md" "${S}/pull.out"
  expect "a conflict counts as a file saved meanwhile" test -z "$(G a for-each-ref refs/syncalibur/rescue)"
  expect "HEAD moved" test "$(head_of "${DIR[a]}")" = "${head}"
  expect "an operation is still open" no_operation a
  expect "files changed" clean a
}

# Old git: the rebase needs the working tree, and undoing it resets what an editor saved meanwhile
test_old_git_save_during_rebase() {
  old_git
  seed s.md x
  seed diary.md v1
  commit b s.md theirs
  push b
  commit a s.md mine
  printf '#!/bin/sh\necho "autosave" >> diary.md\nrm -f "$0"\n' > "${DIR[a]}/.git/hooks/post-checkout"
  chmod +x "${DIR[a]}/.git/hooks/post-checkout"
  pull a
  local ref
  ref="$(G a for-each-ref --format='%(refname)' refs/syncalibur/rescue | head -n 1)"
  [[ -n "${ref}" ]] || { show "${S}/pull.out"; expect "the text saved during the rebase is lost" grep -q autosave "${DIR[a]}/diary.md"; return 0; }
  expect "the copy does not have the text" grep -q autosave <(G a show "${ref}:diary.md")
}

# Somebody removed a commit from the remote with a force-push
test_rewritten_history_followed() {
  G a pull -q 2> /dev/null
  commit a leak.md leaked
  save a || die "test setup: save failed"
  commit b b.md b
  G b push -q --force origin main 2> /dev/null
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "the removed commit is back on the remote" not path_ever_pushed leak.md
  expect "a did not follow" synced_with a
  expect "no way back to the old state" G a cat-file -e "$(G a for-each-ref --format='%(refname)' refs/syncalibur/before-rewrite | head -n 1):leak.md"
}

test_rewritten_history_keeps_own_commits() {
  commit a leak.md leaked
  save a || die "test setup: save failed"
  G b push -q --force origin main 2> /dev/null
  # An IDE that fetches in the background must not hide the change
  G a fetch -q
  commit a own.md own
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "the removed commit is back on the remote" not path_ever_pushed leak.md
  expect "a's own commit is missing" remote_is own.md own
  expect "a and the remote differ" synced_with a
}

test_rewritten_history_conflict_not_pushed() {
  commit a leak.md leaked
  save a || die "test setup: save failed"
  G b push -q --force origin main 2> /dev/null
  commit a leak.md "leaked, edited"
  save a
  expect "the removed commit is back on the remote" not path_ever_pushed leak.md
  expect "a's edit is gone" file_is a leak.md "leaked, edited"
  expect "no alert" grep -q "was rewritten" "${DIR[a]}/.git/syncalibur.failure"
}

test_unrelated_history_refused() {
  git init -q --bare "${S}/srv/wrong.git"
  git init -q "${S}/w"
  echo w > "${S}/w/w.md"
  git -C "${S}/w" add -A
  git -C "${S}/w" commit -qm w
  git -C "${S}/w" push -q "${S}/srv/wrong.git" main
  G a remote set-url origin "${S}/srv/wrong.git"
  pull a && die "'pull' says it worked"
  expect "unclear message" grep -q "no common history" "${S}/pull.out"
  expect "files of the other project arrived" gone a w.md
}

# Not a rewritten history: the new URL is a mirror that is behind
test_url_changed_to_older_mirror() {
  git clone -q --bare "${R}" "${S}/srv/mirror.git"
  commit a a.md a
  save a || die "test setup: save failed"
  G a remote set-url origin "${S}/srv/mirror.git"
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "a.md was taken away" file_is a a.md a
  expect "the mirror did not get a.md" synced_with a "${S}/srv/mirror.git"
}

# ------------------------------------------------------------------ push

two_push_urls() {
  git init -q --bare "${S}/srv/backup.git"
  git -C "${S}/seed" push -q "${S}/srv/backup.git" main
  local m
  for m in "$@"; do
    G "${m}" remote add all "${REMOTE_URL}"
    G "${m}" remote set-url --add --push all "${REMOTE_URL}"
    G "${m}" remote set-url --add --push all "${S}/srv/backup.git"
  done
}

test_two_pushes_at_the_same_moment() {
  commit b b.md b
  G b push -q "${R}" HEAD:refs/heads/elsewhere
  # The other computer's push lands after git has looked at the remote and before it writes
  cat > "${R}/hooks/pre-receive" <<EOF2
#!/bin/sh
[ -e "${S}/once" ] && exit 0
touch "${S}/once"
env -u GIT_QUARANTINE_PATH -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES git -C "${R}" update-ref refs/heads/main "$(head_of "${DIR[b]}")"
EOF2
  chmod +x "${R}/hooks/pre-receive"
  commit a a.md a
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "test setup: nobody was faster" grep -q "cannot lock ref" "$(log_of a)"
  expect "it looks like a failure" not logged a "Push failed"
  expect "a is not on the remote" remote_is a.md a
  expect "b is gone" remote_is b.md b
}

# race_pushes: before each of the next pushes of a, one of b's commits is on the remote
race_pushes() {
  local sha
  mkdir "${S}/races"
  G b push -q "${R}" HEAD:refs/heads/elsewhere
  for sha in "$@"; do echo "${sha}" > "${S}/races/$(ls "${S}/races" | wc -l | tr -d ' ')"; done
  # shellcheck disable=SC2012
  wrap_git 'if [[ " $* " == *" push "* && "$PWD" == *"/a" ]]; then
  next="$(ls "'"${S}"'/races" | head -n 1)"
  if [[ -n "${next}" ]]; then
    '"$(command -v git)"' -C "'"${R}"'" update-ref refs/heads/main "$(cat "'"${S}"'/races/${next}")"
    rm "'"${S}"'/races/${next}"
  fi
fi'
}

test_slower_three_times() {
  local i
  local -a theirs=()
  for i in 1 2 3; do commit b "b${i}.md" "${i}"; theirs+=("$(head_of "${DIR[b]}")"); done
  commit a a.md a
  race_pushes "${theirs[@]}"
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "test setup: nobody was faster" test -z "$(ls "${S}/races")"
  expect "a is not on the remote" remote_is a.md a
  expect "b3 is gone" remote_is b3.md 3
  expect "it looks like a failure" not logged a "Push failed"
}

# Somebody types on a while b pushes: a may not wait for a quiet moment before its second try
test_slower_while_typing() {
  set_cfg a 'SYNCALIBUR_MAX_DEBOUNCE=12'
  change_cfg a DEBOUNCE_WAIT 2
  local i
  local -a theirs=()
  for i in 1 2; do commit b "b${i}.md" "${i}"; theirs+=("$(head_of "${DIR[b]}")"); done
  commit a a.md a
  race_pushes "${theirs[@]}"
  (while sleep 1; do echo x >> "${DIR[a]}/typing.md"; done) &
  PIDS+=("$!")
  start a
  wait_for 70 "a.md on the remote" remote_is a.md a
  expect "it waited for a quiet moment again" test "$(times_logged a "Files still changing after 12s")" -le 1
  expect "b2 is gone" remote_is b2.md 2
}

test_file_saved_during_a_pull() {
  seq 20 > "${DIR[a]}/list.md"
  save a
  G b pull -q
  commit b list.md "$(echo first; seq 2 20)"
  push b
  wrap_git 'if [[ " $* " == *" merge --ff-only "* && ! -e "'"${S}"'/saved" ]]; then touch "'"${S}"'/saved"; echo last >> "'"${DIR[a]}"'/list.md"; fi'
  start a
  both_lines() { grep -q first "${DIR[a]}/list.md" && grep -q last "${DIR[a]}/list.md"; }
  wait_for 30 "both edits on a" both_lines
  wait_for 20 "a on the remote" synced_with a
  expect "test setup: no file was saved during the pull" logged a "Could not take in 'origin/main' this time"
  expect "it looks like a failure" not logged a "Cannot pull"
}

test_moved_file_that_waits_is_changed_elsewhere() {
  printf 'a\0b%040d' 1 > "${DIR[a]}/pic.png"
  G a add pic.png
  G a commit -qm pic
  push a
  G b pull -q
  mkdir "${DIR[a]}/assets"
  mv "${DIR[a]}/pic.png" "${DIR[a]}/assets/pic.png"
  printf 'a\0b%040d' 2 > "${DIR[b]}/pic.png"
  G b add pic.png
  commit b b.md b
  push b
  echo mine > "${DIR[a]}/mine.md"
  save a || { show "${S}/save.out"; die "'save' failed"; }
  expect "b.md is missing" file_is a b.md b
  expect "mine.md is not on the remote" remote_is mine.md mine
  expect "pic.png is not the one of b" cmp -s "${DIR[a]}/pic.png" "${DIR[b]}/pic.png"
  expect "the moved one is gone" test -e "${DIR[a]}/assets/pic.png"
  expect "the log does not say why" logged a "'pic.png' is back: another computer changed it"
}

# The same note in the way twice, but it was committed in between: somebody just saves often
test_note_saved_often_is_no_alert() {
  seq 30 > "${DIR[a]}/list.md"
  save a
  G b pull -q
  commit b list.md "$(echo first; seq 2 30)"
  push b
  G a fetch -q
  echo one >> "${DIR[a]}/list.md"
  # shellcheck disable=SC2016
  (cd "${DIR[a]}" && SYNCALIBUR_CONFIG="${S}/a.env" bash -c 'sed "/^if (( HELP_REQUESTED )); then\$/,\$d" "$1" > "$2"; lib="$2"; set -- status; . "${lib}"
    DAEMON_RUNNING=1
    trigger_failure_alert() { echo "ALERT: $2"; }
    look() { paths_in_the_way origin/main && block_paths_in_the_way origin/main origin main; }
    look
    git commit -qam one; echo two >> list.md
    look
    echo "and now it stays"
    look
    LAST_BLOCKED="" PATHS_ROUNDS=0
    echo "and now it never ends"
    for i in 1 2 3 4 5 6; do git commit -qam "$i"; echo "$i" >> list.md; look; done' _ "${E2E_APP}/syncalibur.sh" "${E2E_APP}/functions-$$.sh" 9>&-) > "${S}/out" 2>&1
  expect "an alert although it was committed: $(cat "${S}/out")" not grep -q "ALERT" <(sed '/and now it stays/,$d' "${S}/out")
  expect "no alert at all: $(cat "${S}/out")" test "$(grep -c "ALERT: Pull from 'origin/main' would overwrite local file(s): list.md" "${S}/out")" -eq 2
}

test_conflict_names_with_spaces() {
  commit a "meeting notes.md" a
  commit a "c d.md" a
  commit b "meeting notes.md" b
  commit b "c d.md" b
  push b
  pull a && die "'pull' says it worked"
  expect "the files are not named" grep -qF "in: c d.md, meeting notes.md" "$(log_of a)"
}

test_connection_cut_during_a_push() {
  wrap_git 'if [[ " $* " == *" push "* && ! -e "'"${S}"'/cut" ]]; then touch "'"${S}"'/cut"; echo "fatal: the remote end hung up unexpectedly" >&2; exit 128; fi'
  start a
  echo mine > "${DIR[a]}/mine.md"
  wait_for 40 "mine.md on the remote" remote_is mine.md mine
  expect "test setup: nothing was cut" test -e "${S}/cut"
  expect "it looks like a failure" not logged a "Push failed"
}

test_backup_url_catches_up() {
  two_push_urls a b
  mv "${S}/srv/backup.git" "${S}/srv/gone.git"
  commit a a.md a
  save a && die "'save' says it worked although the backup got nothing"
  expect "the first remote did not get the commit" synced_with a
  expect "status claims to be in sync" not state_is a IN_SYNC
  expect "the message does not name the backup" grep -q "backup.*does not appear to be a git repository" "$(log_of a)"
  mv "${S}/srv/gone.git" "${S}/srv/backup.git"
  # b was a commit behind: the backup must not get a version that b has to rewrite
  commit b b.md b
  save b || { show "${S}/save.out"; die "'save' on b failed"; }
  start a
  wait_for 25 "both remotes to have the same" eval 'synced_with a && synced_with a "${S}/srv/backup.git"'
  wait_for 10 "the state to be in sync" state_is a IN_SYNC
  expect "b.md missing on the backup" git -C "${S}/srv/backup.git" cat-file -e main:b.md
}

# A backup that refuses must not hold up the remote that the other computers pull from
test_refusing_backup_delays_nobody() {
  two_push_urls a
  printf '#!/bin/sh\nexit 1\n' > "${S}/srv/backup.git/hooks/pre-receive"
  chmod +x "${S}/srv/backup.git/hooks/pre-receive"
  change_cfg a RETRY_BASE 90
  change_cfg a RETRY_MAX 90
  start a
  echo one > "${DIR[a]}/one.md"
  wait_for 20 "one.md on the remote" remote_is one.md one
  wait_for 10 "the failed backup" logged a "Retrying the push in 90s"
  local n
  for n in two three; do
    echo "${n}" > "${DIR[a]}/${n}.md"
    wait_for 30 "${n}.md on the remote" remote_is "${n}.md" "${n}"
  done
  expect "the state hides the failed backup" state_is a FAILED
  expect "the backup is asked all the time" test "$(times_logged a "srv/backup...")" -eq 1
}

# One target needs longer than the limit: it gets more time, whatever the other one does
test_slow_backup_gets_through() {
  two_push_urls a
  wrap_git 'if [[ " $* " == *" push "*"/srv/backup.git "* ]]; then sleep 5; fi'
  change_cfg a PUSH_TIMEOUT 3
  change_cfg a RETRY_BASE 2
  start a
  echo one > "${DIR[a]}/one.md"
  wait_for 20 "one.md on the remote" remote_is one.md one
  (while sleep 3; do echo x >> "${DIR[a]}/busy.md"; done) &
  PIDS+=("$!")
  wait_for 45 "one.md on the backup" git -C "${S}/srv/backup.git" cat-file -e main:one.md
}

test_diverged_backup_named() {
  two_push_urls a
  git clone -q "${S}/srv/backup.git" "${S}/k" 2> /dev/null
  echo k > "${S}/k/k.md"
  git -C "${S}/k" add -A
  git -C "${S}/k" commit -qm k
  git -C "${S}/k" push -q origin main
  commit a a.md a
  save a && die "'save' says it worked"
  expect "the first remote did not get the commit" synced_with a
  expect "status claims to be in sync" state_is a FAILED
  expect "the backup is not named" grep -q "failed for 1 of 2 targets: .*backup: it has commits that the others don't have" "$(log_of a)"
}

test_http_error_is_not_offline() {
  command -v python3 > /dev/null 2>&1 || exit 0
  cat > "${S}/server.py" <<'PY'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_error(403)
    def log_message(self, *a):
        pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_port, flush=True)
s.serve_forever()
PY
  python3 -I "${S}/server.py" > "${S}/http.port" 2> /dev/null &
  PIDS+=("$!")
  wait_for 10 "the http server" test -s "${S}/http.port"
  export no_proxy=127.0.0.1 NO_PROXY=127.0.0.1
  G a remote set-url origin "http://127.0.0.1:$(cat "${S}/http.port")/me/notes.git"
  commit a a.md a
  save a && die "'save' says it worked"
  expect "no failure report" grep -q "403" "${DIR[a]}/.git/syncalibur.failure"
  expect "counts as offline" not test -f "${DIR[a]}/.git/syncalibur.offline"
}

test_reconnect_flushes_soon() {
  sed -i.orig -e '/RETRY_BASE/d' -e '/RETRY_MAX/d' -e '/PULL_INTERVAL/d' "${S}/a.env"
  start a
  net_down
  echo one > "${DIR[a]}/one.txt"
  wait_for 25 "the offline state" state_is a OFFLINE
  sleep 25 # long enough for the old backoff to reach a minute
  net_up
  wait_for 28 "the queue to be pushed" remote_is one.txt one
  expect "the offline notice was repeated" test "$(times_logged a "Offline Shield")" -eq 1
  wait_for 5 "the state to be in sync" state_is a IN_SYNC
}

# The probe can be wrong for ever (proxy, firewall): git itself has the last word
test_wrong_probe_does_not_veto() {
  export SYNCALIBUR_PROBE_VETO_SECONDS=4
  cat > "${S}/proxy" <<EOF2
#!/bin/bash
exec 3<> /dev/tcp/127.0.0.1/${PORT}
cat <&3 &
cat >&3
wait
EOF2
  chmod +x "${S}/proxy"
  G a config core.gitProxy "${S}/proxy"
  G a remote set-url origin "git://notes.invalid/notes.git"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 40 "a push although the probe fails" remote_is x.txt x
  echo y > "${DIR[a]}/y.txt"
  wait_for 15 "the next push without another wait" remote_is y.txt y
}

test_core_sshcommand() {
  printf '#!/bin/sh\necho "$@" > "%s"\nexit 1\n' "${S}/ssh.args" > "${HOME}/.local/bin/ssh"
  printf '#!/bin/sh\necho "$@" > "%s"\nexit 1\n' "${S}/workssh.args" > "${S}/workssh"
  chmod +x "${S}/workssh"
  G a remote set-url origin "git@git-work:me/notes.git"
  G a config core.sshCommand "ssh -i ${S}/work-key"
  pull a
  expect "the key from core.sshCommand is not used" grep -q -- "-i ${S}/work-key" "${S}/ssh.args"
  expect "ssh may ask for a password" grep -q "BatchMode=yes" "${S}/ssh.args"
  G a config core.sshCommand "${S}/workssh"
  pull a
  expect "the wrapper from core.sshCommand is not used" test -s "${S}/workssh.args"
}

test_remote_option_injection() {
  set_cfg a "SYNCALIBUR_REMOTE=\"--receive-pack=touch ${S}/pwned;false\""
  commit a a.md a
  save a
  expect "a remote name was run as a command" not test -e "${S}/pwned"
  expect "origin did not get the commit" remote_is a.md a
  : > "${S}/a.env"
  printf 'SYNCALIBUR_REPO_PATH="%s"\nSYNCALIBUR_REMOTE="%s"\n' "${DIR[a]}" "${S}/srv/evil.git" > "${S}/a.env"
  git init -q --bare "${S}/srv/evil.git"
  commit a a2.md a
  save a
  expect "a URL as remote name got the commits" not git -C "${S}/srv/evil.git" rev-parse -q --verify main
}

test_no_remote_is_no_failure() {
  G a remote remove origin
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "the notice" logged a "No remote to push to"
  wait_for 25 "the local commit" eval 'G a cat-file -e HEAD:x.txt 2> /dev/null'
  echo y > "${DIR[a]}/y.txt"
  wait_for 25 "the second commit" eval 'G a cat-file -e HEAD:y.txt 2> /dev/null'
  sleep 3
  expect "the notice was repeated" test "$(times_logged a "No remote to push to")" -eq 1
  expect "reported as a failure" not logged a "Push failed"
  expect "failure report written" not test -f "${DIR[a]}/.git/syncalibur.failure"
  G a remote add origin "${REMOTE_URL}"
  wait_for 40 "the commits after a remote was added" remote_is y.txt y
}

test_submodule_problem_named() {
  git config --global protocol.file.allow always
  git init -q --bare "${S}/srv/sub.git"
  git clone -q "${S}/srv/sub.git" "${S}/sub" 2> /dev/null
  echo s > "${S}/sub/s.md"
  git -C "${S}/sub" add -A
  git -C "${S}/sub" commit -qm s
  git -C "${S}/sub" push -q origin main
  G a submodule add -q "${S}/srv/sub.git" "my sub"
  G a commit -qm "add submodule"
  G a push -q origin main 2> /dev/null
  git -C "${DIR[a]}/my sub" checkout -q --detach
  echo s2 > "${DIR[a]}/my sub/s.md"
  git -C "${DIR[a]}/my sub" commit -qam s2
  G a commit -qam "bump"
  save a && die "'save' says it worked"
  expect "the submodule is not named" grep -q "submodule 'my sub' has commits that are not on its own remote" "$(log_of a)"
}

test_protected_branch_keeps_upstream() {
  cat > "${R}/hooks/pre-receive" <<'EOF2'
#!/bin/sh
while read -r _ _ ref; do
  if [ "${ref}" = refs/heads/main ]; then echo "error: GH006: Protected branch update failed for refs/heads/main."; exit 1; fi
done
EOF2
  chmod +x "${R}/hooks/pre-receive"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "the pull request" logged a "Opened templated Pull Request"
  expect "main follows the pull request branch" test "$(G a config branch.main.merge)" = refs/heads/main
  sleep 18 # one full check
  expect "a second pull request for the same commit" test "$(git -C "${R}" for-each-ref 'refs/heads/sync/*' | wc -l)" -eq 1
}

# ------------------------------------------------------------------ daemon

test_pause_keeps_queued_commits() {
  sed -i.orig 's/BURST_COOLDOWN=1/BURST_COOLDOWN=6/' "${S}/a.env"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "the commit" eval 'G a cat-file -e HEAD:x.txt 2> /dev/null'
  sync a pause > /dev/null
  wait_for 10 "the pause" logged a "Paused by user"
  expect "test setup: pushed before the pause" not on_remote x.txt
  sync a resume > /dev/null
  wait_for 25 "the commit after resume" remote_is x.txt x
}

test_blocked_pull_commits_and_recovers() {
  make_conflict
  echo local > "${DIR[b]}/local.txt"
  wait_for 25 "a local commit during the conflict" eval 'G b cat-file -e HEAD:local.txt 2> /dev/null'
  expect "pushed during a conflict" not on_remote local.txt
  expect "the conflict was logged again" test "$(times_logged b "Merge conflict with")" -eq 1
  # The other side gives in
  printf 'one\nfrom b\nthree\n' > "${DIR[a]}/story.txt"
  wait_for 45 "b's commits once the conflict is gone" remote_is local.txt local
  wait_for 10 "the state to be in sync" state_is b IN_SYNC
  expect "the failure report is still there" not test -f "${DIR[b]}/.git/syncalibur.failure"
}

test_failed_commit_retried() {
  printf '#!/bin/sh\nexit 1\n' > "${DIR[a]}/.git/hooks/pre-commit"
  chmod +x "${DIR[a]}/.git/hooks/pre-commit"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 15 "the failed commit" logged a "failed"
  sleep 2
  rm "${DIR[a]}/.git/hooks/pre-commit"
  wait_for 35 "the retry without a new edit" remote_is x.txt x
}

test_stop_during_push() {
  printf '#!/bin/sh\nsleep 30\n' > "${DIR[a]}/.git/hooks/pre-push"
  chmod +x "${DIR[a]}/.git/hooks/pre-push"
  start a
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "the push to start" logged a "Pushing 'main'"
  sleep 1
  kill -TERM "${DAEMON[a]}"
  wait_for 4 "the daemon to stop during a push" not kill -0 "${DAEMON[a]}"
  wait_for 4 "the push to end with it" eval '! ps -A -ww -o args= | grep -F "${DIR[a]}/.git/hooks/pre-push" | grep -qv grep; ! ps -A -ww -o args= | grep "[p]re-push" | grep -qF "${S}"'
  rm "${DIR[a]}/.git/hooks/pre-push"
  start a
  wait_for 25 "the commit after a restart" remote_is x.txt x
}

test_supervisor_killed() {
  start a
  local child
  child="$(children_of "${DAEMON[a]}")"
  PIDS+=("${child}")
  kill -KILL "${DAEMON[a]}"
  wait_for 8 "the daemon to notice that its supervisor is gone" logged a "Syncalibur stopped"
}

test_repo_folder_replaced() {
  start a
  mv "${DIR[a]}" "${S}/old-a"
  sleep 3
  git clone -q "${REMOTE_URL}" "${DIR[a]}" 2> /dev/null
  wait_for 20 "the daemon to start over" logged a "Poll: "
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "an edit in the new folder" remote_is x.txt x
  wait_for 10 "the daemon to settle" state_is a IN_SYNC
  sleep 1
  # Only .git replaced
  mv "${DIR[a]}/.git" "${S}/old-git"
  git clone -q --no-checkout "${REMOTE_URL}" "${S}/fresh" 2> /dev/null
  mv "${S}/fresh/.git" "${DIR[a]}/.git"
  git -C "${DIR[a]}" reset -q
  wait_for 20 "the daemon to start over again" logged a "Poll: "
  echo y > "${DIR[a]}/y.txt"
  wait_for 25 "an edit after .git was replaced" remote_is y.txt y
}

test_stalled_is_reported() {
  export SYNCALIBUR_STALL_ALERT_SECONDS=3
  start a
  G a checkout -q --detach
  wait_for 15 "the PAUSED state" state_is a "PAUSED"
  wait_for 5 "the alert" grep -qs "no branch is checked out" "${DIR[a]}/.git/syncalibur.failure"
  G a checkout -q main
  wait_for 10 "the alert to be cleared" not test -f "${DIR[a]}/.git/syncalibur.failure"
  expect "still PAUSED" not state_is a "PAUSED"
}

# Somebody who writes all day never leaves a gap as long as the cooldown
test_steady_edits_are_pushed() {
  change_cfg a BURST_COOLDOWN 10
  set_cfg a 'SYNCALIBUR_MAX_DEBOUNCE=8'
  start a
  (while sleep 2; do echo x >> "${DIR[a]}/log.md"; done) &
  PIDS+=("$!")
  wait_for 30 "a push between the edits" on_remote log.md
}

test_undo_while_the_daemon_waits() {
  change_cfg a DEBOUNCE_WAIT 4
  commit a one.md one
  commit a two.md two
  push a
  start a
  local first
  first="$(G a rev-parse HEAD~1)"
  echo edit > "${DIR[a]}/edit.md"
  wait_for 15 "the daemon to see the edit" logged a "waiting for writes to settle"
  sync a undo > /dev/null || die "'undo' failed"
  holds_for 8 "the daemon committed what was undone" test "$(head_of "${DIR[a]}")" = "${first}"
  sync a resume > /dev/null
  wait_for 25 "the edit on the remote" remote_is edit.md edit
  expect "two.md is gone" remote_is two.md two
}

# fake_clock: 'date' is ahead by the seconds in ${S}/ahead
fake_clock() {
  local real
  real="$(command -v date)"
  cat > "${HOME}/.local/bin/date" <<EOF2
#!/bin/bash
ahead="\$(cat "${S}/ahead")"
[[ "\$*" == "+%s" ]] && { echo "\$(( \$("${real}" +%s) + ahead ))"; exit; }
exec "${real}" "\$@"
EOF2
  chmod +x "${HOME}/.local/bin/date"
}

# A computer without a clock battery starts with a wrong time; every waiting time was counted from it
test_clock_set_back() {
  echo 10800 > "${S}/ahead"
  fake_clock
  change_cfg a BURST_COOLDOWN 4
  start a
  commit b b.md b
  push b
  wait_for 15 "b.md on a" file_is a b.md b
  echo mine > "${DIR[a]}/mine.md"
  wait_for 15 "the cooldown" logged a "Batching rapid edits"
  echo 0 > "${S}/ahead"
  wait_for 15 "mine.md on the remote" remote_is mine.md mine
  G b pull -q
  commit b c.md c
  push b
  wait_for 15 "c.md on a" file_is a c.md c
}

test_manual_mode_logs_once() {
  set_cfg a 'SYNCALIBUR_MODE="manual"'
  start a
  wait_for 10 "the notice" logged a "Manual mode active"
  sleep 5
  expect "the notice is repeated" test "$(times_logged a "Manual mode active")" -eq 1
}

test_sync_trigger_survives_busy_git() {
  set_cfg a 'SYNCALIBUR_MODE="manual"'
  start a
  echo x > "${DIR[a]}/x.txt"
  : > "${DIR[a]}/.git/index.lock"
  sync a sync > /dev/null
  sleep 3
  rm "${DIR[a]}/.git/index.lock"
  wait_for 20 "the requested sync" remote_is x.txt x
}

test_watcher_error_falls_back() {
  printf '#!/bin/sh\necho x >> "%s"\necho "Failed to watch .; upper limit on inotify watches reached!" >&2\nexit 1\n' "${S}/calls" > "${HOME}/.local/bin/inotifywait"
  chmod +x "${HOME}/.local/bin/inotifywait"
  start a
  sleep 2
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "a sync without a watcher" remote_is x.txt x
  wait_for 15 "the hint" logged a "max_user_watches"
  sleep 3
  expect "the hint comes again and again" test "$(times_logged a "max_user_watches")" -eq 1
  expect "the broken watcher is called again and again" test "$(wc -l < "${S}/calls")" -lt 10
}

# The one inotifywait that runs all the time: what happens when it goes, and what an idle daemon costs
test_watcher_that_runs_all_the_time() {
  command -v inotifywait > /dev/null || return 0
  change_cfg a POLL_INTERVAL 2
  change_cfg a PULL_INTERVAL 3600
  watchers() { ps -eo pid=,args= | grep "[i]notifywait.*--format x" | while read -r pid _; do [[ "$(readlink "/proc/${pid}/cwd")" == "${DIR[a]}" ]] && echo "${pid}"; done; }
  start a
  wait_for 10 "the watcher" eval '[[ -n "$(watchers)" ]]'
  mkdir -p "${DIR[a]}/new/folder"
  echo one > "${DIR[a]}/new/folder/one.md"
  wait_for 20 "one.md on the remote" remote_is new/folder/one.md one
  sleep 2
  echo two > "${DIR[a]}/new/folder/two.md"
  wait_for 20 "a file in a folder that is new" remote_is new/folder/two.md two
  local first
  first="$(watchers)"
  expect "not exactly one watcher: ${first}" test "$(wc -w <<< "${first}")" -eq 1
  kill -9 "${first}"
  wait_for 15 "a new watcher" eval '[[ -n "$(watchers)" && "$(watchers)" != "${first}" ]]'
  echo three > "${DIR[a]}/three.md"
  wait_for 20 "three.md on the remote" remote_is three.md three
  # Commits by hand and 'sync' are no file events
  G a commit -q --allow-empty -m "by hand"
  wait_for 15 "the commit made by hand" synced_with a
  stop a
  wait_for 5 "the watcher to go" eval '[[ -z "$(watchers)" ]]'
}

test_idle_daemon_starts_nothing() {
  command -v inotifywait > /dev/null || return 0
  wrap_git "echo x >> '${S}/calls'"
  change_cfg a PULL_INTERVAL 3600
  echo '*.log' > "${DIR[a]}/.gitignore"
  start a
  wait_for 20 "the first push" on_remote .gitignore
  sleep 5
  local before after
  before="$(wc -l < "${S}/calls")"
  sleep 8
  after="$(wc -l < "${S}/calls")"
  expect "$(( after - before )) git commands in 8 s without any change" test "$(( after - before ))" -lt 5
  # Something that is not synced, and never stops
  (while sleep 0.1; do echo x >> "${DIR[a]}/build.log"; done) &
  PIDS+=("$!")
  sleep 8
  before="$(wc -l < "${S}/calls")"
  sleep 8
  after="$(wc -l < "${S}/calls")"
  expect "$(( after - before )) git commands in 8 s because of an ignored file" test "$(( after - before ))" -lt 250
  echo x > "${DIR[a]}/x.txt"
  wait_for 20 "a real edit next to it" remote_is x.txt x
}

test_fswatch_arguments() {
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s"\nexit 0\n' "${S}/args" > "${HOME}/.local/bin/fswatch"
  chmod +x "${HOME}/.local/bin/fswatch"
  local re w="${S}/build/my.notes" f
  mkdir -p "${w}"
  # shellcheck disable=SC2034
  (
    PATH="${HOME}/.local/bin:${PATH}" GIT_DIR="${S}" SYNC_TRIGGER_FILE=/nonexistent UPD_TRIGGER_FILE=/nonexistent
    FS_WATCHER=fswatch WATCH_PATH="${w}" SCOPE=. WATCHER_ERRORS=0 RUNNING_CHILD_PID="" DAEMON_RUNNING=1
    export PATH
    eval "$(script_function run_with_timeout)"
    eval "$(script_function wait_for_fs_change)"
    wait_for_fs_change 3
  )
  expect "-t is no timeout" not grep -qx -- "-t" "${S}/args"
  expect "extended regular expressions are off" grep -qx -- "-E" "${S}/args"
  re="$(grep -A1 -x -- "-e" "${S}/args" | tail -n 1)"
  for f in ".git/index" "a/node_modules/x" "a.txt~"; do
    expect "${f} is not excluded" grep -qE -- "${re}" <<< "${w}/${f}"
  done
  for f in "dist/x" "a~b.md" "note.md"; do
    expect "${f} is excluded" not grep -qE -- "${re}" <<< "${w}/${f}"
  done
}

# Both machines write all the time and a's daemon is killed again and again: nothing may be missing afterwards
test_soak_with_kills() {
  start a b
  local i m
  for i in {1..40}; do
    echo "a ${i}" >> "${DIR[a]}/diary-a.txt"
    echo "b ${i}" >> "${DIR[b]}/diary-b.txt"
    for m in a b; do echo "${m}" > "${DIR[$m]}/${m}-${i}.txt"; done
    if (( i % 13 == 0 )); then
      kill_tree KILL "${DAEMON[a]}"
      wait "${DAEMON[a]}" 2> /dev/null
      start a
    fi
    sleep 0.7
  done
  wait_for 60 "a and b to converge" converged a b
  for m in a b; do
    expect "lines of diary-${m} are missing" test "$(git -C "${R}" show "main:diary-${m}.txt")" = "$(printf "${m} %s\n" {1..40})"
    for i in {1..40}; do
      on_remote "${m}-${i}.txt" || die "${m}-${i}.txt is missing"
    done
  done
}

# Stock macOS has no 'timeout'
test_run_without_timeout_command() {
  local code
  code="$(script_function kill_process_tree; script_function stop_running_child; script_function run_with_timeout)"
  cat > "${S}/t.sh" <<EOF2
timeout() { return 127; }
command() { [[ "\$*" == *timeout* ]] && return 1; builtin command "\$@"; }
RUNNING_CHILD_PID=""
${code}
for i in 1 2 3 4 5; do
  start=\${SECONDS}
  out="\$(run_with_timeout 8 echo pushed)" || exit 1
  [[ "\${out}" == pushed ]] || exit 2
  (( SECONDS - start < 3 )) || exit 3
done
start=\${SECONDS}
rc=0
out="\$(run_with_timeout 2 bash -c 'sleep 7.77; true')" || rc=\$?
(( rc == 124 )) || exit 4
(( SECONDS - start < 5 )) || exit 5
rc=0
run_with_timeout 5 bash -c 'exit 3' || rc=\$?
(( rc == 3 )) || exit 6
EOF2
  local rc=0
  bash "${S}/t.sh" || rc=$?
  expect "failed at step ${rc}" test "${rc}" -eq 0
  wait_for 3 "the whole process tree to end" not eval 'ps -A -ww -o args= | grep -q "[s]leep 7.77"'
}

# ------------------------------------------------------------------ self-update

# An installed clone of Syncalibur with its own upstream; machine a and b run from it
self_install() {
  git init -q --bare "${S}/srv/self.git"
  git clone -q "${S}/srv/self.git" "${S}/self" 2> /dev/null
  cp -R "${E2E_APP}/syncalibur.sh" "${E2E_APP}/go.mod" "${E2E_APP}/cmd" "${S}/self/"
  printf 'bin/\nsyncalibur.env\nassets/\n' > "${S}/self/.gitignore"
  git -C "${S}/self" add -A
  git -C "${S}/self" commit -qm v1
  git -C "${S}/self" push -q origin main
  git clone -q "${S}/srv/self.git" "${S}/dev" 2> /dev/null
  mkdir "${S}/self/bin"
  cp "${E2E_APP}/bin/syncalibur" "${S}/self/bin/syncalibur"
  local m
  for m in a b; do
    set_cfg "${m}" 'SYNCALIBUR_SELF_AUTO_UPDATE="true"'
    sed -i.orig '/SELF_AUTO_UPDATE="false"/d' "${S}/${m}.env"
  done
  E2E_APP="${S}/self"
}

release_self() {
  git -C "${S}/dev" add -A
  git -C "${S}/dev" commit -qm "$1"
  git -C "${S}/dev" push -q origin main
}

test_self_update_reloads_fleet() {
  self_install
  start a b
  sed -i.orig 's/● Syncalibur started\./● Syncalibur v-next started./' "${S}/dev/syncalibur.sh"
  rm "${S}/dev/syncalibur.sh.orig"
  printf '\n// v-next\n' >> "${S}/dev/cmd/syncalibur-engine/main.go"
  release_self "v-next"
  touch "${DIR[a]}/.git/syncalibur.upd"
  wait_for 90 "a to run the new version" logged a "v-next started"
  wait_for 30 "b to run the new version" logged b "v-next started"
  expect "the engine is gone" "${S}/self/bin/syncalibur" version > /dev/null
  expect "the supervisor changed" kill -0 "${DAEMON[a]}"
  echo x > "${DIR[a]}/x.txt"
  wait_for 25 "a to go on syncing" file_is b x.txt x
}

test_self_update_broken_build() {
  self_install
  start a
  local before head
  before="$(cksum < "${S}/self/bin/syncalibur")"
  head="$(head_of "${S}/self")"
  echo "this is not go" >> "${S}/dev/cmd/syncalibur-engine/main.go"
  release_self broken
  touch "${DIR[a]}/.git/syncalibur.upd"
  wait_for 60 "the failed update" logged a "does not build here"
  expect "the engine was removed or changed" test "$(cksum < "${S}/self/bin/syncalibur")" = "${before}"
  expect "the clone moved to the broken version" test "$(head_of "${S}/self")" = "${head}"
  expect "leftovers of the build" test "$(find "${S}/self/bin" -name '*.new*' | wc -l)" -eq 0
}

test_self_update_leaves_local_commits() {
  self_install
  start a
  echo mine >> "${S}/self/go.mod.notes"
  git -C "${S}/self" add -A
  git -C "${S}/self" commit -qm mine
  local head
  head="$(head_of "${S}/self")"
  echo docs > "${S}/dev/docs.md"
  release_self docs
  touch "${DIR[a]}/.git/syncalibur.upd"
  wait_for 30 "the report" logged a "has commits of its own"
  expect "local commits were rewritten" test "$(head_of "${S}/self")" = "${head}"
}

eval "${runner}"
