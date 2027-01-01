package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestConfigValue(t *testing.T) {
	file := filepath.Join(t.TempDir(), "c.env")
	cases := map[string]string{
		"MODE=manual # note\n":             "manual",
		"MODE=manual\nMODE=autopilot\n":    "manual",
		"export MODE = \"manual\"   # x\n": "manual",
		"SYNCALIBUR_MODE='manual'\r\n":     "manual",
		"#MODE=manual\n":                   "",
		"MODE=   # leave empty\n":          "",
		"MODE=\"a#b\" # was \"c\"\n":       "a#b",
		"MODEL=manual\nMODE_X=manual\n":    "",
		"mode=manual":                      "manual",
		"MODE=a#b\n":                       "a#b",
	}
	for body, want := range cases {
		writeT(t, file, body)
		if got, _ := configValue(file, "MODE", "SYNCALIBUR_MODE"); got != want {
			t.Errorf("%q: %q, want %q", body, got, want)
		}
	}
}

func TestModePrecedence(t *testing.T) {
	repo := newRepo(t)
	other := t.TempDir()
	global, fleet := filepath.Join(other, "my.env"), filepath.Join(other, "repos.list")
	expect := func(what, want string) {
		t.Helper()
		if got := resolveEffectiveRepoMode(repo, ""); got != want {
			t.Errorf("%s: %s, want %s", what, got, want)
		}
	}
	expect("default", "autopilot")
	writeT(t, global, "SYNCALIBUR_MODE=manual\n")
	t.Setenv("SYNCALIBUR_CONFIG", global)
	expect("SYNCALIBUR_CONFIG", "manual")
	t.Setenv("SYNCALIBUR_MODE", "autopilot")
	expect("environment", "autopilot")
	writeT(t, fleet, repo+" [mode=manual]\n")
	t.Setenv("SYNCALIBUR_FLEET_LIST", fleet)
	expect("fleet list", "manual")
	writeT(t, filepath.Join(repo, ".syncalibur"), "MODE=manual\nMODE=autopilot\n")
	expect(".syncalibur", "autopilot")
	if got := resolveEffectiveRepoMode(repo, "manual"); got != "autopilot" {
		t.Errorf("the daemon reads .syncalibur before the fleet entry, the table shows %s", got)
	}
	gitT(t, repo, "config", "syncalibur.mode", "manual")
	expect("git config", "manual")

	wt := filepath.Join(t.TempDir(), "wt")
	gitT(t, repo, "worktree", "add", "-q", wt)
	if got := resolveEffectiveRepoMode(wt, ""); got != "manual" {
		t.Errorf("git config in a worktree: %s", got)
	}
}

func TestParseFleetEntryPaths(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"my notes", "c#proj", "a+b", "[x]", "x manual", "x", "x #1", "x #1 [y]", "x [mode=y] z"} {
		path := filepath.Join(dir, name)
		if err := os.Mkdir(path, 0o755); err != nil {
			t.Fatal(err)
		}
		for suffix, mode := range map[string]string{"": "", " [mode=manual]": "manual", " [mode=manual] [remote=x] # note": "manual", " mode=manual": "manual", " idle": "manual", " pr  # [mode=manual]": "autopilot"} {
			got := parseFleetEntry(path + suffix)
			if got == nil || got.Path != path || got.Mode != mode {
				t.Errorf("%q: %+v", name+suffix, got)
			}
		}
	}
}

func TestDaemonStartCommand(t *testing.T) {
	for repo, want := range map[string]string{
		"/home/me/notes":    "syncalibur start /home/me/notes",
		"/home/me/my notes": "syncalibur start '/home/me/my notes'",
		"/home/it's":        `syncalibur start '/home/it'\''s'`,
	} {
		if got := daemonStartCommand(repo); got != want {
			t.Errorf("got %s, want %s", got, want)
		}
	}
}
