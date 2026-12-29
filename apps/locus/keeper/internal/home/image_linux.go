// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"bytes"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/proc"
)

// Mke2fs makes an image's filesystem; MakeImageWait bounds it. Variables
// so a test points them elsewhere.
var (
	Mke2fs        = "/usr/sbin/mke2fs"
	MakeImageWait = 2 * time.Minute
)

// EnsureImage makes the image of athanor's disk unless it stands: a
// temporary beside it, of the disk's uid and its own group (as a kept
// spawn runs, KeptAccount), ImageMode, ImageBytes long, made an ext4
// filesystem by mke2fs within MakeImageWait, started by start, synced and
// then renamed into place. A failure leaves no temporary, and a temporary
// a dead keeper left is removed at the next LoadDisks. The disk's lock is
// held, so no two makings of one image run at once. A number outside 0 to
// 2^31-1 is no uid, and is refused before anything is made.
func (k Kept) EnsureImage(athanor string, uid int, start proc.Start) error {
	if uid < 0 || uid >= 1<<31 {
		return fmt.Errorf("the disk's uid %d is not a uid", uid)
	}
	path := k.ImagePath(athanor)
	if st, err := os.Lstat(path); err == nil {
		if !st.Mode().IsRegular() {
			return fmt.Errorf("%s is not a regular file", path)
		}
		return nil
	} else if !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	var tmp string
	err := AsFileIDs(uid, uid, func() error {
		f, err := os.CreateTemp(k.Root, "."+Person(athanor)+ImageSuffix+".*")
		if err != nil {
			return err
		}
		tmp = f.Name()
		if err := f.Chmod(ImageMode); err != nil {
			_ = f.Close()
			return err
		}
		if err := f.Truncate(ImageBytes); err != nil {
			_ = f.Close()
			return err
		}
		return f.Close()
	})
	// The keeper holds no capability over files: the image, its uid's
	// alone, is made and synced as that uid.
	if err == nil {
		err = makeFilesystem(tmp, uid, start)
	}
	if err == nil {
		err = AsFileIDs(uid, uid, func() error { return syncFile(tmp) })
	}
	if err == nil {
		err = os.Rename(tmp, path)
	}
	if err == nil {
		err = syncDir(k.Root)
	}
	if err != nil {
		if tmp != "" {
			_ = os.Remove(tmp)
		}
		return fmt.Errorf("making the disk image %s: %w", path, err)
	}
	return nil
}

// ErrNotImage is something at a disk image's path that is not its image:
// no regular file, or one another uid owns, or open to any other uid.
var ErrNotImage = errors.New("not the disk's image: a regular file of its uid's alone, mode 0600")

// CheckImage reports whether path is a disk's image as its VM is given it
// at each start: a regular file, read without following a link, of uid and
// its group, mode ImageMode. An absent one is fs.ErrNotExist; anything else
// there is ErrNotImage.
func CheckImage(path string, uid int) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || info.Mode() != ImageMode || int(st.Uid) != uid || int(st.Gid) != uid {
		return fmt.Errorf("%s: %w", path, ErrNotImage)
	}
	return nil
}

// The ext4 superblock's place in an image, and the magic number and the uuid's
// places in it (Documentation/filesystems/ext4/super.rst).
const (
	superblockAt = 1024
	magicAt      = 0x38
	uuidAt       = 0x68
)

// ErrNoIncarnation is an image whose filesystem has no uuid to be known by.
var ErrNoIncarnation = errors.New("the image's filesystem has no uuid")

// ImageIncarnation is the uuid of the filesystem of the image at path, uid's,
// in hex. Its bytes are read and nothing of it is mounted: what they say is the
// guest's own to have written, and is only ever held to what was recorded.
func ImageIncarnation(path string, uid int) (string, error) {
	var block [uuidAt + 16]byte
	err := AsFileIDs(uid, uid, func() error {
		// What stands there may be a pipe, whose open would wait.
		f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
		if err != nil {
			return err
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return ErrNotImage
		}
		_, err = f.ReadAt(block[:], superblockAt)
		return err
	})
	if err != nil {
		return "", fmt.Errorf("the incarnation of %s: %w", path, err)
	}
	uuid := block[uuidAt:]
	if block[magicAt] != 0x53 || block[magicAt+1] != 0xef || bytes.Equal(uuid, make([]byte, 16)) {
		return "", fmt.Errorf("%s: %w", path, ErrNoIncarnation)
	}
	return hex.EncodeToString(uuid), nil
}

// makeFilesystem runs mke2fs, started by start, as uid on the file at path,
// uid's, in a process group of its own killed whole past MakeImageWait:
// ext4, no blocks reserved, and the file not discarded. The file was just
// made and has held nothing, so all of it reads as zero: neither mke2fs nor
// the guest zeroes its inode tables and journal, and it stays sparse. On a
// file that held anything they would read what it held.
func makeFilesystem(path string, uid int, start proc.Start) error {
	sys := &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	if uid != os.Getuid() {
		sys.Credential = &syscall.Credential{Uid: uint32(uid), Gid: uint32(uid), Groups: []uint32{}}
	}
	var out bytes.Buffer
	err := proc.Run(start, Mke2fs, []string{"mke2fs", "-q", "-F", "-t", "ext4", "-m", "0",
		"-E", "assume_storage_prezeroed=1,nodiscard", path}, []string{}, sys, &out, MakeImageWait, mke2fsOutputWait)
	switch {
	case errors.Is(err, proc.ErrDeadline):
		return fmt.Errorf("mke2fs did not finish within %s", MakeImageWait)
	case err != nil:
		return fmt.Errorf("mke2fs: %w: %s", err, strings.TrimSpace(out.String()))
	}
	return nil
}

// mke2fsOutputWait bounds the wait for mke2fs's output once it has ended.
const mke2fsOutputWait = 2 * time.Second

func syncFile(path string) error {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	err = f.Sync()
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

func syncDir(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	err = unix.Fsync(int(f.Fd()))
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// RemoveImage removes athanor's image, as its uid, which owns it in the
// kept root's sticky folder; an image already gone is no error. The folder
// is synced, so a keeper killed after it finds the image gone and the
// record still there (RemoveDisk follows).
func (k Kept) RemoveImage(athanor string, uid int) error {
	path := k.ImagePath(athanor)
	if err := AsFileIDs(uid, uid, func() error { return os.Remove(path) }); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	f, err := os.Open(k.Root)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}
