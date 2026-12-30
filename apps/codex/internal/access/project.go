// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
)

// ProjectNameVar is the .env setting holding a CYFR folder's Docker Compose
// project name. It is the one COMPOSE_* setting allowed in .env so that
// containers, networks and volumes belong to that folder alone, move with it,
// and are never shared between two folders of the same basename.
const ProjectNameVar = "COMPOSE_PROJECT_NAME"

var validProjectNamePattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]*$`)

// ValidProjectName reports whether name is a valid Docker Compose project
// name: lowercase ASCII letters, digits, hyphens and underscores, starting
// with a letter or digit.
func ValidProjectName(name string) bool {
	return validProjectNamePattern.MatchString(name)
}

// NewProjectName returns a fresh Docker Compose project name for a new CYFR
// folder: "cyfr-" followed by 8 lowercase hexadecimal digits.
func NewProjectName() (string, error) {
	b := make([]byte, 4)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return "cyfr-" + hex.EncodeToString(b), nil
}

// ProjectOf is the Docker Compose project name of the CYFR folder dir: the
// literal COMPOSE_PROJECT_NAME written in dir/.env when valid, or Compose's
// folder-derived default when .env is absent or has not set one yet. It never
// reads COMPOSE_PROJECT_NAME from the caller's environment.
func ProjectOf(dir string) string {
	if data, err := os.ReadFile(filepath.Join(dir, ".env")); err == nil {
		if name, ok := readProjectName(data); ok {
			return name
		}
	}
	return legacyProjectName(dir)
}

// readProjectName returns the last valid literal COMPOSE_PROJECT_NAME assigned
// in data, reading leniently so a broken unrelated line does not hide a
// project's name from stop or recovery, and never inheriting or interpolating
// from the caller's environment.
func readProjectName(data []byte) (string, bool) {
	stmts, _ := scanDotenv(string(data), true, nil)
	noEnv := func(string) (string, bool) { return "", false }
	name := ""
	for _, st := range stmts {
		if st.key != ProjectNameVar {
			continue
		}
		if st.inherit || (st.quote != '\'' && strings.Contains(st.text, "$")) {
			name = ""
			continue
		}
		v, err := st.value(noEnv)
		if err != nil {
			name = ""
			continue
		}
		name = v
	}
	if !ValidProjectName(name) {
		return "", false
	}
	return name, true
}

// legacyProjectName is Docker Compose's default project name for dir, used for
// folders set up before COMPOSE_PROJECT_NAME was written into .env: its base
// name lowercased, every character outside [a-z0-9_-] dropped, then any
// leading character that is not a letter or a digit.
func legacyProjectName(dir string) string {
	if abs, err := filepath.Abs(dir); err == nil {
		dir = abs
	}
	var b strings.Builder
	for _, r := range strings.ToLower(filepath.Base(dir)) {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_' || r == '-' {
			b.WriteRune(r)
		}
	}
	return strings.TrimLeft(b.String(), "_-")
}

// The file names docker compose loads from the project directory when no
// file is named, each list in its order of preference: one main file and
// at most one override file read after it.
var (
	ComposeMainFiles     = []string{"compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml"}
	ComposeOverrideFiles = []string{"compose.override.yml", "compose.override.yaml", "docker-compose.override.yml", "docker-compose.override.yaml"}
)

// HasComposeFile reports whether dir holds a main compose file by any of
// ComposeMainFiles, whatever else it holds. A stack is its directory's,
// started from that file and named after the directory, so `cyfr down`
// stops from a directory that holds one and refuses one that holds none.
// Which file compose loads when two are present is DefaultFiles'
// refusal, a start's: a stop reaches every container of the project by
// its label whichever file it is, and verifies the stop the same way.
func HasComposeFile(dir string) bool {
	for _, name := range ComposeMainFiles {
		if _, err := os.Lstat(filepath.Join(dir, name)); err == nil {
			return true
		}
	}
	return false
}

// DefaultFiles is the file set docker compose loads by default from the
// project directory dir, each name relative to it: its one main file,
// and its override file, "" when there is none. It is refused when it is
// not determined: no main file, two main files, of which compose loads
// one and warns, or two override files, of which it picks one.
func DefaultFiles(dir string) (main, override string, err error) {
	files, err := defaultFileSet(dir)
	if err != nil {
		return "", "", err
	}
	if len(files) > 1 {
		override = files[1]
	}
	return files[0], override, nil
}

func (e *Engine) defaultFiles() ([]string, error) { return defaultFileSet(e.dir) }

func defaultFileSet(dir string) ([]string, error) {
	present := func(names []string) []string {
		var found []string
		for _, name := range names {
			if _, err := os.Lstat(filepath.Join(dir, name)); err == nil {
				found = append(found, name)
			}
		}
		return found
	}
	mains, overrides := present(ComposeMainFiles), present(ComposeOverrideFiles)
	switch {
	case len(mains) == 0:
		return nil, fmt.Errorf("access: %s holds no compose file (%s), so the stack cannot be started from it", dir, strings.Join(ComposeMainFiles, ", "))
	case len(mains) > 1:
		return nil, fmt.Errorf("access: the project holds %s, of which docker compose loads one; keep one", strings.Join(mains, " and "))
	case len(overrides) > 1:
		return nil, fmt.Errorf("access: the project holds the override files %s, of which docker compose loads one; keep one", strings.Join(overrides, ", "))
	}
	return append(mains, overrides...), nil
}

// OwnProcessGroup starts cmd as the leader of a process group of its own,
// as the engine starts docker, so an interrupt at the terminal reaches
// cyfr alone and cyfr ends the call.
func OwnProcessGroup(cmd *exec.Cmd) { ownGroup(cmd) }
