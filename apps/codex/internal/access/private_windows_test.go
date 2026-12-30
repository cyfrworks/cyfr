// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"
)

// A file of the engine's own, and .env as it is edited, are this account's alone
// from their first byte in a folder every account may read; one for others takes
// its folder's list, and an edit keeps .env as shut as it was.
func TestPrivateFilesAreMadeAndKeptPrivate(t *testing.T) {
	dir := t.TempDir()
	if err := give(dir, "D:(A;OICI;FA;;;WD)"); err != nil {
		t.Fatal(err)
	}
	f, err := CreatePrivate(dir, ".x.tmp-*")
	if err != nil {
		t.Fatal(err)
	}
	if err := OthersOpen(f.Name()); err != nil {
		t.Errorf("before its first byte: %v", err)
	}
	f.Close()
	env := filepath.Join(dir, ".env")
	for range 2 {
		if err := EditEnvFile(env, map[string]string{"CYFR_PORT": "4000"}, nil); err != nil {
			t.Fatal(err)
		}
		if err := OthersOpen(env); err != nil {
			t.Errorf(".env: %v", err)
		}
	}
	open := filepath.Join(dir, "open")
	if err := writeDurable(open, []byte("x"), 0o644, nil); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(open); err != nil || OthersOpen(open) == nil || ModeOf(open, info) != 0o644 || ModeOf(env, info) != 0o600 {
		t.Errorf("a file for others is shut, or its mode is not said (%v)", err)
	}
	// An edit leaves .env open to whom it was, another account among them.
	list := ListFor(0o600) + "(A;;FR;;;BG)"
	if err := GiveList(env, list); err != nil {
		t.Fatal(err)
	}
	if err := EditEnvFile(env, map[string]string{"CYFR_PORT": "4001"}, nil); err != nil {
		t.Fatal(err)
	}
	if now, err := ListOf(env); err != nil || Effective(now) != Effective(list) || !Shut(now) {
		t.Errorf("after an edit .env is open to %s (%v)", now, err)
	}
}

// A file is given a name where nothing is at it, and none that is there is lost.
func TestAFileIsPlacedOverNoOther(t *testing.T) {
	dir := t.TempDir()
	from, to := filepath.Join(dir, "from"), filepath.Join(dir, "to")
	for i, want := range []error{nil, fs.ErrExist} {
		if err := os.WriteFile(from, []byte{'a' + byte(i)}, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := PlaceFile(from, to); !errors.Is(err, want) || want == nil && err != nil {
			t.Fatalf("answered %v, want %v", err, want)
		}
		if got, err := os.ReadFile(to); err != nil || string(got) != "a" {
			t.Errorf("it holds %q (%v)", got, err)
		}
	}
}
