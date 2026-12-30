// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"time"
)

// labelFolder is on a project's mark, and says by its absolute path the folder
// the project is of.
const labelFolder = "run.cyfr.folder"

// markOf is the volume that marks whose the project named project is. It holds
// nothing and no container mounts it, so that it can be made again for a folder
// that was moved, and it stays where the containers are gone and the networks
// too. Docker Compose is told nothing of it, nor of the label: it takes a
// changed label of a volume for another volume, and offers to make that anew
// without what it held.
func markOf(project string) string { return project + "_cyfr-folder" }

// markArgs are the docker arguments that make the mark of project for the
// folder dir. Of two that make it at once Docker keeps one, and says no more.
func markArgs(project, dir string) []string {
	return []string{"volume", "create", "--label", labelProject + "=" + project, "--label", labelFolder + "=" + dir, markOf(project)}
}

// look settles, once an engine, which project the folder's is and that it is
// this folder's, and changes nothing: what every read of the stack asks first,
// and Lock before anything is asked of it under the lock. A folder that says no
// name yet is given a new one, which nothing in Docker has, and which is the
// folder's once it is taken (take).
func (e *Engine) look(ctx context.Context) (err error) {
	if e.settled {
		return nil
	}
	defer func() { err = nothingDone(err) }()
	n, err := e.naming(ctx)
	if err == nil {
		_, err = e.ownerOf(ctx, n)
	}
	if err != nil {
		return err
	}
	e.project, e.projectErr, e.settled, e.fresh = n.name, nil, true, n.fresh
	return nil
}

// take makes the project the folder's, before the first change of the stack:
// every operation that changes it passes here, and none that only looks. In one
// step the folder records the project (claim) and Docker marks it as the
// folder's (markOf). A project that is another folder's, or of which it cannot
// be told whose it is, is refused with nothing changed. Two folders that take
// one name at once are kept apart by a lock of that name.
//
// With write, a .env that states no name is given it.
func (e *Engine) take(ctx context.Context, write bool) (err error) {
	if err := e.requireLock(); err != nil || e.taken {
		return err
	}
	defer func() { err = nothingDone(err) }()
	n, err := e.naming(ctx)
	if err != nil {
		return err
	}
	release, err := lockProjectName(ctx, n.name)
	if err != nil {
		return err
	}
	defer release()
	owner, err := e.ownerOf(ctx, n)
	if err != nil {
		return err
	}
	if err := e.still(); err != nil {
		return err
	}
	if itself := directoryOf(e.dir); n.folder == "" || !e.isOwn(n.folder) || n.directory != itself {
		if err := e.writeJSON(e.path(claimFile), claim{Project: n.name, Folder: placeOf(e.dir), Directory: itself}); err != nil {
			return err
		}
	}
	if !owner.own {
		if err := e.mark(ctx, n.name, owner.marked); err != nil {
			return err
		}
	}
	if write && n.env && !n.stated {
		if err := e.still(); err != nil {
			return err
		}
		if err := EditEnvFile(e.envPath(), map[string]string{ProjectVar: n.name}, nil); err != nil {
			return fmt.Errorf("access: %s could not be written to .env, so nothing was started or changed: %w", ProjectVar, err)
		}
	}
	e.project, e.projectErr, e.settled, e.fresh, e.taken = n.name, nil, true, false, true
	return nil
}

// stillOwn asks again, of a project this engine has taken, whether the folder says
// it and it is no other's.
func (e *Engine) stillOwn(ctx context.Context) (err error) {
	defer func() { err = nothingDone(err) }()
	n, err := e.naming(ctx)
	if err == nil && n.name != e.project {
		err = fmt.Errorf("%s names %s for Docker by now, and this command began with %s", e.dir, n.name, e.project)
	}
	if err == nil {
		_, err = e.ownerOf(ctx, n)
	}
	return err
}

// naming is what the folder says of its project (namingOf), and the name it is
// to take where it says none.
func (e *Engine) naming(ctx context.Context) (naming, error) {
	n, err := namingOf(e.dir)
	if err != nil {
		return n, err
	}
	if !n.said {
		if err := e.refuseUnsaid(ctx, n); err != nil {
			return n, err
		}
	}
	if n.name == "" {
		n.fresh = true
		// The one it looked with, where it did.
		if n.name = e.project; n.name == "" {
			n.name, err = NewProject()
		}
	}
	return n, err
}

// refuseUnsaid refuses the folder that says no project of its own while Docker
// holds one as of this path: by a mark, which is not made without the folder's
// record of it, or by containers under another name than the folder's own. It is
// this folder's, which lost its record and the line in .env, or that of one
// that was here before and was moved. A folder that holds nothing of a CYFR is
// no such one: it is given a project of its own.
func (e *Engine) refuseUnsaid(ctx context.Context, n naming) error {
	if !n.env && !holdsHome(e.dir) {
		return nil
	}
	marks, err := e.marks(ctx, "")
	if err != nil {
		return err
	}
	started, err := e.labels(ctx, []string{labelWorkingDir, labelProject}, "ps", "-a", "--no-trunc", "--filter", "label="+labelService+"="+CyfrService)
	if err != nil {
		return err
	}
	var here []string
	for _, m := range marks {
		if e.isOwn(m.folder) {
			here = append(here, m.project)
		}
	}
	for _, c := range started {
		if e.isOwn(c[0]) && c[1] != "" && c[1] != n.name && !slices.Contains(here, c[1]) {
			here = append(here, c[1])
		}
	}
	if len(here) == 0 {
		return nil
	}
	slices.Sort(here)
	line := here[0]
	if len(here) > 1 {
		line = "<one of them>"
	}
	return errWhose{dir: e.dir, what: "Docker holds " + strings.Join(here, " and ") + " as of the CYFR in " + e.dir + ", and nothing in that folder says that it is the one", how: "put the line " + ProjectVar + "=" + line + " into its .env"}
}

// mark has Docker mark the project named name as this folder's, in place of the
// mark that is there where marked.
func (e *Engine) mark(ctx context.Context, name string, marked bool) error {
	if err := e.still(); err != nil {
		return err
	}
	if marked {
		// Of a folder that is gone, or has another name by now.
		if res, err := e.docker.Run(ctx, Call{Args: []string{"volume", "rm", markOf(name)}, Deadline: probeDeadline}); err != nil {
			return unsaid(res, err)
		}
		if err := e.still(); err != nil {
			return err
		}
	}
	if res, err := e.docker.Run(ctx, Call{Args: markArgs(name, placeOf(e.dir)), Deadline: probeDeadline}); err != nil {
		return unsaid(res, err)
	}
	// Whoever made it first has it.
	marks, err := e.marks(ctx, name)
	if err == nil {
		err = e.still()
	}
	if err == nil && (len(marks) != 1 || !e.isOwn(marks[0].folder)) {
		err = fmt.Errorf("Docker did not keep the volume %s, which says whose folder the stack is of. Nothing was started or changed", markOf(name))
	}
	return err
}

// folderMark is a mark: the project it is on, and the folder it says that is of.
type folderMark struct{ project, folder string }

// marks are the marks Docker holds, or that of the project named project alone.
// A volume of any other name is none, whatever its labels.
func (e *Engine) marks(ctx context.Context, project string) ([]folderMark, error) {
	args := []string{"volume", "ls", "--filter", "label=" + labelFolder}
	if project != "" {
		args = append(args, "--filter", "label="+labelProject+"="+project)
	}
	rows, err := e.listed(ctx, append([]string{".Name"}, labelFields(labelFolder, labelProject)...), args...)
	if err != nil {
		return nil, err
	}
	var marks []folderMark
	for _, r := range rows {
		if r[0] == markOf(r[2]) {
			marks = append(marks, folderMark{project: r[2], folder: r[1]})
		}
	}
	return marks, nil
}

// owned is what Docker says of whose a project is: marked as this folder's, or
// marked at all, as another's that has no claim on it any more.
type owned struct{ own, marked bool }

// ownerOf asks Docker whose the project is that this folder says it has, n. A
// fresh one is nobody's yet.
//
// It is refused while another folder has it (rivalOf): by its mark, by the folder
// Compose started its containers from, and by the folder this one was when it took
// it. Of a folder that is not there, or has nothing in it, it cannot be seen whether
// it was moved here or is only away, as one on a disk that is not plugged in. This
// folder has the project by itself only where it is that very directory, moved
// (directoryOf). Otherwise nobody has it while it runs from there (errRuns), and
// once it does not a person has to say that it was moved (Moved).
//
// Where no folder is another's and nothing says that it is this folder's, it is
// refused too (errWhose), and nobody's to take: a stack whose folder has given it
// up, where this one does not say the name itself, and networks and volumes that
// neither a mark nor a container is beside.
func (e *Engine) ownerOf(ctx context.Context, n naming) (owned, error) {
	if n.fresh {
		return owned{}, nil
	}
	marks, err := e.marks(ctx, n.name)
	if err != nil {
		return owned{}, err
	}
	owner := owned{marked: len(marks) > 0}
	var from []string
	for _, m := range marks {
		if e.isOwn(m.folder) {
			owner.own = true
		} else {
			from = append(from, m.folder)
		}
	}
	itself := n.directory != "" && n.directory == directoryOf(e.dir)
	if owner.own && itself {
		return owner, nil
	}
	started, err := e.listed(ctx, append(labelFields(labelWorkingDir), ".State"), "ps", "-a", "--no-trunc", "--filter", "label="+labelProject+"="+n.name)
	if err != nil {
		return owned{}, err
	}
	// A folder that says no name has the one its spelling ends in, so each spelling
	// is asked for itself, of one folder too.
	here := false
	var runs []string
	for _, c := range started {
		switch {
		case c[0] == "":
			continue
		case e.isOwn(c[0]):
			here = true
			continue
		case !slices.Contains(from, c[0]):
			from = append(from, c[0])
		}
		if running(c[1]) {
			runs = append(runs, c[0])
		}
	}
	held := oncePerFolder(from)
	if n.folder != "" && !e.isOwn(n.folder) && !slices.Contains(from, n.folder) {
		from = append(from, n.folder)
	}
	// A spelling that has the name counts before one that says nothing.
	var untold error
	var away []string
	for _, dir := range from {
		notThere, err := rivalOf(e.dir, dir, n.name)
		switch {
		case notThere:
			away = append(away, dir)
		case owner.own:
		case errors.As(err, new(errWhose)):
			untold = cmp.Or(untold, err)
		case err != nil:
			return owned{}, err
		}
	}
	if untold != nil {
		return owned{}, untold
	}
	if !itself {
		for _, dir := range runs {
			if slices.Contains(away, dir) {
				return owned{}, errRuns{dir: e.dir, from: dir, name: n.name}
			}
		}
	}
	if owner.own || here || itself {
		return owner, nil
	}
	var left []string
	if len(held) == 0 {
		if left, err = e.left(ctx, n.name); err != nil || len(left) == 0 {
			return owner, err
		}
	}
	switch away = oncePerFolder(away); {
	case len(away) > 0:
		m := &Moved{Project: n.name, From: strings.Join(away, " and "), Dir: e.dir, said: n.said, marked: owner.marked, mark: markArgs(n.name, placeOf(e.dir))}
		if e.moved != nil && e.moved.Project == m.Project && e.moved.From == m.From {
			return owner, nil
		}
		return owned{}, m
	case n.folder != "" || len(held) > 0 && n.said:
		return owner, nil
	case len(held) > 0:
		return owned{}, errWhose{dir: e.dir, what: "Docker holds " + n.name + " as of the CYFR in " + strings.Join(held, " and ") + ", which has given it up, and nothing in " + e.dir + " says that it is this one's", how: "put the line " + ProjectVar + "=" + n.name + " into its .env"}
	}
	how := "run `docker " + strings.Join(quoted(runtime.GOOS, markArgs(n.name, placeOf(e.dir))), " ") + "`"
	if !n.stated {
		how = "put the line " + ProjectVar + "=" + n.name + " into its .env and " + how
	}
	return owned{}, errWhose{dir: e.dir, what: "Docker holds " + strings.Join(left, ", ") + ", and nothing says which folder's CYFR made them", how: how}
}

// oncePerFolder are dirs with each folder once, by its first spelling.
func oncePerFolder(dirs []string) []string {
	var once []string
	for _, dir := range dirs {
		if !slices.ContainsFunc(once, func(o string) bool { return sameFolder(o, dir) }) {
			once = append(once, dir)
		}
	}
	return once
}

// left are the networks and volumes Docker holds of the project named name, each
// with what it is.
func (e *Engine) left(ctx context.Context, name string) ([]string, error) {
	var left []string
	for _, kind := range []string{"network", "volume"} {
		rows, err := e.listed(ctx, []string{".Name"}, kind, "ls", "--filter", "label="+labelProject+"="+name)
		if err != nil {
			return nil, err
		}
		for _, r := range rows {
			left = append(left, "the "+kind+" "+r[0])
		}
	}
	return left, nil
}

// plainWord is a word that every shell reads as it is.
var plainWord = regexp.MustCompile(`^[A-Za-z0-9@+=:,./_-]+$`)

// quoted are args as the shell of system, a GOOS, reads each back as it is, for a
// person to type. A shell of Unix takes all but a single quote between two of them.
// Windows has two: both take double quotes, which no path has there, but PowerShell
// reads a $ and a ` within them, and none within single quotes.
func quoted(system string, args []string) []string {
	out := slices.Clone(args)
	for i, a := range out {
		windows := system == "windows"
		switch {
		case plainWord.MatchString(a), windows && plainWord.MatchString(strings.ReplaceAll(a, `\`, "/")):
		case !windows:
			out[i] = "'" + strings.ReplaceAll(a, "'", `'\''`) + "'"
		case strings.ContainsAny(a, "$`"):
			out[i] = "'" + strings.ReplaceAll(a, "'", "''") + "'"
		default:
			out[i] = `"` + a + `"`
		}
	}
	return out
}

// errWhose is the refusal of the folder dir where it cannot be told whose a
// stack is that Docker holds, for what, with how the person says that it is this
// folder's.
type errWhose struct{ dir, what, how string }

func (e errWhose) Error() string {
	return fmt.Sprintf("It cannot be told whose a stack is: %s. Nothing was started or changed. If it is this folder's, %s. If it is not, put the line %s=%s into the .env of %s: that CYFR then has nothing of it", e.what, e.how, ProjectVar, newName(), e.dir)
}

// newName is a name a refusal gives for the folder to take.
func newName() string {
	name, err := NewProject()
	if err != nil {
		return "<a new name>"
	}
	return name
}

// nothingDone is err, and where Docker did not say whose the stack is, that
// nothing was done.
func nothingDone(err error) error {
	if errors.As(err, new(errUnsaid)) {
		return fmt.Errorf("%w. Nothing was started or changed", err)
	}
	return err
}

// errRuns is the refusal of the folder dir while the project named name runs from
// the folder from, which is not there.
type errRuns struct{ dir, from, name string }

func (e errRuns) Error() string {
	return fmt.Sprintf("What Docker holds as %s runs from the CYFR in %s, and that folder is not there now, so no other folder is given it. Nothing was started or changed. "+
		"Bring that folder back, as by plugging its disk in. If it was moved to %s, or is gone for good, stop what runs with `docker compose -p %s stop` and run this again", e.name, e.from, e.dir, e.name)
}

// Moved is the refusal of the folder Dir where Docker holds Project as of the CYFR
// in From, which is not there now: whether that was moved here is a person's to say
// (Engine.SayMoved), whom cyfr up asks at a terminal.
type Moved struct {
	Project, From, Dir string
	// said is whether this folder says the project's name, marked whether Docker
	// marks the project, and mark the docker arguments that mark it as this
	// folder's: the same word, typed.
	said, marked bool
	mark         []string
}

func (m *Moved) Error() string {
	typed := "`docker " + strings.Join(quoted(runtime.GOOS, m.mark), " ") + "`"
	if m.marked {
		typed = "`docker volume rm " + markOf(m.Project) + "` and then " + typed
	}
	if !m.said {
		typed = "put the line " + ProjectVar + "=" + m.Project + " into the .env of " + m.Dir + ", and type " + typed
	} else {
		typed = "type " + typed
	}
	return fmt.Sprintf("What Docker holds as %s is of the CYFR in %s, and that folder is not there now. Whether it was moved to %s cannot be told. Nothing was started or changed. "+
		"If it was, say so: `cyfr up` asks at a terminal, or %s. If it is only away, as on a disk that is not plugged in, this folder is a copy: put the line %s=%s into its .env, which makes it a CYFR of its own", m.Project, m.From, m.Dir, typed, ProjectVar, newName())
}

// rivalOf refuses the project named name to the folder dir while the folder other,
// which Docker or this folder's record says it is of, has it. One that says the
// project's name has it, so one of the two is a copy of the other (errCopy), and so
// may one that cannot be looked into. One that says no name at all, and whose own is
// another, may be the stack's or another CYFR that was put there: that cannot be told
// (errWhose). One that states another project itself has given it up. One that is not
// there, or has nothing of a CYFR in it, as the place of a disk that is not plugged
// in, is no rival by itself, and has not given it up (notThere).
func rivalOf(dir, other, name string) (notThere bool, err error) {
	info, err := os.Stat(other)
	switch {
	case errors.Is(err, fs.ErrNotExist), err == nil && !info.IsDir():
		return true, nil
	case err != nil:
		return false, errCopy{dir: dir, other: other, name: name, unread: err}
	}
	n, err := namingOf(other)
	switch {
	case err != nil:
		return false, errCopy{dir: dir, other: other, name: name, unread: err}
	case n.said && n.name != name:
		return false, nil
	case !holdsCYFR(other, n):
		return true, nil
	case n.name != name:
		return false, errWhose{dir: dir, what: "Docker holds " + name + " as of the CYFR in " + other + ", which is still there and states no project of its own", how: "put the line " + ProjectVar + "=" + newName() + " into the .env of " + other + ", so that it is a CYFR of its own"}
	}
	return false, errCopy{dir: dir, other: other, name: name, unsaid: !n.said}
}

// errCopy is the refusal of the folder dir whose project's name, name, the
// folder other has as well, or may have, being one that does not read for
// unread. unsaid is that the other has it as its folder's name alone, which may be
// another CYFR's by now that was put there.
type errCopy struct {
	dir, other, name string
	unread           error
	unsaid           bool
}

func (e errCopy) Error() string {
	same := "has the same name for Docker, " + e.name
	if e.unread != nil {
		same = "may still have it (" + e.unread.Error() + ")"
	}
	moved := ""
	if e.unsaid {
		moved = fmt.Sprintf(". If this folder is the one, moved, and the other is another CYFR by now, put a line like that into the .env of %s instead", e.other)
	}
	return fmt.Sprintf("What Docker holds as %s is of the CYFR in %s, and that folder %s, so one of the two is a copy of the other. Nothing was started or changed. "+
		"To act on that CYFR, set CYFR_FOLDER to %s. To make this folder, %s, a CYFR of its own, put the line %s=%s into its .env: it then has nothing of what Docker holds of the other%s",
		e.name, e.other, same, e.other, e.dir, ProjectVar, newName(), moved)
}

// placeOf is the one path a folder is known by, whatever link or short name it is
// reached by: with every link in it resolved. Of a folder that is not there, not yet
// or no more, the nearest one above it that is there says it. A folder is written
// down by it alone, and compared by sameFolder.
func placeOf(path string) string {
	below := ""
	for at := filepath.Clean(path); ; at = filepath.Dir(at) {
		if real, err := filepath.EvalSymlinks(at); err == nil {
			return filepath.Join(real, below)
		}
		if at == filepath.Dir(at) {
			return path
		}
		below = filepath.Join(filepath.Base(at), below)
	}
}

// sameFolder is whether a and b are one folder. Of two that are there the disk says
// it, which may take two spellings for one.
func sameFolder(a, b string) bool {
	if placeOf(a) == placeOf(b) {
		return true
	}
	x, err := os.Stat(a)
	if err != nil {
		return false
	}
	y, err := os.Stat(b)
	return err == nil && os.SameFile(x, y)
}

// isOwn is whether path, as Docker or a record holds it, is this folder.
func (e *Engine) isOwn(path string) bool { return sameFolder(path, e.dir) }

// labelFields are the labels names as the fields of a docker listing.
func labelFields(names ...string) []string {
	var fields []string
	for _, name := range names {
		fields = append(fields, `(.Label "`+name+`")`)
	}
	return fields
}

// labels are the labels names of each thing that the docker listing args lists,
// in that order.
func (e *Engine) labels(ctx context.Context, names []string, args ...string) ([][]string, error) {
	return e.listed(ctx, labelFields(names...), args...)
}

// listed are the fields of each thing that the docker listing args lists, in
// that order. Docker writes each thing's as a JSON list on a line of its own, so
// that no path is read as two.
func (e *Engine) listed(ctx context.Context, fields []string, args ...string) ([][]string, error) {
	var each []string
	for _, field := range fields {
		each = append(each, "{{json "+field+"}}")
	}
	res, err := e.docker.Run(ctx, Call{Args: append(args, "--format", "["+strings.Join(each, ",")+"]"), Deadline: probeDeadline})
	if err != nil {
		return nil, unsaid(res, err)
	}
	var rows [][]string
	for _, line := range strings.Split(string(res.Stdout), "\n") {
		if line = strings.TrimSpace(line); line == "" {
			continue
		}
		var row []string
		if err := json.Unmarshal([]byte(line), &row); err != nil {
			return nil, errUnsaid{fmt.Errorf("its answer does not read: %w", err)}
		}
		if len(row) != len(fields) {
			return nil, errUnsaid{fmt.Errorf("its answer has %d fields of a thing where %d were asked", len(row), len(fields))}
		}
		rows = append(rows, row)
	}
	return rows, nil
}

// unsaid is a docker call that failed where Docker was asked whose the stack is.
func unsaid(res Result, err error) error {
	if len(res.Stderr) > 0 {
		err = errors.New(dockerSaid(res, err))
	}
	return errUnsaid{err}
}

// errUnsaid is Docker not having said whose the stack is.
type errUnsaid struct{ error }

func (e errUnsaid) Error() string {
	return "Docker could not say whose the stack is (" + e.error.Error() + ")"
}

func (e errUnsaid) Unwrap() error { return e.error }

// projectWait bounds how long a command waits for another that takes the same
// project's name, which holds it for a few questions to Docker.
const projectWait = 30 * time.Second

// ProjectLocks is the folder the locks of projects' names are in, one that
// every account of this computer has. Tests have one of their own.
var ProjectLocks = projectLocks

// lockProjectName takes the lock of the project's name name, which the folders
// that have it share, whoever's they are, and answers what lets it go.
func lockProjectName(ctx context.Context, name string) (func(), error) {
	path := filepath.Join(ProjectLocks(), "cyfr-project-"+sha256Hex([]byte(name))[:16]+".lock")
	end := time.Now().Add(projectWait)
	for {
		f, err := openShared(path)
		if err != nil {
			return nil, fmt.Errorf("access: the lock of the project's name %s could not be opened, so nothing was started or changed: %w", name, err)
		}
		busy, err := lockExclusive(f)
		if err == nil && !busy {
			// One that was cleaned away meanwhile keeps nobody out.
			held, heldErr := f.Stat()
			if now, err := os.Stat(path); heldErr == nil && err == nil && os.SameFile(held, now) {
				return func() {
					unlockExclusive(f)
					f.Close()
				}, nil
			}
			unlockExclusive(f)
		}
		f.Close()
		switch {
		case err != nil:
			return nil, fmt.Errorf("access: the lock of the project's name %s could not be taken, so nothing was started or changed: %w", name, err)
		case !time.Now().Before(end):
			return nil, fmt.Errorf("another cyfr command has been asking Docker about %s for %s (it holds %s). Nothing was started or changed. Run this again once it has ended", name, projectWait, path)
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(20 * time.Millisecond):
		}
	}
}
