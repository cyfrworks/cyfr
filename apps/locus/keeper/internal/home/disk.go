// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
)

// A person's disk is one folder under the kept-homes root, <root>/<a>,
// where <a> is Person of the athanor's id (the id's grammar allows a
// slash): `programs/<row>` is each program's home, its HOME, `work` is
// the /work every program of the person shares, and `tmp` holds the
// temporary files the person's sessions share while any is open. The
// disk, its folders and every home are 0700 and the disk's uid's, which it
// holds for the disk's life. A disk is removed whole only when its client asks
// (disk_remove, package serve), or when it has never held a kept home
// (Unkept), or at a start that gives the wall to one of the directory
// form. The keeper never walks inside a disk: which homes a disk holds, its
// form and its uid are its record, <root>/.disks/<a>.json, which only the
// keeper writes. A removal marks the record first (Disk.Removing), and a
// person with no disk gets a record of no disk for it (FormNone), so every
// removal has its one durable mark, removed last as any record is.
const (
	// DisksDir is the folder of the disks' records under the kept-homes
	// root: the keeper's own, 0700.
	DisksDir = ".disks"
	// DisksDirMode is the records' folder's mode.
	DisksDirMode = fs.ModeDir | 0o700
	// RecordMode is a record's mode.
	RecordMode = 0o600
	// ProgramsDir is the folder of a disk's homes.
	ProgramsDir = "programs"
	// WorkDir is a disk's shared folder, bound at WorkPath.
	WorkDir = "work"
	// SharedDir is the folder of a disk's temporary files, one folder in it
	// for each time its person's sessions shared any.
	SharedDir = "tmp"
	// WorkPath is where a session sees its person's work folder.
	WorkPath = "/work"
	// FormDirectory is a disk that is a folder of the kept volume, where the
	// machine gives no VM wall; FormImage is the other (image_linux.go).
	FormDirectory = "directory"
	FormImage     = "image"
	// FormNone is the record of a person who has no disk, written by a
	// removal alone (NoDisk), so the removal's mark is durable whatever the
	// person has: their packs and their sessions go by the one procedure,
	// and a keeper killed part way finishes it at its next start. Such a
	// record is always marked Removing, holds no home and no uid (0, which
	// no disk has), and nothing makes a disk of it: only its removal clears
	// its mark (checkRecord).
	FormNone = "none"
	// maxRecordBytes bounds one record: its athanor and up to MaxDiskHomes
	// ids.
	maxRecordBytes = 1 << 20
	// MaxDiskHomes bounds the homes one disk records: the programs of one
	// owner are bounded far below it.
	MaxDiskHomes = 4096
)

var personPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

// incarnationPattern is an image's incarnation: 16 bytes in hex.
var incarnationPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

// keeperUID owns the records' folder and every record: the keeper's, uid
// 0. A variable so a test runs as its own uid.
var keeperUID uint32

// Person is an athanor's folder name: the SHA-256 of its id in lowercase
// hex. A person's disk and their packs are named by it.
func Person(athanor string) string {
	sum := sha256.Sum256([]byte(athanor))
	return hex.EncodeToString(sum[:])
}

// A disk of FormImage is one ext4 image file, <root>/<a>.img, the one
// writable drive of its person's VM, which only the guest mounts: the host
// never mounts it or walks inside it. Its homes are its record's, as a
// directory's are. It is made once, after its record, where the machine
// gives each person a VM of their own; nothing turns one form into the
// other.
const (
	// ImageSuffix ends a disk image's name.
	ImageSuffix = ".img"
	// ImageBytes is an image's apparent size. The file is sparse: the
	// volume holds what the guest has written.
	ImageBytes = 64 << 30
	// ImageMode makes an image its disk's uid's alone, the uid its person's
	// VM runs under (package vm): no other uid opens it, and each VMM's space
	// is given its own person's image alone (package stage).
	ImageMode = 0o600
)

// ImagePath is the image of athanor's disk, <root>/<a>.img.
func (k Kept) ImagePath(athanor string) string {
	return filepath.Join(k.Root, Person(athanor)+ImageSuffix)
}

// Disk is a person's disk as its record says: whose, its form, its uid and
// the id of every home it holds, in byte order.
type Disk struct {
	Athanor string   `json:"athanor"`
	Form    string   `json:"form"`
	UID     int      `json:"uid"`
	Homes   []string `json:"homes"`
	// Unkept says the disk has never held a kept home: an image made for
	// a scratch session's first spawn, which its keeper retires whole at
	// its VM's release (package serve). The first home it holds clears it
	// for good (With); a record without it, any made before it was
	// written, is never retired so.
	Unkept bool `json:"unkept,omitempty"`
	// Incarnation is an image's own identity, the uuid its filesystem was
	// made with, drawn at random then (ImageIncarnation): what stands at the
	// image's path and has another is another disk, which no VM of the person
	// is started on. An image recorded before it was has none until its next
	// VM, which records the one it has.
	Incarnation string `json:"incarnation,omitempty"`
	// Checkpoint is the sequence of the last checkpoint of the person's VM
	// (package checkpoint), each its disk's own and one more than the last,
	// 0 before any. Resumable says that one may be resumed: it is written
	// once the checkpoint is whole, and taken back before anything of it
	// runs, so none is resumed twice whatever is left of its files.
	Checkpoint uint64 `json:"checkpoint,omitempty"`
	Resumable  bool   `json:"resumable,omitempty"`
	// Removing says the disk is being removed whole: written before
	// anything of it is touched, so from then on nothing of the person
	// starts on it, and a keeper killed part way finishes the removal at
	// its next start (package serve). Nothing clears it but the record's
	// own removal.
	Removing bool `json:"removing,omitempty"`
}

// NoDisk is the record a removal of athanor's person writes where they
// have no disk: of FormNone, marked Removing.
func NoDisk(athanor string) Disk {
	return Disk{Athanor: athanor, Form: FormNone, Homes: []string{}, Removing: true}
}

// Holds reports whether the disk records the home id.
func (d *Disk) Holds(id string) bool {
	_, found := slices.BinarySearch(d.Homes, id)
	return found
}

// With is the disk recording the home id beside its others: one that has
// held a home is kept from then on (Unkept).
func (d Disk) With(id string) Disk {
	d.Unkept = false
	i, found := slices.BinarySearch(d.Homes, id)
	if !found {
		d.Homes = slices.Insert(slices.Clone(d.Homes), i, id)
	}
	return d
}

// Without is the disk no longer recording the home id.
func (d Disk) Without(id string) Disk {
	if i, found := slices.BinarySearch(d.Homes, id); found {
		d.Homes = slices.Delete(slices.Clone(d.Homes), i, i+1)
	}
	return d
}

// DiskPath is the disk of athanor, <root>/<a>.
func (k Kept) DiskPath(athanor string) string { return filepath.Join(k.Root, Person(athanor)) }

// HomePath is the home id on the disk of athanor.
func (k Kept) HomePath(athanor, id string) string {
	return filepath.Join(k.DiskPath(athanor), ProgramsDir, id)
}

// WorkOf is the work folder of the disk of athanor.
func (k Kept) WorkOf(athanor string) string { return filepath.Join(k.DiskPath(athanor), WorkDir) }

// SharedRoot is where the folders of temporary files on the disk of athanor
// are, and SharedOf the one of them named id.
func (k Kept) SharedRoot(athanor string) string {
	return filepath.Join(k.DiskPath(athanor), SharedDir)
}

func (k Kept) SharedOf(athanor, id string) string {
	return filepath.Join(k.SharedRoot(athanor), id)
}

// sharedDirs are the folders of a folder of temporary files, by where a
// space sees them.
var sharedDirs = map[string]string{"tmp": "tmp", "var/tmp": "var-tmp"}

// SharedAt is the folder of shared that a space sees at dir, a path under
// its root, and whether there is one.
func SharedAt(shared, dir string) (string, bool) {
	name, ok := sharedDirs[dir]
	return filepath.Join(shared, name), ok && shared != ""
}

// MakeShared makes the folder of temporary files at path with its two, on a
// disk that has none of it yet.
func MakeShared(path string) error {
	if err := os.Mkdir(filepath.Dir(path), 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	if err := os.Mkdir(path, 0o700); err != nil {
		return err
	}
	for _, name := range sharedDirs {
		dir := filepath.Join(path, name)
		if err := os.Mkdir(dir, 0o700); err != nil {
			return err
		}
		if err := os.Chmod(dir, fs.ModeSticky|0o777); err != nil {
			return err
		}
	}
	return nil
}

// ValidateHome checks that home is a home of a disk directly under the
// root, <root>/<a>/programs/<id>, and work that disk's work folder.
func (k Kept) ValidateHome(home, work string) error {
	disk := filepath.Dir(filepath.Dir(home))
	switch {
	case filepath.Clean(home) != home || filepath.Base(filepath.Dir(home)) != ProgramsDir || !ValidID(filepath.Base(home)):
		return fmt.Errorf("kept home %q is not <disk>/%s/<id>", home, ProgramsDir)
	case filepath.Dir(disk) != k.Root || !personPattern.MatchString(filepath.Base(disk)):
		return fmt.Errorf("kept home %q is not on a disk directly under %s", home, k.Root)
	case work != filepath.Join(disk, WorkDir):
		return fmt.Errorf("work %q is not the work folder of %s", work, disk)
	}
	return nil
}

// recordPath is the record of the disk named a.
func (k Kept) recordPath(a string) string { return filepath.Join(k.Root, DisksDir, a+".json") }

// ErrBadRecord is a record that is not one the keeper wrote.
var ErrBadRecord = errors.New("not a disk's record")

// LoadDisks makes the records' folder if it is absent and reads every
// record in it, by athanor. A folder or a record that is not the keeper's
// (owner uid 0, its mode, no link), a record that does not read, names
// another athanor than its file, or is no record the keeper writes
// (checkRecord), or two records holding one home or one disk's uid, is an
// error: the keeper does not start over a record it cannot trust. What a write left half done (a `.<a>.json.*` temporary) is
// removed, and what an image's making left (a `.<a>.img.*` beside it).
func (k Kept) LoadDisks() (map[string]*Disk, error) {
	dir := filepath.Join(k.Root, DisksDir)
	if err := os.Mkdir(dir, DisksDirMode.Perm()); err != nil && !errors.Is(err, fs.ErrExist) {
		return nil, err
	}
	if err := checkKeepers(dir, DisksDirMode); err != nil {
		return nil, err
	}
	if err := k.removeImageTemps(); err != nil {
		return nil, err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	disks := map[string]*Disk{}
	homes := map[string]string{}
	uids := map[int]string{}
	for _, e := range entries {
		name := e.Name()
		if strings.HasPrefix(name, ".") && strings.Contains(name, ".json.") {
			if err := os.Remove(filepath.Join(dir, name)); err != nil && !errors.Is(err, fs.ErrNotExist) {
				return nil, err
			}
			continue
		}
		a, ok := strings.CutSuffix(name, ".json")
		if !ok || !personPattern.MatchString(a) {
			return nil, fmt.Errorf("%s: %w", filepath.Join(dir, name), ErrBadRecord)
		}
		d, err := k.readRecord(a)
		if err != nil {
			return nil, err
		}
		file := k.recordPath(a)
		if other, taken := uids[d.UID]; taken && d.Form != FormNone {
			return nil, fmt.Errorf("%s and %s both record uid %d: %w", other, file, d.UID, ErrBadRecord)
		}
		if d.Form != FormNone {
			uids[d.UID] = file
		}
		for _, id := range d.Homes {
			if other, taken := homes[id]; taken {
				return nil, fmt.Errorf("%s and %s both record home %s: %w", other, file, id, ErrBadRecord)
			}
			homes[id] = file
		}
		disks[d.Athanor] = d
	}
	return disks, nil
}

// ReadDisk reads the record of athanor's disk as LoadDisks reads it, an
// absent one as fs.ErrNotExist.
func (k Kept) ReadDisk(athanor string) (*Disk, error) {
	return k.readRecord(Person(athanor))
}

// readRecord reads the record of the disk named a.
func (k Kept) readRecord(a string) (*Disk, error) {
	path := k.recordPath(a)
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if err := checkKeepers(path, RecordMode); err != nil {
		return nil, err
	}
	data, err := io.ReadAll(io.LimitReader(f, maxRecordBytes+1))
	if err != nil {
		return nil, err
	}
	var d Disk
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if len(data) > maxRecordBytes || dec.Decode(&d) != nil || dec.More() {
		return nil, fmt.Errorf("%s does not read: %w", path, ErrBadRecord)
	}
	if Person(d.Athanor) != a {
		return nil, fmt.Errorf("%s names another athanor: %w", path, ErrBadRecord)
	}
	if err := k.checkRecord(d); err != nil {
		return nil, fmt.Errorf("%s %w", path, err)
	}
	return &d, nil
}

// checkRecord answers why d is no record the keeper writes, read or about
// to be written, as an ErrBadRecord: a form other than the three; a disk's
// uid outside the range, or a record of no disk (FormNone) that has a uid,
// a home, the never-kept mark or no Removing mark; its homes out of order,
// past MaxDiskHomes, twice or by an invalid id; the never-kept mark on a
// disk that holds homes or is of the directory form; an incarnation of no
// image; or a checkpoint of a disk that has none, or resumable of none or of a
// disk being removed.
func (k Kept) checkRecord(d Disk) error {
	switch {
	case d.Form != FormDirectory && d.Form != FormImage && d.Form != FormNone:
		return fmt.Errorf("has form %q: %w", d.Form, ErrBadRecord)
	case d.Form == FormNone && (d.UID != 0 || len(d.Homes) > 0 || d.Unkept || !d.Removing):
		return fmt.Errorf("records no disk with a uid, a home, the never-kept mark or no removal: %w", ErrBadRecord)
	case d.Form != FormNone && !k.Contains(d.UID):
		return fmt.Errorf("records uid %d, outside %d-%d: %w", d.UID, k.First, k.Last, ErrBadRecord)
	case d.Incarnation != "" && (d.Form != FormImage || !incarnationPattern.MatchString(d.Incarnation)):
		return fmt.Errorf("has incarnation %q: %w", d.Incarnation, ErrBadRecord)
	case d.Checkpoint > 0 && d.Incarnation == "" || d.Resumable && (d.Checkpoint == 0 || d.Removing):
		return fmt.Errorf("records checkpoint %d, resumable %t, of a disk with no incarnation, of none, or being removed: %w", d.Checkpoint, d.Resumable, ErrBadRecord)
	case d.Homes == nil || len(d.Homes) > MaxDiskHomes || !slices.IsSorted(d.Homes):
		return fmt.Errorf("records its homes out of order or past %d: %w", MaxDiskHomes, ErrBadRecord)
	case d.Unkept && (d.Form != FormImage || len(d.Homes) > 0):
		return fmt.Errorf("marks a disk that holds homes, or of the directory form, as never kept: %w", ErrBadRecord)
	}
	for i, id := range d.Homes {
		if !ValidID(id) || (i > 0 && d.Homes[i-1] == id) {
			return fmt.Errorf("records home %q twice or by an invalid id: %w", id, ErrBadRecord)
		}
	}
	return nil
}

// WriteDisk writes d's record whole or not at all: a temporary of the
// keeper's own, synced, renamed over the record and the folder synced, so
// a keeper killed at any moment leaves the record before or after. An error
// after the rename leaves the new record in place: what is on disk is then
// read again (ReadDisk). A record the keeper would not read back
// (checkRecord) is refused before anything is written: so a record of no
// disk is never written unmarked, nor given a uid or a home.
func (k Kept) WriteDisk(d Disk) error {
	if d.Homes == nil {
		d.Homes = []string{}
	}
	if err := k.checkRecord(d); err != nil {
		return fmt.Errorf("the record of a disk %w", err)
	}
	data, err := json.Marshal(d)
	if err != nil {
		return err
	}
	a := Person(d.Athanor)
	dir := filepath.Join(k.Root, DisksDir)
	tmp, err := os.CreateTemp(dir, "."+a+".json.*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, werr := tmp.Write(data)
	if werr == nil {
		werr = tmp.Sync()
	}
	if cerr := tmp.Close(); werr == nil {
		werr = cerr
	}
	if werr != nil {
		return werr
	}
	if err := os.Rename(tmp.Name(), k.recordPath(a)); err != nil {
		return err
	}
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}

// RemoveDisk removes the record of athanor's disk, once its folder or image
// is gone, and syncs the records' folder. A record whose folder is gone is
// also the ordinary state of a disk whose making was cut short, which the
// next make settles, so only a record's Removing mark says it is being
// removed: a keeper killed before this removal finds that mark at its next
// start and finishes the removal. An absent record is no error.
func (k Kept) RemoveDisk(athanor string) error {
	if err := os.Remove(k.recordPath(Person(athanor))); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	f, err := os.Open(filepath.Join(k.Root, DisksDir))
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}

// checkKeepers checks that path, read without following a link, has mode
// and is the keeper's (keeperUID).
func checkKeepers(path string, mode fs.FileMode) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || info.Mode() != mode || st.Uid != keeperUID {
		return fmt.Errorf("%s is not uid 0's with mode %s: %w", path, mode, ErrBadRecord)
	}
	return nil
}

// removeImageTemps removes what a dead keeper's making left in the root:
// every `.<a>.img.*` temporary.
func (k Kept) removeImageTemps() error {
	matches, err := filepath.Glob(filepath.Join(k.Root, ".*"+ImageSuffix+".*"))
	if err != nil {
		return err
	}
	for _, m := range matches {
		name := strings.TrimPrefix(filepath.Base(m), ".")
		a, _, ok := strings.Cut(name, ".")
		if !ok || !personPattern.MatchString(a) {
			continue
		}
		if err := os.Remove(m); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
	}
	return nil
}
