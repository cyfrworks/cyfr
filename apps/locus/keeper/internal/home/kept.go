// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"github.com/cyfr/locus/keeper/internal/procfs"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
)

// KeptRootMode is the mode the kept-homes root must have, and each home's folder
// in it: sticky, and writable and searchable but not listable by the uids that
// make their disks in it, each as its own uid (Make); its owner (uid 0, the keeper,
// which lists it to draw a new disk's uid and keeps the disks' records in
// it) and its group, which no process the keeper starts holds, list it. No
// session reaches it, wherever it is: every space is given it covered, and
// holds of it only the path to a kept session's own home, with that disk's
// work folder at /work (package stage, Spec.KeptRoot).
const KeptRootMode = fs.ModeDir | fs.ModeSticky | 0o773

// KeptHomeMode is the mode used to create and reopen a kept home.
const KeptHomeMode = fs.ModeDir | 0o700

// MaxKeptUIDs bounds the size of the kept-home uid range.
const MaxKeptUIDs = 65536

// idPattern is a kept home's id: a login entry's id, a plain file name.
var idPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`)

// Kept is the kept-homes root and the uid range its disks are owned by, as
// `--kept-homes <root>:<first>-<last>` names them. Each home that a Locus runs
// for has a kept root of its own there (Of), and a keeper that runs for none, as
// a person's VM's does, keeps everything in the root itself. Each person has one
// disk in their home's, owned by a uid of the range that no other disk of any
// home holds, the disk's for its life, and each of their programs a kept home on
// it (disk.go).
type Kept struct {
	Root  string
	First int
	Last  int
}

// ParseKept reads `<root>:<first>-<last>`: a clean absolute root other than
// "/", and a range of at most MaxKeptUIDs uids from 1 to 2^31-1.
func ParseKept(value string) (Kept, error) {
	root, ids, ok := strings.Cut(value, ":")
	if !ok {
		return Kept{}, fmt.Errorf("kept homes %q are not <root>:<first>-<last>", value)
	}
	if !filepath.IsAbs(root) || filepath.Clean(root) != root || root == "/" {
		return Kept{}, fmt.Errorf("kept-homes root %q must be a clean absolute path other than /", root)
	}
	a, b, ok := strings.Cut(ids, "-")
	first, errA := strconv.ParseInt(a, 10, 32)
	last, errB := strconv.ParseInt(b, 10, 32)
	switch {
	case !ok || errors.Is(errA, strconv.ErrSyntax) || errors.Is(errB, strconv.ErrSyntax):
		return Kept{}, fmt.Errorf("kept-home uids %q are not <first>-<last>", ids)
	case errA != nil || errB != nil || first < 1 || first > last:
		return Kept{}, fmt.Errorf("kept-home uids %s must rise from 1 to below 2^31", ids)
	case last-first+1 > MaxKeptUIDs:
		return Kept{}, fmt.Errorf("kept-home uids %d-%d name more than %d", first, last, MaxKeptUIDs)
	}
	return Kept{Root: root, First: int(first), Last: int(last)}, nil
}

// Contains reports whether uid is in the range.
func (k Kept) Contains(uid int) bool { return uid >= k.First && uid <= k.Last }

// ValidID reports whether id names a kept home.
func ValidID(id string) bool { return idPattern.MatchString(id) }

// Of is the kept root of home's own, <root>/<home>, k's own for "", which is no
// home: its people's disks, their records and their packs are there and nowhere
// else, so that it is all a Locus keeps of the home.
func (k Kept) Of(home string) Kept {
	if home != "" {
		k.Root = filepath.Join(k.Root, home)
	}
	return k
}

// Holds is whether root is a kept root of k's: its own, or a home's.
func (k Kept) Holds(root string) bool {
	return root == k.Root || filepath.Dir(root) == k.Root && locusstream.HomeID(filepath.Base(root))
}

// Homes are the homes that have a folder under the root, in order, whatever
// stands there (CheckFolder).
func (k Kept) Homes() ([]string, error) {
	entries, err := os.ReadDir(k.Root)
	if err != nil {
		return nil, err
	}
	var homes []string
	for _, e := range entries {
		if locusstream.HomeID(e.Name()) {
			homes = append(homes, e.Name())
		}
	}
	return homes, nil
}

// ErrNotFolder is something at the place of a home's folder that is not it.
var ErrNotFolder = fmt.Errorf("not the home's folder: uid 0's own, through no link, with mode %s", KeptRootMode)

// CheckFolder answers why what stands at home's folder is not as the keeper
// makes it (MakeFolder), an absent one as fs.ErrNotExist. The root itself, no
// home's, is CheckKeptRoot's.
func (k Kept) CheckFolder(home string) error {
	if home == "" {
		return nil
	}
	path := k.Of(home).Root
	is, err := keepers(path, KeptRootMode)
	if err == nil && !is {
		err = fmt.Errorf("%s is %w", path, ErrNotFolder)
	}
	return err
}

// Gone is whether nothing stands at home's folder, in a root that is there: what
// the home kept is no more, whoever took it away.
func (k Kept) Gone(home string) bool {
	if _, err := os.Lstat(k.Root); home == "" || err != nil {
		return false
	}
	_, err := os.Lstat(k.Of(home).Root)
	return errors.Is(err, fs.ErrNotExist)
}

// folders has one home's folder made at a time.
var folders sync.Mutex

// MakeFolder makes home's folder unless it stands, and answers why what stands
// there is not it. It takes its place once it is whole, so a keeper killed as it
// makes one leaves nothing there.
func (k Kept) MakeFolder(home string) error {
	folders.Lock()
	defer folders.Unlock()
	if err := k.CheckFolder(home); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	half := filepath.Join(k.Root, "."+home)
	_ = os.Remove(half)
	err := os.Mkdir(half, 0o700)
	if err == nil {
		err = os.Chmod(half, KeptRootMode)
	}
	if err == nil {
		err = os.Rename(half, k.Of(home).Root)
	}
	if err == nil {
		err = syncDir(k.Root)
	}
	if err != nil {
		return fmt.Errorf("making the folder of the home %s: %w", home, err)
	}
	return nil
}

// Taken is every uid of the range that is not free for a new disk: the
// owner of any entry under the root or in a home's folder, a disk or not (a home
// of a layout before the disks among them, whose uid is so never drawn), and any
// uid a process under procRoot (a /proc mount) holds (procfs.HeldUIDs). A root,
// a home's folder or a /proc that cannot be read takes them all, as an error: no
// uid is drawn that a disk may have which nobody can see.
func (k Kept) Taken(procRoot string) (map[int]bool, error) {
	taken := map[int]bool{}
	homes, err := k.owners(taken)
	if err != nil {
		return nil, err
	}
	for _, home := range homes {
		if _, err := k.Of(home).owners(taken); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return nil, err
		}
	}
	held, err := procfs.HeldUIDs(procRoot)
	if err != nil {
		return nil, err
	}
	for uid := range held {
		if k.Contains(uid) {
			taken[uid] = true
		}
	}
	return taken, nil
}

// owners adds to taken every uid of the range that owns an entry of k's own
// root, and answers the homes that have a folder there.
func (k Kept) owners(taken map[int]bool) (homes []string, err error) {
	entries, err := os.ReadDir(k.Root)
	if err != nil {
		return nil, err
	}
	for _, e := range entries {
		info, err := os.Lstat(filepath.Join(k.Root, e.Name()))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if st, ok := info.Sys().(*syscall.Stat_t); ok && k.Contains(int(st.Uid)) {
			taken[int(st.Uid)] = true
		}
		if info.IsDir() && locusstream.HomeID(e.Name()) {
			homes = append(homes, e.Name())
		}
	}
	return homes, nil
}

// CheckKeptRoot verifies that root is its own path, through no symbolic
// link, and a directory owned by uid 0 with KeptRootMode whose group no
// process the keeper starts holds (held): the group's bits give it a list
// of every disk.
func CheckKeptRoot(root string, held func(gid int) bool) error {
	// A root through a symbolic link would be covered in a space at its
	// link's path, not the folder the link leads to (package stage).
	resolved, err := filepath.EvalSymlinks(root)
	if err != nil {
		return err
	}
	if resolved != root {
		return fmt.Errorf("kept-homes root %s resolves to %s: give the folder's own path, through no symbolic link", root, resolved)
	}
	info, err := os.Lstat(root)
	if err != nil {
		return err
	}
	if info.Mode() != KeptRootMode {
		return fmt.Errorf("kept-homes root %s has mode %s, want %s", root, info.Mode(), KeptRootMode)
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || st.Uid != 0 {
		return fmt.Errorf("kept-homes root %s must be owned by uid 0", root)
	}
	if held(int(st.Gid)) {
		return fmt.Errorf("kept-homes root %s is of group %d, which a role, a pooled uid or a kept home holds", root, st.Gid)
	}
	return nil
}

// ErrNotKeptHome is a path that exists and is not a kept home of its uid.
var ErrNotKeptHome = errors.New("not a kept home")

// CheckKeptHome reports whether path is a made home of uid: a directory
// owned by uid with KeptHomeMode, read without following a symbolic link.
// An absent home is fs.ErrNotExist; anything else there is ErrNotKeptHome.
func CheckKeptHome(path string, uid int) error {
	return CheckOwnDir(path, uid, ErrNotKeptHome)
}

// CheckOwnDir reports whether path is a directory owned by uid with mode
// 0700 (KeptHomeMode), read without following a symbolic link: a kept home,
// or a role's run folder. An absent one is fs.ErrNotExist; anything else
// there is notOwn.
func CheckOwnDir(path string, uid int, notOwn error) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || info.Mode() != KeptHomeMode || int(st.Uid) != uid {
		return fmt.Errorf("%s: %w", path, notOwn)
	}
	return nil
}
