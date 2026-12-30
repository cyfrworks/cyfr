// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package residue

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// Bounds on one walk.
const (
	// MaxPaths is the most entries one Find reports.
	MaxPaths = 1024
	// maxDepth is the deepest directory level a walk descends to.
	maxDepth = 64
)

// MaxVisited is the most entries a walk examines: a variable a test shortens.
var MaxVisited = 200_000

// Found is what a uid has left behind.
type Found struct {
	// Paths are the outermost entries the uid owns on the writable mounts;
	// removing each removes everything below it.
	Paths []string
	// Truncated is set when a walk stopped at one of its bounds, so entries
	// of the uid may remain beyond Paths.
	Truncated bool
	// Queues are the names of the POSIX message queues the uid owns in
	// the mqueue mount.
	Queues []string
}

// Empty reports whether nothing of the uid remains.
func (f Found) Empty() bool {
	return len(f.Paths) == 0 && !f.Truncated && len(f.Queues) == 0
}

// Find reports what uid has left under roots and in their mqueue mount. It
// reads with the calling process's permissions
// and never follows a symbolic link or leaves the mount it walks; a
// directory it cannot open is not searched, and a pooled uid cannot search
// it either; nor is another account's, or the keeper's own (Roots).
func Find(roots Roots, uid int) (Found, error) {
	return FindExcept(roots, uid, "")
}

// FindExcept is Find with the entry at except neither reported nor
// searched: a person's disk, when its uid is scrubbed, since the disk, its
// homes and its work folder are its uid's for the disk's life.
func FindExcept(roots Roots, uid int, except string) (Found, error) {
	var found Found
	w := &walker{roots: roots, uid: uid, found: &found, except: except}
	for _, dir := range roots.Dirs {
		if w.leftOut(dir) {
			continue
		}
		if err := w.root(dir); err != nil {
			return Found{}, err
		}
	}
	if roots.Queues != "" {
		queues, err := FindQueues(roots.Queues, uid)
		if err != nil {
			return Found{}, err
		}
		found.Queues = queues
	}
	return found, nil
}

// FindQueues lists the message queues in the mqueue mount dir owned by uid.
func FindQueues(dir string, uid int) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, e := range entries {
		info, err := e.Info()
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if st, ok := info.Sys().(*syscall.Stat_t); ok && int(st.Uid) == uid {
			out = append(out, e.Name())
		}
	}
	return out, nil
}

type walker struct {
	roots   Roots
	uid     int
	found   *Found
	visited int
	except  string
}

func (w *walker) root(dir string) error {
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		if unreachable(err) {
			return nil
		}
		return fmt.Errorf("open %s: %w", dir, err)
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return fmt.Errorf("stat %s: %w", dir, err)
	}
	return w.dir(fd, dir, uint64(st.Dev), 0)
}

// dir records the entries of the directory open as fd that the uid owns and
// descends into the others it can open, on the same device.
func (w *walker) dir(fd int, path string, dev uint64, depth int) error {
	names, err := readNames(fd)
	if err != nil {
		if unreachable(err) {
			return nil
		}
		return fmt.Errorf("list %s: %w", path, err)
	}
	for _, name := range names {
		if len(w.found.Paths) >= MaxPaths || w.visited >= MaxVisited {
			w.found.Truncated = true
			return nil
		}
		w.visited++
		child := filepath.Join(path, name)
		if child == w.except {
			continue
		}
		var st unix.Stat_t
		if err := unix.Fstatat(fd, name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
			if unreachable(err) {
				continue
			}
			return fmt.Errorf("stat %s: %w", child, err)
		}
		if uint64(st.Dev) != dev {
			continue
		}
		if int(st.Uid) == w.uid {
			w.found.Paths = append(w.found.Paths, child)
			continue
		}
		if uint32(st.Mode)&unix.S_IFMT != unix.S_IFDIR || w.elsewhere(child, int(st.Uid)) {
			continue
		}
		if depth+1 >= maxDepth {
			w.found.Truncated = true
			continue
		}
		cfd, err := unix.Openat(fd, name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			if unreachable(err) {
				continue
			}
			return fmt.Errorf("open %s: %w", child, err)
		}
		err = w.dir(cfd, child, dev, depth+1)
		unix.Close(cfd)
		if err != nil {
			return err
		}
	}
	return nil
}

// elsewhere is whether the folder at path, which owner owns, is one that no
// space of the uid's has any part of.
func (w *walker) elsewhere(path string, owner int) bool {
	return w.anothers(owner) || w.keepers(path)
}

// anothers is whether owner is another uid that the keeper starts spawns under.
func (w *walker) anothers(owner int) bool {
	return owner != w.uid && w.roots.Lent != nil && w.roots.Lent(owner)
}

// keepers is whether the folder at path is one that the keeper alone writes.
func (w *walker) keepers(path string) bool {
	return w.roots.Keepers != nil && w.roots.Keepers(path)
}

// leftOut is whether the mount at dir is, or is under, a folder that a walk
// leaves out: it has a walk of its own, which would go through it. Whose a
// folder above it is counts only where a walk comes by it (passes): the image's
// own folders say nothing of what is mounted in them.
func (w *walker) leftOut(dir string) bool {
	for path := dir; ; path = filepath.Dir(path) {
		if path == w.except || w.keepers(path) {
			return true
		}
		if path == filepath.Dir(path) {
			break
		}
	}
	var st unix.Stat_t
	if unix.Lstat(dir, &st) == nil && w.anothers(int(st.Uid)) {
		return true
	}
	for _, root := range w.roots.Dirs {
		if within(root, dir) && !w.passes(root, dir) {
			return true
		}
	}
	return false
}

// passes is whether the walk of the mount at root leaves out no folder on its
// way down to dir for its owner. It ends where another device begins (dir), and
// what is below that is no walk's of root's.
func (w *walker) passes(root, dir string) bool {
	var on, st unix.Stat_t
	if unix.Lstat(root, &on) != nil {
		return true
	}
	path := root
	for _, name := range strings.Split(strings.Trim(strings.TrimPrefix(dir, root), "/"), "/") {
		path = filepath.Join(path, name)
		if unix.Lstat(path, &st) != nil || st.Dev != on.Dev {
			return true
		}
		if w.anothers(int(st.Uid)) {
			return false
		}
	}
	return true
}

// readNames lists the directory open as fd, once.
func readNames(fd int) ([]string, error) {
	dir, err := openNames(fd)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	return dir.Readdirnames(-1)
}

// openNames opens the directory open as fd to be listed, once: the listing
// reads through a duplicate that shares fd's offset, and fd stays open for
// *at calls.
func openNames(fd int) (*os.File, error) {
	dup, err := unix.Dup(fd)
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(dup), "dir"), nil
}

// unreachable reports an error meaning the entry is gone or closed to the
// caller: removed while the walk ran, not searchable, replaced by a
// non-directory or a symbolic link.
func unreachable(err error) bool {
	return errors.Is(err, unix.ENOENT) || errors.Is(err, unix.EACCES) || errors.Is(err, unix.EPERM) ||
		errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.ELOOP)
}
