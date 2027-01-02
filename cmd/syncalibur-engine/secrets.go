package main

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"math"
	"path"
	"path/filepath"
	"regexp"
	"strings"
)

// ==============================================================================
// Secret Shield: token signatures, credential assignments and an entropy heuristic
// ==============================================================================
//
// Signatures and credential assignments run on every byte of every file. Only the entropy heuristic,
// which guesses, may skip lines or files.

type secretHit struct {
	kind  string
	line  int
	token string
}

// String never contains the secret, only enough to find it.
func (h secretHit) String() string {
	s := h.kind
	if h.line > 0 {
		s += fmt.Sprintf(", line %d", h.line)
	}
	if h.token != "" {
		s += ", " + maskToken(h.token)
	}
	return s
}

var publicTokenPrefix = regexp.MustCompile(`^(?:gh[pousr]_|github_pat_|gl[a-z]{2,5}-|sk-ant-|sk-|[sr]k_(?:live|test)_|xox[a-z]-|xapp-|AKIA|ASIA|AIza|GOCSPX-|npm_|pypi-|hf_|SG\.|eyJ|shp[a-z]{2}_|whsec_|hvs\.)`)

func maskToken(tok string) string {
	prefix := publicTokenPrefix.FindString(tok)
	if len(tok)-len(prefix) < 12 {
		return prefix + "…"
	}
	return prefix + "…" + tok[len(tok)-2:]
}

const (
	scanWindow     = 1 << 20
	scanOverlap    = 8 << 10 // longest signature plus its context
	entropyMaxLine = 64 << 10
)

type signature struct {
	kind          string
	literals      []string // one of these must occur; found first because that is much cheaper than the regex
	foldCase      bool     // literals are lower case and compared with the lower-cased text
	loose         bool     // foldCase, but the value may hold any character
	before, after int      // bytes around the literal that the regex gets to see
	re            *regexp.Regexp
	accept        func(text []byte, m []int) bool // m as in FindSubmatchIndex
}

// Group 1, if there is one, is the secret itself.
var signatures = []signature{
	{kind: "GitHub token", literals: []string{"ghp_", "gho_", "ghu_", "ghs_", "ghr_"}, after: 300,
		re: regexp.MustCompile(`gh[pousr]_[A-Za-z0-9_]{36,}`), accept: acceptRandomPart},
	{kind: "GitHub token", literals: []string{"github_pat_"}, after: 200, re: regexp.MustCompile(`github_pat_[A-Za-z0-9_]{82}`)},
	{kind: "GitLab token", literals: []string{"glpat-", "gldt-", "glrt-", "glptt-", "glcbt-", "gloas-", "glsoat-", "glagent-", "glft-", "glimt-", "glffct-"}, before: 2, after: 200,
		re: regexp.MustCompile(tokenStart + `gl(?:pat|dt|rt|ptt|cbt|oas|soat|agent|ft|imt|ffct)-[A-Za-z0-9_.-]{20,}`), accept: acceptRandomPart},
	{kind: "GitLab runner token", literals: []string{"GR1348941"}, after: 100, re: regexp.MustCompile(`GR1348941[\w-]{20,}`)},
	{kind: "AWS access key ID", literals: []string{"AKIA", "ASIA"}, before: 2, after: 40, re: regexp.MustCompile(tokenStart + `(?:AKIA|ASIA)[0-9A-Z]{16}\b`), accept: acceptWithDigit},
	{kind: "AWS secret access key", literals: []string{"secret"}, foldCase: true, before: 40, after: 160,
		re: regexp.MustCompile(`(?i)(?:aws[\w.-]{0,20}|_|\b)secret[_-]?(?:access[_-]?)?key[\w-]{0,12}["'\x60\\]*\s*(?::=|=>|[:=]|,)\s*(?:[a-z]?["'\x60\\]+)?([A-Za-z0-9/+]{40})(?:[^A-Za-z0-9/+=]|$)`), accept: acceptRandomValue},
	{kind: "Anthropic key", literals: []string{"sk-ant-"}, after: 300, re: regexp.MustCompile(`sk-ant-[A-Za-z0-9_-]{32,}`)},
	{kind: "OpenAI-style key", literals: []string{"sk-"}, before: 2, after: 300, re: regexp.MustCompile(tokenStart + `sk-[A-Za-z0-9_-]{32,}`), accept: acceptRandomPart},
	{kind: "Slack token", literals: []string{"xoxa-", "xoxb-", "xoxc-", "xoxd-", "xoxe-", "xoxe.", "xoxo-", "xoxp-", "xoxr-", "xoxs-"}, before: 2, after: 300,
		re: regexp.MustCompile(tokenStart + `xox(?:[abcdeoprs]|e\.xox[bp])-[A-Za-z0-9%-]{10,}`), accept: acceptWithDigit},
	{kind: "Slack app token", literals: []string{"xapp-"}, before: 2, after: 200, re: regexp.MustCompile(tokenStart + `xapp-\d-[A-Z0-9]+-\d+-[a-f0-9]{40,}`)},
	{kind: "Slack webhook URL", literals: []string{"hooks.slack.com/"}, after: 200, re: regexp.MustCompile(`hooks\.slack\.com/(?:services|workflows|triggers)/[A-Za-z0-9/]{30,}`), accept: acceptWithDigit},
	{kind: "Discord webhook URL", literals: []string{"/webhooks/"}, before: 40, after: 160, re: regexp.MustCompile(`discord(?:app)?\.com/api/(?:v\d+/)?webhooks/\d{17,20}/[A-Za-z0-9_-]{60,}`)},
	{kind: "Stripe key", literals: []string{"sk_live_", "sk_test_", "rk_live_", "rk_test_"}, before: 2, after: 300, re: regexp.MustCompile(tokenStart + `[sr]k_(?:live|test)_[0-9a-zA-Z]{24,}`)},
	{kind: "webhook signing secret", literals: []string{"whsec_"}, after: 120, re: regexp.MustCompile(`whsec_[A-Za-z0-9+/=]{32,}`)},
	{kind: "private key", literals: []string{"-----BEGIN "}, after: 60, re: regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----`), accept: acceptKeyBody},
	{kind: "private key in base64", literals: []string{"LS0tLS1CRUdJTi"}, after: 120, re: regexp.MustCompile(`LS0tLS1CRUdJTi[A-Za-z0-9+/]{30,}`), accept: acceptEncodedKey},
	{kind: "Google API key", literals: []string{"AIza"}, before: 2, after: 60, re: regexp.MustCompile(tokenStart + `AIza[A-Za-z0-9_-]{35}`)},
	{kind: "Google OAuth secret", literals: []string{"GOCSPX-"}, after: 60, re: regexp.MustCompile(`GOCSPX-[A-Za-z0-9_-]{28}`)},
	{kind: "Google OAuth token", literals: []string{"ya29."}, before: 2, after: 300, re: regexp.MustCompile(tokenStart + `ya29\.[A-Za-z0-9_-]{40,}`)},
	{kind: "Telegram bot token", literals: []string{":AA"}, before: 12, after: 60, re: regexp.MustCompile(`(?:^|[^0-9])(\d{8,10}:AA[A-Za-z0-9_-]{33})(?:[^A-Za-z0-9_-]|$)`)},
	{kind: "npm token", literals: []string{"npm_"}, before: 2, after: 60, re: regexp.MustCompile(tokenStart + `npm_[A-Za-z0-9]{36}\b`), accept: acceptRandomPart},
	{kind: "PyPI token", literals: []string{"pypi-AgEI"}, after: 400, re: regexp.MustCompile(`pypi-AgEI[A-Za-z0-9_-]{50,}`)},
	{kind: "Docker Hub token", literals: []string{"dckr_pat_", "dckr_oat_"}, after: 100, re: regexp.MustCompile(`dckr_(?:pat|oat)_[\w-]{27,}`)},
	{kind: "Hugging Face token", literals: []string{"hf_"}, before: 2, after: 60, re: regexp.MustCompile(tokenStart + `hf_[A-Za-z0-9]{34}\b`), accept: acceptMixedCase},
	{kind: "Groq key", literals: []string{"gsk_"}, before: 2, after: 80, re: regexp.MustCompile(tokenStart + `gsk_[A-Za-z0-9]{52}`)},
	{kind: "xAI key", literals: []string{"xai-"}, before: 2, after: 120, re: regexp.MustCompile(tokenStart + `xai-[A-Za-z0-9]{70,}`)},
	{kind: "SendGrid key", literals: []string{"SG."}, before: 2, after: 100, re: regexp.MustCompile(tokenStart + `SG\.[\w-]{22}\.[\w-]{43}`)},
	{kind: "Twilio key", literals: []string{"SK"}, before: 2, after: 40, re: regexp.MustCompile(tokenStart + `SK[0-9a-f]{32}\b`)},
	{kind: "Mailgun key", literals: []string{"key-"}, before: 2, after: 50, re: regexp.MustCompile(`(?:^|[^\w-]|\\[nrt])(key-[0-9a-f]{32})\b`)},
	{kind: "DigitalOcean token", literals: []string{"dop_v1_", "doo_v1_", "dor_v1_"}, after: 80, re: regexp.MustCompile(`do[opr]_v1_[a-f0-9]{64}`)},
	{kind: "Databricks token", literals: []string{"dapi"}, before: 2, after: 50, re: regexp.MustCompile(tokenStart + `dapi[a-f0-9]{32}\b`)},
	{kind: "Vault token", literals: []string{"hvs.", "hvb."}, before: 2, after: 200, re: regexp.MustCompile(tokenStart + `hv[sb]\.[\w-]{24,}`), accept: acceptRandomPart},
	{kind: "Azure storage key", literals: []string{"accountkey="}, foldCase: true, after: 120, re: regexp.MustCompile(`(?i)AccountKey=([A-Za-z0-9+/]{86}==)`)},
	{kind: "Tailscale key", literals: []string{"tskey-"}, after: 120, re: regexp.MustCompile(`tskey-[a-z]+-[\w-]{20,}`), accept: acceptWithDigit},
	{kind: "age secret key", literals: []string{"AGE-SECRET-KEY-1"}, after: 80, re: regexp.MustCompile(`AGE-SECRET-KEY-1[A-Z0-9]{58}`)},
	{kind: "Shopify token", literals: []string{"shpat_", "shpca_", "shppa_", "shpss_"}, after: 50, re: regexp.MustCompile(`shp(?:at|ca|pa|ss)_[a-fA-F0-9]{32}`)},
	{kind: "Linear key", literals: []string{"lin_api_"}, after: 60, re: regexp.MustCompile(`lin_api_[A-Za-z0-9]{40}`)},
	{kind: "Notion token", literals: []string{"ntn_"}, before: 2, after: 80, re: regexp.MustCompile(tokenStart + `ntn_[A-Za-z0-9]{40,}`)},
	{kind: "Notion token", literals: []string{"secret_"}, before: 2, after: 60, re: regexp.MustCompile(tokenStart + `secret_[A-Za-z0-9]{43}\b`), accept: acceptMixedCase},
	{kind: "Fly.io token", literals: []string{"fm1_", "fm2_"}, before: 2, after: 300, re: regexp.MustCompile(tokenStart + `fm[12]_[A-Za-z0-9+/_=-]{40,}`), accept: acceptRandomPart},
	{kind: "Supabase secret key", literals: []string{"sb_secret_"}, after: 60, re: regexp.MustCompile(`sb_secret_[\w-]{31}`)},
	{kind: "JSON web token", literals: []string{"eyJ"}, before: 2, after: 4096, re: regexp.MustCompile(tokenStart + `eyJ[\w-]{10,}\.eyJ[\w-]{10,}\.[\w-]{20,}`), accept: acceptJWT},
	{kind: "password in a URL", literals: []string{"://"}, before: 24, after: 400,
		re: regexp.MustCompile(`[A-Za-z][A-Za-z0-9+.-]{1,20}://[^\s:/@"'<>${}\x60\\]*:([^\s:/@"'<>{}*\x60\\]{8,})@([A-Za-z0-9.-]+)`), accept: acceptURLPassword},
	{kind: "credential", literals: []string{"secret", "passw", "pwd", "token", "bearer", "key"}, foldCase: true, before: 40, after: 400,
		re: regexp.MustCompile(`(?i)((?:api[_-]?key|secret|passw(?:or)?d|pwd|(?:auth|access|refresh|bot|session)[_-]?token|(?:access|auth|private|encryption|signing|master|account|storage|secret)[_-]?key)[\w-]{0,24}["'\x60\\]*\s*(?::=|=>|[:=])\s*(?:[a-z]?["'\x60\\]+)?|\bbearer(?:\s*[:=]\s*|\s+)["'\x60\\]*)` +
			`([A-Za-z0-9_\-+/.~]{20,}=*)`), accept: acceptAssignment},
	{kind: "password", literals: []string{"passw", "pwd", "parola", "ifre"}, foldCase: true, before: 8, after: 200, loose: true,
		re: regexp.MustCompile(`(?i)(?:passw(?:or)?[dt]|pwd|parola|[sş][iı]fre)[\pL\d_'’-]{0,24}(?:["'\x60*)]*\s*(?::=|=>|[:=|])\s*["'\x60*]*|>)([^\s"'\x60|<>]{14,100})`), accept: acceptPassword},
}

// A token may follow an escaped line break in a string: "a\nTOKEN".
const tokenStart = `(?:\b|\\[nrt])`

// hopeless rejects hopeless literal hits before the regex runs: these literals are common in ordinary text.
func (s *signature) hopeless(text []byte, at int) bool {
	next := func(i int) byte {
		if at+i < len(text) {
			return text[at+i]
		}
		return 0
	}
	if s.loose {
		return !separatorFollows(text, at)
	}
	if s.foldCase { // name, separator, value: is there a value of that length nearby?
		return !valueFollows(text, at)
	}
	switch s.literals[0] {
	case "eyJ": // in the middle of a token, or not followed by a second part
		if at > 0 && isTokenByte(text[at-1]) && text[at-1] != '=' && (at < 2 || text[at-2] != '\\') {
			return true
		}
		for i := 3; i < 4096; i++ {
			if c := next(i); !isASCIIAlnum(c) && c != '-' && c != '_' {
				return c != '.' || next(i+1) != 'e'
			}
		}
		return true
	case "SK":
		return !isHexByte(next(2)) || !isHexByte(next(3)) || !isHexByte(next(4))
	case "://": // needs a colon and an @ before the path starts
		colon := false
		for i := 3; ; i++ {
			switch c := next(i); {
			case c == '@':
				return !colon
			case c == ':':
				colon = true
			case c <= ' ' || c == '/' || c == '"' || c == '\'' || c == '<' || c == '>':
				return true
			}
		}
	}
	return false
}

// separatorFollows: the name ends, and what comes looks like an assignment.
func separatorFollows(text []byte, at int) bool {
	for i := at; i < len(text) && i < at+48; i++ {
		switch c := text[i]; {
		case c == ':' || c == '=' || c == '|' || c == '>':
			return true
		case c == '\n' || c == ',' || c == ';' || c == '(' || c == '.':
			return false
		}
	}
	return false
}

func valueFollows(text []byte, at int) bool {
	for i := at; i < len(text) && i < at+90; i++ {
		start := i
		for i < len(text) && (isTokenByte(text[i]) || text[i] == '~') && text[i] != '=' {
			if i++; i-start >= 20 && (start > at || i-start > 90) {
				return start > at // the rest of a long token doesn't matter
			}
		}
		if i >= len(text) || strings.IndexByte(" \t:=\"'`\\>,", text[i]) < 0 {
			return false
		}
	}
	return false
}

func isHexByte(c byte) bool {
	return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'
}

// findSignature returns the first signature hit in text. lower is the ASCII lower-cased copy of text.
func findSignature(text, lower []byte) (kind string, start, end int, ok bool) {
	return findAmong(signatures, text, lower)
}

func findAmong(among []signature, text, lower []byte) (kind string, start, end int, ok bool) {
	best := -1
	for i := range among {
		s := &among[i]
		hay := text
		if s.foldCase {
			hay = lower
		}
		for _, lit := range s.literals {
			lit := []byte(lit)
			for from := 0; ; {
				p := bytes.Index(hay[from:], lit)
				if p < 0 {
					break
				}
				p += from
				if best >= 0 && p-s.before > best {
					break
				}
				from = p + len(lit)
				if s.hopeless(text, p) {
					continue
				}
				lo, hi := lineRegion(text, p, s.before, s.after)
				if s.foldCase && hi < len(text) && text[hi] == '\n' {
					from = hi // the regex sees the whole rest of the line at once
				}
				for _, m := range s.re.FindAllSubmatchIndex(text[lo:hi], -1) {
					for j := range m {
						if m[j] >= 0 {
							m[j] += lo
						}
					}
					if text[m[0]] == '\\' {
						m[0] += 2
					}
					if s.accept != nil && !s.accept(text, m) {
						continue
					}
					a, b := m[0], m[1]
					if s.kind == "credential" {
						a, b = m[4], m[5]
					} else if len(m) > 2 && m[2] >= 0 {
						a, b = m[2], m[3]
					}
					if isPlaceholder(text[a:b]) {
						continue
					}
					if best < 0 || a < best {
						best, kind, start, end, ok = a, s.kind, a, b, true
					}
					break
				}
			}
		}
	}
	return
}

// lineRegion returns the part of the line around p that a signature needs to see.
func lineRegion(text []byte, p, before, after int) (int, int) {
	lo := max(0, p-before)
	if nl := bytes.LastIndexByte(text[lo:p], '\n'); nl >= 0 {
		lo += nl + 1
	}
	hi := min(len(text), p+after)
	if nl := bytes.IndexByte(text[p:hi], '\n'); nl >= 0 {
		hi = p + nl
	}
	return lo, hi
}

func acceptWithDigit(text []byte, m []int) bool {
	return bytes.ContainsAny(text[m[0]+4:m[1]], "0123456789")
}

func acceptMixedCase(text []byte, m []int) bool {
	tok := text[m[0]:m[1]]
	tok = tok[bytes.IndexByte(tok, '_')+1:]
	var lower, upper bool
	for _, c := range tok {
		lower = lower || c >= 'a' && c <= 'z'
		upper = upper || c >= 'A' && c <= 'Z'
	}
	return lower && upper && !isWordy(string(tok))
}

// acceptRandomPart tells `sk-proj-<random>` from `sk-fading-circle-with-12-dots`.
func acceptRandomPart(text []byte, m []int) bool {
	for _, part := range bytes.FieldsFunc(text[m[0]:m[1]], func(r rune) bool { return r == '-' || r == '_' || r == '.' }) {
		if len(part) >= 16 && hasLetterAndDigit(string(part)) {
			return true
		}
	}
	return !isWordy(string(text[m[0]:m[1]]))
}

func acceptRandomValue(text []byte, m []int) bool {
	v := string(text[m[2]:m[3]])
	return hasLetterAndDigit(v) && calculateShannonEntropy(v) >= 3.5 && !isWordy(v)
}

var hashNameRegex = regexp.MustCompile(`(?i)(?:hash|sha\d*|md5|digest|checksum|fingerprint|commit|etag|_id|public)[\w-]*["'\x60\\]*\s*(?::=|=>|[:=])`)

// Values ending like this are types and names in code: `private_key: ed25519.Ed25519PrivateKey`.
var typeNameRegex = regexp.MustCompile(`[a-z](?:Key|Token|Secret|Password|Types?|String|Bytes|Str)$`)

func acceptAssignment(text []byte, m []int) bool {
	if m[5] < len(text) && text[m[5]] == '(' || isPlaceholder(text[m[4]:m[5]]) {
		return false
	}
	v := string(text[m[4]:m[5]])
	if publicValueRegex.MatchString(v) || typeNameRegex.MatchString(v) && longestDotPart(v) < 32 {
		return false
	}
	if pureHexRegex.MatchString(v) {
		return calculateShannonEntropy(v) >= 2.8 && !hashNameRegex.Match(text[m[2]:m[3]])
	}
	minEntropy := 3.5
	if !hasLetterAndDigit(v) {
		minEntropy = 4 // letters only: has to look more random than a name
	}
	if longestDotPart(v) < 16 { // config.db.password
		return false
	}
	if strings.Count(v, ".")+strings.Count(v, "_") >= 2 && wordShare(v) >= 0.5 { // args.key_sha256_v2
		return false
	}
	return !uuidRegex.MatchString(v) && !looksLikePath(v) && !isWordy(v) && calculateShannonEntropy(v) >= minEntropy
}

// acceptPassword takes what a generator made: letters, digits and punctuation in no order. What people make up, and
// expressions, have longer runs of the same kind. Values without punctuation are acceptAssignment's.
func acceptPassword(text []byte, m []int) bool {
	v := strings.TrimRight(string(text[m[2]:m[3]]), `,;.)]}`)
	lower := strings.ToLower(v)
	if len(v) < 14 || len(v) > 80 || !hasLetterAndDigit(v) || strings.ContainsAny(v, `([{\`) || strings.Contains(v, "://") ||
		strings.Contains(lower, "ssw0rd") || strings.Contains(lower, "ssword") || looksLikePath(v) || isPlaceholder([]byte(v)) || isSequence(v) {
		return false
	}
	kindOf := func(c byte) int {
		switch {
		case c >= 'a' && c <= 'z':
			return 0
		case c >= 'A' && c <= 'Z':
			return 1
		case c >= '0' && c <= '9':
			return 2
		case c >= 0x80 || c == '-' || c == '_' || c == '.' || c == '/' || c == ':':
			return 4 // in names, dates and paths as well
		}
		return 3
	}
	var seen [5]int
	changes := 0
	for i := 0; i < len(v); i++ {
		seen[kindOf(v[i])]++
		if i > 0 && kindOf(v[i]) != kindOf(v[i-1]) {
			changes++
		}
	}
	return seen[3] > 0 && seen[0]+seen[1] > 0 && seen[2] > 0 && seen[4] <= len(v)/5 && changes*2 >= len(v) &&
		wordShare(v) < 0.4 && calculateShannonEntropy(v) >= 3.4
}

var dummyPasswordRegex = regexp.MustCompile(`(?i)^(?:[a-z_-]*(?:pass|pwd|secret|token|user|admin|example)[a-z_-]*\d{0,4}|postgres|changeme|x-oauth-basic|x-access-token|[*.x]+)$`)
var variableRegex = regexp.MustCompile(`^%?\$+\(?[A-Za-z_][A-Za-z0-9_]*\)?$|^%[A-Za-z_]+%$`)
var dummyHostRegex = regexp.MustCompile(`(?i)^(?:localhost|127\.[\d.]+|0\.0\.0\.0|host(?:name)?|server|ip|domain|.*\.?example(?:\.\w+)?|.*\.(?:local|localhost|test|invalid|example)|(?:your|my)[-.]?(?:host|domain|server|db)(?:\.\w+)?)$`)

func acceptURLPassword(text []byte, m []int) bool {
	pass, host := string(text[m[2]:m[3]]), string(text[m[4]:m[5]])
	if variableRegex.MatchString(pass) {
		return false
	}
	if dummyPasswordRegex.MatchString(pass) || dummyHostRegex.MatchString(strings.TrimRight(host, ".")) {
		return false
	}
	// A bare name is a container or a machine in the same network, usually with a throwaway password.
	return strings.Contains(host, ".") || (hasLetterAndDigit(pass) && !isWordy(pass) && calculateShannonEntropy(pass) >= 3)
}

// acceptEncodedKey: base64 of "-----BEGIN" is how Kubernetes and CI settings carry certificates, and private keys.
func acceptEncodedKey(text []byte, m []int) bool {
	v := text[m[0]:min(m[1], m[0]+72)]
	head, _ := base64.StdEncoding.DecodeString(string(v[:len(v)/4*4]))
	return bytes.Contains(head, []byte("PRIVATE KEY"))
}

var keyBodyRegex = regexp.MustCompile(`[A-Za-z0-9+/]{40,}`)
var keyBodyStartRegex = regexp.MustCompile(`^(?:[\s"'\x60+,>|#*;]|\\[nr])*([A-Za-z0-9+/]{16,})`)

// acceptKeyBody wants key material after the header: the header alone is in every TLS library and tutorial.
func acceptKeyBody(text []byte, m []int) bool {
	body := text[m[1]:min(len(text), m[1]+1200)]
	if end := bytes.Index(body, []byte("-----END")); end >= 0 {
		body = body[:end]
	}
	if s := keyBodyStartRegex.FindSubmatch(body); s != nil && looksBase64(s[1]) {
		return true
	}
	for _, run := range keyBodyRegex.FindAll(body, -1) {
		if looksBase64(run) {
			return true
		}
	}
	return false
}

func looksBase64(b []byte) bool {
	var lower, upper int
	for _, c := range b {
		if c >= 'a' && c <= 'z' {
			lower++
		} else if c >= 'A' && c <= 'Z' {
			upper++
		}
	}
	return lower >= 2 && upper >= 2 && !isPlaceholder(b)
}

var anonJWTRoleRegex = regexp.MustCompile(`"role"\s*:\s*"anon"`)

func acceptJWT(text []byte, m []int) bool {
	parts := strings.Split(string(text[m[0]:m[1]]), ".")
	header, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil || !bytes.Contains(header, []byte(`"alg"`)) {
		return false
	}
	payload, _ := base64.RawURLEncoding.DecodeString(parts[1])
	// jwt.io's sample token, and the Supabase key that is meant to be public
	return !bytes.Contains(payload, []byte(`"1234567890"`)) && !anonJWTRoleRegex.Match(payload)
}

var placeholderRegex = regexp.MustCompile(`(?i)example|xxxx|\*{3}|\.{3}|<[^>]*>|\$\{|\{\{|%\(|your[_-]|[_-]here\b|yourtoken|yourkey|yourapi|yoursecret|yourpassword|placeholder|changeme|change[_-]me|replace[_-]?(?:me|with|this)|redacted|insert[_-]`)

func isPlaceholder(v []byte) bool {
	if placeholderRegex.Match(v) {
		return true
	}
	// ghp_000000…, AIzaAAAA…
	body := v[len(v)/3:]
	for _, c := range body {
		if c != body[0] {
			return false
		}
	}
	return len(body) > 4
}

// isSequence spots alphabets and keyboard rows such as "ABCDEF…Z234567".
func isSequence(v string) bool {
	steps := 0
	for i := 1; i < len(v); i++ {
		if v[i] == v[i-1]+1 {
			steps++
		}
	}
	return steps*2 >= len(v)
}

// isWordy tells identifiers, slugs and file names (`getUserV2FromCache`, `vault-kv-prod-2026`) from random text.
func isWordy(v string) bool { return wordShare(v) >= 0.75 }

// wordShare splits at separators, digits and camelCase humps and returns the share of letters and digits that sit in
// pronounceable words. Random base62 text stays far below one half.
func wordShare(v string) float64 {
	total, inWords := 0, 0
	for i := 0; i < len(v); {
		c := v[i]
		if !isASCIILetter(c) {
			if c >= '0' && c <= '9' {
				j := i
				for j < len(v) && v[j] >= '0' && v[j] <= '9' {
					j++
				}
				total += j - i
				if j-i == 4 && (v[i:i+2] == "19" || v[i:i+2] == "20") || (i == 0 || !isASCIILetter(v[i-1])) && (j == len(v) || !isASCIILetter(v[j])) && j-i <= 4 {
					inWords += j - i
				}
				i = j
			} else {
				i++
			}
			continue
		}
		j := i + 1
		if c >= 'A' && c <= 'Z' {
			for j < len(v) && v[j] >= 'A' && v[j] <= 'Z' {
				j++
			}
			if j < len(v) && v[j] >= 'a' && v[j] <= 'z' {
				if j-i > 1 {
					j-- // HTTPServer = HTTP + Server
				} else {
					for j < len(v) && v[j] >= 'a' && v[j] <= 'z' {
						j++
					}
				}
			}
		} else {
			for j < len(v) && v[j] >= 'a' && v[j] <= 'z' {
				j++
			}
		}
		word := strings.ToLower(v[i:j])
		total += j - i
		bounded := (i == 0 || !isASCIIAlnum(v[i-1])) && (j == len(v) || !isASCIIAlnum(v[j]))
		if len(word) >= 4 && pronounceable(word) || bounded && len(word) <= 3 {
			inWords += j - i
		}
		i = j
	}
	if total == 0 {
		return 1
	}
	return float64(inWords) / float64(total)
}

func pronounceable(word string) bool {
	vowels, run := 0, 0
	for i := 0; i < len(word); i++ {
		if strings.IndexByte("aeiouy", word[i]) >= 0 {
			vowels++
			run = 0
		} else if run++; run > 4 {
			return false
		}
	}
	return vowels*6 >= len(word)
}

func longestDotPart(v string) int {
	longest := 0
	for _, part := range strings.Split(v, ".") {
		longest = max(longest, len(part))
	}
	return longest
}

// isAlphabet spots shuffled encoding alphabets: long, and hardly any character twice.
func isAlphabet(v string) bool {
	var seen [256]bool
	distinct := 0
	for i := 0; i < len(v); i++ {
		if !seen[v[i]] {
			seen[v[i]] = true
			distinct++
		}
	}
	return len(v) >= 48 && distinct*100 >= len(v)*85
}

// isEncodedData spots base64 that carries a file instead of a key: too long, or the magic bytes of a known format.
func isEncodedData(v string) bool {
	if strings.HasPrefix(v, "MII") { // DER: a certificate or a private key
		return len(v) > 100 && (v[6:9] == "CCA" || v[5:8] == "CCA")
	}
	if len(v) > 400 {
		return true
	}
	for _, magic := range []string{"iVBOR", "JVBER", "R0lGOD", "/9j/", "UEsDB", "H4sI", "AGFzb", "eJ", "AAAA", "LS0t", "ewog"} {
		if len(v) > 64 && strings.HasPrefix(v, magic) {
			return true
		}
	}
	return false
}

func isASCIILetter(c byte) bool { return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' }
func isASCIIAlnum(c byte) bool  { return isASCIILetter(c) || c >= '0' && c <= '9' }

func looksLikePath(w string) bool {
	return strings.HasPrefix(w, "./") || strings.HasPrefix(w, "../") || strings.HasPrefix(w, "/") || strings.HasPrefix(w, "~/") ||
		(strings.Count(w, "/") >= 2 && !strings.HasSuffix(w, "="))
}

// ------------------------------------------------------------------------------
// Entropy heuristic
// ------------------------------------------------------------------------------

var (
	uuidRegex    = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	pureHexRegex = regexp.MustCompile(`^[0-9a-fA-F]{32,}$`)
	// Public YouTube channel ID, random enough to pass for a token
	youtubeChannelRegex = regexp.MustCompile(`^UC[A-Za-z0-9_-]{22}$`)
)

// Value of a credential assignment in prose, tables or code: `token: X`, `API key (prod) = X`, `| Password | X |`, `Bearer X`.
// \x60 is a backtick.
var docCredentialRegex = regexp.MustCompile(`(?i)(?:` +
	`(?:key|token|secret|passw(?:or)?[dt]|credential|bearer|basic|anahtar|parola|[sş][iıİ]fre|jeton)[\pL\w'’-]*["'\x60*]*` + // name
	`(?:\s*(?:\(|for\s|:)[^=|,.;\x60]{0,30}[:=|]|(?:\s+is)?[\s:=|])` + // qualifier or type, then the separator
	`|auth[\w-]*["'\x60*]*\s*[:=])` +
	`["'\x60*\s:=|>→–—-]*([^\s"'\x60|]{24,})`)

var docCredentialWords = [][]byte{[]byte("key"), []byte("token"), []byte("secret"), []byte("passw"), []byte("credential"), []byte("bearer"), []byte("basic"), []byte("auth"),
	[]byte("anahtar"), []byte("parola"), []byte("ifre"), []byte("İfre"), []byte("jeton")}

var fingerprintRegex = regexp.MustCompile(`(?i)^(?:sha256|sha1|md5):`)

// Link targets often carry harmless signed query strings
var docLinkTargetRegex = regexp.MustCompile(`\]\([^)]*\)`)

func hasLetterAndDigit(s string) bool {
	hasLetter := false
	hasDigit := false
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') {
			hasLetter = true
		} else if r >= '0' && r <= '9' {
			hasDigit = true
		}
		if hasLetter && hasDigit {
			return true
		}
	}
	return false
}

func calculateShannonEntropy(s string) float64 {
	if len(s) == 0 {
		return 0
	}
	var freq [256]int
	var wide map[rune]int
	total := 0
	for _, r := range s {
		total++
		if r < 256 {
			freq[r]++
			continue
		}
		if wide == nil {
			wide = make(map[rune]int)
		}
		wide[r]++
	}
	var entropy float64
	add := func(count int) {
		if count > 0 {
			p := float64(count) / float64(total)
			entropy -= p * math.Log2(p)
		}
	}
	for _, count := range freq {
		add(count)
	}
	for _, count := range wide {
		add(count)
	}
	return entropy
}

// skipsEntropy: test fixtures, lock files and generated bundles are full of harmless random text.
func skipsEntropy(name string) bool {
	base := strings.ToLower(path.Base(name))
	for _, suffix := range []string{"_test.go", ".test.ts", ".test.js", ".spec.ts", ".spec.js", "_fixture.json",
		".lock", "-lock.json", "-lock.yaml", ".min.js", ".min.mjs", ".min.css", ".map", ".svg", ".crt", ".cer", ".pub", ".snap"} {
		if strings.HasSuffix(base, suffix) {
			return true
		}
	}
	return strings.HasPrefix(base, "fixture_") || base == "go.sum" || base == "npm-shrinkwrap.json" || base == "known_hosts" || base == "authorized_keys"
}

func isDocFile(name string) bool {
	switch strings.ToLower(path.Ext(name)) {
	case ".md", ".markdown", ".rst", ".txt", ".adoc":
		return true
	}
	return false
}

var nonSecretPEMBegin = regexp.MustCompile(`^-----BEGIN (?:(?:X509 |TRUSTED |ATTRIBUTE )?CERTIFICATE|CERTIFICATE REQUEST|NEW CERTIFICATE REQUEST|(?:RSA |EC |SSH2 )?PUBLIC KEY|PKCS7|CMS|AGE ENCRYPTED FILE|PGP (?:PUBLIC KEY BLOCK|SIGNATURE|SIGNED MESSAGE|MESSAGE))-----$`)

type entropyScanner struct {
	doc        bool
	inBlock    bool // inside a certificate, public key or signature
	blockLines int
}

func isTokenByte(c byte) bool {
	return isASCIIAlnum(c) || c == '+' || c == '/' || c == '_' || c == '-' || c == '.' || c == '='
}

// scanLine returns the suspicious token of a line, or "".
func (e *entropyScanner) scanLine(line, lower []byte) string {
	if len(line) > entropyMaxLine {
		return ""
	}
	trimmed := bytes.TrimSpace(line)
	if bytes.HasPrefix(trimmed, []byte("-----")) {
		if nonSecretPEMBegin.Match(trimmed) {
			e.inBlock = true
			e.blockLines = 0
			return ""
		}
		if bytes.HasPrefix(trimmed, []byte("-----END ")) {
			e.inBlock = false
			e.blockLines = 0
			return ""
		}
	}
	if e.inBlock {
		e.blockLines++
		if e.blockLines > 256 {
			e.inBlock = false
		} else {
			return ""
		}
	}
	if len(line) < 24 {
		return ""
	}
	if e.doc {
		return e.scanDocLine(line, lower)
	}
	if bytes.HasPrefix(trimmed, []byte("//")) || bytes.HasPrefix(trimmed, []byte("#")) {
		return ""
	}
	lineOK := false // whether the whole-line exclusions were checked
	for i := 0; i < len(line); {
		if !isTokenByte(line[i]) {
			i++
			continue
		}
		start := i
		for i < len(line) && isTokenByte(line[i]) {
			i++
		}
		if i-start < 24 {
			continue
		}
		if !lineOK {
			for _, skip := range []string{"xmlns", "<svg", "<path", "sha512-", "sha384-", "sha256-", "ssh-rsa ", "ssh-ed25519 ", "ecdsa-sha2-", "secure:"} {
				if bytes.Contains(lower, []byte(skip)) {
					return ""
				}
			}
			lineOK = true
		}
		if !tokenStandsAlone(line, start, i) {
			continue
		}
		if tok := suspiciousToken(string(line[start:i])); tok != "" && !labelledPublic(line[:start]) {
			return tok
		}
	}
	return ""
}

// tokenStandsAlone: a value is quoted or set off by spaces and separators. Pieces of regexes, URLs, data URIs and
// expressions are not values.
func tokenStandsAlone(line []byte, start, end int) bool {
	if start > 0 && strings.IndexByte(" \t\"'`:,;@", line[start-1]) < 0 {
		return false
	}
	if end < len(line) && strings.IndexByte(" \t\r\"'`,;@", line[end]) < 0 {
		return false
	}
	if start >= 7 && string(line[start-7:start]) == "base64," {
		return false
	}
	wordStart := start
	for wordStart > 0 && strings.IndexByte(" \t\"'`", line[wordStart-1]) < 0 {
		wordStart--
	}
	for _, label := range []string{"h1:", "sha1:", "sha256:", "sha384:", "sha512:", "md5:"} {
		if bytes.HasSuffix(bytes.ToLower(line[wordStart:start]), []byte(label)) {
			return false
		}
	}
	word := line[wordStart:end]
	return !bytes.Contains(word, []byte("://")) && !bytes.ContainsAny(word, "()[]{}<>^&|*~\\$")
}

func (e *entropyScanner) scanDocLine(line, lower []byte) string {
	labelled := false
	for _, w := range docCredentialWords {
		if labelled = bytes.Contains(lower, w); labelled {
			break
		}
	}
	if !labelled {
		return ""
	}
	// Notes are full of harmless IDs, so only the value of a credential assignment is a suspect
	line = docLinkTargetRegex.ReplaceAllLiteral(line, []byte("]"))
	for _, m := range docCredentialRegex.FindAllSubmatchIndex(line, -1) {
		w := strings.Trim(string(line[m[2]:m[3]]), `"'=:,;()[]{}<>$*`+"`")
		if fingerprintRegex.MatchString(w) || labelledPublic(line[:m[2]]) {
			continue
		}
		if strings.ContainsAny(w, "()[]{}<>^&|;*~$\\") || strings.Contains(w, "://") || strings.Contains(w, "@") && strings.Contains(w, ".") || strings.Contains(w, ":-") {
			continue
		}
		if tok := suspiciousToken(w); tok != "" {
			return tok
		}
	}
	return ""
}

// Made to be seen by everybody, or encrypted: age recipients, PostHog, Stripe and Supabase keys for the browser, Sealed
// Secrets, sops.
var publicValueRegex = regexp.MustCompile(`^(?:age1[0-9a-z]{50,}|phc_|pk_(?:live|test)_|sb_publishable_|Ag[A-D][A-Za-z0-9+/]{200,}|ENC\[)`)

// What stands right before a public value
var publicLabelRegex = regexp.MustCompile(`(?:site-verification|public[ _-]?key|publishable|recipient|fingerprint|client[_-]?id)[^a-z]{0,8}(?:content)?[^a-z]{0,8}$|(?:sha\d+|md5):$`)

func labelledPublic(before []byte) bool {
	return publicLabelRegex.Match(bytes.ToLower(before[max(0, len(before)-48):]))
}

var harmlessSuffixes = []string{".md", ".go", ".ts", ".tsx", ".js", ".json", ".yaml", ".yml", ".tf", ".png", ".jpg", ".html", ".css", ".sh", ".py", ".txt", ".crt", ".crl", ".googleusercontent.com"}

// suspiciousToken returns the random-looking value in w, or "".
func suspiciousToken(w string) string {
	// name=value: judge the value. A trailing "==" is base64 padding, not an assignment.
	if idx := strings.IndexByte(strings.TrimRight(w, "="), '='); idx >= 0 {
		w = w[idx+1:]
	}
	w = strings.Trim(w, ".,-:")
	if publicValueRegex.MatchString(w) {
		return ""
	}
	if len(w) < 24 || !hasLetterAndDigit(w) || uuidRegex.MatchString(w) || pureHexRegex.MatchString(w) || youtubeChannelRegex.MatchString(w) {
		return ""
	}
	if strings.HasPrefix(w, "data:") || strings.Contains(w, "--") || longestDotPart(w) < 24 ||
		looksLikePath(w) || isSequence(w) || isAlphabet(w) || isEncodedData(w) || isPlaceholder([]byte(w)) {
		return ""
	}
	lower := strings.ToLower(w)
	for _, suffix := range harmlessSuffixes {
		if strings.HasSuffix(lower, suffix) {
			return ""
		}
	}
	if calculateShannonEntropy(w) < 4.4 || wordShare(w) >= 0.5 {
		return ""
	}
	return w
}

// ------------------------------------------------------------------------------
// File names
// ------------------------------------------------------------------------------

// Lower case: names are compared case-insensitively.
var defaultSensitiveGlobs = []string{
	".env", ".env.*", ".env-*", ".env_*", ".envrc", "*.tfstate", "*.tfstate.*", "*.tfvars", "*.tfvars.json", "credentials.json",
	"service-account*.json", "service_account*.json", "*serviceaccount*.json",
	"client_secret*.json", "azureprofile.json", "*.pem", "*.key", "*.p12", "*.pfx",
	"*.pkcs12", "*.jks", "*.keystore", "id_rsa*", "id_ecdsa*", "id_ed25519*", "id_dsa*", "*[._]id_rsa", "*-id_rsa", "*[._]id_ed25519", "*-id_ed25519", "*[._]id_ecdsa", "*-id_ecdsa",
	"*.asc", "secring.gpg", "*.kdbx", "kubeconfig", "*.kubeconfig", "*.ovpn", "*.tblk", "*.ppk",
	".netrc", "_netrc", ".npmrc", ".pypirc", ".git-credentials", ".my.cnf", ".pgpass", "*.htpasswd", "*.dump", "*.rdb",
	"syncalibur.env",
}

func sensitiveNamePattern(filePath string) string {
	base := strings.ToLower(filepath.Base(filePath))
	// Whitelist templates and samples
	for _, suffix := range []string{".example", ".sample", ".template", ".dist", ".default", ".skel"} {
		if strings.HasSuffix(base, suffix) {
			return ""
		}
	}
	if strings.HasSuffix(base, ".pub") {
		return ""
	}
	for _, pattern := range defaultSensitiveGlobs {
		if matched, _ := filepath.Match(pattern, base); matched {
			return pattern
		}
	}
	if strings.HasSuffix("/"+strings.ToLower(filepath.ToSlash(filePath)), "/.aws/credentials") {
		return ".aws/credentials"
	}
	return ""
}

// Files whose name alone says little: they are secret only if they really hold a value.
var sensitiveContentRules = []struct {
	name, value *regexp.Regexp
}{
	{regexp.MustCompile(`(?:^|/)\.docker/config\.json$|(?:^|/)\.dockerconfigjson$`), regexp.MustCompile(`"(?:auth|identitytoken|registrytoken)"\s*:\s*"([^"]{8,})"`)},
	{regexp.MustCompile(`(?:^|/)auth\.json$`), regexp.MustCompile(`(?i)"[\w-]*(?:token|password|secret|api_?key|private_?key|auth|basic|bearer)[\w-]*"\s*:\s*"([A-Za-z0-9+/_.=~-]{20,})"`)},
	{regexp.MustCompile(`(?:^|/)wp-config\.php$`), regexp.MustCompile(`(?i)define\(\s*['"]DB_PASSWORD['"]\s*,\s*['"]([^'"\n]{4,})['"]`)},
	{regexp.MustCompile(`(?:^|/)secrets?\.json$`), regexp.MustCompile(`(?i)"[\w.-]*(?:password|passwd|token|secret|api_?key|private_?key)[\w.-]*"\s*:\s*"([^"\s]{6,})"`)},
	{regexp.MustCompile(`(?:^|/)secrets?\.toml$`), regexp.MustCompile(`(?im)^\s*["']?[\w.-]*(?:password|passwd|token|secret|api_?key|private_?key)[\w.-]*["']?\s*=\s*["']([^"'\s]{6,})["']`)},
	{regexp.MustCompile(`(?:^|/)secrets?\.ya?ml$`), regexp.MustCompile(`(?im)^\s*[\w.-]*(?:password|passwd|token|secret|api_?key|private_?key)[\w.-]*\s*:\s*["']?([^\s"'#!{<|>&*\[][^\s"'#]{5,})`)},
}

// ------------------------------------------------------------------------------
// Content scan
// ------------------------------------------------------------------------------

type textEncoding int

const (
	encodingText  textEncoding = iota // UTF-8 or any single-byte charset
	encodingUTF16                     // either byte order
	encodingBinary
)

func detectEncoding(head []byte) textEncoding {
	if bytes.HasPrefix(head, []byte{0xFF, 0xFE}) || bytes.HasPrefix(head, []byte{0xFE, 0xFF}) {
		return encodingUTF16
	}
	var nul [2]int
	for i, c := range head {
		if c == 0 {
			nul[i&1]++
		}
	}
	half := len(head) / 2
	if nul[0]+nul[1] == 0 {
		return encodingText
	}
	if most, least := max(nul[0], nul[1]), min(nul[0], nul[1]); most*10 >= half*8 && least*20 <= half {
		return encodingUTF16 // mostly Latin text without a byte order mark
	}
	return encodingBinary
}

// nulStripper drops NUL bytes. That is all it takes to read the ASCII part of UTF-16, and unlike a decoder it also
// survives files that change their encoding halfway, as PowerShell's >> makes them.
type nulStripper struct{ r io.Reader }

func (s nulStripper) Read(p []byte) (int, error) {
	for {
		n, err := s.r.Read(p)
		kept := 0
		for _, c := range p[:n] {
			if c != 0 {
				p[kept] = c
				kept++
			}
		}
		if kept > 0 || err != nil || len(p) == 0 {
			return kept, err
		}
	}
}

// narrowUTF16 drops the NULs of UTF-16 text inside a binary. Other NULs separate strings and stay a separator.
func narrowUTF16(dst, src []byte) []byte {
	dst = dst[:0]
	isNUL := func(i int) bool { return i >= 0 && i < len(src) && src[i] == 0 }
	for i, c := range src {
		if c != 0 {
			dst = append(dst, c)
		} else if isNUL(i-1) || isNUL(i+1) || !isNUL(i-2) && !isNUL(i+2) {
			dst = append(dst, 1)
		}
	}
	return dst
}

func lowerASCII(dst, src []byte) []byte {
	dst = append(dst[:0], src...)
	for i, c := range dst {
		if c >= 'A' && c <= 'Z' {
			dst[i] = c + 'a' - 'A'
		}
	}
	return dst
}

func signatureHit(text, lower []byte, firstLine int) *secretHit {
	kind, start, end, ok := findSignature(text, lower)
	if !ok {
		return nil
	}
	return &secretHit{kind: kind, line: firstLine + bytes.Count(text[:start], []byte("\n")), token: string(text[start:end])}
}

// scanContent looks for secrets in the content of one file. It never loads the whole file: memory stays at a few
// windows whatever the size, and lines of any length are read to the end.
func scanContent(name string, r io.Reader) (*secretHit, error) {
	return scanWith(contentRuleFor(name), name, r)
}

func contentRuleFor(name string) *regexp.Regexp {
	lowerName := strings.ToLower(filepath.ToSlash(name))
	for _, rule := range sensitiveContentRules {
		if rule.name.MatchString(lowerName) {
			return rule.value
		}
	}
	return nil
}

func scanWith(contentRule *regexp.Regexp, name string, r io.Reader) (*secretHit, error) {
	br := bufio.NewReaderSize(r, 8192)
	head, err := br.Peek(8000)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	enc := detectEncoding(head)
	var src io.Reader = br
	if enc == encodingUTF16 {
		src = nulStripper{br}
	}
	var entropy *entropyScanner
	if enc != encodingBinary && !skipsEntropy(name) {
		entropy = &entropyScanner{doc: isDocFile(name)}
	}

	// win = [overlap from the previous window][new data]; line = number of the first line in win.
	win := make([]byte, 0, 64*1024)
	var lower, stripped, strippedLower []byte
	overlap, line := 0, 1
	partialLine := false // the new data starts in the middle of a line that was already looked at
	for {
		if cap(win)-len(win) < scanWindow/2 && len(win) > 0 {
			win = append(make([]byte, 0, scanOverlap+2*scanWindow), win...)
		}
		n, err := io.ReadFull(src, win[len(win):cap(win)])
		win = win[:len(win)+n]
		final := errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF)
		if err != nil && !final {
			return nil, err
		}

		if contentRule != nil {
			if hit := sensitiveContentMatch(contentRule, name, win, line, nil); hit != nil {
				return hit, nil
			}
		}
		lower = lowerASCII(lower, win)
		if hit := signatureHit(win, lower, line); hit != nil {
			return hit, nil
		}
		if bytes.IndexByte(win, 0) >= 0 {
			stripped = narrowUTF16(stripped, win)
			if contentRule != nil {
				if hit := sensitiveContentMatch(contentRule, name, stripped, line, nil); hit != nil {
					return hit, nil
				}
			}
			strippedLower = lowerASCII(strippedLower, stripped)
			if hit := signatureHit(stripped, strippedLower, line); hit != nil {
				return hit, nil
			}
		}

		done := len(win) // everything before this offset has been through the entropy check
		if entropy != nil {
			pos, lineNo := overlap, line+bytes.Count(win[:overlap], []byte("\n"))
			for pos < len(win) {
				nl := bytes.IndexByte(win[pos:], '\n')
				end := pos + nl
				if nl < 0 {
					if end = len(win); !final && end-pos <= entropyMaxLine {
						done = pos // finish this line with the next window
						break
					}
				}
				if !partialLine && (nl >= 0 || final) {
					if tok := entropy.scanLine(win[pos:end], lower[pos:end]); tok != "" {
						return &secretHit{"random-looking value", lineNo, tok}, nil
					}
				}
				partialLine = nl < 0
				pos = end + 1
				lineNo++
			}
		}
		if final {
			return nil, nil
		}
		keep := max(0, done-scanOverlap)
		line += bytes.Count(win[:keep], []byte("\n"))
		overlap = done - keep
		win = win[:copy(win, win[keep:])]
	}
}

// What a name like password_label or tokenUri holds is no credential
var (
	tellsAboutRegex = regexp.MustCompile(`(?:[_.-](?i:label|title|hint|help|message|description|placeholder|name|type|ur[il]|path|file)|` +
		`[a-z0-9](?:Label|Title|Hint|Help|Message|Description|Placeholder|Name|Type|Ur[il]|UR[IL]|Path|File))["']?\s*[:=]\s*["']?$`)
	textNameRegex   = regexp.MustCompile(`(?i:[_.-]text|[a-z]Text)["']?\s*[:=]\s*["']?$`)
	webAddressRegex = regexp.MustCompile(`^https?://[^/?#@]*`)
	uuidInside      = regexp.MustCompile(`(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}`)
)

// saysNothingSecret: the value of something that is only named like a credential
func saysNothingSecret(name, v []byte) bool {
	if isPlaceholder(v) || bytes.HasPrefix(v, []byte("ENC[")) || bytes.HasPrefix(v, []byte("password_here")) || benignPlaceholderRegex.Match(v) {
		return true
	}
	if bytes.Contains(bytes.ToLower(name), bytes.ToLower(v)) { // "password": "Password"
		return true
	}
	about := tellsAboutRegex.Match(name)
	if host := webAddressRegex.Find(v); host != nil {
		rest := v[len(host):]
		return !bytes.HasPrefix(rest, []byte("@")) && !hasRandomPart(rest) && (about || !uuidInside.Match(rest))
	}
	if textNameRegex.Match(name) && !bytes.ContainsAny(v, "0123456789") { // a translation
		return true
	}
	return about && !hasRandomPart(v)
}

// hasRandomPart: 16 letters and digits or more without anything in between, as keys in addresses have them
func hasRandomPart(v []byte) bool {
	for start := 0; start < len(v); {
		end := start
		for end < len(v) && isASCIIAlnum(v[end]) {
			end++
		}
		if end-start >= 16 && hasLetterAndDigit(string(v[start:end])) {
			return true
		}
		start = end + 1
	}
	return false
}

// sensitiveContentMatch looks for a credential in a file like secrets.yaml. known, if given, tells which parts of data
// are nothing new.
func sensitiveContentMatch(re *regexp.Regexp, file string, data []byte, firstLine int, known func(from, to int) bool) *secretHit {
	for pos := 0; pos < len(data); {
		m := re.FindSubmatchIndex(data[pos:])
		if m == nil {
			return nil
		}
		from, valueAt, to := pos+m[0], pos+m[2], pos+m[3]
		name, v := data[from:valueAt], data[valueAt:to]
		pos = pos + m[1]
		if nl := bytes.LastIndexByte(name, '\n'); nl >= 0 {
			// The value is on a line of its own, or the name has none and this is the next name: look at that line again
			if pos = from + nl + 1; bytes.HasSuffix(v, []byte(":")) {
				continue
			}
		}
		if saysNothingSecret(name, v) || known != nil && known(from, to) {
			continue
		}
		return &secretHit{kind: "credential in " + path.Base(filepath.ToSlash(file)), line: firstLine + bytes.Count(data[:valueAt], []byte("\n"))}
	}
	return nil
}

// contentVerdict is the whole secret check for one file: name, then content.
func contentVerdict(name string, r io.Reader) (*secretHit, error) {
	if pattern := sensitiveNamePattern(name); pattern != "" {
		br := bufio.NewReader(r)
		// Keynote presentations also end in .key; those are zip archives.
		if head, _ := br.Peek(4); pattern != "*.key" || string(head) != "PK\x03\x04" {
			return &secretHit{kind: "sensitive file name (" + pattern + ")"}, nil
		}
		r = br
	}
	return scanContent(filepath.ToSlash(name), r)
}
