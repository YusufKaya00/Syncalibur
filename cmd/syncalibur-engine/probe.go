package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// The network probe only saves time when a machine is offline. A wrong "unreachable" stops all syncing, a wrong
// "reachable" costs one failed git call, so everything that isn't a plain direct connection counts as reachable.

// remoteAddr is where git would open a connection for a URL. An empty Host means no connection we can judge.
type remoteAddr struct {
	Scheme, User, Host, Port string
}

var windowsDriveRegex = regexp.MustCompile(`^[A-Za-z]:([\\/]|$)`)

// parseRemoteURL follows git's own rules (gitremote-helpers, "GIT URLS" in git-fetch).
func parseRemoteURL(raw string) remoteAddr {
	raw = strings.TrimSpace(raw)
	if scheme, _, ok := strings.Cut(raw, "://"); ok && !strings.ContainsAny(scheme, "/:@") {
		u, err := url.Parse(raw)
		if err != nil || u.Hostname() == "" {
			return remoteAddr{}
		}
		a := remoteAddr{Scheme: strings.ToLower(u.Scheme), User: u.User.Username(), Host: u.Hostname(), Port: u.Port()}
		switch a.Scheme {
		case "ssh", "git+ssh", "ssh+git":
			a.Scheme = "ssh"
		case "https", "http", "git":
			if a.Port == "" {
				a.Port = map[string]string{"https": "443", "http": "80", "git": "9418"}[a.Scheme]
			}
		default:
			return remoteAddr{} // file://, ftp://, remote helpers
		}
		return a
	}

	// scp-like: [user@]host:path, [user@][host:port]:path. A slash before the first colon makes it a local path.
	if windowsDriveRegex.MatchString(raw) || strings.Contains(raw, "::") && !strings.Contains(raw, "[") {
		return remoteAddr{}
	}
	a := remoteAddr{Scheme: "ssh"}
	rest := raw
	if i := strings.IndexAny(rest, "@/:"); i > 0 && rest[i] == '@' {
		a.User, rest = rest[:i], rest[i+1:]
	}
	if strings.HasPrefix(rest, "[") {
		inner, after, ok := strings.Cut(rest[1:], "]")
		if !ok || !strings.HasPrefix(after, ":") {
			return remoteAddr{}
		}
		a.Host = inner
		if h, p, err := net.SplitHostPort(inner); err == nil {
			a.Host, a.Port = h, p
		}
		return a
	}
	host, _, ok := strings.Cut(rest, ":")
	if !ok || host == "" || strings.ContainsAny(host, `/\`) {
		return remoteAddr{}
	}
	a.Host = host
	return a
}

type probeEnv struct {
	getenv    func(string) string
	gitConfig func() map[string][]string // the keys of probeConfigRegex, lower-cased by git
	sshG      func(ctx context.Context, a remoteAddr) (map[string]string, bool)
}

const probeConfigRegex = `^(http\.(.*\.)?proxy|remote\..*\.proxy|url\..*\.insteadof|core\.(sshcommand|gitproxy))$`

func probeRemoteLiveness(rawURL string, timeoutMs int) bool {
	return probeWith(probeEnv{getenv: os.Getenv, gitConfig: readProbeConfig, sshG: resolveWithSSH}, rawURL, timeoutMs)
}

func probeWith(env probeEnv, rawURL string, timeoutMs int) bool {
	a := parseRemoteURL(rawURL)
	if a.Host == "" {
		return true
	}
	timeout := time.Duration(timeoutMs) * time.Millisecond
	if timeout <= 0 {
		timeout = time.Second
	}
	cfg := env.gitConfig()
	for key, bases := range cfg {
		if !strings.HasPrefix(key, "url.") {
			continue
		}
		for _, base := range bases {
			if base != "" && strings.HasPrefix(rawURL, base) {
				return true
			}
		}
	}

	hostIsFinal := true
	switch a.Scheme {
	case "http", "https":
		for _, name := range []string{"http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"} {
			if env.getenv(name) != "" {
				return true
			}
		}
		for key, values := range cfg {
			if strings.HasSuffix(key, ".proxy") && strings.Join(values, "") != "" {
				return true
			}
		}
	case "git":
		if env.getenv("GIT_PROXY_COMMAND") != "" || strings.Join(cfg["core.gitproxy"], "") != "" {
			return true
		}
	case "ssh":
		if customSSHTransport(env, cfg) {
			return true
		}
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		opts, ok := env.sshG(ctx, a)
		cancel()
		hostIsFinal = ok
		if ok {
			for _, k := range []string{"proxyjump", "proxycommand"} {
				if v := opts[k]; v != "" && v != "none" {
					return true
				}
			}
			if opts["hostname"] != "" {
				a.Host = opts["hostname"]
			}
			if opts["port"] != "" {
				a.Port = opts["port"]
			}
		}
		if a.Port == "" {
			a.Port = "22"
		}
	}

	err := dialOnce(a, timeout)
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		err = dialOnce(a, 2*timeout) // a slow first DNS answer or a high-latency link is not "offline"
	}
	if err == nil {
		return true
	}
	// Without an answer from ssh the name may be a Host alias
	var dnsErr *net.DNSError
	return !hostIsFinal && errors.As(err, &dnsErr)
}

func dialOnce(a remoteAddr, timeout time.Duration) error {
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(a.Host, a.Port), timeout)
	if err != nil {
		return err
	}
	return conn.Close()
}

// customSSHTransport reports whether git reaches SSH hosts through something `ssh -G <host>` can't describe.
func customSSHTransport(env probeEnv, cfg map[string][]string) bool {
	cmd := env.getenv("GIT_SSH_COMMAND")
	if cmd == "" {
		if v := cfg["core.sshcommand"]; len(v) > 0 {
			cmd = v[len(v)-1]
		}
	}
	if cmd == "" {
		cmd = env.getenv("GIT_SSH")
	}
	words := strings.Fields(cmd)
	if len(words) == 0 {
		return false
	}
	if name := strings.TrimSuffix(strings.ToLower(filepath.Base(words[0])), ".exe"); name != "ssh" {
		return true
	}
	for i, w := range words[1:] {
		opt := w
		if w == "-o" && i+2 < len(words) {
			opt = "-o" + words[i+2]
		}
		opt = strings.ToLower(strings.Trim(opt, `"'`))
		for _, p := range []string{"-f", "-j", "-p", "-w", "-oproxy", "-ohostname", "-oport", "-ohostkeyalias"} {
			if strings.HasPrefix(opt, p) {
				return true
			}
		}
	}
	return false
}

func readProbeConfig() map[string][]string {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	cfg := map[string][]string{}
	out, err := exec.CommandContext(ctx, "git", "config", "-z", "--get-regexp", probeConfigRegex).Output()
	if err != nil {
		return cfg
	}
	for _, entry := range strings.Split(string(out), "\x00") {
		if key, value, _ := strings.Cut(entry, "\n"); key != "" {
			key = strings.ToLower(key)
			cfg[key] = append(cfg[key], value)
		}
	}
	return cfg
}

// resolveWithSSH asks ssh for the settings it would use (~/.ssh/config aliases, ports, jumps); it doesn't connect.
func resolveWithSSH(ctx context.Context, a remoteAddr) (map[string]string, bool) {
	if strings.HasPrefix(a.Host, "-") || strings.HasPrefix(a.User, "-") {
		return nil, false
	}
	args := []string{"-G"}
	if a.Port != "" {
		args = append(args, "-p", a.Port)
	}
	if a.User != "" {
		args = append(args, "-l", a.User)
	}
	cmd := exec.CommandContext(ctx, "ssh", append(args, a.Host)...)
	cmd.WaitDelay = 200 * time.Millisecond
	out, err := cmd.Output()
	if err != nil {
		return nil, false
	}
	opts := map[string]string{}
	for sc := bufio.NewScanner(bytes.NewReader(out)); sc.Scan(); {
		if k, v, ok := strings.Cut(sc.Text(), " "); ok {
			opts[strings.ToLower(k)] = strings.TrimSpace(v)
		}
	}
	return opts, opts["hostname"] != ""
}
