package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCalculateNextVersion(t *testing.T) {
	cases := []struct {
		current string
		bump    SemVerBump
		want    string
	}{
		{"", BumpMajor, "v1.0.0"}, {"", BumpPatch, "v0.0.1"}, {"v1.0.0", BumpMajor, "v2.0.0"}, {"v2.0.0", BumpMinor, "v2.1.0"},
		{"v2.1.0", BumpPatch, "v2.1.1"}, {"v3.3.0-rc1", BumpPatch, ""}, {"vendor", BumpMinor, ""},
	}
	for _, c := range cases {
		got, err := calculateNextVersion(c.current, c.bump)
		if got != c.want || (err != nil) != (c.want == "") {
			t.Errorf("calculateNextVersion(%q, %v) = %q, %v; want %q", c.current, c.bump, got, err, c.want)
		}
	}
}

func TestDescribeRemote(t *testing.T) {
	cases := map[string]string{
		"git@github.com:me/tool.git":            "tool https://github.com/me/tool/commit/%s",
		"https://user@gitlab.com/g/sub/app.git": "app https://gitlab.com/g/sub/app/-/commit/%s",
		"ssh://git@bitbucket.org/me/x":          "x https://bitbucket.org/me/x/commits/%s",
		"git@nas:notes.git":                     "notes ",
		"/srv/usb/notes.git":                    "folder ",
		"":                                      "folder ",
	}
	for remote, want := range cases {
		h := describeRemote(remote, "/x/folder")
		if got := h.Name + " " + h.CommitURL; got != want {
			t.Errorf("%q: %q, want %q", remote, got, want)
		}
	}
}

func TestChangelogSectionGoesBelowTheIntro(t *testing.T) {
	text := ""
	for _, v := range []string{"v1.0.0", "v1.1.0", "v1.2.0"} {
		text = insertChangelogSection(text, generateChangelog(v, "2026-01-01", []CommitInfo{{Type: "fix", Description: "x"}}, ""))
	}
	var at []int
	for _, s := range []string{"# Changelog", "All notable changes", "## [v1.2.0]", "## [v1.1.0]", "## [v1.0.0]"} {
		if strings.Count(text, s) != 1 {
			t.Fatalf("%q appears %d times:\n%s", s, strings.Count(text, s), text)
		}
		at = append(at, strings.Index(text, s))
	}
	for i := 1; i < len(at); i++ {
		if at[i] < at[i-1] {
			t.Fatalf("wrong order:\n%s", text)
		}
	}
	own := "# Log\n\nhello\n\n## [Unreleased]\n- soon\n\n## 1.0.0\n- old\n"
	if got := insertChangelogSection(own, "## [v1.1.0]\n- new"); got != "# Log\n\nhello\n\n## [Unreleased]\n- soon\n\n## [v1.1.0]\n- new\n\n## 1.0.0\n- old\n" {
		t.Errorf("got %q", got)
	}
}

type releaseFixture struct{ repo, remote string }

// newReleaseRepo has a tag v1.0.0 and one unreleased fix, all pushed.
func newReleaseRepo(t *testing.T) releaseFixture {
	t.Helper()
	if os.Getenv("PATH") != "" { // no test may reach a real gh
		bin := t.TempDir()
		if err := os.WriteFile(filepath.Join(bin, "gh"), []byte("#!/bin/sh\necho \"gh $*\" >> \"$HOME/gh.calls\"\necho 'gh says no' >&2\nexit ${GH_EXIT:-1}\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	}
	repo := newClone(t)
	gitT(t, repo, "tag", "v1.0.0")
	writeT(t, filepath.Join(repo, "a.txt"), "a")
	gitT(t, repo, "add", ".")
	gitT(t, repo, "commit", "-q", "-m", "fix: tab\tinside")
	gitT(t, repo, "push", "-q", "origin", "main", "--tags")
	return releaseFixture{repo, gitT(t, repo, "remote", "get-url", "origin")}
}

func (f releaseFixture) expectNothingReleased(t *testing.T, what string, err error, head string) {
	t.Helper()
	if err == nil {
		t.Errorf("%s: reported as a success", what)
	}
	if got := gitT(t, f.repo, "rev-parse", "HEAD"); got != head {
		t.Errorf("%s: HEAD moved", what)
	}
	if tags := gitT(t, f.repo, "tag"); tags != "v1.0.0" {
		t.Errorf("%s: local tags %q", what, tags)
	}
	if tags := gitT(t, f.remote, "tag"); tags != "v1.0.0" {
		t.Errorf("%s: remote tags %q", what, tags)
	}
	if fileExists(filepath.Join(f.repo, "CHANGELOG.md")) {
		t.Errorf("%s: CHANGELOG.md left behind", what)
	}
}

func hookT(t *testing.T, gitDir, name, body string) {
	t.Helper()
	path := filepath.Join(gitDir, "hooks", name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}

func TestReleaseWorks(t *testing.T) {
	f := newReleaseRepo(t)
	gitT(t, f.repo, "tag", "v1.1.0-rc1")
	gitT(t, f.repo, "tag", "vendor-import")
	writeT(t, filepath.Join(f.repo, "untracked.txt"), "mine")
	if err := runRelease(f.repo, releaseOptions{Bump: "auto"}); err != nil {
		t.Fatal(err)
	}
	if got := gitT(t, f.repo, "describe", "--exact-match"); got != "v1.0.1" {
		t.Errorf("HEAD is %s", got)
	}
	if got := gitT(t, f.remote, "rev-parse", "main", "v1.0.1^{commit}"); strings.Count(got, gitT(t, f.repo, "rev-parse", "HEAD")) != 2 {
		t.Errorf("remote has %s", got)
	}
	if got := gitT(t, f.repo, "show", "--name-only", "--format=", "HEAD"); got != "CHANGELOG.md" {
		t.Errorf("release commit contains %q", got)
	}
	log, _ := os.ReadFile(filepath.Join(f.repo, "CHANGELOG.md"))
	if !strings.Contains(string(log), "- tab inside (`") || strings.Contains(string(log), "yncalibur") || strings.Contains(string(log), "://") {
		t.Errorf("changelog:\n%s", log)
	}
}

func TestReleaseFailuresAreFailures(t *testing.T) {
	cases := map[string]func(t *testing.T, f releaseFixture){
		"push rejected": func(t *testing.T, f releaseFixture) {
			hookT(t, f.remote, "update", `case "$1" in refs/heads/*) exit 1 ;; esac`)
		},
		"tag rejected": func(t *testing.T, f releaseFixture) {
			hookT(t, f.remote, "update", `case "$1" in refs/tags/*) exit 1 ;; esac`)
		},
		"commit refused by a hook": func(t *testing.T, f releaseFixture) { hookT(t, filepath.Join(f.repo, ".git"), "pre-commit", "exit 1") },
		"staged file": func(t *testing.T, f releaseFixture) {
			writeT(t, filepath.Join(f.repo, "staged.txt"), "x")
			gitT(t, f.repo, "add", "staged.txt")
		},
		"behind": func(t *testing.T, f releaseFixture) {
			other := filepath.Join(t.TempDir(), "other")
			gitT(t, f.repo, "clone", "-q", f.remote, other)
			gitT(t, other, "commit", "-q", "--allow-empty", "-m", "theirs")
			gitT(t, other, "push", "-q")
		},
		"detached": func(t *testing.T, f releaseFixture) { gitT(t, f.repo, "checkout", "-q", "--detach") },
		"unreachable": func(t *testing.T, f releaseFixture) {
			gitT(t, f.repo, "remote", "set-url", "origin", "/no/such/repo.git")
		},
	}
	for name, breakIt := range cases {
		f := newReleaseRepo(t)
		breakIt(t, f)
		head := gitT(t, f.repo, "rev-parse", "HEAD")
		err := runRelease(f.repo, releaseOptions{Bump: "auto"})
		f.expectNothingReleased(t, name, err, head)
	}
}

func TestReleaseUsesTheProjectsOwnNameAndLinks(t *testing.T) {
	f := newReleaseRepo(t)
	gitT(t, f.repo, "config", "url."+f.remote+".insteadOf", "https://github.com/someone/tool.git")
	gitT(t, f.repo, "remote", "set-url", "origin", "https://github.com/someone/tool.git")
	err := runRelease(f.repo, releaseOptions{Bump: "minor", Draft: true})
	if err == nil || !strings.Contains(err.Error(), "gh says no") {
		t.Errorf("failed GitHub release: %v", err)
	}
	log, _ := os.ReadFile(filepath.Join(f.repo, "CHANGELOG.md"))
	if !strings.Contains(string(log), "](https://github.com/someone/tool/commit/") {
		t.Errorf("changelog:\n%s", log)
	}
	home, _ := os.UserHomeDir()
	calls, _ := os.ReadFile(filepath.Join(home, "gh.calls"))
	if s := string(calls); !strings.Contains(s, "release create v1.1.0") || !strings.Contains(s, "--title tool v1.1.0") || !strings.Contains(s, "--draft") {
		t.Errorf("gh called as %q", s)
	}
}

func TestReleaseBumpsSyncaliburItself(t *testing.T) {
	f := newReleaseRepo(t)
	engine := filepath.Join(f.repo, "cmd", "syncalibur-engine", "main.go")
	writeT(t, engine, "package main\n\nconst (\n\tSyncaliburVersion   = \"v1.4.2\"\n)\n")
	writeT(t, filepath.Join(f.repo, "syncalibur.sh"), "#!/bin/bash\nSYNCALIBUR_PLATFORM_VERSION=\"v1.4.2\"\n")
	writeT(t, filepath.Join(f.repo, "site", "index.html"), "<p>v1.4.2 1.4.2 11.4.2</p>\n")
	gitT(t, f.repo, "add", ".")
	gitT(t, f.repo, "commit", "-q", "-m", "feat: x")
	if err := runRelease(f.repo, releaseOptions{Bump: "auto"}); err != nil {
		t.Fatal(err)
	}
	for file, want := range map[string]string{
		"cmd/syncalibur-engine/main.go": `	SyncaliburVersion   = "v1.5.0"`, "syncalibur.sh": `SYNCALIBUR_PLATFORM_VERSION="v1.5.0"`, "site/index.html": "<p>v1.5.0 1.5.0 11.4.2</p>",
	} {
		if body := gitT(t, f.repo, "show", "v1.5.0:"+file); !strings.Contains(body, want) {
			t.Errorf("%s: %s", file, body)
		}
	}
	if s := gitT(t, f.repo, "status", "--porcelain"); s != "" {
		t.Errorf("left behind: %s", s)
	}
}

func TestVersionIgnoresTheCurrentProject(t *testing.T) {
	repo := newRepo(t)
	gitT(t, repo, "tag", "v9.9.9")
	chdirT(t, repo)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stdout
	os.Stdout = w
	printVersion()
	os.Stdout = old
	w.Close()
	buf := make([]byte, 4096)
	n, _ := r.Read(buf)
	if out := string(buf[:n]); !strings.Contains(out, SyncaliburVersion) || strings.Contains(out, "9.9.9") || strings.Contains(out, gitT(t, repo, "rev-parse", "--short", "HEAD")) {
		t.Errorf("version prints %q", out)
	}
}

func TestReleaseTakesTheUnreleasedNotes(t *testing.T) {
	old := "# Changelog\n\nIntro.\n\n## [Unreleased]\n\n### Data safety\n- By hand.\n\n## [v1.0.0] - 2026-01-01\n\n- old\n"
	rest, section := takeUnreleased(old, "## [v1.1.0] - 2026-02-02\n\n### Fixes\n- generated\n")
	got := insertChangelogSection(rest, section)
	want := "# Changelog\n\nIntro.\n\n## [v1.1.0] - 2026-02-02\n\n### Data safety\n- By hand.\n\n### Fixes\n- generated\n\n## [v1.0.0] - 2026-01-01\n\n- old\n"
	if got != want {
		t.Errorf("got\n%s", got)
	}
	// Without such a section, or with an empty one, nothing is added
	for _, text := range []string{"# Log\n\n## v1\n- a\n", "# Log\n\n## Unreleased\n\n## v1\n- a\n"} {
		if rest, section := takeUnreleased(text, "## v2\n\n- b\n"); rest != "# Log\n\n## v1\n- a\n" || section != "## v2\n\n- b\n" {
			t.Errorf("%q became %q and %q", text, rest, section)
		}
	}
}
