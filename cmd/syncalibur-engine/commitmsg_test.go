package main

import (
	"strings"
	"testing"
)

func TestCommitMessageForManyFiles(t *testing.T) {
	r := newTestRepo(t)
	r.write("a/one.py", "import os\n\n\ndef first():\n    a = 1\n    b = 2\n    c = 3\n    d = 4\n    return a\n")
	r.write("tab\tname.md", "x\n")
	r.commit("init")
	r.write("a/one.py", "import os\n\n\ndef first():\n    a = 1\n    b = 2\n    c = 3\n    d = 5\n    return a\n")
	r.write("a/new.py", "def other():\n    pass\n")
	r.git("add", "-A")
	if msg := generateCommitMessage(r.dir); !strings.Contains(msg, "first()") {
		t.Errorf("symbol of the modified file is missing: %q", msg)
	}
	r.commit("next")
	r.write("tab\tname.md", "y\n")
	r.git("add", "-A")
	if msg := generateCommitMessage(r.dir); strings.ContainsAny(msg, "\t\n") || !strings.Contains(msg, "(+1/-1)") {
		t.Errorf("message %q", msg)
	}
}
