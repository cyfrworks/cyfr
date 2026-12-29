// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package residue

import (
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// RemovePath removes path and everything below it, with the calling
// process's permissions, which are the uid's own. The parent directory is
// reached one component at a time without following a symbolic link, the
// entry must be owned by uid, and each directory is made readable,
// writable and searchable by its owner before it is emptied. What is mounted
// there is no part of it: neither path nor a directory below it that is a mount
// or on another device is touched, and it is an entry that cannot be removed. An
// entry that
// cannot be removed does not keep the others: they go, and the error names
// the first that could not. A path that no longer exists is already removed.
func RemovePath(path string, uid int) error {
	if !cleanAbs(path) {
		return fmt.Errorf("%q is not a clean absolute path", path)
	}
	parent, err := openDir(filepath.Dir(path))
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil
		}
		return fmt.Errorf("%s: %w", filepath.Dir(path), err)
	}
	defer unix.Close(parent)
	return removeIn(parent, path, uid)
}

// RemoveIn is RemovePath of the entry name of the open directory in, whatever
// stands at in's path by now.
func RemoveIn(in *os.File, name string, uid int) error {
	path := filepath.Join(in.Name(), name)
	if !cleanAbs(path) || filepath.Base(path) != name {
		return fmt.Errorf("%q is not an entry of %s", name, in.Name())
	}
	return removeIn(int(in.Fd()), path, uid)
}

func removeIn(parent int, path string, uid int) error {
	name := filepath.Base(path)
	var st unix.Stat_t
	if err := unix.Fstatat(parent, name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil
		}
		return fmt.Errorf("%s: %w", path, err)
	}
	if int(st.Uid) != uid {
		return fmt.Errorf("%s is owned by uid %d, not %d", path, st.Uid, uid)
	}
	var above unix.Stat_t
	if err := unix.Fstat(parent, &above); err != nil {
		return fmt.Errorf("%s: %w", filepath.Dir(path), err)
	}
	r := removal{mark: ".moved-" + rand.Text() + "-", dev: uint64(above.Dev)}
	var err error
	if r.mount, err = MountOf(parent, ""); err != nil && !errors.Is(err, errNoMount) {
		return fmt.Errorf("%s: %w", filepath.Dir(path), err)
	}
	if r.mounted(parent, name, &st) {
		return fmt.Errorf("remove %q: %w", path, errMounted)
	}
	if first := r.entry(parent, name, uint32(st.Mode)&unix.S_IFMT == unix.S_IFDIR, 0); first != nil {
		return fmt.Errorf("%s %q: %w", first.Op, filepath.Join(filepath.Dir(path), first.Path), first.Err)
	}
	return nil
}

// RemoveQueues unlinks the named message queues from the mqueue mount dir.
func RemoveQueues(dir string, names []string) error {
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("%s: %w", dir, err)
	}
	defer unix.Close(fd)
	var errs []error
	for _, name := range names {
		if err := unix.Unlinkat(fd, name, 0); err != nil && !errors.Is(err, unix.ENOENT) {
			errs = append(errs, fmt.Errorf("queue %s: %w", name, err))
		}
	}
	return errors.Join(errs...)
}

// openDir opens a directory for use as the base of *at calls, walking from
// "/" without following a symbolic link in any component.
func openDir(path string) (int, error) {
	fd, err := unix.Open("/", dirFlags, 0)
	if err != nil {
		return -1, err
	}
	for _, component := range strings.Split(strings.TrimPrefix(path, "/"), "/") {
		if component == "" {
			continue
		}
		next, err := unix.Openat(fd, component, dirFlags, 0)
		unix.Close(fd)
		if err != nil {
			return -1, err
		}
		fd = next
	}
	return fd, nil
}

// levels is how many directories deep below its path a removal goes. A name
// has 255 bytes at most, so no path it asks for comes near the 8192 bytes
// past which AppArmor refuses one, however deep what it removes is.
const levels = 16

// namesAtOnce is how many of a directory's names a removal holds.
const namesAtOnce = 1024

// errMounted is a directory that is a mount, or on another device than what is
// removed.
var errMounted = errors.New("something is mounted there")

// removal is that of one directory. A directory deeper in it than levels is
// moved up into it, named by mark and its number, and removed from there.
type removal struct {
	// dev and mount are the device and the mount what is removed is on, mount 0
	// where the kernel does not say.
	dev   uint64
	mount uint64
	top   int
	mark  string
	moved int
}

// mounted reports whether the entry name of the directory open as dirfd, of st,
// is a directory of another mount. A file is unlinked by its name alone, which
// the kernel refuses for one that is mounted.
func (r *removal) mounted(dirfd int, name string, st *unix.Stat_t) bool {
	return uint32(st.Mode)&unix.S_IFMT == unix.S_IFDIR && (uint64(st.Dev) != r.dev || r.elsewhere(dirfd, name))
}

// elsewhere reports whether the file name of the directory open as dirfd, or
// dirfd itself for "", is not known to be on the removal's mount.
func (r *removal) elsewhere(dirfd int, name string) bool {
	if r.mount == 0 {
		return false
	}
	on, err := MountOf(dirfd, name)
	return err != nil && !errors.Is(err, unix.ENOENT) || err == nil && on != r.mount
}

// entry removes the entry name of the directory open as dirfd, level
// directories below the removal's path.
func (r *removal) entry(dirfd int, name string, isDir bool, level int) *fs.PathError {
	failed := func(err error) *fs.PathError {
		if err == nil || errors.Is(err, unix.ENOENT) {
			return nil
		}
		return &fs.PathError{Op: "remove", Path: name, Err: err}
	}
	if !isDir {
		// unlink refuses a directory: EISDIR on Linux, EPERM elsewhere. The
		// entry was replaced by one after it was examined.
		err := unix.Unlinkat(dirfd, name, 0)
		if !errors.Is(err, unix.EISDIR) && !errors.Is(err, unix.EPERM) {
			return failed(err)
		}
	}
	// Known by what was opened, whatever is mounted there meanwhile, before it
	// is changed.
	child, err := openOwn(dirfd, name, func(fd int) error {
		if r.elsewhere(fd, "") {
			return errMounted
		}
		return nil
	})
	if err != nil {
		return failed(err)
	}
	if level > levels {
		unix.Close(child)
		err := unix.Renameat(dirfd, name, r.top, r.mark+strconv.Itoa(r.moved))
		if err == nil {
			r.moved++
		}
		return failed(err)
	}
	if level == 0 {
		r.top = child
	}
	first := r.contents(child, level)
	unix.Close(child)
	if first != nil {
		first.Path = name + "/" + first.Path
		return first
	}
	return failed(unix.Unlinkat(dirfd, name, unix.AT_REMOVEDIR))
}

// contents removes every entry of the directory open as dirfd that can be,
// and answers the first that cannot.
func (r *removal) contents(dirfd, level int) (first *fs.PathError) {
	keep := func(err *fs.PathError) {
		if first == nil {
			first = err
		}
	}
	dir, err := openNames(dirfd)
	if err != nil {
		return &fs.PathError{Op: "list", Path: ".", Err: err}
	}
	defer dir.Close()
	for {
		names, err := dir.Readdirnames(namesAtOnce)
		for _, name := range names {
			var st unix.Stat_t
			err := unix.Fstatat(dirfd, name, &st, unix.AT_SYMLINK_NOFOLLOW)
			switch {
			case err == nil && r.mounted(dirfd, name, &st):
				keep(&fs.PathError{Op: "remove", Path: name, Err: errMounted})
			case err == nil:
				keep(r.entry(dirfd, name, uint32(st.Mode)&unix.S_IFMT == unix.S_IFDIR, level+1))
			case !errors.Is(err, unix.ENOENT):
				keep(&fs.PathError{Op: "stat", Path: name, Err: err})
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			keep(&fs.PathError{Op: "list", Path: ".", Err: err})
			break
		}
	}
	if level == 0 {
		for n := 0; n < r.moved; n++ {
			keep(r.entry(dirfd, r.mark+strconv.Itoa(n), true, 1))
		}
	}
	return first
}
