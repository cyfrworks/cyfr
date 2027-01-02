// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"encoding/json"
	"slices"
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
	code := "ok"
	if r.Status != 200 {
		var refusal struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal([]byte(r.Answer), &refusal)
		code = refusal.Error
	}
	switch decided := codecDecides(k, c, r, route, body, auth, code); decided {
	case "":
	case "read":
		if slices.Contains(codecOnly, code) {
			t.Errorf("%s: a body the codec reads is answered %s", c.Name, code)
		}
	default:
		if decided != code {
			t.Errorf("%s: the codec decides %s, the step %s", c.Name, decided, code)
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
	case "retire_home":
		writesAs(t, answer, WriteRetireHome)
	case "disks":
		writesAs(t, answer, WriteDisks)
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

// The refusals an owner or the service decides before a body is read, and
// those the codec alone decides.
var (
	beforeBodyByOwner = []string{"stale_boot", "stale_control", "unknown_owner", "stale_epoch", "epoch_ahead", "lapsed", "replay", "nonce_cache_full"}
	codecOnly         = []string{"version", "too_large", "too_many_owners", "unauthorized"}
)

// codecDecides is what the codec alone decides of a request: "ok" for
// health it reads, a refusal for its route, its one header, its bound, its
// body's hash or its body, "read" for a body it reads and leaves to an
// owner or the keeper, and "" where the step's answer is one an owner
// decides before the body is read.
func codecDecides(k Keys, c sequenceCase, r request, route string, body []byte, auth []string, code string) string {
	method := r.Method
	if method == "" {
		method = "POST"
	}
	size := len(body)
	if r.Declared != nil {
		size = *r.Declared
	}
	switch {
	case method != "POST" || route == "":
		return "bad_request"
	case len(auth) > 1:
		return "unauthorized"
	case route == "health" && size > MaxHealthBytes:
		return "too_large"
	case route == "health":
		if err := ReadHealth(body); err != nil {
			return err.Refusal()
		}
		return "ok"
	case c.keyless() || len(auth) != 1:
		return "unauthorized"
	}
	var hash, refused string
	if route == "control" {
		_, hash, refused = k.VerifyControl(auth[0], r.Now)
	} else {
		_, hash, refused = k.VerifyInvoke(auth[0], r.Now)
	}
	bound := MaxControlBytes
	if route == "session" {
		bound = MaxSessionBytes
	}
	switch {
	case refused != "":
		return "unauthorized"
	case slices.Contains(beforeBodyByOwner, code):
		return ""
	case size > bound:
		return "too_large"
	case !VerifyBody(hash, body):
		return "unauthorized"
	}
	var err *ReadError
	switch route {
	case "control":
		_, err = ReadControl(body)
	case "session":
		_, err = ReadSession(body)
	default:
		_, err = ReadClose(body)
	}
	if err != nil {
		return err.Refusal()
	}
	return "read"
}

// An owner a session message reaches past its owner's check is live at
// that instant, by the leases its syncs and renewals gave it, and one
// answered lapsed is not.
func TestAnOwnerASessionMessageReachesIsLiveAndALapsedOneIsNot(t *testing.T) {
	v := loadSequences(t)
	k := NewKeys(rootKey(t, v.KeyHex))
	type version struct {
		athanor, server string
		g, e            uint64
	}
	n := 0
	for _, cases := range [][]sequenceCase{v.Listener, v.Control, v.Session} {
		for _, c := range cases {
			if c.keyless() {
				continue
			}
			deadline := map[version]int64{}
			for _, raw := range c.Steps {
				var r request
				_ = json.Unmarshal(raw, &r)
				if r.Route == nil || len(r.Headers) != 1 {
					continue
				}
				body := text(t, r.Body)
				switch *r.Route {
				case "control":
					f, _, refused := k.VerifyControl(r.Headers[0][1], r.Now)
					if refused != "" || r.Status != 200 {
						continue
					}
					m, err := ReadControl(body)
					if err != nil {
						continue
					}
					switch m := m.(type) {
					case *Sync:
						deadline[version{m.Owner.Athanor, m.Owner.Server, f.Generation, m.E}] = r.Now + int64(m.LeaseMs)
					case *Renew:
						var a RenewAnswer
						_ = json.Unmarshal([]byte(r.Answer), &a)
						for _, o := range a.Renewed {
							deadline[version{o.Athanor, o.Server, f.Generation, o.E}] = r.Now + int64(m.LeaseMs)
						}
					}
				case "session":
					f, _, refused := k.VerifyInvoke(r.Headers[0][1], r.Now)
					code := "ok"
					if r.Status != 0 && r.Status != 200 {
						var refusal struct {
							Error string `json:"error"`
						}
						_ = json.Unmarshal([]byte(r.Answer), &refusal)
						code = refusal.Error
					}
					if refused != "" || slices.Contains([]string{"unauthorized", "stale_boot", "unknown_owner", "stale_epoch", "epoch_ahead"}, code) {
						continue
					}
					n++
					end, ok := deadline[version{f.Athanor, f.Server, f.Generation, f.Epoch}]
					switch {
					case !ok:
						t.Errorf("%s: a session message of an owner no sync admitted", c.Name)
					case code == "lapsed" && r.Now < end:
						t.Errorf("%s: lapsed at %d, its lease ends %d", c.Name, r.Now, end)
					case code != "lapsed" && r.Now >= end:
						t.Errorf("%s: answered %s at %d, its lease ended %d", c.Name, code, r.Now, end)
					}
				}
			}
		}
	}
	if n < 50 {
		t.Fatalf("only %d session messages past their owner's check", n)
	}
}

// An answer a step says is still awaited is one sent before it, not
// answered yet, and answered by a later step.
func TestAnAwaitedAnswerIsOneSentAndAnsweredLater(t *testing.T) {
	v := loadSequences(t)
	n := 0
	for _, cases := range [][]sequenceCase{v.Listener, v.Control, v.Session} {
		for _, c := range cases {
			sent, answered, awaited := map[string]bool{}, map[string]bool{}, map[string]bool{}
			for _, raw := range c.Steps {
				var s struct {
					ID       string `json:"id"`
					AnswerOf string `json:"answer_of"`
					Awaiting string `json:"awaiting"`
				}
				_ = json.Unmarshal(raw, &s)
				switch {
				case s.Awaiting != "":
					n++
					if !sent[s.Awaiting] || answered[s.Awaiting] {
						t.Errorf("%s: awaiting %s, not sent or answered already", c.Name, s.Awaiting)
					}
					awaited[s.Awaiting] = true
				case s.AnswerOf != "":
					answered[s.AnswerOf] = true
				case s.ID != "":
					sent[s.ID] = true
				}
			}
			for id := range awaited {
				if !answered[id] {
					t.Errorf("%s: %s is awaited and never answered", c.Name, id)
				}
			}
		}
	}
	if n < 4 {
		t.Fatalf("only %d awaited answers", n)
	}
}
