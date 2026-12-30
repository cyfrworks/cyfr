// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
)

// A restore changes files of CYFR's folder that a person may save into at any
// moment, while it works too. So it changes one only while it is what it was when
// the restore looked, and notes each change it has made: what was there, and what
// it left. Going back undoes those and nothing else, each while the file is still
// what the change left. Whatever else is there is the person's.

// fileChange is a change that was made of a file.
type fileChange struct {
	before folderFile
	// left is the file as the change left it, nil where that could not be told.
	left *folderFile
}

// replace makes the file what f is, where it is still held, and answers the change:
// nil where none was made, since the file is so already or an error came first. One
// that was made is answered with the error that came after it.
func (f folderFile) replace(held folderFile) (*fileChange, error) {
	now, err := f.read()
	if err != nil || f.is(now) {
		return nil, err
	}
	if !held.is(now) {
		return nil, f.another()
	}
	if made, err := f.place(); !made {
		return nil, err
	}
	// Read before the disk is waited for: what somebody makes of it meanwhile, its
	// permissions too, is theirs.
	change := &fileChange{before: now}
	if left, readErr := f.read(); readErr == nil && left.gone == f.gone && bytes.Equal(left.data, f.data) {
		change.left = &left
	}
	return change, f.sync()
}

// another is the refusal of a file that somebody changed meanwhile.
func (f folderFile) another() error {
	return fmt.Errorf("%s is another than it was a moment ago, and is left as it is", f.says())
}

// undo puts back what was there before the change, and answers whether it did: not
// where the file is no longer what the change left, which stays.
func (c *fileChange) undo() (bool, error) {
	if c.left == nil {
		return false, fmt.Errorf("%s could not be checked after it was changed, and is left as it is", c.before.says())
	}
	now, err := c.before.read()
	if err != nil || !c.left.is(now) {
		return false, err
	}
	_, err = c.before.put()
	return true, err
}

// change makes f of a file of CYFR's folder and notes it.
func (r *restorer) change(f folderFile) error { return r.note(f.replace(r.held[f.name])) }

// note adds the change to those a refusal undoes.
func (r *restorer) note(change *fileChange, err error) error {
	if change != nil {
		r.changes = append(r.changes, change)
		if change.left != nil {
			r.held[change.before.name] = *change.left
		}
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
	var names []string
	for _, name := range slices.Sorted(maps.Keys(r.held)) {
		held := r.held[name]
		if now, err := held.read(); err != nil || !held.is(now) {
			names = append(names, held.says())
		}
	}
	return names
}

// butTheirs excepts those from what is said of the folder's files.
func (r *restorer) butTheirs() string {
	theirs := r.theirs()
	if len(theirs) == 0 {
		return ""
	}
	return ", but for " + strings.Join(theirs, " and ") + ", which somebody changed since and which is left so"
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
		return fmt.Errorf("somebody saved %s while the restore worked", strings.Join(theirs, " and "))
	}
	return nil
}
