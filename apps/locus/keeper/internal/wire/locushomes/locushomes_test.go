// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locushomes

import (
	"bytes"
	"crypto/ed25519"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

type refused struct {
	Why  string `json:"why"`
	Text string `json:"text"`
}

func hexOf(k macenvelope.Key) string { return string(k.AppendHex(nil)) }

func TestTheFilesAreTheVectors(t *testing.T) {
	var v struct {
		Homes []struct {
			Why       string `json:"why"`
			Text      string `json:"text"`
			SecretHex string `json:"secret_hex"`
		} `json:"homes"`
		HomesRefused []refused `json:"homes_refused"`
		Keys         struct {
			SecretHex   string `json:"secret_hex"`
			Service     string `json:"service"`
			WorkerHex   string `json:"worker_hex"`
			BuildsHex   string `json:"builds_hex"`
			BackendsHex string `json:"backends_hex"`
		} `json:"keys"`
		Identity struct {
			SeedHex    string `json:"seed_hex"`
			Name       string `json:"name"`
			TLSSeedHex string `json:"tls_seed_hex"`
			TLSKeyHex  string `json:"tls_key_hex"`
			SPKIHex    string `json:"spki_hex"`
		} `json:"identity"`
		Public []struct {
			Why  string            `json:"why"`
			Text string            `json:"text"`
			Loci map[string]string `json:"loci"`
		} `json:"public"`
		PublicRefused []refused `json:"public_refused"`
	}
	wiretest.Load(t, "locus_homes.json", &v)
	for _, c := range v.Homes {
		if root, err := ReadHome([]byte(c.Text)); err != nil || hexOf(root) != c.SecretHex {
			t.Errorf("%s reads as %v", c.Why, err)
		}
	}
	for _, c := range v.HomesRefused {
		if _, err := ReadHome([]byte(c.Text)); !errors.Is(err, ErrUnread) {
			t.Errorf("%s: %v", c.Why, err)
		}
	}
	root, _ := macenvelope.DecodeRoot(v.Keys.SecretHex)
	for role, of := range map[string]struct{ service, hex string }{
		"runtime": {v.Keys.Service, v.Keys.WorkerHex}, "builds": {"", v.Keys.BuildsHex}, "backends": {"", v.Keys.BackendsHex},
	} {
		if key := RoleKey(root, role, of.service); hexOf(key) != of.hex {
			t.Errorf("the %s role's key is another", role)
		}
	}
	if !RoleKey(root, "runtime", "a service").Zero() {
		t.Error("an id no service has has a key")
	}

	seed, _ := macenvelope.DecodeRoot(v.Identity.SeedHex)
	id := identityOf(seed)
	public := id.Key().Public().(ed25519.PublicKey)
	spki, err := x509.MarshalPKIXPublicKey(public)
	if err != nil {
		t.Fatal(err)
	}
	its := id.Seed()
	if id.Name != v.Identity.Name || hex.EncodeToString(its[:]) != v.Identity.TLSSeedHex ||
		hex.EncodeToString(public) != v.Identity.TLSKeyHex || hex.EncodeToString(spki) != v.Identity.SPKIHex {
		t.Errorf("the identity is another's: %v %x", id, public)
	}
	if NewIdentity(id.Name, its) != id {
		t.Error("an identity given is not the one that was made")
	}
	if shown := fmt.Sprintf("%v %+v %#v %s", id, id, id, id); strings.Contains(shown, v.Identity.TLSSeedHex[:8]) || strings.Contains(shown, "[") {
		t.Errorf("a format shows the seed: %s", shown)
	}

	for _, c := range v.Public {
		loci, err := ReadPublic([]byte(c.Text))
		if err != nil || len(loci) != len(c.Loci) {
			t.Fatalf("%s: %v", c.Why, err)
		}
		for name, key := range loci {
			if hex.EncodeToString(key) != c.Loci[name] {
				t.Errorf("%s: %s has the key %x", c.Why, name, key)
			}
		}
		if text, err := WritePublic(loci); err != nil || string(text) != c.Text {
			t.Errorf("%s is written %s (%v)", c.Why, text, err)
		}
	}
	for _, c := range v.PublicRefused {
		if _, err := ReadPublic([]byte(c.Text)); !errors.Is(err, ErrUnread) {
			t.Errorf("%s: %v", c.Why, err)
		}
	}
}

func TestALocusDrawsItsIdentityOnce(t *testing.T) {
	f := Folder(t.TempDir())
	first, err := f.Identity()
	if err != nil {
		t.Fatal(err)
	}
	for path, mode := range map[string]os.FileMode{
		f.identity(): 0o700, filepath.Join(f.identity(), "seed"): 0o400, f.Public(): 0o444,
	} {
		if info, err := os.Stat(path); err != nil || info.Mode().Perm() != mode {
			t.Errorf("%s is %v (%v), not %v", path, info.Mode(), err, mode)
		}
	}
	text, err := os.ReadFile(f.Public())
	if err != nil {
		t.Fatal(err)
	}
	loci, err := ReadPublic(text)
	if err != nil || len(loci) != 1 || !loci[first.Name].Equal(first.Key().Public()) {
		t.Errorf("the homes know it by %s (%v)", text, err)
	}

	// What the homes read is written anew at every start.
	if err := os.Remove(f.Public()); err != nil {
		t.Fatal(err)
	}
	again, err := f.Identity()
	if err != nil || again != first {
		t.Errorf("it is another at its next start: %v, %v (%v)", first, again, err)
	}
	if now, err := os.ReadFile(f.Public()); err != nil || !bytes.Equal(now, text) {
		t.Errorf("the homes know it by %s (%v)", now, err)
	}

	// One that does not read is no reason to be somebody else.
	seed := filepath.Join(f.identity(), "seed")
	if err := WriteFile(seed, []byte("half a seed"), 0o400); err != nil {
		t.Fatal(err)
	}
	if _, err := f.Identity(); !errors.Is(err, ErrUnread) {
		t.Errorf("a seed that does not read: %v", err)
	}
	if kept, _ := os.ReadFile(seed); string(kept) != "half a seed" {
		t.Errorf("the seed was drawn again: %q", kept)
	}
	entries, err := os.ReadDir(f.identity())
	if err != nil || len(entries) != 1 {
		t.Errorf("%d files beside the seed (%v)", len(entries), err)
	}
}

// An athanor is called by its home here, so that no two homes have one, and
// nothing that no home's id begins is taken for one of a home's.
// What the public file is read as is what is there itself, and no more of it than
// one that names every Locus it may.
func TestThePublicFileIsReadAsItself(t *testing.T) {
	f := Folder(t.TempDir())
	id, err := f.Identity()
	if err != nil {
		t.Fatal(err)
	}
	if loci, err := f.Loci(); err != nil || len(loci) != 1 || !loci[id.Name].Equal(id.Key().Public()) {
		t.Fatalf("%v, %v", loci, err)
	}
	for what, puts := range map[string]func(path string) error{
		"a link to it": func(path string) error {
			return errors.Join(os.Rename(path, path+".its"), os.Symlink(path+".its", path))
		},
		"a pipe":           func(path string) error { return errors.Join(os.Remove(path), syscall.Mkfifo(path, 0o444)) },
		"a folder":         func(path string) error { return errors.Join(os.Remove(path), os.Mkdir(path, 0o755)) },
		"what has no end":  func(path string) error { return errors.Join(os.Remove(path), os.Symlink("/dev/zero", path)) },
		"more than it may": func(path string) error { return WriteFile(path, bytes.Repeat([]byte(" "), MaxPublicBytes+1), 0o444) },
	} {
		if err := puts(f.Public()); err != nil {
			t.Fatal(err)
		}
		read := make(chan error, 1)
		go func() { _, err := f.Loci(); read <- err }()
		select {
		case err := <-read:
			if !errors.Is(err, ErrUnread) {
				t.Errorf("%s: %v", what, err)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s is waited for", what)
		}
		if err := os.RemoveAll(f.Public()); err != nil {
			t.Fatal(err)
		}
		if _, err := f.Identity(); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Remove(f.Public()); err != nil {
		t.Fatal(err)
	}
	if _, err := f.Loci(); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("none: %v", err)
	}
}

// Who a Locus is is written in folders that are its own: a link leads elsewhere,
// and one that others may write in is anybody's.
func TestALocusSaysWhoItIsInItsOwnFolders(t *testing.T) {
	for _, name := range []string{"identity", "public"} {
		f, elsewhere := Folder(t.TempDir()), t.TempDir()
		path := filepath.Join(string(f), name)
		if err := os.Symlink(elsewhere, path); err != nil {
			t.Fatal(err)
		}
		if id, err := f.Identity(); !errors.Is(err, ErrUnread) {
			t.Errorf("%s is a link: %v, %v", name, id, err)
		}
		if there, err := os.ReadDir(elsewhere); err != nil || len(there) != 0 {
			t.Errorf("where %s leads there is %v, %v", name, there, err)
		}
		if err := errors.Join(os.Remove(path), os.Mkdir(path, 0o700), os.Chmod(path, 0o777)); err != nil {
			t.Fatal(err)
		}
		if id, err := f.Identity(); !errors.Is(err, ErrUnread) {
			t.Errorf("anybody may write in %s: %v, %v", name, id, err)
		}
		if err := os.Chmod(path, 0o755); err != nil {
			t.Fatal(err)
		}
		if _, err := f.Identity(); err != nil {
			t.Errorf("%s is its own: %v", name, err)
		}
	}
}

func TestAnAthanorIsCalledByItsHome(t *testing.T) {
	const home = "abcdefghijklmnop"
	if of, local := Of(In(home, "ath_a")); of != home || local != "ath_a" {
		t.Errorf("its home is %q, which knows it as %q", of, local)
	}
	if of, local := Of(In(home, "qrstuvwxyz234567/ath_a")); of != home || local != "qrstuvwxyz234567/ath_a" {
		t.Errorf("one that names another home is of %q, as %q", of, local)
	}
	for _, other := range []string{"", "ath_a", "/", "/ath_a", home, home + "/", "../ath_a", "..", "ABCDEFGHIJKLMNOP/ath_a", "abcdefghijklmno/ath_a", home + "x/ath_a"} {
		if of, local := Of(other); of != "" || local != other {
			t.Errorf("%q is of %q, as %q", other, of, local)
		}
	}
}

func TestAHomeIsKnownByItsFile(t *testing.T) {
	const home = "abcdefghijklmnop"
	f := Folder(t.TempDir())
	if f.Serves() {
		t.Error("a folder without homes/ serves homes")
	}
	if err := os.Mkdir(f.homes(), 0o700); err != nil {
		t.Fatal(err)
	}
	if !f.Serves() {
		t.Error("a folder with homes/ serves none")
	}
	if _, err := f.Home(home); !errors.Is(err, ErrUnknownHome) {
		t.Errorf("a home without a file: %v", err)
	}
	path := filepath.Join(f.homes(), home+".json")
	secret := strings.Repeat("0f", 32)
	if err := WriteFile(path, []byte(`{"memory_bytes":null,"processors":null,"secret":"`+secret+`","v":1}`), 0o400); err != nil {
		t.Fatal(err)
	}
	if root, err := f.Home(home); err != nil || hexOf(root) != secret {
		t.Errorf("the home's secret: %v", err)
	}
	// A name that is no home's is asked of no folder.
	for _, other := range []string{"", ".", "../homes/" + home, home + ".json", "ABCDEFGHIJKLMNOP", "abcdefghijklmno1"} {
		if _, err := f.Home(other); !errors.Is(err, ErrUnknownHome) {
			t.Errorf("%q: %v", other, err)
		}
	}
	link := filepath.Join(f.homes(), "qrstuvwxyz234567.json")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	if _, err := f.Home("qrstuvwxyz234567"); !errors.Is(err, ErrUnread) {
		t.Errorf("a link to another home's file: %v", err)
	}
	// Its owner alone may open it, and what is no file is not waited for.
	for _, mode := range []os.FileMode{0o440, 0o404, 0o644, 0o420, 0o402, 0o410, 0o401} {
		if err := os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
		if _, err := f.Home(home); !errors.Is(err, ErrUnread) {
			t.Errorf("a file of mode %o: %v", mode, err)
		}
	}
	if err := os.Chmod(path, 0o400); err != nil {
		t.Fatal(err)
	}
	if _, err := f.Home(home); err != nil {
		t.Errorf("the home by its file as it was: %v", err)
	}
	if os.Geteuid() == 0 {
		if err := os.Chown(path, 1, 1); err != nil {
			t.Fatal(err)
		}
		if _, err := f.Home(home); !errors.Is(err, ErrUnread) {
			t.Errorf("a file of another user's: %v", err)
		}
		if err := os.Chown(path, 0, 0); err != nil {
			t.Fatal(err)
		}
	}
	const pipe, socket, folder = "aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb", "cccccccccccccccc"
	at := func(home string) string { return filepath.Join(f.homes(), home+".json") }
	if err := errors.Join(syscall.Mkfifo(at(pipe), 0o400), os.Mkdir(at(folder), 0o700)); err != nil {
		t.Fatal(err)
	}
	// A socket's path is short, wherever this folder is.
	t.Chdir(f.homes())
	listens, err := net.Listen("unix", socket+".json")
	if err != nil {
		t.Fatal(err)
	}
	defer listens.Close()
	for _, other := range []string{pipe, socket, folder} {
		read := make(chan error, 1)
		go func() { _, err := f.Home(other); read <- err }()
		select {
		case err := <-read:
			if !errors.Is(err, ErrUnread) {
				t.Errorf("%s, which is no file: %v", other, err)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s, which is no file, is waited for", other)
		}
	}
	if err := WriteFile(path, bytes.Repeat([]byte(" "), maxHomeBytes+1), 0o400); err != nil {
		t.Fatal(err)
	}
	if _, err := f.Home(home); !errors.Is(err, ErrUnread) {
		t.Errorf("a file past its bound: %v", err)
	}
	if err := os.WriteFile(filepath.Join(f.homes(), "notes.json"), nil, 0o400); err != nil {
		t.Fatal(err)
	}
	if homes, err := f.Homes(); err != nil || !slices.Equal(homes, []string{pipe, home, socket, folder, "qrstuvwxyz234567"}) {
		t.Errorf("the homes with a file: %v, %v", homes, err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if _, err := f.Home(home); !errors.Is(err, ErrUnknownHome) {
		t.Errorf("a home whose file is gone: %v", err)
	}
}
