package main

import (
	"bytes"
	"fmt"
	"strings"
	"unicode/utf8"
)

// Lexical balance check for languages without a parser at hand: finds files that were cut off or lost a bracket.
// It knows strings, comments and the like of each language. Whatever it can't be sure about counts as fine, because
// a false hold keeps a working file from syncing.

type lexString struct {
	open, close string
	escapes     bool   // backslash escapes the next character
	doubled     bool   // a doubled closing quote is a literal quote
	multiline   bool   // otherwise a quote without a partner on its line is taken for an apostrophe
	interp      string // opens code inside the string
}

type lexRules struct {
	lineComments []string
	blockComment bool // /* */
	nested       bool // block comments nest
	strings      []lexString
	charLiterals bool // 'x' is one character; any other ' is a lifetime, a symbol or an apostrophe
	regex        bool // JavaScript /regex/
	preprocessor bool
	brackets     string
	special      func(l *lexer, i int) (end int, handled bool) // end < 0: unclosed, l.problem says what
}

var (
	quoted       = lexString{open: `"`, close: `"`, escapes: true}
	singleQuoted = lexString{open: `'`, close: `'`, escapes: true}
	tripleQuoted = lexString{open: `"""`, close: `"""`, escapes: true, multiline: true}
	template     = lexString{open: "`", close: "`", escapes: true, multiline: true, interp: "${"}
	slashes      = []string{"//"}
	allBrackets  = "()[]{}"
)

var (
	jsRules  = &lexRules{lineComments: slashes, blockComment: true, strings: []lexString{quoted, singleQuoted, template}, regex: true, brackets: allBrackets}
	jsxRules = &lexRules{lineComments: slashes, blockComment: true, strings: []lexString{quoted, singleQuoted, template}, regex: true, brackets: "{}"}
	pyRules  = &lexRules{lineComments: []string{"#"}, strings: []lexString{tripleQuoted, {open: `'''`, close: `'''`, escapes: true, multiline: true}, quoted, singleQuoted}, brackets: allBrackets}
	cRules   = &lexRules{lineComments: slashes, blockComment: true, strings: []lexString{quoted}, charLiterals: true, preprocessor: true, brackets: allBrackets, special: cppRawString}
	csRules  = &lexRules{lineComments: slashes, blockComment: true, charLiterals: true, preprocessor: true, brackets: allBrackets, special: rawQuotes,
		strings: []lexString{{open: `@"`, close: `"`, doubled: true, multiline: true}, {open: `$@"`, close: `"`, doubled: true, multiline: true}, {open: `@$"`, close: `"`, doubled: true, multiline: true}, quoted}}
	javaRules   = &lexRules{lineComments: slashes, blockComment: true, strings: []lexString{tripleQuoted, quoted}, charLiterals: true, brackets: allBrackets}
	kotlinRules = &lexRules{lineComments: slashes, blockComment: true, nested: true, charLiterals: true, brackets: allBrackets, special: tripleRaw,
		strings: []lexString{{open: `"`, close: `"`, escapes: true, interp: "${"}, {open: "`", close: "`"}}}
	rustRules  = &lexRules{lineComments: slashes, blockComment: true, nested: true, strings: []lexString{{open: `"`, close: `"`, escapes: true, multiline: true}}, charLiterals: true, brackets: allBrackets, special: rustRawString}
	swiftRules = &lexRules{lineComments: slashes, blockComment: true, nested: true, brackets: allBrackets,
		strings: []lexString{{open: `#"""`, close: `"""#`, multiline: true}, {open: `#"`, close: `"#`}, {open: `"""`, close: `"""`, escapes: true, multiline: true, interp: `\(`}, {open: `"`, close: `"`, escapes: true, interp: `\(`}}}
	luaRules = &lexRules{lineComments: []string{"--"}, strings: []lexString{quoted, singleQuoted}, brackets: allBrackets, special: luaLongBracket}
	hclRules = &lexRules{lineComments: []string{"#", "//"}, blockComment: true, brackets: allBrackets, special: hclHeredoc,
		strings: []lexString{{open: `"`, close: `"`, escapes: true, interp: "${"}}}
	cssRules  = &lexRules{blockComment: true, strings: []lexString{quoted, singleQuoted}, brackets: allBrackets, special: cssURL}
	scssRules = &lexRules{lineComments: slashes, blockComment: true, strings: []lexString{quoted, singleQuoted}, brackets: allBrackets, special: cssURL}
)

var lexicalRules = map[string]*lexRules{
	".js": jsRules, ".mjs": jsRules, ".cjs": jsRules, ".ts": jsRules, ".mts": jsRules, ".cts": jsRules, ".tsx": jsxRules, ".jsx": jsxRules,
	".py": pyRules, ".java": javaRules, ".kt": kotlinRules, ".kts": kotlinRules, ".scala": kotlinRules, ".cs": csRules, ".swift": swiftRules,
	".rs": rustRules, ".lua": luaRules, ".c": cRules, ".cpp": cRules, ".cc": cRules, ".cxx": cRules, ".h": cRules, ".hpp": cRules,
}

// bracket is a stack as a linked list: remembering it at an #if costs nothing.
type bracket struct {
	char  byte
	pos   int
	outer *bracket
}

const maxLexDepth = 256

type lexer struct {
	src     []byte
	rules   *lexRules
	steps   int
	depth   int
	gaveUp  bool
	prev    int // offset behind the last byte that was neither space nor comment
	problem string
	at      int // offset the problem is reported for
}

func checkLexicalBalance(src []byte, ext string) (bool, string) {
	rules := lexicalRules[ext]
	if rules == nil {
		return true, ""
	}
	return balanced(src, rules)
}

func balanced(src []byte, rules *lexRules) (bool, string) {
	l := &lexer{src: src, rules: rules}
	if l.code(0, 0) >= 0 || l.gaveUp {
		return true, ""
	}
	return false, fmt.Sprintf("line %d: %s", 1+bytes.Count(src[:min(l.at, len(src))], []byte("\n")), l.problem)
}

func (l *lexer) fail(at int, format string, args ...any) int {
	l.at, l.problem = at, fmt.Sprintf(format, args...)
	return -1
}

func (l *lexer) has(i int, prefix string) bool {
	return i+len(prefix) <= len(l.src) && string(l.src[i:i+len(prefix)]) == prefix
}

func (l *lexer) lineEnd(i int) int {
	if nl := bytes.IndexByte(l.src[i:], '\n'); nl >= 0 {
		return i + nl
	}
	return len(l.src)
}

type conditional struct {
	before, final *bracket
	hasFinal      bool // final holds the brackets left open by the first branch
	counts        bool // false inside #if 0
}

// code reads from i to the end of the file, or to the bracket that closes an interpolation, and returns the offset
// behind it. It returns -1 when something is left open or closed wrongly.
func (l *lexer) code(i int, until byte) int {
	l.depth++
	defer func() { l.depth-- }()
	if l.depth > maxLexDepth {
		l.gaveUp = true
		return -1
	}
	var stack *bracket
	var conds []conditional
	src := l.src
	start := i
	l.prev = i
	for i < len(src) {
		if l.steps++; l.steps > 1_000_000+60*len(src) {
			l.gaveUp = true
			return -1
		}
		c := src[i]
		if l.rules.preprocessor && c == '#' && len(bytes.TrimSpace(src[lineStart(src, i):i])) == 0 {
			i = l.directive(i, &stack, &conds)
			continue
		}
		if l.rules.special != nil {
			end, handled := l.rules.special(l, i)
			if handled {
				if end < 0 {
					return -1
				}
				i = end
				continue
			}
		}
		if l.isLineComment(i) {
			i = l.lineEnd(i)
			continue
		}
		if l.rules.blockComment && l.has(i, "/*") {
			end := l.blockCommentEnd(i)
			if end < 0 {
				return l.fail(i, "unclosed block comment '/*'")
			}
			i = end
			continue
		}
		if l.rules.regex && c == '/' {
			if end := l.regexEnd(i); end > 0 {
				i, l.prev = end, end
				continue
			}
		}
		if s := l.stringAt(i); s != nil {
			end := l.stringEnd(i+len(s.open), s)
			if l.gaveUp {
				return -1
			}
			if end > 0 {
				i, l.prev = end, end
				continue
			}
			if s.multiline && l.rules != jsxRules {
				return l.fail(i, "unclosed string %s", s.open)
			}
			i++
			continue
		}
		if c == '\'' && l.rules.charLiterals {
			i = l.charEnd(i)
			continue
		}
		if k := strings.IndexByte(l.rules.brackets, c); k >= 0 {
			if k%2 == 0 {
				stack = &bracket{c, i, stack}
			} else if stack == nil && c == until {
				return i + 1
			} else if stack == nil {
				return l.fail(i, "unexpected closing '%c'", c)
			} else if stack.char != l.rules.brackets[k-1] {
				return l.fail(stack.pos, "'%c' is closed by '%c'", stack.char, c)
			} else {
				stack = stack.outer
			}
		}
		i++
		if c > ' ' {
			l.prev = i
		}
	}
	if until != 0 {
		return l.fail(start, "unclosed interpolation")
	}
	if stack != nil {
		return l.fail(stack.pos, "unclosed '%c' at end of file", stack.char)
	}
	return len(src)
}

func lineStart(src []byte, i int) int {
	return bytes.LastIndexByte(src[:i], '\n') + 1
}

// directive skips a preprocessor line. Branches of #if/#else may each open the same bracket, so only the first counts.
func (l *lexer) directive(i int, stack **bracket, conds *[]conditional) int {
	end := l.lineEnd(i)
	for end < len(l.src) && bytes.HasSuffix(bytes.TrimRight(l.src[i:end], "\r"), []byte(`\`)) {
		end = l.lineEnd(end + 1)
	}
	if c := bytes.LastIndex(l.src[i:end], []byte("/*")); c >= 0 && !bytes.Contains(l.src[i+c:end], []byte("*/")) {
		end = i + c // the comment goes on below
	}
	words := bytes.Fields(l.src[i+1 : max(i+1, end)])
	if len(words) == 0 {
		return end
	}
	name := string(words[0])
	last := len(*conds) - 1
	switch {
	case strings.HasPrefix(name, "if"):
		zero := len(words) > 1 && string(words[1]) == "0"
		*conds = append(*conds, conditional{before: *stack, counts: !zero})
	case strings.HasPrefix(name, "el") && last >= 0:
		c := &(*conds)[last]
		if c.counts && !c.hasFinal {
			c.final, c.hasFinal = *stack, true
		}
		*stack = c.before
		c.counts = true
	case name == "endif" && last >= 0:
		if c := (*conds)[last]; c.hasFinal {
			*stack = c.final
		} else if !c.counts {
			*stack = c.before
		}
		*conds = (*conds)[:last]
	}
	return end
}

func (l *lexer) isLineComment(i int) bool {
	for _, c := range l.rules.lineComments {
		if l.has(i, c) {
			// JSX text may contain a bare URL
			return l.rules != jsxRules || i == 0 || l.src[i-1] != ':'
		}
	}
	return false
}

func (l *lexer) blockCommentEnd(i int) int {
	depth := 1
	for i += 2; i < len(l.src); i++ {
		if l.has(i, "*/") {
			i++
			if depth--; depth == 0 {
				return i + 1
			}
		} else if l.rules.nested && l.has(i, "/*") {
			depth++
			i++
		}
	}
	return -1
}

func (l *lexer) stringAt(i int) *lexString {
	for k := range l.rules.strings {
		if s := &l.rules.strings[k]; l.has(i, s.open) {
			return s
		}
	}
	return nil
}

// stringEnd returns the offset behind the closing quote, or -1.
func (l *lexer) stringEnd(i int, s *lexString) int {
	for i < len(l.src) {
		l.steps++
		switch {
		case s.interp != "" && l.has(i, s.interp):
			until := byte('}')
			if strings.HasSuffix(s.interp, "(") {
				until = ')'
			}
			end := l.code(i+len(s.interp), until)
			if end < 0 {
				return -1
			}
			i = end
		case s.escapes && l.src[i] == '\\':
			if l.has(i, "\\\r\n") {
				i++
			}
			i += 2
		case l.has(i, s.close):
			if s.doubled && l.has(i+len(s.close), s.close) {
				i += 2 * len(s.close)
				continue
			}
			i += len(s.close)
			for len(s.close) == 3 && i < len(l.src) && l.src[i] == s.close[2] {
				i++ // """a quote at the end""""
			}
			return i
		case l.src[i] == '\n' && !s.multiline:
			return -1
		default:
			i++
		}
	}
	return -1
}

func (l *lexer) charEnd(i int) int {
	if i+1 >= len(l.src) || l.src[i+1] == '\n' {
		return i + 1
	}
	if l.src[i+1] == '\\' {
		for j := i + 3; j < len(l.src) && j < i+14 && l.src[j] != '\n'; j++ {
			if l.src[j] == '\'' {
				return j + 1
			}
		}
		return i + 1
	}
	_, size := utf8.DecodeRune(l.src[i+1:])
	if j := i + 1 + size; j < len(l.src) && l.src[j] == '\'' {
		return j + 1
	}
	return i + 1
}

// regexEnd returns the offset behind a JavaScript regex literal that starts at i, or -1 if this slash divides.
func (l *lexer) regexEnd(i int) int {
	if p := l.prev - 1; p >= 0 {
		switch c := l.src[p]; {
		case strings.IndexByte("(,=:[!&|?{;+-*%^~", c) >= 0, c == '>' && p > 0 && l.src[p-1] == '=':
		case isASCIIAlnum(c) || c == '_' || c == '$':
			w := p
			for w >= 0 && (isASCIIAlnum(l.src[w]) || l.src[w] == '_' || l.src[w] == '$' || l.src[w] == '.') {
				w--
			}
			switch string(l.src[w+1 : p+1]) {
			case "return", "typeof", "case", "in", "of", "delete", "void", "throw", "new", "else", "do", "instanceof", "yield", "await":
			default:
				return -1
			}
		default:
			return -1
		}
	}
	class := false
	for j := i + 1; j < len(l.src) && l.src[j] != '\n'; j++ {
		l.steps++
		switch l.src[j] {
		case '\\':
			j++
		case '[':
			class = true
		case ']':
			class = false
		case '/':
			if !class {
				return j + 1
			}
		}
	}
	return -1
}

func isIdentByte(c byte) bool { return isASCIIAlnum(c) || c == '_' }

// R"tag( ... )tag"
func cppRawString(l *lexer, i int) (int, bool) {
	if !l.has(i, `R"`) || i > 0 && isIdentByte(l.src[i-1]) && strings.IndexByte("uUL8", l.src[i-1]) < 0 {
		return 0, false
	}
	open := bytes.IndexByte(l.src[i:min(len(l.src), i+20)], '(')
	if open < 0 {
		return 0, false
	}
	end := bytes.Index(l.src[i+open:], []byte(")"+string(l.src[i+2:i+open])+`"`))
	if end < 0 {
		return l.fail(i, "unclosed raw string"), true
	}
	return i + open + end + open, true
}

// r"..." and r##"..."##, also with a b or c in front
func rustRawString(l *lexer, i int) (int, bool) {
	if l.src[i] != 'r' || i > 0 && isIdentByte(l.src[i-1]) && (strings.IndexByte("bc", l.src[i-1]) < 0 || i > 1 && isIdentByte(l.src[i-2])) {
		return 0, false
	}
	j := i + 1
	for j < len(l.src) && l.src[j] == '#' {
		j++
	}
	if j >= len(l.src) || l.src[j] != '"' {
		return 0, false
	}
	closing := `"` + strings.Repeat("#", j-i-1)
	end := bytes.Index(l.src[j+1:], []byte(closing))
	if end < 0 {
		return l.fail(i, "unclosed raw string"), true
	}
	return j + 1 + end + len(closing), true
}

// C# raw strings: three or more quotes, closed by the same number
func rawQuotes(l *lexer, i int) (int, bool) {
	if !l.has(i, `"""`) {
		return 0, false
	}
	n := 3
	for l.has(i+n, `"`) {
		n++
	}
	end := bytes.Index(l.src[i+n:], l.src[i:i+n])
	if end < 0 {
		return l.fail(i, `unclosed string """`), true
	}
	return i + 2*n + end, true
}

// Kotlin and Scala: no escapes inside
func tripleRaw(l *lexer, i int) (int, bool) {
	if !l.has(i, `"""`) {
		return 0, false
	}
	end := l.stringEnd(i+3, &lexString{close: `"""`, multiline: true})
	if end < 0 {
		return l.fail(i, `unclosed string """`), true
	}
	return end, true
}

// --[[ comment ]], --[==[ comment ]==], [[ string ]]
func luaLongBracket(l *lexer, i int) (int, bool) {
	j := i
	if l.has(j, "--") {
		j += 2
	}
	if !l.has(j, "[") {
		return 0, false
	}
	k := j + 1
	for l.has(k, "=") {
		k++
	}
	if !l.has(k, "[") {
		return 0, false
	}
	closing := "]" + strings.Repeat("=", k-j-1) + "]"
	end := bytes.Index(l.src[k+1:], []byte(closing))
	if end < 0 {
		return l.fail(i, "unclosed long bracket"), true
	}
	return k + 1 + end + len(closing), true
}

func hclHeredoc(l *lexer, i int) (int, bool) {
	if !l.has(i, "<<") {
		return 0, false
	}
	eol := l.lineEnd(i)
	marker := strings.TrimSpace(strings.TrimPrefix(string(l.src[i+2:eol]), "-"))
	if marker == "" || strings.ContainsAny(marker, " \t\"'{}()") {
		return 0, false
	}
	end := heredocEnd(l.src, eol, marker)
	if end < 0 {
		return l.fail(i, "unclosed heredoc '<<%s'", marker), true
	}
	return end, true
}

// heredocEnd returns the end of the line that consists of marker, looking from the line break at eol on.
func heredocEnd(src []byte, eol int, marker string) int {
	for eol < len(src) {
		start := eol + 1
		next := bytes.IndexByte(src[start:], '\n')
		if next < 0 {
			eol = len(src)
		} else {
			eol = start + next
		}
		if string(bytes.TrimSpace(src[start:eol])) == marker {
			return eol
		}
	}
	return -1
}

// url(https://...) and url(data:...) without quotes
func cssURL(l *lexer, i int) (int, bool) {
	if l.src[i] != '(' || i < 3 || !strings.EqualFold(string(l.src[i-3:i]), "url") {
		return 0, false
	}
	for j := i + 1; j < len(l.src); j++ {
		switch l.src[j] {
		case ')':
			return j + 1, true
		case '"', '\'', '#', '$', '@', '+', '{': // quoted, or a Sass/Less expression
			if j == i+1 || l.src[j] == '{' {
				return 0, false
			}
		case '\n':
			return 0, false
		}
	}
	return 0, false
}
