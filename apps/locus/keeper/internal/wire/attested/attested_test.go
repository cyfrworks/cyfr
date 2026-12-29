// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package attested

import (
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

type said struct {
	Home       string `json:"home"`
	Athanor    string `json:"athanor"`
	Service    string `json:"service"`
	Boot       string `json:"boot"`
	Generation uint64 `json:"generation"`
	Said       []struct {
		Why         string `json:"why"`
		Incarnation string `json:"disk_incarnation"`
		Checkpoint  uint64 `json:"checkpoint_seq"`
		ID          string `json:"vm_id"`
		Nonce       string `json:"nonce"`
		Statement   string `json:"statement"`
		Signature   string `json:"signature"`
	} `json:"said"`
	// Invalid are answers for a home's reader to refuse.
	Invalid json.RawMessage `json:"invalid"`
}

func vectors(t *testing.T) (said, ed25519.PublicKey) {
	t.Helper()
	var v struct {
		VM said `json:"vm"`
	}
	wiretest.Load(t, "locus_backends.json", &v)
	var homes struct {
		Identity map[string]string `json:"identity"`
	}
	wiretest.Load(t, "locus_homes.json", &homes)
	key, err := hex.DecodeString(homes.Identity["tls_key_hex"])
	if err != nil || len(v.VM.Said) == 0 {
		t.Fatalf("the vectors say %d things of a VM, by a key that reads as %v", len(v.VM.Said), err)
	}
	return v.VM, key
}

func TestEveryStatementIsWhatTheVectorsHaveSigned(t *testing.T) {
	v, key := vectors(t)
	of := Of{Athanor: locushomes.In(v.Home, v.Athanor), Service: v.Service, Boot: v.Boot, Generation: v.Generation}
	for _, one := range v.Said {
		of.Nonce = one.Nonce
		got, err := Statement(VM{Incarnation: one.Incarnation, Checkpoint: one.Checkpoint, ID: one.ID}, of)
		if err != nil || got != one.Statement {
			t.Errorf("%s: the statement is %q, %v, and not %q", one.Why, got, err, one.Statement)
		}
		signature, _ := macenvelope.DecodeURL(one.Signature)
		if !ed25519.Verify(key, []byte(got), signature) {
			t.Errorf("%s: it is not signed", one.Why)
		}
	}
}

// Whatever it is said of or to, another is another statement.
func TestNoTwoStatementsAreOne(t *testing.T) {
	v, _ := vectors(t)
	vm := VM{Incarnation: v.Said[0].Incarnation, Checkpoint: 1, ID: v.Said[0].ID}
	of := Of{Athanor: locushomes.In(v.Home, v.Athanor), Service: v.Service, Boot: v.Boot, Generation: 3, Nonce: v.Said[0].Nonce}
	seen := map[string]bool{}
	for _, change := range []func(*VM, *Of){
		func(*VM, *Of) {},
		func(v *VM, _ *Of) { v.Incarnation = "00000000000000000000000000000000" },
		func(v *VM, _ *Of) { v.Checkpoint = 2 },
		func(v *VM, _ *Of) { v.ID = "00000000000000000000000000000000" },
		func(_ *VM, of *Of) { of.Athanor = locushomes.In("ponmlkjihgfedcba", v.Athanor) },
		func(_ *VM, of *Of) { of.Athanor = locushomes.In(v.Home, "ath_another") },
		func(_ *VM, of *Of) { of.Service = "loc_another" },
		func(_ *VM, of *Of) { of.Boot = "bb_another" },
		func(_ *VM, of *Of) { of.Generation = 4 },
		func(_ *VM, of *Of) { of.Nonce = "00000000000000000000000000000000" },
	} {
		vm, of := vm, of
		change(&vm, &of)
		statement, err := Statement(vm, of)
		if err != nil || seen[statement] {
			t.Fatalf("%+v of %+v is %q, %v", vm, of, statement, err)
		}
		seen[statement] = true
	}
	if _, err := Statement(vm, Of{Athanor: of.Athanor, Service: "a b", Boot: of.Boot, Generation: 3, Nonce: of.Nonce}); err == nil {
		t.Fatal("a name that no line carries is in one")
	}
}
