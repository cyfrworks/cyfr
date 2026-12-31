// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
	"fmt"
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

// takenSnapshots are the whole snapshots in backups/ of the CYFR in dir, the
// newest first. One that is not whole is none: cyfr restore refuses it.
func takenSnapshots(dir string) []takenSnapshot {
	backups := filepath.Join(dir, snapshotsFolder)
	entries, _ := os.ReadDir(backups)
	var all []takenSnapshot
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		m, err := readRecord(filepath.Join(backups, entry.Name()))
		if err != nil || !m.Complete {
			continue
		}
		if _, err := time.Parse(time.RFC3339, m.TakenAt); err == nil {
			all = append(all, takenSnapshot{entry.Name(), m})
		}
	}
	slices.SortStableFunc(all, func(a, b takenSnapshot) int {
		return cmp.Or(strings.Compare(b.TakenAt, a.TakenAt), strings.Compare(b.name, a.name))
	})
	return all
}

// newestSaid is how many snapshots a sentence names.
const newestSaid = 3

// snapshotsSaid says which snapshots the CYFR in the working directory has,
// the newest few alone where all is not asked for.
func snapshotsSaid(all bool) string {
	taken := takenSnapshots(".")
	if len(taken) == 0 {
		return "There is no whole snapshot in backups/ in CYFR's folder."
	}
	said := "The snapshots in backups/, newest first:"
	if !all && len(taken) > newestSaid {
		taken = taken[:newestSaid]
		said = "The newest snapshots in backups/:"
	}
	for _, s := range taken {
		said += fmt.Sprintf("\n  %s  release %s, taken at %s", s.name, s.Version, s.taken())
	}
	return said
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
