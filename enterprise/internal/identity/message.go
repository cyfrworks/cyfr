// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package identity

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"unicode/utf8"
)

// signedAs comes before what is signed, so that what a node signs as a message
// is nothing else that it might sign, and the other way around.
const signedAs = "cyfr-hostd/v1/message\n"

// Message is what one node says to another. It is signed whole: who says it,
// to whom, and what it is about, beside what is said.
type Message struct {
	// From and To are the ids of the two nodes.
	From string `json:"from"`
	To   string `json:"to"`
	// Of is the sort of thing that it is about, each of which has kinds of its own:
	// what is said of a transfer is said of nothing else, whatever its kind and id.
	Of string `json:"of"`
	// Kind is what is said, and About the id of what it is said of, as a
	// transfer has one.
	Kind  string `json:"kind"`
	About string `json:"about"`
	// Body is the rest, which is of the kind and is not read here.
	Body []byte `json:"body"`
}

// whole is whether the message has all that one has, each as the text it is
// sent as. No node signs another, and none is read, whoever signed it.
func (m Message) whole() bool {
	for _, text := range []string{m.From, m.To, m.Of, m.Kind, m.About} {
		if text == "" || !utf8.ValidString(text) {
			return false
		}
	}
	return m.Body != nil
}

// signed is a message on its way.
type signed struct {
	Message   Message `json:"message"`
	Signature []byte  `json:"signature"`
}

// ErrUnsigned is of a text that no node wrote as a message, or not the one it
// says, or not to this node. Which of these is not said, and it is to be taken
// for nothing.
var ErrUnsigned = errors.New("it is no message from the node it names to this one")

// Sign is the message as it is sent, in the one form it has.
func (k *Key) Sign(m Message) ([]byte, error) {
	if m.Body == nil {
		m.Body = []byte{}
	}
	if !m.whole() {
		return nil, errors.New("a message says who it is from, to whom, of what sort and kind and about what")
	}
	said, err := m.signs()
	if err != nil {
		return nil, err
	}
	return json.Marshal(signed{m, ed25519.Sign(k.private, said)})
}

func (m Message) signs() ([]byte, error) {
	text, err := json.Marshal(m)
	return append([]byte(signedAs), text...), err
}

// Verify reads what was sent to the node to, and is ErrUnsigned for whatever
// is not signed by the key that the node it is from is known by. known has
// that for every node that is trusted, and for no other.
//
// The same message may come again: whoever reads it heeds what it is about.
func Verify(text []byte, to string, known func(from string) (ed25519.PublicKey, bool)) (Message, error) {
	var s signed
	if err := json.Unmarshal(text, &s); err != nil {
		return Message{}, ErrUnsigned
	}
	// Written again it is the same, or it was in another form than the one that
	// was signed.
	if again, err := json.Marshal(s); err != nil || !bytes.Equal(again, text) {
		return Message{}, ErrUnsigned
	}
	if !s.Message.whole() || to == "" || s.Message.To != to {
		return Message{}, ErrUnsigned
	}
	key, is := known(s.Message.From)
	if !is || len(key) != ed25519.PublicKeySize {
		return Message{}, ErrUnsigned
	}
	said, err := s.Message.signs()
	if err != nil || !ed25519.Verify(key, said, s.Signature) {
		return Message{}, ErrUnsigned
	}
	return s.Message, nil
}

// Addressed is the node that a text says it is to, by nobody's word but its own,
// or nothing: it is for saying that a message came which is not to be heeded, and
// for nothing else.
func Addressed(text []byte) string {
	var s signed
	if json.Unmarshal(text, &s) != nil {
		return ""
	}
	return s.Message.To
}
