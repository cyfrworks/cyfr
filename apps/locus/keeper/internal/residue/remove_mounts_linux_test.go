// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package residue

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// held is a tree of a file and a folder that holds another.
func held(t *testing.T) (tree, inner string) {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	tree = filepath.Join(root, "tree")
	inner = filepath.Join(tree, "a", "inner")
	if err := os.MkdirAll(inner, 0o700); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{tree, inner} {
		if err := os.WriteFile(filepath.Join(dir, "file"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return tree, inner
}

func there(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

// A folder on another device than what is removed is neither entered nor
// changed, and is said; what is beside it goes.
func TestARemovalEntersNoOtherDevice(t *testing.T) {
	tree, inner := held(t)
	if err := os.Chmod(filepath.Join(tree, "a"), 0o500); err != nil {
		t.Fatal(err)
	}
	fd, err := unix.Open(tree, unix.O_RDONLY|unix.O_DIRECTORY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		t.Fatal(err)
	}
	r := removal{dev: uint64(st.Dev) + 1, top: fd}
	if first := r.contents(fd, 0); first == nil || !errors.Is(first, errMounted) || first.Path != "a" {
		t.Fatalf("it answers %v", first)
	}
	if there(filepath.Join(tree, "file")) || !there(filepath.Join(inner, "file")) {
		t.Fatal("it left what is beside, or entered the other device")
	}
	if info, err := os.Stat(filepath.Join(tree, "a")); err != nil || info.Mode().Perm() != 0o500 {
		t.Fatalf("the other device's folder is %v, %v", info.Mode(), err)
	}
	_ = os.Chmod(filepath.Join(tree, "a"), 0o700)
}

// What is mounted in a tree stays whole, a folder of the tree's own device
// mounted there too, at the tree's own place as below it.
func TestARemovalLeavesWhatIsMounted(t *testing.T) {
	for name, mount := range map[string]func(source, target string) error{
		"another device":  func(_, target string) error { return unix.Mount("tmpfs", target, "tmpfs", 0, "") },
		"the same device": func(source, target string) error { return unix.Mount(source, target, "", unix.MS_BIND, "") },
	} {
		for _, whole := range []bool{false, true} {
			tree, inner := held(t)
			source, at := filepath.Join(filepath.Dir(tree), "source"), inner
			if whole {
				at = tree
			}
			if err := os.Mkdir(source, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := mount(source, at); err != nil {
				if errors.Is(err, unix.EPERM) || errors.Is(err, unix.EACCES) {
					t.Skipf("needs to mount: %v", err)
				}
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = unix.Unmount(at, unix.MNT_DETACH) })
			sentinel := filepath.Join(at, "sentinel")
			if err := os.WriteFile(sentinel, nil, 0o600); err != nil {
				t.Fatal(err)
			}
			if err := RemovePath(tree, os.Getuid()); !errors.Is(err, errMounted) {
				t.Errorf("%s, whole %t: %v", name, whole, err)
			}
			if !there(sentinel) {
				t.Errorf("%s, whole %t: what is mounted was emptied", name, whole)
			}
			if !whole && there(filepath.Join(tree, "file")) {
				t.Errorf("%s: what is beside it stays", name)
			}
		}
	}
}
