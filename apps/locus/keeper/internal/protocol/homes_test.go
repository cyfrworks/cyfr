// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package protocol

import (
	"crypto/ed25519"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
)

// The keeper signs for the key the programs role drew, and says no more of the key
// that it signs with than the name it is known by.
func TestAVouchIsThisLocussOwnWordForTheKeyAndTheStart(t *testing.T) {
	folder := locushomes.Folder(t.TempDir())
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	loci, err := folder.Loci()
	if err != nil {
		t.Fatal(err)
	}
	own, err := recipient.Draw()
	if err != nil {
		t.Fatal(err)
	}
	const boot = "bb_4f3c2a1e9d8b7c6a5f4e3d2c1b0a9f8e"
	reply, err := HomesReply(folder, id, "backends", &Request{Type: TypeVouch, ID: "1", Boot: boot, PublicKey: own.Public()})
	vouched, ok := reply.(Vouched)
	if err != nil || !ok || vouched.ID != "1" || vouched.Name != id.Name {
		t.Fatalf("it is answered %+v, %v", reply, err)
	}
	signature, _ := macenvelope.DecodeURL(vouched.Signature)
	said, err := recipient.SessionStatement(own.Public(), id.Name, boot)
	if err != nil || !ed25519.Verify(loci[id.Name], []byte(said), signature) {
		t.Fatalf("%q is not signed by the key the homes know, %v", said, err)
	}
	line, _ := Encode(reply)
	if seed := id.Seed(); strings.Contains(string(line), hex.EncodeToString(seed[:])) {
		t.Fatal("the answer has the seed")
	}
}

// A home is unknown without its file, and one with a file that is not as it should
// be is told apart from it, which the keeper's log is told; one whose file this machine could not read is
// neither known nor unknown.
func TestAHomeKeyIsOfAHomeWhoseFileIsAsItShouldBe(t *testing.T) {
	const home = "abcdefghijklmnop"
	folder := locushomes.Folder(t.TempDir())
	homes := filepath.Join(string(folder), "homes")
	if err := os.Mkdir(homes, 0o700); err != nil {
		t.Fatal(err)
	}
	asks := func(code string, logs bool) {
		t.Helper()
		reply, err := HomesReply(folder, locushomes.Identity{}, "runtime", &Request{Type: TypeHomeKey, ID: "1", HomeID: home, Service: "wrk_a"})
		refused, is := reply.(ErrorReply)
		if is != (code != "") || is && refused.Code != code || (err != nil) != logs {
			t.Errorf("it is answered %+v, and the log is told %v", reply, err)
		}
	}
	asks(CodeUnknownHome, false)
	path := filepath.Join(homes, home+".json")
	text := `{"memory_bytes":null,"processors":null,"secret":"` + strings.Repeat("0f", 32) + `","v":1}`
	if err := locushomes.WriteFile(path, []byte(text), 0o400); err != nil {
		t.Fatal(err)
	}
	asks("", false)
	if err := os.Chmod(path, 0o444); err != nil {
		t.Fatal(err)
	}
	asks(CodeUnreadHome, true)
	if os.Geteuid() == 0 {
		return // Nothing keeps root from its own folder.
	}
	if err := os.Chmod(homes, 0); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Chmod(homes, 0o700) }()
	asks(CodeUnavailable, true)
}
