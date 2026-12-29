// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package recipienttest is a home's teller for tests, as far as it seals to a
// recipient (crates/teller/src/disclose.rs).
package recipienttest

import (
	"crypto/ecdh"
	"crypto/hpke"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
)

// Session is what a teller calls the use of a value it seals to the backends
// service, and Runner that of one it seals to a runner.
const (
	Session = "cyfr-teller/v1/session"
	Runner  = "cyfr-teller/v1/runner"
)

// Context is what the environment e is bound to, spelled anew.
func Context(e recipient.Environment) string {
	fields := []macenvelope.Field{{Name: "home"}, {Name: "athanor"}, {Name: "server"}, {Name: "generation", Type: macenvelope.Integer},
		{Name: "epoch", Type: macenvelope.Integer}, {Name: "service"}, {Name: "boot"}}
	text, err := macenvelope.Lines("cyfr-locus/v1/backends/environment", fields, macenvelope.Message{"home": e.Home, "athanor": e.Athanor,
		"server": e.Server, "generation": e.Generation, "epoch": e.Epoch, "service": e.Service, "boot": e.Boot})
	if err != nil {
		panic(err)
	}
	return text
}

// Seal is plain sealed to the key public for the use info names, and bound to
// context.
func Seal(t testing.TB, public, info, context string, plain []byte) recipient.Sealed {
	t.Helper()
	raw, _ := macenvelope.DecodeURL(public)
	key, err := hpke.DHKEM(ecdh.P256()).NewPublicKey(raw)
	if err != nil {
		t.Fatalf("the key %q: %v", public, err)
	}
	enc, sender, err := hpke.NewSender(key, hpke.HKDFSHA256(), hpke.AES256GCM(), []byte(info))
	if err != nil {
		t.Fatal(err)
	}
	ciphertext, err := sender.Seal([]byte(context), plain)
	if err != nil {
		t.Fatal(err)
	}
	return recipient.Sealed{Enc: macenvelope.EncodeURL(enc), Ciphertext: macenvelope.EncodeURL(ciphertext)}
}
