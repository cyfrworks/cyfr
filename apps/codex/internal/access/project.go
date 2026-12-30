// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"
)

// ProjectVar is the setting of .env that names the folder's Docker Compose
// project, the -p every compose call of cyfr's passes: its containers,
// networks and volumes are told from every other's by it alone.
const ProjectVar = "COMPOSE_PROJECT_NAME"

// projectPattern is a name Docker Compose takes as a project's.
var projectPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]*$`)

// NewProject mints the name of a folder's project, which no other has.
func NewProject() (string, error) {
	var b [6]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return "cyfr-" + hex.EncodeToString(b[:]), nil
}

// folderName is the name Docker Compose gives the project of the folder dir
// where nothing states one: its base name lowercased, every character outside
// [a-z0-9_-] dropped, then any leading character that is not a letter or a
// digit. "" where that leaves nothing.
func folderName(dir string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(filepath.Base(dir)) {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_' || r == '-' {
			b.WriteRune(r)
		}
	}
	return strings.TrimLeft(b.String(), "_-")
}

// claim is the folder's own record of the project it took (claimFile), made in
// the step that marks the project as the folder's (take). It goes where the
// folder goes, so a folder that is found at a path another has left is told from
// that one. Folder, the path it had then, tells a copy from what it was copied
// from, and Directory, the directory itself (directoryOf), a folder that was moved
// from a copy of one that is not there.
type claim struct {
	Project   string `json:"project"`
	Folder    string `json:"folder"`
	Directory string `json:"directory,omitempty"`
}

// claimFile is where the record is, under stateDir.
const claimFile = "project.json"

// naming is what a folder says of its project's name.
type naming struct {
	// env is whether there is a .env, and stated whether it states the name.
	env, stated bool
	// said is whether the folder says the name itself, in .env or by its record.
	said bool
	// name is that name, or, of a .env that states none in a folder with no
	// record, the one Docker Compose gives the folder: its own. "" where there is
	// neither.
	name string
	// fresh is a name minted for the folder just now, which Docker holds nothing
	// of.
	fresh bool
	// ours is whether its .env has a setting of CYFR's.
	ours bool
	// folder is where the folder was when it took that project, "" where it has
	// no record of that, and directory the directory it was.
	folder, directory string
}

// namingOf reads the .env in dir, and the record of the project it took. A .env
// or a record that does not read, or that states a name Docker Compose does not
// take, is refused: whose the stack is cannot be told from it, and no other name
// stands in.
func namingOf(dir string) (naming, error) {
	var n naming
	data, err := os.ReadFile(filepath.Join(dir, ".env"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return naming{}, err
	}
	if err == nil {
		n.env = true
		d, err := readDotenv(data, composeEnv)
		if err != nil {
			return naming{}, err
		}
		var ref *Refusal
		if n.name, n.stated, ref = d.project(); ref != nil {
			return naming{}, ref
		}
		for key := range d.env {
			n.ours = n.ours || strings.HasPrefix(key, "CYFR_")
		}
	}
	var c claim
	record := filepath.Join(dir, stateDir, claimFile)
	there, err := readJSON(record, &c)
	if err == nil && there && !projectPattern.MatchString(c.Project) {
		err = fmt.Errorf("access: %s names no project", record)
	}
	if err != nil {
		return naming{}, fmt.Errorf("%w, so whose the stack is cannot be told. Remove that file, and see that .env states %s", err, ProjectVar)
	}
	if !n.stated && there {
		n.name = c.Project
	}
	n.said = n.stated || there
	if there && c.Project == n.name {
		n.folder, n.directory = c.Folder, c.Directory
	}
	if n.env && !n.said {
		n.name = folderName(dir)
	}
	return n, nil
}

// project is the name .env states for its folder's project, literally: one it
// takes from the caller's environment would be another's word. An empty one
// states none.
func (d *dotenv) project() (name string, stated bool, ref *Refusal) {
	invalid := Refuse("compose_env_refused", map[string]string{"key": ProjectVar, "why": "invalid"})
	for _, st := range d.statementsOf(ProjectVar) {
		if st.inherit || st.quote != '\'' && strings.Contains(st.text, "$") {
			return "", false, invalid
		}
	}
	name = d.env[ProjectVar]
	switch {
	case name == "":
		return "", false, nil
	case !projectPattern.MatchString(name):
		return "", false, invalid
	}
	return name, true, nil
}

// holdsHome is whether the folder dir has what a CYFR keeps, whatever else is
// gone from it.
func holdsHome(dir string) bool {
	for _, of := range []string{"home", "teller"} {
		if _, err := os.Lstat(filepath.Join(dir, "data", of)); !errors.Is(err, fs.ErrNotExist) {
			return true
		}
	}
	return false
}

// holdsCYFR is whether the folder dir, which says n, still has something of a CYFR:
// the settings, the files cyfr keeps, what a CYFR keeps, or a compose file that runs
// one, or that does not read.
func holdsCYFR(dir string, n naming) bool {
	if n.said || n.ours || holdsHome(dir) {
		return true
	}
	if _, err := os.Lstat(filepath.Join(dir, stateDir)); !errors.Is(err, fs.ErrNotExist) {
		return true
	}
	for _, name := range ComposeMainFiles {
		data, err := os.ReadFile(filepath.Join(dir, name))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		var c struct {
			Services map[string]any `yaml:"services"`
		}
		if err != nil || yaml.Unmarshal(data, &c) != nil {
			return true
		}
		if _, runs := c.Services[CyfrService]; runs {
			return true
		}
	}
	return false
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
// started from that file, so `cyfr down` stops from a directory that holds
// one and refuses one that holds none.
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
