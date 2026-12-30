// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"crypto/ed25519"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
)

const (
	aHome     = "abcdefghijklmnop"
	otherHome = "qrstuvwxyz234567"
)

// homesKeeper is a placesKeeper whose homes have their files in a folder.
func homesKeeper(t *testing.T) (*keeper, *os.File, locushomes.Folder) {
	t.Helper()
	k, client := placesKeeper(t)
	return k, client, runsForHomes(t, k.s, k.c.role)
}

// runsForHomes has s, whose roles are these, run for the homes that have their
// files in the folder it answers.
func runsForHomes(t *testing.T, s *server, roles ...*role) locushomes.Folder {
	t.Helper()
	folder := locushomes.Folder(t.TempDir())
	if err := os.Mkdir(filepath.Join(string(folder), "homes"), 0o700); err != nil {
		t.Fatal(err)
	}
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	s.cfg.Locus, s.locus, s.roles = folder, id, roles
	s.mu.Unlock()
	return folder
}

// aHomesRole has the keeper of ck run for aHome, and its role be the one of that
// name: it answers what the role knows the home by.
func aHomesRole(t *testing.T, ck *clientKeeper, name string) macenvelope.Key {
	t.Helper()
	folder := runsForHomes(t, ck.s, ck.c.role)
	knows(t, folder, aHome, "a")
	secret, err := folder.Home(aHome)
	if err != nil {
		t.Fatal(err)
	}
	ck.s.mu.Lock()
	ck.c.role.spec.Name = name
	ck.s.mu.Unlock()
	return locushomes.RoleKey(secret, name, "")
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
	return `{"v":21,"type":"place","id":"` + id + `","kind":"` + kind + `","athanor":"` + athanor + `"}`
}

// spawnFor is a spawn in the place, without a process: what is asked of it is
// told, and its retirement is not run (ends).
func (k *keeper) spawnFor(t *testing.T, place string) *spawn {
	t.Helper()
	sp := &spawn{id: "spawn-" + place, retired: make(chan struct{})}
	k.spawnedIn(t, place, sp)
	return sp
}

// Work is placed for a home that has its file here, and for no other: neither one
// that is not known nor one that nobody names. A place of the role that keeps the
// floor may be nobody's, and becomes somebody's by the same rule; any other role's
// is somebody's from the start.
func TestAPlaceIsOfAHomeThatIsKnownHere(t *testing.T) {
	k, client, folder := homesKeeper(t)
	unknown := func(id string) protocol.ErrorReply { return protocol.NewError(id, "", protocol.CodeUnknownHome) }
	write(t, client, placeOf("p1", "run", aHome+"/ath_1"), placeOf("p2", "run", "ath_1"))
	k.expect(t, unknown("p1"), unknown("p2"))
	knows(t, folder, aHome, "a")
	const warm = `{"v":21,"type":"place","id":"p4","kind":"warm"}`
	write(t, client, placeOf("p1", "run", aHome+"/ath_1"), placeOf("p2", "run", "ath_1"), placeOf("p3", "run", otherHome+"/ath_1"), warm)
	k.expect(t, placedRunner("p1"), unknown("p2"), unknown("p3"), placedOf("p4", protocol.KindWarm))
	write(t, client, `{"v":21,"type":"assign","id":"a1","place":"p4","kind":"run","athanor":"`+otherHome+`/ath_1"}`,
		`{"v":21,"type":"assign","id":"a2","place":"p4","kind":"run","athanor":"ath_1"}`,
		`{"v":21,"type":"assign","id":"a3","place":"p4","kind":"run","athanor":"`+aHome+`/ath_2"}`)
	k.expect(t, unknown("a1"), unknown("a2"), protocol.NewAssigned("a3"))
	k.c.role.spec.Floor = false
	write(t, client, `{"v":21,"type":"place","id":"p5","kind":"build"}`)
	k.expect(t, unknown("p5"))
}

// The spawns of a home whose file is gone, or says another secret, are ended,
// and no spawn is made in a place it had; another home's go on, though its people
// have the same ids.
func TestTheWorkOfAHomeThatIsKnownNoMoreEnds(t *testing.T) {
	k, client, folder := homesKeeper(t)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	write(t, client, placeOf("mine", "run", aHome+"/ath_1"), placeOf("waits", "run", aHome+"/ath_1"), placeOf("theirs", "run", otherHome+"/ath_1"))
	k.expect(t, placedRunner("mine"), placedRunner("waits"), placedRunner("theirs"))
	mine, theirs := k.spawnFor(t, "mine"), k.spawnFor(t, "theirs")
	unknown := func(place string) bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		return k.c.places[place].unknown
	}
	k.s.endUnknown()
	for _, place := range []string{"mine", "waits", "theirs"} {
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
	if !unknown("mine") || !unknown("waits") || unknown("theirs") {
		t.Errorf("what ends is mine %v, waits %v, theirs %v", unknown("mine"), unknown("waits"), unknown("theirs"))
	}
	if got, _ := k.s.claimPlace(k.c, &protocol.Request{Place: "waits"}); got != claimUnknown {
		t.Errorf("a spawn in a place of a home that is known no more comes to %v", got)
	}
	// Its secret is another's now, and with it whose work it was; what is placed
	// under that goes on.
	ends(theirs)
	knows(t, folder, otherHome, "c")
	write(t, client, placeOf("next", "run", otherHome+"/ath_1"))
	k.expect(t, placedRunner("next"))
	k.s.endUnknown()
	if !unknown("theirs") || unknown("next") {
		t.Errorf("by another secret theirs %v, next %v", unknown("theirs"), unknown("next"))
	}
}

// Each role is given a key of a home that is made for that role alone, by the
// id of its own where it has one, and the role homes make their streams to is told
// who this Locus is, which no other is. A keeper that runs for no home answers
// neither.
func TestEachRoleIsGivenItsOwnKeyOfAHome(t *testing.T) {
	k, client, folder := homesKeeper(t)
	knows(t, folder, aHome, "a")
	secret, err := folder.Home(aHome)
	if err != nil {
		t.Fatal(err)
	}
	refused := func(id, code string) protocol.ErrorReply { return protocol.NewError(id, "", code) }
	const boot = "bb_4f3c2a1e9d8b7c6a5f4e3d2c1b0a9f8e"
	own, err := recipient.Draw()
	if err != nil {
		t.Fatal(err)
	}
	said, err := recipient.SessionStatement(own.Public(), k.s.locus.Name, boot)
	if err != nil {
		t.Fatal(err)
	}
	shows, _, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, r := range []struct{ name, service string }{{"runtime", "wrk_a"}, {"builds", ""}, {"backends", ""}} {
		k.c.role.spec.Name, k.c.role.spec.Homes, k.c.role.spec.Kept = r.name, r.name == "runtime", r.name == "backends"
		service := ""
		if r.service != "" {
			service = `,"service":"` + r.service + `"`
		}
		key := locushomes.RoleKey(secret, r.name, r.service)
		text := string(key.AppendHex(nil))
		if text == "" || seen[text] || text == strings.Repeat("a", 64) {
			t.Fatalf("%s's key is another's, or the secret", r.name)
		}
		seen[text] = true
		write(t, client, `{"v":21,"type":"home_key","id":"k","home_id":"`+aHome+`"`+service+`}`)
		k.expect(t, protocol.NewHomeKeyed("k", text))
		write(t, client, `{"v":21,"type":"home_key","id":"o","home_id":"`+otherHome+`"`+service+`}`)
		k.expect(t, refused("o", protocol.CodeUnknownHome))
		write(t, client, `{"v":21,"type":"identity","id":"i"}`)
		if r.name == "runtime" {
			seed := k.s.locus.Seed()
			k.expect(t, protocol.NewIdentified("i", k.s.locus.Name, hex.EncodeToString(seed[:])))
		} else {
			k.expect(t, refused("i", protocol.CodeUnavailable))
		}
		// Of who this Locus is the programs' role has the word alone, for its own
		// key, and never the key that is said by.
		write(t, client, `{"v":21,"type":"vouch","id":"v","boot":"`+boot+`","public_key":"`+own.Public()+`"}`)
		if r.name == "backends" {
			k.expect(t, protocol.NewVouched("v", k.s.locus.Name, k.s.locus.Sign(said)))
		} else {
			k.expect(t, refused("v", protocol.CodeUnavailable))
		}
		// The key a role shows its homes is certified for the role whose channel
		// this is, and not for the one that has this Locus's own to show.
		write(t, client, `{"v":21,"type":"certify","id":"c","public_key":"`+macenvelope.EncodeURL(shows)+`"}`)
		if r.name == "runtime" {
			k.expect(t, refused("c", protocol.CodeUnavailable))
			continue
		}
		line, _, err := k.channel.Next()
		if err != nil {
			t.Fatal(err)
		}
		reply, err := protocol.ParseReply(line)
		certified, is := reply.(protocol.Certified)
		if err != nil || !is {
			t.Fatalf("%s's key is answered %+v, %v", r.name, reply, err)
		}
		made, _ := macenvelope.DecodeURL(certified.Certificate)
		its, err := x509.ParseCertificate(made)
		if err != nil || !shows.Equal(its.PublicKey) || !slices.Equal(its.DNSNames, []string{r.name}) || its.IsCA ||
			!ed25519.Verify(k.s.locus.Key().Public().(ed25519.PublicKey), its.RawTBSCertificate, its.Signature) {
			t.Fatalf("%s's certificate is %+v, %v", r.name, its, err)
		}
	}
	k.s.mu.Lock()
	k.s.cfg.Locus, k.s.locus = "", locushomes.Identity{}
	k.s.mu.Unlock()
	write(t, client, `{"v":21,"type":"home_key","id":"k","home_id":"`+aHome+`"}`)
	k.expect(t, refused("k", protocol.CodeUnavailable))
	k.c.role.spec.Kept = true
	write(t, client, `{"v":21,"type":"vouch","id":"v","boot":"`+boot+`","public_key":"`+own.Public()+`"}`)
	k.expect(t, refused("v", protocol.CodeUnavailable))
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

// What the file of a home that has been taken away last said is forgotten once it
// is looked for, and good for nothing when the folder cannot be read after that;
// another home's is.
func TestAHomeTakenAwayIsNotKnownAgainByWhatItsFileSaid(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("nobody but root is kept from a folder of its own")
	}
	k, _, folder := homesKeeper(t)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	known := func(home string) bool { _, is := k.s.knownAs(home); return is }
	if !known(aHome) || !known(otherHome) {
		t.Fatal("a home with its file is not known")
	}
	if err := os.Remove(homeFile(folder, aHome)); err != nil {
		t.Fatal(err)
	}
	if known(aHome) {
		t.Fatal("a home is known without its file")
	}
	homes := filepath.Dir(homeFile(folder, aHome))
	if err := os.Chmod(homes, 0); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(homes, 0o700)
	if known(aHome) || !known(otherHome) {
		t.Errorf("while the folder cannot be read, the one taken away is known %t, the other %t", known(aHome), known(otherHome))
	}
}
