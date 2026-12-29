// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusdir

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

var one, other = store.Home{ID: "abcdefghijklmnop"}, store.Home{ID: "qrstuvwxyz234567"}

// of is the Locus of a node, and what it wrote down.
func of(t *testing.T) (*Locus, *bytes.Buffer) {
	t.Helper()
	wrote := new(bytes.Buffer)
	l := &Locus{At: "locus.example", Folder: filepath.Join(t.TempDir(), "locus"), Log: slog.New(slog.NewTextHandler(wrote, nil))}
	if err := l.Make(); err != nil {
		t.Fatal(err)
	}
	return l, wrote
}

func (l *Locus) keep(t *testing.T, home store.Home, path string) {
	t.Helper()
	at := filepath.Join(l.kept(home), path)
	if err := errors.Join(os.MkdirAll(filepath.Dir(at), 0o700), os.WriteFile(at, []byte("kept"), 0o600)); err != nil {
		t.Fatal(err)
	}
}

// ago has the credentials have last changed so long ago.
func (l *Locus) ago(t *testing.T, since time.Duration) {
	t.Helper()
	at := time.Now().Add(-since)
	if err := os.Chtimes(l.homes(), at, at); err != nil {
		t.Fatal(err)
	}
}

func there(path string) bool {
	_, err := os.Lstat(path)
	return !errors.Is(err, fs.ErrNotExist)
}

func TestTheFolderIsAsTheLocusAndTheHomesNeedIt(t *testing.T) {
	l, _ := of(t)
	for range 2 { // As it is found by the next node.
		for path, mode := range map[string]fs.FileMode{"": 0o711, "homes": 0o700, "public": 0o755, "kept": fs.ModeSticky | 0o773} {
			about, err := os.Stat(filepath.Join(l.Folder, path))
			if err != nil || about.Mode()&^fs.ModeDir != mode {
				t.Errorf("%q is %v, %v", path, about.Mode(), err)
			}
		}
		if err := l.Make(); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"homes", "public", "kept"} {
		if err := os.RemoveAll(filepath.Join(l.Folder, name)); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(t.TempDir(), filepath.Join(l.Folder, name)); err != nil {
			t.Fatal(err)
		}
		if err := l.Make(); err == nil || !strings.Contains(err.Error(), name) {
			t.Errorf("%s, which is a link: %v", name, err)
		}
		if err := errors.Join(os.Remove(filepath.Join(l.Folder, name)), l.Make()); err != nil {
			t.Fatal(err)
		}
	}
}

func TestAnOpeningIsKnownByACredentialOfItsOwn(t *testing.T) {
	l, wrote := of(t)
	was := map[string]bool{}
	for _, home := range []store.Home{one, other, one} {
		told := l.Admit(home)
		if told == nil {
			t.Fatalf("it is told of none: %s", wrote)
		}
		want := control.Locus{Address: "locus.example:4200", Builds: "locus.example:4100", Backends: "locus.example:4101",
			Service: "wrk_locus", Identities: filepath.Join(l.Folder, "public", "locus.json"), Secret: told.Secret}
		if *told != want || was[string(told.Secret)] || len(told.Secret) != 64 {
			t.Errorf("it is told %+v, after %d others", *told, len(was))
		}
		was[string(told.Secret)] = true
		text, err := os.ReadFile(l.credential(home.ID))
		if about, serr := os.Stat(l.credential(home.ID)); serr != nil || about.Mode() != 0o400 {
			t.Errorf("its file is %v, %v", about, serr)
		}
		if err != nil || string(text) != `{"memory_bytes":null,"processors":null,"secret":"`+string(told.Secret)+`","v":1}` {
			t.Errorf("it says %s, %v", text, err)
		}
	}
	l.Dismiss(one)
	l.Dismiss(one)
	if there(l.credential(one.ID)) || !there(l.credential(other.ID)) {
		t.Error("one home's end is not that home's alone")
	}
	for secret := range was {
		if strings.Contains(wrote.String(), secret) {
			t.Errorf("it wrote down %s", wrote)
		}
	}
	if all, err := os.ReadDir(l.homes()); err != nil || len(all) != 1 {
		t.Errorf("there is %v, %v", all, err)
	}
}

// The file is what every reader of a home's takes: the vectors' own words.
func TestTheCredentialIsTheVectors(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/locus_homes.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		Homes []struct {
			Text   string `json:"text"`
			Secret string `json:"secret_hex"`
		} `json:"homes"`
	}
	if err := json.Unmarshal(text, &vectors); err != nil || len(vectors.Homes) == 0 {
		t.Fatal(err)
	}
	for _, home := range vectors.Homes {
		if text, err := json.Marshal(known{Secret: home.Secret, Version: 1}); err != nil || string(text) != home.Text {
			t.Errorf("it is %s and not %s, %v", text, home.Text, err)
		}
	}
}

func TestAHomeOpensWithoutALocusThatDoesNotKnowIt(t *testing.T) {
	l, wrote := of(t)
	if err := errors.Join(os.Remove(l.homes()), os.WriteFile(l.homes(), nil, 0o600)); err != nil {
		t.Fatal(err)
	}
	if told := l.Admit(one); told != nil || !strings.Contains(wrote.String(), "a home opens without a Locus") {
		t.Errorf("it is told %+v, and it wrote down %s", told, wrote)
	}
	if told := (&Locus{Folder: l.Folder}).Admit(one); told != nil {
		t.Errorf("a home of a node with none is told %+v", told)
	}
}

func TestAHomeThatIsNoneOfTheNodesIsKnownNoMore(t *testing.T) {
	l, _ := of(t)
	l.Admit(one)
	l.Admit(other)
	if err := os.WriteFile(l.credential(one.ID)+".new", nil, 0o400); err != nil {
		t.Fatal(err)
	}
	if err := l.Sweep([]store.Home{one}); err != nil {
		t.Fatal(err)
	}
	if all, err := os.ReadDir(l.homes()); err != nil || len(all) != 1 || all[0].Name() != one.ID+".json" {
		t.Errorf("there is %v, %v", all, err)
	}
	if err := (&Locus{Folder: t.TempDir()}).Sweep(nil); err != nil {
		t.Error(err)
	}
}

func TestWhatKeepsAHomeHereIsWhatItsProgramsKept(t *testing.T) {
	for path, want := range map[string]bool{
		"":                   false,
		records + "/0a.json": true, packs + "/0a/pack": true, "0a.img": true, "0a/work/note": true,
	} {
		l, _ := of(t)
		l.keep(t, other, "0a/work/note")
		// What a Locus makes before there is anything.
		if err := errors.Join(os.MkdirAll(filepath.Join(l.kept(one), records), 0o700), os.MkdirAll(filepath.Join(l.kept(one), packs), 0o700)); err != nil {
			t.Fatal(err)
		}
		if want {
			l.keep(t, one, path)
		}
		if keeps, err := l.Keeps(t.Context(), one, false); err != nil || keeps != want {
			t.Errorf("with %q it keeps something: %v, %v", path, keeps, err)
		}
	}
	l, _ := of(t)
	if keeps, err := l.Keeps(t.Context(), one, false); err != nil || keeps {
		t.Errorf("with no folder it keeps something: %v, %v", keeps, err)
	}
	if err := os.WriteFile(l.kept(one), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if keeps, err := l.Keeps(t.Context(), one, false); err == nil {
		t.Errorf("what is no folder is said to keep something: %v", keeps)
	}
}

// Until the Locus has ended what it had of a home, nobody counts on what is kept,
// and nothing of it goes.
func TestWhatAHomeKeepsIsSureOnceItsLocusHasEndedIt(t *testing.T) {
	l, _ := of(t)
	l.Admit(one)
	l.Admit(other)
	l.keep(t, one, "0a/note")
	l.keep(t, other, "0a/note")
	soon, done := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer done()
	if _, err := l.Kept(soon, one); err == nil {
		t.Error("it is a part of a snapshot while its Locus may have it")
	}
	if there(l.credential(one.ID)) {
		t.Error("its Locus knows it still")
	}
	if _, err := l.Keeps(soon, one, true); err == nil {
		t.Error("what it keeps is sure while its Locus may have it")
	}
	if err := l.Forget(soon, one); err == nil || !there(l.kept(one)) {
		t.Errorf("it went while its Locus may have it: %v", err)
	}
	// It counts from the end of the credential, and no longer than that takes.
	l.ago(t, goneWithin-200*time.Millisecond)
	began := time.Now()
	if kept, err := l.Kept(t.Context(), one); err != nil || kept != l.kept(one) || time.Since(began) < 100*time.Millisecond {
		t.Errorf("%q, %v, after %s", kept, err, time.Since(began))
	}
	l.ago(t, time.Hour)
	if keeps, err := l.Keeps(t.Context(), one, true); err != nil || !keeps {
		t.Errorf("%v, %v", keeps, err)
	}
	if err := l.Forget(t.Context(), one); err != nil || there(l.kept(one)) {
		t.Errorf("it is there still: %v", err)
	}
	if !there(l.kept(other)) || !there(l.credential(other.ID)) {
		t.Error("another home's went with it")
	}
	if kept, err := l.Kept(t.Context(), one); err != nil || kept != "" {
		t.Errorf("a home that keeps nothing: %q, %v", kept, err)
	}
	// Of a clock that was put back, no longer than from now on.
	l.ago(t, -time.Hour)
	soon, done = context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer done()
	if _, err := l.Kept(soon, one); err == nil {
		t.Error("it did not wait")
	}
	if kept, err := (&Locus{Folder: filepath.Join(t.TempDir(), "none")}).Kept(t.Context(), one); err != nil || kept != "" {
		t.Errorf("where there never was a Locus: %q, %v", kept, err)
	}
}

func TestAHostIsAnAddressOrAName(t *testing.T) {
	for _, is := range []string{"10.212.0.3", "fd00::3", "locus", "locus.internal", "a-1.b2"} {
		if !IsHost(is) {
			t.Errorf("%q is none", is)
		}
	}
	for _, is := range []string{"", "0.0.0.0", "::", "10.0.0.2:4200", "[fd00::3]", "fe80::1%eth0", "http://locus", "Locus", "a_b", "-a", "a..b", "locus/", "me@locus"} {
		if IsHost(is) {
			t.Errorf("%q is one", is)
		}
	}
}
