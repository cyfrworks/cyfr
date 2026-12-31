// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package recipient is who a home's teller seals a disclosed value to, as a
// Locus says it (crates/prima/src/locus/recipient.rs): what this Locus signs
// for the key a runner drew for an attempt (RunnerStatement) and for the one
// the backends service drew as it started (SessionStatement), and that
// service's own key pair (Own), which opens what was sealed to it.
//
// The home carries a public key and its signature to the teller, and the sealed
// value back. It can make neither the one nor the other, so it opens nothing of
// what it carries: the private half of a pair is in the memory of whoever drew
// it and nowhere else, and the key that signs is the one this Locus is known by
// (locushomes.Identity), which the keeper has, and the runtime role for its
// certificate.
//
// What is signed, and what a sealed value is bound to, is a label and its
// fields, one on each line (macenvelope.Lines), so that nothing of one is ever
// read as another. contracts/vectors/worker_auth.json and locus_backends.json
// hold every statement and one sealed value to what other programs make.
package recipient

import (
	"crypto/ecdh"
	"crypto/hpke"
	"errors"
	"fmt"
	"io"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	runnerLabel      = macenvelope.Domain + "/recipient/runner"
	sessionLabel     = macenvelope.Domain + "/recipient/session"
	environmentLabel = macenvelope.Domain + "/backends/environment"
	// sessionInfo is HPKE's info of what is sealed to the backends service: the
	// teller's own name for that use (crates/teller/src/hybrid.rs).
	sessionInfo = "cyfr-teller/v1/session"

	// SignatureBytes is how long a signature is, and publicBytes a public key,
	// an uncompressed point of P-256.
	SignatureBytes = 64
	publicBytes    = 65
)

// ErrUnopened is a value that was not sealed to this key, for this use and as
// this environment, or that is none. Which it is is not said.
var ErrUnopened = errors.New("recipient: it was not sealed for this")

// PublicKey is whether text is a public key as every wire here writes one: an
// uncompressed point of the curve, in unpadded base64url.
func PublicKey(text string) bool {
	raw, ok := exactly(text, publicBytes)
	if !ok {
		return false
	}
	_, err := ecdh.P256().NewPublicKey(raw)
	return err == nil
}

// Signature is whether text is of a signature's length and alphabet. Whose it is
// is its reader's to find out.
func Signature(text string) bool {
	_, ok := exactly(text, SignatureBytes)
	return ok
}

// exactly is the n bytes text writes in the one way there is.
func exactly(text string, n int) ([]byte, bool) {
	raw, ok := macenvelope.DecodeURL(text)
	return raw, ok && len(raw) == n && macenvelope.EncodeURL(raw) == text
}

func text(name string) macenvelope.Field {
	return macenvelope.Field{Name: name, Type: macenvelope.String}
}
func integer(name string) macenvelope.Field {
	return macenvelope.Field{Name: name, Type: macenvelope.Integer}
}

// Runner is whose a runner's key is: one attempt of a run, at one opening of its
// home, on one runner of one start of the runtime role. Athanor and Execution
// are as the home names them to a Locus, itself before each.
type Runner struct {
	Athanor, Execution, Attempt string
	Generation                  uint64
	Service, Boot, Runner       string
}

var runnerFields = []macenvelope.Field{text("public_key"), text("athanor_id"), text("execution_id"), text("attempt"),
	integer("generation"), text("service"), text("boot"), text("runner")}

// RunnerStatement is what is signed for public, the key r's runner drew, or the
// InvalidField of a field that no line carries.
func RunnerStatement(public string, r Runner) (string, error) {
	return macenvelope.Lines(runnerLabel, runnerFields, macenvelope.Message{"public_key": public, "athanor_id": r.Athanor,
		"execution_id": r.Execution, "attempt": r.Attempt, "generation": r.Generation, "service": r.Service, "boot": r.Boot, "runner": r.Runner})
}

var sessionFields = []macenvelope.Field{text("public_key"), text("service"), text("boot")}

// SessionStatement is what is signed for public, the key the backends service of
// the Locus called service drew for its start boot.
func SessionStatement(public, service, boot string) (string, error) {
	return macenvelope.Lines(sessionLabel, sessionFields, macenvelope.Message{"public_key": public, "service": service, "boot": boot})
}

// Environment is what a sealed environment is of: the owner's programs in a home,
// at one version of theirs, on one start of the backends service of the Locus
// called Service.
type Environment struct {
	Home, Athanor, Server string
	Generation, Epoch     uint64
	Service, Boot         string
}

var environmentFields = []macenvelope.Field{text("home"), text("athanor"), text("server"), integer("generation"), integer("epoch"),
	text("service"), text("boot")}

func (e Environment) context() (string, error) {
	return macenvelope.Lines(environmentLabel, environmentFields, macenvelope.Message{"home": e.Home, "athanor": e.Athanor, "server": e.Server,
		"generation": e.Generation, "epoch": e.Epoch, "service": e.Service, "boot": e.Boot})
}

// Sealed is a value as it crosses: HPKE's encapsulated key and ciphertext, each
// in unpadded base64url.
type Sealed struct{ Enc, Ciphertext string }

// Own is a key pair of this process's own. Every format of it shows none of it,
// and JSON refuses to write it.
type Own struct{ private hpke.PrivateKey }

func suite() (hpke.KEM, hpke.KDF, hpke.AEAD) {
	return hpke.DHKEM(ecdh.P256()), hpke.HKDFSHA256(), hpke.AES256GCM()
}

// Draw is a new key pair, which nobody has the private half of but this process.
func Draw() (Own, error) {
	kem, _, _ := suite()
	private, err := kem.GenerateKey()
	return Own{private}, err
}

// OwnOf is the pair of a private key's 32 bytes, as a vector file writes one.
func OwnOf(private []byte) (Own, error) {
	kem, _, _ := suite()
	key, err := kem.NewPrivateKey(private)
	return Own{key}, err
}

// Zero is whether o is no key.
func (o Own) Zero() bool { return o.private == nil }

// Public is its public half, "" for no key.
func (o Own) Public() string {
	if o.Zero() {
		return ""
	}
	return macenvelope.EncodeURL(o.private.PublicKey().Bytes())
}

// Open is what a teller sealed to o as e, or ErrUnopened.
func (o Own) Open(e Environment, sealed Sealed) ([]byte, error) {
	context, err := e.context()
	enc, isKey := macenvelope.DecodeURL(sealed.Enc)
	ciphertext, isText := macenvelope.DecodeURL(sealed.Ciphertext)
	if err != nil || !isKey || !isText || o.Zero() {
		return nil, ErrUnopened
	}
	_, kdf, aead := suite()
	r, err := hpke.NewRecipient(enc, o.private, kdf, aead, []byte(sessionInfo))
	if err != nil {
		return nil, ErrUnopened
	}
	plain, err := r.Open([]byte(context), ciphertext)
	if err != nil {
		return nil, ErrUnopened
	}
	return plain, nil
}

func (Own) String() string             { return "Own(..)" }
func (Own) GoString() string           { return "Own(..)" }
func (Own) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, "Own(..)") }
func (Own) MarshalJSON() ([]byte, error) {
	return nil, errors.New("recipient: a key pair is not written")
}
