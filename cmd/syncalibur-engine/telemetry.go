package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type workTree struct {
	Staged, Unstaged, Untracked, Conflicted int
}

func (w workTree) count() int { return w.Staged + w.Unstaged + w.Untracked + w.Conflicted }

func (w workTree) String() string {
	var parts []string
	for _, p := range []struct {
		n    int
		what string
	}{{w.Conflicted, "conflicted"}, {w.Staged, "staged"}, {w.Unstaged, "unstaged"}, {w.Untracked, "untracked"}} {
		if p.n > 0 {
			parts = append(parts, fmt.Sprintf("%d %s", p.n, p.what))
		}
	}
	if len(parts) == 0 {
		return "clean"
	}
	return strings.Join(parts, ", ")
}

// parsePorcelainZ counts `git status --porcelain -z` entries safely even when filenames contain newlines.
func parsePorcelainZ(out string) workTree {
	var w workTree
	entries := strings.Split(out, "\x00")
	for i := 0; i < len(entries); i++ {
		l := entries[i]
		if len(l) < 3 {
			continue
		}
		x, y := l[0], l[1]
		switch {
		case x == '?':
			w.Untracked++
		case x == 'U' || y == 'U' || x == 'A' && y == 'A' || x == 'D' && y == 'D':
			w.Conflicted++
		case x != ' ' && x != '!':
			w.Staged++ // counted once, even if it was edited again after staging
		case y != ' ' && y != '!':
			w.Unstaged++
		}
		// Rename/copy entries carry an extra NUL-terminated source path immediately following.
		if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
			i++
		}
	}
	return w
}

// parsePorcelain counts `git status --porcelain` entries. The first column may be a blank, so lines must not be trimmed.
func parsePorcelain(out string) workTree {
	if strings.IndexByte(out, 0) >= 0 {
		return parsePorcelainZ(out)
	}
	var w workTree
	for _, l := range strings.Split(out, "\n") {
		if len(l) < 3 {
			continue
		}
		x, y := l[0], l[1]
		switch {
		case x == '?':
			w.Untracked++
		case x == 'U' || y == 'U' || x == 'A' && y == 'A' || x == 'D' && y == 'D':
			w.Conflicted++
		case x != ' ' && x != '!':
			w.Staged++ // counted once, even if it was edited again after staging
		case y != ' ' && y != '!':
			w.Unstaged++
		}
	}
	return w
}

func readWorkTree(ctx context.Context, st repoState) (workTree, error) {
	out, err := st.git(ctx, "status", "--porcelain", "-z")
	return parsePorcelainZ(out), err
}

// telemetry is everything the cockpit shows about the repository.
type telemetry struct {
	repoState
	Tree         workTree
	TreeKnown    bool
	TotalCommits int
	Velocity     CommitVelocity
	Subject      string // "abc1234 fix: ..." of HEAD
	Tag          string
	ShieldOff    bool
}

// collector refreshes telemetry. Marker files are read every time; git runs only when the files it would read have
// changed, and `git status` at most every few seconds.
type collector struct {
	root    string
	cur     telemetry
	refsKey string
	refsAt  time.Time
	tagsKey string
	headKey string // HEAD and local date
	index   string
	treeAt  time.Time
	treeFor time.Duration
	gitRuns int
}

const (
	statusEvery  = 5 * time.Second
	refsAtLatest = time.Minute
)

func (c *collector) collect(now time.Time, force bool) telemetry {
	st := readRepoState(c.root, "")
	if st.GitDir == "" {
		c.cur.repoState = st
		return c.cur
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	common := commonGitDir(st.GitDir)
	if key := refsFingerprint(st.GitDir, common, c.cur.Branch); force || key != c.refsKey || now.Sub(c.refsAt) > refsAtLatest {
		c.gitRuns++
		st.loadRefs(ctx)
		// Branch is part of the fingerprint and may have changed just now
		c.refsKey, c.refsAt = refsFingerprint(st.GitDir, common, st.Branch), now
	} else {
		st.Branch, st.Head, st.Ahead, st.Behind = c.cur.Branch, c.cur.Head, c.cur.Ahead, c.cur.Behind
	}
	c.cur.repoState = st

	if key := fingerprint(filepath.Join(common, "packed-refs"), filepath.Join(common, "refs", "tags"), filepath.Join(common, "reftable")); force || key != c.tagsKey {
		c.gitRuns++
		c.tagsKey, c.cur.Tag = key, getLatestSemVerTagContext(ctx, c.root)
	}

	if key := st.Head + now.Format(" 2006-01-02"); force || key != c.headKey {
		c.cur.Subject, c.cur.TotalCommits, c.cur.Velocity = "", 0, CommitVelocity{}
		if st.Head != "" {
			c.gitRuns += 3
			subj, err1 := st.git(ctx, "log", "-1", "--format=%h %s", st.Head)
			c.cur.Subject = cleanText(subj)
			n, err2 := st.git(ctx, "rev-list", "--count", st.Head)
			c.cur.TotalCommits, _ = strconv.Atoi(strings.TrimSpace(n))
			c.cur.Velocity = commitVelocityAtContext(ctx, c.root, now)
			if err1 == nil && err2 == nil && ctx.Err() == nil {
				c.headKey = key
			}
		} else {
			c.headKey = key
		}
	}

	// A status that takes long (huge repository, slow disk) is asked for less often
	every := max(statusEvery, 20*c.treeFor)
	index := fingerprint(filepath.Join(st.GitDir, "index"))
	if force || index != c.index && now.Sub(c.treeAt) > c.treeFor*4 || now.Sub(c.treeAt) >= every {
		c.gitRuns++
		start := time.Now()
		if tree, err := readWorkTree(ctx, st); err == nil {
			c.cur.Tree, c.cur.TreeKnown = tree, true
		} else {
			c.cur.TreeKnown = false
		}
		c.treeAt, c.treeFor, c.index = now, time.Since(start), index
	}
	c.cur.ShieldOff = areShieldsDisabled(c.root)
	return c.cur
}

// fingerprint changes when one of the files or directories does.
func fingerprint(paths ...string) string {
	var b strings.Builder
	for _, p := range paths {
		if fi, err := os.Stat(p); err == nil {
			fmt.Fprintf(&b, "%d.%d", fi.ModTime().UnixNano(), fi.Size())
		}
		b.WriteByte('|')
	}
	return b.String()
}

func refsFingerprint(gitDir, common, branch string) string {
	paths := []string{filepath.Join(gitDir, "HEAD"), filepath.Join(common, "packed-refs"), filepath.Join(common, "reftable"), filepath.Join(gitDir, "logs", "HEAD")}
	if branch != "" {
		paths = append(paths, filepath.Join(common, "refs", "heads", filepath.FromSlash(branch)))
	}
	remotes, _ := os.ReadDir(filepath.Join(common, "refs", "remotes"))
	for _, r := range remotes {
		for _, name := range []string{branch, "HEAD", "main", "master"} {
			paths = append(paths, filepath.Join(common, "refs", "remotes", r.Name(), filepath.FromSlash(name)))
		}
	}
	return fingerprint(paths...)
}
