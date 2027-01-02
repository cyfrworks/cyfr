// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusdir

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// key is a Locus's, by a letter that is in it, and isLoci what a Locus says of itself.
func key(letter string) string { return strings.Repeat(letter, 42) + "A" }

func isLoci(name, letter string) string {
	return fmt.Sprintf(`{"loci":{%q:{"tls_key":%q}},"v":1}`, name, key(letter))
}

// home is a folder as a home's is, the Loci that its teller knows by it, and what was
// written down.
func home(t *testing.T, own string) (string, *Loci, *strings.Builder) {
	t.Helper()
	folder, wrote := filepath.Join(t.TempDir(), "home"), new(strings.Builder)
	if err := os.Mkdir(folder, 0o711); err != nil {
		t.Fatal(err)
	}
	l, err := BeginLoci(folder, func() string { return own }, slog.New(slog.NewTextHandler(wrote, nil)))
	if err != nil {
		t.Fatal(err)
	}
	return folder, l, wrote
}

// saysThat fails unless the file in the folder is that, or is not there where it is nothing,
// and nothing else is in the folder.
func saysThat(t *testing.T, what, folder, want string) {
	t.Helper()
	text, err := os.ReadFile(filepath.Join(folder, homes.LociFile))
	if errors.Is(err, fs.ErrNotExist) {
		err = nil
	}
	if err != nil || string(text) != want {
		t.Errorf("%s: it says %q, %v, and not %q", what, text, err, want)
	}
	all, err := os.ReadDir(folder)
	if err != nil || len(all) > 1 || want == "" && len(all) > 0 {
		t.Errorf("%s: there is %v, %v", what, all, err)
	}
	if want != "" {
		if about, err := os.Lstat(filepath.Join(folder, homes.LociFile)); err != nil || about.Mode() != 0o444 {
			t.Errorf("%s: it has mode %v, %v", what, about, err)
		}
	}
}

// What a teller reads is one file in one form, as contracts/vectors/locus_homes.json has
// one of two Loci.
func TestTheLociOfAHomeAreSaidInTheFormThatATellerReads(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/locus_homes.json")
	if err != nil {
		t.Fatal(err)
	}
	var c struct {
		Public []struct{ Text string }
	}
	if err := json.Unmarshal(text, &c); err != nil || len(c.Public) < 2 {
		t.Fatal(err)
	}
	mine, both := c.Public[0].Text, c.Public[1].Text
	theirs := both[:strings.Index(both, `,"loc_c56`)] + `},"v":1}`
	if !IsIdentities(theirs) {
		t.Fatalf("%s names nobody", theirs)
	}
	// Whatever this process's own mask is.
	defer syscall.Umask(syscall.Umask(0o077))
	folder, l, _ := home(t, mine)
	saysThat(t, "its own Locus alone", folder, mine)
	if err := l.Place("k", theirs); err != nil {
		t.Error(err)
	}
	saysThat(t, "with another node's", folder, both)
	if err := l.Own(func() string { return "" }); err != nil {
		t.Error(err)
	}
	saysThat(t, "with the other's alone", folder, theirs)
	if err := l.Leave("k"); err != nil {
		t.Error(err)
	}
	saysThat(t, "with nobody's", folder, "")
}

func TestTheLociOfAHomeAreThoseOfWhereItIs(t *testing.T) {
	own, a, b := isLoci("loc_own", "o"), isLoci("loc_a", "a"), isLoci("loc_b", "b")
	folder, l, _ := home(t, "")
	saysThat(t, "nobody", folder, "")
	does := func(err error) {
		t.Helper()
		if err != nil {
			t.Error(err)
		}
	}
	does(l.Place("k1", a))
	does(l.Place("k2", b))
	does(l.Own(func() string { return own }))
	all, err := merged("", map[string]string{"1": own, "2": a, "3": b})
	does(err)
	saysThat(t, "all three", folder, all)
	// The same again changes nothing on the disk.
	was, err := os.Stat(filepath.Join(folder, homes.LociFile))
	does(err)
	does(errors.Join(l.Place("k1", a), l.Own(func() string { return own }), l.Leave("k3")))
	if is, err := os.Stat(filepath.Join(folder, homes.LociFile)); err != nil || !os.SameFile(was, is) {
		t.Errorf("it was written again: %v", err)
	}
	// A node whose Locus is another by now is known by that.
	does(l.Place("k1", isLoci("loc_a", "c")))
	does(l.Leave("k2"))
	does(l.Own(func() string { return "" }))
	saysThat(t, "one that is another by now", folder, isLoci("loc_a", "c"))
	does(l.End())
	saysThat(t, "it has closed", folder, "")
	if err := l.Place("k1", a); err == nil {
		t.Error("a home that has closed is given a Locus")
	}
	does(errors.Join(l.Own(func() string { return own }), l.Leave("k1"), l.End()))
	saysThat(t, "after that", folder, "")
}

// Two that have one name by two keys are never one, and neither takes the other's place.
func TestALocusThatHasTheNameOfAnotherIsRefused(t *testing.T) {
	own := isLoci("loc_own", "o")
	folder, l, _ := home(t, own)
	if err := l.Place("k1", isLoci("loc_own", "x")); !errors.Is(err, ErrTwo) {
		t.Errorf("the node's own name: %v", err)
	}
	saysThat(t, "the node's own name", folder, own)
	if err := errors.Join(l.Own(func() string { return "" }), l.Place("k1", isLoci("loc_a", "a"))); err != nil {
		t.Error(err)
	}
	if err := l.Place("k2", isLoci("loc_a", "x")); !errors.Is(err, ErrTwo) {
		t.Errorf("another node's name: %v", err)
	}
	saysThat(t, "another node's name", folder, isLoci("loc_a", "a"))
	// The same Locus twice is one.
	if err := l.Place("k2", isLoci("loc_a", "a")); err != nil {
		t.Error(err)
	}
	saysThat(t, "the same", folder, isLoci("loc_a", "a"))
	// The node's own comes to say so of itself: nobody has the name then.
	if err := errors.Join(l.Place("k3", isLoci("loc_b", "b")), l.Own(func() string { return isLoci("loc_a", "y") })); err != nil {
		t.Error(err)
	}
	saysThat(t, "the node's own says so", folder, isLoci("loc_b", "b"))
}

func TestAHomeHasNoMoreLociThanItsTellerReads(t *testing.T) {
	folder, l, wrote := home(t, "")
	for i := range mostLoci {
		if err := l.Place(fmt.Sprint(i), isLoci(fmt.Sprintf("loc_%064d", i), "a")); err != nil {
			t.Fatal(err)
		}
	}
	all, err := os.ReadFile(filepath.Join(folder, homes.LociFile))
	if err != nil || len(all) > mostText || !IsIdentities(string(all)) {
		t.Errorf("it is of %d bytes, %v", len(all), err)
	}
	if err := l.Place("more", isLoci("loc_more", "a")); !errors.Is(err, errMany) {
		t.Errorf("one more: %v", err)
	}
	saysThat(t, "one more", folder, string(all))
	if err := l.Own(func() string { return isLoci("loc_own", "o") }); err != nil || !strings.Contains(wrote.String(), "too many Loci") {
		t.Errorf("the node's own: %v, %s", err, wrote)
	}
	saysThat(t, "the node's own", folder, string(all))
}

// What was there before the home opened says nothing, whatever it is and wherever it
// leads, and where it stays the home does not open.
func TestWhatAnOpeningBeforeLeftSaysNothing(t *testing.T) {
	elsewhere := filepath.Join(t.TempDir(), "victim")
	if err := os.WriteFile(elsewhere, []byte("as it was"), 0o600); err != nil {
		t.Fatal(err)
	}
	for what, plants := range map[string]func(at string) error{
		"a file":               func(at string) error { return os.WriteFile(at, []byte(isLoci("loc_x", "x")), 0o444) },
		"a link":               func(at string) error { return os.Symlink(elsewhere, at) },
		"one that was half so": func(at string) error { return os.WriteFile(at+".0011223344556677", []byte("{"), 0o400) },
	} {
		folder, _, _ := home(t, "")
		if err := plants(filepath.Join(folder, homes.LociFile)); err != nil {
			t.Fatal(err)
		}
		l, err := BeginLoci(folder, func() string { return "" }, slog.New(slog.DiscardHandler))
		if err != nil {
			t.Fatal(err)
		}
		saysThat(t, what, folder, "")
		// Nor is what is put there meanwhile written through.
		if err := plants(filepath.Join(folder, homes.LociFile)); err != nil {
			t.Fatal(err)
		}
		if err := errors.Join(l.Place("k", isLoci("loc_a", "a")), os.RemoveAll(filepath.Join(folder, homes.LociFile+".0011223344556677"))); err != nil {
			t.Error(err)
		}
		saysThat(t, what+", then", folder, isLoci("loc_a", "a"))
	}
	if text, err := os.ReadFile(elsewhere); err != nil || string(text) != "as it was" {
		t.Errorf("it was written elsewhere: %s, %v", text, err)
	}
	folder, _, _ := home(t, "")
	for _, one := range []struct {
		what   string
		wrongs func() error
	}{
		{"what stays", func() error { return os.MkdirAll(filepath.Join(folder, homes.LociFile, "in"), 0o700) }},
		{"others may write too", func() error {
			return errors.Join(os.RemoveAll(filepath.Join(folder, homes.LociFile)), os.Chmod(folder, 0o771))
		}},
		{"a link to the folder", func() error {
			return errors.Join(os.Rename(folder, folder+".2"), os.Chmod(folder+".2", 0o711), os.Symlink(folder+".2", folder))
		}},
		{"no folder", func() error { return os.Remove(folder) }},
	} {
		if err := one.wrongs(); err != nil {
			t.Fatal(err)
		}
		if _, err := BeginLoci(folder, func() string { return isLoci("loc_a", "a") }, slog.New(slog.DiscardHandler)); err == nil {
			t.Errorf("%s: it opens", one.what)
		}
	}
}

// A disk that does not hold it has nobody be told of a place, and names nobody that is
// to be known no more.
func TestADiskThatFailsHasATellerKnowNobodyThatIsGone(t *testing.T) {
	a, b := isLoci("loc_a", "a"), isLoci("loc_b", "b")
	folder, l, _ := home(t, "")
	if err := errors.Join(l.Place("k1", a), l.Place("k2", b)); err != nil {
		t.Fatal(err)
	}
	fails := errors.New("the disk says no")
	was := synced
	times := 0
	// The first time, and not the next.
	synced = func(folder *os.Root) error {
		if times++; times == 1 {
			return fails
		}
		return was(folder)
	}
	defer func() { synced = was }()
	if err := l.Place("k3", isLoci("loc_c", "c")); !errors.Is(err, fails) {
		t.Errorf("it is placed: %v", err)
	}
	both, _ := merged(a, map[string]string{"": b})
	saysThat(t, "one that was not placed", folder, both)
	synced = func(*os.Root) error { return fails }
	if err := l.Leave("k1"); !errors.Is(err, fails) {
		t.Errorf("it has left: %v", err)
	}
	saysThat(t, "one that has left, where nothing is known to be written", folder, "")
	synced = was
	if err := l.Own(func() string { return "" }); err != nil {
		t.Error(err)
	}
	saysThat(t, "once the disk is well", folder, b)
}

// Whoever reads it meanwhile reads all of what it was or of what it is.
func TestTheFileIsWholeAtEveryMoment(t *testing.T) {
	own := isLoci("loc_own", "o")
	folder, l, _ := home(t, own)
	stop := make(chan struct{})
	var all, reads sync.WaitGroup
	reads.Go(func() {
		for {
			select {
			case <-stop:
				return
			default:
			}
			text, err := os.ReadFile(filepath.Join(folder, homes.LociFile))
			if err != nil || !IsIdentities(string(text)) || !strings.Contains(string(text), "loc_own") {
				t.Errorf("it reads %q, %v", text, err)
				return
			}
		}
	})
	for i := range 4 {
		all.Go(func() {
			node := fmt.Sprint(i)
			for range 20 {
				if err := errors.Join(l.Place(node, isLoci("loc_"+node, "a")), l.Leave(node)); err != nil {
					t.Error(err)
				}
			}
		})
	}
	all.Wait()
	close(stop)
	reads.Wait()
	saysThat(t, "in the end", folder, own)
}

// A home is given each of its Locus's roles at the port the role has.
func TestEachRoleIsAtItsPort(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/locus_roles.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		Roles []struct {
			Name string
			Port int
		}
	}
	if err := json.Unmarshal(text, &vectors); err != nil {
		t.Fatal(err)
	}
	ports := map[string]int{}
	for _, role := range vectors.Roles {
		ports[role.Name] = role.Port
	}
	if want := map[string]int{"runtime": runtimePort, "builds": buildsPort, "backends": backendsPort}; !maps.Equal(ports, want) {
		t.Errorf("a home is given %v; the roles are at %v", want, ports)
	}
}
