// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package identity

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"reflect"
	"strings"
	"testing"
)

// group is who one node knows, each by its key.
type group map[string]ed25519.PublicKey

func (g group) known(id string) (ed25519.PublicKey, bool) {
	key, is := g[id]
	return key, is
}

func message() Message {
	return Message{From: "node-1", To: "node-2", Kind: "custody", About: "a transfer", Body: []byte("<sealed>\x00\xff")}
}

func TestAMessageIsReadByWhomItIsToAndAsItWasSigned(t *testing.T) {
	key := load(t, t.TempDir())
	knows := group{"node-1": key.Public()}
	for _, body := range [][]byte{[]byte("<sealed>\x00\xff"), {}, bytes.Repeat([]byte{7}, 3<<20)} {
		m := message()
		m.Body = body
		text, err := key.Sign(m)
		must(t, err)
		if got, err := Verify(text, "node-2", knows.known); err != nil || !reflect.DeepEqual(got, m) {
			t.Errorf("%d bytes: %v", len(body), err)
		}
	}
	// One that has no body has an empty one.
	m := message()
	m.Body = nil
	text, err := key.Sign(m)
	must(t, err)
	if got, err := Verify(text, "node-2", knows.known); err != nil || len(got.Body) != 0 {
		t.Errorf("%+v, %v", got, err)
	}
	// It is the same each time, for whoever compares two.
	if again, err := key.Sign(m); err != nil || !bytes.Equal(again, text) {
		t.Errorf("it is signed as %s and as %s, %v", text, again, err)
	}
}

func TestAMessageThatSaysTooLittleIsNotSigned(t *testing.T) {
	key := load(t, t.TempDir())
	for what, change := range map[string]func(*Message){
		"nobody":             func(m *Message) { m.From = "" },
		"to nobody":          func(m *Message) { m.To = "" },
		"of no kind":         func(m *Message) { m.Kind = "" },
		"about nothing":      func(m *Message) { m.About = "" },
		"what is no text":    func(m *Message) { m.About = "a\xff" },
		"by whom is no text": func(m *Message) { m.From = "\xc0" },
	} {
		m := message()
		change(&m)
		if text, err := key.Sign(m); err == nil {
			t.Errorf("%s: %s", what, text)
		}
	}
}

func TestWhatIsNotSignedByTheNodeItNamesIsRefused(t *testing.T) {
	key, other := load(t, t.TempDir()), load(t, t.TempDir())
	knows := group{"node-1": key.Public(), "node-3": other.Public()}
	text, err := key.Sign(message())
	must(t, err)
	refused := func(what string, text []byte, to string, by group) {
		t.Helper()
		if got, err := Verify(text, to, by.known); !errors.Is(err, ErrUnsigned) || !reflect.DeepEqual(got, Message{}) {
			t.Errorf("%s: %+v, %v", what, got, err)
		}
	}
	refused("to another", text, "node-3", knows)
	refused("from one that is not known", text, "node-2", group{"node-3": other.Public()})
	refused("from one that has another key", text, "node-2", group{"node-1": other.Public()})
	refused("from one whose key is none", text, "node-2", group{"node-1": nil})
	refused("from one whose key is cut off", text, "node-2", group{"node-1": key.Public()[:31]})

	// No bit of it is another.
	for i := range text {
		for bit := range 8 {
			changed := bytes.Clone(text)
			changed[i] ^= 1 << bit
			refused(string(changed), changed, "node-2", knows)
		}
	}
	// What it says is each signed, and by its own name.
	for what, change := range map[string]func(*Message){
		"another sender":      func(m *Message) { m.From = "node-3" },
		"another kind":        func(m *Message) { m.Kind = "ready" },
		"another transfer":    func(m *Message) { m.About = "another" },
		"another body":        func(m *Message) { m.Body = append(m.Body, 'x') },
		"kind and about swap": func(m *Message) { m.Kind, m.About = m.About, m.Kind },
	} {
		var is signed
		must(t, json.Unmarshal(text, &is))
		change(&is.Message)
		changed, err := json.Marshal(is)
		must(t, err)
		refused(what, changed, "node-2", knows)
	}
	// The same said in another form is not what was signed.
	said := string(text)
	for what, other := range map[string]string{
		"nothing": "", "no object": "[]", "null": "null", "nothing in it": "{}", "cut off": said[:len(said)-1],
		"something after it": said + "{}", "a line's end": said + "\n", "a space": strings.Replace(said, ":", ": ", 1),
		"a member it does not have": strings.Replace(said, `{"message"`, `{"more":1,"message"`, 1),
		"a member that is twice":    strings.Replace(said, `"kind"`, `"kind":"ready","kind"`, 1),
		"a member in capitals":      strings.Replace(said, `"kind"`, `"Kind"`, 1),
		"a letter as its number":    strings.Replace(said, "custody", `\u0063ustody`, 1),
		"a body that is null":       strings.Replace(said, `"body":"`+"PHNlYWxlZD4A/w==", `"body":null,"x":"`, 1),
	} {
		if other == said {
			t.Fatalf("%s: nothing was changed", what)
		}
		refused(what, []byte(other), "node-2", knows)
	}
	// What is signed for something else is no message.
	m := message()
	bare, err := json.Marshal(m)
	must(t, err)
	loose, err := json.Marshal(signed{m, ed25519.Sign(key.private, bare)})
	must(t, err)
	refused("signed as no message", loose, "node-2", knows)
}

// A null body reads as none and would be written as null again, which no node
// signs.
func TestABodyThatIsNullIsNoMessages(t *testing.T) {
	key := load(t, t.TempDir())
	m := message()
	m.Body = nil
	said, err := m.signs()
	must(t, err)
	text, err := json.Marshal(signed{m, ed25519.Sign(key.private, said)})
	must(t, err)
	if _, err := Verify(text, "node-2", group{"node-1": key.Public()}.known); !errors.Is(err, ErrUnsigned) {
		t.Errorf("it was read: %v", err)
	}
}
