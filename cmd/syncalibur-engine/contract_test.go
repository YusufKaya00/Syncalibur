package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"
)

// Built at runtime so that no credential-shaped text is in the source.
var fakeGitHubToken = "gh" + "p_" + "R7kQ2mXv9TzL4bWc8NfY3hJd6PgS1aUe5KoB"
var fakeAWSSecret = "kP3x/Vb9QmT2wZr7" + "Lc5YhN8dJf4GsA1u" + "Eo6RiB0t"

type testRepo struct {
	t   *testing.T
	dir string
}

func newTestRepo(t *testing.T) *testRepo {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("GIT_CONFIG_NOSYSTEM", "1")
	for _, k := range []string{"SYNCALIBUR_MODE", "SYNCALIBUR_SECRET_SHIELD", "SYNCALIBUR_SHIELD", "SYNCALIBUR_DISABLE_SHIELDS"} {
		t.Setenv(k, "")
	}
	r := &testRepo{t, t.TempDir()}
	r.git("init", "-q")
	r.git("config", "user.email", "test@example.com")
	r.git("config", "user.name", "Test")
	r.git("config", "commit.gpgsign", "false")
	return r
}

func (r *testRepo) git(args ...string) string {
	r.t.Helper()
	out, err := exec.Command("git", append([]string{"-C", r.dir}, args...)...).CombinedOutput()
	if err != nil {
		r.t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return string(out)
}

func (r *testRepo) write(name, content string) {
	r.t.Helper()
	p := filepath.Join(r.dir, filepath.FromSlash(name))
	if err := os.MkdirAll(filepath.Dir(p), 0755); err != nil {
		r.t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0644); err != nil {
		r.t.Skipf("cannot create %q here: %v", name, err)
	}
}

func (r *testRepo) commit(msg string) {
	r.t.Helper()
	r.git("add", "-A")
	r.git("commit", "-q", "-m", msg)
}

type scanResult struct {
	code              int
	out               string
	quarantined, held []string
}

func (r *testRepo) preflight(args ...string) scanResult {
	r.t.Helper()
	tmp := r.t.TempDir()
	q, h := filepath.Join(tmp, "q"), filepath.Join(tmp, "h")
	opts, err := parsePreflightArgs(append([]string{r.dir, "--quarantine-file", q, "--hold-file=" + h}, args...))
	if err != nil {
		r.t.Fatal(err)
	}
	code, out := runPreflightWith(opts)
	return scanResult{code, out, readNULFile(r.t, q), readNULFile(r.t, h)}
}

func readNULFile(t *testing.T, name string) []string {
	t.Helper()
	b, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	if len(b) > 0 && b[len(b)-1] != 0 {
		t.Fatalf("%s is not NUL-terminated: %q", name, b)
	}
	return splitNUL(b)
}

func wantNames(t *testing.T, what string, got []string, want ...string) {
	t.Helper()
	if len(got) == 0 && len(want) == 0 {
		return
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("%s = %q, want %q", what, got, want)
	}
}

func TestPreflightSpecialFileNames(t *testing.T) {
	names := []string{`my "keys".txt`, " lead.txt", "trail.txt ", "comma, pipe|.txt", "ünï çöd.txt", "..notes.txt"}
	if runtime.GOOS != "windows" {
		names = append(names, "tab\tx.txt", "nl\nx.txt", `back\slash.txt`, "-rf.txt", ":(glob)*.txt")
	}
	if runtime.GOOS == "linux" {
		names = append(names, "g\xfcnl\xfck.txt")
	}
	for _, name := range names {
		t.Run(fmt.Sprintf("%q", name), func(t *testing.T) {
			r := newTestRepo(t)
			r.write(name, "k="+fakeGitHubToken+"\n")
			r.write("clean.md", "x\n")
			res := r.preflight()
			if res.code != exitSecrets {
				t.Errorf("working tree: code %d\n%s", res.code, res.out)
			}
			wantNames(t, "working tree quarantine", res.quarantined, name)
			r.git("add", "-A")
			res = r.preflight("--staged-only", "--scope", name)
			if res.code != exitSecrets {
				t.Errorf("index: code %d\n%s", res.code, res.out)
			}
			wantNames(t, "index quarantine", res.quarantined, name)
		})
	}
}

func TestPreflightStagedOnlyReadsIndex(t *testing.T) {
	r := newTestRepo(t)
	r.write("k.txt", "k="+fakeGitHubToken+"\n")
	r.write("gone.txt", "k="+fakeGitHubToken+"\n")
	r.git("add", "-A")
	r.write("k.txt", "clean\n")
	r.write("late.txt", "k="+fakeGitHubToken+"\n")
	if err := os.Remove(filepath.Join(r.dir, "gone.txt")); err != nil {
		t.Fatal(err)
	}
	res := r.preflight("--staged-only")
	if res.code != exitSecrets {
		t.Errorf("code %d, want %d", res.code, exitSecrets)
	}
	wantNames(t, "quarantine", res.quarantined, "gone.txt", "k.txt")

	r.git("rm", "-q", "-f", "--cached", "k.txt", "gone.txt")
	r.write("ok.txt", "x\n")
	r.git("add", "ok.txt")
	if res = r.preflight("--staged-only"); res.code != exitClean {
		t.Errorf("secret only outside the index: code %d\n%s", res.code, res.out)
	}
}

func TestPreflightExitCodesAndFlags(t *testing.T) {
	r := newTestRepo(t)
	if res := r.preflight(); res.code != exitClean {
		t.Fatalf("empty repo: code %d\n%s", res.code, res.out)
	}
	r.write("a.json", `{"a":`)
	res := r.preflight()
	if res.code != exitSyntaxHold {
		t.Errorf("syntax: code %d", res.code)
	}
	wantNames(t, "hold", res.held, "a.json")
	wantNames(t, "quarantine", res.quarantined)
	for _, flag := range []string{"--no-syntax", "--secrets-only", "--no-shield"} {
		if res := r.preflight(flag); res.code != exitClean {
			t.Errorf("%s: code %d, want 0", flag, res.code)
		}
	}
	r.write("sub/k.txt", "k="+fakeGitHubToken+"\n")
	res = r.preflight()
	if res.code != exitSecrets {
		t.Errorf("both: code %d", res.code)
	}
	wantNames(t, "hold", res.held, "a.json")
	wantNames(t, "quarantine", res.quarantined, "sub/k.txt")

	res = r.preflight("--scope", "sub")
	wantNames(t, "scoped hold", res.held)
	wantNames(t, "scoped quarantine", res.quarantined, "sub/k.txt")
	if res = r.preflight("--scope", "a.json"); res.code != exitSyntaxHold {
		t.Errorf("scope a.json: code %d", res.code)
	}
	if res = r.preflight("--scope", "."); res.code != exitSecrets {
		t.Errorf("scope .: code %d", res.code)
	}
	if _, err := parsePreflightArgs([]string{".", "--scope"}); err == nil {
		t.Error("--scope without a value was accepted")
	}
	if _, err := parsePreflightArgs([]string{".", "--staged"}); err == nil {
		t.Error("an unknown option was accepted")
	}
}

func TestPreflightReportsScanFailure(t *testing.T) {
	r := newTestRepo(t)
	r.write("k.txt", "k="+fakeGitHubToken+"\n")
	r.git("add", "-A")

	check := func(what, dir string, args ...string) {
		t.Helper()
		opts, err := parsePreflightArgs(append([]string{dir, "--json"}, args...))
		if err != nil {
			t.Fatal(err)
		}
		code, out := runPreflightWith(opts)
		var res preflightJSONResult
		if err := json.Unmarshal([]byte(out), &res); err != nil {
			t.Fatalf("%s: %v\n%s", what, err, out)
		}
		if code != exitScanFailed || res.ExitCode != exitScanFailed || res.Passed || res.Error == "" {
			t.Errorf("%s: code %d, %+v", what, code, res)
		}
	}
	check("not a repository", t.TempDir())
	check("missing directory", filepath.Join(r.dir, "nope"))
	check("scope outside the repository", r.dir, "--scope", "../x")
	check("unwritable list", r.dir, "--quarantine-file", filepath.Join(r.dir, "no", "such", "dir"))

	oid := strings.TrimSpace(r.git("rev-parse", ":k.txt"))
	if err := os.Remove(filepath.Join(r.dir, ".git", "objects", oid[:2], oid[2:])); err != nil {
		t.Fatal(err)
	}
	check("missing blob", r.dir, "--staged-only")
	if err := os.WriteFile(filepath.Join(r.dir, ".git", "index"), []byte("garbage"), 0644); err != nil {
		t.Fatal(err)
	}
	check("corrupt index", r.dir)
}

func smartStage(t *testing.T, args ...string) []stagingGroup {
	t.Helper()
	var b bytes.Buffer
	if err := runSmartStage(args, &b); err != nil {
		t.Fatal(err)
	}
	var groups []stagingGroup
	for f := splitNUL(b.Bytes()); len(f) > 0; {
		var n int
		if f[0] != "G" {
			t.Fatalf("record starts with %q", f[0])
		}
		if _, err := fmt.Sscan(f[3], &n); err != nil {
			t.Fatal(err)
		}
		groups = append(groups, stagingGroup{f[1], f[2], f[4 : 4+n]})
		f = f[4+n:]
	}
	return groups
}

func TestSmartStageNULRecords(t *testing.T) {
	r := newTestRepo(t)
	r.write("d/first.md", "one\n")
	r.write("app/new.sh", "echo\n")
	r.write("loose.md", "not staged\n")
	r.git("add", "d", "app")
	want := []stagingGroup{{"docs", "docs", []string{"d/first.md"}}, {"app", "feat", []string{"app/new.sh"}}}
	if got := smartStage(t, r.dir, "--staged", "-z"); !reflect.DeepEqual(got, want) {
		t.Errorf("unborn HEAD: %q, want %q", got, want)
	}

	r.write("app/util.sh", strings.Repeat("a line of the file that moves\n", 20))
	r.write("old.md", "old\n")
	r.commit("init")
	r.git("rm", "-q", "old.md")
	r.git("mv", "app/util.sh", "d/util notes, v2.md")
	r.write("notes/Istanbul, 2026.md", "x\n")
	r.write("notes/a|b \"c\" .md", "x\n")
	r.git("add", "-A")
	want = []stagingGroup{{"docs", "docs", []string{"app/util.sh", "d/util notes, v2.md", "notes/Istanbul, 2026.md", `notes/a|b "c" .md`, "old.md"}}}
	if got := smartStage(t, r.dir, "--staged", "-z"); !reflect.DeepEqual(got, want) {
		t.Errorf("got  %q\nwant %q", got, want)
	}
	if got := smartStage(t, r.dir, "--staged", "-z", "--scope", "notes"); len(got) != 1 || len(got[0].Files) != 2 {
		t.Errorf("scoped: %q", got)
	}
	if err := runSmartStage([]string{t.TempDir(), "--staged", "-z"}, &bytes.Buffer{}); err == nil {
		t.Error("no error outside a repository")
	}
}

// A daemon that still runs an older script passes every path of a group to 'git add', which fails for all of them if one
// is neither on disk nor in the index.
func TestSmartStageListsOnlyWhatCanBeAdded(t *testing.T) {
	repo := newRepo(t)
	writeT(t, filepath.Join(repo, "old.md"), "text\n")
	writeT(t, filepath.Join(repo, "gone.md"), "other\n")
	gitT(t, repo, "add", "-A")
	gitT(t, repo, "commit", "-qm", "x")
	gitT(t, repo, "mv", "old.md", "new.md")
	if err := os.Remove(filepath.Join(repo, "gone.md")); err != nil {
		t.Fatal(err)
	}
	var b bytes.Buffer
	if err := runSmartStage([]string{repo}, &b); err != nil {
		t.Fatal(err)
	}
	if got, want := b.String(), "GROUP|docs|docs|new.md,gone.md\n"; got != want {
		t.Errorf("%q, want %q", got, want)
	}
}

// fakeGit puts a script in front of git that runs code first.
func fakeGit(t *testing.T, code string) {
	t.Helper()
	real, err := exec.LookPath("git")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "git"), []byte("#!/bin/sh\n"+code+"\nexec "+real+" \"$@\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
}

func TestSlowGitIsNotHangingGit(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("needs sh")
	}
	repo := newRepo(t)
	var oids []string
	for _, name := range []string{"a", "b", "c", "d"} {
		writeT(t, filepath.Join(repo, name), name)
		oids = append(oids, gitT(t, repo, "hash-object", "-w", name))
	}
	oldSilence, oldLimit := gitBlobSilence, gitCmdTimeout
	defer func() { gitBlobSilence, gitCmdTimeout = oldSilence, oldLimit }()
	gitBlobSilence, gitCmdTimeout = time.Second, time.Second

	read := func() (int, error) {
		n := 0
		return n, readBlobs(repo, oids, func(int, int64, io.Reader) error { n++; return nil })
	}
	real, _ := exec.LookPath("git")
	t.Run("steady", func(t *testing.T) {
		fakeGit(t, `case " $* " in *" cat-file "*) while read -r oid; do sleep 0.4; echo "$oid" | `+real+` -C "`+repo+`" cat-file --batch; done; exit 0 ;; esac`)
		if _, err := read(); err != nil {
			t.Error(err)
		}
	})
	t.Run("silent", func(t *testing.T) {
		fakeGit(t, "exec sleep 20")
		if _, err := read(); err == nil || !strings.Contains(err.Error(), "no answer") {
			t.Errorf("blobs: %v", err)
		}
		if _, err := gitUntracked(repo, ""); err == nil || !strings.Contains(err.Error(), "timed out") {
			t.Errorf("listing: %v", err)
		}
	})
}
