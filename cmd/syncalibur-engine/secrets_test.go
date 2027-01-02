package main

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"testing/iotest"
	"time"
	"unicode/utf16"
)

const (
	base62 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	upper  = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	digits = "0123456789"
	hexes  = "0123456789abcdef"
)

// Tokens are random and assembled at runtime: nothing in this file looks like a credential.
func randomText(r *rand.Rand, alphabet string, n int) string {
	b := make([]byte, n)
	for i := range b {
		b[i] = alphabet[r.Intn(len(alphabet))]
	}
	b[n/2] = alphabet[len(alphabet)-3] // a digit, or a letter for hex
	if n > 8 {
		b[n/3] = '7'
	}
	return string(b)
}

func fakeTokens(seed int64) map[string]string {
	r := rand.New(rand.NewSource(seed))
	b62 := func(n int) string { return randomText(r, base62, n) }
	hex := func(n int) string { return randomText(r, hexes, n) }
	up := func(n int) string { return randomText(r, upper, n) }
	num := func(n int) string { return "1" + randomText(r, digits, n-1) }
	b64 := func(s string) string { return base64.RawURLEncoding.EncodeToString([]byte(s)) }
	return map[string]string{
		"GitHub classic":         "gh" + "p_" + b62(36),
		"GitHub app":             "gh" + "s_" + b62(36),
		"GitHub fine-grained":    "github" + "_pat_" + b62(22) + "_" + b62(59),
		"GitLab PAT":             "gl" + "pat-" + b62(9) + "_" + b62(10),
		"GitLab runner":          "gl" + "rt-" + b62(20),
		"GitLab trigger":         "glp" + "tt-" + hex(40),
		"AWS id":                 "AK" + "IA" + up(16),
		"AWS temporary id":       "AS" + "IA" + up(16),
		"Anthropic":              "sk-" + "ant-api03-" + b62(90),
		"OpenAI":                 "sk-" + "proj-" + b62(60),
		"OpenRouter":             "sk-" + "or-v1-" + hex(64),
		"Slack bot":              "xo" + "xb-" + num(12) + "-" + num(12) + "-" + b62(24),
		"Slack app":              "xa" + "pp-1-" + up(11) + "-" + num(13) + "-" + hex(64),
		"Slack webhook":          "https://hooks.slack" + ".com/services/T" + up(10) + "/B" + up(10) + "/" + b62(24),
		"Discord webhook":        "https://discord" + ".com/api/webhooks/" + num(18) + "/" + b62(68),
		"Stripe":                 "sk_" + "live_" + b62(24),
		"Stripe webhook":         "whs" + "ec_" + b62(32),
		"Google API":             "AI" + "za" + b62(35),
		"Google OAuth secret":    "GOC" + "SPX-" + b62(28),
		"Google OAuth token":     "ya" + "29." + b62(60),
		"Telegram":               num(10) + ":" + "AA" + b62(33),
		"npm":                    "np" + "m_" + b62(36),
		"PyPI":                   "py" + "pi-AgEI" + b62(80),
		"Docker Hub":             "dck" + "r_pat_" + b62(27),
		"Hugging Face":           "h" + "f_" + b62(34),
		"Groq":                   "gs" + "k_" + b62(52),
		"xAI":                    "xa" + "i-" + b62(80),
		"SendGrid":               "S" + "G." + b62(22) + "." + b62(43),
		"Twilio":                 "S" + "K" + hex(32),
		"Mailgun":                "ke" + "y-" + hex(32),
		"DigitalOcean":           "do" + "p_v1_" + hex(64),
		"Databricks":             "da" + "pi" + hex(32),
		"Vault":                  "hv" + "s." + b62(40),
		"Azure connection":       "DefaultEndpointsProtocol=https;AccountName=x;Account" + "Key=" + b62(86) + "==",
		"Tailscale":              "tsk" + "ey-auth-" + b62(12) + "-" + b62(24),
		"age":                    "AGE-SECRET" + "-KEY-1" + up(58),
		"Shopify":                "shp" + "at_" + hex(32),
		"Linear":                 "lin" + "_api_" + b62(40),
		"Notion":                 "nt" + "n_" + b62(46),
		"Fly.io":                 "FlyV1 " + "fm" + "2_" + b62(80),
		"Supabase":               "sb_se" + "cret_" + b62(22) + "_" + b62(8),
		"JWT":                    b64(`{"alg":"HS256","typ":"JWT"}`) + "." + b64(`{"sub":"`+b62(12)+`"}`) + "." + b62(43),
		"Postgres URL":           "postgres" + "://app:" + b62(16) + "@db.internal.net:5432/x",
		"MongoDB URL":            "mongodb+srv" + "://app:" + b62(12) + "@c0.abcde.mongodb.net/x",
		"URL with user and pass": "https" + "://bob:" + b62(14) + "@git.somewhere.org/x.git",
	}
}

func scanText(t *testing.T, name, content string) *secretHit {
	t.Helper()
	hit, err := contentVerdict(name, strings.NewReader(content))
	if err != nil {
		t.Fatal(err)
	}
	return hit
}

func TestSignaturesInEveryContext(t *testing.T) {
	contexts := []struct{ name, file, before, after string }{
		{"python", "a.py", "x = 1\nk = '", "'\n"},
		{"json", "a.json", `{"k": "`, `"}`},
		{"escaped line break", "a.json", `{"k": "a\n`, `\nb"}`},
		{"markdown prose", "a.md", "See ", " in the log.\n"},
		{"markdown code", "a.md", "See `", "`.\n"},
		{"config", "a.conf", "", "\n"},
		{"test comment", "a.py", "# test one ", "\n"},
		{"example comment", "a.js", "// example: call(", ")\n"},
		{"svg line", "a.svg", `<svg xmlns="http://www.w3.org/2000/svg"><!-- `, " --></svg>"},
		{"hash line", "a.txt", "sha256-abc sha512-def ", "\n"},
		{"Go test", "a_test.go", "var k = \"", "\"\n"},
		{"TS spec", "api.spec.ts", "const k = \"", "\";\n"},
		{"fixture", "fixture_prod.yaml", "k: ", "\n"},
		{"lock file", "package-lock.json", `{"k": "`, `"}`},
		{"binary", "a.bin", "\x7fELF\x01\x02\x00\x00", "\x00\x01"},
		{"after a certificate", "a.txt", "-----BEGIN CERTIFICATE-----\nMIID\n", "\n"},
		{"after a 2 MB line", "a.txt", strings.Repeat("abc ", 1<<19) + "\n", "\n"},
		{"inside a 2 MB line", "a.txt", strings.Repeat("abc ", 1<<18), strings.Repeat(" abc", 1<<18)},
	}
	for seed := int64(1); seed <= 3; seed++ {
		for kind, token := range fakeTokens(seed) {
			for _, c := range contexts {
				if seed > 1 && len(c.before) > 1<<20 {
					continue
				}
				hit := scanText(t, c.file, c.before+token+c.after)
				if hit == nil {
					t.Errorf("%s in %s: missed", kind, c.name)
					continue
				}
				if want := 1 + strings.Count(c.before, "\n"); hit.line != want {
					t.Errorf("%s in %s: line %d, want %d", kind, c.name, hit.line, want)
				}
				secret := token[len(token)-10 : len(token)-2]
				if s := hit.String(); strings.Contains(s, secret) {
					t.Errorf("%s in %s: report shows the secret: %s", kind, c.name, s)
				}
			}
		}
	}
}

func TestPrivateKeys(t *testing.T) {
	r := rand.New(rand.NewSource(1))
	body := "MIIE" + randomText(r, base62, 60) + "\n" + randomText(r, base62, 64)
	begin := func(kind string) string { return "-----BEGIN " + kind + "-----" }
	for name, content := range map[string]string{
		"PKCS8":        begin("PRIVATE KEY") + "\n" + body + "\n-----END PRIVATE KEY-----\n",
		"CRLF":         begin("RSA PRIVATE KEY") + "\r\n" + strings.ReplaceAll(body, "\n", "\r\n"),
		"encrypted":    begin("RSA PRIVATE KEY") + "\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,0123456789ABCDEF\n\n" + body,
		"OpenSSH":      begin("OPENSSH PRIVATE KEY") + "\nb3BlbnNzaC1rZXktdjEA" + body,
		"PGP":          begin("PGP PRIVATE KEY BLOCK") + "\nVersion: GnuPG v2\n\n" + body,
		"JSON string":  `{"private_key": "` + begin("PRIVATE KEY") + `\n` + strings.ReplaceAll(body, "\n", `\n`) + `"}`,
		"concatenated": `k := "` + begin("EC PRIVATE KEY") + `\n" +` + "\n\t\"" + body + `"`,
		"indented":     "  key: |\n    " + begin("PRIVATE KEY") + "\n    " + strings.ReplaceAll(body, "\n", "\n    "),
	} {
		if scanText(t, "a_test.go", content) == nil {
			t.Errorf("%s: missed", name)
		}
	}
	for name, content := range map[string]string{
		"only the header":  `const header = "` + begin("RSA PRIVATE KEY") + `"` + "\nfunc parsePrivateKeyFromMemory() {}\n",
		"documentation":    begin("PRIVATE KEY") + "\n...\n-----END PRIVATE KEY-----\n",
		"your key here":    begin("PRIVATE KEY") + "\n<your private key here>\n-----END PRIVATE KEY-----\n",
		"public key":       begin("PUBLIC KEY") + "\n" + body + "\n-----END PUBLIC KEY-----\n",
		"certificate":      begin("CERTIFICATE") + "\n" + body + "\n-----END CERTIFICATE-----\n",
		"split over a cut": strings.Repeat("a line of text\n", 1<<17) + begin("PRIVATE KEY") + "\n",
	} {
		if hit := scanText(t, "a.txt", content); hit != nil {
			t.Errorf("%s: %s", name, hit)
		}
	}
	// The key material sits right behind a window of the reader.
	pad := scanWindow + scanOverlap - 30
	for shift := 0; shift < 60; shift += 7 {
		if scanText(t, "a.txt", strings.Repeat("x\n", (pad+shift)/2)+begin("PRIVATE KEY")+"\n"+body+"\n") == nil {
			t.Errorf("key at a window border (+%d): missed", shift)
		}
	}
}

func TestEncodedPrivateKeys(t *testing.T) {
	r := rand.New(rand.NewSource(4))
	pem := func(kind string) string {
		return base64.StdEncoding.EncodeToString([]byte("-----BEGIN " + kind + "-----\nMIIE" + randomText(r, base62, 60) + "\n" + randomText(r, base62, 64)))
	}
	for _, kind := range []string{"PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "OPENSSH PRIVATE KEY", "ENCRYPTED PRIVATE KEY"} {
		for file, line := range map[string]string{"tls.yaml": "  tls.key: %", "config.yaml": "    client-key-data: %", "a.md": "client-key-data: `%`", "a.json": `{"k":"%"}`} {
			if scanText(t, file, strings.Replace(line, "%", pem(kind), 1)+"\n") == nil {
				t.Errorf("%s in %s: missed", kind, line)
			}
		}
	}
	for _, kind := range []string{"CERTIFICATE", "PUBLIC KEY"} {
		if hit := scanText(t, "config.yaml", "    certificate-authority-data: "+pem(kind)+"\n"); hit != nil {
			t.Errorf("%s: %s", kind, hit)
		}
	}
}

// What a password generator makes, with punctuation in it
func TestGeneratedPasswords(t *testing.T) {
	r := rand.New(rand.NewSource(5))
	missed := 0
	for range 200 {
		v := []byte(randomText(r, base62, 20))
		for _, i := range []int{3, 9, 14} {
			v[i] = "!#%&*+=?@^~"[r.Intn(11)]
		}
		for file, line := range map[string]string{
			"a.yaml": `password: "%"`, "a.md": "Yönetici şifresi: %", "b.md": "| DB password | `%` |", "a.xml": "<password>%</password>",
			"a.py": "DB_PASSWORD = '%'", "a.php": "$dbPassword = '%';",
		} {
			hit := scanText(t, file, strings.Replace(line, "%", string(v), 1)+"\n")
			if hit == nil {
				missed++
			} else if strings.Contains(hit.String(), string(v[2:12])) {
				t.Fatalf("report shows the password: %s", hit)
			}
		}
	}
	if missed > 120 { // of 1200
		t.Errorf("missed %d of 1200", missed)
	}
}

// A file is not held back again for a token that its committed version has: that one was approved, or is out already.
func TestKnownTokensAreForgiven(t *testing.T) {
	r := rand.New(rand.NewSource(6))
	known, second, fresh := randomText(r, base62, 40), randomText(r, base62, 40), randomText(r, base62, 40)
	repo := newTestRepo(t)
	repo.write("a.md", "token: "+known+"\nsecret: "+second+"\n")
	repo.write("b.md", "token: "+known+"\n")
	repo.write("old/c.md", "token: "+known+"\n")
	repo.write("d.yaml", "token: "+known+"\nlist: [1]\n")
	repo.commit("approved")
	repo.write("a.md", "token: "+known+"\nsecret: "+second+"\nan edit\n")
	repo.write("b.md", "token: "+known+"\nsecret: "+fresh+"\n")
	repo.write("d.yaml", "token: "+known+"\nlist: [1\n")
	repo.write("new.md", "another file\ntoken: "+known+"\n")
	if err := os.Rename(filepath.Join(repo.dir, "old"), filepath.Join(repo.dir, "moved")); err != nil {
		t.Fatal(err)
	}
	res := repo.preflight()
	wantNames(t, "working tree", res.quarantined, "b.md", "new.md")
	wantNames(t, "its syntax", res.held, "d.yaml")
	repo.git("add", "-A")
	wantNames(t, "index", repo.preflight("--staged-only").quarantined, "b.md", "new.md")
}

// Keys of one kind all begin with the same line (and, in base64, with the same hundred characters).
func TestNewKeysAreNotForgiven(t *testing.T) {
	r := rand.New(rand.NewSource(8))
	begin, end := "-----BEGIN OPENSSH PRIVATE "+"KEY-----\n", "-----END OPENSSH PRIVATE "+"KEY-----\n"
	pem := func() string {
		body := "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nQyNTUxOQAAACC"
		return begin + body + randomText(r, base62, 57) + "\n" + randomText(r, base62, 70) + "\n" + randomText(r, base62, 30) + "\n" + end
	}
	encoded := func() string { return base64.StdEncoding.EncodeToString([]byte(pem())) }
	approved, approvedEncoded := pem(), encoded()
	repo := newTestRepo(t)
	repo.write("setup.md", "Paste it here:\n"+begin+"...\n"+end)
	repo.write("replaced.txt", pem())
	repo.write("edited.md", "an example\n"+approved)
	repo.write("both.md", approved)
	repo.write("ci.md", "key "+encoded()+"\n")
	repo.write("same.md", "key "+approvedEncoded+"\n")
	repo.write("old/README.md", begin+"...\n"+end)
	first := strings.TrimSuffix(pem(), "\n")
	quoted := func() string {
		var b strings.Builder
		for e := encoded(); e != ""; e = e[min(76, len(e)):] {
			b.WriteString("> " + e[:min(76, len(e))] + "\n")
		}
		return b.String()
	}
	repo.write("glued.md", first+pem())
	repo.write("quoted.md", quoted())
	repo.write("indented.yaml", "key: |\n  "+strings.ReplaceAll(pem(), "\n", "\n  "))
	repo.commit("approved")
	repo.write("glued.md", first+pem())
	repo.write("quoted.md", quoted())
	repo.write("indented.yaml", "key: |\n  "+strings.ReplaceAll(pem(), "\n", "\n  "))
	repo.write("setup.md", "Paste it here:\n"+pem())
	repo.write("replaced.txt", pem())
	repo.write("edited.md", "an example, explained\n"+approved+"more\n")
	repo.write("both.md", approved+pem())
	repo.write("same.md", "an edit\nkey "+approvedEncoded+"\n")
	repo.write("ci.md", "key "+encoded()+"\n")
	if err := os.RemoveAll(filepath.Join(repo.dir, "old")); err != nil {
		t.Fatal(err)
	}
	repo.write("new/README.md", pem())
	wantNames(t, "working tree", repo.preflight().quarantined, "both.md", "ci.md", "edited.md", "glued.md", "indented.yaml", "new/README.md", "quoted.md", "replaced.txt", "same.md", "setup.md")
}

// Many known tokens in a big file: one look at each part of it has to be enough.
func TestManyKnownTokens(t *testing.T) {
	r := rand.New(rand.NewSource(9))
	var b strings.Builder
	for i := range 60 {
		fmt.Fprintf(&b, "token: %s\n", randomText(r, base62, 40))
		for range 400 {
			fmt.Fprintf(&b, "%d just an ordinary line of text that says nothing of interest\n", i)
		}
	}
	repo := newTestRepo(t)
	repo.write("big.md", b.String())
	repo.write("bad.md", b.String())
	repo.commit("approved")
	repo.write("big.md", b.String()+"an edit\n")
	repo.write("bad.md", b.String()+"an edit\ntoken: "+randomText(r, base62, 40)+"\n")
	started := time.Now()
	res := repo.preflight()
	wantNames(t, "working tree", res.quarantined, "bad.md")
	if want := fmt.Sprintf("line %d", 60*401+2); !strings.Contains(res.out, want) {
		t.Errorf("the report does not name the new one (%s):\n%s", want, res.out)
	}
	if took := time.Since(started); took > 20*time.Second {
		t.Errorf("took %s", took)
	}
}

func TestSecretsFilesWithoutSecrets(t *testing.T) {
	for file, text := range map[string]string{
		"locales/en/secrets.json": `{"password_label": "Password", "token_hint": "Paste-it-here", "password": "Password"}`,
		"secrets.toml":            "token_uri = \"https://oauth2.example.com/token\"\ntoken_type = \"bearer\"\n",
		"secret.json":             `{"secret_name": "prod/database", "passwordText": "Passwort", "auth_token_type": "login_with_oauth2"}`,
		"a/secrets.yaml":          "token_uri: https://oauth2.googleapis.com/token\npassword_reset_url: https://app.acme.internal/reset?next=/home\n",
		"b/secrets.yaml":          "token_url: https://login.acme.internal/0f5e2f0c-1111-4a4a-9b9b-0123456789ab/oauth2/token\n",
		"c/secrets.yaml":          "db_password:\nusername: someone\nsecretName: letsencrypt-prod-2\n",
		"k8s/secret.yaml":         "  secretName: my-app-tls\n  tokenFile: /run/secrets/token\n",
	} {
		if hit := scanText(t, file, text+"\n"); hit != nil {
			t.Errorf("%s: %s", file, hit)
		}
	}
}

// What the committed version has is forgiven, as long as nothing about it is new.
func TestForgivenAndNot(t *testing.T) {
	r := rand.New(rand.NewSource(10))
	gh := "gh" + "p_" + randomText(r, base62, 36)
	long := randomText(r, base62, 40)
	kedi := "Kedi" + "Mama"
	type edit struct{ file, before, after string }
	forgiven, held := []edit{
		{"secrets.json", "{\n\"password\": \"" + kedi + "2026\"\n}", "{\n\"password\": \"" + kedi + "2026\"\n,\"more\": 1}"},
		{"secrets.yaml", "db_password: " + kedi + "#2026\n", "db_password: " + kedi + "#2026\nport: 1\n"},
		{"a.md", "token " + gh + " is revoked\n", "token " + gh + " is revoked\nnew: no token\n"},
		{"d/secrets.yaml", "password:\n  " + kedi + "2026x\n", "password:\n  " + kedi + "2026x\nport: 1\n"},
		{"short.md", "the login\npw: " + long[:20] + "\n", "the login page\npw: " + long[:20] + "\n"},
		{"b.md", "| DB password | " + long + " |\r\n", "| DB password | " + long + " |\nmore\n"},
		{"c.py", "url = 'postgres://u:Hunter2Hunter2@db/x'\n", "import os\nurl = 'postgres://u:Hunter2Hunter2@db/x'\n"},
	}, []edit{
		{"secrets.yaml", "db_password: " + kedi + "#2026\n", "db_password: " + kedi + "#2027\nport: 1\n"},
		{"secrets.yaml", "password: " + kedi + "\n", "password: " + kedi + "\nroot_password: " + kedi + "2027x\n"},
		{"secrets.yaml", "password: correct horse battery\n", "password: correct pony battery\n"},
		{"secrets.yaml", "password: Kedi12'34\n", "password: Kedi12'99\n"},
		{"secrets.toml", "password = \"" + kedi + "'2026\"\n", "password = \"" + kedi + "'2027\"\n"},
		{"secrets.json", "{\"password\": \"" + kedi + "\\\"2026\"}", "{\"password\": \"" + kedi + "\\\"2027\"}"},
		{"wp-config.php", "define('DB_PASSWORD', \"" + kedi + "'1\");\n", "define('DB_PASSWORD', \"" + kedi + "'2\");\n"},
		{"a.py", "url = 'postgres://u:Hunter2Hunter2@db/x'\n", "url = 'postgres://u:Hunter2Hunter2@db/x'\nnew = 'postgres://u:Hunter2Hunter2New9@db/x'\n"},
		{"a.md", gh + "\n", gh + "\n" + gh + "x\n"},
		{"b.md", "token: " + long + "\n", "token: " + long + "AB12\n"},
		{"e/secrets.yaml", "password:\n  " + kedi + "2026x\n", "password:\n  " + kedi + "2026x\npassword: " + kedi + "9999y\n"},
		{"f/secrets.yaml", "password:\n  " + kedi + "2026x\n", "password:\n  " + kedi + "2027x\n"},
		{"c.md", "push to https://" + gh + ":old" + long[:12] + "@host.internal/x\n", "push to https://" + gh + ":new" + long[12:24] + "@host.internal/x\n"},
	}
	repo := newTestRepo(t)
	name := func(i int, e edit, kind string) string { return fmt.Sprintf("%s%02d/%s", kind, i, e.file) }
	for i, e := range forgiven {
		repo.write(name(i, e, "ok"), e.before)
	}
	for i, e := range held {
		repo.write(name(i, e, "no"), e.before)
	}
	repo.commit("approved")
	var want []string
	for i, e := range forgiven {
		repo.write(name(i, e, "ok"), e.after)
	}
	for i, e := range held {
		repo.write(name(i, e, "no"), e.after)
		want = append(want, name(i, e, "no"))
	}
	wantNames(t, "after the edits", repo.preflight().quarantined, want...)
}

// A new secret anywhere in a file full of known ones is found, and harmless edits are not.
func TestNewSecretAmongKnownOnes(t *testing.T) {
	r := rand.New(rand.NewSource(11))
	begin, end := "-----BEGIN RSA PRIVATE "+"KEY-----\n", "-----END RSA PRIVATE "+"KEY-----"
	kinds := []func() string{
		func() string { return "x gh" + "p_" + randomText(r, base62, 36) + " y" },
		func() string { return "token: " + randomText(r, base62, 30) },
		func() string {
			return "- Yönetici şifresi: " + randomText(r, base62, 9) + "!" + randomText(r, base62, 9) + "?"
		},
		func() string { return "psql postgres://app:" + randomText(r, base62, 14) + "@db.internal/x" },
		func() string {
			return begin + "MIIE" + randomText(r, base62, 60) + "\n" + randomText(r, base62, 64) + "\n" + randomText(r, base62, 64) + "\n" + end
		},
	}
	old := kinds[:len(kinds)-1] // a file with a private key stays held
	secret := func(name string, among []func() string) string {
		if v := among[r.Intn(len(among))](); scanText(t, name, v+"\n") != nil {
			return v
		}
		return kinds[0]() // not every password is found
	}
	repo := newTestRepo(t)
	files, known := map[string][]string{}, map[string][]int{}
	for i := range 150 {
		name := fmt.Sprintf("n%03d.%s", i, []string{"md", "txt", "yaml", "conf"}[i%4])
		var lines []string
		for range 5 + r.Intn(40) {
			lines = append(lines, "an ordinary line about number "+randomText(r, digits, 3))
		}
		if i%10 == 0 { // more than one window
			for range 40000 {
				lines = append(lines, "an ordinary line about number "+randomText(r, digits, 3))
			}
		}
		for range 1 + r.Intn(6) {
			at := r.Intn(len(lines))
			lines[at] = strings.Repeat(" ", r.Intn(2)*2) + secret(name, old)
			known[name] = append(known[name], at)
		}
		files[name] = lines
	}
	write := func(name string, lines []string) {
		lineBreak := "\n"
		if r.Intn(3) == 0 {
			lineBreak = "\r\n"
		}
		repo.write(name, strings.ReplaceAll(strings.Join(lines, "\n")+"\n", "\n", lineBreak))
	}
	for name, lines := range files {
		write(name, lines)
	}
	repo.commit("approved")
	added := map[string]string{}
	for name, lines := range files {
		lines = slices.Clone(lines)
		switch r.Intn(4) {
		case 0: // one more
			added[name] = secret(name, kinds)
			lines = slices.Insert(lines, r.Intn(len(lines)+1), added[name])
		case 1: // another one in the place of an old one
			added[name] = secret(name, kinds)
			lines[known[name][0]] = added[name]
		}
		write(name, slices.Insert(lines, r.Intn(len(lines)+1), "a harmless edit"))
	}
	got := repo.preflight().quarantined
	for name := range files {
		if slices.Contains(got, name) != (added[name] != "") {
			t.Errorf("%s (%d lines): quarantined = %v, new: %q", name, len(files[name]), slices.Contains(got, name), added[name])
		}
	}
}

func TestCredentialAssignments(t *testing.T) {
	r := rand.New(rand.NewSource(2))
	value := randomText(r, base62, 22)
	key64 := randomText(r, hexes, 64)
	azure := base64.StdEncoding.EncodeToString([]byte(randomText(r, base62, 64)))
	for _, tc := range []struct{ file, line string }{
		{"a.json", `"client_secret": "` + value + `",`},
		{"a.py", `client_secret = "` + value + `"`},
		{"a.ini", "client_secret=" + value},
		{"a.rb", ":password => '" + value + "'"},
		{"a.go", `secret := "` + value + `"`},
		{"a.py", `password = b"` + value + `"`},
		{"a.py", `password="` + randomText(r, base62, 20) + `"`},
		{"a.env.txt", "SECRET_KEY_BASE=" + key64},
		{"a.yaml", "encryption_key: " + key64[:32]},
		{"a.py", `storage_key = "` + azure + `"`},
		{"a.sh", `curl -H "Authorization: Bearer ` + value + `"`},
		{"a.py", "AWS_SECRET_ACCESS_KEY = '" + fakeAWSSecret + "'"},
		{"a.json", `"SecretAccessKey": "` + fakeAWSSecret + `"`},
		{"a.py", "# test password = '" + value + "'"},
		{"a.sh", `curl -H "X-Auth-Key: ` + randomText(r, hexes, 37) + `"`},
		{"a.md", "Sunucu anahtarı: " + randomText(r, base62, 40)},
		{"a.md", "- **Yönetici şifresi** = " + randomText(r, base62, 28)},
		{"a.md", "PANEL ŞİFRESİ: " + randomText(r, base62, 28)},
		{"a.md", "Veritabanı parolası: `" + randomText(r, base62, 40) + "`"},
		{"a.yaml", "x: " + randomText(r, base62, 40)},
	} {
		hit := scanText(t, tc.file, tc.line+"\n")
		if hit == nil {
			t.Errorf("missed: %s", tc.line)
		} else if s := hit.String(); strings.Contains(s, value[4:18]) || !strings.Contains(s, "line 1") {
			t.Errorf("report: %s", s)
		}
	}
}

func TestSecretsUnderOtherNames(t *testing.T) {
	r := rand.New(rand.NewSource(12))
	for file, text := range map[string]string{
		"secrets.json":  `{"secretText": "Kedi` + `Mama2026"}`,
		"secrets.yaml":  "password_profile: Kedi" + "Mama2026",
		"a/secret.yaml": "calendar_secret_url: https://calendar.acme.internal/ical/private-" + randomText(r, hexes, 32) + "/basic.ics",
		"b/secret.yaml": "webhook_secret: https://n8n.acme.internal/webhook/6f1c2b9a-52d1-4f0e-9c11-0f3f5a7b9d21",
		"c/secret.yaml": "sas_token: https://acct.acme.internal/c?sv=2026&sig=" + randomText(r, base62, 40),
		"d/secret.yaml": "token_url:\ntoken: Kedi" + "Mama2026",
		"e/secret.yaml": "grafana_password:\n  password: Kedi" + "Mama2026",
		"f/secret.yaml": "password_file:\npassword: Kedi" + "Mama2026",
		"g/secret.yaml": "password:\n  Kedi" + "Mama2026",
		"h/secret.json": "{\"password\":\n\"Kedi" + "Mama2026\"}",
		"secrets.toml":  "password_plaintext = \"Kedi" + "Mama2026\"",
	} {
		if scanText(t, file, text+"\n") == nil {
			t.Errorf("missed: %s in %s", text[:14], file)
		}
	}
}

func TestSecretsFiles(t *testing.T) {
	for file, line := range map[string]string{
		".streamlit/secrets.toml": `db_password = "%"`, "secrets.json": `{"db": {"password": "%"}}`, "k8s/secret.yaml": "  password: %",
	} {
		if scanText(t, file, strings.Replace(line, "%", "Kedi"+"Mama2026", 1)+"\n") == nil {
			t.Errorf("%s: missed", file)
		}
		if hit := scanText(t, file, strings.Replace(line, "%", "changeme", 1)+"\n"); hit != nil {
			t.Errorf("%s with a placeholder: %s", file, hit)
		}
	}
}

func TestOrdinaryTextIsNotASecret(t *testing.T) {
	r := rand.New(rand.NewSource(3))
	sha := randomText(r, hexes, 40)
	random := randomText(r, base62, 40)
	for _, tc := range []struct{ file, line string }{
		// placeholders
		{"a.md", "aws_access_key_id = AK" + "IAIOSFODNN7EXAMPLE"},
		{"a.py", "aws_secret_access_key = 'wJalrXUtnFEMI/K7MDENG/" + "bPxRfiCYEXAMPLEKEY'"},
		{"a.md", `WEBHOOK_SECRET="your-webhook-secret-here"`},
		{"a.env.example.txt", "API_KEY=your_api_key_1234567890abcd"},
		{"a.md", "token: gh" + "p_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"},
		{"a.md", "token: gh" + "p_" + strings.Repeat("0", 36)},
		{"a.yml", "github_token: <your-personal-access-token-2026>"},
		{"a.yml", "password: ${DB_PASSWORD_FROM_VAULT_V2}"},
		{"a.yml", "token: ${{ secrets.MY_LONG_TOKEN_NAME_V2_X }}"},
		{"a.md", "postgres" + "://user:password@db.example.com/x"},
		{"a.md", "postgres" + "://postgres:postgres@db:5432/x"},
		{"a.md", "https" + "://user:" + random[:12] + "@localhost:8080/"},
		{"a.md", "ssh://git@github.com:22/x and http://a.b/c:d@e"},
		{"a.md", "xo" + "xb-your-token-here-for-slack"},
		// names, not values
		{"a.js", "secret: getSecretFromVaultProvider,"},
		{"a.yaml", "password: vault-kv-production-database"},
		{"a.yaml", "secretName: my-app-production-tls-2026-cert"},
		{"a.md", "password: ask-Jane-for-the-new-one-2026"},
		{"a.ts", "import {ChangePasswordRequestV2Dto,UserProfileResponse3Dto,CreateSessionRequestV2Dto} from './dto'"},
		{"a.py", "password = os.environ['DB_PASSWORD_2']"},
		{"a.py", "private_key=args.encryption_key_sha256_v2"},
		{"a.ts", "const token = createAccessTokenV2ForUser1(user)"},
		{"a.css", ".sk-fading-circle-loader-with-12-dots-and-more {}"},
		{"a.h", "#include <x>\n int NID_sha256WithRSAEncryption_v2 = 1;"},
		{"a.py", "def sign(private_key: ed25519.Ed25519PrivateKey, data: bytes):"},
		{"a.ts", "password: FormControl<string|null>;#x9!Aa2"},
		{"a.md", "password: must have 8+ characters, A-Z, 0-9 and !#$%"},
		{"a.py", `password_regex = r"^(?=.*[A-Z])(?=.*\d)(?=.*[!@#$%])[A-Za-z\d!@#$%]{8,}$"`},
		{"a.py", `password = "P@ssw0rd!P@ssw0rd!2026"`},
		{"a.yml", `password: "Test1234!Test1234!"`},
		{"a.sh", `psql "postgres` + `://app:$DB_PASSWORD@db.internal.net/x"`},
		{"a.md", "| Şifre | 1Password'de, ekip kasasında (2026-01-02) |"},
		{"a.md", "Anahtar kelimeler: senkronizasyon-2026-planı-için-notlar-v2"},
		// public data
		{".sops.yaml", "      - age: age1" + strings.ToLower(randomText(r, base62, 58))},
		{"a.conf", "PublicKey = " + random + "abc="},
		{"a.md", "WireGuard public key: " + random + "abc="},
		{"a.html", `<meta name="google-site-verification" content="` + random + `xYz">`},
		{"a.js", `posthog.init("ph` + `c_` + random + `", {})`},
		{"a.js", `const stripe = Stripe("pk` + `_live_` + random + `")`},
		{"a.md", "Publishable key: sb_publish" + "able_" + random},
		{"a.md", "Deploy key: SHA256:" + random + "abc"},
		{"a.yaml", "    password: Ag" + "B" + randomText(r, base62, 600)},
		{"ci.yml", "      - uses: some-owner/some-action@" + sha + " # v4"},
		{"ci.yml", "      uses: step-security/harden-runner@" + sha},
		{"known_hosts", "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA" + random},
		{"keys.txt", "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ" + random},
		{"a.py", `ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"`},
		{"a.js", `const chars = "useandom-26T198340PX75pxJACKVERYMINDBUSHWOLF_GQZbfghjklqvwyzrict"`},
		{"ja.json", `{"hint": "パスワードを忘れた場合はこちらから再設定してください2026年版"}`},
		{"tr.json", `{"hint": "ŞifreÇokUzunVeGüvenliDeğilMi2026ÖğrenmekİçinTıkla"}`},
		{"a.csv", "np.float32,0x3f800000,-1.2345678901234567e-08,0x4e3a2b1c"},
		{"go.sum", "example.org/x v1.0.0 h1:" + random + "XyZ="},
		{"a.go", `sum = "h1:` + random + `XyZ="`},
		{"a.html", `<img src="data:image/png;base64,iVBOR` + random + `">`},
		{"a.json", `{"commit_id": "` + sha + `", "id": "c82c1970-4ff7-461a-80d0-e958b320a7ec"}`},
		{"a.txt", "secret_hash = " + sha},
		{"a.md", "The token cache lives in ~/.cache/tool/tokens-v2/session.json"},
		{"a_test.go", `id := "` + random + `"`},
		{"a.js", "// " + random},
	} {
		if hit := scanText(t, tc.file, tc.line+"\n"); hit != nil {
			t.Errorf("%s %q: %s", tc.file, tc.line, hit)
		}
	}
}

func TestSecretsInOtherEncodings(t *testing.T) {
	text := "first line\nk = " + fakeGitHubToken + "\n"
	encode := func(big, bom bool) string {
		units := utf16.Encode([]rune(text))
		if bom {
			units = append([]uint16{0xFEFF}, units...)
		}
		var b bytes.Buffer
		for _, u := range units {
			if big {
				b.Write([]byte{byte(u >> 8), byte(u)})
			} else {
				b.Write([]byte{byte(u), byte(u >> 8)})
			}
		}
		return b.String()
	}
	for name, content := range map[string]string{
		"UTF-16LE": encode(false, true), "UTF-16BE": encode(true, true),
		"UTF-16LE without BOM": encode(false, false), "UTF-16BE without BOM": encode(true, false),
		"NUL behind the first block": strings.Repeat("x\n", 6000) + "\x00" + text,
		"ASCII behind UTF-16":        encode(false, true) + "" + text,
		"UTF-16 inside a binary":     "\x7fELF" + strings.Repeat("\x00\x01\x02\x03", 4000) + encode(false, false),
	} {
		hit := scanText(t, "a.txt", content)
		if hit == nil {
			t.Errorf("%s: missed", name)
		} else if strings.HasPrefix(name, "UTF-16LE") && hit.line != 2 {
			t.Errorf("%s: line %d", name, hit.line)
		}
	}
}

func TestScanContentReportsReadErrors(t *testing.T) {
	if _, err := contentVerdict("a.txt", iotest.TimeoutReader(strings.NewReader(strings.Repeat("abc\n", 1<<20)))); err == nil {
		t.Error("a read error was taken for the end of the file")
	}
	// Readers that return little at a time give the same result.
	hit, err := contentVerdict("a.txt", iotest.OneByteReader(strings.NewReader("a\nb "+fakeGitHubToken)))
	if err != nil || hit == nil || hit.line != 2 {
		t.Errorf("hit %v, err %v", hit, err)
	}
}

func TestEntropyAcrossWindows(t *testing.T) {
	value := randomText(rand.New(rand.NewSource(4)), base62, 40)
	line := "id = \"" + value + "\"\n"
	for _, lines := range []int{0, 1, 70_000, 140_000, 300_000} {
		hit := scanText(t, "a.py", strings.Repeat("x = 1  \n", lines)+line)
		if hit == nil || hit.line != lines+1 {
			t.Errorf("after %d lines: %v", lines, hit)
		}
	}
	if hit := scanText(t, "a.py", "x = '"+strings.Repeat("a", 3<<20)+"'\n"+line); hit == nil || hit.line != 2 {
		t.Errorf("after a 3 MB line: %v", hit)
	}
}

func TestSensitiveFileNames(t *testing.T) {
	for name, want := range map[string]bool{
		".env": true, "a/b/.env": true, ".ENV": true, ".env.local": true, ".env.production": true, ".envrc": true, "K.PEM": true,
		"id_rsa": true, "Id_Ed25519_work": true, "work_id_rsa": true, "azureProfile.json": true, "service-account.json": true,
		"service_account_prod.json": true, "serviceAccountKey.json": true, "client_secret_1.json": true, ".git-credentials": true, ".my.cnf": true,
		"x.ppk": true, ".aws/credentials": true, "home/.aws/credentials": true, "syncalibur.env": true, "kubeconfig": true, "x.tfstate.backup": true,

		".env.example": false, "app.environment.ts": false, "src/.environment/a.ts": false, "kubeconfig notes.md": false, "oauth.json": false,
		"id_rsa.pub": false, "credentials": false, "keyboard.md": false, "monkey.png": false, "terraform.tf": false, "my_id_rsa_notes.md": false,
	} {
		if got := sensitiveNamePattern(name) != ""; got != want {
			t.Errorf("%s: %v, want %v", name, got, want)
		}
	}
	for _, tc := range []struct {
		name, content string
		want          bool
	}{
		{"locales/en/auth.json", `{"password": "Password", "a": "b"}`, false},
		{"locales/en/auth.json", `{"token_expired": "Your session has expired, please sign in"}`, false},
		{"auth.json", `{"tokens": {"refresh_token": "` + strings.Repeat("ab1-", 8) + `"}}`, true},
		{".docker/config.json", `{"auths": {"ghcr.io": {"auth": "` + base64.StdEncoding.EncodeToString([]byte("bob:hunter2")) + `"}}}`, true},
		{".docker/config.json", `{"credsStore": "osxkeychain"}`, false},
		{"wp-config.php", `<?php define( 'DB_PASSWORD', 'hunter2' );`, true},
		{"wp-config.php", `<?php define( 'DB_PASSWORD', 'password_here' );`, false},
		{"k8s/secrets.yaml", "stringData:\n  db_password: hunter2\n", true},
		{"k8s/secrets.yaml", "stringData:\n  db_password: ENC[AES256_GCM,data:x]\n  api_key: ${API_KEY}\n  token: !vault |\n", false},
		{"talk.key", "PK\x03\x04keynote", false},
		{"server.key", "anything", true},
	} {
		if got := scanText(t, tc.name, tc.content) != nil; got != tc.want {
			t.Errorf("%s %q: %v, want %v", tc.name, tc.content, got, tc.want)
		}
	}
}

func TestPreflightSymlinksAndUnreadableFiles(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("needs symlinks and file modes")
	}
	r := newTestRepo(t)
	outside := filepath.Join(t.TempDir(), "secret.txt")
	if err := os.WriteFile(outside, []byte(fakeGitHubToken), 0644); err != nil {
		t.Fatal(err)
	}
	r.write(".gitignore", ".env\n")
	r.write(".env", "K="+fakeGitHubToken+"\n")
	r.write("..notes.md", "x\n")
	r.write("...hm/..a.md", "x\n")
	for name, target := range map[string]string{
		"broken": "nowhere", "outside": outside, "to-env": ".env", "dir": filepath.Dir(outside), "leak": "x/" + fakeGitHubToken,
	} {
		if err := os.Symlink(target, filepath.Join(r.dir, name)); err != nil {
			t.Fatal(err)
		}
	}
	wantNames(t, "working tree", r.preflight().quarantined, "leak")
	r.git("add", "-A")
	wantNames(t, "index", r.preflight("--staged-only").quarantined, "leak")

	if os.Getuid() == 0 {
		return // root reads everything
	}
	r.write("locked.txt", "x\n")
	if err := os.Chmod(filepath.Join(r.dir, "locked.txt"), 0); err != nil {
		t.Fatal(err)
	}
	wantNames(t, "unreadable", r.preflight().quarantined, "leak", "locked.txt")
}

func TestPreflightDevOpsExitCode(t *testing.T) {
	r := newTestRepo(t)
	t.Setenv("SYNCALIBUR_MODE", "devops")
	r.write("cm.yaml", "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\ndata:\n  db_password: hunter2hunter2\n")
	r.git("add", "-A")
	r.write("cm.yaml", "a: 1\n")
	res := r.preflight("--staged-only")
	if res.code != exitDevOpsError || !strings.Contains(res.out, "CONFIGMAP_PLAINTEXT_SECRET") {
		t.Errorf("index: code %d\n%s", res.code, res.out)
	}
	if res = r.preflight(); res.code != exitClean {
		t.Errorf("working tree: code %d\n%s", res.code, res.out)
	}
	if res = r.preflight("--staged-only", "--secrets-only"); res.code != exitClean {
		t.Errorf("--secrets-only: code %d\n%s", res.code, res.out)
	}
	r.write("Dockerfile", "FROM alpine\nCMD [\"sh\"]\n")
	if res = r.preflight(); res.code != exitClean || !strings.Contains(res.out, "DOCKER_UNPINNED_BASE") {
		t.Errorf("warnings only: code %d\n%s", res.code, res.out)
	}
}

func TestScanTimeOfRepeatedKeyword(t *testing.T) {
	for _, text := range []string{strings.Repeat("key", 200_000), strings.Repeat("eyJ", 900_000), strings.Repeat("eyJ ", 700_000), strings.Repeat("password", 200_000)} {
		start := time.Now()
		if _, err := scanContent("a.txt", strings.NewReader(text)); err != nil {
			t.Fatal(err)
		}
		if d := time.Since(start); d > 10*time.Second {
			t.Errorf("%s…: took %s", text[:8], d)
		}
	}
}
