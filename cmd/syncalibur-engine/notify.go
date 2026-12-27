package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"runtime"
	"strings"
	"time"
	"unicode/utf16"
)

// ==============================================================================
// 6. Telegram Bot & Multi-Channel Webhook Dispatcher
// ==============================================================================

var telegramAPI = "https://api.telegram.org"

var redactions = []struct {
	re   *regexp.Regexp
	with string
}{
	{regexp.MustCompile(`(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)`), "***"},
	{regexp.MustCompile(`(?i)\b(ssh://[^/\s:@]+:)[^/\s]+@`), "${1}***@"}, // ssh://git@host is harmless
	{regexp.MustCompile(`(?i)\b((?:https?|ftps?|wss?|git|postgres(?:ql)?|mysql|mongodb(?:\+srv)?|rediss?|amqps?)://)[^/\s]+@`), "${1}***@"},
	{regexp.MustCompile(`(?i)(authorization["']?\s*[:=]\s*)["']?(?:(?:bearer|basic|token|digest)\s+)?[^\s"']+`), "${1}***"},
	{regexp.MustCompile(`(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{8,}`), "${1}***"},
	{regexp.MustCompile(`(?i)([\w-]*(?:passw(?:or)?d|passphrase|secret|token|api[_-]?key)[\w-]*["']?\s*[:=]\s*["']?)[^\s"',;&]{4,}`), "${1}***"},
	{regexp.MustCompile(`(?i)(hooks\.slack\.com/services/|discord(?:app)?\.com/api/webhooks/|api\.telegram\.org/bot)[^\s"']+`), "${1}***"},
	{regexp.MustCompile(`\b(?:A[KS]IA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|gl[a-z]{2,6}-[A-Za-z0-9_.-]{20,}|` +
		`xox[a-z]-[A-Za-z0-9-]{10,}|(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}|sk-[A-Za-z0-9_-]{20,}|AIza[A-Za-z0-9_-]{30,}|` +
		`npm_[A-Za-z0-9]{30,}|(?:bot)?[0-9]{8,}:[A-Za-z0-9_-]{30,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]*)`), "***"},
}

// redactSecrets masks credentials in anything that leaves the machine. It runs before texts are shortened: half a
// token no longer looks like one.
func redactSecrets(s string) string {
	for _, r := range redactions {
		s = r.re.ReplaceAllString(s, r.with)
	}
	for _, sig := range signatures {
		s = sig.re.ReplaceAllString(s, "***")
	}
	return s
}

// escapeWithin escapes s and keeps the result within max UTF-16 units (how the chat APIs count), never cutting an
// escaped character in half.
func escapeWithin(s string, max int, escape func(string) string) string {
	if len(utf16.Encode([]rune(escape(s)))) <= max {
		return escape(s)
	}
	var b strings.Builder
	used := 0
	for _, r := range s {
		e := escape(string(r))
		n := len(utf16.Encode([]rune(e)))
		if used+n > max-1 {
			break
		}
		b.WriteString(e)
		used += n
	}
	return b.String() + "…"
}

func plainText(s string) string { return s }

// escapeMarkup covers Slack's mrkdwn and Telegram's HTML, which use the same three entities.
var escapeMarkup = strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace

// breakBackticks keeps text inside a code block from closing it.
func breakBackticks(s string) string { return strings.ReplaceAll(s, "`", "ˋ") }

type notification struct {
	Event, Repo, Branch, Host, Title, Message, Details string
	At                                                 time.Time
}

func newNotification(event, repo, branch, title, message, details string) notification {
	host, _ := os.Hostname()
	user := os.Getenv("USER")
	if user == "" {
		user = "user"
	}
	return notification{
		Event: event, Repo: redactSecrets(repo), Branch: redactSecrets(branch),
		Host:  fmt.Sprintf("%s@%s (%s/%s)", user, host, runtime.GOOS, runtime.GOARCH),
		Title: redactSecrets(title), Message: redactSecrets(message), Details: strings.TrimSpace(redactSecrets(details)),
		At: time.Now(),
	}
}

// telegramText stays below the API's 4096 characters: a longer message is refused as a whole.
func (n notification) telegramText() string {
	badge := iconDiamond
	switch n.Event {
	case "failure":
		badge = iconCross
	case "recovery", "success":
		badge = iconCheck
	case "test", "summary":
		badge = iconSparkle
	}
	esc := func(s string, max int) string { return escapeWithin(s, max, escapeMarkup) }
	var b strings.Builder
	fmt.Fprintf(&b, "<b>%s %s</b>\n", badge, esc(n.Title, 300))
	fmt.Fprintf(&b, "<blockquote>%s</blockquote>\n", esc(n.Message, 1500))
	fmt.Fprintf(&b, "<b>Repository:</b> <code>%s</code>\n", esc(n.Repo, 200))
	fmt.Fprintf(&b, "<b>Branch:</b> <code>%s</code>\n", esc(n.Branch, 200))
	fmt.Fprintf(&b, "<b>Host:</b> <code>%s</code>\n", esc(n.Host, 200))
	fmt.Fprintf(&b, "<b>Time:</b> <code>%s</code>\n", n.At.Format("2006-01-02 15:04:05 MST"))
	if n.Details != "" {
		fmt.Fprintf(&b, "\n<pre><b>Telemetry:</b>\n%s</pre>", esc(n.Details, 1000))
	}
	return b.String()
}

func (n notification) telegramPayload(chatID string) map[string]any {
	p := map[string]any{"text": n.telegramText(), "parse_mode": "HTML", "disable_web_page_preview": true}
	if chatID != "" {
		p["chat_id"] = chatID
	}
	return p
}

// discordPayload: title 256, description 4096, field value 1024, 6000 characters in total.
func (n notification) discordPayload() map[string]any {
	color := 16494372
	switch n.Event {
	case "failure":
		color = 16259441
	case "recovery", "success":
		color = 3461465
	case "summary", "test":
		color = 3718584
	}
	code := func(s string) string { return "`" + escapeWithin(s, 200, breakBackticks) + "`" }
	fields := []map[string]any{
		{"name": "Repository", "value": code(n.Repo), "inline": true},
		{"name": "Branch", "value": code(n.Branch), "inline": true},
		{"name": "Host", "value": code(n.Host), "inline": true},
	}
	if n.Details != "" {
		fields = append(fields, map[string]any{"name": "Telemetry", "value": "```text\n" + escapeWithin(n.Details, 1000, breakBackticks) + "\n```", "inline": false})
	}
	return map[string]any{
		"username":         "Syncalibur Daemon",
		"avatar_url":       "https://raw.githubusercontent.com/YusufKaya00/Syncalibur/main/assets/syncalibur-logo.png",
		"allowed_mentions": map[string]any{"parse": []string{}},
		"embeds": []map[string]any{{
			"title":       escapeWithin(n.Title, 250, plainText),
			"description": escapeWithin(n.Message, 3000, plainText),
			"color":       color,
			"fields":      fields,
			"footer":      map[string]string{"text": "Syncalibur Autonomous Git Daemon (Go Engine)"},
			"timestamp":   n.At.UTC().Format(time.RFC3339),
		}},
	}
}

func (n notification) slackPayload() map[string]any {
	color := "#fbbf24"
	switch n.Event {
	case "failure":
		color = "#f87171"
	case "recovery", "success":
		color = "#34d399"
	case "summary", "test":
		color = "#38bdf8"
	}
	esc := func(s string, max int) string { return escapeWithin(s, max, escapeMarkup) }
	code := func(s string) string { return "`" + esc(breakBackticks(s), 200) + "`" }
	text := fmt.Sprintf("%s\n*Repo:* %s (%s) • *Host:* %s", esc(n.Message, 1500), code(n.Repo), esc(n.Branch, 200), code(n.Host))
	if n.Details != "" {
		text += "\n```" + esc(breakBackticks(n.Details), 1000) + "```"
	}
	return map[string]any{
		"text":        "*" + esc(n.Title, 300) + "*",
		"attachments": []map[string]any{{"color": color, "text": text}},
	}
}

func (n notification) genericPayload() map[string]any {
	return map[string]any{
		"service": "syncalibur", "event": n.Event, "timestamp": n.At.UTC().Format(time.RFC3339),
		"repository": n.Repo, "branch": n.Branch, "host": n.Host,
		"title": n.Title, "message": n.Message, "details": n.Details,
	}
}

// Follows only what a reverse proxy does with a POST: the same host, or from http to https. The answer to a 302 or 303
// would be a page to look at; the message has been taken by then.
var webhookHTTPClient = &http.Client{
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		from, code := via[len(via)-1].URL, req.Response.StatusCode
		sameHost := req.URL.Scheme == from.Scheme && req.URL.Host == from.Host
		toHTTPS := from.Scheme == "http" && req.URL.Scheme == "https" && from.Port() == "" && req.URL.Port() == "" && req.URL.Hostname() == from.Hostname()
		if (code == http.StatusTemporaryRedirect || code == http.StatusPermanentRedirect) && len(via) < 5 && (sameHost || toHTTPS) {
			return nil
		}
		return http.ErrUseLastResponse
	},
}

// postJSON never puts the address into an error: webhook and bot URLs contain the credential.
func postJSON(service, address string, payload any) error {
	u, err := url.Parse(address)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return fmt.Errorf("%s: invalid webhook URL", service)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	withoutURL := func(err error) error {
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return fmt.Errorf("%s: %s", service, redactSecrets(err.Error()))
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, address, bytes.NewReader(body))
	if err != nil {
		return withoutURL(err)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := webhookHTTPClient.Do(req)
	if err != nil {
		return withoutURL(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 && resp.StatusCode != http.StatusFound && resp.StatusCode != http.StatusSeeOther {
		if to, err := resp.Location(); err == nil {
			return fmt.Errorf("%s answered HTTP %d: it has moved to another address, on %s", service, resp.StatusCode, displayPath(to.Host))
		}
		answer, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("%s answered HTTP %d: %s", service, resp.StatusCode, redactSecrets(strings.TrimSpace(string(answer))))
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	return nil
}

func (n notification) sendTelegram(botToken, chatID string) error {
	cleanToken := strings.TrimPrefix(strings.TrimSpace(botToken), "bot")
	if cleanToken == "" || strings.ContainsAny(cleanToken, "/?# \t\r\n") {
		return errors.New("telegram: invalid bot token")
	}
	return postJSON("telegram", telegramAPI+"/bot"+cleanToken+"/sendMessage", n.telegramPayload(chatID))
}

func sendTelegramMessage(botToken, chatID, eventType, repoName, branchName, title, message, details string) error {
	return newNotification(eventType, repoName, branchName, title, message, details).sendTelegram(botToken, chatID)
}

func webhookProvider(u *url.URL) string {
	if u == nil {
		return "generic"
	}
	host := strings.ToLower(u.Hostname())
	p := strings.ToLower(u.Path)
	switch {
	case (strings.HasSuffix("."+host, ".discord.com") || strings.HasSuffix("."+host, ".discordapp.com")) && strings.HasPrefix(p, "/api/webhooks/"):
		return "discord"
	case host == "hooks.slack.com" && strings.HasPrefix(p, "/services/"):
		return "slack"
	case host == "api.telegram.org" && strings.HasPrefix(p, "/bot"):
		return "telegram"
	case host == "127.0.0.1" || host == "localhost" || host == "::1":
		switch {
		case strings.HasPrefix(p, "/discord.com/api/webhooks/"), strings.HasPrefix(p, "/discordapp.com/api/webhooks/"):
			return "discord"
		case strings.HasPrefix(p, "/hooks.slack.com/services/"):
			return "slack"
		case strings.HasPrefix(p, "/api.telegram.org/bot"):
			return "telegram"
		}
	}
	return "generic"
}

// sendWebhook reports a failure of either channel; one broken channel doesn't keep the other from being tried.
func sendWebhook(webhookURL, eventType, repoName, branchName, title, message, details string) error {
	n := newNotification(eventType, repoName, branchName, title, message, details)
	webhookURL = strings.TrimSpace(webhookURL)
	parsedURL, _ := url.Parse(webhookURL)
	provider := webhookProvider(parsedURL)
	isTelegram := provider == "telegram"

	var telegramErr error
	token := strings.TrimSpace(os.Getenv("SYNCALIBUR_TELEGRAM_BOT_TOKEN"))
	chat := strings.TrimSpace(os.Getenv("SYNCALIBUR_TELEGRAM_CHAT_ID"))
	if token != "" && chat != "" && !isTelegram {
		telegramErr = n.sendTelegram(token, chat)
	}
	if webhookURL == "" {
		return telegramErr
	}

	var payload map[string]any
	switch provider {
	case "discord":
		payload = n.discordPayload()
	case "slack":
		payload = n.slackPayload()
	case "telegram":
		if parsedURL != nil && parsedURL.Query().Get("chat_id") != "" {
			chat = parsedURL.Query().Get("chat_id")
		}
		payload = n.telegramPayload(chat)
	default:
		payload = n.genericPayload()
	}
	return errors.Join(telegramErr, postJSON("webhook", webhookURL, payload))
}
