// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

const (
	aHome     = "abcdefghijklmnop"
	otherHome = "qrstuvwxyz234567"
)

// homesKeeper is a placesKeeper whose homes have their files in a folder.
func homesKeeper(t *testing.T) (*keeper, *os.File, locushomes.Folder) {
	t.Helper()
	k, client := placesKeeper(t)
	folder := locushomes.Folder(t.TempDir())
	if err := os.Mkdir(filepath.Join(string(folder), "homes"), 0o700); err != nil {
		t.Fatal(err)
	}
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	k.s.mu.Lock()
	k.s.cfg.Locus, k.s.locus, k.s.roles = folder, id, []*role{k.c.role}
	k.s.mu.Unlock()
	return k, client, folder
}

func homeFile(folder locushomes.Folder, home string) string {
	return filepath.Join(string(folder), "homes", home+".json")
}

// knows writes the file of home, whose secret is digit sixty-four times.
func knows(t *testing.T, folder locushomes.Folder, home, digit string) {
	t.Helper()
	text := `{"memory_bytes":null,"processors":null,"secret":"` + strings.Repeat(digit, 64) + `","v":1}`
	if err := locushomes.WriteFile(homeFile(folder, home), []byte(text), 0o400); err != nil {
		t.Fatal(err)
	}
}

func placeOf(id, kind, athanor string) string {
	return `{"v":14,"type":"place","id":"` + id + `","kind":"` + kind + `","athanor":"` + athanor + `"}`
}

// spawnFor is a spawn in the place, without a process: what is asked of it is
// told, and its retirement is not run (ends).
func (k *keeper) spawnFor(t *testing.T, place string) *spawn {
	t.Helper()
	sp := &spawn{id: "spawn-" + place, retired: make(chan struct{})}
	k.spawnedIn(t, place, sp)
	return sp
}

// Whoever's work names its home is placed while that home has its file here,
// and work that names none while any has.
func TestAPlaceIsOfAHomeThatIsKnownHere(t *testing.T) {
	k, client, folder := homesKeeper(t)
	unknown := func(id string) protocol.ErrorReply { return protocol.NewError(id, "", protocol.CodeUnknownHome) }
	write(t, client, placeOf("p1", "run", aHome+"/ath_1"), placeOf("p2", "run", "ath_1"))
	k.expect(t, unknown("p1"), unknown("p2"))
	knows(t, folder, aHome, "a")
	write(t, client, placeOf("p1", "run", aHome+"/ath_1"), placeOf("p2", "run", "ath_1"), placeOf("p3", "run", otherHome+"/ath_1"),
		`{"v":14,"type":"place","id":"p4","kind":"warm"}`)
	k.expect(t, placedRunner("p1"), placedRunner("p2"), unknown("p3"), placedOf("p4", protocol.KindWarm))
	// A runner that is nobody's becomes somebody's by the same rule.
	write(t, client, `{"v":14,"type":"assign","id":"a1","place":"p4","kind":"run","athanor":"`+otherHome+`/ath_1"}`,
		`{"v":14,"type":"assign","id":"a2","place":"p4","kind":"run","athanor":"`+aHome+`/ath_2"}`)
	k.expect(t, unknown("a1"), protocol.NewAssigned("a2"))
}

// The spawns of a home whose file is gone, or says another secret, are ended,
// and no spawn is made in a place it had; another home's go on, and so does what
// names no home while one it may be of is known.
func TestTheWorkOfAHomeThatIsKnownNoMoreEnds(t *testing.T) {
	k, client, folder := homesKeeper(t)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	write(t, client, placeOf("mine", "run", aHome+"/ath_1"), placeOf("waits", "run", aHome+"/ath_1"),
		placeOf("theirs", "run", otherHome+"/ath_1"), placeOf("nameless", "run", "ath_1"))
	k.expect(t, placedRunner("mine"), placedRunner("waits"), placedRunner("theirs"), placedRunner("nameless"))
	mine, theirs, nameless := k.spawnFor(t, "mine"), k.spawnFor(t, "theirs"), k.spawnFor(t, "nameless")
	unknown := func(place string) bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		return k.c.places[place].unknown
	}
	k.s.endUnknown()
	for _, place := range []string{"mine", "waits", "theirs", "nameless"} {
		if unknown(place) {
			t.Fatalf("%s is of a home that is known, and ends", place)
		}
	}
	// The test's spawns have nothing to end: that it was begun is enough.
	ends := func(sp *spawn) { sp.retireOnce.Do(func() { close(sp.retired) }) }
	ends(mine)
	if err := os.Remove(homeFile(folder, aHome)); err != nil {
		t.Fatal(err)
	}
	k.s.endUnknown()
	if !unknown("mine") || !unknown("waits") || unknown("theirs") || unknown("nameless") {
		t.Errorf("what ends is mine %v, waits %v, theirs %v, nameless %v", unknown("mine"), unknown("waits"), unknown("theirs"), unknown("nameless"))
	}
	if got, _ := k.s.claimPlace(k.c, &protocol.Request{Place: "waits"}); got != claimUnknown {
		t.Errorf("a spawn in a place of a home that is known no more comes to %v", got)
	}
	// Its secret is another's now, and with it whose work it was: what names no
	// home was of one of the two.
	ends(theirs)
	ends(nameless)
	knows(t, folder, otherHome, "c")
	k.s.endUnknown()
	if !unknown("theirs") || !unknown("nameless") {
		t.Errorf("by another secret theirs %v, nameless %v", unknown("theirs"), unknown("nameless"))
	}
}

// What names no home is of one of those that were known as its place was made,
// and goes on while one of them is by the secret it had then: another secret of
// the only home ends it, and a home that came later is not one of them.
func TestTheWorkOfNoNamedHomeEndsWithTheSecretsItWasMadeUnder(t *testing.T) {
	k, client, folder := homesKeeper(t)
	knows(t, folder, aHome, "a")
	place := func(id string) (ends func() bool) {
		t.Helper()
		write(t, client, placeOf(id, "run", "ath_1"))
		k.expect(t, placedRunner(id))
		sp := k.spawnFor(t, id)
		sp.retireOnce.Do(func() { close(sp.retired) })
		return func() bool {
			k.s.endUnknown()
			k.s.mu.Lock()
			defer k.s.mu.Unlock()
			return k.c.places[id].unknown
		}
	}
	alone := place("alone")
	if alone() {
		t.Fatal("it ends while its home is known")
	}
	knows(t, folder, otherHome, "b")
	knows(t, folder, aHome, "c")
	if !alone() {
		t.Error("it goes on under another secret of the only home it could be of")
	}
	either := place("either")
	knows(t, folder, aHome, "d")
	if either() {
		t.Error("it ends while the other home it may be of is known as it was")
	}
	if err := os.Remove(homeFile(folder, otherHome)); err != nil {
		t.Fatal(err)
	}
	if !either() {
		t.Error("it goes on though neither home it may be of is known as it was")
	}
}

// What a home's file last said is good for so long where this machine cannot
// read it, and no longer; a file that is not as it should be says at once that
// its home is known no more.
func TestAHomesFileIsGoodForSoLongAndNoLonger(t *testing.T) {
	k, _, folder := homesKeeper(t)
	clock := clockAt(t, time.Now())
	knows(t, folder, aHome, "a")
	known := func() bool { _, is := k.s.knownAs(aHome); return is }
	if !known() {
		t.Fatal("a home with its file is not known")
	}
	if os.Geteuid() != 0 {
		// Nobody but root is kept from a folder of its own so.
		homes := filepath.Dir(homeFile(folder, aHome))
		if err := os.Chmod(homes, 0); err != nil {
			t.Fatal(err)
		}
		if _, err := folder.Home(aHome); err == nil || errors.Is(err, locushomes.ErrUnread) || errors.Is(err, locushomes.ErrUnknownHome) {
			t.Fatalf("the file reads as %v", err)
		}
		clock.advance(homeKnownFor - time.Second)
		if !known() {
			t.Error("a home is forgotten as soon as its file cannot be read")
		}
		clock.advance(time.Second)
		if known() {
			t.Error("a home whose file cannot be read is known for ever")
		}
		if err := os.Chmod(homes, 0o700); err != nil {
			t.Fatal(err)
		}
		if !known() {
			t.Error("a home whose file is read again is not known")
		}
	}
	if err := os.Chmod(homeFile(folder, aHome), 0o644); err != nil {
		t.Fatal(err)
	}
	if known() {
		t.Error("a home is known by a file that anybody may read")
	}
}

// What the file of a home that has been taken away last said is forgotten as
// soon as the folder is read without it, and good for nothing once that cannot
// be.
func TestAHomeTakenAwayIsNotKnownAgainByWhatItsFileSaid(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("nobody but root is kept from a folder of its own")
	}
	k, _, folder := homesKeeper(t)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	if known := k.s.knownBy(""); len(known) != 2 {
		t.Fatalf("%d homes are known", len(known))
	}
	if err := os.Remove(homeFile(folder, aHome)); err != nil {
		t.Fatal(err)
	}
	k.s.knownBy("")
	homes := filepath.Dir(homeFile(folder, aHome))
	if err := os.Chmod(homes, 0); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(homes, 0o700)
	known := k.s.knownBy("")
	if _, is := known[aHome]; is || len(known) != 1 {
		t.Errorf("while the folder cannot be read, %d homes are known, the one taken away %v", len(known), is)
	}
}
