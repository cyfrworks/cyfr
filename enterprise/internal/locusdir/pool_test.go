// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusdir

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const given = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"

// says has the Locus say who it is.
func (l *Locus) says(t *testing.T, text string) {
	t.Helper()
	at := filepath.Join(l.Folder, "public", "locus.json")
	_ = os.Remove(at)
	if err := os.WriteFile(at, []byte(text), 0o444); err != nil {
		t.Fatal(err)
	}
}

// contracts/vectors/locus_homes.json has what a home takes for its Locus's word, and
// what it knows a home by.
func TestWhatIsReadAndWrittenHereIsAsTheContractHasIt(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/locus_homes.json")
	if err != nil {
		t.Fatal(err)
	}
	var c struct {
		Homes []struct {
			Text   string
			Secret string `json:"secret_hex"`
		}
		Public []struct{ Why, Text string }
		Wrong  []struct{ Why, Text string } `json:"public_refused"`
	}
	if err := json.Unmarshal(text, &c); err != nil || len(c.Homes) == 0 || len(c.Public) == 0 || len(c.Wrong) == 0 {
		t.Fatal(err)
	}
	l, _ := of(t)
	for _, one := range c.Homes {
		if err := l.Give(other.ID, one.Secret); err != nil {
			t.Error(err)
		}
		if is, err := os.ReadFile(l.credential(other.ID)); err != nil || string(is) != one.Text {
			t.Errorf("it is %s, %v", is, err)
		}
	}
	for _, one := range c.Public {
		l.says(t, one.Text)
		if is, err := l.Who(); err != nil || is != one.Text {
			t.Errorf("%s: %q, %v", one.Why, is, err)
		}
	}
	for _, one := range c.Wrong {
		l.says(t, one.Text)
		if is, err := l.Who(); err == nil || is != "" {
			t.Errorf("%s: %q", one.Why, is)
		}
	}
}

func TestWhoTheLocusIsIsReadByNoLink(t *testing.T) {
	l, _ := of(t)
	if is, err := l.Who(); err == nil || !strings.Contains(err.Error(), "has not started") {
		t.Errorf("one that never started: %q, %v", is, err)
	}
	elsewhere := filepath.Join(t.TempDir(), "locus.json")
	if err := errors.Join(os.WriteFile(elsewhere, []byte(`{"loci":{"loc_a":{"tls_key":"c9ESyzLpV0TyUnPEBMv_HP4gHOGtD2edoJwFZSjguy4"}},"v":1}`), 0o444),
		os.Symlink(elsewhere, filepath.Join(l.Folder, "public", "locus.json"))); err != nil {
		t.Fatal(err)
	}
	if is, err := l.Who(); err == nil {
		t.Errorf("a link: %q", is)
	}
	// Nor by one that leads to what is in the folder itself.
	l.says(t, `{"loci":{"loc_a":{"tls_key":"c9ESyzLpV0TyUnPEBMv_HP4gHOGtD2edoJwFZSjguy4"}},"v":1}`)
	at := filepath.Join(l.Folder, "public", "locus.json")
	if err := errors.Join(os.Rename(at, at+".old"), os.Symlink("locus.json.old", at)); err != nil {
		t.Fatal(err)
	}
	if is, err := l.Who(); err == nil {
		t.Errorf("a link to a file beside it: %q", is)
	}
}

func TestAHomeOfAnotherNodeIsKnownForAsLongAsItIsGiven(t *testing.T) {
	l, _ := of(t)
	if err := l.Give(one.ID, given); err != nil {
		t.Fatal(err)
	}
	if about, err := os.Lstat(l.credential(one.ID)); err != nil || about.Mode() != 0o400 {
		t.Errorf("it is %v, %v", about, err)
	}
	for _, wrong := range [][2]string{{"../" + one.ID[3:], given}, {"", given}, {one.ID, ""}, {one.ID, given[:62]}, {one.ID, strings.ToUpper(given)}, {one.ID, "../" + given[3:]}} {
		if l.Give(wrong[0], wrong[1]) == nil {
			t.Errorf("%q is known by %q", wrong[0], wrong[1])
		}
	}
	if err := l.Sweep(one.ID); err != nil || !there(l.credential(one.ID)) {
		t.Errorf("it went with those that nobody has: %v", err)
	}
	if l.Take("../public/locus") == nil {
		t.Error("something else is taken away")
	}
	for range 2 {
		if err := l.Take(one.ID); err != nil || there(l.credential(one.ID)) {
			t.Errorf("it is known still: %v", err)
		}
	}
	// A disk that does not hold it has nobody be told that it does.
	syncs(t, errors.New("the disk says no"))
	if err := l.Give(one.ID, given); err == nil || there(l.credential(one.ID)) {
		t.Errorf("it is there: %v", err)
	}
}

func TestALocusThatIsShutLetsNoHomeIn(t *testing.T) {
	l, wrote := of(t)
	l.Shut(true)
	if err := l.Give(one.ID, given); !errors.Is(err, ErrShut) {
		t.Errorf("another node's: %v", err)
	}
	if told := l.Admit(one); told != nil || !strings.Contains(wrote.String(), "is drained") {
		t.Errorf("this node's is told %+v: %s", told, wrote)
	}
	if all, err := os.ReadDir(l.homes()); err != nil || len(all) != 0 {
		t.Errorf("there is %v, %v", all, err)
	}
	l.Shut(false)
	if err := l.Give(one.ID, given); err != nil || l.Admit(other) == nil {
		t.Errorf("it is shut still: %v", err)
	}
}

func TestAHomesOwnCredentialIsTheOneOfItsOpening(t *testing.T) {
	l, _ := of(t)
	if is, err := l.Own(one.ID); is != nil || err != nil {
		t.Errorf("one that is not open: %+v, %v", is, err)
	}
	told := l.Admit(one)
	if is, err := l.Own(one.ID); is != nil || err == nil {
		t.Errorf("before its Locus has said who it is: %+v, %v", is, err)
	}
	const who = `{"loci":{"loc_a":{"tls_key":"c9ESyzLpV0TyUnPEBMv_HP4gHOGtD2edoJwFZSjguy4"}},"v":1}`
	l.says(t, who)
	is, err := l.Own(one.ID)
	if err != nil || is.Secret != told.Secret || is.Address != told.Address || is.Builds != told.Builds || is.Backends != told.Backends || is.Service != told.Service || is.Identities != who {
		t.Errorf("it is %+v, %v", is, err)
	}
	if is, err := (&Locus{Folder: l.Folder}).Own(one.ID); is != nil || err != nil {
		t.Errorf("a node with no Locus: %+v, %v", is, err)
	}
}

// Nobody says that nothing is there before the Locus has had the time to end it.
func TestTheLocusIsEmptyOnceItHasEndedAllItHad(t *testing.T) {
	l, _ := of(t)
	l.Admit(one)
	l.Admit(other)
	var still Known
	if err := l.Empty(t.Context()); !errors.As(err, &still) || still != 2 {
		t.Errorf("two are known: %v", err)
	}
	l.Dismiss(one)
	if err := l.Take(other.ID); err != nil {
		t.Fatal(err)
	}
	soon := func() error {
		ctx, over := context.WithTimeout(t.Context(), 50*time.Millisecond)
		defer over()
		return l.Empty(ctx)
	}
	if err := soon(); err == nil {
		t.Error("the last has just gone")
	}
	// What was changed long ago, by a clock that was set, is no reason to believe it.
	l.stamped(t, time.Hour)
	if err := soon(); err == nil {
		t.Error("the clock says so alone")
	}
	l.ago(t, time.Minute)
	if err := soon(); err != nil {
		t.Errorf("a minute after: %v", err)
	}
	l.ago(t, -time.Hour)
	if err := soon(); err == nil {
		t.Error("a clock that was put back is believed")
	}
}

// What a home keeps is at its name no more in one moment, which whoever asks may refuse, and
// is deleted after that. What was ended in between goes with the next, or as the node starts.
func TestWhatIsKeptIsAtTheHomesNameNoMoreBeforeItIsDeleted(t *testing.T) {
	l, _ := of(t)
	at, half := l.kept(one), filepath.Join(filepath.Dir(l.kept(one)), gone+one.ID)
	keep := func(path string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Join(path, "vlt_a", "disk"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	does := func(do func() error) error { return do() }
	keep(at)
	no := errors.New("it is another's by now")
	if err := l.Erase(one.ID, func(func() error) error { return no }); !errors.Is(err, no) || !there(at) {
		t.Errorf("it is refused with %v, and is there: %v", err, there(at))
	}
	if err := l.Erase(one.ID, func(do func() error) error {
		err := do()
		if there(at) || !there(filepath.Join(half, "vlt_a", "disk")) {
			t.Error("it is not put aside whole")
		}
		return errors.Join(err, no)
	}); !errors.Is(err, no) || !there(half) {
		t.Errorf("it was ended in the middle with %v, and is there: %v", err, there(half))
	}
	if disks, err := l.Disks(); err != nil || disks != 1 {
		t.Errorf("there are %d disks, %v", disks, err)
	}
	keep(at)
	if err := l.Erase(one.ID, does); err != nil || there(at) || there(half) {
		t.Errorf("asked again: %v", err)
	}
	keep(half)
	keep(l.kept(other))
	if err := l.Sweep(); err != nil || there(half) || !there(l.kept(other)) {
		t.Errorf("as the node starts: %v", err)
	}
	if err := l.Give(other.ID, strings.Repeat("0a", 32)); err != nil {
		t.Fatal(err)
	}
	if err := l.Erase(other.ID, does); err == nil || !there(l.kept(other)) {
		t.Errorf("of a home that is known still: %v", err)
	}
}
