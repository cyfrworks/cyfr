// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package identity

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
)

// MostHandovers is how many handovers of one home there are to be shown at the most: one of
// each node that had it, the last that it signed. Where a home had more nodes than that, the
// one from longest ago goes. A node that was not told whose the home is since then takes
// nobody's word for it any more, before its operator says whose it is.
const MostHandovers = 32

// Handover is the word of a node that a home it had is another's. It is for that one home,
// that one node and the end of that one opening: whoever keeps something by the word of From
// takes To's for it from then on, unless From has said something of a later opening since.
type Handover struct {
	From, To, Home string
	// Opening is the last that the home had at From.
	Opening int64
}

// What a handover is signed as, among all that a node signs.
const (
	handoverOf   = "home"
	handoverKind = "handover"
)

type opening struct {
	Opening int64 `json:"opening"`
}

// HandsOver is the node's own word that the home is the node to's, after that opening.
func (k *Key) HandsOver(home, to string, last int64) ([]byte, error) {
	body, err := json.Marshal(opening{last})
	if err != nil {
		return nil, err
	}
	return k.Sign(Message{From: k.ID(), To: to, Of: handoverOf, Kind: handoverKind, About: home, Body: body})
}

// ReadHandover is the handover that the text is, whoever shows it, by the key that the node
// it is from is known by. It is ErrUnsigned for anything else.
func ReadHandover(text []byte, known func(from string) (ed25519.PublicKey, bool)) (Handover, error) {
	m, err := Verify(text, Addressed(text), known)
	if err != nil {
		return Handover{}, err
	}
	return handover(m)
}

// Says is what a text would have be handed over, by nobody's word but its own: it is for
// putting handovers in their order, and for nothing else.
func Says(text []byte) (Handover, error) {
	var s signed
	if json.Unmarshal(text, &s) != nil {
		return Handover{}, ErrUnsigned
	}
	return handover(s.Message)
}

func handover(m Message) (Handover, error) {
	var last opening
	read := json.NewDecoder(bytes.NewReader(m.Body))
	read.DisallowUnknownFields()
	if m.Of != handoverOf || m.Kind != handoverKind || !IsID(m.From) || !IsID(m.To) || m.From == m.To || read.Decode(&last) != nil || read.More() || last.Opening < 1 {
		return Handover{}, ErrUnsigned
	}
	return Handover{From: m.From, To: m.To, Home: m.About, Opening: last.Opening}, nil
}
