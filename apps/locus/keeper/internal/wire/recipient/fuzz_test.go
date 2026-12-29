// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package recipient_test

import (
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/recipient/recipienttest"
)

// FuzzTheOpener holds the opener of a sealed environment to an answer for every
// pair of texts, which anybody who may speak to the backends service chooses: what
// was sealed, or ErrUnopened. A panic in it ends the role.
func FuzzTheOpener(f *testing.F) {
	own, err := recipient.Draw()
	if err != nil {
		f.Fatal(err)
	}
	of := recipient.Environment{Home: "abcdefghijklmnop", Athanor: "ath_1", Server: "mcp_1", Generation: 1, Epoch: 1, Service: "loc_a", Boot: "bb_1"}
	const plain = `{"fetch":{"API_TOKEN":"sk-canary-0123456789"}}`
	good := recipienttest.Seal(f, own.Public(), recipienttest.Session, recipienttest.Context(of), []byte(plain))
	f.Add(good.Enc, good.Ciphertext)
	for _, text := range []string{"", "=", "AA", "not base64!", "\xff\xfe", strings.Repeat("A", 1<<16), own.Public(),
		macenvelope.EncodeURL(make([]byte, 65))} {
		f.Add(good.Enc, text)
		f.Add(text, good.Ciphertext)
		f.Add(text, text)
	}
	f.Fuzz(func(t *testing.T, enc, ciphertext string) {
		opened, err := own.Open(of, recipient.Sealed{Enc: enc, Ciphertext: ciphertext})
		if err == nil && string(opened) != plain || err != nil && (err != recipient.ErrUnopened || opened != nil) {
			t.Fatalf("it opened to %q, %v", opened, err)
		}
	})
}
