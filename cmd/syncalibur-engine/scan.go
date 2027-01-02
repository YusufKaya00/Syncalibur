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
)

// finding: why a file is kept out of the commit. secret wins over hold.
type finding struct {
	secret string
	hold   string
}

// suspect: a file with a token that its committed version may have as well.
type suspect struct {
	item int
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
		i, data := s.suspects[k].item, s.suspects[k].data
		hit, err := newSecret(s.items[i].path, old, data)
		if err != nil {
			return err
		}
		if hit != nil {
			s.findings[i].secret = hit.String()
			return nil
		}
		s.findings[i].secret = ""
		s.checkLater(i, data)
		return nil
	})
}

var keySignatures = func() (keys []signature) {
	for _, sig := range signatures {
		if strings.HasPrefix(sig.kind, "private key") {
			keys = append(keys, sig)
		}
	}
	return keys
}()

// newSecret scans a file without the lines that its old version has word for word. Nothing less than a whole line counts
// as known: who can tell where a password ends? That works because every signature looks at one line only. What does not:
//   - private keys. All of one kind begin the same, so they are never known.
//   - files like secrets.yaml, where a value may be on the next line: all lines of it have to be known.
//   - the lines around certificates, which tell the scan what is in between: they stay.
func newSecret(name string, old, data []byte) (*secretHit, error) {
	if bytes.IndexByte(data, 0) >= 0 { // UTF-16 or binary: lines are not what they seem
		return contentVerdict(name, bytes.NewReader(data))
	}
	crlf, lf := []byte("\r\n"), []byte("\n")
	data, old = bytes.ReplaceAll(data, crlf, lf), bytes.ReplaceAll(old, crlf, lf)
	if kind, start, _, ok := findAmong(keySignatures, data, nil); ok {
		return &secretHit{kind: kind, line: 1 + bytes.Count(data[:start], lf)}, nil
	}
	lines := make(map[string]bool)
	for _, line := range bytes.Split(old, lf) {
		lines[string(line)] = true
	}
	rule := contentRuleFor(name)
	if rule != nil {
		known := func(from, to int) bool {
			from = bytes.LastIndexByte(data[:from], '\n') + 1
			if nl := bytes.IndexByte(data[to:], '\n'); nl >= 0 {
				to += nl
			} else {
				to = len(data)
			}
			for _, line := range bytes.Split(data[from:to], lf) {
				if !lines[string(line)] {
					return false
				}
			}
			return true
		}
		if hit := sensitiveContentMatch(rule, name, data, 1, known); hit != nil {
			return hit, nil
		}
	}
	for start := 0; start < len(data); {
		end := start + bytes.IndexByte(data[start:], '\n')
		if end < start {
			end = len(data)
		}
		if line := data[start:end]; lines[string(line)] && !bytes.Contains(line, []byte("-----")) {
			for i := range line {
				line[i] = ' '
			}
		}
		start = end + 1
	}
	return scanWith(nil, name, bytes.NewReader(data))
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
					s.suspects = append(s.suspects, suspect{i, data})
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
