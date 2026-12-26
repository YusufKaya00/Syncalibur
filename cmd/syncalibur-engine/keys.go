package main

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// key is one key press. Name is set for special keys, Rune for text; Pasted text must never trigger a command.
type key struct {
	Name   string
	Rune   rune
	Pasted bool
}

// keyDecoder turns terminal input into keys. It keeps sequences that were cut at the end of a read.
type keyDecoder struct {
	pending []byte
	pasting bool
}

func (d *keyDecoder) decode(data []byte) []key {
	if len(data) == 0 {
		return nil
	}
	lone := len(data) == 1 && len(d.pending) == 0
	buf := append(d.pending, data...)
	d.pending = nil
	var out []key
	add := func(k key) {
		k.Pasted = d.pasting
		out = append(out, k)
	}
	for i := 0; i < len(buf); {
		c := buf[i]
		rest := buf[i+1:]
		switch {
		case c == 27 && len(rest) == 0:
			if !lone {
				d.pending = []byte{27} // the start of a sequence, or Esc right after another key: the next read tells
				return out
			}
			add(key{Name: "esc"})
			i++
		case c == 27 && rest[0] == 27:
			add(key{Name: "esc"})
			i++
		case c == 27 && (rest[0] == '[' || rest[0] == 'O'):
			end := 1
			for end < len(rest) && (rest[end] < 0x40 || rest[end] > 0x7e) {
				end++
			}
			if end == len(rest) {
				if len(rest) < 32 {
					d.pending = append([]byte{}, buf[i:]...)
				}
				return out
			}
			params, final := string(rest[1:end]), rest[end]
			i += end + 2
			name := map[byte]string{'A': "up", 'B': "down", 'C': "right", 'D': "left", 'H': "home", 'F': "end"}[final]
			if final == '~' {
				params, _, _ = strings.Cut(params, ";")
				name = map[string]string{"1": "home", "7": "home", "4": "end", "8": "end", "5": "pgup", "6": "pgdn"}[params]
				if params == "200" || params == "201" {
					d.pasting = params == "200"
				}
			}
			if name != "" {
				add(key{Name: name})
			}
		case c == 27: // Alt+key: not a shortcut of ours, and not the bare key either
			_, n := utf8.DecodeRune(rest)
			i += 1 + n
		case c < 32 || c == 127:
			name := map[byte]string{3: "ctrl-c", 28: "ctrl-c", 13: "enter", 10: "enter", 8: "backspace", 127: "backspace", 21: "ctrl-u"}[c]
			if name != "" {
				add(key{Name: name})
			}
			i++
		default:
			if !utf8.FullRune(buf[i:]) {
				d.pending = append([]byte{}, buf[i:]...)
				return out
			}
			r, n := utf8.DecodeRune(buf[i:])
			if r != utf8.RuneError && !unicode.IsControl(r) {
				add(key{Rune: r})
			}
			i += n
		}
	}
	return out
}
