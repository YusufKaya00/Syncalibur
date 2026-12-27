package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"unicode/utf16"
)

// Built at run time so that no scanner mistakes this file for a leak.
func alertTokens() []string {
	x := strings.Repeat("Ab3dE6gH9j", 4)
	return []string{
		"gh" + "p_" + x[:36], "gh" + "o_" + x[:36], "gh" + "s_" + x[:36], "github" + "_pat_" + x[:22] + "_" + x, "gl" + "pat-" + x[:20],
		"AK" + "IA" + strings.ToUpper(x[:16]), "xo" + "xb-" + "1234567890-" + x[:12], "sk" + "_live_" + x[:24], "s" + "k-" + x,
		"123456789:" + x[:35],
	}
}

func TestNotificationsCarryNoSecrets(t *testing.T) {
	var secrets, lines []string
	for _, tok := range alertTokens() {
		secrets = append(secrets, tok)
		lines = append(lines, "remote said "+tok+" is invalid")
	}
	pw := "hunter2" + "hunter2"
	secrets = append(secrets, pw)
	lines = append(lines,
		"https://user:"+pw+"@example.com/r.git", "ssh://user:"+pw+"@example.com/r.git", "https://"+pw+"@example.com/r.git",
		"Authorization: Basic "+pw, "authorization: bearer "+pw, "password="+pw, `{"api_key": "`+pw+`"}`, "DB_PASSWORD: "+pw,
		"-----BEGIN RSA PRIVATE "+"KEY-----\n"+pw+"\n-----END RSA PRIVATE "+"KEY-----",
		"https://hooks.slack.com/services/T0/B0/"+pw)

	var got string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		got = string(b)
	}))
	defer srv.Close()
	for _, path := range []string{"/generic", "/discord.com/api/webhooks/1/x", "/hooks.slack.com/services/x", "/api.telegram.org/bot1/sendMessage"} {
		// Each field alone, so that a limit can't hide a leak
		for _, line := range lines {
			for field := 0; field < 3; field++ {
				args := []string{"title", "message", "details"}
				args[field] = line
				if err := sendWebhook(srv.URL+path, "failure", "repo", "main", args[0], args[1], args[2]); err != nil {
					t.Fatal(err)
				}
				for _, s := range secrets {
					if strings.Contains(got, s) {
						t.Errorf("%s field %d leaks %q: %s", path, field, s, got)
					}
				}
			}
		}
	}
	if clean := redactSecrets("fatal: Could not read from remote repository ssh://git@github.com/me/r.git (main)"); !strings.Contains(clean, "ssh://git@github.com/me/r.git") {
		t.Errorf("harmless text changed: %s", clean)
	}
}

func TestNotificationsFitAPILimits(t *testing.T) {
	long := strings.Repeat("<&>`🚀 ", 2000)
	n := newNotification("failure", long, long, long, long, long)
	units := func(s string) int { return len(utf16.Encode([]rune(s))) }

	if got := units(n.telegramText()); got > 4096 {
		t.Errorf("telegram text has %d characters", got)
	}
	if text := n.telegramText(); strings.Count(text, "&") != strings.Count(text, "&amp;")+strings.Count(text, "&lt;")+strings.Count(text, "&gt;") {
		t.Error("an HTML entity was cut in half")
	}

	var d struct {
		Embeds []struct {
			Title, Description string
			Fields             []struct{ Name, Value string }
			Footer             struct{ Text string }
		}
	}
	b, _ := json.Marshal(n.discordPayload())
	if err := json.Unmarshal(b, &d); err != nil {
		t.Fatal(err)
	}
	e := d.Embeds[0]
	total := units(e.Title) + units(e.Description) + units(e.Footer.Text)
	for _, f := range e.Fields {
		total += units(f.Name) + units(f.Value)
		if units(f.Value) > 1024 {
			t.Errorf("discord field %s has %d characters", f.Name, units(f.Value))
		}
		if f.Name == "Telemetry" && strings.Count(f.Value, "```") != 2 {
			t.Errorf("details close the code block: %q", f.Value)
		}
	}
	if units(e.Title) > 256 || units(e.Description) > 4096 || total > 6000 {
		t.Errorf("discord: title %d, description %d, total %d", units(e.Title), units(e.Description), total)
	}
}

func TestSlackMentionsAreEscaped(t *testing.T) {
	n := newNotification("failure", "r", "main", "<!channel>", "<!channel>", "<!channel>")
	b, _ := json.Marshal(n.slackPayload())
	var p struct {
		Text        string
		Attachments []struct{ Text string }
	}
	_ = json.Unmarshal(b, &p)
	if strings.Contains(p.Text+p.Attachments[0].Text, "<!channel>") {
		t.Errorf("a repository can ping the whole channel: %s", b)
	}
}

func TestNotifyErrorsHideTheAddress(t *testing.T) {
	old := telegramAPI
	defer func() { telegramAPI = old }()
	token := "123456789:" + strings.Repeat("Zz9", 12)
	refuse := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.Error(w, "bad "+r.URL.Path, 400) }))
	defer refuse.Close()
	for _, api := range []string{"http://127.0.0.1:1", refuse.URL, "http://bad host"} {
		telegramAPI = api
		err := sendTelegramMessage(token, "1", "test", "r", "main", "t", "m", "")
		if err == nil || strings.Contains(err.Error(), token) || strings.Contains(err.Error(), token[10:]) {
			t.Errorf("%s: %v", api, err)
		}
	}
	if err := sendWebhook("http://127.0.0.1:1/very-private-path", "test", "r", "main", "t", "m", ""); err == nil || strings.Contains(err.Error(), "very-private") {
		t.Errorf("webhook error: %v", err)
	}
}

func TestWebhookHosts(t *testing.T) {
	for address, want := range map[string]string{
		"https://discord.com/api/webhooks/1/x":        "discord",
		"https://ptb.discord.com/api/webhooks/1/x":    "discord",
		"https://canary.discord.com/api/webhooks/1/x": "discord",
		"https://discordapp.com/api/webhooks/1/x":     "discord",
		"https://notdiscord.com/api/webhooks/1/x":     "generic",
		"https://discord.com.example/api/webhooks/1":  "generic",
		"https://hooks.slack.com/services/x":          "slack",
	} {
		u, err := url.Parse(address)
		if err != nil {
			t.Fatal(err)
		}
		if got := webhookProvider(u); got != want {
			t.Errorf("%s: %s, want %s", address, got, want)
		}
	}
}

func TestWebhookRedirects(t *testing.T) {
	var delivered string
	mux := http.NewServeMux()
	mux.HandleFunc("/new", func(_ http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		delivered = r.Method + " " + string(b)
	})
	for path, code := range map[string]int{"/307": 307, "/308": 308, "/301": 301, "/302": 302, "/303": 303} {
		mux.HandleFunc(path, func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, "/new", code) })
	}
	srv := httptest.NewServer(mux)
	defer srv.Close()
	for path, want := range map[string]string{"/307": `POST {"k":"v"}`, "/308": `POST {"k":"v"}`, "/302": "", "/303": ""} {
		delivered = ""
		if err := postJSON("webhook", srv.URL+path, map[string]string{"k": "v"}); err != nil || delivered != want {
			t.Errorf("%s: %v, delivered %q, want %q", path, err, delivered, want)
		}
	}
	if err := postJSON("webhook", srv.URL+"/301", map[string]string{"k": "v"}); err == nil || !strings.Contains(err.Error(), "moved") {
		t.Errorf("/301: %v", err)
	}
}
