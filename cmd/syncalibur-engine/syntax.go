package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"go/parser"
	"go/scanner"
	"go/token"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ==============================================================================
// Syntax gate: holds files that look half-written
// ==============================================================================
//
// A false hold keeps a working file from syncing, a missed typo only makes an ugly commit. So a file is held only when a
// real parser rejects it, or, for languages without one, when a bracket or string is left open. Anything uncertain
// passes. Files reach the parsers through stdin: nothing is written to the repository and nothing in it is executed.

const (
	syntaxBudget  = 20 * time.Second
	syntaxMaxSize = 2 << 20
)

type syntaxState int

const (
	syntaxUnknown  syntaxState = iota // no check for this file, or it could not run
	syntaxAccepted                    // a real parser accepted it
	syntaxRejected
)

type syntaxJob struct {
	path string
	data []byte
}

type syntaxVerdict struct {
	state  syntaxState
	reason string // "line 3: message", never source text
}

func rejected(line int, msg string) syntaxVerdict {
	msg = withoutSourceText(msg)
	if line > 0 {
		msg = fmt.Sprintf("line %d: %s", line, msg)
	}
	return syntaxVerdict{syntaxRejected, msg}
}

func verdictOf(ok bool, reason string) syntaxVerdict {
	if ok {
		return syntaxVerdict{}
	}
	return syntaxVerdict{syntaxRejected, reason}
}

var quotedSourceRegex = regexp.MustCompile("'[^']{4,}'|\"[^\"]{4,}\"|`[^`']{4,}['`]")
var syntaxKeywordRegex = regexp.MustCompile("^.(?:except|finally|else|elif|then|done|esac|end|endif|case|while|until|package|import).$")

// withoutSourceText removes identifiers and strings that parsers quote back: alerts carry these messages to webhooks, and
// a half-typed password is a typical syntax error.
func withoutSourceText(msg string) string {
	if i := strings.Index(msg, ", found "); i >= 0 {
		msg = msg[:i]
	}
	msg = quotedSourceRegex.ReplaceAllStringFunc(msg, func(q string) string {
		if syntaxKeywordRegex.MatchString(q) {
			return q
		}
		return "…"
	})
	if len(msg) > 160 {
		msg = strings.ToValidUTF8(msg[:160], "") + "…"
	}
	return strings.TrimSpace(msg)
}

type syntaxLanguage int

const (
	langNone syntaxLanguage = iota
	langGo
	langPython
	langJS
	langRuby
	langPHP
	langShell
	langJSON
	langYAML
	langDockerfile
	langSQL
	langCSS
	langLexical
)

var languageByExt = map[string]syntaxLanguage{
	".go": langGo, ".py": langPython, ".js": langJS, ".mjs": langJS, ".cjs": langJS, ".rb": langRuby, ".php": langPHP,
	".sh": langShell, ".bash": langShell, ".json": langJSON, ".jsonc": langJSON, ".yaml": langYAML, ".yml": langYAML,
	".sql": langSQL, ".css": langCSS, ".scss": langCSS, ".less": langCSS, ".tf": langLexical, ".tfvars": langLexical, ".hcl": langLexical,
}

func languageOf(name string) syntaxLanguage {
	base := strings.ToLower(path.Base(name))
	ext := path.Ext(base)
	switch {
	case base == "dockerfile" || base == "containerfile" || strings.HasSuffix(base, ".dockerfile"):
		return langDockerfile
	case strings.HasPrefix(base, "dockerfile."):
		switch ext {
		case ".dockerignore", ".md", ".txt", ".in", ".j2", ".jinja", ".jinja2", ".tmpl", ".tpl", ".template", ".erb", ".bak", ".orig":
			return langNone
		}
		return langDockerfile
	}
	if lang, ok := languageByExt[ext]; ok {
		return lang
	}
	if lexicalRules[ext] != nil {
		return langLexical
	}
	return langNone
}

// wantsSyntaxCheck: whether the content has to be kept in memory for the gate.
func wantsSyntaxCheck(name string, size int64) bool {
	return size <= syntaxMaxSize && languageOf(name) != langNone
}

var templateTagRegex = regexp.MustCompile(`\{%.*?%\}|<%.*?%>|\{\{-?\s*[\w.$|:"' ()-]+\s*-?\}\}`)

// looksTemplated: Jinja, ERB, Handlebars and cookiecutter sources carry the extension of what they generate.
func looksTemplated(job syntaxJob) bool {
	return strings.Contains(job.path, "{{") || templateTagRegex.Match(job.data)
}

// syntaxGate finds interpreters once and stops checking when the time budget is used up.
type syntaxGate struct {
	root     string // interpreters inside the repository are never used
	ctx      context.Context
	cancel   context.CancelFunc
	mu       sync.Mutex
	tools    map[string]string
	oldBash  bool
	bashOnce sync.Once
}

func newSyntaxGate(root string) *syntaxGate {
	g := &syntaxGate{root: root, tools: make(map[string]string)}
	g.ctx, g.cancel = context.WithTimeout(context.Background(), syntaxBudget)
	return g
}

func (g *syntaxGate) tool(name string) string {
	g.mu.Lock()
	defer g.mu.Unlock()
	if p, ok := g.tools[name]; ok {
		return p
	}
	p := findToolOutside(name, g.root)
	if p == "" && name == "bash" && runtime.GOOS == "windows" {
		for _, candidate := range []string{`C:\Program Files\Git\bin\bash.exe`, `C:\Program Files\Git\usr\bin\bash.exe`, `C:\Git\bin\bash.exe`} {
			if _, err := os.Stat(candidate); err == nil {
				p = candidate
				break
			}
		}
	}
	g.tools[name] = p
	return p
}

func canonicalRoot(root string) string {
	if root == "" {
		return ""
	}
	if abs, err := filepath.Abs(root); err == nil {
		root = abs
	}
	if realRoot, err := filepath.EvalSymlinks(root); err == nil {
		return realRoot
	}
	return root
}

func isWithinRoot(realRoot, target string) bool {
	if realRoot == "" {
		return false
	}
	rel, err := filepath.Rel(realRoot, target)
	if err != nil {
		// Different Windows volumes cannot be inside realRoot; on the same volume, fail closed.
		return filepath.VolumeName(realRoot) == filepath.VolumeName(target)
	}
	return !leavesRoot(rel)
}

// safePathDirsOutside returns absolute PATH directories that resolve outside root.
func safePathDirsOutside(root string) []string {
	realRoot := canonicalRoot(root)
	var dirs []string
	for _, dir := range filepath.SplitList(os.Getenv("PATH")) {
		if !filepath.IsAbs(dir) {
			continue
		}
		realDir, err := filepath.EvalSymlinks(dir)
		if err != nil {
			continue
		}
		if isWithinRoot(realRoot, realDir) {
			continue
		}
		dirs = append(dirs, dir)
	}
	return dirs
}

// findToolOutside is exec.LookPath without directories inside root (node_modules/.bin, .venv/bin put on PATH by direnv).
func findToolOutside(name, root string) string {
	realRoot := canonicalRoot(root)
	for _, dir := range safePathDirsOutside(root) {
		p, err := exec.LookPath(filepath.Join(dir, name))
		if err != nil {
			continue
		}
		if realP, err := filepath.EvalSymlinks(p); err == nil {
			if isWithinRoot(realRoot, realP) {
				continue
			}
		}
		return p
	}
	return ""
}

func (g *syntaxGate) command(bin string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(g.ctx, bin, args...)
	cmd.Dir = os.TempDir() // version managers read .tool-versions from the current directory
	safePath := strings.Join(safePathDirsOutside(g.root), string(os.PathListSeparator))
	env := cleanProcessEnv()
	filtered := make([]string, 0, len(env)+2)
	for _, kv := range env {
		if strings.HasPrefix(strings.ToUpper(kv), "PATH=") {
			continue
		}
		filtered = append(filtered, kv)
	}
	filtered = append(filtered, "PATH="+safePath, "LC_ALL=C")
	cmd.Env = filtered
	cmd.WaitDelay = time.Second
	return cmd
}

// check returns one verdict per job.
func (g *syntaxGate) check(jobs []syntaxJob) []syntaxVerdict {
	verdicts := make([]syntaxVerdict, len(jobs))
	byLang := make(map[syntaxLanguage][]int)
	var single []int
	for i, job := range jobs {
		if int64(len(job.data)) > syntaxMaxSize || len(bytes.TrimSpace(job.data)) == 0 || bytes.IndexByte(job.data, 0) >= 0 {
			continue
		}
		switch lang := languageOf(job.path); lang {
		case langNone:
		case langPython, langJS, langRuby, langPHP:
			byLang[lang] = append(byLang[lang], i)
		default:
			single = append(single, i)
		}
	}
	for lang, idx := range byLang {
		g.checkBatch(interpreters[lang], jobs, idx, verdicts)
	}
	eachParallel(len(single), func(k int) {
		if g.ctx.Err() == nil {
			verdicts[single[k]] = g.checkOne(jobs[single[k]])
		}
	})
	for i := range verdicts {
		if verdicts[i].state == syntaxRejected && languageOf(jobs[i].path) != langYAML && looksTemplated(jobs[i]) {
			verdicts[i] = syntaxVerdict{}
		}
	}
	return verdicts
}

func eachParallel(n int, fn func(i int)) {
	var wg sync.WaitGroup
	next := make(chan int)
	for w := 0; w < min(n, runtime.NumCPU()); w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range next {
				fn(i)
			}
		}()
	}
	for i := 0; i < n; i++ {
		next <- i
	}
	close(next)
	wg.Wait()
}

func (g *syntaxGate) checkOne(job syntaxJob) syntaxVerdict {
	switch languageOf(job.path) {
	case langGo:
		return checkGo(job.data)
	case langShell:
		return g.checkShell(job.data)
	case langJSON:
		return checkJSON(job.data)
	case langYAML:
		return verdictOf(checkYAML(job.data))
	case langDockerfile:
		return verdictOf(checkDockerfile(job.data))
	case langSQL:
		return verdictOf(checkSQL(job.data))
	case langCSS:
		return verdictOf(checkCSS(job.data, path.Ext(strings.ToLower(job.path))))
	}
	ext := strings.ToLower(path.Ext(job.path))
	switch ext {
	case ".tf", ".tfvars", ".hcl":
		return verdictOf(balanced(job.data, hclRules))
	}
	return verdictOf(checkLexicalBalance(job.data, ext))
}

func checkGo(data []byte) syntaxVerdict {
	_, err := parser.ParseFile(token.NewFileSet(), "", data, parser.SkipObjectResolution)
	if err == nil {
		return syntaxVerdict{state: syntaxAccepted}
	}
	var list scanner.ErrorList
	if errors.As(err, &list) && len(list) > 0 {
		return rejected(list[0].Pos.Line, list[0].Msg)
	}
	return rejected(0, "Go syntax error")
}

// ------------------------------------------------------------------------------
// Interpreters that parse many files in one process
// ------------------------------------------------------------------------------
//
// Protocol: for every file "<length>\n<bytes>" goes to stdin. The program answers "v <major> <minor>" once and then one
// line per file: "ok", "unknown" or "bad <line> <message>". It only ever parses.

type interpreter struct {
	tool, fallback string
	args           []string
	modern         [2]int         // older versions reject newer syntax, so only cut-off files count there
	newer          []newerSyntax  // the same for what came after that version
	incomplete     *regexp.Regexp // messages of a cut-off file
	otherDialect   *regexp.Regexp // messages about valid code of another version of the language
	secondOpinion  func(syntaxJob) (syntaxVerdict, bool)
	lexical        string // rules to use when the interpreter is missing
}

type newerSyntax struct {
	since [2]int
	re    *regexp.Regexp // finds it, and may find too much
}

func olderThan(version, other [2]int) bool {
	return version[0] < other[0] || version[0] == other[0] && version[1] < other[1]
}

var interpreters = map[syntaxLanguage]interpreter{
	langPython: {
		tool: "python3", fallback: "python", modern: [2]int{3, 12}, lexical: ".py",
		newer: []newerSyntax{{[2]int{3, 14}, regexp.MustCompile(`(?:^|[^\w"'])(?:[tT][rR]?|[rR][tT])["']|(?m:^\s*except\*? [\w.]+\s*,)`)}},
		args: []string{"-I", "-S", "-B", "-W", "ignore", "-c", `
import sys, ast
r = sys.stdin.buffer
w = sys.stdout.buffer
w.write(b"v %d %d\n" % sys.version_info[:2])
while True:
    h = r.readline()
    if not h:
        break
    d = r.read(int(h))
    try:
        ast.parse(d, "f")
        o = b"ok"
    except SyntaxError as e:
        o = ("bad %d %s" % (e.lineno or 0, (e.msg or "").replace("\n", " "))).encode("utf-8", "replace")
    except BaseException:
        o = b"unknown"
    w.write(o + b"\n")
    w.flush()
`},
		incomplete:   regexp.MustCompile(`never closed|EOF|unterminated`),
		otherDialect: regexp.MustCompile(`Missing parentheses in call to|multiple exception types must|leading zeros in decimal|inconsistent use of tabs|codec can't decode|invalid (?:decimal|hexadecimal|octal) literal|unknown encoding|encoding problem`),
		secondOpinion: func(job syntaxJob) (syntaxVerdict, bool) {
			return syntaxVerdict{}, notebookMagicRegex.Match(job.data)
		},
	},
	langJS: {
		tool: "node", modern: [2]int{18, 0}, lexical: ".js",
		newer: []newerSyntax{{[2]int{24, 0}, regexp.MustCompile(`\busing\s+[\w$]+\s*=|\bimport\s+(?:defer|source)\b|\(\?[a-z]*-?[a-z]+:`)}},
		args: []string{"--no-warnings", "--experimental-vm-modules", "-e", `
const vm = require("vm"), fs = require("fs");
const chunks = [];
process.stdin.on("data", c => chunks.push(c));
process.stdin.on("end", () => {
  const v = process.versions.node.split(".");
  fs.writeSync(1, "v " + v[0] + " " + v[1] + "\n");
  const buf = Buffer.concat(chunks);
  const line = e => { const m = /^[^\n]*?:(\d+)(?:\n|$)/.exec(String(e.stack)); return m ? m[1] : 0; };
  for (let p = 0; p < buf.length;) {
    const nl = buf.indexOf(10, p), n = Number(buf.toString("latin1", p, nl));
    const src = buf.toString("utf8", nl + 1, nl + 1 + n).replace(/^\uFEFF/, "").replace(/^#!/, "//");
    p = nl + 1 + n;
    let out = "ok";
    try {
      new vm.Script("(function (exports, require, module, __filename, __dirname) {" + src + "\n})");
    } catch (script) {
      try {
        if (!vm.SourceTextModule) throw null;
        new vm.SourceTextModule(src);
      } catch (mod) {
        const esm = /^\s*(import|export)\b/m.test(src);
        const e = esm ? mod : script;
        out = e instanceof SyntaxError ? "bad " + line(e) + " " + String(e.message).replace(/\s+/g, " ") : "unknown";
      }
    }
    fs.writeSync(1, out + "\n");
  }
});
`},
		incomplete: regexp.MustCompile(`end of input|Unterminated|missing \)`),
		secondOpinion: func(job syntaxJob) (syntaxVerdict, bool) {
			// JSX, Flow and decorators are fine for the project's build, but not for node
			if jsDialectRegex.Match(job.data) {
				return verdictOf(balanced(job.data, jsxRules)), true
			}
			return syntaxVerdict{}, false
		},
	},
	langRuby: {
		tool: "ruby", modern: [2]int{3, 3},
		args: []string{"--disable-gems", "-W0", "-e", `
STDIN.binmode
STDOUT.sync = true
v = RUBY_VERSION.split(".")
puts "v #{v[0]} #{v[1]}"
while (h = STDIN.gets)
  d = (STDIN.read(h.to_i) || "").force_encoding("UTF-8")
  begin
    RubyVM::InstructionSequence.compile(d)
    puts "ok"
  rescue SyntaxError => e
    m = e.message.dup.force_encoding("BINARY")
    if m =~ /invalid multibyte|unknown encoding/
      puts "unknown"
    else
      cut = m =~ /end-of-input|end of input|end-of-file|end of file|unterminated|can't find string/ ? "unexpected end of file" : "syntax error"
      puts "bad #{m[/:(\d+):/, 1].to_i} #{cut}"
    end
  rescue Exception
    puts "unknown"
  end
end
`},
		incomplete: regexp.MustCompile(`end of file`),
	},
	langPHP: {
		tool: "php", modern: [2]int{8, 3},
		newer: []newerSyntax{
			{[2]int{8, 4}, regexp.MustCompile(`\bnew\s+[\w\\]+\([^;]*\)\s*(?:->|\?->|::|\[)|\$\w+[^;{}()]*\{\s*(?:#\[[^\]]*\]\s*)*(?:final\s+)?&?(?:get|set)\b|\((?:set)\)`)},
			{[2]int{8, 5}, regexp.MustCompile(`\|>|\bclone\s*\(`)},
		},
		args: []string{"-d", "display_errors=stderr", "-d", "memory_limit=512M", "-r", `
if (!function_exists("token_get_all") || !defined("TOKEN_PARSE")) exit(3);
echo "v ", PHP_MAJOR_VERSION, " ", PHP_MINOR_VERSION, "\n";
while (($h = fgets(STDIN)) !== false) {
  $d = (string) stream_get_contents(STDIN, (int) $h);
  try {
    @token_get_all($d, TOKEN_PARSE);
    echo "ok\n";
  } catch (ParseError $e) {
    echo "bad ", $e->getLine(), " ", str_replace("\n", " ", $e->getMessage()), "\n";
  } catch (Throwable $e) {
    echo "unknown\n";
  }
}
`},
		incomplete: regexp.MustCompile(`end of file`),
	},
}

var notebookMagicRegex = regexp.MustCompile(`(?m)^[%!][A-Za-z]`)
var jsDialectRegex = regexp.MustCompile(`</[A-Za-z>]|/>|@flow|(?m:^\s*@[A-Za-z])`)

const (
	batchBytes = 32 << 20
	batchShard = 250
)

func (g *syntaxGate) checkBatch(in interpreter, jobs []syntaxJob, idx []int, verdicts []syntaxVerdict) {
	bin := g.tool(in.tool)
	if bin == "" && in.fallback != "" {
		bin = g.tool(in.fallback)
	}
	if bin == "" {
		if in.lexical != "" {
			eachParallel(len(idx), func(k int) {
				i := idx[k]
				verdicts[i] = verdictOf(checkLexicalBalance(jobs[i].data, in.lexical))
				if in.secondOpinion != nil && verdicts[i].state == syntaxRejected {
					if v, ok := in.secondOpinion(jobs[i]); ok {
						verdicts[i] = v
					}
				}
			})
		}
		return
	}
	var shards [][]int
	size := batchBytes
	for _, i := range idx {
		if n := len(shards); n == 0 || size+len(jobs[i].data) > batchBytes || len(shards[n-1]) >= max(batchShard, len(idx)/runtime.NumCPU()+1) {
			shards = append(shards, nil)
			size = 0
		}
		shards[len(shards)-1] = append(shards[len(shards)-1], i)
		size += len(jobs[i].data)
	}
	eachParallel(len(shards), func(s int) {
		rest := shards[s]
		// A file that makes the interpreter crash counts as unknown; go on with the ones behind it.
		for attempt := 0; attempt < 4 && len(rest) > 0 && g.ctx.Err() == nil; attempt++ {
			done := g.runInterpreter(bin, in, jobs, rest, verdicts)
			if done < 0 {
				return
			}
			rest = rest[min(len(rest), done+1):]
		}
	})
}

// runInterpreter returns how many files were answered, or -1 if the program does not work here at all.
func (g *syntaxGate) runInterpreter(bin string, in interpreter, jobs []syntaxJob, idx []int, verdicts []syntaxVerdict) int {
	cmd := g.command(bin, in.args...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return -1
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return -1
	}
	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		return -1
	}
	go func() {
		w := bufio.NewWriterSize(stdin, 256*1024)
		for _, i := range idx {
			if _, err := w.WriteString(strconv.Itoa(len(jobs[i].data)) + "\n"); err != nil {
				break
			}
			if _, err := w.Write(jobs[i].data); err != nil {
				break
			}
		}
		_ = w.Flush()
		_ = stdin.Close()
	}()
	defer func() { _ = cmd.Wait() }()

	r := bufio.NewReader(stdout)
	var version [2]int
	banner, err := r.ReadString('\n')
	if _, scanErr := fmt.Sscanf(banner, "v %d %d", &version[0], &version[1]); err != nil || scanErr != nil {
		_ = cmd.Process.Kill()
		return -1
	}
	old := olderThan(version, in.modern)
	for k, i := range idx {
		answer, err := r.ReadString('\n')
		if err != nil {
			return k
		}
		answer = strings.TrimRight(answer, "\r\n")
		switch {
		case answer == "ok":
			verdicts[i] = syntaxVerdict{state: syntaxAccepted}
		case strings.HasPrefix(answer, "bad "):
			line, msg, _ := strings.Cut(answer[len("bad "):], " ")
			n, _ := strconv.Atoi(line)
			tooNew := false
			for _, newer := range in.newer {
				tooNew = tooNew || olderThan(version, newer.since) && newer.re.Match(jobs[i].data)
			}
			if tooNew && !in.incomplete.MatchString(msg) {
				if in.lexical != "" {
					verdicts[i] = verdictOf(checkLexicalBalance(jobs[i].data, in.lexical))
				}
				continue
			}
			if old && !in.incomplete.MatchString(msg) || in.otherDialect != nil && in.otherDialect.MatchString(msg) {
				continue
			}
			verdicts[i] = rejected(n, msg)
			if in.secondOpinion != nil {
				if v, ok := in.secondOpinion(jobs[i]); ok {
					verdicts[i] = v
				}
			}
		}
	}
	return len(idx)
}

var shellShebangRegex = regexp.MustCompile(`^#!.*[/ ](?:ba|da|a|k)?sh(?:\s|$)`)
var shellErrorRegex = regexp.MustCompile(`line (\d+): (.*)`)

func (g *syntaxGate) checkShell(data []byte) syntaxVerdict {
	if bytes.Contains(data, []byte("\r\n")) {
		data = bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n"))
	}
	firstLine, _, _ := bytes.Cut(data, []byte("\n"))
	if bytes.HasPrefix(data, []byte("#!")) && !shellShebangRegex.Match(firstLine) {
		return syntaxVerdict{} // zsh, fish, ...
	}
	bin := g.tool("bash")
	if bin == "" {
		return syntaxVerdict{}
	}
	cmd := g.command(bin, "-O", "extglob", "-n")
	cmd.Stdin = bytes.NewReader(data)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err == nil {
		return syntaxVerdict{state: syntaxAccepted}
	}
	m := shellErrorRegex.FindStringSubmatch(stderr.String())
	var exitErr *exec.ExitError
	if m == nil || !errors.As(err, &exitErr) || g.ctx.Err() != nil {
		return syntaxVerdict{}
	}
	g.bashOnce.Do(func() {
		out, _ := g.command(bin, "-c", "echo $BASH_VERSINFO").Output()
		major, err := strconv.Atoi(strings.TrimSpace(string(out)))
		g.oldBash = err != nil || major < 4 // macOS
	})
	if g.oldBash && !strings.Contains(m[2], "end of file") && !strings.Contains(m[2], "unexpected EOF") {
		return syntaxVerdict{}
	}
	line, _ := strconv.Atoi(m[1])
	return rejected(line, m[2])
}

// ------------------------------------------------------------------------------
// Formats
// ------------------------------------------------------------------------------

// checkJSON accepts what the tools behind these files accept: comments, trailing commas, a BOM, several values in a row.
func checkJSON(data []byte) syntaxVerdict {
	clean := relaxedJSON(bytes.TrimPrefix(data, []byte("\xEF\xBB\xBF")))
	dec := json.NewDecoder(bytes.NewReader(clean))
	for {
		var v json.RawMessage
		err := dec.Decode(&v)
		if errors.Is(err, io.EOF) {
			return syntaxVerdict{state: syntaxAccepted}
		}
		if err == nil {
			continue
		}
		offset, msg := int64(len(clean)), "unexpected end of JSON input"
		var syntaxErr *json.SyntaxError
		if errors.As(err, &syntaxErr) {
			if strings.Contains(syntaxErr.Error(), "exceeded max depth") {
				return syntaxVerdict{}
			}
			if !strings.Contains(syntaxErr.Error(), "unexpected end") {
				offset, msg = syntaxErr.Offset, syntaxErr.Error()
			}
		}
		return rejected(1+bytes.Count(clean[:min(offset, int64(len(clean)))], []byte("\n")), "invalid JSON: "+msg)
	}
}

// relaxedJSON blanks out comments and trailing commas without moving anything, and makes Python's NaN and Infinity numbers.
func relaxedJSON(data []byte) []byte {
	out := append([]byte(nil), data...)
	comma := -1 // offset of a comma with nothing but space behind it so far
	for i := 0; i < len(out); i++ {
		switch c := out[i]; {
		case c == '"':
			comma = -1
			for i++; i < len(out) && out[i] != '"'; i++ {
				if out[i] == '\\' {
					i++
				}
			}
		case c == '/' && i+1 < len(out) && out[i+1] == '/':
			for ; i < len(out) && out[i] != '\n'; i++ {
				out[i] = ' '
			}
		case c == '/' && i+1 < len(out) && out[i+1] == '*':
			end := bytes.Index(out[i+2:], []byte("*/"))
			if end < 0 {
				return out
			}
			for end += i + 4; i < end; i++ {
				if out[i] != '\n' {
					out[i] = ' '
				}
			}
			i--
		case c == ',':
			comma = i
		case c == 'N' || c == 'I':
			for _, word := range []string{"NaN", "Infinity"} {
				if bytes.HasPrefix(out[i:], []byte(word)) {
					copy(out[i:], "0"+strings.Repeat(" ", len(word)-1))
				}
			}
			comma = -1
		case c == '}' || c == ']':
			if comma >= 0 {
				out[comma] = ' '
			}
			comma = -1
		case c != ' ' && c != '\t' && c != '\r' && c != '\n':
			comma = -1
		}
	}
	return out
}

var yamlValueStart = regexp.MustCompile(`^(?:(?:-|\?)\s+|(?:"(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|[^\s"'{\[#&*!|>%@,][^#{}\[\]]*?)\s*:\s+|[&!][^\s{\[]*\s+)`)
var yamlBlockScalar = regexp.MustCompile(`^[|>][+-]?\d?[+-]?\s*(?:#.*)?$`)

// checkYAML looks for the marks of a cut-off file: an open quote, an open flow collection, an open template tag, and
// for tabs used as indentation.
func checkYAML(data []byte) (bool, string) {
	lines := strings.Split(string(data), "\n")
	blockIndent := -1 // inside a | or > block whose key is in this column
	plainIndent := -1 // the last value was plain text; deeper lines continue it
	var flow []byte
	quote := byte(0)
	openLine := 0
	openTemplate := 0
	for n, line := range lines {
		line = strings.TrimRight(line, "\r \t")
		if line == "" {
			continue
		}
		text := strings.TrimLeft(line, " ")
		indent := len(line) - len(text)
		inBlock := blockIndent >= 0 && indent > blockIndent
		// In a block the braces may be anything, but a tag that began above it still has to end
		if !(inBlock && openTemplate == 0) && !strings.HasPrefix(strings.TrimLeft(text, "\t"), "#") {
			if open, closed := strings.LastIndex(line, "{{"), strings.LastIndex(line, "}}"); closed > open {
				openTemplate = 0
			} else if open >= 0 && openTemplate == 0 {
				openTemplate = n + 1
			}
		}
		if inBlock {
			continue
		}
		blockIndent = -1

		if quote == 0 && len(flow) == 0 {
			if (text == "---" || strings.HasPrefix(text, "--- ")) && indent == 0 {
				text = strings.TrimSpace(text[3:])
			}
			if strings.HasPrefix(text, "\t") && !strings.HasPrefix(strings.TrimLeft(text, "\t"), "#") {
				if n > 0 && yamlEndsWithColon(lines, n) {
					return false, fmt.Sprintf("line %d: tabs are forbidden for indentation", n+1)
				}
				continue
			}
			if plainIndent >= 0 && indent > plainIndent {
				continue
			}
			plainIndent = -1
			column, parent := indent, indent
			for {
				m := yamlValueStart.FindString(text)
				if m == "" {
					break
				}
				if m[0] != '&' && m[0] != '!' {
					parent = column
				}
				column += len(m)
				text = text[len(m):]
			}
			if yamlBlockScalar.MatchString(text) {
				blockIndent = parent
				continue
			}
			if text == "" || strings.HasPrefix(text, "{{") || strings.HasPrefix(text, "{%") {
				continue
			}
			if strings.IndexByte("\"'{[", text[0]) < 0 {
				if !strings.HasSuffix(text, ":") && text != "-" && strings.IndexByte("#&!", text[0]) < 0 {
					plainIndent = parent
				}
				continue
			}
			openLine = n + 1
		}

		for i := 0; i < len(text); i++ {
			c := text[i]
			if quote != 0 {
				if c == '\\' && quote == '"' {
					i++
				} else if c == quote {
					if c == '\'' && i+1 < len(text) && text[i+1] == '\'' {
						i++
					} else {
						quote = 0
					}
				}
				continue
			}
			if strings.HasPrefix(text[i:], "{{") {
				if end := strings.Index(text[i:], "}}"); end > 0 {
					i += end + 1
					continue
				}
			}
			switch {
			case (c == '"' || c == '\'') && (i == 0 || strings.IndexByte(" \t[{,:", text[i-1]) >= 0):
				quote = c
			case c == '#' && (i == 0 || text[i-1] == ' ' || text[i-1] == '\t'):
				i = len(text)
			case c == '{' || c == '[':
				flow = append(flow, c)
			case (c == '}' || c == ']') && len(flow) > 0:
				flow = flow[:len(flow)-1]
			}
			if quote == 0 && len(flow) == 0 {
				break // the value is complete
			}
		}
	}
	switch {
	case openTemplate > 0:
		return false, fmt.Sprintf("line %d: unclosed template tag '{{'", openTemplate)
	case quote != 0:
		return false, fmt.Sprintf("line %d: unclosed quote", openLine)
	case len(flow) > 0:
		return false, fmt.Sprintf("line %d: unclosed '%c'", openLine, flow[len(flow)-1])
	}
	return true, ""
}

// yamlEndsWithColon: the line above opens a mapping, so a tab here really is indentation and not a wrapped text.
func yamlEndsWithColon(lines []string, n int) bool {
	for n--; n >= 0; n-- {
		if prev := strings.TrimSpace(lines[n]); prev != "" && !strings.HasPrefix(prev, "#") {
			return strings.HasSuffix(prev, ":")
		}
	}
	return false
}

func checkCSS(data []byte, ext string) (bool, string) {
	rules := scssRules
	if ext == ".css" {
		rules = cssRules
	}
	ok, reason := balanced(data, rules)
	if !ok && ext == ".css" {
		// "//" is no CSS comment, but people use it as one
		if ok, _ := balanced(data, scssRules); ok {
			return true, ""
		}
	}
	return ok, reason
}

// checkSQL tries the dialects one after the other: they disagree about '#', backslashes and [brackets].
func checkSQL(data []byte) (bool, string) {
	firstReason := ""
	for dialect := 0; dialect < 8; dialect++ {
		rules := &lexRules{lineComments: []string{"--"}, blockComment: true, brackets: "()", special: sqlSpecial(dialect&4 != 0),
			strings: []lexString{
				{open: `'`, close: `'`, doubled: true, multiline: true, escapes: dialect&1 != 0},
				{open: `"`, close: `"`, doubled: true, multiline: true, escapes: dialect&1 != 0},
				{open: "`", close: "`", multiline: true}}}
		if dialect&2 != 0 {
			rules.lineComments = append(rules.lineComments, "#")
		}
		ok, reason := balanced(data, rules)
		if ok {
			return true, ""
		}
		if firstReason == "" {
			firstReason = reason
		}
	}
	return false, firstReason
}

var dollarTagRegex = regexp.MustCompile(`^\$(?:[A-Za-z_]\w*)?\$`)
var sqlCopyRegex = regexp.MustCompile(`(?i)^COPY\s[^;\n]*\sFROM\s+stdin\b[^;\n]*;`)

func sqlSpecial(bracketNames bool) func(l *lexer, i int) (int, bool) {
	return func(l *lexer, i int) (int, bool) {
		switch c := l.src[i]; {
		case c == '$':
			tag := dollarTagRegex.Find(l.src[i:min(len(l.src), i+80)])
			if tag == nil || i > 0 && isIdentByte(l.src[i-1]) {
				return 0, false
			}
			end := bytes.Index(l.src[i+len(tag):], tag)
			if end < 0 {
				return l.fail(i, "unclosed dollar quote '%s'", tag), true
			}
			return i + 2*len(tag) + end, true
		case c == '[' && bracketNames:
			if end := bytes.IndexByte(l.src[i:l.lineEnd(i)], ']'); end > 0 {
				return i + end + 1, true
			}
		case (c == 'C' || c == 'c') && (i == 0 || l.src[i-1] == '\n'):
			if m := sqlCopyRegex.Find(l.src[i:l.lineEnd(i)]); m != nil { // pg_dump: raw rows up to a line with \.
				if end := heredocEnd(l.src, l.lineEnd(i), `\.`); end > 0 {
					return end, true
				}
				return len(l.src), true
			}
		}
		return 0, false
	}
}

var dockerInstructionRegex = regexp.MustCompile(`(?i)^(?:FROM|RUN|CMD|LABEL|MAINTAINER|EXPOSE|ENV|ADD|COPY|ENTRYPOINT|VOLUME|USER|WORKDIR|ARG|ONBUILD|STOPSIGNAL|HEALTHCHECK|SHELL)$`)
var dockerHeredocRegex = regexp.MustCompile(`<<-?\s*["']?([A-Za-z_]\w*)["']?`)
var dockerDirectiveRegex = regexp.MustCompile(`(?i)^#\s*(syntax|escape)\s*=\s*(\S+)`)

func checkDockerfile(data []byte) (bool, string) {
	escape := `\`
	continued, directives := false, true
	var heredocs []string
	heredocLine := 0
	for n, line := range strings.Split(string(data), "\n") {
		trimmed := strings.TrimSpace(strings.TrimPrefix(line, "\ufeff"))
		if len(heredocs) > 0 {
			if trimmed == heredocs[0] {
				heredocs = heredocs[1:]
			}
			continue
		}
		if directives {
			if m := dockerDirectiveRegex.FindStringSubmatch(trimmed); m == nil {
				directives = false
			} else if strings.EqualFold(m[1], "escape") {
				escape = m[2]
			} else if !strings.Contains(m[2], "docker/dockerfile") {
				return true, "" // a custom frontend may have its own instructions
			}
		}
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		if !continued {
			if word := strings.Fields(trimmed)[0]; !dockerInstructionRegex.MatchString(word) {
				return false, fmt.Sprintf("line %d: unknown Dockerfile instruction", n+1)
			}
		}
		for _, m := range dockerHeredocRegex.FindAllStringSubmatch(trimmed, -1) {
			if !strings.Contains(trimmed, "<<<") {
				heredocs = append(heredocs, m[1])
				heredocLine = n + 1
			}
		}
		continued = strings.HasSuffix(trimmed, escape)
	}
	if len(heredocs) > 0 {
		return false, fmt.Sprintf("line %d: unclosed heredoc '<<%s'", heredocLine, heredocs[0])
	}
	return true, ""
}

// ------------------------------------------------------------------------------
// Conflict markers
// ------------------------------------------------------------------------------

// findConflict looks for <<<<<<<, ======= and >>>>>>> in this order, each at the start of a line. In documents,
// markers inside a code block are an example, unless git knows about a conflict (strict).
func findConflict(name string, data []byte, strict bool) (line int, found bool) {
	if !bytes.Contains(data, []byte("<<<<<<<")) || !bytes.Contains(data, []byte(">>>>>>>")) {
		return 0, false
	}
	isMarker := func(line []byte, marker string) bool {
		return bytes.HasPrefix(line, []byte(marker)) && (len(line) == 7 || line[7] == ' ')
	}
	doc := isDocFile(name)
	var fence []byte
	start, middle := 0, false
	for n := 1; len(data) > 0; n++ {
		var text []byte
		text, data, _ = bytes.Cut(data, []byte("\n"))
		text = bytes.TrimRight(text, "\r")
		if doc && !strict && start == 0 {
			if f := fenceOf(text); f != nil {
				if fence == nil {
					fence = f
				} else if f[0] == fence[0] && len(f) >= len(fence) {
					fence = nil
				}
			}
			if fence != nil {
				continue
			}
		}
		switch {
		case isMarker(text, "<<<<<<<"):
			start, middle = n, false
		case start > 0 && string(text) == "=======":
			middle = true
		case middle && isMarker(text, ">>>>>>>"):
			return start, true
		}
	}
	return 0, false
}

func fenceOf(line []byte) []byte {
	line = bytes.TrimLeft(line, " ")
	if len(line) < 3 || strings.IndexByte("`~-.", line[0]) < 0 {
		return nil
	}
	n := 1
	for n < len(line) && line[n] == line[0] {
		n++
	}
	// AsciiDoc blocks are lines of exactly four dashes or dots
	if (line[0] == '-' || line[0] == '.') && (n != 4 || len(line) != 4) || n < 3 {
		return nil
	}
	return line[:n]
}

// holdDetail puts the line behind the file name, where editors and terminals look for it.
func holdDetail(name, reason string) string {
	if rest, ok := strings.CutPrefix(reason, "line "); ok {
		if line, msg, ok := strings.Cut(rest, ": "); ok {
			return displayPath(name) + ":" + line + ": " + msg
		}
	}
	return displayPath(name) + ": " + reason
}

func conflictMessage(line int) string {
	return fmt.Sprintf("line %d: unresolved merge conflict marker '<<<<<<<'", line)
}

func mergeInProgress(root string) bool {
	gitDir := resolveGitDir(root)
	for _, name := range []string{"MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply"} {
		if _, err := os.Stat(filepath.Join(gitDir, name)); err == nil {
			return true
		}
	}
	return false
}
