// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The service run from outside (listener, control_sequences,
// session_sequences): every request's header, body and answer held to
// this package's verify, readers and writers. The steps themselves are run
// against the backends role by its listener's test.

type sequenceVectors struct {
	KeyHex   string         `json:"key_hex"`
	Listener []sequenceCase `json:"listener"`
	Control  []sequenceCase `json:"control_sequences"`
	Session  []sequenceCase `json:"session_sequences"`
}

type sequenceCase struct {
	Name      string            `json:"name"`
	Why       string            `json:"why"`
	Given     json.RawMessage   `json:"given" wire:"optional"`
	Steps     []json.RawMessage `json:"steps"`
	KeeperSaw json.RawMessage   `json:"keeper_saw" wire:"optional"`
}

// request is a request step, or the answer of one sent earlier.
type request struct {
	ID       string          `json:"id"`
	Route    *string         `json:"route"`
	Method   string          `json:"method"`
	Path     string          `json:"path"`
	Now      int64           `json:"now"`
	Headers  [][2]string     `json:"headers"`
	Body     json.RawMessage `json:"body"`
	Declared *int            `json:"declared"`
	Chunked  bool            `json:"chunked"`
	Status   int             `json:"status"`
	Answer   string          `json:"answer"`
	Closes   bool            `json:"closes"`
	AnswerOf string          `json:"answer_of"`
}

func loadSequences(t *testing.T) sequenceVectors {
	t.Helper()
	var v sequenceVectors
	wiretest.Load(t, "locus_backends.json", &v)
	return v
}

func (c sequenceCase) keyless() bool {
	var g struct {
		Keyless bool `json:"keyless"`
	}
	_ = json.Unmarshal(c.Given, &g)
	return g.Keyless
}

func messageTypeOf(body []byte) string {
	var m struct {
		Type string `json:"type"`
	}
	_ = json.Unmarshal(body, &m)
	return m.Type
}

// Every request of the sequences is signed at its now as its route's
// kind, every body answered 200 reads, and every answer is written back
// by this package to its bytes, a refusal at its status.
func TestEverySequenceRequestIsSignedReadAndAnsweredAsThisPackageWrites(t *testing.T) {
	v := loadSequences(t)
	k := NewKeys(rootKey(t, v.KeyHex))
	n := 0
	for _, cases := range [][]sequenceCase{v.Listener, v.Control, v.Session} {
		for _, c := range cases {
			answers := map[string]request{}
			var reqs []request
			for _, raw := range c.Steps {
				var r request
				if err := json.Unmarshal(raw, &r); err != nil {
					t.Fatal(err)
				}
				switch {
				case r.AnswerOf != "":
					answers[r.AnswerOf] = r
				case r.Route != nil || r.Path != "":
					reqs = append(reqs, r)
				}
			}
			for _, r := range reqs {
				n++
				if r.ID != "" {
					a := answers[r.ID]
					r.Status, r.Answer, r.Closes = a.Status, a.Answer, a.Closes
				}
				route := ""
				if r.Route != nil {
					route = *r.Route
				}
				held(t, k, c, r, route)
			}
		}
	}
	if n < 150 {
		t.Fatalf("only %d requests", n)
	}
}

func held(t *testing.T, k Keys, c sequenceCase, r request, route string) {
	t.Helper()
	body := text(t, r.Body)
	var auth []string
	for _, h := range r.Headers {
		if strings.EqualFold(h[0], macenvelope.AuthHeader) {
			auth = append(auth, h[1])
		}
	}
	if len(auth) == 1 && !(c.keyless() && r.Status == 401) && (route == "control" || route == "session" || route == "close") {
		var hash, refused string
		if route == "control" {
			_, hash, refused = k.VerifyControl(auth[0], r.Now)
		} else {
			_, hash, refused = k.VerifyInvoke(auth[0], r.Now)
		}
		switch {
		case refused != "" && r.Status != 401:
			t.Errorf("%s: a header refused %s is answered %d", c.Name, refused, r.Status)
		case refused == "" && r.Status == 401 && r.Closes:
			t.Errorf("%s: a header that verifies is refused before its body", c.Name)
		case refused == "" && r.Status != 401 && r.Declared == nil && !r.Chunked && !VerifyBody(hash, body):
			t.Errorf("%s: a body not the one its header hashed is answered %d", c.Name, r.Status)
		}
	}
	if r.Status != 200 {
		var refusal struct {
			Error string         `json:"error"`
			Held  *protocol.Held `json:"held"`
		}
		if err := json.Unmarshal([]byte(r.Answer), &refusal); err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		written := string(WriteRefusal(refusal.Error))
		if refusal.Held != nil {
			b, err := WriteCapacity(*refusal.Held)
			if err != nil {
				t.Fatal(err)
			}
			written = string(b)
		}
		if status, ok := Status(refusal.Error); !ok || status != r.Status || written != r.Answer {
			t.Errorf("%s: refused %s at %d written %s", c.Name, refusal.Error, r.Status, written)
		}
		return
	}
	switch route {
	case "health":
		if ReadHealth(body) != nil || string(WriteHealth()) != r.Answer {
			t.Errorf("%s: health", c.Name)
		}
	case "close":
		if _, err := ReadClose(body); err != nil || string(WriteClosed()) != r.Answer {
			t.Errorf("%s: the close %v", c.Name, err)
		}
	case "control":
		if _, err := ReadControl(body); err != nil {
			t.Errorf("%s: a control body answered 200 does not read: %v", c.Name, err)
			return
		}
		controlAnswer(t, messageTypeOf(body), r.Answer)
	case "session":
		if _, err := ReadSession(body); err != nil {
			t.Errorf("%s: a session body answered 200 does not read: %v", c.Name, err)
			return
		}
		sessionAnswer(t, messageTypeOf(body), r.Answer)
	default:
		t.Errorf("%s: a request on no route answered 200", c.Name)
	}
}

func controlAnswer(t *testing.T, typ, answer string) {
	t.Helper()
	switch typ {
	case "hello":
		writesAs(t, answer, WriteHello)
	case "reconcile", "release":
		writesAs(t, answer, WriteReleased)
	case "sync":
		writesAs(t, answer, WriteSync)
	case "renew":
		writesAs(t, answer, WriteRenew)
	case "status":
		writesAs(t, answer, WriteStatus)
	case "home":
		writesAs(t, answer, WriteHome)
	case "homes":
		writesAs(t, answer, WriteHomes)
	case "remove_disk":
		writesAs(t, answer, WriteRemoveDisk)
	default:
		t.Errorf("no answer of %s", typ)
	}
}

func sessionAnswer(t *testing.T, typ, answer string) {
	t.Helper()
	switch typ {
	case "open":
		writesAs(t, answer, WriteOpen)
	case "send", "input", "resize":
		writesAs(t, answer, WriteSessionStatus)
	case "recv":
		writesAs(t, answer, WriteRecv)
	case "output":
		writesAs(t, answer, WriteOutput)
	case "packs_hold":
		writesAs(t, answer, WritePacksHold)
	case "packs_put":
		writesAs(t, answer, WritePacksPut)
	default:
		t.Errorf("no answer of %s", typ)
	}
}
