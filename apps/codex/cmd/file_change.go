// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
)

// A restore and an update change files of CYFR's folder that a person may save into
// at any moment, while they work too. So they change one by replace alone: only
// while it is what it was when they looked, and noting what was there and what they
// made. Going back undoes those changes and nothing else, by replace again, each
// while the file is still what was made. Whatever else is there is the person's.

// fileChange is a change that was made of a file, or that may have been (unclear):
// what was there before it, and the file it put there or that there is none.
type fileChange struct{ before, left folderFile }

// looking is called with the file's name right before replace looks at it a last
// time. Tests change it, to save it then.
var looking = func(name string) {}

// errAnother is of a file that is not what it is expected to be.
var errAnother = errors.New("was changed a moment ago by someone else, and stays as it is")

// another is the refusal of such a file.
func (f folderFile) another() error { return fmt.Errorf("%s %w", f.says(), errAnother) }

// A write that failed has come to one of three: the file is as it was, which every
// other error of replace says; it is what it was to be, and the disk did not confirm
// that it keeps that, after which a loss of power may bring the former one back
// (unkept); or neither can be told, since the file does not read (unclear).
type (
	unkept struct {
		of  string
		why error
	}
	unclear struct {
		of           string
		why, unreads error
	}
)

func (u unkept) Error() string {
	return fmt.Sprintf("%s was changed, but the disk did not confirm that it keeps the change: %v", u.of, u.why)
}
func (u unkept) Unwrap() error { return u.why }

func (u unclear) Error() string {
	return fmt.Sprintf("cyfr cannot tell whether %s was changed (%v), because it could not be read: %v", u.of, u.why, u.unreads)
}
func (u unclear) Unwrap() error { return u.why }

// isThere is whether a write that answered err has made the file what it was to be.
func isThere(err error) bool { return err == nil || errors.As(err, new(unkept)) }

// replace makes the file what f is, durably, where it is still held, by its bytes
// and its permissions, and answers the change: nil where none was made, since the
// file is so already or an error came first. One that was made, and that the disk did
// not confirm, is answered with that (unkept), and so is one that cannot be told from
// none (unclear): who goes back has to see to it too. A system may fail the very step
// that gives the file its name after it has done it, so what an error came to is read
// from the file that is there.
//
// Its own file is whole and on the disk before it looks a last time (lay), and it
// takes nobody's place where held is none. Between that look and the rename or the
// removal is an instant in which no system says that somebody saves: what is saved
// in it is lost. What it left is the file it prepared, never what is read there
// afterwards, which may be somebody's already.
func (f folderFile) replace(held folderFile) (*fileChange, error) {
	now, err := f.read()
	if err != nil || f.is(now) {
		return nil, err
	}
	if !held.same(now) {
		return nil, f.another()
	}
	change := &fileChange{before: now, left: f}
	if f.gone {
		err = f.remove(held)
	} else {
		change.left, err = f.lay(held)
	}
	if err != nil && !errors.Is(err, errAnother) {
		there, unreads := f.read()
		switch {
		case unreads != nil:
			return change, unclear{f.says(), err, unreads}
		case change.left.is(there), change.left.same(there) && !change.left.same(now):
			err = nil
		case !held.same(there):
			err = f.another()
		}
	}
	if err != nil {
		return nil, err
	}
	if err := f.sync(); err != nil {
		return change, unkept{f.says(), err}
	}
	return change, nil
}

// undo puts back what was there before the change, and answers whether that is
// there: not where the file is no longer what the change left, which stays. Of a
// change that could not be told it settles which it was, or fails where the file
// still does not read.
func (c *fileChange) undo() (bool, error) {
	_, err := c.before.replace(c.left)
	if errors.Is(err, errAnother) {
		return false, nil
	}
	return err == nil, err
}

// change makes f of a file of CYFR's folder and notes it.
func (r *restorer) change(f folderFile) error { return r.note(f.replace(r.held[f.name])) }

// note adds the change to those a refusal undoes.
func (r *restorer) note(change *fileChange, err error) error {
	if change != nil {
		r.changes = append(r.changes, change)
		r.held[change.before.name] = change.left
	}
	return err
}

// undoChanges undoes the changes the restore has made, the last first, and answers
// the files that somebody changed since.
func (r *restorer) undoChanges() (theirs []string, err error) {
	for _, change := range slices.Backward(r.changes) {
		undone, failed := change.undo()
		if change.before.plain {
			failed = r.snap.rootsQuiet(failed)
		}
		switch {
		case failed != nil:
			err = errors.Join(err, failed)
		case !undone && !slices.Contains(theirs, change.before.says()):
			theirs = append(theirs, change.before.says())
		}
	}
	if head, headErr := r.engine.Head(); headErr == nil {
		r.head = head
	}
	return theirs, err
}

// theirs are the files of CYFR's folder that are not as the restore last looked or
// left them: somebody saved them since.
func (r *restorer) theirs() []string {
	var held []folderFile
	for _, name := range slices.Sorted(maps.Keys(r.held)) {
		held = append(held, r.held[name])
	}
	return savedSince(held...)
}

// butTheirs excepts those from what is said of the folder's files.
func (r *restorer) butTheirs() string {
	theirs := r.theirs()
	if len(theirs) == 0 {
		return ""
	}
	return ", except for " + strings.Join(theirs, " and ") + ", which someone changed since and which stays so"
}

// lastLook refuses, before the first part of CYFR is replaced, where the project is
// no longer this folder's, or this computer has another CYFR by now beside a folder
// that held none, or somebody saved a file of the folder since, one the snapshot
// has not among them: the parts would come under another configuration than the one
// that was checked with them.
func (r *restorer) lastLook() error {
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	if err := r.engine.CheckOwner(ctx); err != nil {
		return engineFailure(err)
	}
	if r.headless || r.barredBy != "" {
		if err := refuseBesideAnother(ctx, r.snap); err != nil {
			return err
		}
	}
	if err := refuseBeside(r.snap); err != nil {
		return err
	}
	if theirs := r.theirs(); len(theirs) > 0 {
		return fmt.Errorf("someone saved %s during the restore", strings.Join(theirs, " and "))
	}
	return nil
}
