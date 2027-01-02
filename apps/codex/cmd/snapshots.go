// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// snapshotsFolder is where cyfr takes its snapshots, in CYFR's folder.
const snapshotsFolder = "backups"

// takenSnapshot is a whole snapshot in backups/, by its folder's name.
type takenSnapshot struct {
	name string
	snapshotManifest
}

// whole is why the record m is not that of a whole snapshot, nil where it is.
func (m snapshotManifest) whole() error {
	switch _, err := time.Parse(time.RFC3339, m.TakenAt); {
	case !m.Complete:
		return errors.New("snapshot.json does not say that the backup is complete")
	case m.Version == "":
		return errors.New("snapshot.json names no release")
	case err != nil:
		return fmt.Errorf("snapshot.json's taken_at, %q, is not a time", m.TakenAt)
	}
	return nil
}

// takenSnapshots are the whole snapshots in backups/ of the CYFR in dir, the
// newest first. One that is not whole is none: cyfr restore refuses it. unread says
// what is there and does not read, which may be a whole one: each with such a
// record, or backups/ itself; "" where all of it does.
func takenSnapshots(dir string) (all []takenSnapshot, unread string) {
	backups := filepath.Join(dir, snapshotsFolder)
	entries, err := os.ReadDir(backups)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, fmt.Sprintf("cyfr cannot tell which backups there are: backups/ in CYFR's folder could not be read (%v).", err)
	}
	var shut []string
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		switch m, err := readRecord(filepath.Join(backups, entry.Name())); {
		case err == nil && m.whole() == nil:
			all = append(all, takenSnapshot{entry.Name(), m})
		case err != nil && !errors.Is(err, fs.ErrNotExist) && !errors.As(err, new(notARecord)):
			shut = append(shut, entry.Name())
		}
	}
	slices.SortStableFunc(all, func(a, b takenSnapshot) int {
		return cmp.Or(strings.Compare(b.TakenAt, a.TakenAt), strings.Compare(b.name, a.name))
	})
	if len(shut) > 0 {
		unread = "cyfr could not read snapshot.json of " + joinNames(shut) + " in backups/, so it cannot tell whether " + plural(shut, "that is a complete backup", "those are complete backups") + "."
	}
	return all, unread
}

// newestSaid is how many snapshots a sentence names.
const newestSaid = 3

// snapshotsSaid says which snapshots the CYFR in the working directory has,
// the newest few alone where all is not asked for.
func snapshotsSaid(all bool) string {
	taken, unread := takenSnapshots(".")
	switch {
	case len(taken) == 0 && unread != "":
		return unread
	case len(taken) == 0:
		return "There is no complete backup in backups/ in CYFR's folder."
	}
	said := "The backups in backups/, newest first:"
	if !all && len(taken) > newestSaid {
		taken = taken[:newestSaid]
		said = "The newest backups in backups/:"
	}
	for _, s := range taken {
		said += fmt.Sprintf("\n  %s  release %s, made %s", s.name, s.Version, s.taken())
	}
	if unread != "" {
		said += "\n" + unread
	}
	return said
}

// snapshotsToName is what cyfr restore answers where no snapshot is named: each
// that the CYFR in the working directory has and how one is restored, or, with
// none, how one is made and how one that is elsewhere is named.
func snapshotsToName() string {
	said := snapshotsSaid(true)
	if taken, unread := takenSnapshots("."); len(taken) == 0 && unread != "" {
		return said
	} else if len(taken) > 0 {
		return said + "\nTo restore one, run cyfr restore with its name, such as:\n  " + restoreCommand(taken[0].name)
	}
	return said + " 'cyfr backup' makes one. To restore one that is elsewhere, run cyfr restore with its path."
}

// snapshotNamed is the snapshot p names: p, or, where p is a name alone and
// nothing here is called so, the one of that name in backups/ of CYFR's
// folder.
func snapshotNamed(p string) string {
	if p == "" || strings.ContainsAny(p, `/\`) || fileExists(p) {
		return p
	}
	dir, err := cyfrFolder()
	if err != nil {
		return p
	}
	if named := filepath.Join(dir, snapshotsFolder, p); fileExists(named) {
		return named
	}
	return p
}
