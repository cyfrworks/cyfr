// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/cyfr/codex/internal/access"
)

// rootsPart is the snapshot's copy of the file of certificates .env names
// (access.RootsVar), without which CYFR does not start: a CYFR whose .env names
// none has no such part.
const rootsPart = "certificate-roots"

// rootsFile is the file of certificates that the .env values of the CYFR in the
// working directory name, "" for none.
func rootsFile(values map[string]string) string { return access.RootsFile(".", values) }

// rootsHere is where in CYFR's folder, the working directory, the snapshot's
// file of certificates lies, by its path there: "" where it holds none, or its
// .env names one outside of the folder (rootsOutside).
func (s *snapshotFiles) rootsHere() string { return folderPath(s.roots) }

// rootsOutside is where the snapshot's .env names its file of certificates
// outside of CYFR's folder, where a restore writes nothing: "" for one in it,
// or none.
func (s *snapshotFiles) rootsOutside() string {
	if s.roots == "" || s.rootsHere() != "" {
		return ""
	}
	return s.roots
}

// folderPath is the path name in the working directory that name is, "" for one
// that is not in it.
func folderPath(name string) string {
	if name == "" {
		return ""
	}
	if !filepath.IsAbs(name) {
		if name = filepath.Clean(name); filepath.IsLocal(name) {
			return name
		}
		return ""
	}
	folder, err := os.Getwd()
	if err != nil {
		return ""
	}
	if rel, err := filepath.Rel(folder, name); err == nil && filepath.IsLocal(rel) {
		return rel
	}
	return ""
}

// readRoots copies the file of certificates into the new snapshot directory
// dir, and answers whether there is one.
func readRoots(dir string) (bool, error) {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return false, err
	}
	name := rootsFile(values)
	if name == "" {
		return false, nil
	}
	if err := copyFile(name, filepath.Join(dir, rootsPart)); err != nil {
		return false, fmt.Errorf("the certificates %s names could not be copied (%w)", access.RootsVar, err)
	}
	return true, nil
}

// refuseMissingRoots refuses, before anything stops, a snapshot whose file of
// certificates could not be where its .env names it: one outside of CYFR's
// folder that is not there, since a restore writes nothing outside, or one in
// it that this account may not write.
func refuseMissingRoots(snap *snapshotFiles) error {
	if outside := snap.rootsOutside(); outside != "" {
		if _, err := os.Stat(outside); err != nil {
			return fmt.Errorf("%s cannot be restored yet: its .env names the certificates in %s (%s), outside CYFR's folder, and they do not read there (%v). Nothing was changed. Put the snapshot's copy there first:\n  %s", snap.dir, outside, access.RootsVar, err, shellQuote([]string{"cp", snap.path(rootsPart), outside}))
		}
		return nil
	}
	if here := snap.rootsHere(); here != "" {
		if err := firstUnwritable([]string{filepath.Dir(here)}); err != nil {
			return fmt.Errorf("cyfr restore cannot put the certificates back: this account may not write %s; nothing was changed", filepath.Dir(here))
		}
	}
	return nil
}

// putMissingRoots puts the snapshot's file of certificates in its place where
// CYFR's own .env names the very file and it is gone: nothing of the stack is
// asked, so not even stopped, while .env names a file that is not there.
func putMissingRoots(snap *snapshotFiles, out io.Writer) error {
	here := snap.rootsHere()
	values, err := access.ReadEnvValues(".env")
	if here == "" || err != nil || folderPath(rootsFile(values)) != here {
		return nil
	}
	if _, err := os.Lstat(here); !errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err := putRoots(snap); err != nil {
		return fmt.Errorf("%v; nothing else was changed", err)
	}
	fmt.Fprintf(out, "Put %s back, the certificates %s names, which were not there.\n", here, access.RootsVar)
	return nil
}

// putRoots puts the snapshot's file of certificates where its .env names it in
// CYFR's folder.
func putRoots(snap *snapshotFiles) error {
	here := snap.rootsHere()
	if here == "" {
		return nil
	}
	data, err := os.ReadFile(snap.path(rootsPart))
	if err != nil {
		return err
	}
	if err := putProjectFile(here, data, 0o644); err != nil {
		return fmt.Errorf("put %s in place: %w", here, err)
	}
	return nil
}
