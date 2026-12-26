package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"
)

func cockpitFixture() *cockpitState {
	st := &cockpitState{Now: time.Date(2026, 12, 13, 18, 30, 0, 0, time.Local), Loaded: true, Logo: defaultEmbeddedLogoLines,
		LogFile: "/home/user/projects/a-repository-with-a-long-name/.git/syncalibur.log"}
	st.T.repoState = repoState{Root: "/home/user/projects/a-repository-with-a-long-name/" + strings.Repeat("deep/", 20) + "日本語", Managed: true, Daemon: true,
		DaemonPID: 123456, Mode: "autopilot", Branch: "feature/" + strings.Repeat("long-", 12), Ahead: 3, Behind: 2, LastPush: "18:29:59", PushState: "IN_SYNC"}
	st.T.TreeKnown, st.T.Tree = true, workTree{1, 2, 3, 4}
	st.T.TotalCommits, st.T.Subject = 12345, "abc1234 fix: "+strings.Repeat("日本語 ", 30)
	st.T.Velocity.Sparkline = "▂▃▄▅▆▇█ (1234 commits/7d • 176.3/d • peak 400)"
	for i := 0; i < 200; i++ {
		st.Logs = append(st.Logs, fmt.Sprintf("[2026-12-13 18:29:%02d] ✓ Committed %d file(s): %s", i%60, i, strings.Repeat("日本語テスト", i%40)))
	}
	return st
}

func TestCockpitFitsEveryTerminal(t *testing.T) {
	for _, depth := range []int{0, 24} {
		applyPalette(depth)
		for _, size := range [][2]int{{80, 24}, {60, 14}, {60, 13}, {40, 15}, {20, 5}, {5, 2}, {200, 60}, {95, 28}, {96, 28}, {106, 40}, {107, 27}, {300, 100}} {
			cols, rows := size[0], size[1]
			variants := map[string]func(*cockpitState){
				"normal":   func(*cockpitState) {},
				"loading":  func(st *cockpitState) { st.Loaded = false },
				"no logs":  func(st *cockpitState) { st.Logs = nil },
				"help":     func(st *cockpitState) { st.Help = true },
				"search":   func(st *cockpitState) { st.Searching, st.Query = true, strings.Repeat("çığ日本", 40) },
				"scrolled": func(st *cockpitState) { st.Scroll, st.Pan = 150, 30 },
				"flash":    func(st *cockpitState) { st.flash("", strings.Repeat("日本語", 90), time.Minute) },
				"confirm":  func(st *cockpitState) { st.Confirm, st.ConfirmUntil = "undo", st.Now.Add(time.Second) },
				"shield":   func(st *cockpitState) { st.T.ShieldOff = true },
				"failure": func(st *cockpitState) {
					st.T.Failure = failureReport{"t", "GIT PUSH", strings.Repeat("x", 300), "hint"}
				},
				"off":       func(st *cockpitState) { st.T.Daemon = false },
				"compact":   func(st *cockpitState) { st.Compact = true },
				"no emblem": func(st *cockpitState) { st.Logo = nil },
			}
			for name, change := range variants {
				st := cockpitFixture()
				change(st)
				lines := renderCockpit(st, cols, rows)
				if len(lines) > rows || len(lines) == 0 {
					t.Errorf("%dx%d %s: %d lines", cols, rows, name, len(lines))
				}
				for i, l := range lines {
					if w := cellWidth(l); w > cols {
						t.Errorf("%dx%d %s: line %d is %d wide: %q", cols, rows, name, i, w, l)
					}
				}
			}
		}
	}
	applyPalette(0)
}

func screenOf(st *cockpitState, cols, rows int) string {
	return strings.Join(renderCockpit(st, cols, rows), "\n")
}

func TestCockpitShowsWhatMatters(t *testing.T) {
	at80 := func(change func(*cockpitState)) string {
		st := cockpitFixture()
		change(st)
		return screenOf(st, 80, 24)
	}
	expect := func(what, screen string, subs ...string) {
		t.Helper()
		for _, s := range subs {
			if !strings.Contains(screen, s) {
				t.Errorf("%s: %q missing in\n%s", what, s, screen)
			}
		}
	}
	expect("queued", at80(func(*cockpitState) {}), "SYNCALIBUR", "Autopilot", "DAEMON ON (PID 123456)", "QUEUED 3", "2 behind", "日本語", "[?] Help", "[q] Quit")
	expect("conflict", at80(func(st *cockpitState) { st.T.PushState, st.T.PushDetails = "BLOCKED_CONFLICT", "a.txt" }), "CONFLICT", "a.txt")
	expect("failure", at80(func(st *cockpitState) {
		st.T.PushState, st.T.Failure = "FAILED", failureReport{"t", "GIT PUSH", "rejected by server", "pull first"}
	}), "FAILED", "GIT PUSH: rejected by server")
	expect("failure hint", at80(func(st *cockpitState) {
		st.T.Failure = failureReport{"t", "GIT PUSH", "rejected by server", "pull first"}
		st.Now = st.Now.Add(5 * time.Second)
	}), "pull first")
	expect("daemon off", at80(func(st *cockpitState) { st.T.Daemon = false }), "DAEMON OFF", "syncalibur start")
	expect("shields at 14 rows", func() string { st := cockpitFixture(); st.T.ShieldOff = true; return screenOf(st, 60, 14) }(), "SHIELDS OFF")
	expect("small", screenOf(cockpitFixture(), 40, 15), "enlarge the terminal (60x14)")

	// The log follows its end, and stays put while the reader is further up
	st := cockpitFixture()
	last := func() string { l := renderCockpit(st, 80, 24); return l[len(l)-2] }
	if !strings.Contains(last(), "Committed 199 ") {
		t.Errorf("not following: %q", last())
	}
	st.Scroll = 10
	before := last()
	st.setLogs(append(append([]string{}, st.Logs[5:]...), "new 1", "new 2"))
	if !strings.Contains(before, "Committed 189 ") || last() != before {
		t.Errorf("view moved from %q to %q", before, last())
	}
	handleKeys(st, []byte("f"))
	if !strings.Contains(last(), "new 2") {
		t.Errorf("[f] does not follow: %q", last())
	}
	handleKeys(st, []byte("g"))
	renderCockpit(st, 80, 24)
	top := last()
	handleKeys(st, []byte("j"))
	if last() == top {
		t.Error("the first [j] after [g] does nothing")
	}
}

func TestCockpitWithoutColoursHasNoEscapes(t *testing.T) {
	applyPalette(0)
	if findLogo("", t.TempDir()) != nil {
		t.Error("emblem offered to a terminal without colours")
	}
	st := cockpitFixture()
	st.Logo = nil
	if s := screenOf(st, 200, 60); strings.Contains(s, "\033") {
		t.Errorf("escape sequence in %q", s)
	}
	st.Help = true
	if s := screenOf(st, 80, 24); strings.Contains(s, "\033") {
		t.Errorf("escape sequence in %q", s)
	}
}

func TestCockpitHelpListsEveryKey(t *testing.T) {
	for _, size := range [][2]int{{80, 24}, {100, 40}, {60, 14}} {
		st := cockpitFixture()
		st.Help = true
		s := screenOf(st, size[0], size[1])
		for _, k := range cockpitKeys {
			if !strings.Contains(s, strings.Fields(k.keys)[0]) || !strings.Contains(s, k.text[:min(12, len(k.text))]) {
				t.Errorf("%v: %q missing", size, k.text)
			}
		}
	}
}

func TestCockpitKeys(t *testing.T) {
	type step struct{ in, want string }
	cases := []struct {
		name  string
		steps []step
		check func(*cockpitState) string
	}{
		{"plain commands", []step{{"s", "sync"}, {"p", "pause"}, {"b", "pull"}, {"m", "mode"}, {"y", "redo"}, {"c", "check"}, {"d", "doctor"}, {"u", "update"}, {"q", "quit"}}, nil},
		{"undo needs two presses", []step{{"z", ""}, {"z", "undo"}, {"z", ""}}, nil},
		{"another key cancels the undo", []step{{"z", ""}, {"j", ""}, {"z", ""}}, nil},
		{"esc cancels the undo", []step{{"z", ""}, {"\x1b", ""}, {"z", ""}}, nil},
		{"shields off needs two presses", []step{{"x", ""}, {"x", "shield"}}, nil},
		{"nothing to abort", []step{{"a", ""}, {"a", ""}}, nil},
		{"help swallows the next key", []step{{"?", ""}, {"z", ""}, {"p", "pause"}}, nil},
		{"esc closes help", []step{{"?", ""}, {"\x1b", ""}, {"\x1b", "quit"}}, nil},
		{"esc clears the filter first", []step{{"/", ""}, {"q\r", ""}, {"\x1b", ""}, {"\x1b", "quit"}},
			nil},
		{"filter text", []step{{"/", ""}, {"çıx", ""}, {"\x7f", ""}, {"ğ\r", ""}},
			func(st *cockpitState) string { return st.Query }},
		{"split rune", []step{{"/", ""}, {"\xc4", ""}, {"\x9f", ""}, {"\r", ""}}, func(st *cockpitState) string { return "çı" + st.Query }},
		{"ctrl-c in the filter", []step{{"/", ""}, {"\x03", "quit"}}, nil},
		{"ctrl+arrow is no letter", []step{{"\x1b[1;5A\x1b[1;5D", ""}}, nil},
		{"alt+z is no undo", []step{{"\x1bz\x1bz", ""}}, nil},
		{"held arrow cut by the read", []step{{"\x1b[A\x1b", ""}, {"[A", ""}}, nil},
		{"pasted text runs nothing", []step{{"\x1b[200~ssppyyq\x1b[201~", ""}, {"s", "sync"}}, nil},
		{"unknown sequences", []step{{"\x1b[15~\x1bOP\x1b[<0;1;2M", ""}}, nil},
	}
	for _, c := range cases {
		st := cockpitFixture()
		for i, s := range c.steps {
			if got := strings.Join(handleKeys(st, []byte(s.in)), " "); got != s.want {
				t.Errorf("%s, step %d (%q): %q, want %q", c.name, i, s.in, got, s.want)
			}
		}
		if c.check != nil && c.check(st) != "çığ" {
			t.Errorf("%s: %q", c.name, c.check(st))
		}
	}

	st := cockpitFixture()
	handleKeys(st, []byte("z"))
	if !strings.Contains(screenOf(st, 80, 24), "undo commit abc1234") {
		t.Error("the question doesn't name the commit")
	}
	st.Now = st.Now.Add(confirmWithin + time.Second)
	if got := handleKeys(st, []byte("z")); len(got) != 0 {
		t.Error("a late second press still undoes")
	}
}

// Every command must reach the repository on screen, whatever the current directory and the global config are.
func TestCockpitCommandsTargetTheShownRepo(t *testing.T) {
	repo, elsewhere := newRepo(t), newRepo(t)
	record := filepath.Join(t.TempDir(), "calls")
	script := filepath.Join(t.TempDir(), "syncalibur.sh")
	writeT(t, script, "#!/bin/bash\necho \"$PWD|$SYNCALIBUR_REPO_PATH|$*\" >> '"+record+"'\necho first; echo; echo 'last line'; exit ${FAKE_EXIT:-0}\n")
	t.Setenv("SYNCALIBUR_REPO_PATH", elsewhere)
	chdirT(t, elsewhere)

	tel := telemetry{repoState: readRepoState(repo, "")}
	want := map[string]string{"pull": "pull " + repo, "undo": "undo " + repo, "redo": "redo " + repo, "abort": "abort " + repo,
		"mode": "mode manual", "pause": "pause " + repo, "doctor": "doctor", "sync": "save"}
	results := make(chan commandResult, 1)
	for command, args := range want {
		os.Remove(record)
		cmd, name, msg := cockpitCommand(command, script, tel)
		if cmd == nil {
			t.Fatalf("%s: %s", command, msg)
		}
		startCommand(name, cmd, results)
		if r := <-results; r.Err != nil || r.Line != "last line" {
			t.Errorf("%s: %+v", command, r)
		}
		got, _ := os.ReadFile(record)
		if strings.TrimSpace(string(got)) != repo+"|"+repo+"|"+args {
			t.Errorf("%s ran as %q", command, got)
		}
	}

	t.Setenv("FAKE_EXIT", "3")
	cmd, name, _ := cockpitCommand("pull", script, tel)
	startCommand(name, cmd, results)
	if s := (<-results).String(); s != "pull failed (exit 3): last line" {
		t.Errorf("failure shown as %q", s)
	}

	// A configured subfolder stays the scope of what may be committed
	sub := filepath.Join(repo, "notes")
	writeT(t, filepath.Join(sub, "a.txt"), "x")
	t.Setenv("SYNCALIBUR_REPO_PATH", sub)
	if got := watchPathFor("", repo); got != sub {
		t.Errorf("scope widened to %s", got)
	}
}

func TestCockpitSyncWithADaemonAsksTheDaemon(t *testing.T) {
	repo := newRepo(t)
	tel := telemetry{repoState: readRepoState(repo, "")}
	tel.Daemon = true
	if cmd, _, msg := cockpitCommand("sync", "", tel); cmd != nil || !strings.Contains(msg, "requested") || !fileExists(filepath.Join(repo, ".git", "syncalibur.sync")) {
		t.Errorf("sync: %v %q", cmd, msg)
	}
	os.Remove(filepath.Join(repo, ".git", "syncalibur.sync"))
	tel.Paused = true
	if _, _, msg := cockpitCommand("sync", "", tel); !strings.Contains(msg, "paused") || fileExists(filepath.Join(repo, ".git", "syncalibur.sync")) {
		t.Errorf("sync while paused: %q", msg)
	}
}

func TestParsePorcelain(t *testing.T) {
	cases := map[string]string{
		"": "clean", " M a\n": "1 unstaged", " M a\n M b\n": "2 unstaged", "M  a\n?? b\n": "1 staged, 1 untracked",
		"MM a\nR  a -> b": "2 staged", "UU a\nAA b\n D c": "2 conflicted, 1 unstaged",
	}
	for in, want := range cases {
		if got := parsePorcelain(in).String(); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
}

// The cockpit is left open all day: git may only run when there is something new to read.
func TestCollectorLeavesGitAlone(t *testing.T) {
	repo := newRepo(t)
	real, err := exec.LookPath("git")
	if err != nil {
		t.Fatal(err)
	}
	bin, calls := t.TempDir(), filepath.Join(t.TempDir(), "calls")
	if err := os.WriteFile(filepath.Join(bin, "git"), []byte("#!/bin/sh\necho \"$*\" >> '"+calls+"'\nexec '"+real+"' \"$@\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	count := func() int {
		data, _ := os.ReadFile(calls)
		os.Remove(calls)
		return strings.Count(string(data), "\n")
	}

	c := collector{root: repo}
	now := time.Now()
	first := c.collect(now, false)
	if first.TotalCommits != 1 || first.Velocity.Today != 1 || !strings.HasSuffix(first.Subject, " init") || !first.TreeKnown {
		t.Errorf("first reading: %+v", first)
	}
	count()
	for i := 1; i <= 10; i++ {
		c.collect(now.Add(time.Duration(i)*time.Second), false)
	}
	if n := count(); n > 3 {
		t.Errorf("%d git calls in 10 idle seconds", n)
	}

	writeT(t, filepath.Join(repo, "a"), "x")
	gitT(t, repo, "add", "a")
	gitT(t, repo, "commit", "-q", "-m", "second")
	if got := c.collect(now.Add(12*time.Second), false); got.TotalCommits != 2 || !strings.HasSuffix(got.Subject, " second") {
		t.Errorf("new commit not noticed: %d %q", got.TotalCommits, got.Subject)
	}
	gitT(t, repo, "tag", "v1.2.3")
	gitT(t, repo, "tag", "v2.0.0-rc1")
	gitT(t, repo, "tag", "vendor-import")
	if got := c.collect(now.Add(13*time.Second), false); got.Tag != "v1.2.3" {
		t.Errorf("tag %q", got.Tag)
	}
	// Same HEAD, next day
	if got := c.collect(now.Add(24*time.Hour), false); got.Velocity.Today != 0 || got.Velocity.Total7d != 2 {
		t.Errorf("after midnight: %+v", got.Velocity)
	}
}

func TestSparklineShowsEveryDayWithCommits(t *testing.T) {
	repo := newRepo(t)
	now := time.Now()
	for i := 0; i < 11; i++ {
		gitT(t, repo, "commit", "-q", "--allow-empty", "-m", "x")
	}
	yesterday := now.AddDate(0, 0, -1).Format(time.RFC3339)
	cmd := exec.Command("git", "-C", repo, "commit", "-q", "--allow-empty", "-m", "y")
	cmd.Env = append(os.Environ(), "GIT_COMMITTER_DATE="+yesterday)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v %s", err, out)
	}
	if line := commitVelocityAt(repo, now).Sparkline; !regexp.MustCompile(`^·····▂█ `).MatchString(line) {
		t.Errorf("sparkline %q", line)
	}
}

func TestWatchFitsWithWideLogLines(t *testing.T) {
	st := renderBase(t)
	e, ok := parseLogLine("[2026-12-13 18:29:10] ✓ Committed 1 file(s): \033[2J" + strings.Repeat("日本語", 60))
	if !ok || strings.Contains(e.Text, "\033") {
		t.Fatalf("%v %q", ok, e.Text)
	}
	st.Events = []Event{e}
	for _, l := range renderWatch(st, 100, 20) {
		if w := cellWidth(l); w > 100 {
			t.Errorf("%d cells: %q", w, l)
		}
	}
	st.State.PushState = "BLOCKED_CONFLICT"
	if !hasLine(renderWatch(st, 100, 20), "CONFLICT") {
		t.Error("watch hides a conflict")
	}
}
