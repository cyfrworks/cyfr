// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package identity

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
)

func load(t *testing.T, root string) *Key {
	t.Helper()
	key, err := Load(root)
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func TestANodeHasOneKeyForAsLongAsItsFileIsThere(t *testing.T) {
	root := t.TempDir()
	key := load(t, root)
	about, err := os.Lstat(filepath.Join(root, "node.key"))
	must(t, err)
	if about.Mode() != 0o400 || about.Size() != 64 {
		t.Errorf("it has mode %v and %d bytes", about.Mode(), about.Size())
	}
	if again := load(t, root); !again.Public().Equal(key.Public()) {
		t.Error("it is another the second time")
	}
	if other := load(t, t.TempDir()); other.Public().Equal(key.Public()) {
		t.Error("two nodes have one key")
	}
	// What it was made in is not left there.
	there, err := os.ReadDir(root)
	must(t, err)
	if len(there) != 1 {
		t.Errorf("there is %v", there)
	}
}

func TestOfManyThatMakeTheKeyAtOnceAllHaveTheSame(t *testing.T) {
	root := t.TempDir()
	keys := make([]*Key, 32)
	var all sync.WaitGroup
	for i := range keys {
		all.Go(func() {
			var err error
			if keys[i], err = Load(root); err != nil {
				t.Error(err)
			}
		})
	}
	all.Wait()
	if t.Failed() {
		return
	}
	last := load(t, root)
	for _, key := range keys {
		if !key.Public().Equal(last.Public()) {
			t.Error("one has a key that is not in the file")
		}
	}
	if there, err := os.ReadDir(root); err != nil || len(there) != 1 {
		t.Errorf("there is %v, %v", there, err)
	}
}

// What is refused is as it was: no other key takes its place.
func TestAKeyThatMayNotBeTheNodesOwnIsRefused(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "node.key")
	key := load(t, root)
	text, err := os.ReadFile(path)
	must(t, err)
	refused := func(what string) {
		t.Helper()
		before, err := os.Lstat(path)
		must(t, err)
		if _, err := Load(root); err == nil || !strings.Contains(err.Error(), path) {
			t.Errorf("%s: %v", what, err)
		}
		if after, err := os.Lstat(path); err != nil || !os.SameFile(before, after) || after.Mode() != before.Mode() {
			t.Errorf("%s: it was changed: %v", what, err)
		}
	}
	for _, mode := range []fs.FileMode{0o600, 0o440, 0o404, 0o500, 0o644, 0o777, 0o400 | fs.ModeSetuid, 0o400 | fs.ModeSticky} {
		must(t, os.Chmod(path, mode))
		refused(fmt.Sprintf("a mode of %v", mode))
	}
	must(t, os.Chmod(path, 0o400))
	if again := load(t, root); !again.Public().Equal(key.Public()) {
		t.Error("it is another by now")
	}

	broken := append([]byte{}, text...)
	broken[0] ^= 1
	for what, holds := range map[string][]byte{
		"nothing": nil, "half of it": text[:32], "one byte less": text[:63], "one more": append(append([]byte{}, text...), '\n'),
		"one bit that is another": broken, "zeros": make([]byte, 64),
	} {
		must(t, os.Remove(path))
		must(t, os.WriteFile(path, holds, 0o400))
		refused(what)
	}

	elsewhere := filepath.Join(t.TempDir(), "key")
	must(t, os.WriteFile(elsewhere, text, 0o400))
	must(t, os.Remove(path))
	must(t, os.Symlink(elsewhere, path))
	refused("a link to it")
	must(t, os.Remove(path))
	must(t, os.Symlink(filepath.Join(root, "nothing"), path))
	refused("a link to nothing")
	must(t, os.Remove(path))
	must(t, syscall.Mkfifo(path, 0o400))
	refused("a pipe")
	must(t, os.Remove(path))
	must(t, os.Mkdir(path, 0o700))
	refused("a folder")
	if os.Geteuid() == 0 {
		must(t, os.Remove(path))
		must(t, os.WriteFile(path, text, 0o400))
		must(t, os.Chown(path, 1000, 1000))
		refused("another user's")
	}
}

func TestNoKeyIsMadeWhereItCannotBeKept(t *testing.T) {
	if key, err := Load(filepath.Join(t.TempDir(), "nowhere")); err == nil {
		t.Errorf("there is %v", key)
	}
}

func TestTheKeyIsNotPrinted(t *testing.T) {
	key := load(t, t.TempDir())
	seed := []byte(key.private.Seed())
	asJSON, err := json.Marshal(key)
	must(t, err)
	all := string(asJSON)
	for _, verb := range []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%X", "%d"} {
		one := fmt.Sprintf(verb+" "+verb+" "+verb, key, *key, struct{ Key *Key }{key})
		if verb != "%x" && verb != "%X" && !strings.Contains(one, "[secret]") {
			t.Errorf("%s prints %s", verb, one)
		}
		all += one
	}
	for _, form := range []string{string(seed), hex.EncodeToString(seed), strings.ToUpper(hex.EncodeToString(seed)), base64.StdEncoding.EncodeToString(seed), strings.Trim(fmt.Sprint(seed), "[]"), fmt.Sprintf("%#v", seed)[7:40]} {
		if strings.Contains(all, form) {
			t.Errorf("it is printed as %s", form)
		}
	}
	if len(key.Public()) != ed25519.PublicKeySize {
		t.Errorf("the public key has %d bytes", len(key.Public()))
	}
}

// A node is called by its key alone, and an operator types that in one spelling.
func TestANodeIsCalledByItsKey(t *testing.T) {
	seed := make([]byte, ed25519.SeedSize)
	public := ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey)
	const text = "3b6a27bcceb6a42d62a3a8d02a6f0d73653215771de243a63ac048a18b59da29"
	// By `printf 'cyfr-hostd/v1/node\n' | cat - key | sha256sum`.
	const id = "ed453456df38ea9829a61a8f1710eb57"
	if WritePublic(public) != text || IDOf(public) != id || !IsID(id) {
		t.Errorf("it is %s, of %s", IDOf(public), WritePublic(public))
	}
	if read, err := ReadPublic(text); err != nil || !read.Equal(public) {
		t.Errorf("it reads %x, %v", read, err)
	}
	key := load(t, t.TempDir())
	if key.ID() != IDOf(key.Public()) {
		t.Errorf("it is %s, and its key is of %s", key.ID(), IDOf(key.Public()))
	}
	for _, wrong := range []string{"", text[:63], text + "0", strings.ToUpper(text), " " + text[1:], text[:62] + "zz", id, base64.StdEncoding.EncodeToString(public)} {
		if read, err := ReadPublic(wrong); err == nil {
			t.Errorf("%q is read as %x", wrong, read)
		}
	}
	for _, wrong := range []string{"", id[:31], id + "0", strings.ToUpper(id), text, "../" + id[3:]} {
		if IsID(wrong) {
			t.Errorf("%q is a node's id", wrong)
		}
	}
}
