// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

const (
	aHome     = "abcdefghijklmnop"
	otherHome = "qrstuvwxyz234567"
)

// Two homes whose people have one athanor id have a kept root each, and nothing
// of the one is where the other's is; an athanor of no home is in the root itself.
func TestEachHomeHasAKeptRootOfItsOwn(t *testing.T) {
	k := Kept{Root: "/k"}
	a := Person("ath_1")
	for athanor, root := range map[string]string{"ath_1": "/k", locushomes.In(aHome, "ath_1"): "/k/" + aHome, locushomes.In(otherHome, "ath_1"): "/k/" + otherHome} {
		home, _ := locushomes.Of(athanor)
		got := []string{k.Of(home).Root, k.DiskPath(athanor), k.ImagePath(athanor), k.HomePath(athanor, "vlt_a"), k.WorkOf(athanor), k.SharedRoot(athanor), k.SharedOf(athanor, "x"), k.PacksOf(athanor)}
		disk := root + "/" + a
		want := []string{root, disk, disk + ".img", disk + "/programs/vlt_a", disk + "/work", disk + "/tmp", disk + "/tmp/x", root + "/.packs/" + a}
		if !slices.Equal(got, want) {
			t.Errorf("%s is kept at\n%q, want\n%q", athanor, got, want)
		}
		if !k.Holds(root) {
			t.Errorf("%s is no kept root", root)
		}
	}
	for _, root := range []string{"/", "/k/x", "/k/" + aHome + "/" + aHome, "/k/" + aHome + "/", "/o/" + aHome, "/k/" + a} {
		if k.Holds(root) {
			t.Errorf("%s is a kept root", root)
		}
	}
}

// The records of two homes are each in its own folder, naming its people as the
// home does, and are read back as what the people are called here. One kept
// home's id is each home's own, and a uid is one disk's, whichever home's.
func TestTheRecordsOfTwoHomesAreApart(t *testing.T) {
	k := keptOfMine(t, 4)
	mine, theirs := locushomes.In(aHome, "ath_1"), locushomes.In(otherHome, "ath_1")
	want := map[string]*Disk{}
	for i, athanor := range []string{mine, theirs, "ath_1"} {
		d := Disk{Athanor: athanor, Form: FormDirectory, UID: k.First + i, Homes: []string{"vlt_a"}}
		if err := k.WriteDisk(d); err != nil {
			t.Fatal(err)
		}
		want[athanor] = &d
		if got, err := k.ReadDisk(athanor); err != nil || !reflect.DeepEqual(got, &d) {
			t.Fatalf("%s's reads as %+v, %v", athanor, got, err)
		}
	}
	for _, home := range []string{aHome, otherHome} {
		raw, err := os.ReadFile(k.Of(home).recordPath(Person("ath_1")))
		if err != nil || !strings.Contains(string(raw), `"athanor":"ath_1"`) || strings.Contains(string(raw), home) {
			t.Errorf("the record in %s says %s, %v", home, raw, err)
		}
		info, err := os.Lstat(filepath.Join(k.Root, home))
		if err != nil || info.Mode() != KeptRootMode {
			t.Errorf("%s's folder is %v, %v", home, info, err)
		}
	}
	disks, refused, err := k.LoadDisks()
	if err != nil || len(refused) != 0 || !reflect.DeepEqual(disks, want) {
		t.Fatalf("read %v, refused %v, %v", disks, refused, err)
	}
	if err := k.RemoveDisk(mine); err != nil {
		t.Fatal(err)
	}
	if disks, _, err := k.LoadDisks(); err != nil || disks[mine] != nil || disks[theirs] == nil || disks["ath_1"] == nil {
		t.Fatalf("after the one's removal: %v, %v", disks, err)
	}
	// A kept home on two disks of one home, and a uid of two homes' disks.
	for name, d := range map[string]Disk{
		"a kept home": {Athanor: locushomes.In(otherHome, "ath_2"), Form: FormDirectory, UID: k.First, Homes: []string{"vlt_a"}},
		"a uid":       {Athanor: mine, Form: FormDirectory, UID: k.First + 1, Homes: []string{}},
	} {
		if err := k.WriteDisk(d); err != nil {
			t.Fatal(err)
		}
		if disks, _, err := k.LoadDisks(); !errors.Is(err, ErrBadRecord) || !strings.Contains(err.Error(), "both record") {
			t.Errorf("%s on two disks reads as %v, %v", name, disks, err)
		}
		if err := k.RemoveDisk(d.Athanor); err != nil {
			t.Fatal(err)
		}
	}
}

// A record that names an athanor of a home of its own is in no folder the keeper
// wrote it to: neither another home's, nor the root itself.
func TestARecordOfAnotherHomesPersonIsRefused(t *testing.T) {
	named := locushomes.In(otherHome, "ath_1")
	for _, home := range []string{"", aHome} {
		k := keptOfMine(t, 2)
		if err := k.WriteDisk(Disk{Athanor: calledHere(home, "ath_2"), Form: FormDirectory, UID: k.First + 1}); err != nil {
			t.Fatal(err)
		}
		text := `{"athanor":"` + named + `","form":"directory","uid":` + itoa(k.First) + `,"homes":[]}`
		if err := os.WriteFile(k.Of(home).recordPath(Person(named)), []byte(text), RecordMode); err != nil {
			t.Fatal(err)
		}
		if disks, _, err := k.LoadDisks(); !errors.Is(err, ErrBadRecord) || !strings.Contains(err.Error(), otherHome) {
			t.Errorf("in %q it reads as %v, %v", home, disks, err)
		}
		if err := k.WriteDisk(Disk{Athanor: locushomes.In(aHome, named), Form: FormDirectory, UID: k.First}); !errors.Is(err, ErrBadRecord) {
			t.Errorf("one is written: %v", err)
		}
	}
}

// What stands at the place of a home's folder and is not as the keeper makes it
// refuses that home's disks, and says why; another home's are read and written. A
// folder whose making was cut short is made again.
func TestAHomesFolderIsTheKeepersOwn(t *testing.T) {
	for name, stand := range map[string]func(path string) error{
		"a link": func(path string) error {
			to := path + "-to"
			if err := os.Mkdir(to, 0o700); err != nil {
				return err
			}
			if err := os.Chmod(to, KeptRootMode); err != nil {
				return err
			}
			return os.Symlink(to, path)
		},
		"a file":       func(path string) error { return os.WriteFile(path, nil, 0o600) },
		"another mode": func(path string) error { return os.Mkdir(path, 0o755) },
	} {
		t.Run(name, func(t *testing.T) {
			k := keptOfMine(t, 2)
			theirs := Disk{Athanor: locushomes.In(otherHome, "ath_1"), Form: FormDirectory, UID: k.First, Homes: []string{}}
			if err := k.WriteDisk(theirs); err != nil {
				t.Fatal(err)
			}
			if err := stand(k.Of(aHome).Root); err != nil {
				t.Fatal(err)
			}
			disks, refused, err := k.LoadDisks()
			if err != nil || len(disks) != 1 || disks[theirs.Athanor] == nil || len(refused) != 1 || !errors.Is(refused[aHome], ErrNotFolder) {
				t.Errorf("read %v, refused %v, %v", disks, refused, err)
			}
			if err := k.WriteDisk(Disk{Athanor: locushomes.In(aHome, "ath_1"), Form: FormDirectory, UID: k.First + 1}); !errors.Is(err, ErrNotFolder) {
				t.Errorf("a disk is recorded in it: %v", err)
			}
			if err := k.WriteDisk(theirs.With("vlt_a")); err != nil {
				t.Errorf("another home's is not recorded: %v", err)
			}
		})
	}
	k := keptOfMine(t, 1)
	if err := os.Mkdir(filepath.Join(k.Root, "."+aHome), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := k.MakeFolder(aHome); err != nil {
		t.Fatal(err)
	}
	if left, _ := os.ReadDir(k.Root); len(left) != 1 || k.CheckFolder(aHome) != nil {
		t.Errorf("the root holds %v, the folder %v", left, k.CheckFolder(aHome))
	}
}

// A uid that owns anything in a home's folder is taken, and a folder that cannot
// be read takes them all; what a link leads to is nobody's.
func TestAUIDIsTakenInEveryHomesFolder(t *testing.T) {
	k := keptOfMine(t, 2)
	if err := k.MakeFolder(aHome); err != nil {
		t.Fatal(err)
	}
	// Only what is in the folder is of the range: the folder itself is the
	// test's own uid's, as everything here is.
	taken := map[int]bool{}
	if homes, err := k.Of(aHome).owners(taken); err != nil || len(homes) != 0 || len(taken) != 0 {
		t.Fatalf("an empty folder holds %v of %v, %v", taken, homes, err)
	}
	if err := os.Mkdir(k.DiskPath(locushomes.In(aHome, "ath_1")), 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := k.Of(aHome).owners(taken); err != nil || !taken[k.First] {
		t.Fatalf("a disk's uid is not taken: %v, %v", taken, err)
	}
	if err := os.Symlink(k.Of(aHome).Root, k.Of(otherHome).Root); err != nil {
		t.Fatal(err)
	}
	if homes, err := k.owners(taken); err != nil || !slices.Equal(homes, []string{aHome}) {
		t.Fatalf("the homes with a folder are %v, %v", homes, err)
	}
	if os.Geteuid() == 0 {
		return // root reads every folder
	}
	if err := os.Chmod(k.Of(aHome).Root, 0); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(k.Of(aHome).Root, 0o700)
	if taken, err := k.Taken(t.TempDir()); !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("a folder that cannot be read took %v, %v", taken, err)
	}
}

// oneHome fills k's root as a Locus of one home alone may have it: two disks,
// one a folder and one an image, their records and their packs, what is on each
// disk being uids'. It answers what stands in it, by path.
func oneHome(t *testing.T, k Kept, uids [2]int) map[string]string {
	t.Helper()
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(k.WriteDisk(Disk{Athanor: "ath_1", Form: FormDirectory, UID: k.First, Homes: []string{"vlt_a"}}))
	must(k.WriteDisk(Disk{Athanor: "ath_2", Form: FormImage, UID: k.First + 1, Homes: []string{"vlt_b"}}))
	must(AsFileIDs(uids[0], uids[0], func() error {
		if err := os.MkdirAll(k.HomePath("ath_1", "vlt_a"), 0o700); err != nil {
			return err
		}
		return os.WriteFile(filepath.Join(k.HomePath("ath_1", "vlt_a"), "note"), []byte("kept"), 0o600)
	}))
	must(AsFileIDs(uids[1], uids[1], func() error { return os.WriteFile(k.ImagePath("ath_2"), []byte("image"), ImageMode) }))
	must(os.MkdirAll(k.PacksOf("ath_1"), 0o711))
	must(os.WriteFile(filepath.Join(k.PacksOf("ath_1"), "pack"), []byte("pack"), 0o444))
	return standing(t, k, k.Root, uids)
}

// standing is every file under dir, by its path there, with its owner and what it
// says, each read as whoever of uids may.
func standing(t *testing.T, k Kept, dir string, uids [2]int) map[string]string {
	t.Helper()
	out := map[string]string{}
	for _, uid := range []int{os.Geteuid(), uids[0], uids[1]} {
		err := AsFileIDs(uid, uid, func() error {
			return filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
				if err != nil {
					if errors.Is(err, fs.ErrPermission) {
						return nil
					}
					return err
				}
				if d.IsDir() {
					return nil
				}
				raw, err := os.ReadFile(path)
				if err != nil {
					return nil
				}
				info, err := d.Info()
				if err != nil {
					return err
				}
				at, _ := filepath.Rel(dir, path)
				out[at] = fmt.Sprintf("%d %s", info.Sys().(*syscall.Stat_t).Uid, raw)
				return nil
			})
		})
		if err != nil && !errors.Is(err, fs.ErrPermission) {
			t.Fatal(err)
		}
	}
	return out
}

// givesOneHome holds a root of one home, whose disks are uids', to be that home's
// whole once a start has given it: cut off before any of its moves, and begun
// again, as well as at once.
func givesOneHome(t *testing.T, kept func(t *testing.T) Kept, uids func(k Kept) [2]int) {
	const moves = 4 // the disk, the image, the packs and the records
	for cut := range moves + 1 {
		t.Run(fmt.Sprintf("cut off before move %d", cut), func(t *testing.T) {
			k := kept(t)
			of := uids(k)
			had := oneHome(t, k, of)
			if len(had) != 5 {
				t.Fatalf("the root holds %v", had)
			}
			left := cut
			moveEntry = func(from, to string) error {
				if left--; left < 0 {
					return errors.New("cut off")
				}
				if filepath.Base(from) == DisksDir && left != cut-moves {
					t.Errorf("the records go with %d moves done", cut-left-1)
				}
				return os.Rename(from, to)
			}
			moved, err := k.GiveOneHome([]string{aHome})
			moveEntry = os.Rename
			if (err == nil) != (cut == moves) {
				t.Fatalf("cut off, it moved %d, %v", moved, err)
			}
			moved, err = k.GiveOneHome([]string{aHome})
			if err != nil || moved != moves-cut {
				t.Fatalf("begun again it moved %d, %v", moved, err)
			}
			if got := standing(t, k, k.Of(aHome).Root, of); !reflect.DeepEqual(got, had) {
				t.Errorf("the home's folder holds %v, want %v", got, had)
			}
			disks, refused, err := k.LoadDisks()
			if err != nil || len(refused) != 0 || len(disks) != 2 {
				t.Fatalf("its records read as %v, %v, %v", disks, refused, err)
			}
			if d := disks[locushomes.In(aHome, "ath_1")]; d == nil || d.UID != k.First || !d.Holds("vlt_a") {
				t.Errorf("the disk reads as %+v", d)
			}
			if left, _ := os.ReadDir(k.Root); len(left) != 1 {
				t.Errorf("the root holds %v", left)
			}
			if moved, err := k.GiveOneHome([]string{aHome, otherHome}); err != nil || moved != 0 {
				t.Errorf("a root whose homes have folders is moved: %d, %v", moved, err)
			}
		})
	}
}

// The disks, records and packs that stand in the root itself are the one known
// home's, whole, however often a start that gives it them is cut off.
func TestARootOfOneHomeIsThatHomes(t *testing.T) {
	givesOneHome(t, func(t *testing.T) Kept { return keptOfMine(t, 2) }, func(k Kept) [2]int { return [2]int{k.First, k.First} })
}

// The keeper moves them with the capabilities it has and no more, none of them
// over files: a disk's folder goes by its owner's leave.
func TestARootOfOneHomeIsMovedByAKeeperWithNoCapabilityOverFiles(t *testing.T) {
	if os.Getuid() != 0 {
		t.Skip("disks of uids of their own: needs root")
	}
	const as = "CYFR_TEST_AS_KEEPER"
	switch os.Getenv(as) {
	case "":
		// The bounding set is a thread's, and what it executes has no more.
		cmd := exec.Command("/proc/self/exe", "-test.run=^"+t.Name()+"$", "-test.v")
		cmd.Env = append(os.Environ(), as+"=drop")
		out, err := cmd.CombinedOutput()
		if err != nil || !strings.Contains(string(out), "--- PASS: "+t.Name()+"/") {
			t.Fatalf("as the keeper: %v\n%s", err, out)
		}
		return
	case "drop":
		runtime.LockOSThread()
		for c := 0; c <= unix.CAP_LAST_CAP; c++ {
			if c == unix.CAP_SETUID || c == unix.CAP_SETGID || c == unix.CAP_KILL {
				continue
			}
			if err := unix.Prctl(unix.PR_CAPBSET_DROP, uintptr(c), 0, 0, 0); err != nil && !errors.Is(err, unix.EINVAL) {
				t.Fatal(err)
			}
		}
		t.Setenv(as, "keeper")
		t.Fatal(syscall.Exec("/proc/self/exe", os.Args, os.Environ()))
	}
	status, err := os.ReadFile("/proc/self/status")
	if err != nil || !strings.Contains(string(status), "CapEff:\t00000000000000e0") {
		t.Fatalf("the test does not hold what the keeper does: %v", err)
	}
	root := t.TempDir()
	for dir := root; dir != os.TempDir(); dir = filepath.Dir(dir) {
		if err := os.Chmod(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	n := 0
	givesOneHome(t, func(t *testing.T) Kept {
		n++
		k := Kept{Root: filepath.Join(root, itoa(n)), First: 40001, Last: 40009}
		if err := os.Mkdir(k.Root, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(k.Root, KeptRootMode); err != nil {
			t.Fatal(err)
		}
		return k
	}, func(k Kept) [2]int { return [2]int{k.First, k.First + 1} })
	// Its folders are their uids', which this process may not take away: what is
	// left of them goes with the container it runs in.
	for i := range n {
		for _, uid := range []int{40001, 40002} {
			_ = AsFileIDs(uid, uid, func() error {
				k := Kept{Root: filepath.Join(root, itoa(i+1))}
				_ = os.RemoveAll(k.DiskPath(locushomes.In(aHome, "ath_1")))
				return os.RemoveAll(k.ImagePath(locushomes.In(aHome, "ath_2")))
			})
		}
	}
}

// Nobody can say whose a root of one home is where no home is known, or more than
// one: nothing is moved, and why is said. A root with nothing in it but empty
// folders is nobody's, and one that has its own is not written over.
func TestARootOfOneHomeIsGivenToNoOther(t *testing.T) {
	for _, homes := range [][]string{nil, {aHome, otherHome}} {
		k := keptOfMine(t, 2)
		had := oneHome(t, k, [2]int{k.First, k.First})
		if _, err := k.GiveOneHome(homes); err == nil || !strings.Contains(err.Error(), fmt.Sprintf("%d homes are known", len(homes))) {
			t.Errorf("with the homes %v: %v", homes, err)
		}
		if got := standing(t, k, k.Root, [2]int{k.First, k.First}); !reflect.DeepEqual(got, had) {
			t.Errorf("it was refused, and holds %v", got)
		}
	}
	k := keptOfMine(t, 2)
	for _, dir := range []string{DisksDir, PacksDir} {
		if err := os.Mkdir(filepath.Join(k.Root, dir), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if moved, err := k.GiveOneHome(nil); err != nil || moved != 0 {
		t.Errorf("a root of empty folders: %d, %v", moved, err)
	}
	of := [2]int{k.First, k.First}
	oneHome(t, k, of)
	image := k.ImagePath(locushomes.In(aHome, "ath_2"))
	if err := k.MakeFolder(aHome); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(image, []byte("the home's own"), ImageMode); err != nil {
		t.Fatal(err)
	}
	if _, err := k.GiveOneHome([]string{aHome}); err == nil || !strings.Contains(err.Error(), image) {
		t.Errorf("over an image that stands: %v", err)
	}
	if raw, _ := os.ReadFile(image); string(raw) != "the home's own" {
		t.Errorf("it was written over: %q", raw)
	}
	if _, err := os.Lstat(filepath.Join(k.Root, DisksDir)); err != nil {
		t.Errorf("its records went before all it recorded had: %v", err)
	}
}
