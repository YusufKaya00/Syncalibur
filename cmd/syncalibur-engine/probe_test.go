package main

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestParseRemoteURL(t *testing.T) {
	cases := map[string]remoteAddr{
		"git@github.com:org/repo.git":          {"ssh", "git", "github.com", ""},
		"github-work:me/repo.git":              {"ssh", "", "github-work", ""},
		"git@[::1]:repo.git":                   {"ssh", "git", "::1", ""},
		"git@[nas.local:2222]:repo.git":        {"ssh", "git", "nas.local", "2222"},
		"ssh://git@custom.host:2222/repo.git":  {"ssh", "git", "custom.host", "2222"},
		"ssh://custom.host/repo.git":           {"ssh", "", "custom.host", ""},
		"https://github.com/org/repo.git":      {"https", "", "github.com", "443"},
		"https://me@mygit.local:8443/repo.git": {"https", "me", "mygit.local", "8443"},
		"http://nas/repo.git":                  {"http", "", "nas", "80"},
		"git://nas/repo.git":                   {"git", "", "nas", "9418"},
		"/srv/usb/notes.git":                   {},
		"../notes.git":                         {},
		"notes.git":                            {},
		"./odd:name.git":                       {},
		"file:///srv/usb/notes.git":            {},
		"C:/repos/notes.git":                   {},
		`D:\repos\notes.git`:                   {},
		"codecommit::eu-west-1://notes":        {},
		"s3://bucket/notes":                    {},
	}
	for raw, want := range cases {
		if got := parseRemoteURL(raw); got != want {
			t.Errorf("parseRemoteURL(%q) = %+v; want %+v", raw, got, want)
		}
	}
}

func TestProbe(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			c.Close()
		}
	}()
	_, open, _ := net.SplitHostPort(ln.Addr().String())
	closedLn, _ := net.Listen("tcp", "127.0.0.1:0")
	_, closed, _ := net.SplitHostPort(closedLn.Addr().String())
	closedLn.Close()

	type m = map[string]string
	type c = map[string][]string
	cases := []struct {
		name, url string
		env       m
		cfg       c
		ssh       m // nil: no ssh, or it gave no answer
		want      bool
	}{
		{name: "open port", url: "http://127.0.0.1:" + open + "/r.git", want: true},
		{name: "closed port", url: "http://127.0.0.1:" + closed + "/r.git"},
		{name: "unknown https host", url: "https://no-such-host.invalid/r.git"},
		{name: "path", url: "/no/such/r.git", want: true},
		{name: "file", url: "file:///no/such/r.git", want: true},
		{name: "drive", url: "C:/r.git", want: true},
		{name: "alias without ssh", url: "git@github-work.invalid:me/r.git", want: true},
		{name: "alias, port open", url: "git@github-work:me/r.git", ssh: m{"hostname": "127.0.0.1", "port": open}, want: true},
		{name: "alias, port closed", url: "git@github-work:me/r.git", ssh: m{"hostname": "127.0.0.1", "port": closed}},
		{name: "ssh knows the name, DNS doesn't", url: "git@x:r.git", ssh: m{"hostname": "no-such-host.invalid", "port": "22"}},
		{name: "jump host", url: "git@x:r.git", ssh: m{"hostname": "no-such-host.invalid", "port": "22", "proxyjump": "bastion"}, want: true},
		{name: "proxy command", url: "git@x:r.git", ssh: m{"hostname": "x", "port": "22", "proxycommand": "nc %h %p"}, want: true},
		{name: "proxy command none", url: "git@x:r.git", ssh: m{"hostname": "127.0.0.1", "port": closed, "proxycommand": "none"}},
		{name: "own ssh wrapper", url: "ssh://127.0.0.1:" + closed + "/r", env: m{"GIT_SSH_COMMAND": "/opt/my-ssh"}, want: true},
		{name: "own ssh config", url: "ssh://127.0.0.1:" + closed + "/r", cfg: c{"core.sshcommand": {"ssh -F /x"}}, want: true},
		{name: "daemon's ssh command", url: "ssh://127.0.0.1:" + closed + "/r", env: m{"GIT_SSH_COMMAND": "ssh -o BatchMode=yes -o ConnectTimeout=10"}},
		{name: "http proxy setting", url: "http://127.0.0.1:" + closed + "/r", cfg: c{"http.proxy": {"http://p:1"}}, want: true},
		{name: "http proxy switched off", url: "http://127.0.0.1:" + closed + "/r", cfg: c{"http.proxy": {""}}},
		{name: "per-host proxy", url: "http://127.0.0.1:" + closed + "/r", cfg: c{"http.http://127.0.0.1.proxy": {"http://p:1"}}, want: true},
		{name: "https_proxy", url: "https://127.0.0.1:" + closed + "/r", env: m{"https_proxy": "http://p:1"}, want: true},
		{name: "insteadOf", url: "gh:me/r.git", cfg: c{"url.https://github.com/.insteadof": {"gh:"}}, want: true},
		{name: "insteadOf for another host", url: "http://127.0.0.1:" + closed + "/r", cfg: c{"url.x.insteadof": {"gh:"}}},
		{name: "git proxy", url: "git://127.0.0.1:" + closed + "/r", cfg: c{"core.gitproxy": {"p"}}, want: true},
	}
	for _, tc := range cases {
		env := probeEnv{
			getenv:    func(k string) string { return tc.env[k] },
			gitConfig: func() map[string][]string { return tc.cfg },
			sshG:      func(context.Context, remoteAddr) (map[string]string, bool) { return tc.ssh, tc.ssh != nil },
		}
		if got := probeWith(env, tc.url, 1000); got != tc.want {
			t.Errorf("%s: probe(%s) = %v; want %v", tc.name, tc.url, got, tc.want)
		}
	}
}

// The probe must read the real `ssh -G` and git config, not only the injected ones above.
func TestProbeUsesRealSSHAndGitConfig(t *testing.T) {
	bin := t.TempDir()
	script := "#!/bin/sh\n[ \"$1\" = -G ] || exit 9\ncase \"$*\" in\n*jump*) echo hostname 127.0.0.1; echo proxyjump bastion ;;\n" +
		"*) echo hostname 127.0.0.1; echo port 1 ;;\nesac\n"
	if err := os.WriteFile(filepath.Join(bin, "ssh"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	if !probeRemoteLiveness("git@jump:me/r.git", 1000) {
		t.Error("ProxyJump from ssh -G ignored")
	}
	if probeRemoteLiveness("git@work:me/r.git", 1000) {
		t.Error("port 1 on 127.0.0.1 reported as reachable")
	}
	repo := newRepo(t)
	gitT(t, repo, "config", "http.proxy", "http://proxy.invalid:3128")
	chdirT(t, repo)
	if !probeRemoteLiveness("http://127.0.0.1:1/r.git", 1000) {
		t.Error("http.proxy of the repository ignored")
	}
}

func TestProbeHangingSSHIsCutOff(t *testing.T) {
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "ssh"), []byte("#!/bin/sh\nsleep 30\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	start := time.Now()
	if !probeRemoteLiveness("git@alias.invalid:me/r.git", 300) {
		t.Error("an ssh that gives no answer must count as \"can't tell\"")
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Errorf("probe took %v", d)
	}
}
