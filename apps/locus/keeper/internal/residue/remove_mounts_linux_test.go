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
	mount, err := MountOf(fd, "")
	if err != nil {
		t.Fatal(err)
	}
	// One of the same device on another mount is no more its own than one of
	// another device.
	for _, r := range []removal{{dev: uint64(st.Dev), mount: mount + 1, top: fd}, {dev: uint64(st.Dev) + 1, mount: mount, top: fd}} {
		if _, err := unix.Seek(fd, 0, unix.SEEK_SET); err != nil {
			t.Fatal(err)
		}
		if first := r.contents(fd, 0); first == nil || !errors.Is(first, errMounted) || first.Path != "a" {
			t.Fatalf("it answers %v", first)
		}
	}
	if there(filepath.Join(tree, "file")) || !there(filepath.Join(inner, "file")) {
		t.Fatal("it left what is beside, or entered the other device")
	}
	if info, err := os.Stat(filepath.Join(tree, "a")); err != nil || info.Mode().Perm() != 0o500 {
		t.Fatalf("the other device's folder is %v, %v", info.Mode(), err)
	}
	_ = os.Chmod(filepath.Join(tree, "a"), 0o700)
}
