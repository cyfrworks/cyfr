// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package residue_test

import (
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/mounttest"
	"github.com/cyfr/locus/keeper/internal/residue"
)

// deepTree makes, below path, a folder in a folder 60 times, a file in each,
// the uppermost shut to its owner, and more files in one than a removal reads
// at once. It answers the folder at each depth.
func deepTree(t *testing.T, path string) []string {
	t.Helper()
	var at []string
	for dir := path; len(at) < 60; dir = filepath.Join(dir, "d") {
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "file"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
		at = append(at, dir)
	}
	for i := range 2500 {
		if err := os.WriteFile(filepath.Join(at[40], "many-"+strconv.Itoa(i)), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return at
}

// However deep a tree is and however much one folder of it holds, it goes,
// and nothing beside it does.
func TestRemovePathTakesADeepTree(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "beside"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	at := deepTree(t, filepath.Join(root, "tree"))
	if err := os.Chmod(at[1], 0); err != nil {
		t.Fatal(err)
	}
	if err := residue.RemovePath(at[0], os.Getuid()); err != nil {
		t.Fatal(err)
	}
	if left, err := os.ReadDir(root); err != nil || len(left) != 1 || left[0].Name() != "beside" {
		t.Fatalf("after the removal there is %v, %v", left, err)
	}
}

// What a uid may not remove keeps nothing else of its tree: the rest goes,
// and the error names one such entry by where it is.
func TestRemovePathGoesOnPastWhatItCannotRemove(t *testing.T) {
	if os.Getuid() != 0 {
		t.Skip("needs root: another uid's folder in the tree")
	}
	root := t.TempDir()
	for _, dir := range []string{filepath.Dir(root), root} {
		if err := os.Chmod(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	const uid = 39301
	at := deepTree(t, filepath.Join(root, "tree"))
	var kept []string
	for _, depth := range []int{2, 50} {
		kept = append(kept, filepath.Join(at[depth], "another's", "kept"))
	}
	if err := filepath.WalkDir(root, func(path string, _ os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		return os.Lchown(path, uid, uid)
	}); err != nil {
		t.Fatal(err)
	}
	for _, path := range kept {
		if err := os.Mkdir(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	err := home.AsFileIDs(uid, uid, func() error { return residue.RemovePath(at[0], uid) })
	if err == nil || !strings.Contains(err.Error(), strconv.Quote(kept[0])) {
		t.Errorf("the removal answered %v, want it to name %s", err, kept[0])
	}
	var files []string
	if err := filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			files = append(files, filepath.Base(filepath.Dir(path))+"/"+d.Name())
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if len(files) != 2 || files[0] != "another's/kept" || files[1] != files[0] {
		t.Errorf("after the removal the tree holds %q, want the two another uid keeps", files)
	}
}

// What is mounted in a tree stays whole, a folder of the tree's own device
// mounted there too, at the tree's own place as below it; what is beside it goes.
func TestRemovePathLeavesWhatIsMounted(t *testing.T) {
	if !mounttest.Own(t) {
		return
	}
	for name, mount := range map[string]func(source, target string){
		"another device":  func(_, target string) { mounttest.Another(t, target) },
		"the same device": func(source, target string) { mounttest.Over(t, source, target) },
	} {
		for _, whole := range []bool{false, true} {
			root := t.TempDir()
			tree, source := filepath.Join(root, "tree"), filepath.Join(root, "source")
			at, beside := filepath.Join(tree, "a", "inner"), filepath.Join(tree, "file")
			if err := errors.Join(os.MkdirAll(at, 0o700), os.Mkdir(source, 0o700), os.WriteFile(beside, nil, 0o600)); err != nil {
				t.Fatal(err)
			}
			if whole {
				at = tree
			}
			mount(source, at)
			sentinel := filepath.Join(at, "sentinel")
			if err := os.WriteFile(sentinel, nil, 0o600); err != nil {
				t.Fatal(err)
			}
			if err := residue.RemovePath(tree, os.Getuid()); err == nil || !strings.Contains(err.Error(), "mounted") {
				t.Errorf("%s, whole %t: %v", name, whole, err)
			}
			if _, err := os.Lstat(sentinel); err != nil {
				t.Errorf("%s, whole %t: what is mounted was emptied: %v", name, whole, err)
			}
			if _, err := os.Lstat(beside); !whole && err == nil {
				t.Errorf("%s: what is beside it stays", name)
			}
		}
	}
}
