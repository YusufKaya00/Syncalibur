package main

import (
	"os"
	"path/filepath"
)

// File-level shortcuts to the content checks.

func detectConflictMarkers(filePath string) (bool, string) {
	data, err := os.ReadFile(filePath)
	if err != nil {
		return false, ""
	}
	line, found := findConflict(filepath.ToSlash(filePath), data, false)
	if !found {
		return false, ""
	}
	return true, holdDetail(filepath.Base(filePath), conflictMessage(line))
}

func validateFileSyntax(repoRoot, relPath string) (bool, string) {
	data, err := os.ReadFile(filepath.Join(repoRoot, relPath))
	if err != nil {
		return true, ""
	}
	gate := newSyntaxGate(repoRoot)
	defer gate.cancel()
	v := gate.check([]syntaxJob{{filepath.ToSlash(relPath), data}})[0]
	if v.state != syntaxRejected {
		return true, ""
	}
	return false, holdDetail(relPath, v.reason)
}

func validateSQLSyntax(data []byte, relPath string) (bool, string) {
	ok, reason := checkSQL(data)
	if !ok {
		reason = relPath + ": " + reason
	}
	return ok, reason
}

func detectSecretsInFile(filePath string) (bool, string) {
	f, err := os.Open(filePath)
	if err != nil {
		return true, displayPath(filepath.Base(filePath)) + ": could not be scanned"
	}
	defer f.Close()
	hit, err := contentVerdict(filePath, f)
	if err != nil {
		return true, displayPath(filepath.Base(filePath)) + ": could not be scanned"
	}
	if hit == nil {
		return false, ""
	}
	return true, displayPath(filepath.Base(filePath)) + ": " + hit.String()
}
