package main

import (
	"bytes"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
)

const (
	scanInMemory = 8 << 20  // larger files are streamed: secrets only
	syntaxBuffer = 64 << 20 // content kept for the parsers before they run

	minKnownToken = 12
)

// finding: why a file is kept out of the commit. secret wins over hold.
type finding struct {
	secret string
	hold   string
}

// suspect: a file with a token that its committed version may have as well.
type suspect struct {
	item int
	hit  *secretHit
	data []byte
}

type repoScan struct {
	root     string
	items    []scanItem
	secrets  bool
	syntax   bool
	conflict bool
	strict   bool                   // a merge is going on: no conflict marker is an example
	keep     func(name string) bool // contents the DevOps checks want to see
	kept     map[string][]byte      // by path
	findings []finding              // by item
	mu       sync.Mutex
	suspects []suspect

	suspectBytes int
	jobs         []syntaxJob
	jobItems     []int
	jobBytes     int
	gate         *syntaxGate
}

// run scans every item. The secret scan always completes; the syntax gate stops at its time budget.
func (s *repoScan) run() error {
	s.findings = make([]finding, len(s.items))
	s.kept = make(map[string][]byte)
	defer func() {
		if s.gate != nil {
			s.gate.cancel()
		}
	}()

	var blobs, files []int
	for i, it := range s.items {
		switch {
		case it.oid != "":
			blobs = append(blobs, i)
		case it.unmerged && it.mode == "": // from the index: there is no single version to look at
			if s.conflict {
				s.findings[i].hold = "unresolved merge conflict"
			}
		default:
			files = append(files, i)
		}
	}

	for len(files) > 0 {
		n := min(len(files), 256)
		eachParallel(n, func(k int) { s.scanFile(files[k]) })
		files = files[n:]
		if err := s.checkSyntax(false); err != nil {
			return err
		}
	}

	oids := make([]string, len(blobs))
	for k, i := range blobs {
		oids[k] = s.items[i].oid
	}
	slots := make(chan struct{}, runtime.NumCPU())
	var wg sync.WaitGroup
	err := readBlobs(s.root, oids, func(k int, size int64, r io.Reader) error {
		i := blobs[k]
		if size > scanInMemory {
			return s.scanStream(i, r)
		}
		data := make([]byte, size)
		if _, err := io.ReadFull(r, data); err != nil {
			return err
		}
		slots <- struct{}{}
		wg.Add(1)
		go func() {
			defer func() { <-slots; wg.Done() }()
			s.scanData(i, data)
		}()
		s.mu.Lock()
		full := s.jobBytes > syntaxBuffer
		s.mu.Unlock()
		if full {
			wg.Wait()
			return s.checkSyntax(true)
		}
		return nil
	})
	wg.Wait()
	if err != nil {
		return err
	}
	if err := s.forgiveKnownTokens(); err != nil {
		return err
	}
	return s.checkSyntax(true)
}

// forgiveKnownTokens: a secret that is in the committed version already is pushed with the history or was approved
// ('save --no-shield'). Holding the file back at every later edit would stop its sync and protect nothing.
func (s *repoScan) forgiveKnownTokens() error {
	oids := make([]string, len(s.suspects))
	for k, sus := range s.suspects {
		oids[k] = s.items[sus.item].headOID
	}
	return readBlobs(s.root, oids, func(k int, size int64, r io.Reader) error {
		if size > scanInMemory {
			return nil
		}
		old, err := io.ReadAll(r)
		if err != nil {
			return err
		}
		i, hit, data := s.suspects[k].item, s.suspects[k].hit, s.suspects[k].data
		if bytes.IndexByte(data, 0) >= 0 || bytes.IndexByte(old, 0) >= 0 {
			return nil // UTF-16 or binary: lines and offsets are not what they seem
		}
		from, line := 0, 1
		if crlf := []byte("\r\n"); bytes.Contains(data, crlf) || bytes.Contains(old, crlf) {
			data, old = bytes.ReplaceAll(data, crlf, []byte("\n")), bytes.ReplaceAll(old, crlf, []byte("\n"))
			hit.from = 0
		}
		for range 200 {
			known, whole := knownPart(data[from:], hit, hit.line-line)
			if len(known) < minKnownToken || replaceKnown(old, known, whole, nil) == 0 {
				return nil
			}
			if hit.from > 0 { // no need to look at the clean part again
				from, line = from+hit.from, hit.fromLine
			}
			next := bytes.Clone(data)
			if replaceKnown(data, known, whole, next) == 0 {
				return nil
			}
			data = next
			if hit, err = scanContentFrom(s.items[i].path, bytes.NewReader(data[from:]), line); err != nil {
				return err
			}
			if hit == nil {
				s.findings[i].secret = ""
				s.checkLater(i, s.suspects[k].data)
				return nil
			}
			s.findings[i].secret = hit.String() // the one that is new
		}
		return nil
	})
}

// knownPart returns the text that has to be in the committed version too, or the hit is a new secret. skip = lines before
// it. A token with a shape of its own: that token. Everything else: whole lines, because nobody can tell where the value
// ends, and keys of one kind all begin the same (whole = true).
func knownPart(data []byte, hit *secretHit, skip int) (known []byte, whole bool) {
	for ; skip > 0; skip-- {
		nl := bytes.IndexByte(data, '\n')
		if nl < 0 {
			return nil, false
		}
		data = data[nl+1:]
	}
	first, rest, _ := bytes.Cut(data, []byte("\n"))
	switch {
	case hit.kind == "private key":
		begin := bytes.Index(first, []byte("-----BEGIN "))
		if begin < 0 {
			return nil, false
		}
		end := bytes.Index(data[begin:], []byte("-----END "))
		if end < 0 {
			return nil, false
		}
		end += begin
		last, _, _ := bytes.Cut(data[end:], []byte("\n"))
		return data[:end+len(last)], true
	case hit.kind == "private key in base64":
		n := len(first)
		for len(rest) > 0 { // wrapped
			var l []byte
			l, rest, _ = bytes.Cut(rest, []byte("\n"))
			if !onlyBase64(bytes.TrimSpace(l)) {
				break
			}
			n += 1 + len(l)
		}
		return data[:n], true
	case hit.token == "" || hit.kind == "credential" || strings.HasPrefix(hit.kind, "password"):
		return first, true
	}
	at := bytes.Index(first, []byte(hit.token))
	if at < 0 {
		return nil, false
	}
	end := at + len(hit.token)
	for at > 0 && isTokenByte(first[at-1]) {
		at--
	}
	for end < len(first) && isTokenByte(first[end]) {
		end++
	}
	return first[at:end], false
}

func onlyBase64(l []byte) bool {
	for _, c := range l {
		if !isASCIIAlnum(c) && c != '+' && c != '/' && c != '=' {
			return false
		}
	}
	return len(l) > 0
}

// replaceKnown blanks every place in out (if given) where data has this text as whole lines, or as a token that is not
// part of a longer one. It returns their number.
func replaceKnown(data, known []byte, whole bool, out []byte) (n int) {
	for pos := 0; ; {
		at := bytes.Index(data[pos:], known)
		if at < 0 {
			return n
		}
		at += pos
		end := at + len(known)
		pos = at + 1
		if whole {
			if at > 0 && data[at-1] != '\n' || end < len(data) && data[end] != '\n' {
				continue
			}
		} else if at > 0 && isTokenByte(data[at-1]) || end < len(data) && isTokenByte(data[end]) {
			continue
		}
		n++
		if out == nil {
			return n
		}
		for i := at; i < end; i++ {
			if out[i] != '\n' {
				out[i] = ' '
			}
		}
		pos = end
	}
}

func (s *repoScan) scanFile(i int) {
	it := s.items[i]
	p := filepath.Join(s.root, filepath.FromSlash(it.path))
	unreadable := func(err error) {
		if s.secrets && !errors.Is(err, fs.ErrNotExist) { // a file that is gone by now can't be committed
			s.findings[i].secret = "could not be scanned"
		}
	}
	st, err := os.Lstat(p)
	if err != nil {
		unreadable(err)
		return
	}
	if st.Mode()&fs.ModeSymlink != 0 {
		target, err := os.Readlink(p)
		if err != nil {
			unreadable(err)
			return
		}
		s.scanLink(i, []byte(target))
		return
	}
	if !st.Mode().IsRegular() {
		return // git adds neither directories nor pipes
	}
	if safe, reason := isSafePath(s.root, it.path); !safe {
		if s.secrets {
			s.findings[i].secret = reason
		}
		return
	}
	f, err := os.Open(p)
	if err != nil {
		unreadable(err)
		return
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		unreadable(err)
		return
	}
	if !fi.Mode().IsRegular() {
		return
	}
	if fi.Size() > scanInMemory {
		if err := s.scanStream(i, f); err != nil {
			unreadable(err)
		}
		return
	}
	data, err := io.ReadAll(io.LimitReader(f, scanInMemory+1))
	if err != nil {
		unreadable(err)
		return
	}
	if int64(len(data)) > scanInMemory {
		if err := s.scanStream(i, io.MultiReader(bytes.NewReader(data), f)); err != nil {
			unreadable(err)
		}
		return
	}
	s.scanData(i, data)
}

// scanLink: a symlink commits only the text of its target.
func (s *repoScan) scanLink(i int, target []byte) {
	if s.secrets {
		if hit := signatureHit(target, lowerASCII(nil, target), 1); hit != nil {
			s.findings[i].secret = hit.String()
		}
	}
}

func (s *repoScan) scanStream(i int, r io.Reader) error {
	if !s.secrets {
		return nil
	}
	hit, err := contentVerdict(s.items[i].path, r)
	if hit != nil {
		s.findings[i].secret = hit.String()
	}
	return err
}

func (s *repoScan) scanData(i int, data []byte) {
	it := s.items[i]
	if it.mode == modeSymlink {
		s.scanLink(i, data)
		return
	}
	if s.secrets {
		if hit, _ := contentVerdict(it.path, bytes.NewReader(data)); hit != nil {
			s.findings[i].secret = hit.String()
			if it.headOID != "" && !strings.HasPrefix(hit.kind, "sensitive file name") {
				s.mu.Lock()
				if s.suspectBytes += len(data); s.suspectBytes < syntaxBuffer {
					s.suspects = append(s.suspects, suspect{i, hit, data})
				}
				s.mu.Unlock()
			}
		}
	}
	if s.keep != nil && s.keep(it.path) {
		s.mu.Lock()
		s.kept[it.path] = data
		s.mu.Unlock()
	}
	if s.findings[i].secret == "" {
		s.checkLater(i, data)
	}
}

// checkLater looks for conflict markers and puts the file on the list for the parsers.
func (s *repoScan) checkLater(i int, data []byte) {
	it := s.items[i]
	line, conflict := 0, false
	if s.conflict && !strings.HasPrefix(strings.ToLower(filepath.Base(it.path)), "fixture_") {
		line, conflict = findConflict(it.path, data, s.strict || it.unmerged)
	}
	if conflict {
		s.findings[i].hold = conflictMessage(line)
	}
	if s.syntax && wantsSyntaxCheck(it.path, int64(len(data))) || conflict && it.headOID != "" {
		s.mu.Lock()
		s.jobs = append(s.jobs, syntaxJob{it.path, data})
		s.jobItems = append(s.jobItems, i)
		s.jobBytes += len(data)
		s.mu.Unlock()
	}
}

// checkSyntax runs the parsers on the content collected so far. Only call it while nothing else is scanning.
func (s *repoScan) checkSyntax(flush bool) error {
	if len(s.jobs) == 0 || !flush && s.jobBytes < syntaxBuffer {
		return nil
	}
	jobs, items := s.jobs, s.jobItems
	s.jobs, s.jobItems, s.jobBytes = nil, nil, 0
	if s.gate == nil {
		s.gate = newSyntaxGate(s.root)
	}
	verdicts := make([]syntaxVerdict, len(jobs))
	if s.syntax {
		verdicts = s.gate.check(jobs)
	}
	var compare []int
	var oids []string
	for k, v := range verdicts {
		i := items[k]
		it := s.items[i]
		if s.findings[i].hold != "" && v.state == syntaxAccepted && !s.strict && !it.unmerged {
			s.findings[i].hold = "" // the markers are inside a string
		}
		if s.findings[i].hold == "" && v.state == syntaxRejected {
			s.findings[i].hold = v.reason
		}
		if s.findings[i].hold != "" && it.headOID != "" && !it.unmerged {
			compare = append(compare, i)
			oids = append(oids, it.headOID)
		}
	}

	// If the committed version fails the same check, the check is wrong about this file or the user wants it like that.
	old := make([]syntaxJob, len(compare))
	err := readBlobs(s.root, oids, func(k int, size int64, r io.Reader) error {
		old[k].path = s.items[compare[k]].path
		if size > scanInMemory {
			return nil
		}
		var err error
		old[k].data, err = io.ReadAll(r)
		return err
	})
	if err != nil {
		return err
	}
	oldVerdicts := make([]syntaxVerdict, len(old))
	if s.syntax {
		oldVerdicts = s.gate.check(old)
	}
	for k, i := range compare {
		_, hadConflict := findConflict(old[k].path, old[k].data, s.strict)
		if hadConflict || oldVerdicts[k].state == syntaxRejected || s.syntax && s.gate.ctx.Err() != nil {
			s.findings[i].hold = ""
		}
	}
	return nil
}
