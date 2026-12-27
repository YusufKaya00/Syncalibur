package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// Paths are raw bytes as git stores them: always read listings with -z, never trim or unquote them.

const (
	modeSymlink   = "120000"
	modeSubmodule = "160000"
)

// Only against a git that hangs (a dead network drive, a clean filter that waits): a large repository on a slow disk may
// take minutes, and giving up there would mean that it is never committed.
var (
	gitCmdTimeout  = 30 * time.Minute
	gitBlobSilence = 5 * time.Minute // without any answer
)

// scanItem is one path that a commit would add or change.
type scanItem struct {
	path     string
	mode     string // git file mode, "" for untracked files
	oid      string // blob to scan; "" = read the working tree
	headOID  string // blob of the same path in HEAD, "" if new
	unmerged bool
}

func gitCommandContext(ctx context.Context, root string, args ...string) *exec.Cmd {
	full := []string{"--literal-pathspecs", "-c", "diff.relative=false", "-c", "core.quotePath=false", "-c", "color.ui=false"}
	if root != "" {
		full = append([]string{"-C", root}, full...)
	}
	cmd := exec.CommandContext(ctx, "git", append(full, args...)...)
	// Reading must not take index.lock away from the user's own git commands.
	cmd.Env = append(os.Environ(), "GIT_OPTIONAL_LOCKS=0", "LC_ALL=C")
	cmd.WaitDelay = time.Second
	return cmd
}

func gitOutput(root string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), gitCmdTimeout)
	defer cancel()
	cmd := gitCommandContext(ctx, root, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return nil, fmt.Errorf("git %s: timed out after %s", args[0], gitCmdTimeout)
		}
		return nil, gitError(args[0], stderr.String(), err)
	}
	return stdout.Bytes(), nil
}

func gitError(what, stderr string, err error) error {
	for _, line := range strings.Split(stderr, "\n") {
		if line = strings.TrimSpace(line); line != "" && !strings.HasPrefix(line, "warning:") {
			return errors.New(strings.TrimPrefix(line, "fatal: "))
		}
	}
	return fmt.Errorf("git %s: %w", what, err)
}

func gitTopLevel(dir string) (string, error) {
	out, err := gitOutput(dir, "rev-parse", "--show-toplevel")
	if err != nil {
		return "", err
	}
	top := strings.TrimSuffix(strings.TrimSuffix(string(out), "\n"), "\r")
	if top == "" {
		return "", errors.New("not a working tree")
	}
	return top, nil
}

// scopeArgs turns --scope into pathspec arguments. "" and "." mean everything.
func scopeArgs(root, scope string) []string {
	if filepath.IsAbs(scope) {
		if rel, err := filepath.Rel(root, scope); err == nil {
			scope = filepath.ToSlash(rel)
		}
	}
	if scope == "" || scope == "." || scope == "./" {
		return nil
	}
	return []string{"--", scope}
}

func splitNUL(out []byte) []string {
	s := strings.TrimSuffix(string(out), "\x00")
	if s == "" {
		return nil
	}
	return strings.Split(s, "\x00")
}

type rawEntry struct {
	oldMode, newMode, oldOID, newOID string
	status                           byte
	path                             string
}

func gitDiffRaw(root, scope string, cached bool) ([]rawEntry, error) {
	args := []string{"diff", "--raw", "-z", "--no-abbrev", "--no-renames", "--no-ext-diff", "--no-color", "--ignore-submodules=dirty"}
	if cached {
		args = append(args, "--cached")
	}
	out, err := gitOutput(root, append(args, scopeArgs(root, scope)...)...)
	if err != nil {
		return nil, err
	}
	fields := splitNUL(out)
	if len(fields)%2 != 0 {
		return nil, errors.New("unreadable git diff listing")
	}
	entries := make([]rawEntry, 0, len(fields)/2)
	for i := 0; i < len(fields); i += 2 {
		meta := strings.Fields(strings.TrimPrefix(fields[i], ":"))
		if !strings.HasPrefix(fields[i], ":") || len(meta) != 5 || fields[i+1] == "" {
			return nil, errors.New("unreadable git diff listing")
		}
		entries = append(entries, rawEntry{meta[0], meta[1], zeroToEmpty(meta[2]), zeroToEmpty(meta[3]), meta[4][0], fields[i+1]})
	}
	return entries, nil
}

func zeroToEmpty(oid string) string {
	if strings.Trim(oid, "0") == "" {
		return ""
	}
	return oid
}

func gitUntracked(root, scope string) ([]string, error) {
	out, err := gitOutput(root, append([]string{"ls-files", "-z", "--others", "--exclude-standard"}, scopeArgs(root, scope)...)...)
	if err != nil {
		return nil, err
	}
	return splitNUL(out), nil
}

// listChanges lists what a commit would add or change: the index only, or the index, the working tree and
// untracked files. Deletions are left out: untracking a secret file must not trigger the shield again.
func listChanges(root, scope string, stagedOnly bool) ([]scanItem, error) {
	cached, err := gitDiffRaw(root, scope, true)
	if err != nil {
		return nil, err
	}
	items := make(map[string]scanItem)
	head := make(map[string]string)
	var gone []rawEntry
	for _, e := range cached {
		if e.oldOID != "" {
			head[e.path] = e.oldOID
		}
		switch e.status {
		case 'D':
			gone = append(gone, e)
		case 'U':
			items[e.path] = scanItem{path: e.path, unmerged: true}
		default:
			if e.newOID == "" {
				return nil, fmt.Errorf("no staged content for %s", displayPath(e.path))
			}
			items[e.path] = scanItem{path: e.path, mode: e.newMode, oid: e.newOID, headOID: e.oldOID}
		}
	}

	if !stagedOnly {
		unstaged, err := gitDiffRaw(root, scope, false)
		if err != nil {
			return nil, err
		}
		for _, e := range unstaged {
			if e.status == 'D' {
				gone = append(gone, e)
				continue // a staged version that was deleted on disk still gets committed, so keep it listed
			}
			headOID, inHead := head[e.path]
			if _, staged := items[e.path]; !staged && !inHead {
				headOID = e.oldOID
			}
			prev := items[e.path]
			items[e.path] = scanItem{path: e.path, mode: e.newMode, headOID: headOID, unmerged: prev.unmerged || e.status == 'U'}
		}
		untracked, err := gitUntracked(root, scope)
		if err != nil {
			return nil, err
		}
		for _, p := range untracked {
			if !strings.HasSuffix(p, "/") { // a nested repository
				items[p] = scanItem{path: p, headOID: head[p]}
			}
		}
	}

	// A file that moved is compared with what it was before the move.
	byContent, byName := make(map[string]string), make(map[string]string)
	for _, e := range gone {
		byContent[e.oldOID] = e.oldOID
		byName[path.Base(e.path)] = e.oldOID
	}
	list := make([]scanItem, 0, len(items))
	for _, it := range items {
		if it.headOID == "" && len(gone) > 0 {
			if it.headOID = byContent[it.oid]; it.headOID == "" {
				it.headOID = byName[path.Base(it.path)]
			}
		}
		if it.mode != modeSubmodule {
			list = append(list, it)
		}
	}
	sort.Slice(list, func(i, j int) bool { return list[i].path < list[j].path })
	return list, nil
}

type readerFunc func(p []byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }

// readBlobs streams the given objects, in order, through one `git cat-file --batch`.
func readBlobs(root string, oids []string, fn func(i int, size int64, r io.Reader) error) error {
	if len(oids) == 0 {
		return nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	silence := time.AfterFunc(gitBlobSilence, cancel)
	defer silence.Stop()
	cmd := gitCommandContext(ctx, root, "cat-file", "--batch")
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		return err
	}
	go func() {
		w := bufio.NewWriter(stdin)
		for _, oid := range oids {
			if _, err := w.WriteString(oid + "\n"); err != nil {
				break
			}
		}
		_ = w.Flush()
		_ = stdin.Close()
	}()

	var wrapStderr bool
	err = func() error {
		r := bufio.NewReaderSize(readerFunc(func(p []byte) (int, error) {
			silence.Reset(gitBlobSilence)
			n, err := stdout.Read(p)
			silence.Stop() // scanning what has arrived is not git's time
			return n, err
		}), 256*1024)
		for i, oid := range oids {
			header, err := r.ReadString('\n')
			if err != nil {
				wrapStderr = true
				return err
			}
			f := strings.Fields(header)
			if len(f) != 3 || f[1] != "blob" {
				return fmt.Errorf("cannot read object %s", oid)
			}
			size, err := strconv.ParseInt(f[2], 10, 64)
			if err != nil || size < 0 {
				return fmt.Errorf("cannot read object %s", oid)
			}
			body := &io.LimitedReader{R: r, N: size}
			if err := fn(i, size, body); err != nil {
				return err
			}
			if _, err := io.Copy(io.Discard, body); err != nil {
				return err
			}
			if body.N != 0 {
				return fmt.Errorf("object %s ended early", oid)
			}
			if _, err := r.Discard(1); err != nil {
				wrapStderr = true
				return err
			}
		}
		return nil
	}()
	if err != nil {
		timedOut := ctx.Err() != nil
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		if timedOut {
			return fmt.Errorf("git cat-file: no answer for %s", gitBlobSilence)
		}
		if wrapStderr {
			return gitError("cat-file", stderr.String(), err)
		}
		return err
	}
	if err := cmd.Wait(); err != nil {
		return gitError("cat-file", stderr.String(), err)
	}
	return nil
}

// displayPath makes a file name safe for a terminal, a log line and JSON.
func displayPath(p string) string {
	if utf8.ValidString(p) && strings.IndexFunc(p, func(r rune) bool { return !unicode.IsPrint(r) }) < 0 {
		return p
	}
	return strconv.Quote(p)
}

// writeNULList writes raw path bytes, each terminated by NUL. The file is created even when the list is empty.
func writeNULList(file string, paths []string) error {
	var b bytes.Buffer
	for _, p := range paths {
		b.WriteString(p)
		b.WriteByte(0)
	}
	return os.WriteFile(file, b.Bytes(), 0600)
}

type stagedChange struct {
	status  byte
	oldPath string // set for renames
	path    string
}

func stagedChanges(root, scope string) ([]stagedChange, error) {
	args := []string{"diff", "--cached", "--name-status", "-z", "-M", "--no-ext-diff"}
	out, err := gitOutput(root, append(args, scopeArgs(root, scope)...)...)
	if err != nil {
		return nil, err
	}
	var changes []stagedChange
	for f := splitNUL(out); len(f) > 0; {
		n := 2
		if f[0] != "" && (f[0][0] == 'R' || f[0][0] == 'C') {
			n = 3
		}
		if f[0] == "" || len(f) < n {
			return nil, errors.New("unreadable git diff listing")
		}
		c := stagedChange{status: f[0][0], path: f[n-1]}
		if c.status == 'R' {
			c.oldPath = f[1]
		}
		changes = append(changes, c)
		f = f[n:]
	}
	return changes, nil
}
