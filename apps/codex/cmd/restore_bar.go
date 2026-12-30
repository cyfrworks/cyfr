// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"io/fs"
	"path/filepath"

	"github.com/cyfr/codex/internal/access"
)

// The bar on starting stands from before a restore changes anything until it is
// declared, in a record of the restore's own (access.RestoreRecord). Nobody edits
// that file, so whoever saves .env meanwhile takes no bar away. 'cyfr up', backup
// and update ask it, and docker-compose.yml gives it to cyfrd. The compose file of
// a release before the record gives cyfrd the setting from .env instead: under a
// snapshot of one it stands there as well, for as long.

// errUnreadBar is the refusal under a record that is there and says no snapshot.
var errUnreadBar = fmt.Errorf("A cyfr restore was cut short, and its record, %s, does not say of which snapshot, so nothing starts and nothing else is put back. Nothing was changed. Have this account read that file, with the one line %s=<the snapshot's folder> in it, and run cyfr restore of that snapshot again", access.RestoreRecord, restoreBarrier)

// standingBar is the snapshot whose restore bars the CYFR of the .env at env from
// starting, and the file that says so, "" for no bar. A record that is there and
// does not read bars too, with no snapshot.
func standingBar(env string) (snapshot, in string) {
	values, err := access.ReadEnvValues(filepath.Join(filepath.Dir(env), filepath.FromSlash(access.RestoreRecord)))
	if !errors.Is(err, fs.ErrNotExist) {
		return values[restoreBarrier], access.RestoreRecord
	}
	if values, err := access.ReadEnvValues(env); err == nil && values[restoreBarrier] != "" {
		return values[restoreBarrier], ".env"
	}
	return "", ""
}

// restoreBarred is standingBar's snapshot, and whether there is a bar.
func restoreBarred(env string) (string, bool) {
	snapshot, in := standingBar(env)
	return snapshot, in != ""
}

// withBarrier answers the dotenv text env with restoreBarrier set to the
// snapshot through the engine's editor (access.EditEnv): its one
// assignment, every other taken out, so no other line can set it empty,
// and every other line, a quoted value's included, kept byte for byte. A
// text the editor cannot change so is refused.
func withBarrier(env []byte, snapshot string) ([]byte, error) {
	out, err := access.EditEnv(env, map[string]string{restoreBarrier: snapshot}, nil)
	return out, engineFailure(err)
}

// bar has the restore's record say its snapshot, durably, and once parts of it may
// be in place, .env too where the compose file asks that: as it stands, whoever
// saved it.
func (r *restorer) bar() error {
	text, err := withBarrier(nil, r.snap.dir)
	if err != nil {
		return err
	}
	if _, err := (folderFile{name: filepath.FromSlash(access.RestoreRecord), data: text, mode: 0600}).put(); err != nil || !r.asksEnv {
		return err
	}
	env, err := folderFile{name: ".env", linked: true}.read()
	if err == nil {
		env.data, err = withBarrier(env.data, r.snap.dir)
	}
	if err == nil {
		_, err = env.put()
	}
	return err
}

// barSaid is what is so of the start as a restore ends without being declared: its
// bar is seen to first.
func (r *restorer) barSaid() string {
	if err := r.bar(); err != nil {
		return fmt.Sprintf("it could not be barred from starting (%v), so do not start it", r.redactor().Text(err.Error()))
	}
	return "it stays barred from starting"
}

// barFrom is where a person who declares the restore by hand takes the bar away.
func (r *restorer) barFrom() string {
	from := "remove " + access.RestoreRecord
	if r.asksEnv {
		from += " and take the " + restoreBarrier + " line out of .env"
	}
	return from
}

// askEnv has .env say the bar as well, for the snapshot's compose file.
func (r *restorer) askEnv() error {
	env := r.held[".env"]
	text, err := withBarrier(env.data, r.snap.dir)
	if err == nil {
		env.data = text
		err = r.change(env)
	}
	r.asksEnv = err == nil
	return err
}

// lowerBarrier takes the bar away once the restore is declared: out of .env, which
// is the snapshot's again, or stays as somebody saved it but for that line, and
// then the record.
func (r *restorer) lowerBarrier() error {
	env, err := folderFile{name: ".env", linked: true}.read()
	if err != nil {
		return err
	}
	if values, err := access.EnvValues(env.data); err != nil {
		return engineFailure(err)
	} else if values[restoreBarrier] != "" {
		now := env
		if r.held[".env"].is(now) {
			env.data, err = r.restoredEnv()
		} else if env.data, err = access.EditEnv(now.data, nil, []string{restoreBarrier}); err != nil {
			err = engineFailure(err)
		}
		if err == nil {
			_, err = env.replace(now)
		}
		if err != nil {
			return err
		}
	}
	return liftRecord()
}

// liftRecord removes the restore's record.
func liftRecord() error {
	_, err := folderFile{name: filepath.FromSlash(access.RestoreRecord), gone: true}.put()
	return err
}
