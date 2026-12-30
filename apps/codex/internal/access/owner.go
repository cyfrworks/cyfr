// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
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

// takeProject settles, under the folder's lock and before anything else asks
// Docker of the stack, which project the folder's is, and that it is this
// folder's: every command that touches the stack passes here. A .env that
// states no name is given the one the stack has had. A folder with no .env has
// the project that is marked as its own, and otherwise a new name, which
// nothing in Docker has and nothing is marked with yet.
//
// A project that belongs to another folder, which is there and has the same
// name, is refused with nothing changed: this one is a copy (ownerOf). Two
// folders that take one name at once are kept apart by a lock of that name.
func (e *Engine) takeProject(ctx context.Context) (err error) {
	defer func() {
		if errors.As(err, new(errUnsaid)) {
			err = fmt.Errorf("%w. Nothing was started or changed", err)
		}
	}()
	n, err := namingOf(e.dir)
	if err != nil {
		return err
	}
	name := n.name
	if !n.env {
		if name, err = e.marked(ctx); err != nil {
			return err
		}
		if name == "" {
			e.project, err = NewProject()
			return err
		}
	}
	if name == "" {
		if name, err = NewProject(); err != nil {
			return err
		}
	}
	release, err := lockProjectName(ctx, name)
	if err != nil {
		return err
	}
	defer release()
	if err := e.markOwn(ctx, name); err != nil {
		return err
	}
	if n.env && !n.stated {
		if err := EditEnvFile(e.envPath(), map[string]string{ProjectVar: name}, nil); err != nil {
			return fmt.Errorf("access: %s could not be written to .env, so nothing was started or changed: %w", ProjectVar, err)
		}
	}
	e.project = name
	return nil
}

// markOwn leaves the project named name marked as this folder's, once nothing
// says that it is another's.
func (e *Engine) markOwn(ctx context.Context, name string) error {
	owner, err := e.ownerOf(ctx, name)
	if err != nil || owner.own {
		return err
	}
	if owner.mark {
		// The mark of a folder that is gone, or has another name by now.
		if res, err := e.docker.Run(ctx, Call{Args: []string{"volume", "rm", markOf(name)}, Deadline: probeDeadline}); err != nil {
			return unsaid(res, err)
		}
	}
	if res, err := e.docker.Run(ctx, Call{Args: markArgs(name, e.realDir()), Deadline: probeDeadline}); err != nil {
		return unsaid(res, err)
	}
	// Whoever made it first has it.
	if owner, err = e.ownerOf(ctx, name); err == nil && !owner.own {
		err = fmt.Errorf("Docker did not keep the volume %s, which says whose folder the stack is of. Nothing was started or changed", markOf(name))
	}
	return err
}

// owned is what Docker says of whose a project is: marked as this folder's, or
// marked at all, as another's that has no claim on it any more.
type owned struct{ own, mark bool }

// ownerOf asks Docker whose the project named name is, and refuses it where it
// is another folder's (rivalOf). The mark says it; of a stack that no mark is on
// yet, or whose mark is of a folder with no claim any more, its containers do,
// by the folder Compose started them from.
func (e *Engine) ownerOf(ctx context.Context, name string) (owned, error) {
	marks, err := e.labels(ctx, []string{labelFolder}, "volume", "ls", "--filter", "label="+labelProject+"="+name, "--filter", "label="+labelFolder)
	if err != nil {
		return owned{}, err
	}
	var from []string
	for _, m := range marks {
		if e.isOwn(m[0]) {
			return owned{own: true, mark: true}, nil
		}
		from = append(from, m[0])
	}
	started, err := e.labels(ctx, []string{labelWorkingDir}, "ps", "-a", "--no-trunc", "--filter", "label="+labelProject+"="+name)
	if err != nil {
		return owned{}, err
	}
	for _, c := range started {
		if c[0] != "" && !e.isOwn(c[0]) && !slices.Contains(from, c[0]) {
			from = append(from, c[0])
		}
	}
	for _, dir := range from {
		if err := rivalOf(e.dir, dir, name); err != nil {
			return owned{}, err
		}
	}
	return owned{mark: len(marks) > 0}, nil
}

// rivalOf refuses the project named name to the folder dir where the folder
// other, which Docker says it is of, has the name too: one of the two is a copy
// of the other. A folder that is not there was moved or removed, and one whose
// .env states another name is another's by now. One that cannot be looked into
// may have it.
func rivalOf(dir, other, name string) error {
	info, err := os.Stat(other)
	switch {
	case errors.Is(err, fs.ErrNotExist), err == nil && !info.IsDir():
		return nil
	case err != nil:
		return errCopy{dir: dir, other: other, name: name, unread: err}
	}
	n, err := namingOf(other)
	switch {
	case err != nil:
		return errCopy{dir: dir, other: other, name: name, unread: err}
	case n.stated && n.name != name, !n.stated && !HasComposeFile(other):
		return nil
	}
	return errCopy{dir: dir, other: other, name: name}
}

// errCopy is the refusal of the folder dir whose project's name, name, the
// folder other has as well, or may have, being one that does not read for
// unread.
type errCopy struct {
	dir, other, name string
	unread           error
}

func (e errCopy) Error() string {
	same := "has the same name for Docker, " + e.name
	if e.unread != nil {
		same = "may still have it (" + e.unread.Error() + ")"
	}
	own, err := NewProject()
	if err != nil {
		own = "<a new name>"
	}
	return fmt.Sprintf("What Docker holds as %s is of the CYFR in %s, and that folder %s, so one of the two is a copy of the other. Nothing was started or changed. "+
		"To act on that CYFR, set CYFR_FOLDER to %s. To make this folder, %s, a CYFR of its own, put the line %s=%s into its .env: it then has nothing of what Docker holds of the other",
		e.name, e.other, same, e.other, e.dir, ProjectVar, own)
}

// marked is the one project that Docker says is of this folder, which has no
// .env to say it: by its mark, or by the containers of a stack that no mark is
// on yet. "" for none.
func (e *Engine) marked(ctx context.Context) (string, error) {
	var mine []string
	add := func(rows [][]string) {
		for _, row := range rows {
			if row[1] != "" && e.isOwn(row[0]) && !slices.Contains(mine, row[1]) {
				mine = append(mine, row[1])
			}
		}
	}
	marks, err := e.labels(ctx, []string{labelFolder, labelProject}, "volume", "ls", "--filter", "label="+labelFolder)
	if err != nil {
		return "", err
	}
	if add(marks); len(mine) == 0 {
		started, err := e.labels(ctx, []string{labelWorkingDir, labelProject}, "ps", "-a", "--no-trunc", "--filter", "label="+labelService+"="+CyfrService)
		if err != nil {
			return "", err
		}
		add(started)
	}
	slices.Sort(mine)
	if len(mine) > 1 {
		return "", fmt.Errorf("%s has no .env, and Docker holds %s as of this folder, so which of them is its CYFR cannot be told. Nothing was started or changed. Put the line %s=<one of them> into a .env there", e.dir, strings.Join(mine, " and "), ProjectVar)
	}
	return strings.Join(mine, ""), nil
}

// isOwn is whether path, as Docker holds it, is this folder, by whatever link
// either is reached.
func (e *Engine) isOwn(path string) bool {
	if path == e.dir {
		return true
	}
	a, err := os.Stat(path)
	if err != nil {
		return false
	}
	b, err := os.Stat(e.dir)
	return err == nil && os.SameFile(a, b)
}

// realDir is the folder's path with its links resolved, by which it is marked.
func (e *Engine) realDir() string {
	if real, err := filepath.EvalSymlinks(e.dir); err == nil {
		return real
	}
	return e.dir
}

// labelsFormat has a docker listing write the labels names of each thing it
// lists, as a JSON list a line, so that no path is read as two.
func labelsFormat(names []string) string {
	var each []string
	for _, name := range names {
		each = append(each, `{{json (.Label "`+name+`")}}`)
	}
	return "[" + strings.Join(each, ",") + "]"
}

// labels are the labels names of each thing that the docker listing args lists,
// in that order.
func (e *Engine) labels(ctx context.Context, names []string, args ...string) ([][]string, error) {
	res, err := e.docker.Run(ctx, Call{Args: append(args, "--format", labelsFormat(names)), Deadline: probeDeadline})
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
		if len(row) != len(names) {
			return nil, errUnsaid{fmt.Errorf("its answer has %d labels of a thing where %d were asked", len(row), len(names))}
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
