package main

import (
	"strings"
	"testing"
	"unicode/utf8"
)

func TestCellWidth(t *testing.T) {
	cases := map[string]int{
		"abc": 3, "çığŞ": 4, "✓ ● ↗ …": 7, "日本語": 6, "한글": 4, "🚀": 2, "⚡": 2, "⚠": 1, "e\u0301": 1,
		"\033[38;2;1;2;3mab\033[0m": 2, "": 0, "ｆｕ": 4,
	}
	for s, want := range cases {
		if got := cellWidth(s); got != want {
			t.Errorf("cellWidth(%q) = %d; want %d", s, got, want)
		}
	}
}

func TestCutCells(t *testing.T) {
	cases := []struct {
		s         string
		skip, max int
		want      string
	}{
		{"abcdef", 0, 6, "abcdef"},
		{"abcdef", 0, 4, "abc…"},
		{"日本語テスト", 0, 6, "日本…"},
		{"abcdef", 2, 3, "cd…"},
		{"abcdef", 3, 3, "def"},
		{"şekerli-proje-çok-uzun", 0, 16, "şekerli-proje-ç…"},
		{"abc", 0, 0, ""},
		{"abc", 9, 5, ""},
	}
	for _, c := range cases {
		got := cutCells(c.s, c.skip, c.max)
		if got != c.want || !utf8.ValidString(got) {
			t.Errorf("cutCells(%q, %d, %d) = %q; want %q", c.s, c.skip, c.max, got, c.want)
		}
	}
	if got := cutLeft("/home/user/projects/notes", 10); got != "…cts/notes" {
		t.Errorf("cutLeft = %q", got)
	}
}

func TestCleanText(t *testing.T) {
	cases := map[string]string{
		"\033[2Jhidden\033[H screen":                 "hidden screen",
		"Rebasing (1/2)\rRebasing (2/2)\r\033[Kdone": "done",
		"Rebasing (1/2)\rRebasing (2/2)\r\033[K":     "Rebasing (2/2)",
		"a\tb\x07\x00c\x9b":                          "a    bc\uFFFD",
		"\033]0;title\x07x\033]8;;http://e\033\\y":   "xy",
		"⚔️ clash \u202egnp":                         "⚔ clash gnp",
		"plain çığ 日本":                               "plain çığ 日本",
		"cut \033[3":                                 "cut ",
		"cut \033":                                   "cut ",
	}
	for in, want := range cases {
		if got := cleanText(in); got != want {
			t.Errorf("cleanText(%q) = %q; want %q", in, got, want)
		}
	}
	if strings.ContainsRune(cleanText("\u009b2J"), 0x9b) {
		t.Error("C1 control character kept")
	}
}
