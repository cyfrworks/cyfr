// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"

	"github.com/cyfr/codex/internal/access"
)

// A restore replaces what CYFR holds by a snapshot that anything may still
// write to, or that lies on a disk which is taken away, while its person is
// asked and CYFR is stopped. So it takes a copy first, this account's alone, in
// CYFR's own folder, checks the copy, and reads nothing but the copy from then
// on: what is put back is what was checked.

const (
	// stagesFolder is where each restore keeps its copy, in a folder of its own
	// (stageName) beside a file that says what the folder is (stageMark,
	// stageSays), made before the copy and locked by the restore's process as
	// long as it lives: by the two what a killed restore left is told from
	// whatever else lies there.
	stagesFolder = ".cyfr"
	stageNames   = "restore-"
	stageMark    = "restore.lock"
	stageSays    = "cyfr restore works from the copy of a backup beside this file. cyfr removes the folder when the restore is done.\n"
)

var stageName = regexp.MustCompile(`^` + stageNames + `[0-9a-f]{16}$`)

// ownCopy is the copy of a snapshot that one restore works from: the folder it is
// in with its lock, whose holder release lets go of it, and the folders made for
// that one; and in it the archive of the folders programs keep, open since it was
// checked.
type ownCopy struct {
	folder  string
	made    []string
	release func()
	homes   *os.File
}

// stageSnapshot copies the snapshot s, which has been read, into a folder of
// this restore's own and answers the copy, checked anew from its record on and
// the archive of the folders programs keep whole. The caller drops it.
func stageSnapshot(ctx context.Context, s *snapshotFiles, out io.Writer) (*snapshotFiles, error) {
	dropLeftStages()
	if err := roomForStage(s.dir); err != nil {
		return nil, err
	}
	own := &ownCopy{}
	staged, err := own.take(ctx, s.dir, out)
	if err == nil {
		return staged, nil
	}
	own.drop(out)
	if ctx.Err() != nil {
		return nil, interruption{errRestoreInterrupted}
	}
	return nil, fmt.Errorf("%s cannot be restored: %w; nothing was changed", s.dir, err)
}

// take makes the copy of the snapshot dir and checks it.
func (o *ownCopy) take(ctx context.Context, dir string, out io.Writer) (*snapshotFiles, error) {
	o.made = absentDirs(stagesFolder)
	if err := os.MkdirAll(stagesFolder, 0700); err != nil {
		return nil, err
	}
	var id [8]byte
	rand.Read(id[:])
	folder := filepath.Join(stagesFolder, stageNames+hex.EncodeToString(id[:]))
	if err := access.MkdirPrivate(folder); err != nil {
		return nil, fmt.Errorf("the copy the restore works from could not be made (%w)", err)
	}
	o.folder = folder
	mark := filepath.Join(folder, stageMark)
	if err := writeNewFile(mark, []byte(stageSays)); err != nil {
		return nil, fmt.Errorf("the copy the restore works from could not be marked (%w)", err)
	}
	release, busy, err := access.LockFile(mark)
	if err != nil || busy {
		return nil, fmt.Errorf("the copy the restore works from could not be locked (%v)", err)
	}
	o.release = release
	at, err := filepath.Abs(filepath.Join(folder, "snapshot"))
	if err != nil {
		return nil, err
	}
	if err := copySnapshot(ctx, dir, at, out); err != nil {
		return nil, err
	}
	m, err := readRecord(at)
	if err != nil {
		return nil, fmt.Errorf("snapshot.json could not be read (%w)", err)
	}
	staged, err := checkSnapshot(dir, at, m)
	if err != nil {
		return nil, err
	}
	if o.homes, err = os.Open(staged.path("homes")); err != nil {
		return nil, err
	}
	staged.own = o
	return staged, checkHomes(o.homes, *m.HomesSize, m.HomesSHA256)
}

// roomForStage refuses a snapshot at dir whose copy the disk of CYFR's folder
// has not the room for.
func roomForStage(dir string) error {
	need := folderBytes(dir)
	need += need / 20
	free, err := freeBytes(".")
	if err != nil {
		return fmt.Errorf("cyfr restore could not read how much room the disk that holds CYFR's folder has (%v); nothing was changed", err)
	}
	if need > free {
		return fmt.Errorf("cyfr restore needs about %s for a copy of the backup, which it removes when it ends, and the disk that holds CYFR's folder has %s free. Nothing was changed. Free at least %s there and run `%s` again", sizeWords(need), sizeWords(free), sizeWords(need-free), restoreCommand(dir))
	}
	return nil
}

// drop removes the copy. It is asked once the copy is needed no more, and again
// as the restore ends.
func (o *ownCopy) drop(errOut io.Writer) {
	if o.homes != nil {
		o.homes.Close()
	}
	if o.release != nil {
		o.release()
	}
	folder := o.folder
	if o.folder = ""; folder != "" {
		if err := os.RemoveAll(folder); err != nil {
			fmt.Fprintf(errOut, "Warning: the copy of the backup that the restore worked from could not be removed (%v). It holds every key of CYFR: delete %s.\n", err, folder)
		}
	}
	for _, dir := range slices.Backward(o.made) {
		os.Remove(dir)
	}
	o.made = nil
}

// dropLeftStages removes the copies that restores which were killed left in
// CYFR's folder, the working directory: each a folder of the name a restore gives
// its own, with the mark a restore makes in it, that no process holds. Nothing is
// made to find out.
func dropLeftStages() {
	entries, _ := os.ReadDir(stagesFolder)
	for _, entry := range entries {
		if !entry.IsDir() || !stageName.MatchString(entry.Name()) {
			continue
		}
		folder := filepath.Join(stagesFolder, entry.Name())
		mark := filepath.Join(folder, stageMark)
		if info, err := os.Lstat(mark); err != nil || !info.Mode().IsRegular() || info.Size() != int64(len(stageSays)) {
			continue
		}
		release, busy, err := access.LockFile(mark)
		if err != nil || busy {
			continue
		}
		// Read once nothing holds it: on Windows one that is held does not read.
		release()
		if says, err := os.ReadFile(mark); err == nil && string(says) == stageSays {
			os.RemoveAll(folder)
		}
	}
}

// copySnapshot copies the snapshot folder from to the new folder to: its
// folders, its files and, as links, its links, each file read once and whole.
// What in it is none of those is left out and said, as a restore puts none
// back. ctx ends it.
func copySnapshot(ctx context.Context, from, to string, out io.Writer) error {
	source, err := os.OpenRoot(from)
	if err != nil {
		return err
	}
	defer source.Close()
	if err := os.Mkdir(to, 0700); err != nil {
		return err
	}
	target, err := os.OpenRoot(to)
	if err != nil {
		return err
	}
	defer target.Close()
	return fs.WalkDir(source.FS(), ".", func(rel string, d fs.DirEntry, err error) error {
		if err != nil {
			return fmt.Errorf("its %s could not be read (%w)", rel, err)
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		name := filepath.FromSlash(rel)
		switch {
		case rel == ".":
		case d.IsDir():
			return target.Mkdir(name, 0700)
		case d.Type()&fs.ModeSymlink != 0:
			link, err := source.Readlink(name)
			if err != nil {
				return fmt.Errorf("its %s could not be read (%w)", rel, err)
			}
			return target.Symlink(link, name)
		case d.Type().IsRegular():
			return copyWhole(ctx, source, target, name)
		default:
			fmt.Fprintf(out, "Skipped %s, which is not a file, a folder or a link.\n", path.Clean(rel))
		}
		return nil
	})
}

// copyPiece is how much of a file is copied between two looks at whether the
// restore was interrupted.
const copyPiece = 64 << 20

// copyWhole copies the file name from source to a new file in target, and
// refuses one whose size was another at the end than when it was opened.
func copyWhole(ctx context.Context, source, target *os.Root, name string) error {
	unread := func(err error) error { return fmt.Errorf("its %s could not be read (%w)", filepath.ToSlash(name), err) }
	in, err := source.Open(name)
	if err != nil {
		return unread(err)
	}
	defer in.Close()
	info, err := in.Stat()
	if err != nil {
		return unread(err)
	}
	made, err := target.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	var size int64
	for err == nil && ctx.Err() == nil {
		var n int64
		n, err = io.CopyN(made, in, copyPiece)
		size += n
	}
	if err == nil {
		err = ctx.Err()
	}
	if errors.Is(err, io.EOF) {
		err = nil
		if size != info.Size() {
			err = fmt.Errorf("its %s changed while it was read", filepath.ToSlash(name))
		}
	}
	return errors.Join(err, made.Close())
}
