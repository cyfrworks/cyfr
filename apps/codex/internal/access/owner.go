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
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"
)

// labelFolder is on a project's mark, and says by its absolute path the folder
// the project is of.
const labelFolder = "run.cyfr.folder"

// markOf is the volume that marks whose the project named project is, by the turn it
// was given to a folder: the first, and each after it when the project went to
// another. The last one counts, so that one volume made is the whole of a change of
// owner, and a command that is cut off leaves the old one or the new. It holds
// nothing and no container mounts it, and it stays where the containers are gone and
// the networks too. Docker Compose is told nothing of it, nor of the label: it takes
// a changed label of a volume for another volume, and offers to make that anew
// without what it held.
func markOf(project string, turn int) string {
	if turn <= 1 {
		return project + "_cyfr-folder"
	}
	return project + "_cyfr-folder-" + strconv.Itoa(turn)
}

// markArgs are the docker arguments that mark project as the folder dir's in that
// turn. Of two that make one at once Docker keeps one, and says no more.
func markArgs(project, dir string, turn int) []string {
	return []string{"volume", "create", "--label", labelProject + "=" + project, "--label", labelFolder + "=" + dir, markOf(project, turn)}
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
// every operation that changes it passes here, and none that only looks. Docker
// marks it as the folder's (markOf), and once it says so the folder writes down what
// it took (claim). A project that is another folder's, or of which it cannot be told
// whose it is, is refused with nothing changed. Two folders that take one name at
// once are kept apart by a lock of that name.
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
	// Read again once nobody else is at the name, and right before anything is given:
	// the wait for either is long enough to save another .env in.
	if err := e.saysStill(n); err != nil {
		return err
	}
	owner, err := e.ownerOf(ctx, n)
	if err != nil {
		return err
	}
	if err := e.saysStill(n); err != nil {
		return err
	}
	place := placeOf(e.dir)
	if !owner.own {
		if err := e.mark(ctx, n.name, place, owner.turn+1); err != nil {
			return err
		}
	}
	if err := e.writeDown(n, place, write); err != nil {
		return fmt.Errorf("Docker has %s as of the CYFR in %s now, and nothing was started, but that folder's own word for it could not be written: %v. Run this again", n.name, place, err)
	}
	for _, old := range owner.old {
		// One that stays counts for nothing, and goes with the next command.
		_, _ = e.docker.Run(ctx, Call{Args: []string{"volume", "rm", old}, Deadline: probeDeadline})
	}
	e.project, e.projectErr, e.settled, e.fresh, e.taken = n.name, nil, true, false, true
	return nil
}

// writeDown has the folder, which is at place, say itself which project it has: by
// its record, and with write by .env where that states none.
func (e *Engine) writeDown(n naming, place string, write bool) error {
	if err := e.saysStill(n); err != nil {
		return err
	}
	if n.folder == "" || !e.isOwn(n.folder) {
		if err := e.writeJSON(e.path(claimFile), claim{Project: n.name, Folder: place}); err != nil {
			return err
		}
	}
	if !write || !n.env || n.stated {
		return nil
	}
	if err := e.still(); err != nil {
		return err
	}
	return EditEnvFile(e.envPath(), map[string]string{ProjectVar: n.name}, nil)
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
		// The one it looked with, where it did. No other name is nobody's.
		if e.minted == "" {
			e.minted, err = NewProject()
		}
		n.name, n.fresh = e.minted, true
	}
	return n, err
}

// saysStill refuses where the folder is no longer the one that is locked (still), or
// says another project by now than n has, which was read of it before.
func (e *Engine) saysStill(n naming) error {
	if err := e.still(); err != nil {
		return err
	}
	now, err := namingOf(e.dir)
	if err != nil {
		return err
	}
	if now.name == "" {
		now.name, now.fresh = e.minted, true
	}
	if now.name != n.name || now.fresh != n.fresh || now.stated != n.stated || now.folder != n.folder {
		return fmt.Errorf("what %s says of its project was changed while this command ran, which began with %s. Nothing was started. Run it again", e.dir, n.name)
	}
	return nil
}

// refuseUnsaid refuses the folder that says no project of its own while Docker
// holds one as of this path: by a mark, or by containers under another name than the
// folder's own. It is this folder's, which lost its record and the line in .env, or
// that of one that was here before and was moved. Of a project that has a mark, the
// last one alone says it (ownerOf). A folder that holds nothing of a
// CYFR is no such one: it is given a project of its own.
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
	var here, seen []string
	for _, m := range marks {
		if !slices.Contains(seen, m.project) && e.isOwn(m.folder) {
			here = append(here, m.project)
		}
		seen = append(seen, m.project)
	}
	for _, c := range started {
		if e.isOwn(c[0]) && c[1] != "" && c[1] != n.name && !slices.Contains(here, c[1]) && !slices.Contains(seen, c[1]) {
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

// mark has Docker mark the project named name as of this folder, which is at place,
// in that turn, and answers once Docker says that it has. Until then the project is
// whose it was.
func (e *Engine) mark(ctx context.Context, name, place string, turn int) error {
	res, err := e.docker.Run(ctx, Call{Args: markArgs(name, place, turn), Deadline: probeDeadline})
	if errors.Is(err, exec.ErrNotFound) {
		return unsaid(res, err)
	}
	why := ""
	if err != nil {
		why = " (" + dockerSaid(res, err) + ")"
	}
	// Whoever made it first has it, and a call that failed may have made it.
	marks, err := e.marks(ctx, name)
	switch {
	case err != nil:
		return fmt.Errorf("Docker did not say whether it has %s as of the CYFR in %s now%s: %v. Nothing was started. Run this again: where it has not, whose it is is asked anew", name, place, why, err)
	case len(marks) == 0 || !sameFolder(marks[0].folder, place):
		return fmt.Errorf("Docker did not take %s for the CYFR in %s%s, and has it as it was. Nothing was started or changed", name, place, why)
	}
	return nil
}

// folderMark is a mark: the project it is on, the folder it says that is of, its
// turn and its volume's name.
type folderMark struct {
	project, folder string
	turn            int
	volume          string
}

// marks are the marks Docker holds, or those of the project named project alone, the
// last turn first. A volume of any other name is none, whatever its labels.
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
		turn := 1
		if of, isLater := strings.CutPrefix(r[0], markOf(r[2], 1)+"-"); isLater {
			turn, _ = strconv.Atoi(of)
		}
		if turn > 0 && r[0] == markOf(r[2], turn) {
			marks = append(marks, folderMark{project: r[2], folder: r[1], turn: turn, volume: r[0]})
		}
	}
	slices.SortStableFunc(marks, func(a, b folderMark) int { return cmp.Compare(b.turn, a.turn) })
	return marks, nil
}

// owned is what Docker says of whose a project is: whether it is marked as this
// folder's, the turn of its mark, 0 for none, and the marks that count for nothing
// once it is this folder's.
type owned struct {
	own  bool
	turn int
	old  []string
}

// ownerOf asks Docker whose the project is that this folder says it has, n. A
// fresh one is nobody's yet.
//
// A stack is of the folder that Docker's mark names, and of one that has no mark yet
// the folder that Compose started its containers from says it. Another folder gets
// it only once that one has it no more (rivalOf), nothing of the stack runs (errRuns),
// and a person has said that it was moved here (Moved). What this folder says of
// itself gives it nothing: a copy says the same, and so does one that had it before.
//
// Only the last mark says it, where there is one: a container that was left, and the
// folder this one was when it took the project, may be of an owner before. But what
// runs is asked of all of them.
//
// Of networks and volumes that neither is beside, nothing says whose they are, and
// nobody takes them (errWhose).
//
// A person's word that was given is held to what it was given for first, whatever
// comes after (heldTo).
func (e *Engine) ownerOf(ctx context.Context, n naming) (owned, error) {
	if err := e.heldTo(n); err != nil {
		return owned{}, err
	}
	if n.fresh {
		return owned{}, nil
	}
	marks, err := e.marks(ctx, n.name)
	if err != nil {
		return owned{}, err
	}
	started, err := e.listed(ctx, append(labelFields(labelWorkingDir), ".State"), "ps", "-a", "--no-trunc", "--filter", "label="+labelProject+"="+n.name)
	if err != nil {
		return owned{}, err
	}
	var owner owned
	// from is every other folder that something says has it, each spelling for
	// itself: a folder that says no name has the one its spelling ends in.
	var from []string
	other := func(dir string) {
		if dir != "" && !e.isOwn(dir) && !slices.Contains(from, dir) {
			from = append(from, dir)
		}
	}
	if len(marks) > 0 {
		owner.turn, owner.own = marks[0].turn, e.isOwn(marks[0].folder)
		other(marks[0].folder)
		for i, m := range marks {
			if i > 0 || !owner.own {
				owner.old = append(owner.old, m.volume)
			}
		}
	}
	// runs is where what runs was started from, and elsewhere where what was not
	// started from here.
	here, runs, elsewhere := false, "", ""
	for _, c := range started {
		// By another spelling it may still be the owner's.
		if len(marks) == 0 || c[0] != "" && sameFolder(c[0], marks[0].folder) {
			other(c[0])
		}
		own := c[0] != "" && e.isOwn(c[0])
		here = here || own
		if running(c[1]) {
			runs = cmp.Or(runs, c[0], "a folder that Docker does not name")
			if !own {
				elsewhere = cmp.Or(elsewhere, c[0])
			}
		}
	}
	if owner.own {
		if elsewhere != "" {
			return owned{}, errRuns{dir: e.dir, from: elsewhere, name: n.name}
		}
		return owner, nil
	}
	if len(marks) == 0 && here {
		runs = elsewhere
	}
	held := len(from) > 0
	if len(marks) == 0 {
		other(n.folder)
	}
	// A spelling that has the name counts before one that says nothing.
	var untold error
	why := ""
	for _, dir := range from {
		has, err := rivalOf(e.dir, dir, n.name)
		if errors.As(err, new(errWhose)) {
			untold = cmp.Or(untold, err)
		} else if err != nil {
			return owned{}, err
		}
		why = cmp.Or(why, has)
	}
	switch {
	case untold != nil:
		return owned{}, untold
	case runs != "":
		return owned{}, errRuns{dir: e.dir, from: runs, name: n.name}
	case here && len(marks) == 0:
		return owner, nil
	}
	var left []string
	if !held {
		if left, err = e.left(ctx, n.name); err != nil || len(left) == 0 {
			return owner, err
		}
	}
	if len(from) == 0 {
		how := "run `docker " + strings.Join(quoted(runtime.GOOS, markArgs(n.name, placeOf(e.dir), 1)), " ") + "`"
		if !n.stated {
			how = "put the line " + ProjectVar + "=" + n.name + " into its .env and " + how
		}
		return owned{}, errWhose{dir: e.dir, what: "Docker holds " + strings.Join(left, ", ") + ", and nothing says which folder's CYFR made them", how: how}
	}
	if e.moved == nil || e.moved.From != from[0] {
		return owned{}, &Moved{Project: n.name, From: from[0], Dir: e.dir, Why: why, at: folderNow(e.dir)}
	}
	return owner, nil
}

// heldTo refuses where a person has said what was moved here (SayMoved), and the
// folder or its project, as n has it, is another by now than the one they were asked
// about.
func (e *Engine) heldTo(n naming) error {
	if e.moved == nil {
		return nil
	}
	now := folderNow(e.dir)
	switch {
	case now == nil || e.moved.at == nil || !os.SameFile(e.moved.at, now):
		return fmt.Errorf("%s is another folder by now than the one that was asked about. Nothing was started or changed. Run `cyfr up` again", e.dir)
	case n.fresh || n.name != e.moved.Project:
		return fmt.Errorf("%s has another project by now than %s, which was asked about. Nothing was started or changed. Run `cyfr up` again", e.dir, e.moved.Project)
	}
	return nil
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

// errRuns is the refusal of the folder dir while the project named name runs, from the
// folder from.
type errRuns struct{ dir, from, name string }

func (e errRuns) Error() string {
	return fmt.Sprintf("What Docker holds as %s runs, started from the CYFR in %s, and no other folder is given it while it does. Nothing was started or changed. "+
		"If that CYFR was moved to %s, stop what runs with `docker compose -p %s stop`, which works from any folder, and run `cyfr up` here. If it is only away, as on a disk that is not plugged in, bring it back", e.name, e.from, e.dir, e.name)
}

// Moved is the refusal of the folder Dir where Docker holds Project as of the CYFR
// in From, which has it no more by what Why says: whether that was moved here is a
// person's to say (Engine.SayMoved), whom cyfr up asks at a terminal.
type Moved struct {
	Project, From, Dir, Why string
	// at is the folder at Dir as it is refused: the word is for that one alone.
	at os.FileInfo
}

func (m *Moved) Error() string {
	return fmt.Sprintf("Docker already has a CYFR named %s. It belongs to the folder %s, which %s. Whether that CYFR was moved to %s is yours to say. Nothing was started or changed. "+
		"If it was, run `cyfr up` in a terminal, which asks. If it is only away, as on a disk that is not plugged in, this folder is a copy: put the line %s=%s into its .env, which makes it a CYFR of its own", m.Project, m.From, m.Why, m.Dir, ProjectVar, newName())
}

// rivalOf refuses the project named name to the folder dir while the folder other,
// which Docker or this folder's record says it is of, has it. One that says the
// project's name has it, so one of the two is a copy of the other (errCopy), and so
// may one that cannot be looked into. One that says no name at all, and whose own is
// another, may be the stack's or another CYFR that was put there: that cannot be told
// (errWhose). One that is not there, that has nothing of a CYFR in it, or that states
// another project itself has it no more, and gone says how that is seen: it may still
// be away only, as on a disk that is not plugged in.
func rivalOf(dir, other, name string) (gone string, err error) {
	info, err := os.Stat(other)
	switch {
	case errors.Is(err, fs.ErrNotExist), err == nil && !info.IsDir():
		return "is not there now", nil
	case err != nil:
		return "", errCopy{dir: dir, other: other, name: name, unread: err}
	}
	n, err := namingOf(other)
	switch {
	case err != nil:
		return "", errCopy{dir: dir, other: other, name: name, unread: err}
	case n.said && n.name != name:
		return "states another project now", nil
	case !holdsCYFR(other, n):
		return "has no CYFR in it now", nil
	case n.name != name:
		return "", errWhose{dir: dir, what: "Docker holds " + name + " as of the CYFR in " + other + ", which is still there and states no project of its own", how: "put the line " + ProjectVar + "=" + newName() + " into the .env of " + other + ", so that it is a CYFR of its own"}
	}
	return "", errCopy{dir: dir, other: other, name: name, unsaid: !n.said}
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

// folderNow is the folder at dir now, to be told from another that is there later
// (os.SameFile), nil where it does not open. It is asked of the folder opened: of a
// path, Windows would say which one it is when they are compared.
func folderNow(dir string) os.FileInfo {
	f, err := os.Open(dir)
	if err != nil {
		return nil
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil
	}
	return info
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
			return nil, errUnsaid{fmt.Errorf("its answer could not be read: %w", err)}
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
