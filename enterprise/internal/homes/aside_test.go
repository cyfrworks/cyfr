// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"errors"
	"maps"
	"os"
	"path/filepath"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A home's file is set aside with its journal, and what else is in its folder stays: what was fetched
// so far, and the blobs. It is in its place again as it was, or is deleted, and either may be asked
// for again and where nothing is aside.
func TestAHomesFileIsSetAsideWhole(t *testing.T) {
	row := store.Home{ID: "one", Folder: t.TempDir()}
	folder, h := filepath.Join(row.Folder, "home"), new(Host)
	has := func(when string, want map[string]string) {
		t.Helper()
		all, err := os.ReadDir(folder)
		if err != nil {
			t.Fatal(err)
		}
		got := map[string]string{}
		for _, one := range all {
			text, err := os.ReadFile(filepath.Join(folder, one.Name()))
			if err != nil {
				t.Fatal(err)
			}
			got[one.Name()] = string(text)
		}
		if !maps.Equal(got, want) {
			t.Errorf("%s: there is %q, and not %q", when, got, want)
		}
	}
	puts := func(name, text string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(folder, name), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	sets := func(want bool) {
		t.Helper()
		if is, err := h.SetsAside(row); err != nil || is != want {
			t.Errorf("one was set aside: %t, %v", is, err)
		}
	}
	does := func(err error) {
		t.Helper()
		if err != nil {
			t.Error(err)
		}
	}
	does(os.Mkdir(folder, 0o700))
	puts("home.db.pulled", "half")
	sets(false)
	does(errors.Join(h.Returns(row), h.Drops(row)))
	has("with no file here", map[string]string{"home.db.pulled": "half"})

	puts("home.db", "old")
	puts("home.db-wal", "old journal")
	was := map[string]string{"home.db.pulled": "half", "home.db": "old", "home.db-wal": "old journal"}
	aside := map[string]string{"home.db.pulled": "half", "home.db.aside": "old", "home.db-wal.aside": "old journal"}
	sets(true)
	has("aside", aside)
	sets(false)
	has("asked again", aside)
	does(h.Returns(row))
	has("in its place again", was)

	// The node ended between the two: the file is in its place, and is set aside with its journal still.
	does(os.Rename(filepath.Join(folder, "home.db-wal"), filepath.Join(folder, "home.db-wal.aside")))
	sets(true)
	has("cut off, and asked again", aside)

	// Another came to its place, which is what the home opens with. It is not written over by the old
	// one, and takes its place if it is set aside itself.
	puts("home.db", "new")
	does(h.Returns(row))
	has("with another here", map[string]string{"home.db.pulled": "half", "home.db": "new", "home.db.aside": "old", "home.db-wal.aside": "old journal"})
	sets(true)
	has("that one aside", map[string]string{"home.db.pulled": "half", "home.db.aside": "new"})
	does(h.Drops(row))
	has("deleted", map[string]string{"home.db.pulled": "half"})
	does(errors.Join(h.Drops(row), h.Returns(row)))
}
