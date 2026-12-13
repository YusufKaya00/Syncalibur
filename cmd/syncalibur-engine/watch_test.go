package main

import (
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestParseLogLine(t *testing.T) {
	rows := []struct {
		line string
		kind string
		ok   bool
	}{
		{"[2026-12-13 18:28:47] ✦ Changes detected; waiting for writes to settle...", "settle", true},
		{"[2026-12-13 18:29:01] ⏳ Batching rapid edits (cooldown: 4s remaining before push", "batch", true},
		{"[2026-12-13 18:29:10] ✓ [Smart Stage: helm] Committed 2 file(s): helm(chart): update values.yaml (+3/-1)", "commit", true},
		{"[2026-12-13 18:29:11] ↗ Pushing 'main' -> GitHub: YusufKaya00/k8s-hands-on-labs, GitLab: x", "push", true},
		{"[2026-12-13 18:29:12] ✓ Push succeeded (GitHub: a, GitLab: b).", "pushed", true},
		{"[2026-12-13 18:29:56] ↙ Bidirectional Sync: Remote 'origin/main' has 1 new commit(s). Fast-forwarding...", "pull", true},
		{"[2026-12-13 18:29:57] ✓ Fast-forward pull succeeded (HEAD @ a1f3c09).", "pull", true},
		{"[2026-12-13 18:30:02] ⇄ Bidirectional Sync: Divergent history (1 local, 1 remote). In-memory conflict check passed. Rebasing cleanly...", "rebase", true},
		{"[2026-12-13 18:30:03] ✓ Rebase succeeded! Replayed 1 local commit(s) onto 'origin/main'.", "rebase", true},
		{"[2026-12-13 18:31:00] ⛨ [CLASH SHIELD] Merge conflict detected in-memory with 'origin/main'; aborting rebase before disk or working tree touch.", "clash", true},
		{"[2026-12-13 18:31:05] ▲ Not committing 'projects/x/tfplan'", "warn", true},
		{"[2026-12-13 18:31:06] ✕ Push failed", "error", true},
		{"[2026-12-13 18:31:07] ◆ Targets: GitHub: a", "info", true},
		{"To github.com:YusufKaya00/k8s-hands-on-labs.git", "", false},
		{"remote: ", "", false},
		{" create mode 100644 a.txt", "", false},
		{"", "", false},
	}
	for _, r := range rows {
		name := r.kind
		if !r.ok {
			name = "dropped"
		}
		t.Run(name, func(t *testing.T) {
			e, ok := parseLogLine(r.line)
			if ok != r.ok || e.Kind != r.kind {
				t.Fatalf("parseLogLine(%q) = (%q, %v), want (%q, %v)", r.line, e.Kind, ok, r.kind, r.ok)
			}
		})
	}

	e, _ := parseLogLine(rows[0].line)
	if want := time.Date(2026, 12, 13, 18, 28, 47, 0, time.Local); !e.Time.Equal(want) {
		t.Errorf("Time = %v, want %v", e.Time, want)
	}
	if !strings.HasPrefix(e.Text, "✦ Changes detected") || e.Count != 1 {
		t.Errorf("Text/Count = %q/%d", e.Text, e.Count)
	}
}

func TestAppendEventCollapsesSettle(t *testing.T) {
	base := time.Date(2026, 12, 13, 18, 0, 0, 0, time.Local)
	ev := func(kind string, i int) Event {
		return Event{Time: base.Add(time.Duration(i) * time.Second), Kind: kind, Text: kind, Count: 1}
	}

	var evs []Event
	for i := 0; i < 14; i++ {
		evs = appendEvent(evs, ev("settle", i), 100)
	}
	if len(evs) != 1 || evs[0].Count != 14 || !evs[0].Time.Equal(ev("settle", 13).Time) {
		t.Fatalf("14 settles: %+v", evs)
	}

	evs = nil
	for i, k := range []string{"settle", "settle", "commit", "settle"} {
		evs = appendEvent(evs, ev(k, i), 100)
	}
	if len(evs) != 3 || evs[0].Count != 2 || evs[1].Count != 1 || evs[2].Count != 1 {
		t.Fatalf("mixed: %+v", evs)
	}

	evs = nil
	for i := 0; i < 5; i++ {
		evs = appendEvent(evs, ev("commit", i), 3)
	}
	if len(evs) != 3 || !evs[0].Time.Equal(ev("commit", 2).Time) || !evs[2].Time.Equal(ev("commit", 4).Time) {
		t.Fatalf("max: %+v", evs)
	}
}

func tailWrite(t *testing.T, p, s string, appendMode bool) {
	t.Helper()
	flag := os.O_CREATE | os.O_WRONLY | os.O_TRUNC
	if appendMode {
		flag = os.O_CREATE | os.O_WRONLY | os.O_APPEND
	}
	f, err := os.OpenFile(p, flag, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteString(s); err != nil {
		t.Fatal(err)
	}
}

func tailRead(t *testing.T, tl *logTail, want []string) {
	t.Helper()
	got, err := tl.readNew()
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != len(want) || (len(want) > 0 && !reflect.DeepEqual(got, want)) {
		t.Fatalf("got %q want %q", got, want)
	}
}

func TestTailReadsOnlyNew(t *testing.T) {
	p := filepath.Join(t.TempDir(), "l")
	tailWrite(t, p, "a\nb\n", false)
	tl := &logTail{path: p}
	tailRead(t, tl, []string{"a", "b"})
	tailWrite(t, p, "c\n", true)
	tailRead(t, tl, []string{"c"})
	tailRead(t, tl, nil)
}

func TestTailHoldsPartialLine(t *testing.T) {
	p := filepath.Join(t.TempDir(), "l")
	tailWrite(t, p, "a\nhal", false)
	tl := &logTail{path: p}
	tailRead(t, tl, []string{"a"})
	tailWrite(t, p, "f\n", true)
	tailRead(t, tl, []string{"half"})
}

func TestTailRestartsAfterTruncate(t *testing.T) {
	p := filepath.Join(t.TempDir(), "l")
	tailWrite(t, p, "a\nb\nc\n", false)
	tl := &logTail{path: p}
	tailRead(t, tl, []string{"a", "b", "c"})
	tailWrite(t, p, "x\n", false)
	tailRead(t, tl, []string{"x"})
}

func TestTailMissingFile(t *testing.T) {
	p := filepath.Join(t.TempDir(), "l")
	tl := &logTail{path: p}
	tailRead(t, tl, nil)
	tailWrite(t, p, "a\n", false)
	tailRead(t, tl, []string{"a"})
}

func TestLastLines(t *testing.T) {
	p := filepath.Join(t.TempDir(), "l")
	// Shifting the end by pad bytes moves the 64 KiB chunk boundaries (counted from the
	// end) across the 3-byte glyphs, so some pad value cuts a rune in half.
	for pad := 0; pad < 6; pad++ {
		var sb strings.Builder
		for i := 0; i < 4000; i++ {
			fmt.Fprintf(&sb, "line-%d ✓ ↗ padding-padding-padding\n", i)
		}
		sb.WriteString(strings.Repeat("x", pad) + "\n")
		if sb.Len() <= 2*65536 {
			t.Fatalf("fixture %d B too small for 3 chunks", sb.Len())
		}
		tailWrite(t, p, sb.String(), false)
		want := strings.Split(strings.TrimSuffix(sb.String(), "\n"), "\n")
		got, size, err := lastLines(p, 200)
		if err != nil || !reflect.DeepEqual(got, want[len(want)-200:]) || size != int64(sb.Len()) {
			t.Fatalf("pad=%d err=%v len=%d size=%d/%d", pad, err, len(got), size, sb.Len())
		}
		// n large enough to need >2 chunks and still start at a complete line
		got, _, _ = lastLines(p, 2500)
		if !reflect.DeepEqual(got, want[len(want)-2500:]) {
			t.Fatalf("pad=%d n=2500 mismatch", pad)
		}
	}
	tailWrite(t, p, strings.Repeat("line-0 ✓ ↗ padding\n", 1000), false)
	all, _, _ := lastLines(p, 5000)
	if len(all) != 1000 || !strings.HasPrefix(all[0], "line-0 ") {
		t.Fatalf("all: len=%d", len(all))
	}
	// unterminated tail: excluded, size just after last '\n'
	tailWrite(t, p, "a\nb\nfrag", false)
	got, size, _ := lastLines(p, 5)
	if !reflect.DeepEqual(got, []string{"a", "b"}) || size != 4 {
		t.Fatalf("frag: %q size=%d", got, size)
	}
}
