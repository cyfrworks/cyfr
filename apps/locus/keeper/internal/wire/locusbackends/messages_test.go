// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// codecVectors is the part of contracts/vectors/locus_backends.json the
// readers' and writers' tests read: every message's body and answers, the
// invalid messages, the refusals and the capacity refusal. A section's
// keys, header and seal are other tests', taken whole here.
type codecVectors struct {
	Version int `json:"version"`
	Owner   struct {
		Athanor    string `json:"athanor"`
		Server     string `json:"server"`
		Generation uint64 `json:"generation"`
		Epoch      uint64 `json:"epoch"`
	} `json:"owner"`
	Hello           codecCase      `json:"hello"`
	Reconcile       codecCase      `json:"reconcile"`
	Sync            codecCase      `json:"sync"`
	Renew           codecCase      `json:"renew"`
	Release         codecCase      `json:"release"`
	Status          codecCase      `json:"status"`
	Home            codecCase      `json:"home"`
	Homes           codecCase      `json:"homes"`
	RemoveDisk      codecCase      `json:"remove_disk"`
	Open            codecCase      `json:"open"`
	OpenTerminal    codecCase      `json:"open_terminal"`
	OpenApart       codecCase      `json:"open_apart"`
	OpenPacks       codecCase      `json:"open_packs"`
	Send            codecCase      `json:"send"`
	Recv            codecCase      `json:"recv"`
	Input           codecCase      `json:"input"`
	Output          codecCase      `json:"output"`
	Resize          codecCase      `json:"resize"`
	PacksHold       codecCase      `json:"packs_hold"`
	PacksPut        codecCase      `json:"packs_put"`
	Close           codecCase      `json:"close"`
	Statuses        map[string]int `json:"statuses"`
	InvalidMessages []invalidBody  `json:"invalid_messages"`
	InvalidCloses   []invalidBody  `json:"invalid_closes"`
	Refusals        []struct {
		Code   string `json:"code"`
		Status int    `json:"status"`
		Body   string `json:"body"`
	} `json:"refusals"`
	CapacityHeld struct {
		Held    protocol.Held   `json:"held"`
		Body    string          `json:"body"`
		Invalid json.RawMessage `json:"invalid"`
	} `json:"capacity_held"`
	RefusedHosts struct {
		Comment string `json:"comment"`
		Valid   []struct {
			Type  string                 `json:"type"`
			Body  string                 `json:"body"`
			Hosts []protocol.RefusedHost `json:"hosts"`
		} `json:"valid"`
		Invalid []struct {
			Name  string `json:"name"`
			Type  string `json:"type"`
			Error string `json:"error"`
			Body  string `json:"body"`
		} `json:"invalid"`
	} `json:"refused_hosts"`
	EndedBy struct {
		Comment json.RawMessage `json:"comment"`
		Valid   []struct {
			Type    string  `json:"type"`
			Body    string  `json:"body"`
			EndedBy *string `json:"ended_by" wire:"required,null"`
		} `json:"valid"`
		Invalid json.RawMessage `json:"invalid"`
	} `json:"ended_by"`
}

// invalidBody is a body refused with its error, answered with its
// refusal.
type invalidBody struct {
	Name    string `json:"name"`
	Body    string `json:"body"`
	Error   string `json:"error"`
	Refusal string `json:"refusal"`
}

// codecCase is one message's section: its body and its answers. Its
// signature is taken whole.
type codecCase struct {
	Body             string          `json:"body"`
	Answer           string          `json:"answer"`
	AnswerEnded      string          `json:"answer_ended" wire:"optional"`
	AnswerMemory     string          `json:"answer_memory" wire:"optional"`
	AnswerErrors     string          `json:"answer_errors" wire:"optional"`
	AnswerErrorsKept string          `json:"answer_errors_kept" wire:"optional"`
	AnswerKept       string          `json:"answer_kept" wire:"optional"`
	AnswerHeld       string          `json:"answer_held" wire:"optional"`
	AnswerVM         string          `json:"answer_vm" wire:"optional"`
	InvalidAnswers   json.RawMessage `json:"invalid_answers" wire:"optional"`
	Canonical        json.RawMessage `json:"canonical"`
	Fields           json.RawMessage `json:"fields"`
	Header           json.RawMessage `json:"header"`
	MAC              json.RawMessage `json:"mac"`
	Ts               json.RawMessage `json:"ts" wire:"optional"`
}

func loadCodec(t *testing.T) codecVectors {
	t.Helper()
	var v codecVectors
	wiretest.Load(t, "locus_backends.json", &v)
	return v
}

// messageWire is a read message as its body's members, an absent one left
// out, as Prima's encode_control/1, encode_session/1 and encode_close/1
// write it back: written, a read reproduces its body byte for byte.
func messageWire(t *testing.T, m any) map[string]any {
	t.Helper()
	w := map[string]any{"version": Version}
	owner := func(o OwnerRef) map[string]any { return map[string]any{"athanor": o.Athanor, "server": o.Server} }
	epochs := func(owners []OwnerEpoch) []any {
		out := []any{}
		for _, o := range owners {
			out = append(out, map[string]any{"athanor": o.Athanor, "server": o.Server, "e": o.E})
		}
		return out
	}
	lifetime := func(program, homeID, key, mode, lifetime string) {
		w["program"], w["key"], w["mode"], w["lifetime"] = program, key, mode, lifetime
		if homeID != "" {
			w["home_id"] = homeID
		}
	}
	if typed, ok := m.(interface{ Type() string }); ok {
		w["type"] = typed.Type()
	}
	switch m := m.(type) {
	case *Hello:
		w["g"], w["cyfr_boot"] = m.G, m.CyfrBoot
	case *Reconcile:
		w["keep"] = epochs(m.Keep)
	case *Sync:
		w["owner"], w["e"], w["lease_ms"], w["idle_ms"] = owner(m.Owner), m.E, m.LeaseMs, m.IdleMs
		if m.Sealed != nil {
			w["sealed"] = map[string]any{"enc": m.Sealed.Enc, "ciphertext": m.Sealed.Ciphertext}
		}
		if m.Environment != nil {
			w["environment"] = json.RawMessage(m.Environment)
		}
		if m.AthanorMemoryBytes != 0 {
			w["athanor_memory_bytes"] = m.AthanorMemoryBytes
		}
		programs := []any{}
		for _, p := range m.Programs {
			program := map[string]any{"name": p.Name, "command": p.Command, "env_names": p.EnvNames, "home": p.Home}
			if p.HomeMaxBytes != nil {
				program["home_max_bytes"] = *p.HomeMaxBytes
			}
			if p.Hosts != nil {
				program["hosts"] = p.Hosts
			}
			if p.Packs {
				program["packs"] = true
			}
			if p.Shared {
				program["shared"] = true
			}
			programs = append(programs, program)
		}
		w["programs"] = programs
	case *Renew:
		w["lease_ms"], w["owners"] = m.LeaseMs, epochs(m.Owners)
	case *Release:
		w["owners"] = epochs(m.Owners)
	case *StatusMessage:
		owners := []any{}
		for _, o := range m.Owners {
			owners = append(owners, owner(o))
		}
		w["owners"], w["nonce"] = owners, m.Nonce
	case *Home:
		w["op"], w["athanor"], w["home_id"] = m.Op, m.Athanor, m.HomeID
		if m.AthanorMemoryBytes != 0 {
			w["athanor_memory_bytes"] = m.AthanorMemoryBytes
		}
	case *Homes:
	case *RemoveDisk:
		w["athanor"] = m.Athanor
	case *Open:
		w["owner"], w["e"], w["argv"], w["nonce"] = owner(m.Owner), m.E, m.Argv, m.Nonce
		lifetime(m.Program, m.HomeID, m.Key, m.Mode, m.Lifetime)
		if m.Rows != 0 || m.Cols != 0 {
			w["rows"], w["cols"] = m.Rows, m.Cols
		}
		if m.Packs != "" {
			w["packs"] = m.Packs
		}
		if m.Apart {
			w["apart"] = true
		}
	case *Send:
		w["owner"], w["e"], w["session"], w["lines"] = owner(m.Owner), m.E, m.Session, m.Lines
		if m.Rests {
			w["rests"] = true
		}
	case *Recv:
		w["owner"], w["e"], w["session"], w["after"], w["max_wait_ms"] = owner(m.Owner), m.E, m.Session, m.After, m.MaxWaitMs
	case *Input:
		w["owner"], w["e"], w["session"], w["bytes"] = owner(m.Owner), m.E, m.Session, base64.StdEncoding.EncodeToString(m.Bytes)
	case *Output:
		w["owner"], w["e"], w["session"], w["after"], w["max_wait_ms"] = owner(m.Owner), m.E, m.Session, m.After, m.MaxWaitMs
	case *Resize:
		w["owner"], w["e"], w["session"], w["rows"], w["cols"] = owner(m.Owner), m.E, m.Session, m.Rows, m.Cols
	case *PacksHold:
		w["owner"], w["e"], w["digest"] = owner(m.Owner), m.E, m.Digest
		lifetime(m.Program, m.HomeID, m.Key, m.Mode, m.Lifetime)
	case *PacksPut:
		w["owner"], w["e"], w["digest"], w["seq"], w["last"] = owner(m.Owner), m.E, m.Digest, m.Seq, m.Last
		w["part"] = base64.StdEncoding.EncodeToString(m.Part)
		lifetime(m.Program, m.HomeID, m.Key, m.Mode, m.Lifetime)
	case Close:
		w["owner"], w["e"] = owner(m.Owner), m.E
		lifetime(m.Program, m.HomeID, m.Key, m.Mode, m.Lifetime)
	default:
		t.Fatalf("no wire for %T", m)
	}
	return w
}

// writtenBack is whether m, read from body, writes back to it.
func writtenBack(t *testing.T, m any, body string) {
	t.Helper()
	got, err := wirejson.Write(messageWire(t, m))
	if err != nil {
		t.Fatalf("%T: %v", m, err)
	}
	if string(got) != body {
		t.Errorf("%T reads back as\n%s\nnot\n%s", m, got, body)
	}
}

func TestEveryControlBodyReadsToTheMessageItSays(t *testing.T) {
	v := loadCodec(t)
	for _, c := range []struct {
		typ  string
		body string
	}{
		{"hello", v.Hello.Body}, {"reconcile", v.Reconcile.Body}, {"sync", v.Sync.Body},
		{"renew", v.Renew.Body}, {"release", v.Release.Body}, {"status", v.Status.Body},
		{"home", v.Home.Body}, {"homes", v.Homes.Body}, {"remove_disk", v.RemoveDisk.Body},
	} {
		m, err := ReadControl([]byte(c.body))
		if err != nil {
			t.Fatalf("%s: %v", c.typ, err)
		}
		if m.Type() != c.typ {
			t.Errorf("%s reads as a %s", c.typ, m.Type())
		}
		writtenBack(t, m, c.body)
	}

	m, _ := ReadControl([]byte(v.Sync.Body))
	sync := m.(*Sync)
	if sync.Owner != (OwnerRef{v.Owner.Athanor, v.Owner.Server}) || sync.E != v.Owner.Epoch {
		t.Errorf("the sync names %+v at %d", sync.Owner, sync.E)
	}
}

func TestEverySessionBodyReadsToTheMessageItSaysForTheVectorsOwner(t *testing.T) {
	v := loadCodec(t)
	owner := OwnerRef{v.Owner.Athanor, v.Owner.Server}
	for _, c := range []struct {
		name, typ string
		body      string
	}{
		{"open", "open", v.Open.Body}, {"open_terminal", "open", v.OpenTerminal.Body},
		{"open_apart", "open", v.OpenApart.Body}, {"open_packs", "open", v.OpenPacks.Body}, {"send", "send", v.Send.Body},
		{"recv", "recv", v.Recv.Body}, {"input", "input", v.Input.Body},
		{"output", "output", v.Output.Body}, {"resize", "resize", v.Resize.Body},
		{"packs_hold", "packs_hold", v.PacksHold.Body}, {"packs_put", "packs_put", v.PacksPut.Body},
	} {
		m, err := ReadSession([]byte(c.body))
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if m.Type() != c.typ {
			t.Errorf("%s reads as a %s", c.name, m.Type())
		}
		writtenBack(t, m, c.body)
		w := messageWire(t, m)
		if w["owner"].(map[string]any)["athanor"] != owner.Athanor || w["owner"].(map[string]any)["server"] != owner.Server || w["e"] != v.Owner.Epoch {
			t.Errorf("%s names %v at %v", c.name, w["owner"], w["e"])
		}
	}

	m, _ := ReadSession([]byte(v.OpenTerminal.Body))
	if o := m.(*Open); o.Mode != "terminal" || o.Rows != 40 || o.Cols != 120 {
		t.Errorf("the terminal open is %+v", o)
	}
	m, _ = ReadSession([]byte(v.PacksPut.Body))
	if p := m.(*PacksPut); string(p.Part) != "hello" || p.Seq != 0 || !p.Last {
		t.Errorf("the put is %+v", p)
	}
}

func TestACloseReadsToTheLifetimeItNames(t *testing.T) {
	v := loadCodec(t)
	c, err := ReadClose([]byte(v.Close.Body))
	if err != nil {
		t.Fatal(err)
	}
	if c.Owner != (OwnerRef{v.Owner.Athanor, v.Owner.Server}) || c.E != v.Owner.Epoch ||
		c.Program != "fetch" || c.HomeID != "" || c.Key != "mcp" || c.Mode != "run" {
		t.Errorf("the close is %+v", c)
	}
	writtenBack(t, c, v.Close.Body)
}

// readMessage is Prima's test's read_message/1: a body whose type is one
// of these by the session reader, every other by the control reader.
func readMessage(body string) *ReadError {
	var head struct {
		Type any `json:"type"`
	}
	_ = json.Unmarshal([]byte(body), &head)
	switch head.Type {
	case "open", "send", "recv", "input", "output", "resize", "packs_hold", "packs_put":
		_, err := ReadSession([]byte(body))
		return err
	}
	_, err := ReadControl([]byte(body))
	return err
}

func TestEveryInvalidMessageIsRefusedWithItsErrorAndItsRefusal(t *testing.T) {
	v := loadCodec(t)
	if len(v.InvalidMessages) == 0 {
		t.Fatal("no invalid messages")
	}
	for _, c := range v.InvalidMessages {
		err := readMessage(c.Body)
		if err == nil {
			t.Errorf("%s reads", c.Name)
			continue
		}
		if err.Kind != c.Error || err.Refusal() != c.Refusal {
			t.Errorf("%s: refused %s, answered %s; want %s, %s", c.Name, err.Kind, err.Refusal(), c.Error, c.Refusal)
		}
		if strings.Contains(err.Error(), c.Body) {
			t.Errorf("%s: the error quotes the body", c.Name)
		}
	}
}

func TestEveryInvalidCloseIsRefusedWithItsErrorAndItsRefusal(t *testing.T) {
	v := loadCodec(t)
	if len(v.InvalidCloses) == 0 {
		t.Fatal("no invalid closes")
	}
	for _, c := range v.InvalidCloses {
		_, err := ReadClose([]byte(c.Body))
		if err == nil {
			t.Errorf("%s reads", c.Name)
			continue
		}
		if err.Kind != c.Error || err.Refusal() != c.Refusal {
			t.Errorf("%s: refused %s, answered %s; want %s, %s", c.Name, err.Kind, err.Refusal(), c.Error, c.Refusal)
		}
	}
}

func TestABodyOfOneRouteIsNoMessageOfAnother(t *testing.T) {
	v := loadCodec(t)
	for _, c := range []struct {
		name string
		read func() *ReadError
		want ReadError
	}{
		{"a sync as a session message", func() *ReadError { _, e := ReadSession([]byte(v.Sync.Body)); return e }, ReadError{Kind: "unknown_type"}},
		{"an open as a control message", func() *ReadError { _, e := ReadControl([]byte(v.Open.Body)); return e }, ReadError{Kind: "unknown_type"}},
		{"a close as a session message", func() *ReadError { _, e := ReadSession([]byte(v.Close.Body)); return e }, ReadError{Kind: "missing_field", Name: "type"}},
		{"an open as a close", func() *ReadError { _, e := ReadClose([]byte(v.Open.Body)); return e }, ReadError{Kind: "unknown_field", Name: "argv"}},
	} {
		if err := c.read(); err == nil || *err != c.want {
			t.Errorf("%s: %v, not %v", c.name, err, &c.want)
		}
	}
}

func TestTheHealthBodyIsTheVersionAloneAndAnyOtherIsRefused(t *testing.T) {
	v := loadCodec(t)
	health := `{"version":` + wireInt(v.Version) + `}`
	if err := ReadHealth([]byte(health)); err != nil {
		t.Fatalf("%s: %v", health, err)
	}
	for body, want := range map[string]ReadError{
		`{"version":1}`:           {Kind: "version"},
		`{}`:                      {Kind: "version"},
		`{"version":14.0}`:        {Kind: "version"},
		`{"version":14,"x":1}`:    {Kind: "unknown_field", Name: "x"},
		`[]`:                      {Kind: "not_json"},
		`{"version":14,"version"`: {Kind: "not_json"},
	} {
		if err := ReadHealth([]byte(body)); err == nil || *err != want {
			t.Errorf("%s: %v, not %v", body, err, &want)
		}
	}
}

func wireInt(n int) string {
	b, _ := wirejson.Write(n)
	return string(b)
}

func TestABodyIsBoundedBeforeItIsParsed(t *testing.T) {
	for _, c := range []struct {
		route string
		max   int
		read  func([]byte) *ReadError
		what  string
	}{
		{"control", MaxControlBytes, func(b []byte) *ReadError { _, e := ReadControl(b); return e }, "control"},
		{"session", MaxSessionBytes, func(b []byte) *ReadError { _, e := ReadSession(b); return e }, "session"},
		{"close", MaxControlBytes, func(b []byte) *ReadError { _, e := ReadClose(b); return e }, "control"},
	} {
		at := c.read(bytes.Repeat([]byte(" "), c.max))
		if at == nil || at.Kind != "not_json" {
			t.Errorf("%s: a body at its bound is refused %v, not as no JSON", c.route, at)
		}
		past := c.read(bytes.Repeat([]byte(" "), c.max+1))
		if past == nil || *past != (ReadError{Kind: "too_large", What: c.what}) || past.Refusal() != "too_large" {
			t.Errorf("%s: a body past its bound is refused %v", c.route, past)
		}
	}
}

func TestABodyAtAnotherVersionIsRefusedBeforeItsTypeIsRead(t *testing.T) {
	for _, c := range []struct {
		body string
		read func([]byte) *ReadError
	}{
		{`{"version":1,"type":"nope"}`, func(b []byte) *ReadError { _, e := ReadControl(b); return e }},
		{`{"type":"hello"}`, func(b []byte) *ReadError { _, e := ReadControl(b); return e }},
		{`{"version":"9","type":"hello","g":3,"cyfr_boot":"b"}`, func(b []byte) *ReadError { _, e := ReadControl(b); return e }},
		{`{"version":14.0,"type":"hello","g":3,"cyfr_boot":"b"}`, func(b []byte) *ReadError { _, e := ReadControl(b); return e }},
		{`{"version":1,"type":"open"}`, func(b []byte) *ReadError { _, e := ReadSession(b); return e }},
		{`{"version":1,"type":"close"}`, func(b []byte) *ReadError { _, e := ReadClose(b); return e }},
	} {
		if err := c.read([]byte(c.body)); err == nil || err.Kind != "version" || err.Refusal() != "version" {
			t.Errorf("%s: %v", c.body, err)
		}
	}
}

// changed is body with change applied to its members, written again.
func changed(t *testing.T, body string, change func(map[string]any)) []byte {
	t.Helper()
	d := json.NewDecoder(strings.NewReader(body))
	d.UseNumber()
	var m map[string]any
	if err := d.Decode(&m); err != nil {
		t.Fatal(err)
	}
	change(m)
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func member(m map[string]any, path ...any) map[string]any {
	var v any = m
	for _, step := range path {
		switch step := step.(type) {
		case string:
			v = v.(map[string]any)[step]
		case int:
			v = v.([]any)[step]
		}
	}
	return v.(map[string]any)
}

func TestEachRefusalNamesItsMemberByItsPathInPrimasOrder(t *testing.T) {
	v := loadCodec(t)
	control := func(b []byte) *ReadError { _, e := ReadControl(b); return e }
	session := func(b []byte) *ReadError { _, e := ReadSession(b); return e }
	closing := func(b []byte) *ReadError { _, e := ReadClose(b); return e }
	program := func(change func(map[string]any)) func(map[string]any) {
		return func(m map[string]any) { change(member(m, "programs", 0)) }
	}
	second := func(change func(map[string]any)) func(map[string]any) {
		return func(m map[string]any) {
			p := map[string]any{}
			for k, v := range member(m, "programs", 0) {
				p[k] = v
			}
			change(p)
			m["programs"] = append(m["programs"].([]any), p)
		}
	}
	argv := make([]any, MaxArgv+1)
	for i := range argv {
		argv[i] = "a"
	}
	for _, c := range []struct {
		name   string
		read   func([]byte) *ReadError
		body   string
		change func(map[string]any)
		want   ReadError
	}{
		{"a vault reference in the second program's command", control, v.Sync.Body,
			second(func(p map[string]any) { p["name"], p["command"] = "other", "npx VAULT:token" }),
			ReadError{Kind: "vault_reference", Name: "programs[1].command"}},
		{"a program named twice", control, v.Sync.Body, second(func(map[string]any) {}),
			ReadError{Kind: "duplicate", Name: "programs[1].name"}},
		{"a variable named twice", control, v.Sync.Body,
			program(func(p map[string]any) { p["env_names"] = []any{"API_TOKEN", "API_TOKEN"} }),
			ReadError{Kind: "duplicate", Name: "programs[0].env_names[1]"}},
		{"a reserved prefix", control, v.Sync.Body,
			program(func(p map[string]any) { p["env_names"] = []any{"A", "CYFR_X"} }),
			ReadError{Kind: "reserved_env_name", Name: "CYFR_X"}},
		{"a variable of the keeper's form but not the backends'", control, v.Sync.Body,
			program(func(p map[string]any) { p["env_names"] = []any{"lower"} }),
			ReadError{Kind: "invalid_field", Name: "programs[0].env_names[0]"}},
		{"two members a program has not, the least first", control, v.Sync.Body,
			program(func(p map[string]any) { p["zeta"], p["alpha"] = 1, 1 }),
			ReadError{Kind: "unknown_field", Name: "programs[0].alpha"}},
		{"a command of Unicode whitespace alone", control, v.Sync.Body,
			program(func(p map[string]any) { p["command"] = "  　" }),
			ReadError{Kind: "invalid_field", Name: "programs[0].command"}},
		{"a command of whitespace past the bound, empty before too long", control, v.Sync.Body,
			program(func(p map[string]any) { p["command"] = strings.Repeat(" ", MaxCommandBytes+1) }),
			ReadError{Kind: "invalid_field", Name: "programs[0].command"}},
		{"a command past the bound", control, v.Sync.Body,
			program(func(p map[string]any) { p["command"] = strings.Repeat("x", MaxCommandBytes+1) }),
			ReadError{Kind: "too_large", What: "command"}},
		{"a command with a NUL", control, v.Sync.Body,
			program(func(p map[string]any) { p["command"] = "npx\x00" }),
			ReadError{Kind: "invalid_field", Name: "programs[0].command"}},
		{"a program that loads no packs naming them", control, v.Sync.Body,
			program(func(p map[string]any) { p["packs"] = false }),
			ReadError{Kind: "invalid_field", Name: "programs[0].packs"}},
		{"a kept home's bound of zero", control, v.Sync.Body,
			program(func(p map[string]any) { p["home"], p["home_max_bytes"] = "kept", 0 }),
			ReadError{Kind: "invalid_field", Name: "programs[0].home_max_bytes"}},
		{"too many hosts", control, v.Sync.Body,
			program(func(p map[string]any) {
				hosts := []any{}
				for i := 0; i <= protocol.MaxHosts; i++ {
					hosts = append(hosts, "h"+wireInt(i)+".example.com")
				}
				p["hosts"] = hosts
			}),
			ReadError{Kind: "invalid_field", Name: "programs[0].hosts"}},
		{"an owner that is no object", control, v.Sync.Body, func(m map[string]any) { m["owner"] = "x" },
			ReadError{Kind: "invalid_field", Name: "owner"}},
		{"a lease past any integer's range", control, v.Sync.Body,
			func(m map[string]any) { m["lease_ms"] = json.Number("100000000000000000000000000000") },
			ReadError{Kind: "out_of_range", Name: "lease_ms"}},
		{"a negative idle period", control, v.Sync.Body, func(m map[string]any) { m["idle_ms"] = -1 },
			ReadError{Kind: "invalid_field", Name: "idle_ms"}},
		{"a ceiling past 2^53 − 1", control, v.Sync.Body,
			func(m map[string]any) { m["athanor_memory_bytes"] = json.Number("9007199254740992") },
			ReadError{Kind: "invalid_field", Name: "athanor_memory_bytes"}},
		{"a status owner without a server", control, v.Status.Body,
			func(m map[string]any) { delete(member(m, "owners", 0), "server") },
			ReadError{Kind: "missing_field", Name: "owners[0].server"}},
		{"a renewed owner at epoch zero", control, v.Renew.Body,
			func(m map[string]any) { member(m, "owners", 0)["e"] = 0 },
			ReadError{Kind: "invalid_field", Name: "owners[0].e"}},
		{"a home id that is a path", control, v.Home.Body, func(m map[string]any) { m["home_id"] = "../x" },
			ReadError{Kind: "invalid_field", Name: "home_id"}},
		{"an open's packs that are no digest, named as a digest", session, v.OpenPacks.Body,
			func(m map[string]any) { m["packs"] = "sha256:AB" },
			ReadError{Kind: "invalid_field", Name: "digest"}},
		{"a run open naming a size", session, v.Open.Body, func(m map[string]any) { m["cols"] = 80 },
			ReadError{Kind: "unknown_field", Name: "cols"}},
		{"a terminal open naming no size", session, v.OpenTerminal.Body,
			func(m map[string]any) { delete(m, "rows"); delete(m, "cols") },
			ReadError{Kind: "missing_field", Name: "rows"}},
		{"too many arguments", session, v.Open.Body, func(m map[string]any) { m["argv"] = argv },
			ReadError{Kind: "too_many", What: "argv"}},
		{"an argument with a NUL", session, v.Open.Body, func(m map[string]any) { m["argv"] = []any{"a", "b\x00"} },
			ReadError{Kind: "invalid_field", Name: "argv[1]"}},
		{"a key past its bound", session, v.Open.Body,
			func(m map[string]any) { m["key"] = strings.Repeat("k", MaxKeyBytes+1) },
			ReadError{Kind: "invalid_field", Name: "key"}},
		{"a put past the last seq", session, v.PacksPut.Body, func(m map[string]any) { m["seq"] = MaxPackSeq + 1 },
			ReadError{Kind: "out_of_range", Name: "seq"}},
		{"a put's part past its bound", session, v.PacksPut.Body,
			func(m map[string]any) {
				m["part"] = base64.StdEncoding.EncodeToString(make([]byte, MaxPackPartBytes+1))
			},
			ReadError{Kind: "too_large", What: "part"}},
		{"a put's part that is no base64", session, v.PacksPut.Body, func(m map[string]any) { m["part"] = "not base64!" },
			ReadError{Kind: "invalid_field", Name: "part"}},
		{"a line with a NUL", session, v.Send.Body, func(m map[string]any) { m["lines"] = []any{"a", "b\x00"} },
			ReadError{Kind: "invalid_field", Name: "lines[1]"}},
		{"a line past its bound", session, v.Send.Body,
			func(m map[string]any) { m["lines"] = []any{strings.Repeat("x", MaxLineBytes+1)} },
			ReadError{Kind: "too_large", What: "line"}},
		{"a negative wait", session, v.Recv.Body, func(m map[string]any) { m["max_wait_ms"] = -1 },
			ReadError{Kind: "invalid_field", Name: "max_wait_ms"}},
		{"a session's owner without an athanor", session, v.Recv.Body,
			func(m map[string]any) { delete(member(m, "owner"), "athanor") },
			ReadError{Kind: "missing_field", Name: "owner.athanor"}},
		{"a close naming a type", closing, v.Close.Body, func(m map[string]any) { m["type"] = "close" },
			ReadError{Kind: "unknown_field", Name: "type"}},
		{"a close of no lifetime", closing, v.Close.Body, func(m map[string]any) { m["lifetime"] = "lt_soon" },
			ReadError{Kind: "invalid_field", Name: "lifetime"}},
	} {
		err := c.read(changed(t, c.body, c.change))
		if err == nil || *err != c.want {
			t.Errorf("%s: %v, not %v", c.name, err, &c.want)
		}
	}
}
