package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// configValue returns the value given to one of keys in a syncalibur.env / .syncalibur file, read the way load_config in
// syncalibur.sh reads it: optional "export", quotes, trailing comments. When a key is there twice, the first line counts.
func configValue(file string, keys ...string) (string, bool) {
	return findConfigValue(file, false, keys)
}

func findConfigValue(file string, lastCounts bool, keys []string) (string, bool) {
	data, err := os.ReadFile(file)
	if err != nil {
		return "", false
	}
	value, found := "", false
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || line[0] == '#' {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		k = strings.TrimSpace(strings.TrimPrefix(k, "export "))
		if !ok {
			continue
		}
		for _, key := range keys {
			if strings.EqualFold(k, key) {
				value, found = unquoteConfigValue(v), true
				if !lastCounts {
					return value, true
				}
			}
		}
	}
	return value, found
}

func unquoteConfigValue(v string) string {
	v = strings.TrimSpace(v)
	if v != "" && (v[0] == '"' || v[0] == '\'') {
		if end := strings.IndexByte(v[1:], v[0]); end >= 0 {
			return v[1 : 1+end]
		}
	}
	for i := 0; i < len(v); i++ {
		if v[i] == '#' && (i == 0 || v[i-1] == ' ' || v[i-1] == '\t') {
			v = v[:i]
		}
	}
	return strings.TrimSpace(v)
}

// localConfigValue looks a setting up in the repository's own config files, most specific first. There the last line of
// a key counts.
func localConfigValue(repoRoot string, keys ...string) string {
	for _, name := range []string{".syncalibur", ".syncalibur.env", "syncalibur.env"} {
		if v, _ := findConfigValue(filepath.Join(repoRoot, name), true, keys); v != "" {
			return v
		}
	}
	return ""
}

// installDirs lists where syncalibur.sh, syncalibur.env and repos.list may live, best guess first.
func installDirs(scriptPath string) []string {
	var dirs []string
	add := func(path string, up int) {
		if real, err := filepath.EvalSymlinks(path); err == nil {
			path = real
		}
		for ; up > 0; up-- {
			path = filepath.Dir(path)
		}
		dirs = append(dirs, path)
	}
	if scriptPath != "" {
		add(scriptPath, 1)
	}
	if exe, err := os.Executable(); err == nil {
		add(exe, 2) // <install>/bin/syncalibur
	}
	return dirs
}

// globalConfigFile is the config the script would use; an explicitly chosen one is never replaced by the default.
func globalConfigFile(scriptPath string) string {
	for _, name := range []string{"SYNCALIBUR_CONFIG", "AUTO_SYNC_CONFIG"} {
		if file := os.Getenv(name); file != "" {
			return file
		}
	}
	for _, dir := range installDirs(scriptPath) {
		if file := filepath.Join(dir, "syncalibur.env"); fileExists(file) {
			return file
		}
	}
	return ""
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func expandHome(path string) string {
	if path == "~" || strings.HasPrefix(path, "~/") {
		if home, err := os.UserHomeDir(); err == nil {
			return filepath.Join(home, path[1:])
		}
	}
	return path
}

func canonicalizeMode(m string) string {
	switch strings.ToLower(strings.TrimSpace(m)) {
	case "manual", "idle", "sentinel":
		return "manual"
	default:
		return "autopilot"
	}
}

// resolveEffectiveRepoMode follows the daemon's order: git config syncalibur.mode, the repository's config files,
// the fleet list, the environment, the global config.
func resolveEffectiveRepoMode(repoPath, fleetLineMode string) string {
	if m := gitConfigMode(repoPath); m != "" {
		return canonicalizeMode(m)
	}
	if m := localConfigValue(repoPath, "MODE", "SYNCALIBUR_MODE"); m != "" {
		return canonicalizeMode(m)
	}
	if fleetLineMode == "" {
		fleetLineMode = findRepoModeInFleetList(repoPath)
	}
	if fleetLineMode != "" {
		return canonicalizeMode(fleetLineMode)
	}
	if m := strings.TrimSpace(os.Getenv("SYNCALIBUR_MODE")); m != "" {
		return canonicalizeMode(m)
	}
	if file := globalConfigFile(""); file != "" {
		if m, _ := configValue(file, "MODE", "SYNCALIBUR_MODE"); m != "" {
			return canonicalizeMode(m)
		}
	}
	return "autopilot"
}

// gitConfigMode reads syncalibur.mode. It only starts git when a config file mentions it: the prompt runs this
// before every shell command.
func gitConfigMode(repoRoot string) string {
	gitDir := resolveGitDirFast(repoRoot)
	if gitDir == "" {
		return ""
	}
	files := []string{filepath.Join(commonGitDir(gitDir), "config"), filepath.Join(gitDir, "config.worktree")}
	if home, err := os.UserHomeDir(); err == nil {
		files = append(files, filepath.Join(home, ".gitconfig"), filepath.Join(home, ".config", "git", "config"))
	}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			continue
		}
		if text := strings.ToLower(string(data)); strings.Contains(text, "[syncalibur") || strings.Contains(text, "[include") {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			cmd := exec.CommandContext(ctx, "git", "--no-optional-locks", "-C", repoRoot, "config", "--get", "syncalibur.mode")
			cmd.WaitDelay = 500 * time.Millisecond
			out, err := cmd.Output()
			cancel()
			if err != nil {
				return ""
			}
			return strings.TrimSpace(string(out))
		}
	}
	return ""
}

type fleetRepoConfig struct {
	Path     string
	Mode     string
	Remote   string
	Interval string
}

var (
	fleetAttr    = regexp.MustCompile(`^(.*\S)\s+\[?(mode|remote|interval)=([^\]\[\s]*)\]?$`)
	fleetWord    = regexp.MustCompile(`^(.*\S)\s+(autopilot|manual|idle|sentinel|instant-push|instant|stream|continuous|commit-generator|commit-gen|developer|devops|pr)$`)
	fleetComment = regexp.MustCompile(`^(.*\S)\s+#`)
)

// parseFleetEntry reads one line of repos.list: `path [mode=manual] [remote=x]`. A path may hold spaces, '#' and '[', so
// the line is taken apart from its end until a folder is left. parse_fleet_line in syncalibur.sh does the same.
func parseFleetEntry(line string) *fleetRepoConfig {
	line = strings.TrimSpace(line)
	if line == "" || strings.HasPrefix(line, "#") {
		return nil
	}
	path := expandHome(line)
	cfg := &fleetRepoConfig{Remote: "origin"}
	for {
		for {
			m := fleetAttr.FindStringSubmatch(path)
			if m == nil {
				break
			}
			path = m[1]
			switch m[2] {
			case "mode":
				cfg.Mode = canonicalizeMode(m[3])
			case "remote":
				cfg.Remote = m[3]
			case "interval":
				cfg.Interval = m[3]
			}
		}
		if info, err := os.Stat(path); err == nil && info.IsDir() {
			break
		}
		// Not a folder. Older lists have the mode as a bare word, and people write comments behind the path
		if m := fleetWord.FindStringSubmatch(path); m != nil {
			if info, err := os.Stat(m[1]); err == nil && info.IsDir() {
				path, cfg.Mode = m[1], canonicalizeMode(m[2])
				break
			}
		}
		m := fleetComment.FindStringSubmatch(path)
		if m == nil {
			break
		}
		// Attributes seen so far were part of the comment
		path = m[1]
		*cfg = fleetRepoConfig{Remote: "origin"}
	}
	cfg.Path = path
	if abs, err := filepath.Abs(path); err == nil {
		cfg.Path = abs
	}
	return cfg
}

func findRepoModeInFleetList(repoRoot string) string {
	files := []string{os.Getenv("SYNCALIBUR_FLEET_LIST")}
	if files[0] == "" {
		if home, err := os.UserHomeDir(); err == nil {
			files = append(files, filepath.Join(home, ".config", "syncalibur", "repos.list"))
		}
		for _, dir := range installDirs("") {
			files = append(files, filepath.Join(dir, "repos.list"))
		}
	}
	abs, err := filepath.Abs(repoRoot)
	if err != nil {
		abs = repoRoot
	}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(data), "\n") {
			if cfg := parseFleetEntry(line); cfg != nil && cfg.Path == abs && cfg.Mode != "" {
				return cfg.Mode
			}
		}
	}
	return ""
}

// commonGitDir is the directory a worktree shares with its main checkout.
func commonGitDir(gitDir string) string {
	data, err := os.ReadFile(filepath.Join(gitDir, "commondir"))
	if err != nil {
		return gitDir
	}
	dir := strings.TrimSpace(string(data))
	if filepath.IsAbs(dir) {
		return dir
	}
	return filepath.Join(gitDir, dir)
}

var plainWord = regexp.MustCompile(`^[A-Za-z0-9_./:@%+,=-]+$`)

// daemonStartCommand is what starts the daemon of one repository; without a path it would be the installed one's.
func daemonStartCommand(repo string) string {
	if !plainWord.MatchString(repo) {
		repo = "'" + strings.ReplaceAll(repo, "'", `'\''`) + "'"
	}
	return "syncalibur start " + repo
}
