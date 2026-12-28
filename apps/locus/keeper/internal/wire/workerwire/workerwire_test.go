// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package workerwire

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"

	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
)

// vectors is the part of contracts/vectors/worker_api.json that holds
// Prima.WorkerWire at a function's boundary.
type vectors struct {
	Version           int               `json:"version"`
	Routes            map[string]string `json:"routes"`
	MaxBodyBytes      int               `json:"max_body_bytes"`
	MaxReportAttempts int               `json:"max_report_attempts"`
	Requests          []struct {
		Callback string `json:"callback"`
		Body     string `json:"body"`
		Answer   string `json:"answer"`
		// Held by the listener's and workerauth's tests, not compared here.
		Fields   json.RawMessage `json:"fields"`
		Header   json.RawMessage `json:"header"`
		Refusals json.RawMessage `json:"refusals"`
	} `json:"requests"`
	RequestBodies []struct {
		Why      string          `json:"why"`
		Body     string          `json:"body"`
		Callback string          `json:"callback" wire:"optional"`
		Args     json.RawMessage `json:"args" wire:"optional"`
		Error    *string         `json:"error"`
		// Go is the Go reader's own answer where the two ends differ.
		Go *struct {
			Error string `json:"error"`
		} `json:"go"`
	} `json:"request_bodies"`
	Answers []struct {
		Why     string          `json:"why"`
		Answer  string          `json:"answer"`
		Reading string          `json:"reading"`
		Ok      json.RawMessage `json:"ok" wire:"optional"`
		Error   string          `json:"error" wire:"optional"`
		Fields  json.RawMessage `json:"fields" wire:"optional"`
	} `json:"answers"`
	AnswerWrites []struct {
		Why    string          `json:"why"`
		Write  string          `json:"write"`
		Ok     json.RawMessage `json:"ok" wire:"optional"`
		Error  string          `json:"error" wire:"optional"`
		Fields json.RawMessage `json:"fields" wire:"optional"`
		Op     string          `json:"op" wire:"optional"`
		Args   json.RawMessage `json:"args" wire:"optional"`
		Bytes  string          `json:"bytes"`
	} `json:"answer_writes"`
	BaseURLs []struct {
		Text string  `json:"text"`
		Base *string `json:"base" wire:"null,required"`
	} `json:"base_urls"`
	HostURLs []struct {
		Text string  `json:"text"`
		Base *string `json:"base" wire:"null,required"`
	} `json:"host_urls"`
	KeeperRefusals []struct {
		Why    string  `json:"why"`
		Code   *string `json:"code" wire:"null,required"`
		Answer string  `json:"answer"`
		// Held by workerapi's test, which reads each refusal itself.
		Reason     json.RawMessage `json:"reason"`
		Message    json.RawMessage `json:"message"`
		Held       json.RawMessage `json:"held" wire:"optional"`
		ElixirOnly bool            `json:"elixir_only" wire:"optional"`
	} `json:"keeper_refusals"`
}

func load(t *testing.T) vectors {
	t.Helper()
	var v vectors
	wiretest.Load(t, "worker_api.json", &v)
	return v
}

func read(t *testing.T, raw []byte) any {
	t.Helper()
	v, err := wirejson.Read(raw)
	if err != nil {
		t.Fatalf("%s: %v", raw, err)
	}
	return v
}

func written(t *testing.T, v any) string {
	t.Helper()
	b, err := wirejson.Write(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestTheWiresFiguresAreTheVectors(t *testing.T) {
	v := load(t)
	if v.Version != Version || v.MaxBodyBytes != MaxBodyBytes || v.MaxReportAttempts != MaxReportAttempts {
		t.Fatalf("version %d, body bound %d, report attempts %d; the package's %d, %d, %d",
			v.Version, v.MaxBodyBytes, v.MaxReportAttempts, Version, MaxBodyBytes, MaxReportAttempts)
	}
	for callback, route := range v.Routes {
		if WorkerRoute(callback) != route {
			t.Errorf("%s's route %q", callback, WorkerRoute(callback))
		}
		if c, ok := WorkerCallback(route); !ok || c != callback {
			t.Errorf("%s reads as %q", route, c)
		}
	}
	if _, ok := WorkerCallback("/worker/v1/attach"); ok {
		t.Error("attach is no worker route")
	}
}

// Every body reads as its callback, or is refused with its error, the
// version first; and every request of the vectors reads and writes back
// to its bytes.
func TestEveryRequestBodyReadsAsPrimaReadsIt(t *testing.T) {
	v := load(t)
	if len(v.RequestBodies) < 20 {
		t.Fatalf("%d bodies", len(v.RequestBodies))
	}
	differences := 0
	for _, c := range v.RequestBodies {
		if c.Go != nil {
			differences++
			if _, err := wirejson.Read([]byte(c.Body)); err == nil || err.Error() != c.Go.Error {
				t.Errorf("%s: read with %v; Go refuses it %s", c.Why, err, c.Go.Error)
			}
			continue
		}
		callback, args, err := ReadRequestBody(workerapi.Callbacks(), read(t, []byte(c.Body)))
		switch {
		case c.Error != nil:
			if err == nil || err.Error() != *c.Error {
				t.Errorf("%s: %v, want %s", c.Why, err, *c.Error)
			}
		case err != nil || callback != c.Callback || written(t, args) != written(t, read(t, c.Args)):
			t.Errorf("%s: %s %v, %v", c.Why, callback, args, err)
		}
	}
	if differences == 0 {
		t.Error("no body states the depth the two ends differ at")
	}
	if len(v.Requests) < 3 {
		t.Fatalf("%d requests", len(v.Requests))
	}
	for _, r := range v.Requests {
		callback, args, err := ReadRequestBody(workerapi.Callbacks(), read(t, []byte(r.Body)))
		if err != nil || callback != r.Callback || written(t, RequestBody(callback, args)) != r.Body {
			t.Errorf("%s: %s, %v", r.Callback, written(t, RequestBody(callback, args)), err)
		}
	}
	if _, _, err := ReadRequestBody(workerapi.Callbacks(), nil); !errors.Is(err, ErrMalformed) {
		t.Error("null")
	}
}

func TestEveryAnswerReadsAsPrimaReadsIt(t *testing.T) {
	v := load(t)
	if len(v.Answers) < 15 {
		t.Fatalf("%d answers", len(v.Answers))
	}
	for _, c := range v.Answers {
		r, value, name, fields := ReadAnswer(read(t, []byte(c.Answer)))
		switch c.Reading {
		case "ok":
			if r != Answered || written(t, value) != written(t, read(t, c.Ok)) {
				t.Errorf("%s: %v %v", c.Why, r, value)
			}
		case "error":
			if r != Refused || name != c.Error || written(t, fields) != written(t, read(t, c.Fields)) {
				t.Errorf("%s: %v %q %v", c.Why, r, name, fields)
			}
		case "lost":
			if r != Lost {
				t.Errorf("%s: %v", c.Why, r)
			}
		default:
			t.Errorf("%s: no reading %q", c.Why, c.Reading)
		}
	}
	for _, r := range v.Requests {
		reading, value, name, fields := ReadAnswer(read(t, []byte(r.Answer)))
		var back wirejson.Ordered
		switch reading {
		case Answered:
			back = Ok(value)
		case Refused:
			back = Error(name, fields)
		default:
			t.Fatalf("%s's answer is lost", r.Callback)
		}
		if written(t, back) != r.Answer {
			t.Errorf("%s's answer writes back as %s", r.Callback, written(t, back))
		}
	}
}

func TestEveryAnswerAndBodyIsWrittenAsPrimaWritesIt(t *testing.T) {
	v := load(t)
	if len(v.AnswerWrites) < 5 {
		t.Fatalf("%d writes", len(v.AnswerWrites))
	}
	for _, c := range v.AnswerWrites {
		var w wirejson.Ordered
		switch c.Write {
		case "ok":
			w = Ok(read(t, c.Ok))
		case "error":
			w = Error(c.Error, read(t, c.Fields).(map[string]any))
		case "request":
			w = RequestBody(c.Op, read(t, c.Args))
		default:
			t.Fatalf("%s: no writer %q", c.Why, c.Write)
		}
		if got := written(t, w); got != c.Bytes {
			t.Errorf("%s: %s, want %s", c.Why, got, c.Bytes)
		}
	}
}

// A start refused for each of the keeper's refusals is answered the 503
// the vector names, byte for byte: held alone for room, the refusal's
// reason and sentence for any other.
func TestEveryKeeperRefusalIsAnsweredTheStartsRefusalPrimaReads(t *testing.T) {
	v := load(t)
	answered := map[string]bool{}
	for _, c := range v.KeeperRefusals {
		if c.ElixirOnly {
			continue
		}
		var held map[string]any
		if len(c.Held) > 0 {
			held = read(t, c.Held).(map[string]any)
		}
		w := StartRefusal(workerapi.KeeperRefusal(*c.Code, held))
		if got := written(t, w); got != c.Answer {
			t.Errorf("%s: %s, want %s", c.Why, got, c.Answer)
		}
		answered[w[1].Value.(string)] = true
	}
	if !answered["unavailable"] || !answered["no_memory"] {
		t.Errorf("the vector's refusals answer only %v", answered)
	}
}

// Every address CYFR is called at reads as Prima reads it: a base URL
// whose host is not written in brackets.
func TestEveryHostURLReadsAsPrimaReadsIt(t *testing.T) {
	v := load(t)
	if len(v.HostURLs) < 10 {
		t.Fatalf("%d host URLs", len(v.HostURLs))
	}
	for _, c := range v.HostURLs {
		base, ok := HostURL(c.Text)
		switch {
		case c.Base == nil && ok:
			t.Errorf("%q reads as %q", c.Text, base)
		case c.Base != nil && (!ok || base != *c.Base):
			t.Errorf("%q reads as %q, %v; want %q", c.Text, base, ok, *c.Base)
		}
	}
}

// TestEveryTextReadAsABaseURLIsDialedWhereItIsWritten holds what BaseURL
// is for: the host and port network.ParseURI reads, as Elixir's URI.parse/1
// does and the core's client dials, are those written in the text, the
// bracket's content for a bracketed address and the scheme's port where
// none is written.
func TestEveryTextReadAsABaseURLIsDialedWhereItIsWritten(t *testing.T) {
	v := load(t)
	var texts []string
	for _, c := range v.BaseURLs {
		texts = append(texts, c.Text)
	}
	for _, c := range v.HostURLs {
		texts = append(texts, c.Text)
	}
	for _, text := range texts {
		base, ok := BaseURL(text)
		if !ok {
			continue
		}
		scheme, authority, _ := strings.Cut(base, "://")
		authority = strings.TrimPrefix(authority, "@")
		var host, port string
		if bracketed, isBracketed := strings.CutPrefix(authority, "["); isBracketed {
			host, port, _ = strings.Cut(bracketed, "]")
		} else {
			var named bool
			host, port, named = strings.Cut(authority, ":")
			if named {
				port = ":" + port
			}
		}
		if port == "" {
			port = map[string]string{"http": "80", "https": "443"}[strings.ToLower(scheme)]
		} else {
			port = strings.TrimPrefix(port, ":")
		}
		u := network.ParseURI(text)
		if u.Host == nil || *u.Host != host || u.Port == nil || *u.Port != port {
			t.Errorf("%q is dialed at %v:%v; written %q:%q", text, deref(u.Host), deref(u.Port), host, port)
		}
	}
}

func deref(s *string) string {
	if s == nil {
		return "<none>"
	}
	return *s
}

func TestEveryBaseURLReadsAsPrimaReadsIt(t *testing.T) {
	v := load(t)
	if len(v.BaseURLs) < 30 {
		t.Fatalf("%d base URLs", len(v.BaseURLs))
	}
	for _, c := range v.BaseURLs {
		base, ok := BaseURL(c.Text)
		switch {
		case c.Base == nil && ok:
			t.Errorf("%q reads as %q", c.Text, base)
		case c.Base != nil && (!ok || base != *c.Base):
			t.Errorf("%q reads as %q, %v; want %q", c.Text, base, ok, *c.Base)
		}
	}
}
