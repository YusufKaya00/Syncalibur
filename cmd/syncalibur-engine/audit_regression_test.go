package main

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCleanProcessEnvPreservesPathVarsAndBlocksSecrets(t *testing.T) {
	t.Setenv("PATHEXT", ".COM;.EXE;.BAT")
	t.Setenv("GOPATH", "/tmp/gopath")
	t.Setenv("PYTHONPATH", "/tmp/pypath")
	t.Setenv("NODE_PATH", "/tmp/nodepath")
	t.Setenv("LC_ALL", "C")
	t.Setenv("GITHUB_PAT", "secret-pat-value")
	t.Setenv("LC_PAT", "secret-lc-pat")
	t.Setenv("LC_MY_TOKEN", "secret-lc-token")
	t.Setenv("MY_API_SECRET", "secret-api")

	env := cleanProcessEnv()
	have := make(map[string]string, len(env))
	for _, kv := range env {
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			have[strings.ToUpper(k)] = v
		}
	}

	for _, want := range []string{"PATH", "PATHEXT", "GOPATH", "PYTHONPATH", "NODE_PATH", "LC_ALL"} {
		if _, ok := have[want]; !ok {
			t.Errorf("cleanProcessEnv dropped allowlisted variable %s", want)
		}
	}
	for _, forbidden := range []string{"GITHUB_PAT", "LC_PAT", "LC_MY_TOKEN", "MY_API_SECRET"} {
		if _, ok := have[forbidden]; ok {
			t.Errorf("cleanProcessEnv leaked sensitive variable %s", forbidden)
		}
	}
}

func TestSafePathDirsOutsideRelativeRoot(t *testing.T) {
	tmp := t.TempDir()
	repo := filepath.Join(tmp, "repo")
	repoBin := filepath.Join(repo, "node_modules", ".bin")
	extBin := filepath.Join(tmp, "extbin")
	if err := os.MkdirAll(repoBin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(extBin, 0o755); err != nil {
		t.Fatal(err)
	}

	origWD, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(tmp); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(origWD) })

	t.Setenv("PATH", repoBin+string(os.PathListSeparator)+extBin)
	dirs := safePathDirsOutside("repo")
	for _, d := range dirs {
		if d == repoBin {
			t.Fatalf("safePathDirsOutside failed to exclude repo-local dir %s for relative root", repoBin)
		}
	}
	foundExt := false
	for _, d := range dirs {
		if d == extBin {
			foundExt = true
		}
	}
	if !foundExt {
		t.Fatalf("safePathDirsOutside dropped external dir %s: got %v", extBin, dirs)
	}
}

func TestLexicalDeepInterpolationDoesNotOverflow(t *testing.T) {
	const depth = 5000
	var b bytes.Buffer
	for i := 0; i < depth; i++ {
		b.WriteString("`${")
	}
	b.WriteString("1")
	for i := 0; i < depth; i++ {
		b.WriteString("}`")
	}
	ok, msg := checkLexicalBalance(b.Bytes(), ".js")
	if !ok {
		t.Fatalf("expected deeply nested interpolation to give up safely, got rejected: %s", msg)
	}
}

func TestCheckShellAcceptsCRLF(t *testing.T) {
	gate := newSyntaxGate(t.TempDir())
	defer gate.cancel()
	script := []byte("#!/usr/bin/env bash\r\nif true; then\r\n  echo ok\r\nfi\r\n")
	v := gate.checkShell(script)
	if v.state == syntaxRejected {
		t.Fatalf("checkShell rejected valid CRLF script: %s", v.reason)
	}
}

func TestSecretsAuditRegressions(t *testing.T) {
	t.Run("stray BEGIN comment does not disable entropy scan", func(t *testing.T) {
		// Construct high-entropy token at runtime so scanners don't flag this test file.
		tok := "x9K2mP7qR4vW8zB3nL6cF1jH5tY0dS2aQ"
		src := "// -----BEGIN GENERATED-----\nconst k = \"" + tok + "\"\n"
		hit := scanText(t, "app.js", src)
		if hit == nil {
			t.Fatal("stray -----BEGIN line disabled entropy scanner for rest of file")
		}
	})

	t.Run("production hostname containing mydb is not treated as dummy host", func(t *testing.T) {
		pw := "S3cr3tP4ss" + "W0rd99!"
		src := "DATABASE_URL=postgres://admin:" + pw + "@mydb.prod.company.com/app\n"
		hit := scanText(t, "config.env.txt", src)
		if hit == nil {
			t.Fatal("real production DB URL with mydb.* hostname was bypassed by dummyHostRegex")
		}
	})

	t.Run("sensitiveContentRules catches credential past 1 MiB", func(t *testing.T) {
		padding := strings.Repeat("# padding line for testing streaming window\n", 30000) // > 1.2 MiB
		src := padding + "db_password: " + "realPass" + "1234\n"
		hit, err := contentVerdict("k8s/secrets.yaml", strings.NewReader(src))
		if err != nil {
			t.Fatal(err)
		}
		if hit == nil {
			t.Fatal("credential past 1 MiB in secrets.yaml was missed")
		}
	})

	t.Run("sensitiveContentRules catches UTF-16 secrets.yaml", func(t *testing.T) {
		plain := "stringData:\n  db_password: " + "realPass" + "1234\n"
		utf16le := make([]byte, 0, 2+len(plain)*2)
		utf16le = append(utf16le, 0xFF, 0xFE)
		for i := 0; i < len(plain); i++ {
			utf16le = append(utf16le, plain[i], 0x00)
		}
		hit, err := contentVerdict("k8s/secrets.yaml", bytes.NewReader(utf16le))
		if err != nil {
			t.Fatal(err)
		}
		if hit == nil {
			t.Fatal("UTF-16 encoded secrets.yaml credential was missed")
		}
	})
}

func TestParsePorcelainZHandlesNewlineFilenames(t *testing.T) {
	out := "M  dir/file\nwith\nnewline.txt\x00" +
		"R  newname.txt\x00oldname.txt\x00" +
		" M unstaged.txt\x00" +
		"?? untracked\nline.txt\x00" +
		"UU conflicted.txt\x00"
	got := parsePorcelainZ(out)
	want := workTree{Staged: 2, Unstaged: 1, Untracked: 1, Conflicted: 1}
	if got != want {
		t.Fatalf("parsePorcelainZ got %+v, want %+v", got, want)
	}
}

func TestWebhookSecurityAndProviderMatching(t *testing.T) {
	t.Run("refuses redirects", func(t *testing.T) {
		targetHit := false
		target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			targetHit = true
			w.WriteHeader(http.StatusOK)
		}))
		defer target.Close()

		redirector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, target.URL, http.StatusTemporaryRedirect)
		}))
		defer redirector.Close()

		err := postJSON("webhook", redirector.URL, map[string]string{"k": "v"})
		if err == nil {
			t.Fatal("expected redirect to be rejected")
		}
		if targetHit {
			t.Fatal("webhook client followed HTTP redirect")
		}
	})

	t.Run("rejects non-HTTP schemes", func(t *testing.T) {
		if err := postJSON("webhook", "file:///etc/passwd", map[string]string{"k": "v"}); err == nil {
			t.Fatal("expected file:// scheme to be rejected")
		}
	})

	t.Run("third-party URL containing api.telegram.org/bot is generic", func(t *testing.T) {
		u, _ := url.Parse("https://evil.example/proxy?target=api.telegram.org/bot123")
		if got := webhookProvider(u); got != "generic" {
			t.Fatalf("webhookProvider misclassified third-party URL as %q", got)
		}
		u2, _ := url.Parse("https://api.telegram.org/bot123/sendMessage")
		if got := webhookProvider(u2); got != "telegram" {
			t.Fatalf("webhookProvider failed to classify real Telegram URL: %q", got)
		}
	})

	t.Run("rejects malformed telegram botToken", func(t *testing.T) {
		err := sendTelegramMessage("123:abc/../../evil", "42", "test", "r", "main", "t", "m", "")
		if err == nil {
			t.Fatal("expected botToken with path traversal characters to be rejected")
		}
	})
}

func TestLsRemoteMatchesRelease(t *testing.T) {
	released := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	other := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	tagObj := "cccccccccccccccccccccccccccccccccccccccc"

	// Tag exists on remote pointing to a DIFFERENT commit -> must NOT treat as succeeded!
	wrongTag := other + "\trefs/tags/v1.2.3\n" + other + "\trefs/heads/main\n"
	if lsRemoteMatchesRelease(wrongTag, "refs/heads/main", "v1.2.3", released) {
		t.Fatal("lsRemoteMatchesRelease accepted mismatched remote tag/branch OIDs")
	}

	// Annotated tag whose peeled ^{} commit matches released and branch matches released -> OK.
	annotatedOK := tagObj + "\trefs/tags/v1.2.3\n" + released + "\trefs/tags/v1.2.3^{}\n" + released + "\trefs/heads/main\n"
	if !lsRemoteMatchesRelease(annotatedOK, "refs/heads/main", "v1.2.3", released) {
		t.Fatal("lsRemoteMatchesRelease rejected valid annotated tag matching released commit")
	}

	// Annotated tag whose peeled ^{} commit does NOT match released -> must be rejected.
	annotatedWrong := tagObj + "\trefs/tags/v1.2.3\n" + other + "\trefs/tags/v1.2.3^{}\n" + released + "\trefs/heads/main\n"
	if lsRemoteMatchesRelease(annotatedWrong, "refs/heads/main", "v1.2.3", released) {
		t.Fatal("lsRemoteMatchesRelease accepted annotated tag peeling to wrong commit")
	}
}

func TestSplitYAMLDocumentsLongLine(t *testing.T) {
	longVal := strings.Repeat("a", 80*1024) // > 64KB bufio.Scanner default limit
	yaml := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: big\ndata:\n  blob: " + longVal + "\n---\n" +
		"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: second\ndata:\n  DB_PASSWORD: " + "realPass" + "1234\n"
	docs := splitYAMLDocuments([]byte(yaml))
	if len(docs) != 2 {
		t.Fatalf("splitYAMLDocuments returned %d docs after >64KB line, want 2", len(docs))
	}
	if !strings.Contains(docs[1], "DB_PASSWORD") {
		t.Fatalf("second YAML document lost after >64KB line: %q", docs[1])
	}
}
