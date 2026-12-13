package main

import (
	"strings"
	"time"
)

// Event kinds produced by parseLogLine.
const (
	kindSettle = "settle"
	kindBatch  = "batch"
	kindCommit = "commit"
	kindPush   = "push"
	kindPushed = "pushed"
	kindPull   = "pull"
	kindRebase = "rebase"
	kindClash  = "clash"
	kindWarn   = "warn"
	kindError  = "error"
	kindInfo   = "info"
)

// Event is one daemon log line; Count > 1 only for collapsed settle events.
type Event struct {
	Time  time.Time
	Kind  string
	Text  string
	Count int
}

const logTimeLayout = "2006-01-02 15:04:05"

// parseLogLine parses "[YYYY-MM-DD HH:MM:SS] <glyph> <text>"; lines without a timestamp (git output) are dropped.
func parseLogLine(line string) (Event, bool) {
	const prefixLen = len("[") + len(logTimeLayout) + len("] ")
	if len(line) < prefixLen || line[0] != '[' || line[prefixLen-2:prefixLen] != "] " {
		return Event{}, false
	}
	ts, err := time.ParseInLocation(logTimeLayout, line[1:prefixLen-2], time.Local)
	if err != nil {
		return Event{}, false
	}
	text := line[prefixLen:]
	return Event{Time: ts, Kind: classify(text), Text: text, Count: 1}, true
}

func classify(text string) string {
	has := func(s string) bool { return strings.Contains(text, s) }
	switch {
	case strings.HasPrefix(text, "✦"):
		return kindSettle
	case strings.HasPrefix(text, "⏳"):
		return kindBatch
	case strings.HasPrefix(text, "↗"):
		return kindPush
	case strings.HasPrefix(text, "↙"):
		return kindPull
	case strings.HasPrefix(text, "⇄"):
		return kindRebase
	case strings.HasPrefix(text, "⛨"):
		return kindClash
	case strings.HasPrefix(text, "▲"):
		return kindWarn
	case strings.HasPrefix(text, "✕"):
		return kindError
	case strings.HasPrefix(text, "✓") && has("Push succeeded"):
		return kindPushed
	case strings.HasPrefix(text, "✓") && has("Committed"):
		return kindCommit
	case strings.HasPrefix(text, "✓") && has("Fast-forward pull"):
		return kindPull
	case strings.HasPrefix(text, "✓") && has("Rebase succeeded"):
		return kindRebase
	}
	return kindInfo
}

// appendEvent appends e, merging consecutive settle events, and keeps the newest max events.
func appendEvent(evs []Event, e Event, max int) []Event {
	if n := len(evs); n > 0 && e.Kind == kindSettle && evs[n-1].Kind == kindSettle {
		evs[n-1].Count++
		evs[n-1].Time = e.Time
		return evs
	}
	evs = append(evs, e)
	if len(evs) > max {
		evs = evs[len(evs)-max:]
	}
	return evs
}
