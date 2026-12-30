// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package residue

import (
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"sort"
	"strconv"
	"syscall"
	"testing"
)

func TestFindReportsTheOutermostEntriesTheUidOwnsAndItsQueues(t *testing.T) {
	root := realTempDir(t)
	queues := t.TempDir()
	for _, p := range []string{"home/a/b", "tmp-file", "dir/sub"} {
		full := filepath.Join(root, p)
		if err := os.MkdirAll(filepath.Dir(full), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("/", filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(queues, "q"), nil, 0o600); err != nil {
		t.Fatal(err)
	}

	found, err := Find(Roots{Dirs: []string{root, filepath.Join(root, "absent")}, Queues: queues}, os.Getuid())
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(found.Paths)
	want := []string{filepath.Join(root, "dir"), filepath.Join(root, "home"), filepath.Join(root, "link"), filepath.Join(root, "tmp-file")}
	if !reflect.DeepEqual(found.Paths, want) || found.Truncated || !reflect.DeepEqual(found.Queues, []string{"q"}) {
		t.Fatalf("found %+v", found)
	}

	other, err := Find(Roots{Dirs: []string{root}, Queues: queues}, os.Getuid()+1)
	if err != nil {
		t.Fatal(err)
	}
	if !other.Empty() {
		t.Fatalf("another uid left %+v", other)
	}
}

func TestFindExceptSkipsAKeptHomeButFindsTheRest(t *testing.T) {
	root := realTempDir(t)
	for _, p := range []string{"kept/vlt_a/notes", "kept/stray", "elsewhere"} {
		full := filepath.Join(root, p)
		if err := os.MkdirAll(filepath.Dir(full), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	// Owned by the uid, the kept root itself would be reported whole; here
	// it stands for a root another uid owns, so the walk descends into it.
	home := filepath.Join(root, "kept", "vlt_a")
	found, err := FindExcept(Roots{Dirs: []string{filepath.Join(root, "kept"), filepath.Join(root, "elsewhere-root")}}, os.Getuid(), home)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(found.Paths, []string{filepath.Join(root, "kept", "stray")}) {
		t.Fatalf("found %+v; the home %s is its uid's and is neither reported nor searched", found, home)
	}
	all, err := Find(Roots{Dirs: []string{filepath.Join(root, "kept")}}, os.Getuid())
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(all.Paths)
	if !reflect.DeepEqual(all.Paths, []string{filepath.Join(root, "kept", "stray"), home}) {
		t.Fatalf("without an exception the home is found: %+v", all)
	}
}

// What a uid left is found, or that it left nothing, however many files
// another uid or the keeper has in folders that no space of the uid's has any
// part of.
func TestFindIsNotHeldUpByWhatOthersKeep(t *testing.T) {
	bound := MaxVisited
	MaxVisited = 100
	t.Cleanup(func() { MaxVisited = bound })
	root := realTempDir(t)
	many := filepath.Join(root, "many")
	if err := os.Mkdir(many, 0o755); err != nil {
		t.Fatal(err)
	}
	deep := filepath.Join(many, "deep")
	if err := os.Mkdir(deep, 0o755); err != nil {
		t.Fatal(err)
	}
	for i := 0; i <= MaxVisited; i++ {
		for _, dir := range []string{many, deep} {
			if err := syscall.Mknod(filepath.Join(dir, strconv.Itoa(i)), syscall.S_IFREG|0o644, 0); err != nil {
				t.Fatal(err)
			}
		}
	}
	me := os.Getuid()
	for name, c := range map[string]struct {
		roots Roots
		whole bool
	}{
		"a folder of another uid the keeper lends": {Roots{Lent: func(uid int) bool { return uid == me }}, true},
		"a folder the keeper alone writes":         {Roots{Keepers: func(path string) bool { return path == many }}, true},
		"any other folder is searched":             {Roots{Lent: func(uid int) bool { return uid > me }, Keepers: func(path string) bool { return path == filepath.Join(root, "another") }}, false},
	} {
		// The folder on its mount, a mount of its own there, and one under it.
		for _, mounts := range [][]string{{root}, {root, many}, {root, filepath.Join(many, "deep")}} {
			c.roots.Dirs = mounts
			found, err := Find(c.roots, me+1)
			if err != nil {
				t.Fatal(err)
			}
			if found.Empty() != c.whole || found.Truncated == c.whole {
				t.Errorf("%s, mounts %v: found %+v", name, mounts, found)
			}
		}
	}
	found, err := Find(Roots{Dirs: []string{root}, Lent: func(uid int) bool { return uid == me }}, me)
	if err != nil || !reflect.DeepEqual(found.Paths, []string{many}) {
		t.Errorf("the uid's own folder: %+v %v", found, err)
	}
	// What a uid left at a mount of its own folder's is found there too, and
	// nothing of its disk is.
	at := Roots{Dirs: []string{deep}, Lent: func(uid int) bool { return uid == me }}
	if found, err := Find(at, me); err != nil || len(found.Paths) != MaxVisited {
		t.Errorf("the uid's own on a mount: %d entries, %v", len(found.Paths), err)
	}
	if found, err := FindExcept(at, me, many); err != nil || !found.Empty() {
		t.Errorf("a mount under the uid's disk: %+v, %v", found, err)
	}
}

// What a uid left on a writable mount is found whoever owns the folders of the
// read-only image above it, and where a walk of an outer mount ends before them:
// only another's folder that a walk comes by leaves out a mount under it.
func TestFindSearchesAMountUnderWhatNoWalkComesBy(t *testing.T) {
	if os.Getuid() != 0 {
		t.Skip("needs root to create entries owned by other uids")
	}
	const left, other = 20001, 20002
	lent := func(uid int) bool { return uid == left || uid == other }
	// <base>/theirs, another's, holds the mount runtime, the keeper's, and a
	// home the uid left in it.
	under := func(base string) (theirs, runtime, home string) {
		theirs = filepath.Join(base, "theirs")
		runtime = filepath.Join(theirs, "runtime")
		home = filepath.Join(runtime, "home")
		if err := os.MkdirAll(home, 0o755); err != nil {
			t.Fatal(err)
		}
		for path, uid := range map[string]int{theirs: other, home: left} {
			if err := os.Chown(path, uid, uid); err != nil {
				t.Fatal(err)
			}
		}
		return theirs, runtime, home
	}
	base := realTempDir(t)
	_, runtime, home := under(base)
	for name, c := range map[string]struct {
		dirs []string
		want []string
	}{
		"under the image's folders":         {[]string{runtime}, []string{home}},
		"under a folder that a walk leaves": {[]string{base, runtime}, nil},
	} {
		found, err := Find(Roots{Dirs: c.dirs, Lent: lent}, left)
		if err != nil || !reflect.DeepEqual(found.Paths, c.want) || found.Truncated {
			t.Errorf("%s: found %+v, %v, want %v", name, found, err, c.want)
		}
	}

	// Another device begins between the outer mount and the folder.
	shm, err := os.MkdirTemp("/dev/shm", "residue-")
	if err != nil {
		t.Skipf("no other device to make a folder on: %v", err)
	}
	t.Cleanup(func() { os.RemoveAll(shm) })
	var outer, inner syscall.Stat_t
	if syscall.Lstat("/", &outer) != nil || syscall.Lstat(shm, &inner) != nil || outer.Dev == inner.Dev {
		t.Skip("/dev/shm is on the root's own device")
	}
	_, runtime, _ = under(shm)
	w := &walker{roots: Roots{Dirs: []string{"/", runtime}, Lent: lent}, uid: left}
	if w.leftOut(runtime) {
		t.Error("a mount is left out for a folder that no walk comes by, the outer one having ended at another device")
	}
}

func TestFindStopsAtItsBounds(t *testing.T) {
	root := realTempDir(t)
	for i := 0; i <= MaxPaths; i++ {
		if err := os.WriteFile(filepath.Join(root, strconv.Itoa(i)), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	found, err := Find(Roots{Dirs: []string{root}}, os.Getuid())
	if err != nil {
		t.Fatal(err)
	}
	if len(found.Paths) != MaxPaths || !found.Truncated || found.Empty() {
		t.Fatalf("found %d paths, truncated %t", len(found.Paths), found.Truncated)
	}
}

// Walking into directories owned by others needs a second uid to own them.
func TestFindDescendsIntoDirectoriesOfOthersWithinItsDepth(t *testing.T) {
	if os.Getuid() != 0 {
		t.Skip("needs root to create entries owned by other uids")
	}
	root := realTempDir(t)
	const owner, other = 20001, 20002
	shared := filepath.Join(root, "shared")
	deep := shared
	for i := 0; i < maxDepth; i++ {
		deep = filepath.Join(deep, "d")
	}
	if err := os.MkdirAll(deep, 0o777); err != nil {
		t.Fatal(err)
	}
	if err := filepath.Walk(shared, func(p string, _ os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		return os.Chown(p, other, other)
	}); err != nil {
		t.Fatal(err)
	}
	near := filepath.Join(shared, "d", "left")
	if err := os.WriteFile(near, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chown(near, owner, owner); err != nil {
		t.Fatal(err)
	}

	found, err := Find(Roots{Dirs: []string{root}}, owner)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(found.Paths, []string{near}) || !found.Truncated {
		t.Fatalf("found %+v", found)
	}
}

func TestRemovePathDeletesATreeTheOwnerMadeUnwritable(t *testing.T) {
	root := realTempDir(t)
	h := filepath.Join(root, "home")
	deep := filepath.Join(h, "a", "b")
	if err := os.MkdirAll(deep, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(deep, "f"), []byte("x"), 0o000); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/", filepath.Join(h, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(deep, 0o000); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(h, "a"), 0o500); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(root, "file")
	if err := os.WriteFile(file, nil, 0o000); err != nil {
		t.Fatal(err)
	}

	for _, p := range []string{h, file} {
		if err := RemovePath(p, os.Getuid()); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Lstat(p); !os.IsNotExist(err) {
			t.Fatalf("%s still present: %v", p, err)
		}
		if err := RemovePath(p, os.Getuid()); err != nil {
			t.Fatalf("removing an absent %s: %v", p, err)
		}
	}
	if _, err := os.Lstat(root); err != nil {
		t.Fatalf("the parent went with its entries: %v", err)
	}
}

func TestRemovePathRefusesAnotherUidsEntryAndASymlinkedParent(t *testing.T) {
	if err := RemovePath(realTempDir(t), os.Getuid()+1); err == nil {
		t.Error("a directory owned by another uid was removed")
	}
	if err := RemovePath("relative/path", os.Getuid()); err == nil {
		t.Error("a relative path was accepted")
	}

	root := realTempDir(t)
	target := filepath.Join(root, "target")
	if err := os.Mkdir(target, 0o700); err != nil {
		t.Fatal(err)
	}
	kept := filepath.Join(target, "kept")
	if err := os.WriteFile(kept, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	if err := RemovePath(filepath.Join(root, "link", "kept"), os.Getuid()); err == nil {
		t.Error("a path through a symbolic link was accepted")
	}
	if _, err := os.Lstat(kept); err != nil {
		t.Fatalf("the entry behind the link was removed: %v", err)
	}
}

func TestRemovePathNeedsNoReadPermissionOnTheParent(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("reaching an unreadable parent needs O_PATH")
	}
	if os.Getuid() == 0 {
		t.Skip("root reads every directory")
	}
	root := realTempDir(t)
	h := filepath.Join(root, "home")
	if err := os.MkdirAll(filepath.Join(h, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(root, 0o300); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(root, 0o700)

	if err := RemovePath(h, os.Getuid()); err != nil {
		t.Fatalf("removing a home under a write-and-search-only root: %v", err)
	}
	if _, err := os.Lstat(h); !os.IsNotExist(err) {
		t.Fatalf("home still present: %v", err)
	}
}

// realTempDir is a test directory reached through no symbolic link, which
// RemovePath refuses to follow.
func realTempDir(t *testing.T) string {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestRemoveQueuesUnlinksTheNamedQueues(t *testing.T) {
	dir := realTempDir(t)
	for _, name := range []string{"mine", "kept"} {
		if err := os.WriteFile(filepath.Join(dir, name), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := RemoveQueues(dir, []string{"mine", "gone"}); err != nil {
		t.Fatal(err)
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 || entries[0].Name() != "kept" {
		t.Fatalf("left %v", entries)
	}
}
