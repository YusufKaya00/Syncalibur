package main

import (
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func validCorpus(t *testing.T) []syntaxJob {
	t.Helper()
	var jobs []syntaxJob
	err := filepath.WalkDir("testdata/valid", func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		data, err := os.ReadFile(p)
		jobs = append(jobs, syntaxJob{filepath.ToSlash(p), data})
		return err
	})
	if err != nil || len(jobs) < 50 {
		t.Fatalf("%d files, %v", len(jobs), err)
	}
	return jobs
}

// Every file in testdata/valid works in its language, so none may be held, with the interpreters or without them.
func TestValidFilesAreNeverHeld(t *testing.T) {
	jobs := append(validCorpus(t), // inline because gofmt trips over it
		syntaxJob{"go/template.go", []byte("package {{ .Package }}\n\n{{ range .Types }}\ntype {{ .Name }} struct{}\n{{ end }}\n")})
	check := func(t *testing.T) {
		gate := newSyntaxGate(t.TempDir())
		defer gate.cancel()
		for i, v := range gate.check(jobs) {
			line, conflict := findConflict(jobs[i].path, jobs[i].data, false)
			if v.state == syntaxRejected {
				t.Errorf("%s: %s", jobs[i].path, v.reason)
			}
			if conflict && v.state != syntaxAccepted {
				t.Errorf("%s: conflict marker in line %d", jobs[i].path, line)
			}
			if hit, err := contentVerdict(jobs[i].path, strings.NewReader(string(jobs[i].data))); hit != nil || err != nil {
				t.Errorf("%s: %v %v", jobs[i].path, hit, err)
			}
		}
	}
	t.Run("installed interpreters", check)
	t.Run("no interpreters", func(t *testing.T) {
		t.Setenv("PATH", t.TempDir())
		check(t)
	})
}

var truncatedFiles = map[string]string{
	"a.py":       "def f():\n    return [1, 2,\n",
	"a.js":       "function f() {\n  return `a ${1\n",
	"a.mjs":      "import a from 'a';\nexport function f() {\n",
	"a.cjs":      "module.exports = { a: 1,\n",
	"jsx.js":     "export default () => { return <p>{x</p>;\n",
	"a.ts":       "export class A {\n  f(): void {\n",
	"a.tsx":      "export const A = () => { return <p>{x}</p>;\n",
	"a.jsx":      "const A = () => <p>{x</p>;\n",
	"a.rb":       "def f\n  puts 'x'\n",
	"a.php":      "<?php\nfunction f() {\n  echo 1;\n",
	"a.sh":       "if true; then\n  echo x\n",
	"a.bash":     "echo \"x\n",
	"a.go":       "package a\n\nfunc f() {\n",
	"a.java":     "class A {\n  void f() {\n",
	"a.kt":       "fun f() {\n  println(\"${x}\")\n",
	"a.scala":    "object A {\n  def f = {\n",
	"a.rs":       "fn f<'a>(x: &'a str) {\n",
	"a.swift":    "func f() {\n  print(\"\\(x)\")\n",
	"a.cs":       "class A {\n  void F() {\n",
	"a.c":        "#ifdef X\nint f(void) {\n#else\nint f(int a) {\n#endif\n",
	"a.cpp":      "auto s = R\"(abc\n",
	"a.h":        "struct s {\n  int x;\n",
	"a.lua":      "local t = {\n  a = 1,\n",
	"a.css":      ".a {\n  color: red;\n",
	"a.scss":     ".a { .b { color: red; }\n",
	"a.less":     ".a { .b { color: red; }\n",
	"a.sql":      "INSERT INTO t VALUES (1, 'x'\n",
	"a.json":     "{\"a\": [1, 2\n",
	"b.json":     "{\"a\": 1} trailing\n",
	"a.yaml":     "a: {b: 1,\n",
	"a.yml":      "a: \"open\nb: 1\n",
	"Dockerfile": "FROM alpine\nRUN <<EOF\necho\n",
	"a.tf":       "resource \"a\" \"b\" {\n  c = 1\n",
	"a.hcl":      "a = <<EOF\ntext\n",
	"new.mjs":    "export async function f() {\n  await using a = b();\n",
	"new.py":     "x = t\"{a}\"\ny = (1,\n",
	"b.yaml":     "a: {{ .Values.x\nb: 1\n",
	"c.yaml":     "a: |\n  {{ x\nb: [1,\n",
	"nan.json":   "{\"a\": NaN, \"b\": [Infinity\n",
}

func TestTruncatedFilesAreHeld(t *testing.T) {
	needs := map[string]string{".rb": "ruby", ".php": "php", ".sh": "bash", ".bash": "bash"}
	var jobs []syntaxJob
	for name, content := range truncatedFiles {
		if tool := needs[filepath.Ext(name)]; tool != "" {
			if _, err := exec.LookPath(tool); err != nil {
				t.Logf("%s is not installed", tool)
				continue
			}
		}
		jobs = append(jobs, syntaxJob{name, []byte(content)})
	}
	gate := newSyntaxGate(t.TempDir())
	defer gate.cancel()
	for i, v := range gate.check(jobs) {
		if v.state != syntaxRejected {
			t.Errorf("%s was not held", jobs[i].path)
		}
	}
	t.Setenv("PATH", t.TempDir())
	bare := newSyntaxGate(t.TempDir())
	defer bare.cancel()
	for i, v := range bare.check(jobs) {
		if needs[filepath.Ext(jobs[i].path)] == "" && v.state != syntaxRejected {
			t.Errorf("%s was not held without interpreters", jobs[i].path)
		}
	}
}

func TestPreflightLeavesNoFilesBehind(t *testing.T) {
	r := newTestRepo(t)
	for name, content := range truncatedFiles {
		r.write("bad/"+name, content)
	}
	r.write("d/a.py", "x = 1\n")
	r.write("d/a.js", "let x = 1;\n")
	before := r.git("status", "--porcelain", "-uall", "--ignored")
	if runtime.GOOS != "windows" {
		for _, dir := range []string{"d", "bad", "."} {
			dir := filepath.Join(r.dir, dir)
			if err := os.Chmod(dir, 0555); err != nil {
				t.Fatal(err)
			}
			defer os.Chmod(dir, 0755)
		}
	}
	res := r.preflight()
	for _, held := range res.held {
		if strings.HasPrefix(held, "d/") {
			t.Errorf("%s was held\n%s", held, res.out)
		}
	}
	if after := r.git("status", "--porcelain", "-uall", "--ignored"); after != before {
		t.Errorf("preflight changed the working tree:\n%s", after)
	}
}

func TestSyntaxHoldComparesWithHEAD(t *testing.T) {
	r := newTestRepo(t)
	r.write("odd.json", "not json (v1)\n")
	r.write("good.json", "{}\n")
	r.write("odd.yaml", "<<<<<<< a\n=======\n>>>>>>> b\n")
	r.write("old/moved.json", "not json either\n")
	r.commit("init")
	r.write("odd.json", "not json (v2)\n")
	r.write("good.json", "{\"a\":\n")
	r.write("odd.yaml", "<<<<<<< a\nx\n=======\n>>>>>>> b\n")
	r.write("new.json", "not json\n")
	if err := os.Rename(filepath.Join(r.dir, "old"), filepath.Join(r.dir, "new")); err != nil {
		t.Fatal(err)
	}
	wantNames(t, "working tree", r.preflight().held, "good.json", "new.json")
	r.git("add", "-A")
	wantNames(t, "index", r.preflight("--staged-only").held, "good.json", "new.json")
}

func TestSyntaxMessagesQuoteNoSource(t *testing.T) {
	secret := "hunter2" + "S3cr"
	r := newTestRepo(t)
	r.write("a.py", "PW = \""+secret+"\n")
	r.write("b.py", "PW = "+secret+" "+secret+"\n")
	r.write("a.js", "let pw = "+secret+" "+secret+";\n")
	r.write("b.js", "let pw = \""+secret+"\n")
	r.write("a.rb", "pw = \""+secret+"\n")
	r.write("b.rb", "pw = ("+secret+" "+secret+" 1\n")
	r.write("a.php", "<?php $pw = "+secret+" \""+secret+"\";\n")
	r.write("a.sh", "pw=\""+secret+"\n")
	r.write("b.sh", "f ("+secret+"\n")
	r.write("a.go", "package a\nvar pw = \""+secret+"\n")
	r.write("b.go", "package a\nvar pw = 1 "+secret+"\n")
	r.write("a.json", "{\"pw\": "+secret+"\n")
	r.write("a.ts", "const pw = [\""+secret+"\";\n")
	r.write("Dockerfile", secret+" x\n")
	res := r.preflight()
	if len(res.held) < 9 {
		t.Errorf("held only %q", res.held)
	}
	if strings.Contains(res.out, secret) {
		t.Errorf("source text in the report:\n%s", res.out)
	}
	if !strings.Contains(res.out, "a.go:2: ") {
		t.Errorf("no file and line in the report:\n%s", res.out)
	}
}

func fakeTool(t *testing.T, dir, name, script string) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("needs a POSIX shell")
	}
	if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"+script), 0755); err != nil {
		t.Fatal(err)
	}
}

func TestSyntaxGateNeverRunsRepositoryTools(t *testing.T) {
	r := newTestRepo(t)
	marker := filepath.Join(t.TempDir(), "ran")
	r.write("bin/x", "")
	link := filepath.Join(t.TempDir(), "bin")
	if err := os.Symlink(filepath.Join(r.dir, "bin"), link); err != nil {
		t.Skip(err)
	}
	for _, tool := range []string{"python3", "python", "node", "ruby", "php", "bash", "tsc", "javac"} {
		fakeTool(t, filepath.Join(r.dir, "bin"), tool, "echo "+tool+" >> "+marker+"\n")
	}
	r.write("a.py", "x = 1\n")
	r.write("a.js", "1\n")
	r.write("a.ts", "1\n")
	r.write("a.rb", "1\n")
	r.write("a.php", "1\n")
	r.write("a.sh", "echo\n")
	r.write("A.java", "class A {}\n")
	shimDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(shimDir, "python3"), []byte("#!/usr/bin/env bash\nexit 1\n"), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", strings.Join([]string{filepath.Join(r.dir, "bin"), link, "bin", shimDir, os.Getenv("PATH")}, string(os.PathListSeparator)))
	if res := r.preflight(); res.code != exitClean {
		t.Errorf("code %d\n%s", res.code, res.out)
	}
	if out, err := os.ReadFile(marker); err == nil {
		t.Errorf("tools from the repository were run: %s", out)
	}
}

func TestSyntaxGateSurvivesBadInterpreters(t *testing.T) {
	jobs := []syntaxJob{{"a.py", []byte("x = 1\n")}, {"b.py", []byte("x = 2\n")}, {"a.js", []byte("1\n")}, {"a.rb", []byte("1\n")}, {"a.php", []byte("1\n")}}
	for name, script := range map[string]string{
		"fails": "exit 1\n", "garbage": "echo hello\n", "dies": "echo 'v 3 13'; exit 0\n",
		"old version": "echo 'v 1 0'; cat > /dev/null; echo 'bad 1 invalid syntax'; echo 'bad 1 syntax error'\n",
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			for _, tool := range []string{"python3", "node", "ruby", "php"} {
				fakeTool(t, dir, tool, script)
			}
			t.Setenv("PATH", dir+string(os.PathListSeparator)+"/usr/bin"+string(os.PathListSeparator)+"/bin")
			gate := newSyntaxGate(t.TempDir())
			defer gate.cancel()
			for i, v := range gate.check(jobs) {
				if v.state == syntaxRejected {
					t.Errorf("%s held: %s", jobs[i].path, v.reason)
				}
			}
		})
	}
}

func TestSyntaxGateIsFastOnBulkChanges(t *testing.T) {
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("python3 is not installed")
	}
	dir := t.TempDir()
	count := filepath.Join(dir, "count")
	fakeTool(t, dir, "python3", "echo x >> "+count+"\nexec "+python+" \"$@\"\n")
	r := newTestRepo(t)
	for i := 0; i < 1000; i++ {
		r.write(fmt.Sprintf("m%d/f%d.py", i%10, i), fmt.Sprintf("def f%d():\n    return %d\n", i, i))
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	r.git("add", "-A")
	start := time.Now()
	if res := r.preflight("--staged-only"); res.code != exitClean {
		t.Fatalf("code %d\n%s", res.code, res.out)
	}
	msg := generateCommitMessage(r.dir)
	if took := time.Since(start); took > 10*time.Second {
		t.Errorf("preflight and commit-msg took %s", took)
	}
	if !strings.Contains(msg, "+998 more") {
		t.Errorf("message %q", msg)
	}
	runs, _ := os.ReadFile(count)
	if n := strings.Count(string(runs), "x"); n < 1 || n > 8 {
		t.Errorf("python3 was started %d times", n)
	}
}

func TestSyntaxBudgetNeverStopsTheSecretScan(t *testing.T) {
	r := newTestRepo(t)
	r.write("a.json", "{\"a\":")
	r.write("k.py", "k = '"+fakeGitHubToken+"'\n")
	root, err := gitTopLevel(r.dir)
	if err != nil {
		t.Fatal(err)
	}
	items, err := listChanges(root, "", false)
	if err != nil {
		t.Fatal(err)
	}
	scan := &repoScan{root: root, items: items, secrets: true, syntax: true, conflict: true, gate: newSyntaxGate(root)}
	scan.gate.cancel()
	if err := scan.run(); err != nil {
		t.Fatal(err)
	}
	if scan.findings[0] != (finding{}) || scan.findings[1].secret == "" {
		t.Errorf("findings %+v", scan.findings)
	}
}

func TestConflictMarkers(t *testing.T) {
	conflict := "<<<<<<< HEAD\nmine\n=======\ntheirs\n>>>>>>> other\n"
	for _, tc := range []struct {
		name, content string
		line          int
	}{
		{"a.txt", conflict, 1},
		{"a.md", "text\n\n" + strings.ReplaceAll(conflict, "\n", "\r\n"), 3},
		{"a.md", "```\ncode\n```\n" + conflict, 4},
		{"a.md", "<<<<<<< HEAD\n```\n=======\n~~~\n>>>>>>> x\n", 1},
		{"a.yaml", "<<<<<<<\n||||||| base\n=======\n>>>>>>>\n", 1},
		{"a.md", "```\n" + conflict + "```\n", 0},
		{"a.md", "~~~~ text\n```\n" + conflict + "~~~~\n", 0},
		{"a.adoc", "----\n" + conflict + "----\n", 0},
		{"a.md", "Title\n=======\n", 0},
		{"a.txt", ">>>>>>> quoted\n=======\n<<<<<<< x\n", 0},
		{"a.txt", "<<<<<<< a\n>>>>>>> b\n", 0},
		{"a.txt", "<<<<<<<<\n=======\n>>>>>>>>\n", 0},
		{"a.txt", " " + strings.ReplaceAll(conflict, "\n", "\n "), 0},
	} {
		line, found := findConflict(tc.name, []byte(tc.content), false)
		if found != (tc.line > 0) || line != tc.line {
			t.Errorf("%s %q: line %d, found %v", tc.name, tc.content, line, found)
		}
	}
	if _, found := findConflict("a.md", []byte("```\n"+conflict+"```\n"), true); !found {
		t.Error("strict mode ignored a marker in a code block")
	}
}

func TestPreflightDuringMerge(t *testing.T) {
	r := newTestRepo(t)
	r.write("a.md", "```\nbase\n```\n")
	r.commit("init")
	branch := strings.TrimSpace(r.git("symbolic-ref", "--short", "HEAD"))
	r.git("checkout", "-q", "-b", "other")
	r.write("a.md", "```\ntheirs\n```\n")
	r.commit("theirs")
	r.git("checkout", "-q", branch)
	r.write("a.md", "```\nmine\n```\n")
	r.commit("mine")
	if err := exec.Command("git", "-C", r.dir, "merge", "-q", "other").Run(); err == nil {
		t.Fatal("no conflict")
	}
	wantNames(t, "working tree", r.preflight().held, "a.md")
	wantNames(t, "index", r.preflight("--staged-only").held, "a.md")
	r.git("add", "a.md")
	wantNames(t, "marked as resolved", r.preflight("--staged-only").held, "a.md")
	r.write("a.md", "```\nboth\n```\n")
	r.git("add", "a.md")
	wantNames(t, "resolved", r.preflight("--staged-only").held)
}

func TestLexicalCheckTerminates(t *testing.T) {
	start := time.Now()
	for _, unit := range []string{"\"", "'", "`", "`${", "/", "/*", "(", "\"${\"", "\\", "\"\"\"", "#if\n(\n"} {
		src := []byte(strings.Repeat(unit, 200_000/len(unit)))
		for ext := range lexicalRules {
			checkLexicalBalance(src, ext)
		}
		checkSQL(src)
		checkCSS(src, ".css")
		checkYAML(src)
		checkJSON(src)
		balanced(src, hclRules)
	}
	if took := time.Since(start); took > 60*time.Second {
		t.Errorf("took %s", took)
	}
}
