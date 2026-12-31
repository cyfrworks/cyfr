// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
)

// refusal is what is no question, or no answer.
type refusal struct{ Why, Text string }

// contract is the whole of contracts/vectors/place_wire.json. What it has and this does
// not is an error.
type contract struct {
	Comment, Version string
	Bounds           struct {
		TextBytes   int `json:"text_bytes"`
		AnswerBytes int `json:"answer_bytes"`
		WithinMS    int `json:"within_ms"`
	}
	Socket []struct {
		Why       string
		Home, UID int
		AsksFor   string `json:"asks_for"`
		Is        *string
	}
	Asks []struct {
		Why string
		Ask struct {
			V, Home, Op, Handle string
			Memory              int64 `json:"memory_bytes"`
			Processors          int64
			Node                string `json:"node_id"`
			Leaves              string
			Last                bool
		}
		Bytes string
	}
	AsksRefused   []refusal                     `json:"asks_refused"`
	FramesRefused []struct{ Why, Bytes string } `json:"frames_refused"`
	Answers       []struct {
		Why    string
		Answer told
		Bytes  string
	}
	AnswersRefused []refusal `json:"answers_refused"`
}

func wire(t *testing.T) (c contract) {
	t.Helper()
	text, err := os.ReadFile("../../../contracts/vectors/place_wire.json")
	must(t, err)
	read := json.NewDecoder(bytes.NewReader(text))
	read.DisallowUnknownFields()
	must(t, read.Decode(&c))
	return c
}

func unhex(t *testing.T, text string) []byte {
	t.Helper()
	is, err := hex.DecodeString(text)
	must(t, err)
	return is
}

func TestTheWireIsAsTheContractHasIt(t *testing.T) {
	c := wire(t)
	if c.Version != version || c.Bounds.TextBytes != mostAsked || c.Bounds.WithinMS != int(answersWithin.Milliseconds()) {
		t.Errorf("it is %s with %+v", c.Version, c.Bounds)
	}
	for _, one := range c.Asks {
		text, err := homesock.ReadText(bytes.NewReader(unhex(t, one.Bytes)), mostAsked)
		must(t, err)
		q, err := reads(text)
		is := one.Ask
		want := question{home: is.Home, handle: is.Handle, releases: is.Op == "release", memory: is.Memory, processors: is.Processors, node: is.Node, leaves: is.Leaves, last: is.Last}
		if err != nil || q != want {
			t.Errorf("%s: it is read as %+v, %v", one.Why, q, err)
		}
	}
	for _, one := range c.AsksRefused {
		if q, err := reads([]byte(one.Text)); !errors.Is(err, homesock.ErrText) || q != (question{}) {
			t.Errorf("%s: it is read as %+v, %v", one.Why, q, err)
		}
	}
	for _, one := range c.Answers {
		text := one.Answer.text()
		if hex.EncodeToString(text) != one.Bytes || len(text)-4 > c.Bounds.AnswerBytes {
			t.Errorf("%s: it is written as %s", one.Why, text[4:])
		}
		if shown := fmt.Sprintf("%v %+v %s", one.Answer, one.Answer, one.Answer); one.Answer.Credential != "" && strings.Contains(shown, one.Answer.Credential) {
			t.Errorf("%s: it prints as %s", one.Why, shown)
		}
	}
}

// socket is where a home of the node's asks, whose user is that.
func (n *node) socket(home string, user int) string {
	n.Helper()
	// Another user has to pass through to it.
	folder, err := os.MkdirTemp("", "place.")
	must(n.T, err)
	n.Cleanup(func() { _ = os.RemoveAll(folder) })
	must(n.T, os.Chmod(folder, 0o711))
	at := filepath.Join(folder, "place.sock")
	end, err := n.Answer(home, at, folder, user, user)
	must(n.T, err)
	n.ending = sync.OnceValue(end.Close)
	n.Cleanup(func() { _ = n.ending() })
	return at
}

func TestWhatIsNoQuestionIsNotAnsweredAtTheSocket(t *testing.T) {
	c, n := wire(t), begins(t, "a", 0)
	at := n.socket(home, user())
	about, err := os.Lstat(at)
	must(t, err)
	if about.Mode() != os.ModeSocket|0o600 {
		t.Errorf("it has mode %v", about.Mode())
	}
	for _, one := range c.AsksRefused {
		if said, _ := asksAt(at, user(), homesock.WithLength([]byte(one.Text))); len(said) != 0 {
			t.Errorf("%s: it is answered %q", one.Why, said)
		}
	}
	for _, one := range c.FramesRefused {
		if said, _ := asksAt(at, user(), unhex(t, one.Bytes)); len(said) != 0 {
			t.Errorf("%s: it is answered %q", one.Why, said)
		}
	}
	// It answers the next all the same.
	if said, err := asksAt(at, user(), unhex(t, c.Asks[0].Bytes)); err != nil || !bytes.Contains(said, []byte(`"is":"unavailable"`)) {
		t.Errorf("it is answered %q, %v", said, err)
	}
}

func TestAHomesOwnUserAloneIsAnswered(t *testing.T) {
	c := wire(t)
	n := begins(t, "a", 0)
	if _, err := n.Answer(home, filepath.Join(t.TempDir(), "place.sock"), t.TempDir(), 0, 0); !errors.Is(err, errRoot) {
		t.Errorf("a home that is root's is answered: %v", err)
	}
	// Whoever may connect, it is the kernel's word that counts: so the mode lets all.
	// Only root is another user: whoever else runs this is the home's own.
	at, others := n.socket(home, user()), os.Geteuid() == 0
	for _, open := range []bool{false, true} {
		if open {
			must(t, os.Chmod(at, 0o666))
		}
		for _, one := range c.Socket {
			if one.UID == one.Home {
				one.UID = user()
			} else if !others {
				continue
			}
			asked := map[string]any{"v": version, "home": map[string]string{"own": home, "another": other}[one.AsksFor], "op": "place", "handle": "h_1", "memory_bytes": 1, "processors": 1}
			text, err := json.Marshal(asked)
			must(t, err)
			said, _ := asksAt(at, one.UID, homesock.WithLength(text))
			switch {
			case one.Is == nil && len(said) != 0:
				t.Errorf("%s: it is answered %q", one.Why, said)
			case one.Is != nil && !bytes.Contains(said, []byte(`"is":"`+*one.Is+`"`)):
				t.Errorf("%s: it is answered %q, and not that it is %s", one.Why, said, *one.Is)
			}
		}
	}
}
