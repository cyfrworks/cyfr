// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"
)

// A person's disk is named by the SHA-256 of their athanor's id, its homes
// under programs/ and its work folder beside them; a home is valid only on
// a disk directly under the root, with that disk's work folder.
func TestADisksPathsAreItsAthanors(t *testing.T) {
	if got := Person("ath_1"); !personPattern.MatchString(got) {
		t.Fatalf("person %q", got)
	}
	if Person("a/b") == Person("a") || strings.Contains(Person("a/b"), "/") {
		t.Fatal("an athanor with a slash names a folder of its own")
	}
	k := Kept{Root: "/k"}
	a := Person("ath_1")
	if k.DiskPath("ath_1") != "/k/"+a || k.HomePath("ath_1", "vlt_a") != "/k/"+a+"/programs/vlt_a" || k.WorkOf("ath_1") != "/k/"+a+"/work" {
		t.Fatalf("paths %s %s %s", k.DiskPath("ath_1"), k.HomePath("ath_1", "vlt_a"), k.WorkOf("ath_1"))
	}
	if err := k.ValidateHome(k.HomePath("ath_1", "vlt_a"), k.WorkOf("ath_1")); err != nil {
		t.Fatal(err)
	}
	for home, work := range map[string]string{
		"/k/vlt_a":                      k.WorkOf("ath_1"),
		k.HomePath("ath_1", "vlt_a"):    k.WorkOf("ath_2"),
		k.HomePath("ath_1", ".x"):       k.WorkOf("ath_1"),
		"/k/" + a + "/work/vlt_a":       k.WorkOf("ath_1"),
		"/k/x/programs/vlt_a":           "/k/x/work",
		"/o/" + a + "/programs/vlt_a":   "/o/" + a + "/work",
		"/k/d/" + a + "/programs/vlt_a": "/k/d/" + a + "/work",
	} {
		if err := k.ValidateHome(home, work); err == nil {
			t.Errorf("%s with %s accepted", home, work)
		}
	}
}

// A record is written whole and read back as written; its homes are kept
// in byte order, a home added once; the records' folder is the keeper's
// own, made with the first record, and what a write left half done is removed.
func TestADisksRecordIsWrittenWholeAndReadBack(t *testing.T) {
	k := keptOfMine(t, 4)
	disks, _, err := k.LoadDisks()
	if err != nil || len(disks) != 0 {
		t.Fatalf("an empty root: %v %v", disks, err)
	}
	if left, err := os.ReadDir(k.Root); err != nil || len(left) != 0 {
		t.Fatalf("the reading of an empty root left %v in it, %v", left, err)
	}
	d := Disk{Athanor: "family@example/a", Form: FormDirectory, UID: k.First + 1, Homes: []string{}}
	d = d.With("vlt_b").With("vlt_a").With("vlt_b")
	if !reflect.DeepEqual(d.Homes, []string{"vlt_a", "vlt_b"}) || !d.Holds("vlt_a") || d.Holds("vlt_c") {
		t.Fatalf("homes %v", d.Homes)
	}
	if err := k.WriteDisk(d); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Lstat(filepath.Join(k.Root, DisksDir)); err != nil || info.Mode() != DisksDirMode {
		t.Fatalf("the records' folder: %v %v", info, err)
	}
	if err := k.WriteDisk(Disk{Athanor: "ath_2", Form: FormDirectory, UID: k.First}); err != nil {
		t.Fatal(err)
	}
	half := filepath.Join(k.Root, DisksDir, "."+Person("ath_3")+".json.123")
	if err := os.WriteFile(half, []byte("{"), RecordMode); err != nil {
		t.Fatal(err)
	}
	disks, _, err = k.LoadDisks()
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]*Disk{"family@example/a": &d, "ath_2": {Athanor: "ath_2", Form: FormDirectory, UID: k.First, Homes: []string{}}}
	if !reflect.DeepEqual(disks, want) {
		t.Fatalf("read %+v, want %+v", disks, want)
	}
	if _, err := os.Lstat(half); !os.IsNotExist(err) {
		t.Fatalf("a half-written record was left: %v", err)
	}
	if err := k.WriteDisk(d.Without("vlt_a")); err != nil {
		t.Fatal(err)
	}
	if disks, _, err = k.LoadDisks(); err != nil || !reflect.DeepEqual(disks["family@example/a"].Homes, []string{"vlt_b"}) {
		t.Fatalf("after a removal: %+v %v", disks, err)
	}
	// A disk retired whole leaves no record, and its removal twice is none.
	for range 2 {
		if err := k.RemoveDisk("family@example/a"); err != nil {
			t.Fatal(err)
		}
	}
	if disks, _, err = k.LoadDisks(); err != nil || disks["family@example/a"] != nil || disks["ath_2"] == nil {
		t.Fatalf("after a disk's removal: %+v %v", disks, err)
	}
}

// The keeper does not start over a record it cannot trust, and says which
// file it is: one of another
// mode, a link, one naming another athanor than its name, of another form,
// of a uid outside the range, with its homes out of order, or two records
// sharing a home or a uid.
func TestARecordTheKeeperCannotTrustIsRefused(t *testing.T) {
	cases := map[string]func(k Kept, dir string) error{
		"another mode": func(k Kept, dir string) error {
			return os.Chmod(k.recordPath(Person("ath_1")), 0o644)
		},
		"a link": func(k Kept, dir string) error {
			p := k.recordPath(Person("ath_1"))
			if err := os.Rename(p, p+"x"); err != nil {
				return err
			}
			return os.Symlink(p+"x", p)
		},
		"another athanor's name": func(k Kept, dir string) error {
			return os.Rename(k.recordPath(Person("ath_1")), k.recordPath(Person("ath_9")))
		},
		"a name that is no athanor's": func(k Kept, dir string) error {
			return os.WriteFile(filepath.Join(dir, "x.json"), []byte("{}"), RecordMode)
		},
		"another form": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"volume","uid":`+itoa(k.First)+`,"homes":[]}`), RecordMode)
		},
		"a uid outside the range": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"directory","uid":`+itoa(k.Last+1)+`,"homes":[]}`), RecordMode)
		},
		"homes out of order": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"directory","uid":`+itoa(k.First)+`,"homes":["b","a"]}`), RecordMode)
		},
		"an unknown member": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"directory","uid":`+itoa(k.First)+`,"homes":[],"x":1}`), RecordMode)
		},
		"a never-kept disk that holds a home": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"image","uid":`+itoa(k.First)+`,"homes":["vlt_a"],"unkept":true}`), RecordMode)
		},
		"a never-kept disk of the directory form": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"directory","uid":`+itoa(k.First)+`,"homes":[],"unkept":true}`), RecordMode)
		},
		"an incarnation that is none": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"image","uid":`+itoa(k.First)+`,"homes":[],"incarnation":"x"}`), RecordMode)
		},
		"an incarnation of a disk of the directory form": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"directory","uid":`+itoa(k.First)+`,"homes":[],"incarnation":"`+strings.Repeat("a", 32)+`"}`), RecordMode)
		},
		"a checkpoint of a disk with no incarnation": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"image","uid":`+itoa(k.First)+`,"homes":[],"checkpoint":1}`), RecordMode)
		},
		"no checkpoint, resumable": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"image","uid":`+itoa(k.First)+`,"homes":[],"incarnation":"`+strings.Repeat("a", 32)+`","resumable":true}`), RecordMode)
		},
		"a checkpoint resumable of a disk being removed": func(k Kept, dir string) error {
			return os.WriteFile(k.recordPath(Person("ath_1")), []byte(`{"athanor":"ath_1","form":"image","uid":`+itoa(k.First)+`,"homes":[],"incarnation":"`+strings.Repeat("a", 32)+`","checkpoint":1,"resumable":true,"removing":true}`), RecordMode)
		},
		"a home on two disks": func(k Kept, dir string) error {
			return k.WriteDisk(Disk{Athanor: "ath_2", Form: FormDirectory, UID: k.First + 1, Homes: []string{"vlt_a"}})
		},
		"a uid of two disks": func(k Kept, dir string) error {
			return k.WriteDisk(Disk{Athanor: "ath_2", Form: FormDirectory, UID: k.First, Homes: []string{}})
		},
	}
	for name, spoil := range cases {
		t.Run(name, func(t *testing.T) {
			k := keptOfMine(t, 4)
			if _, _, err := k.LoadDisks(); err != nil {
				t.Fatal(err)
			}
			if err := k.WriteDisk(Disk{Athanor: "ath_1", Form: FormDirectory, UID: k.First, Homes: []string{"vlt_a"}}); err != nil {
				t.Fatal(err)
			}
			if err := spoil(k, filepath.Join(k.Root, DisksDir)); err != nil {
				t.Fatal(err)
			}
			disks, _, err := k.LoadDisks()
			if err == nil {
				t.Fatalf("read %+v", disks)
			}
			// The refusal names the record's file, which its operator removes.
			if !strings.Contains(err.Error(), filepath.Join(k.Root, DisksDir)+"/") {
				t.Fatalf("the refusal names no record's file: %v", err)
			}
		})
	}
	// A records' folder that is not the keeper's own is refused too.
	k := keptOfMine(t, 1)
	if err := os.Mkdir(filepath.Join(k.Root, DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(k.Root, DisksDir), 0o755); err != nil {
		t.Fatal(err)
	}
	if _, _, err := k.LoadDisks(); !errors.Is(err, ErrBadRecord) {
		t.Fatalf("a records' folder of mode 0755: %v", err)
	}
}

func itoa(n int) string { return strconv.Itoa(n) }

// A disk's incarnation, its last checkpoint's sequence and that it may be
// resumed read back as written, through every change of its homes.
func TestADisksCheckpointIsItsRecords(t *testing.T) {
	k := keptOfMine(t, 4)
	if _, _, err := k.LoadDisks(); err != nil {
		t.Fatal(err)
	}
	d := Disk{Athanor: "ath_1", Form: FormImage, UID: k.First, Homes: []string{}, Incarnation: strings.Repeat("0a", 16), Checkpoint: 7, Resumable: true}
	d = d.With("vlt_a").With("vlt_b").Without("vlt_a")
	if err := k.WriteDisk(d); err != nil {
		t.Fatal(err)
	}
	got, err := k.ReadDisk("ath_1")
	if err != nil || got.Incarnation != d.Incarnation || got.Checkpoint != 7 || !got.Resumable || !got.Holds("vlt_b") {
		t.Fatalf("read back %+v, %v", got, err)
	}
}

// A disk made for a scratch session's first spawn is marked as never kept,
// its record says so as it reads back, and the first home it holds clears
// the mark for good; a record without the member reads as kept.
func TestANeverKeptDisksMarkIsItsRecordsAndGoesWithItsFirstHome(t *testing.T) {
	k := keptOfMine(t, 4)
	if _, _, err := k.LoadDisks(); err != nil {
		t.Fatal(err)
	}
	d := Disk{Athanor: "ath_1", Form: FormImage, UID: k.First, Homes: []string{}, Unkept: true}
	if err := k.WriteDisk(d); err != nil {
		t.Fatal(err)
	}
	if got, err := k.ReadDisk("ath_1"); err != nil || !got.Unkept {
		t.Fatalf("a never-kept disk read back as %+v, %v", got, err)
	}
	kept := d.With("vlt_a")
	if kept.Unkept || kept.Without("vlt_a").Unkept {
		t.Fatal("a disk that held a home is still marked as never kept")
	}
	if err := k.WriteDisk(kept.Without("vlt_a")); err != nil {
		t.Fatal(err)
	}
	if got, err := k.ReadDisk("ath_1"); err != nil || got.Unkept {
		t.Fatalf("a disk whose home went read back as %+v, %v: want kept", got, err)
	}
	if err := os.WriteFile(k.recordPath(Person("ath_2")), []byte(`{"athanor":"ath_2","form":"image","uid":`+itoa(k.First+1)+`,"homes":[]}`), RecordMode); err != nil {
		t.Fatal(err)
	}
	if got, err := k.ReadDisk("ath_2"); err != nil || got.Unkept {
		t.Fatalf("a record with no mark read as %+v, %v: want kept", got, err)
	}
}

// A disk's removal mark is its record's, read back by every start: a
// change of its homes keeps it, and a record without it is not being
// removed.
func TestADisksRemovalMarkIsItsRecordsAndOutlivesItsChanges(t *testing.T) {
	k := keptOfMine(t, 4)
	if _, _, err := k.LoadDisks(); err != nil {
		t.Fatal(err)
	}
	d := Disk{Athanor: "ath_1", Form: FormDirectory, UID: k.First, Homes: []string{"vlt_a", "vlt_b"}, Removing: true}
	if err := k.WriteDisk(d.Without("vlt_a")); err != nil {
		t.Fatal(err)
	}
	disks, _, err := k.LoadDisks()
	if err != nil || !disks["ath_1"].Removing || !slices.Equal(disks["ath_1"].Homes, []string{"vlt_b"}) {
		t.Fatalf("a marked disk read back as %+v, %v", disks["ath_1"], err)
	}
	if !d.With("vlt_c").Removing {
		t.Fatal("a home's change cleared the removal mark")
	}
	if err := k.WriteDisk(Disk{Athanor: "ath_2", Form: FormImage, UID: k.First + 1, Homes: []string{}}); err != nil {
		t.Fatal(err)
	}
	if got, err := k.ReadDisk("ath_2"); err != nil || got.Removing {
		t.Fatalf("a record with no mark read as %+v, %v", got, err)
	}
	if err := k.RemoveDisk("ath_1"); err != nil {
		t.Fatal(err)
	}
	if _, err := k.ReadDisk("ath_1"); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("the removed record reads %v", err)
	}
}

// A record of no disk (FormNone, NoDisk) is a removal's mark alone: it
// reads back marked, with no uid and no home, beside other such records
// and a disk of the range's first uid; one unmarked, given a uid or a home,
// or the never-kept mark is refused before it is written, and read as no
// record the keeper writes.
func TestARecordOfNoDiskIsOnlyEverAMark(t *testing.T) {
	k := keptOfMine(t, 4)
	if _, _, err := k.LoadDisks(); err != nil {
		t.Fatal(err)
	}
	for _, a := range []string{"ath_1", "ath_2"} {
		if err := k.WriteDisk(NoDisk(a)); err != nil {
			t.Fatal(err)
		}
	}
	if err := k.WriteDisk(Disk{Athanor: "ath_3", Form: FormImage, UID: k.First, Homes: []string{}}); err != nil {
		t.Fatal(err)
	}
	disks, _, err := k.LoadDisks()
	if err != nil || len(disks) != 3 {
		t.Fatalf("records of no disk beside a disk read as %v, %v", disks, err)
	}
	if d := disks["ath_1"]; d.Form != FormNone || !d.Removing || d.UID != 0 || len(d.Homes) != 0 {
		t.Fatalf("a record of no disk read back as %+v", d)
	}
	unmarked := NoDisk("ath_4")
	unmarked.Removing = false
	given := NoDisk("ath_4")
	given.UID = k.Last
	holding := NoDisk("ath_4").With("vlt_a")
	holding.Removing = true
	unkept := NoDisk("ath_4")
	unkept.Unkept = true
	for name, d := range map[string]Disk{"unmarked": unmarked, "given a uid": given, "holding a home": holding, "never kept": unkept} {
		if err := k.WriteDisk(d); !errors.Is(err, ErrBadRecord) {
			t.Fatalf("a record of no disk %s was written: %v", name, err)
		}
		data, _ := json.Marshal(d)
		if err := os.WriteFile(k.recordPath(Person("ath_4")), data, RecordMode); err != nil {
			t.Fatal(err)
		}
		if _, err := k.ReadDisk("ath_4"); !errors.Is(err, ErrBadRecord) {
			t.Fatalf("a record of no disk %s read back: %v", name, err)
		}
		if err := os.Remove(k.recordPath(Person("ath_4"))); err != nil {
			t.Fatal(err)
		}
	}
}

// What is set apart in a kept root is its records', its packs' and each
// person's disk, in the root and in each home's folder there, and nothing of
// that name elsewhere.
func TestWhatIsSetApartInAKeptRoot(t *testing.T) {
	const theirs = "abcdefghijklmnop"
	k := Kept{Root: "/kept", First: 1, Last: 2}
	of := k.Of(theirs)
	if !k.Holds(of.Root) {
		t.Fatalf("%s is no home's folder", of.Root)
	}
	for path, want := range map[string]bool{
		k.Root + "/.packs": true, k.Root + "/.disks": true, of.Root + "/.packs": true, of.Root + "/.disks": true,
		k.DiskPath("ath_a"): true, of.DiskPath("ath_a"): true,
		of.Root: false, k.DiskPath("ath_a") + "/.packs": false, "/other/" + Person("ath_a"): false, of.Root + "/.packs/.packs": false, "/other/.packs": false,
	} {
		if k.Apart(path) != want {
			t.Errorf("%s is set apart: %v, want %v", path, !want, want)
		}
	}
}
