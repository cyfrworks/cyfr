// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package recipient_test

import (
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/recipient/recipienttest"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// key is a recipient of the vectors: its pair, and the Locus's word for it.
type key struct {
	Attempt    string `json:"attempt"`
	Service    string `json:"service"`
	Boot       string `json:"boot"`
	PrivateHex string `json:"private_key_hex"`
	Public     string `json:"public_key"`
	Statement  string `json:"statement"`
	Signature  string `json:"signature"`
}

type vectors struct {
	host struct {
		Recipients []key `json:"recipients"`
		Calls      []struct {
			Fields struct {
				Athanor    string `json:"athanor_id"`
				Execution  string `json:"execution_id"`
				Attempt    string `json:"attempt"`
				Generation uint64 `json:"generation"`
				Service    string `json:"service"`
				Boot       string `json:"boot"`
				Runner     string `json:"runner"`
			} `json:"fields"`
			Disclosed *struct {
				Plaintext string `json:"plaintext"`
			} `json:"disclosed"`
		} `json:"calls"`
	}
	auth struct {
		Recipient key `json:"recipient"`
	}
	backends struct {
		Recipient key `json:"recipient"`
		Owner     struct {
			Athanor    string `json:"athanor"`
			Server     string `json:"server"`
			Generation uint64 `json:"generation"`
			Epoch      uint64 `json:"epoch"`
		} `json:"owner"`
		Seal struct {
			Context    string `json:"context"`
			Plaintext  string `json:"plaintext"`
			Enc        string `json:"enc"`
			Ciphertext string `json:"ciphertext"`
		} `json:"seal"`
	}
	locus locushomes.Identity
}

// read reads of the file what into names, and passes over the rest.
func read(t *testing.T, file string, into any) {
	t.Helper()
	text, err := os.ReadFile(wiretest.Fixture(t, file))
	if err == nil {
		err = json.Unmarshal(text, into)
	}
	if err != nil {
		t.Fatalf("%s: %v", file, err)
	}
}

func load(t *testing.T) *vectors {
	t.Helper()
	var v vectors
	for name, into := range map[string]any{"host_api.json": &v.host, "worker_auth.json": &v.auth, "locus_backends.json": &v.backends} {
		read(t, name, into)
	}
	var homes struct {
		Identity struct {
			Name string `json:"name"`
			Seed string `json:"tls_seed_hex"`
		} `json:"identity"`
	}
	read(t, "locus_homes.json", &homes)
	var seed [ed25519.SeedSize]byte
	if _, err := hex.Decode(seed[:], []byte(homes.Identity.Seed)); err != nil {
		t.Fatal(err)
	}
	v.locus = locushomes.NewIdentity(homes.Identity.Name, seed)
	return &v
}

func pair(t *testing.T, k key) recipient.Own {
	t.Helper()
	raw, err := hex.DecodeString(k.PrivateHex)
	if err != nil {
		t.Fatal(err)
	}
	own, err := recipient.OwnOf(raw)
	if err != nil {
		t.Fatal(err)
	}
	return own
}

// What a Locus signs for a runner's key and for the backends service's is what
// every other reader of the vectors makes of the same facts, and Ed25519 signs
// it to one signature.
func TestALocussWordIsTheVectors(t *testing.T) {
	v := load(t)
	seen := map[string]bool{}
	for _, call := range v.host.Calls {
		f := call.Fields
		if call.Disclosed == nil {
			continue
		}
		for _, k := range append([]key{v.auth.Recipient}, v.host.Recipients...) {
			if k.Attempt != f.Attempt {
				continue
			}
			seen[k.Attempt] = true
			got, err := recipient.RunnerStatement(k.Public, recipient.Runner{Athanor: f.Athanor, Execution: f.Execution, Attempt: f.Attempt,
				Generation: f.Generation, Service: f.Service, Boot: f.Boot, Runner: f.Runner})
			if err != nil || got != k.Statement || v.locus.Sign(got) != k.Signature {
				t.Errorf("the word for %s: %q, %v", k.Attempt, got, err)
			}
			if pair(t, k).Public() != k.Public {
				t.Errorf("%s's public half is another's", k.Attempt)
			}
		}
	}
	if len(seen) != 1 {
		t.Fatalf("the word for %d attempts was made", len(seen))
	}
	k := v.backends.Recipient
	got, err := recipient.SessionStatement(k.Public, k.Service, k.Boot)
	if err != nil || got != k.Statement || v.locus.Sign(got) != k.Signature || k.Service != v.locus.Name {
		t.Errorf("the word for the backends service: %q, %v", got, err)
	}
	signature, _ := macenvelope.DecodeURL(k.Signature)
	if !ed25519.Verify(v.locus.Key().Public().(ed25519.PublicKey), []byte(got), signature) {
		t.Error("its signature is not the Locus's")
	}
}

// A sealed environment opens for its home, its owner's version and its start
// alone, with the one key it was sealed to and for the one use.
func TestAnEnvironmentOpensAsWhatItWasSealedForAlone(t *testing.T) {
	v := load(t)
	k, b := v.backends.Recipient, v.backends
	own := pair(t, k)
	of := recipient.Environment{Home: "abcdefghijklmnop", Athanor: b.Owner.Athanor, Server: b.Owner.Server, Generation: b.Owner.Generation,
		Epoch: b.Owner.Epoch, Service: k.Service, Boot: k.Boot}
	if got := recipienttest.Context(of); got != b.Seal.Context {
		t.Fatalf("it is bound to %q, and the vectors' to %q", got, b.Seal.Context)
	}
	sealed := recipient.Sealed{Enc: b.Seal.Enc, Ciphertext: b.Seal.Ciphertext}
	plain, err := own.Open(of, sealed)
	if err != nil || string(plain) != b.Seal.Plaintext {
		t.Fatalf("opened %q, %v", plain, err)
	}
	for what, change := range map[string]func(*recipient.Environment){
		"another home":       func(e *recipient.Environment) { e.Home = "bbbbbbbbbbbbbbbb" },
		"another athanor":    func(e *recipient.Environment) { e.Athanor += "0" },
		"another program":    func(e *recipient.Environment) { e.Server += "0" },
		"another generation": func(e *recipient.Environment) { e.Generation++ },
		"another epoch":      func(e *recipient.Environment) { e.Epoch++ },
		"another Locus":      func(e *recipient.Environment) { e.Service = "loc_b" },
		"another start":      func(e *recipient.Environment) { e.Boot = "bb_" + strings.Repeat("0", 32) },
		"no start":           func(e *recipient.Environment) { e.Boot = "" },
	} {
		other := of
		change(&other)
		if _, err := own.Open(other, sealed); err != recipient.ErrUnopened {
			t.Errorf("it opened for %s: %v", what, err)
		}
	}
	another, err := recipient.Draw()
	if err != nil {
		t.Fatal(err)
	}
	for what, one := range map[string]struct {
		own    recipient.Own
		sealed recipient.Sealed
	}{
		"with another key":     {another, sealed},
		"with no key":          {recipient.Own{}, sealed},
		"for another use":      {own, recipienttest.Seal(t, k.Public, recipienttest.Runner, b.Seal.Context, plain)},
		"with no key in it":    {own, recipient.Sealed{Ciphertext: sealed.Ciphertext}},
		"with nothing in it":   {own, recipient.Sealed{Enc: sealed.Enc}},
		"with no point in it":  {own, recipient.Sealed{Enc: macenvelope.EncodeURL(make([]byte, 65)), Ciphertext: sealed.Ciphertext}},
		"with no base64 in it": {own, recipient.Sealed{Enc: sealed.Enc, Ciphertext: "not base64!"}},
	} {
		if _, err := one.own.Open(of, one.sealed); err != recipient.ErrUnopened {
			t.Errorf("one opened %s: %v", what, err)
		}
	}
	// What this process seals to a key it drew itself opens the same.
	if got, err := another.Open(of, recipienttest.Seal(t, another.Public(), recipienttest.Session, b.Seal.Context, plain)); err != nil || string(got) != string(plain) {
		t.Errorf("opened %q, %v", got, err)
	}
}

func TestAKeyAndASignatureAreReadInOneSpellingAlone(t *testing.T) {
	k := load(t).backends.Recipient
	if !recipient.PublicKey(k.Public) || !recipient.Signature(k.Signature) {
		t.Fatal("the vectors' are none")
	}
	raw, _ := macenvelope.DecodeURL(k.Public)
	compressed := macenvelope.EncodeURL(append([]byte{2}, raw[1:33]...))
	off := append([]byte(nil), raw...)
	off[64] ^= 1
	for _, text := range []string{"", k.Public[:86], k.Public + "=", k.Public + "A", k.Public[:86] + "/", "\n" + k.Public, compressed, macenvelope.EncodeURL(off)} {
		if recipient.PublicKey(text) {
			t.Errorf("%q is taken for a key", text)
		}
	}
	for _, text := range []string{"", k.Signature[:85], k.Signature + "==", k.Public} {
		if recipient.Signature(text) {
			t.Errorf("%q is taken for a signature", text)
		}
	}
}

func TestAKeyPairIsShownByNothing(t *testing.T) {
	k := load(t).backends.Recipient
	own := pair(t, k)
	held := struct{ Own recipient.Own }{own}
	for _, said := range []string{fmt.Sprint(own), fmt.Sprintf("%v %+v %#v %x %s", own, held, held, own, own)} {
		if strings.Contains(said, k.PrivateHex[:16]) || !strings.Contains(said, "Own(..)") {
			t.Errorf("it is shown as %q", said)
		}
	}
	if _, err := json.Marshal(held); err == nil {
		t.Error("it is written")
	}
}
