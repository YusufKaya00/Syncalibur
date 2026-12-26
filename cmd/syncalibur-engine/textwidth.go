package main

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// Terminal cells taken by the ranges that are two columns wide everywhere: CJK, Hangul, fullwidth forms and the
// characters with a default emoji presentation. Symbols such as ✓ ● ⛨ ⚔ are one column.
var wideRanges = [][2]rune{
	{0x1100, 0x115F}, {0x231A, 0x231B}, {0x2329, 0x232A}, {0x23E9, 0x23EC}, {0x23F0, 0x23F0}, {0x23F3, 0x23F3},
	{0x25FD, 0x25FE}, {0x2614, 0x2615}, {0x2648, 0x2653}, {0x267F, 0x267F}, {0x2693, 0x2693}, {0x26A1, 0x26A1},
	{0x26AA, 0x26AB}, {0x26BD, 0x26BE}, {0x26C4, 0x26C5}, {0x26CE, 0x26CE}, {0x26D4, 0x26D4}, {0x26EA, 0x26EA},
	{0x26F2, 0x26F3}, {0x26F5, 0x26F5}, {0x26FA, 0x26FA}, {0x26FD, 0x26FD}, {0x2705, 0x2705}, {0x270A, 0x270B},
	{0x2728, 0x2728}, {0x274C, 0x274C}, {0x274E, 0x274E}, {0x2753, 0x2755}, {0x2757, 0x2757}, {0x2795, 0x2797},
	{0x27B0, 0x27B0}, {0x27BF, 0x27BF}, {0x2B1B, 0x2B1C}, {0x2B50, 0x2B50}, {0x2B55, 0x2B55}, {0x2E80, 0x303E},
	{0x3041, 0x33FF}, {0x3400, 0x4DBF}, {0x4E00, 0x9FFF}, {0xA000, 0xA4CF}, {0xA960, 0xA97F}, {0xAC00, 0xD7A3},
	{0xF900, 0xFAFF}, {0xFE10, 0xFE19}, {0xFE30, 0xFE6F}, {0xFF00, 0xFF60}, {0xFFE0, 0xFFE6}, {0x16FE0, 0x18DFF},
	{0x1AFF0, 0x1B2FF}, {0x1F004, 0x1F004}, {0x1F0CF, 0x1F0CF}, {0x1F18E, 0x1F18E}, {0x1F191, 0x1F19A},
	{0x1F1E6, 0x1F202}, {0x1F210, 0x1F23B}, {0x1F240, 0x1F248}, {0x1F250, 0x1F251}, {0x1F260, 0x1F265},
	{0x1F300, 0x1F64F}, {0x1F680, 0x1F6FF}, {0x1F7E0, 0x1F7EB}, {0x1F7F0, 0x1F7F0}, {0x1F900, 0x1FAFF},
	{0x20000, 0x3FFFD},
}

func runeWidth(r rune) int {
	if r < 0x300 {
		return 1
	}
	if unicode.In(r, unicode.Mn, unicode.Me, unicode.Cf) {
		return 0
	}
	lo, hi := 0, len(wideRanges)
	for lo < hi {
		mid := (lo + hi) / 2
		switch {
		case r < wideRanges[mid][0]:
			hi = mid
		case r > wideRanges[mid][1]:
			lo = mid + 1
		default:
			return 2
		}
	}
	return 1
}

// escapeLen returns the length of the ANSI sequence s starts with (s[0] is ESC).
func escapeLen(s string) int {
	if len(s) < 2 {
		return len(s)
	}
	switch s[1] {
	case '[': // CSI: parameters, then a final byte @..~
		for i := 2; i < len(s); i++ {
			if s[i] >= 0x40 && s[i] <= 0x7e {
				return i + 1
			}
		}
		return len(s)
	case ']', 'P', '^', '_', 'X': // OSC, DCS, ...: up to BEL or ESC \
		for i := 2; i < len(s); i++ {
			if s[i] == 7 {
				return i + 1
			}
			if s[i] == 0x1b && i+1 < len(s) && s[i+1] == '\\' {
				return i + 2
			}
		}
		return len(s)
	}
	_, n := utf8.DecodeRuneInString(s[1:])
	return 1 + n
}

// cleanText makes foreign text (log lines, paths, git output) safe to draw: no escape sequences, control characters,
// direction overrides or invalid UTF-8. Of a line rewritten with \r only the last version is kept, as on a terminal.
func cleanText(s string) string {
	if strings.ContainsRune(s, '\r') {
		parts := strings.Split(s, "\r")
		s = ""
		for i := len(parts) - 1; i >= 0 && s == ""; i-- {
			s = cleanText(parts[i])
		}
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); {
		if s[i] == 0x1b {
			i += escapeLen(s[i:])
			continue
		}
		r, n := utf8.DecodeRuneInString(s[i:])
		i += n
		switch {
		case r == '\t':
			b.WriteString("    ")
		case unicode.IsControl(r), unicode.Is(unicode.Cf, r), r == 0xFE0F:
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

// cellWidth is the number of terminal columns of s, ignoring colour sequences.
func cellWidth(s string) int {
	w := 0
	for i := 0; i < len(s); {
		if s[i] == 0x1b {
			i += escapeLen(s[i:])
			continue
		}
		r, n := utf8.DecodeRuneInString(s[i:])
		w += runeWidth(r)
		i += n
	}
	return w
}

// cutCells returns the part of s from column skip that fits in max columns, ending in "…" when text was cut off.
// Colour sequences are kept and don't count.
func cutCells(s string, skip, max int) string {
	if max <= 0 {
		return ""
	}
	var b strings.Builder
	total := cellWidth(s) - skip
	limit := max
	if total > max {
		limit = max - 1
	}
	col, used, styled, full := 0, 0, false, false
	for i := 0; i < len(s); {
		if s[i] == 0x1b {
			n := escapeLen(s[i:])
			b.WriteString(s[i : i+n])
			styled = true
			i += n
			continue
		}
		r, n := utf8.DecodeRuneInString(s[i:])
		w := runeWidth(r)
		if !full && col >= skip {
			if used+w <= limit {
				b.WriteString(s[i : i+n])
				used += w
			} else {
				full = true
			}
		}
		col += w
		i += n
	}
	if total > max {
		b.WriteString("…")
	}
	if styled {
		b.WriteString(cReset)
	}
	return b.String()
}

func padCells(s string, width int) string {
	if w := cellWidth(s); w < width {
		return s + strings.Repeat(" ", width-w)
	}
	return s
}

// fitCells cuts or pads s to exactly width columns.
func fitCells(s string, width int) string { return padCells(cutCells(s, 0, width), width) }

// cutLeft keeps the end of plain text, which is the telling part of a path.
func cutLeft(s string, max int) string {
	if cellWidth(s) <= max {
		return s
	}
	r := []rune(s)
	w := 0
	i := len(r)
	for i > 0 && w+runeWidth(r[i-1]) <= max-1 {
		i--
		w += runeWidth(r[i])
	}
	if max <= 0 {
		return ""
	}
	return "…" + string(r[i:])
}
