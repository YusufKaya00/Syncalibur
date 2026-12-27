package main

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"time"
)

// ==============================================================================
// 8. Automated SemVer & Release Engine (`release`, `version`)
// ==============================================================================

var (
	conventionalSubject = regexp.MustCompile(`^([a-zA-Z0-9_-]+)(?:\(([^)]+)\))?(!)?:\s*(.*)$`)
	breakingFooter      = regexp.MustCompile(`(?m)^BREAKING[ -]CHANGE: `)
	releaseTag          = regexp.MustCompile(`^v\d+\.\d+\.\d+$`)
	changelogHeading    = regexp.MustCompile(`(?m)^## `)
	changelogUnreleased = regexp.MustCompile(`(?mi)^## \[?unreleased\]?[^\n]*(\n|$)`)
	changelogVersion    = regexp.MustCompile(`(?m)^## \[?v?\d`)
	engineVersionConst  = regexp.MustCompile(`(?m)^(\s*SyncaliburVersion\s*=\s*)"(v[^"]+)"`)
	scriptVersionConst  = regexp.MustCompile(`(?m)^(SYNCALIBUR_PLATFORM_VERSION=)"(v[^"]+)"`)
)

type SemVerBump int

const (
	BumpNone SemVerBump = iota
	BumpPatch
	BumpMinor
	BumpMajor
)

func (b SemVerBump) String() string {
	switch b {
	case BumpMajor:
		return "major"
	case BumpMinor:
		return "minor"
	case BumpPatch:
		return "patch"
	default:
		return "none"
	}
}

type CommitInfo struct {
	Hash        string
	Author      string
	Date        string
	Subject     string
	Type        string
	Scope       string
	IsBreaking  bool
	Description string
}

func parseConventionalCommit(subject string) (commitType string, scope string, isBreaking bool, description string) {
	s := strings.TrimSpace(subject)
	if strings.HasPrefix(s, "BREAKING CHANGE:") || strings.HasPrefix(s, "BREAKING-CHANGE:") {
		idx := strings.Index(s, ":")
		return "feat", "", true, strings.TrimSpace(s[idx+1:])
	}
	m := conventionalSubject.FindStringSubmatch(s)
	if m != nil {
		cType := strings.ToLower(m[1])
		cScope := m[2]
		isBreak := m[3] == "!"
		desc := strings.TrimSpace(m[4])
		if strings.Contains(desc, "BREAKING CHANGE") || strings.Contains(desc, "BREAKING-CHANGE") {
			isBreak = true
		}
		return cType, cScope, isBreak, desc
	}
	return "other", "", false, s
}

func determineSemVerBump(commits []CommitInfo) SemVerBump {
	bump := BumpNone
	for _, c := range commits {
		if c.IsBreaking {
			return BumpMajor
		}
		if c.Type == "feat" {
			if bump < BumpMinor {
				bump = BumpMinor
			}
		} else if bump < BumpPatch {
			bump = BumpPatch
		}
	}
	if bump == BumpNone && len(commits) > 0 {
		bump = BumpPatch
	}
	return bump
}

// calculateNextVersion counts a project without a release tag from v0.0.0, so its first major version is v1.0.0.
func calculateNextVersion(current string, bump SemVerBump) (string, error) {
	if current == "" {
		current = "v0.0.0"
	}
	if !releaseTag.MatchString(current) {
		return "", fmt.Errorf("'%s' is not a version like v1.2.3", current)
	}
	var n [3]int
	for i, part := range strings.Split(current[1:], ".") {
		v, err := strconv.Atoi(part)
		if err != nil {
			return "", err
		}
		n[i] = v
	}
	switch bump {
	case BumpMajor:
		n = [3]int{n[0] + 1, 0, 0}
	case BumpMinor:
		n = [3]int{n[0], n[1] + 1, 0}
	default:
		n[2]++
	}
	return fmt.Sprintf("v%d.%d.%d", n[0], n[1], n[2]), nil
}

// generateChangelog links commits through commitURL, a format like "https://host/me/r/commit/%s"; empty means no links.
func generateChangelog(version, date string, commits []CommitInfo, commitURL string) string {
	var sb strings.Builder
	sb.WriteString(fmt.Sprintf("## [%s] - %s\n\n", version, date))

	var features, shields, fixes, perfs, tooling, others []string

	for _, c := range commits {
		hashStr := ""
		if c.Hash != "" {
			h := c.Hash
			if len(h) > 7 {
				h = h[:7]
			}
			hashStr = fmt.Sprintf(" (`%s`)", h)
			if commitURL != "" {
				hashStr = fmt.Sprintf(" ([`%s`](%s))", h, fmt.Sprintf(commitURL, h))
			}
		}
		item := ""
		if c.Scope != "" {
			item = fmt.Sprintf("- **%s**: %s%s", c.Scope, c.Description, hashStr)
		} else {
			item = fmt.Sprintf("- %s%s", c.Description, hashStr)
		}

		switch strings.ToLower(c.Type) {
		case "feat":
			features = append(features, item)
		case "shield", "security", "entropy":
			shields = append(shields, item)
		case "fix":
			fixes = append(fixes, item)
		case "perf":
			perfs = append(perfs, item)
		case "ui":
			perfs = append(perfs, item)
		case "docs", "test", "chore", "build", "ci", "refactor":
			tooling = append(tooling, item)
		default:
			others = append(others, item)
		}
	}

	if len(features) > 0 {
		sb.WriteString("### 🚀 Features\n")
		for _, f := range features {
			sb.WriteString(f + "\n")
		}
		sb.WriteString("\n")
	}
	if len(shields) > 0 {
		sb.WriteString("### 🛡️ Shields & Pre-flight\n")
		for _, s := range shields {
			sb.WriteString(s + "\n")
		}
		sb.WriteString("\n")
	}
	if len(fixes) > 0 {
		sb.WriteString("### 🐛 Bug Fixes & Stability\n")
		for _, fix := range fixes {
			sb.WriteString(fix + "\n")
		}
		sb.WriteString("\n")
	}
	if len(perfs) > 0 {
		sb.WriteString("### ⚡ Performance & TUI Polish\n")
		for _, p := range perfs {
			sb.WriteString(p + "\n")
		}
		sb.WriteString("\n")
	}
	if len(tooling) > 0 {
		sb.WriteString("### 📚 Tooling, Tests & Fleet\n")
		for _, t := range tooling {
			sb.WriteString(t + "\n")
		}
		sb.WriteString("\n")
	}
	if len(others) > 0 {
		sb.WriteString("### 📦 Other Improvements\n")
		for _, o := range others {
			sb.WriteString(o + "\n")
		}
		sb.WriteString("\n")
	}

	return sb.String()
}

// takeUnreleased moves what was written by hand under "## [Unreleased]" to the top of the new version's section.
func takeUnreleased(old, section string) (rest, merged string) {
	at := changelogUnreleased.FindStringIndex(old)
	if at == nil {
		return old, section
	}
	end := len(old)
	if next := changelogHeading.FindStringIndex(old[at[1]:]); next != nil {
		end = at[1] + next[0]
	}
	notes := strings.TrimSpace(old[at[1]:end])
	rest = old[:at[0]] + old[end:]
	title, generated, _ := strings.Cut(strings.TrimSpace(section), "\n")
	if notes == "" {
		return rest, section
	}
	return rest, title + "\n\n" + notes + "\n\n" + strings.TrimSpace(generated) + "\n"
}

// insertChangelogSection puts the newest version above the older ones and below the introduction.
func insertChangelogSection(old, section string) string {
	section = strings.TrimSpace(section) + "\n"
	if strings.TrimSpace(old) == "" {
		return "# Changelog\n\nAll notable changes to this project are documented in this file.\n\n" + section
	}
	if at := changelogVersion.FindStringIndex(old); at != nil {
		return old[:at[0]] + section + "\n" + old[at[0]:]
	}
	return strings.TrimRight(old, "\n") + "\n\n" + section
}

// getLatestSemVerTag ignores pre-releases (v1.2.0-rc1) and other tags that only start with a v.
func getLatestSemVerTag(repoRoot string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	return getLatestSemVerTagContext(ctx, repoRoot)
}

func getLatestSemVerTagContext(ctx context.Context, repoRoot string) string {
	cmd := exec.CommandContext(ctx, "git", "--no-optional-locks", "-C", repoRoot, "tag", "-l", "v[0-9]*", "--sort=-v:refname")
	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	for _, l := range strings.Split(string(out), "\n") {
		if l = strings.TrimSpace(l); releaseTag.MatchString(l) {
			return l
		}
	}
	return ""
}

// newerSemVer returns the higher of two vMAJOR.MINOR.PATCH strings; "" is the lowest.
func newerSemVer(a, b string) string {
	parse := func(v string) [3]int {
		var n [3]int
		for i, p := range strings.SplitN(strings.TrimPrefix(v, "v"), ".", 3) {
			n[i], _ = strconv.Atoi(p)
		}
		return n
	}
	pa, pb := parse(a), parse(b)
	for i := range pa {
		if pa[i] != pb[i] {
			if pa[i] > pb[i] {
				return a
			}
			return b
		}
	}
	return a
}

func printVersion() {
	commit := "unknown"
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, s := range info.Settings {
			if s.Key == "vcs.revision" && len(s.Value) >= 7 {
				commit = s.Value[:7]
			}
		}
	}
	fmt.Printf("%s%sSyncalibur %s%s (%s/%s)\n", cBold, cCyan, SyncaliburVersion, cReset, runtime.GOOS, runtime.GOARCH)
	fmt.Printf("%sMilestone    :%s %s%s%s\n", cGold, cReset, cWhite, SyncaliburMilestone, cReset)
	fmt.Printf("%sGit Commit   :%s %s\n", cGold, cReset, commit)
	fmt.Printf("%sArchitecture :%s Autonomous Multi-Remote Git Synchronization & Pre-flight Code Guard\n", cGold, cReset)
}

// hostedRepo is where a repository can be looked at in a browser.
type hostedRepo struct {
	Name      string // last part of the path
	Web       string // "" when unknown
	CommitURL string
	GitHub    bool
}

func describeRemote(remoteURL, repoRoot string) hostedRepo {
	h := hostedRepo{Name: filepath.Base(repoRoot)}
	a := parseRemoteURL(remoteURL)
	path := ""
	if a.Host != "" {
		if u, err := url.Parse(remoteURL); err == nil && strings.Contains(remoteURL, "://") {
			path = u.Path
		} else {
			_, path, _ = strings.Cut(remoteURL, ":")
		}
	}
	path = strings.TrimSuffix(strings.Trim(path, "/"), ".git")
	if path == "" {
		return h
	}
	h.Name = path[strings.LastIndexByte(path, '/')+1:]
	host := strings.ToLower(a.Host)
	switch {
	case host == "github.com", host == "codeberg.org":
		h.CommitURL = "/commit/%s"
		h.GitHub = host == "github.com"
	case host == "gitlab.com", strings.HasPrefix(host, "gitlab."):
		h.CommitURL = "/-/commit/%s"
	case host == "bitbucket.org":
		h.CommitURL = "/commits/%s"
	default:
		return h
	}
	h.Web = "https://" + host + "/" + path
	h.CommitURL = strings.ReplaceAll(h.Web, "%", "%%") + h.CommitURL
	return h
}

type releaseOptions struct {
	Bump   string // auto, major, minor or patch
	DryRun bool
	Draft  bool // create the GitHub release as a draft, for a workflow that still has to add files
}

type releaser struct {
	root, branch, remote, remoteRef string
	hosted                          hostedRepo
}

func (r *releaser) git(limit time.Duration, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), limit)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", append([]string{"-C", r.root}, args...)...)
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	cmd.WaitDelay = 2 * time.Second
	out, err := cmd.CombinedOutput()
	text := strings.TrimSpace(string(out))
	if ctx.Err() != nil {
		return text, fmt.Errorf("git %s took longer than %v", args[0], limit)
	}
	if err != nil {
		return text, fmt.Errorf("git %s failed: %s", args[0], redactSecrets(text))
	}
	return text, nil
}

func (r *releaser) query(args ...string) string {
	out, err := exec.Command("git", append([]string{"-C", r.root}, args...)...).Output()
	if err != nil {
		return ""
	}
	return strings.TrimRight(string(out), "\n")
}

// findRemote picks the remote the branch belongs to. No remote at all is fine: the release stays local.
func (r *releaser) findRemote() {
	remotes := strings.Fields(r.query("remote"))
	r.remote = r.query("config", "branch."+r.branch+".remote")
	known := false
	for _, name := range remotes {
		known = known || name == r.remote
	}
	r.remoteRef = r.query("config", "branch."+r.branch+".merge")
	if !known {
		r.remote, r.remoteRef = "", ""
		for i, name := range remotes {
			if i == 0 || name == "origin" {
				r.remote = name
			}
		}
	}
	if r.remoteRef == "" {
		r.remoteRef = "refs/heads/" + r.branch
	}
	if r.remote != "" {
		// The address as written first: url.<base>.insteadOf may turn it into a mirror or a path
		if r.hosted = describeRemote(r.query("config", "remote."+r.remote+".url"), r.root); r.hosted.Web == "" {
			r.hosted = describeRemote(r.query("remote", "get-url", "--", r.remote), r.root)
		}
	} else {
		r.hosted = describeRemote("", r.root)
	}
}

func (r *releaser) checkReady(dryRun bool) error {
	if r.query("rev-parse", "--verify", "-q", "HEAD") == "" {
		return errors.New("there are no commits yet")
	}
	if r.branch == "" {
		return errors.New("HEAD is detached; check out the branch you want to release first")
	}
	if r.remote != "" {
		if _, err := r.git(60*time.Second, "fetch", "--tags", "--", r.remote); err != nil {
			if !dryRun {
				return fmt.Errorf("can't compare with '%s': %w", r.remote, err)
			}
			fmt.Printf("%s%s Could not reach '%s'; this preview uses what is known locally.%s\n", cAmber, iconWarn, r.remote, cReset)
		}
		upstream := "refs/remotes/" + r.remote + "/" + strings.TrimPrefix(r.remoteRef, "refs/heads/")
		if n := r.query("rev-list", "--count", "HEAD.."+upstream); n != "" && n != "0" && !dryRun {
			return fmt.Errorf("'%s' is %s commit(s) behind '%s'; pull first", r.branch, n, r.remote)
		}
	}
	if staged := r.query("diff", "--cached", "--name-only"); staged != "" && !dryRun {
		return fmt.Errorf("there are staged changes (%s); commit or unstage them first", strings.ReplaceAll(staged, "\n", ", "))
	}
	return nil
}

func (r *releaser) commitsSince(tag string) ([]CommitInfo, error) {
	rangeArg := "HEAD"
	if tag != "" {
		rangeArg = tag + "..HEAD"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", "--no-optional-locks", "-C", r.root, "log", "--date=short", "--pretty=format:%H%x1f%an%x1f%ad%x1f%s%x1f%b%x1e", rangeArg)
	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("can't read the history since %s: %w", tag, err)
	}
	var commits []CommitInfo
	for _, record := range strings.Split(string(out), "\x1e") {
		f := strings.SplitN(strings.TrimLeft(record, "\n"), "\x1f", 5)
		if len(f) < 5 {
			continue
		}
		subject := strings.Join(strings.Fields(f[3]), " ")
		c := CommitInfo{Hash: f[0], Author: f[1], Date: f[2], Subject: subject}
		c.Type, c.Scope, c.IsBreaking, c.Description = parseConventionalCommit(subject)
		c.IsBreaking = c.IsBreaking || breakingFooter.MatchString(f[4])
		commits = append(commits, c)
	}
	return commits, nil
}

type fileEdit struct {
	path     string // relative to the repository
	old, new []byte
	existed  bool
}

// versionEdits updates the places where Syncalibur's own version is written. Other projects have none of them.
func (r *releaser) versionEdits(next string) (edits []fileEdit, current string, err error) {
	engine := filepath.Join("cmd", "syncalibur-engine", "main.go")
	data, err := os.ReadFile(filepath.Join(r.root, engine))
	if err != nil {
		return nil, "", nil
	}
	m := engineVersionConst.FindSubmatch(data)
	if m == nil {
		return nil, "", fmt.Errorf("no SyncaliburVersion constant in %s", engine)
	}
	current = string(m[2])
	edits = append(edits, fileEdit{path: engine, old: data, new: engineVersionConst.ReplaceAll(data, []byte(`${1}"`+next+`"`))})
	script, err := os.ReadFile(filepath.Join(r.root, "syncalibur.sh"))
	if err != nil {
		return nil, "", err
	}
	if !scriptVersionConst.Match(script) {
		return nil, "", errors.New("no SYNCALIBUR_PLATFORM_VERSION in syncalibur.sh")
	}
	edits = append(edits, fileEdit{path: "syncalibur.sh", old: script, new: scriptVersionConst.ReplaceAll(script, []byte(`${1}"`+next+`"`))})
	shown := regexp.MustCompile(`\b(v?)` + regexp.QuoteMeta(current[1:]) + `\b`)
	for _, page := range []string{"index.html", "term.js"} {
		path := filepath.Join("site", page)
		if old, err := os.ReadFile(filepath.Join(r.root, path)); err == nil && shown.Match(old) {
			edits = append(edits, fileEdit{path: path, old: old, new: shown.ReplaceAll(old, []byte("${1}"+next[1:]))})
		}
	}
	for i := range edits {
		edits[i].existed = true
	}
	return edits, current, nil
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	if fi, err := os.Stat(path); err == nil {
		perm = fi.Mode().Perm()
	}
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".syncalibur-tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func (r *releaser) write(edits []fileEdit) error {
	for _, e := range edits {
		if err := writeFileAtomic(filepath.Join(r.root, e.path), e.new, 0o644); err != nil {
			return err
		}
	}
	return nil
}

func (r *releaser) restore(edits []fileEdit) {
	for _, e := range edits {
		if path := filepath.Join(r.root, e.path); e.existed {
			_ = writeFileAtomic(path, e.old, 0o644)
		} else {
			_ = os.Remove(path)
		}
	}
}

func runRelease(repoRoot string, opt releaseOptions) error {
	r := &releaser{root: repoRoot}
	if top := r.query("rev-parse", "--show-toplevel"); top != "" {
		r.root = top
	}
	r.branch = r.query("symbolic-ref", "--quiet", "--short", "HEAD")
	r.findRemote()
	if err := r.checkReady(opt.DryRun); err != nil {
		return err
	}

	lastTag := getLatestSemVerTag(r.root)
	commits, err := r.commitsSince(lastTag)
	if err != nil {
		return err
	}
	if len(commits) == 0 {
		fmt.Printf("%s%s No new commits since %s. Everything is up to date.%s\n", cGreen, iconCheck, lastTag, cReset)
		return nil
	}

	var bump SemVerBump
	switch strings.ToLower(opt.Bump) {
	case "major":
		bump = BumpMajor
	case "minor":
		bump = BumpMinor
	case "patch":
		bump = BumpPatch
	default:
		if bump = determineSemVerBump(commits); lastTag == "" {
			bump = BumpMajor
		}
	}
	// The version in the code can be ahead of the tags; a release must never go back behind it
	_, written, err := r.versionEdits("v0.0.0")
	if err != nil {
		return err
	}
	current := newerSemVer(lastTag, written)
	next, err := calculateNextVersion(current, bump)
	if err != nil {
		return err
	}
	if r.query("rev-parse", "--verify", "-q", "refs/tags/"+next) != "" {
		return fmt.Errorf("the tag %s exists already", next)
	}
	changelog := fileEdit{path: "CHANGELOG.md"}
	switch data, err := os.ReadFile(filepath.Join(r.root, changelog.path)); {
	case err == nil:
		changelog.old, changelog.existed = data, true
	case !os.IsNotExist(err):
		return err
	}
	history, section := takeUnreleased(string(changelog.old),
		generateChangelog(next, time.Now().Format("2006-01-02"), commits, r.hosted.CommitURL))

	if opt.DryRun {
		if current == "" {
			current = "(none - first release)"
		}
		fmt.Printf("%s%s%s RELEASE OF %s (DRY RUN)%s\n", cCyan, cBold, iconDiamond, r.hosted.Name, cReset)
		fmt.Printf("  • Current     : %s\n", current)
		fmt.Printf("  • Bump Type   : %s\n", bump)
		fmt.Printf("  • Target Ver  : %s%s%s%s\n", cGreen, cBold, next, cReset)
		fmt.Printf("  • Commits     : %d\n\n", len(commits))
		fmt.Printf("%s--- CHANGELOG PREVIEW ---%s\n%s\n", cGold, cReset, section)
		return nil
	}

	edits, _, err := r.versionEdits(next)
	if err != nil {
		return err
	}
	changelog.new = []byte(insertChangelogSection(history, section))
	edits = append(edits, changelog)
	paths := make([]string, len(edits))
	for i, e := range edits {
		paths[i] = e.path
	}
	if dirty := r.query(append([]string{"status", "--porcelain", "--"}, paths...)...); dirty != "" {
		return fmt.Errorf("the release has to change files with uncommitted changes; commit them first:\n%s", dirty)
	}

	before := r.query("rev-parse", "HEAD")
	if err := r.write(edits); err != nil {
		r.restore(edits)
		return err
	}
	undoFiles := func() {
		_, _ = r.git(30*time.Second, append([]string{"reset", "-q", "--"}, paths...)...)
		r.restore(edits)
	}
	if _, err := r.git(30*time.Second, append([]string{"add", "--"}, paths...)...); err != nil {
		undoFiles()
		return err
	}
	if _, err := r.git(5*time.Minute, append([]string{"commit", "-m", "chore(release): bump version to " + next, "--"}, paths...)...); err != nil {
		undoFiles()
		return fmt.Errorf("nothing was released: %w", err)
	}
	released := r.query("rev-parse", "HEAD")
	if _, err := r.git(2*time.Minute, "tag", "-a", next, "-m", "Release "+next, released); err != nil {
		_, _ = r.git(30*time.Second, "reset", "-q", "--keep", before)
		return fmt.Errorf("nothing was released: %w", err)
	}

	if r.remote != "" {
		if err := r.push(next, before, released); err != nil {
			return err
		}
	}
	fmt.Printf("\n  %s%s%s RELEASED %s %s%s\n", cGreen, cBold, iconCheck, r.hosted.Name, next, cReset)
	fmt.Printf("  %s•%s CHANGELOG.md updated with %d commit(s)\n", cGold, cReset, len(commits))
	if r.remote == "" {
		fmt.Printf("  %s•%s There is no remote, so commit and tag stay on this machine\n", cAmber, cReset)
		return nil
	}
	fmt.Printf("  %s•%s Pushed '%s' and the tag to %s\n", cGold, cReset, r.branch, r.remote)

	return errors.Join(r.pushOthers(next), r.publishOnGitHub(next, section, opt.Draft))
}

// lsRemoteMatchesRelease returns true only when ls-remote confirms both the target branch and tag point to released.
func lsRemoteMatchesRelease(lsRemote, remoteRef, tag, released string) bool {
	if released == "" {
		return false
	}
	tagRef := "refs/tags/" + tag
	peeledTagRef := tagRef + "^{}"
	var branchOK, tagMatch, peeledSeen, peeledOK bool
	for _, line := range strings.Split(lsRemote, "\n") {
		fields := strings.Fields(line)
		if len(fields) != 2 {
			continue
		}
		oid, ref := fields[0], fields[1]
		switch ref {
		case remoteRef:
			if oid == released {
				branchOK = true
			}
		case tagRef:
			if oid == released {
				tagMatch = true
			}
		case peeledTagRef:
			peeledSeen = true
			if oid == released {
				peeledOK = true
			}
		}
	}
	if peeledSeen {
		return branchOK && peeledOK
	}
	return branchOK && tagMatch
}

// push sends branch and tag together or not at all. After a refusal the local commit and tag are taken back, so that
// the next try starts clean; when it is unclear what arrived, nothing is undone.
func (r *releaser) push(tag, before, released string) error {
	_, pushErr := r.git(3*time.Minute, "push", "--atomic", "--recurse-submodules=on-demand", "--", r.remote, released+":"+r.remoteRef, "refs/tags/"+tag)
	if pushErr == nil {
		return nil
	}
	there, err := r.git(30*time.Second, "ls-remote", "--", r.remote, "refs/tags/"+tag, "refs/tags/"+tag+"^{}", r.remoteRef)
	if err != nil {
		return fmt.Errorf("%w\nThe commit and the tag %s exist only here as far as is known. When '%s' answers again: git push --atomic -- %s %s %s",
			pushErr, tag, r.remote, r.remote, r.branch, tag)
	}
	if lsRemoteMatchesRelease(there, r.remoteRef, tag, released) {
		return nil // it did arrive, only the answer got lost
	}
	if _, err := r.git(30*time.Second, "tag", "-d", "--", tag); err != nil {
		return errors.Join(pushErr, err)
	}
	if strings.Contains(there, released) || r.query("rev-parse", "HEAD") != released {
		return fmt.Errorf("%w\nThe tag %s was removed again; the version commit stays in the history", pushErr, tag)
	}
	if _, err := r.git(30*time.Second, "reset", "-q", "--keep", before); err != nil {
		return errors.Join(pushErr, err)
	}
	return fmt.Errorf("nothing was released, commit and tag were taken back: %w", pushErr)
}

func (r *releaser) pushOthers(tag string) error {
	var errs []error
	for _, remote := range strings.Fields(r.query("remote")) {
		if remote == r.remote || r.query("remote", "get-url", "--push", "--", remote) == r.query("remote", "get-url", "--push", "--", r.remote) {
			continue
		}
		if _, err := r.git(3*time.Minute, "push", "--atomic", "--", remote, r.branch, "refs/tags/"+tag); err != nil {
			errs = append(errs, fmt.Errorf("%s is released, but not on '%s': %w", tag, remote, err))
			continue
		}
		fmt.Printf("  %s•%s Pushed to %s as well\n", cGold, cReset, remote)
	}
	return errors.Join(errs...)
}

func (r *releaser) publishOnGitHub(tag, notes string, draft bool) error {
	if !r.hosted.GitHub {
		return nil
	}
	if _, err := exec.LookPath("gh"); err != nil {
		fmt.Printf("  %s•%s No GitHub release: the 'gh' command is not installed\n", cAmber, cReset)
		return nil
	}
	args := []string{"release", "create", tag, "--verify-tag", "--repo", strings.TrimPrefix(r.hosted.Web, "https://"),
		"--title", r.hosted.Name + " " + tag, "--notes-file", "-"}
	if draft {
		args = append(args, "--draft")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, "gh", args...)
	cmd.Dir, cmd.Stdin = r.root, strings.NewReader(notes)
	cmd.WaitDelay = time.Second
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("%s is tagged and pushed, but the GitHub release failed: %s", tag, redactSecrets(strings.TrimSpace(string(out))))
	}
	fmt.Printf("  %s•%s GitHub release: %s/releases/tag/%s\n", cGreen, cReset, r.hosted.Web, tag)
	return nil
}
