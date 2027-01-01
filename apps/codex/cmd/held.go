// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"fmt"
	"io"

	"github.com/cyfr/codex/internal/access"
)

// Every command that changes something of CYFR's folder, or of the stack it
// holds, comes in by one way (openLocked): into the folder that is named, the
// stack's lock, and a change that an interrupted command left finished. Only then
// does it read the files it goes by, and until it lets go of the lock it writes one
// only while that is still what it read (folderFile.replace).
//
// What a command has to ask a person before it has the lock, or fetches first, it
// goes by nothing of: it comes in by the same way afterwards, and where the files it
// showed are others by then (savedSince), it changes nothing and says so.

// wayIn is what a command adds to the way in.
type wayIn struct {
	// first runs under the lock before the unfinished change is finished, and its
	// error ends the command there. back takes back what it did, where the command
	// ends before it has the folder.
	first func(stackEngine) error
	back  func()
	// owing is of a command that stops the stack itself: nothing is started that an
	// interrupted command owes a start (access.Engine.ResumeOwing).
	owing bool
}

// openLocked is the way into CYFR's folder for command: the engine that holds its
// lock, the function that lets go of it, and the receipts of what was finished,
// each said on out.
func openLocked(ctx context.Context, command string, out io.Writer) (stackEngine, func(), []access.Receipt, error) {
	return openLockedBy(ctx, command, out, wayIn{})
}

// openLockedBy is openLocked with what by adds. A copy of a snapshot that a killed
// restore left goes with it (dropLeftStages). After a hold's receipt, whose start
// starts .env's head alone whether it ran or failed, the services of the stack's own
// that start leaves stopped are named (unselectedLine).
func openLockedBy(ctx context.Context, command string, out io.Writer, by wayIn) (stackEngine, func(), []access.Receipt, error) {
	dir, err := cyfrFolder()
	if err == nil {
		// The folder may have been made, or made anew, since the command began.
		err = enter(dir)
	}
	if err != nil {
		return nil, nil, nil, err
	}
	e, err := openEngine(".")
	if err != nil {
		return nil, nil, nil, engineFailure(err)
	}
	unlock, err := e.Lock(command)
	if err != nil {
		return nil, nil, nil, engineFailure(err)
	}
	dropLeftStages()
	receipts, err := by.resume(ctx, e)
	for _, r := range receipts {
		fmt.Fprintln(out, "Recovered: "+describeReceipt(r))
		if r.Op != "hold" || r.State != "completed" {
			continue
		}
		if head, err := e.Head(); err == nil {
			u := updater{ctx: ctx, out: out, errOut: io.Discard, engine: e, head: head}
			if line := u.unselectedLine(); line != "" {
				fmt.Fprintln(out, line)
			}
		}
	}
	if err != nil {
		unlock()
		return nil, nil, nil, engineFailure(err)
	}
	return e, unlock, receipts, nil
}

func (by wayIn) resume(ctx context.Context, e stackEngine) (receipts []access.Receipt, err error) {
	if by.first != nil {
		err = by.first(e)
	}
	switch {
	case err != nil:
	case by.owing:
		receipts, err = e.ResumeOwing(ctx)
	default:
		receipts, err = e.Resume(ctx)
	}
	if err != nil && by.back != nil {
		by.back()
	}
	return receipts, err
}

// savedSince are the ones of files, as they were read, that are others by now, or do
// not read: somebody saved them since.
func savedSince(files ...folderFile) []string {
	var names []string
	for _, f := range files {
		if now, err := f.read(); err != nil || !f.same(now) {
			names = append(names, f.says())
		}
	}
	return names
}

// readCompose is docker-compose.yml of CYFR's folder as it is now, which is to be
// there.
func readCompose() (folderFile, error) {
	file, err := folderFile{name: composeName, linked: true}.read()
	if err == nil && file.gone {
		err = errors.New("there is none")
	}
	return file, err
}

// readEnv is .env of CYFR's folder as it is now, which is to be there, and its
// settings.
func readEnv() (folderFile, map[string]string, error) {
	env, err := folderFile{name: ".env", linked: true}.read()
	if err == nil && env.gone {
		err = errors.New("there is none")
	}
	if err != nil {
		return env, nil, fmt.Errorf("read .env: %w", err)
	}
	values, err := access.EnvValues(env.data)
	if err != nil {
		return env, nil, fmt.Errorf("read .env: %w", engineFailure(err))
	}
	return env, values, nil
}

// edit changes the settings of the dotenv file f through the engine's editor
// (access.EditEnv), which keeps every other line, while the file is still what f
// was read as.
func (f folderFile) edit(set map[string]string, removed []string) error {
	next := f
	var err error
	if next.data, err = access.EditEnv(f.data, set, removed); err != nil {
		return fmt.Errorf("write %s: %w", f.says(), engineFailure(err))
	}
	if _, err = next.replace(f); err != nil {
		return fmt.Errorf("write %s: %w", f.says(), err)
	}
	return nil
}
