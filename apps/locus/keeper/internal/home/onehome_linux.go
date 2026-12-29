// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
)

// moveEntry is os.Rename, or a test's that is cut off.
var moveEntry = os.Rename

// GiveOneHome gives the one home of a root whatever stands in the root itself,
// and answers how much that was. A Locus that runs for one home alone may have
// that home's disks, their records and its packs in the root: the root is then
// the home's own folder, one level up, and its records name its people as the
// home knows them, as those of a folder do. homes are the homes known here: with
// one, whose it all is is no question, and with any other number it is refused.
// Each entry is renamed as its owner, by whose leave alone a folder changes its
// parent, and over nothing. The records go last, once all else is on the disk: a
// keeper killed at any point finishes at its next start.
func (k Kept) GiveOneHome(homes []string) (int, error) {
	entries, err := os.ReadDir(k.Root)
	if err != nil {
		return 0, err
	}
	var theirs []string
	for _, e := range entries {
		if name := e.Name(); name == PacksDir || personPattern.MatchString(strings.TrimSuffix(name, ImageSuffix)) {
			theirs = append(theirs, name)
		}
	}
	theirs = append(theirs, DisksDir)
	theirs = slices.DeleteFunc(theirs, func(name string) bool {
		path := filepath.Join(k.Root, name)
		if name == PacksDir || name == DisksDir {
			// One that holds nothing is nobody's.
			_ = syscall.Rmdir(path)
		}
		_, err := os.Lstat(path)
		return errors.Is(err, fs.ErrNotExist)
	})
	if len(theirs) == 0 {
		return 0, nil
	}
	if len(homes) != 1 {
		return 0, fmt.Errorf("%s itself holds what one home keeps, %s among it, and %d homes are known here, so nobody can say whose it is: start once with only that home's file there",
			k.Root, theirs[0], len(homes))
	}
	if err := k.MakeFolder(homes[0]); err != nil {
		return 0, err
	}
	to := k.Of(homes[0]).Root
	for _, name := range theirs {
		if name == DisksDir {
			if err := errors.Join(syncDir(to), syncDir(k.Root)); err != nil {
				return 0, err
			}
		}
		from, at := filepath.Join(k.Root, name), filepath.Join(to, name)
		info, err := os.Lstat(from)
		if err != nil {
			return 0, err
		}
		if _, err := os.Lstat(at); !errors.Is(err, fs.ErrNotExist) {
			return 0, fmt.Errorf("%s stands already, or cannot be looked at (%v), and %s goes over nothing", at, err, from)
		}
		of := info.Sys().(*syscall.Stat_t)
		if err := AsFileIDs(int(of.Uid), int(of.Gid), func() error { return moveEntry(from, at) }); err != nil {
			return 0, err
		}
	}
	return len(theirs), errors.Join(syncDir(to), syncDir(k.Root))
}
