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
// a release before the record gives cyfrd the setting from .env instead, so while
// the record stands every .env that a restore puts in place has the line in it
// already. Under such a compose file, what somebody saves over .env without the line
// is held back by cyfr alone.

// errUnreadBar is the refusal under a record that is there and says no snapshot.
var errUnreadBar = fmt.Errorf("A cyfr restore was cut short, and its note, %s, does not say which backup it was of, so CYFR does not start and no other backup can be restored. Nothing was changed. Make that file readable for this account, with the one line %s=<the backup's folder> in it, and run cyfr restore of that backup again", access.RestoreRecord, restoreBarrier)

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

// barred is .env as env has it with the bar's line in it.
func (r *restorer) barred(env folderFile) (folderFile, error) {
	data, err := withBarrier(env.data, r.snap.dir)
	if env.gone {
		env.gone, env.mode = false, 0o600
	}
	env.data = data
	return env, err
}

// record has the restore's record say its snapshot, durably.
func (r *restorer) record() error {
	text, err := withBarrier(nil, r.snap.dir)
	if err == nil {
		_, err = folderFile{name: filepath.FromSlash(access.RestoreRecord), data: text, mode: 0o600}.put()
	}
	return err
}

// barEnv puts the bar's line into .env as the restore found it. Where an earlier
// restore's bar stood, no part of this one's way back takes the line out again:
// CYFR may be half written, and the compose file in place may ask .env alone.
func (r *restorer) barEnv() error {
	env, err := r.barred(r.held[".env"])
	if err == nil {
		err = r.change(env)
	}
	if r.barredBy != "" {
		r.changes = nil
	}
	return err
}

// barSaid is what is so of the start as a restore ends without being declared: its
// bar is seen to first, in .env as it stands, whoever saved it.
func (r *restorer) barSaid() string {
	if err := r.record(); err != nil {
		return fmt.Sprintf("it could not be blocked from starting (%v), so do not start it", r.redactor().Text(err.Error()))
	}
	now, err := folderFile{name: ".env", linked: true}.read()
	if err == nil {
		err = r.barOver(now)
	}
	if err != nil {
		return fmt.Sprintf("cyfr does not start it. The block could not be written into .env too (%v), so do not start it with docker compose", r.redactor().Text(err.Error()))
	}
	return "it stays blocked from starting"
}

// barOver puts the bar's line into .env while that is still now.
func (r *restorer) barOver(now folderFile) error {
	env, err := r.barred(now)
	if err == nil {
		_, err = env.replace(now)
	}
	return err
}

// barFrom is where a person who declares the restore by hand takes the bar away.
func barFrom() string {
	in := func(name string) string {
		if at, err := filepath.Abs(filepath.FromSlash(name)); err == nil {
			return at
		}
		return name
	}
	return "remove " + in(access.RestoreRecord) + " and remove the " + restoreBarrier + " line from " + in(".env")
}

// lowerBarrier takes the bar away once the restore is declared, or has gone back
// with nothing of CYFR's changed: out of .env, which is the snapshot's again, or
// stays as somebody saved it but for that line, and then the record.
func (r *restorer) lowerBarrier() error {
	env, err := folderFile{name: ".env", linked: true}.read()
	if err != nil {
		return err
	}
	if values, err := access.EnvValues(env.data); err != nil {
		return engineFailure(err)
	} else if values[restoreBarrier] != "" {
		now := env
		if r.held[".env"].same(now) {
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
	_, err = folderFile{name: filepath.FromSlash(access.RestoreRecord), gone: true}.put()
	return err
}
