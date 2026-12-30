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
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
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
	l := &Locus{At: "locus.example", Folder: filepath.Join(t.TempDir(), "locus"), Log: slog.New(slog.NewTextHandler(wrote, nil)), Whose: func(string) error { return nil }}
	if err := l.Make(); err != nil {
		t.Fatal(err)
	}
	return l, wrote
}

func (l *Locus) homes() string               { return filepath.Join(l.Folder, "homes") }
func (l *Locus) credential(id string) string { return filepath.Join(l.homes(), credential(id)) }
func (l *Locus) kept(home store.Home) string {
	return filepath.Join(l.Folder, "private", "kept", home.ID)
}

func (l *Locus) keep(t *testing.T, home store.Home, path string) {
	t.Helper()
	at := filepath.Join(l.kept(home), path)
	if err := errors.Join(os.MkdirAll(filepath.Dir(at), 0o700), os.WriteFile(at, []byte("kept"), 0o600)); err != nil {
		t.Fatal(err)
	}
}

// ago has the credentials have last changed so long ago, and as another process
// would find it: this one took none away.
func (l *Locus) ago(t *testing.T, since time.Duration) {
	t.Helper()
	l.ended = nil
	l.stamped(t, since)
}

// stamped has the folder of the credentials say that it changed so long ago.
func (l *Locus) stamped(t *testing.T, since time.Duration) {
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
	parts := map[string]fs.FileMode{"": 0o711, "homes": 0o700, "public": 0o755, "identity": 0o700, "private": 0o700, "private/kept": fs.ModeSticky | 0o773}
	for range 2 { // As it is found by the next node.
		for path, mode := range parts {
			about, err := os.Stat(filepath.Join(l.Folder, path))
			if err != nil || about.Mode()&^fs.ModeDir != mode {
				t.Errorf("%q is %v, %v", path, about.Mode(), err)
			}
		}
		if err := l.Make(); err != nil {
			t.Fatal(err)
		}
	}
	for path := range parts {
		at := filepath.Join(l.Folder, path)
		if err := os.RemoveAll(at); err != nil {
			t.Fatal(err)
		}
		if err := errors.Join(os.MkdirAll(filepath.Dir(at), 0o700), os.Symlink(t.TempDir(), at)); err != nil {
			t.Fatal(err)
		}
		if err := l.Make(); err == nil || !strings.Contains(err.Error(), filepath.Base(at)) {
			t.Errorf("%q, which is a link: %v", path, err)
		}
		if err := errors.Join(os.Remove(at), l.Make()); err != nil {
			t.Fatal(err)
		}
	}
}

// A home's processes are users of the machine, with all of its files before them.
func TestAHomesUserFindsWhoItsLocusIsAndNothingElse(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("only root runs something as another user")
	}
	// The folders that lead to it are a hosting root's: a home's users pass through.
	root, err := os.MkdirTemp("/srv", "locusdir-")
	if err != nil {
		root, err = os.MkdirTemp("/var/lib", "locusdir-")
	}
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	l := &Locus{At: "locus.example", Folder: filepath.Join(root, "locus"), Log: slog.New(slog.DiscardHandler)}
	if err := errors.Join(os.Chmod(root, 0o711), l.Make(), os.WriteFile(filepath.Join(l.Folder, "public", "locus.json"), []byte("{}"), 0o444)); err != nil {
		t.Fatal(err)
	}
	l.Admit(one)
	l.keep(t, one, "0a/note")
	if err := os.Chmod(l.kept(one), fs.ModeSticky|0o773); err != nil {
		t.Fatal(err)
	}
	as := func(script string) (string, error) {
		cmd := exec.Command("/bin/sh", "-c", script)
		cmd.Dir, cmd.Env = "/", []string{"PATH=/usr/bin:/bin", "AT=" + l.Folder, "HOME_ID=" + one.ID}
		cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: 50_000, Gid: 50_000, NoSetGroups: false}}
		said, err := cmd.CombinedOutput()
		return string(said), err
	}
	if said, err := as(`cat "$AT/public/locus.json"`); err != nil || said != "{}" {
		t.Errorf("who its Locus is: %q, %v", said, err)
	}
	for _, script := range []string{
		`ls "$AT"`, `cd "$AT/private"`, `cd "$AT/private/kept"`, `ls "$AT/private/kept/$HOME_ID"`, `cat "$AT/private/kept/$HOME_ID/0a/note"`,
		`mkdir "$AT/private/kept/bbbbbbbbbbbbbbbb"`, `ln -s /etc "$AT/private/kept/bbbbbbbbbbbbbbbb"`, `mkdir "$AT/private/kept/.disks"`,
		`touch "$AT/private/kept/$HOME_ID/x"`, `cat "$AT/homes/$HOME_ID.json"`, `ls "$AT/homes"`, `ls "$AT/identity"`,
		`touch "$AT/x"`, `touch "$AT/public/x"`, `mv "$AT/public" "$AT/public-of-mine"`,
	} {
		if said, err := as(script); err == nil {
			t.Errorf("%s: it may, and is told %q", script, said)
		}
	}
	// What its Locus did not make there is not taken for what its programs keep.
	for _, path := range []string{"", records} {
		l.keep(t, other, records+"/0a.json")
		if err := os.Chown(filepath.Join(l.kept(other), path), 50_000, 50_000); err != nil {
			t.Fatal(err)
		}
		if keeps, err := l.Keeps(t.Context(), other, false); err == nil {
			t.Errorf("%q is another user's, and it is said to keep something: %v", path, keeps)
		}
		if err := os.RemoveAll(l.kept(other)); err != nil {
			t.Fatal(err)
		}
	}
}

// A Locus runs what nobody trusts, and what it has of the folder it may have
// changed: root is led nowhere by that.
func TestNothingIsDoneByALink(t *testing.T) {
	// What is somewhere else, by each name that something here would be done to.
	theirs := []string{one.ID + ".json", "homes/" + one.ID + ".json", "mine/note", one.ID + "/0a/note", records + "/0a.json"}
	elsewhere := func(t *testing.T) (string, func(what string)) {
		t.Helper()
		at := t.TempDir()
		for _, name := range theirs {
			if err := errors.Join(os.MkdirAll(filepath.Dir(filepath.Join(at, name)), 0o700), os.WriteFile(filepath.Join(at, name), []byte("mine"), 0o600)); err != nil {
				t.Fatal(err)
			}
		}
		was, err := os.ReadDir(at)
		return at, func(what string) {
			t.Helper()
			is, ierr := os.ReadDir(at)
			for _, name := range theirs {
				text, rerr := os.ReadFile(filepath.Join(at, name))
				if err := errors.Join(err, ierr, rerr); err != nil || string(text) != "mine" || len(is) != len(was) {
					t.Errorf("%s: %s is %q of %d and not %d, %v", what, name, text, len(is), len(was), err)
				}
			}
		}
	}
	swap := func(t *testing.T, at, to string) {
		t.Helper()
		if err := errors.Join(os.RemoveAll(at), os.Symlink(to, at)); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"", "homes"} {
		l, wrote := of(t)
		to, whole := elsewhere(t)
		swap(t, filepath.Join(l.Folder, name), to)
		if told := l.Admit(one); told != nil {
			t.Errorf("with %q a link it is told %+v", name, told)
		}
		if err := l.Sweep(); err == nil {
			t.Errorf("with %q a link it was swept", name)
		}
		if l.Dismiss(one); !strings.Contains(wrote.String(), "is known to its Locus still") {
			t.Errorf("with %q a link nobody is told: %s", name, wrote)
		}
		if _, err := l.Kept(t.Context(), one); err == nil {
			t.Errorf("with %q a link its Locus has ended it", name)
		}
		whole("with " + name + " a link")
	}
	for _, name := range []string{"private", "private/kept", "private/kept/" + one.ID, "private/kept/" + one.ID + "/" + records} {
		l, _ := of(t)
		l.ago(t, time.Hour)
		to, whole := elsewhere(t)
		if err := os.MkdirAll(filepath.Join(l.kept(one), records), 0o700); err != nil {
			t.Fatal(err)
		}
		swap(t, filepath.Join(l.Folder, name), to)
		if keeps, err := l.Keeps(t.Context(), one, true); err == nil {
			t.Errorf("with %s a link it keeps something: %v", name, keeps)
		}
		own := filepath.Base(name) == records
		if kept, err := l.Kept(t.Context(), one); err == nil && !own {
			t.Errorf("with %s a link what it keeps is at %q", name, kept)
		}
		// Of a home that is removed the link goes, where it is what is the home's.
		of := own || filepath.Base(name) == one.ID
		if err := l.Forget(t.Context(), one); (err == nil) != of || of && there(l.kept(one)) {
			t.Errorf("with %s a link the home is forgotten: %v", name, err)
		}
		whole("with " + name + " a link")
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

// syncs has a folder be synced as a test says, and says how often it was.
func syncs(t *testing.T, err error) *int {
	t.Helper()
	was, times := synced, new(int)
	synced = func(*os.Root) error { *times++; return err }
	t.Cleanup(func() { synced = was })
	return times
}

// A credential that may be gone after a power cut is none, and its home is told of
// none: nor is it there for a Locus to know a home by that does not.
func TestACredentialThatIsNotSyncedIsNotLeft(t *testing.T) {
	l, wrote := of(t)
	syncs(t, errors.New("the disk says no"))
	if told := l.Admit(one); told != nil || !strings.Contains(wrote.String(), "the disk says no") {
		t.Errorf("it is told %+v, and it wrote down %s", told, wrote)
	}
	if all, err := os.ReadDir(l.homes()); err != nil || len(all) != 0 {
		t.Errorf("there is %v, %v", all, err)
	}
}

func TestWhatIsSweptIsGoneAfterAPowerCut(t *testing.T) {
	l, _ := of(t)
	l.Admit(one)
	l.Admit(other)
	times := syncs(t, nil)
	if err := l.Sweep(one.ID, other.ID); err != nil || *times != 0 {
		t.Errorf("with nothing to sweep: %v, synced %d times", err, *times)
	}
	if err := l.Sweep(one.ID); err != nil || *times != 1 {
		t.Errorf("%v, synced %d times", err, *times)
	}
	syncs(t, errors.New("the disk says no"))
	if err := l.Sweep(); err == nil {
		t.Error("nobody is told that it may be there again")
	}
}

func TestAHomeThatIsNoneOfTheNodesIsKnownNoMore(t *testing.T) {
	l, _ := of(t)
	l.Admit(one)
	l.Admit(other)
	if err := os.WriteFile(l.credential(one.ID)+".new", nil, 0o400); err != nil {
		t.Fatal(err)
	}
	if err := l.Sweep(one.ID); err != nil {
		t.Fatal(err)
	}
	if all, err := os.ReadDir(l.homes()); err != nil || len(all) != 1 || all[0].Name() != one.ID+".json" {
		t.Errorf("there is %v, %v", all, err)
	}
	if err := (&Locus{Folder: t.TempDir()}).Sweep(); err != nil {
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
	l.ago(t, GoneWithin-200*time.Millisecond)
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

// What is kept under a home's id is given to the home, and deleted with it, only where it is
// written down that it is the home's. Else it stays, the home opens without a Locus, and
// what is known here of whoever has it is not touched.
func TestWhatIsNotAHomesIsNeitherGivenToItNorDeletedWithIt(t *testing.T) {
	l, wrote := of(t)
	l.keep(t, one, "0a/note")
	for _, whose := range []func(string) error{nil, func(home string) error { return &store.Elses{Home: home, By: "another"} }} {
		if l.Whose = nil; l.Admit(one) != nil || there(l.credential(one.ID)) || !strings.Contains(wrote.String(), "node rebind") {
			t.Errorf("it is given a credential, or nobody is told what to do\n%s", wrote)
		}
		l.Whose = whose
		if err := l.Give(one.ID, strings.Repeat("0a", 32)); err != nil {
			t.Fatal(err)
		}
		if err := l.Forget(t.Context(), one); !errors.As(err, new(*store.Elses)) || !there(l.kept(one)) || !there(l.credential(one.ID)) {
			t.Errorf("it is deleted, or known no more: %v", err)
		}
		if err := l.Take(one.ID); err != nil {
			t.Fatal(err)
		}
	}
	// Where nothing is kept there is nothing to ask of.
	if l.Admit(other) == nil {
		t.Error("a home that keeps nothing has no Locus")
	}
	l.Whose = func(string) error { return nil }
	if l.Admit(one) == nil {
		t.Error("a home that keeps what is its own has no Locus")
	}
	if err := l.Forget(t.Context(), one); err != nil || there(l.kept(one)) {
		t.Errorf("it is there still: %v", err)
	}
}

// A clock that is set forward, as by the first answer of a time server, says of what
// was just taken away that it is long gone.
func TestNoClockThatIsSetShortensTheEndOfAHome(t *testing.T) {
	l, _ := of(t)
	l.Admit(one)
	l.keep(t, one, "0a/note")
	l.Dismiss(one)
	l.stamped(t, time.Hour)
	soon, done := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer done()
	if _, err := l.Kept(soon, one); err == nil {
		t.Error("what it keeps is sure while its Locus may have it")
	}
	if err := l.Forget(soon, one); err == nil || !there(l.kept(one)) {
		t.Errorf("it went while its Locus may have it: %v", err)
	}
	// Another home's end is not this one's, nor is one that was taken away before.
	l.stamped(t, time.Hour)
	began := time.Now()
	if _, err := l.Kept(t.Context(), other); err != nil || time.Since(began) > GoneWithin/2 {
		t.Errorf("another waits for it: %v, after %s", err, time.Since(began))
	}
	l.ended[one.ID] = time.Now().Add(-GoneWithin)
	if keeps, err := l.Keeps(t.Context(), one, true); err != nil || !keeps {
		t.Errorf("%v, %v", keeps, err)
	}
	// What is long over is not written down for ever.
	l.Admit(other)
	l.Dismiss(other)
	if len(l.ended) != 1 {
		t.Errorf("it has %v", l.ended)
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
