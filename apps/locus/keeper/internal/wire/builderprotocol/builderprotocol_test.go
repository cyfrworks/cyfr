// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builderprotocol

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"maps"
	"reflect"
	"slices"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

const vectorFile = "locus_builds.json"

// vectors is the part of tests/fixtures/locus_builds.json the builds
// service's side reads. listener, counted and invalid_lines are read by
// the listener's and the client's tests, and log's cases by the log's.
type vectors struct {
	Version           int               `json:"version"`
	Domain            string            `json:"domain"`
	Service           string            `json:"service"`
	Label             string            `json:"label"`
	AuthHeader        string            `json:"auth_header"`
	WindowMs          int64             `json:"window_ms"`
	Routes            map[string]string `json:"routes"`
	Statuses          map[string]int    `json:"statuses"`
	Bounds            map[string]int64  `json:"bounds"`
	Languages         []string          `json:"languages"`
	LanguageFor       map[string]string `json:"language_for"`
	Stages            []string          `json:"stages"`
	ComponentWasm     string            `json:"component_wasm"`
	ComponentLockfile string            `json:"component_lockfile"`
	KeyHex            string            `json:"key_hex"`
	RequestKeyHex     string            `json:"request_key_hex"`
	KeyText           struct {
		Valid   []string `json:"valid"`
		Invalid []string `json:"invalid"`
	} `json:"key_text"`
	Request struct {
		Fields    fields `json:"fields"`
		Body      string `json:"body"`
		Ts        uint64 `json:"ts"`
		Nonce     string `json:"nonce"`
		Canonical string `json:"canonical"`
		MAC       string `json:"mac"`
		Header    string `json:"header"`
	} `json:"request"`
	HealthRequest struct {
		Body     string   `json:"body"`
		AlsoRead []string `json:"also_read"`
	} `json:"health_request"`
	Lines        lines `json:"lines"`
	AuthRejected []struct {
		Name    string `json:"name"`
		Header  string `json:"header"`
		Body    string `json:"body"`
		Now     int64  `json:"now"`
		Refusal string `json:"refusal"`
	} `json:"auth_rejected"`
	AuthAccepted []struct {
		Name   string `json:"name"`
		Header string `json:"header"`
		Body   string `json:"body"`
		Now    int64  `json:"now"`
		Ts     uint64 `json:"ts"`
		Nonce  string `json:"nonce"`
	} `json:"auth_accepted"`
	InvalidRequests       []invalidRequest `json:"invalid_requests"`
	InvalidHealthRequests []invalidRequest `json:"invalid_health_requests"`
	RequestReads          []struct {
		Name       string     `json:"name"`
		Body       *string    `json:"body"`
		Synthesize *synthesis `json:"synthesize"`
		Fields     fields     `json:"fields"`
	} `json:"request_reads"`
	Writes []write    `json:"writes"`
	Log    logSection `json:"log"`
}

// fields are a request as it reads: its sources by path, or, for many,
// their count and the digest the comment defines.
type fields struct {
	AthanorID     string            `json:"athanor_id"`
	Language      string            `json:"language"`
	TargetType    string            `json:"target_type"`
	Resolve       bool              `json:"resolve"`
	Deadline      json.Number       `json:"deadline"`
	Sources       map[string]string `json:"sources" wire:"optional"`
	SourcesCount  *int              `json:"sources_count"`
	SourcesSHA256 *string           `json:"sources_sha256"`
}

type invalidRequest struct {
	Name          string          `json:"name"`
	Body          *string         `json:"body"`
	Synthesize    *synthesis      `json:"synthesize"`
	DeclaredBytes *int64          `json:"declared_bytes"`
	Error         string          `json:"error"`
	Class         string          `json:"class"`
	Reason        json.RawMessage `json:"reason" wire:"optional"`
	Status        int             `json:"status"`
	Answer        *string         `json:"answer"`
	Unknown       []string        `json:"unknown" wire:"optional"`
}

type outputCase struct {
	Path   string `json:"path"`
	Size   uint64 `json:"size"`
	Digest string `json:"digest"`
}

type resultLine struct {
	Language   string       `json:"language"`
	TargetType string       `json:"target_type"`
	Outputs    []outputCase `json:"outputs"`
	Body       string       `json:"body"`
}

type lines struct {
	Progress struct {
		Stage   string `json:"stage"`
		Message string `json:"message"`
		Body    string `json:"body"`
	} `json:"progress"`
	Output struct {
		Path  string `json:"path"`
		Seq   uint64 `json:"seq"`
		Bytes string `json:"bytes"`
		Body  string `json:"body"`
	} `json:"output"`
	ComponentResult resultLine `json:"component_result"`
	TinctureResult  resultLine `json:"tincture_result"`
	Health          struct {
		Toolchains map[string]struct {
			Available   bool   `json:"available"`
			Command     string `json:"command"`
			Description string `json:"description"`
		} `json:"toolchains"`
		Body string `json:"body"`
	} `json:"health"`
	Refusals []struct {
		Class  string          `json:"class"`
		Reason json.RawMessage `json:"reason"`
		Body   string          `json:"body"`
		// Sentence is how the client describes the refusal; reading an
		// answer is the client's.
		Sentence string `json:"sentence"`
	} `json:"refusals"`
	// Streams are answers the client reads.
	Streams json.RawMessage `json:"streams"`
}

// write is one encoder's input and what it writes of it: its body, or
// for a long line its size and digest, or the error it refuses it with.
type write struct {
	Name     string          `json:"name"`
	Line     string          `json:"line"`
	Input    json.RawMessage `json:"input"`
	Body     *string         `json:"body"`
	Bytes    *int            `json:"bytes"`
	SHA256   *string         `json:"sha256"`
	Error    *string         `json:"error"`
	Sentence *string         `json:"sentence"`
}

type logSection struct {
	ReserveBytes int    `json:"reserve_bytes"`
	CutMessage   string `json:"cut_message"`
	PieceBytes   int    `json:"piece_bytes"`
	// Cases are the service's log, which the builds role makes later.
	Cases []struct {
		Name  string `json:"name"`
		Lines []struct {
			Stage   string          `json:"stage"`
			Message json.RawMessage `json:"message"`
		} `json:"lines"`
		Admitted       []string `json:"admitted" wire:"optional"`
		AdmittedLines  int      `json:"admitted_lines"`
		AdmittedSHA256 *string  `json:"admitted_sha256"`
		Charged        int      `json:"charged"`
	} `json:"cases"`
	Sentences []struct {
		Name           string          `json:"name"`
		Text           json.RawMessage `json:"text"`
		Sentence       *string         `json:"sentence"`
		SentenceBytes  *int            `json:"sentence_bytes"`
		SentenceSHA256 *string         `json:"sentence_sha256"`
	} `json:"sentences"`
}

func load(t *testing.T) vectors {
	t.Helper()
	var v vectors
	wiretest.Load(t, vectorFile, &v)
	return v
}

// ————— the synthesize grammar —————

// pattern is a template and its fills: each @@ of the template, in
// order, is its fill's item written times times, joined by joiner, with
// {n} in the item its count from 1. An item is text or a pattern.
type pattern struct {
	Template string `json:"template"`
	Fills    []struct {
		Item   json.RawMessage `json:"item"`
		Times  int             `json:"times"`
		Joiner string          `json:"joiner"`
	} `json:"fills"`
}

// synthesis is a pattern and the SHA-256 of the text it makes.
type synthesis struct {
	pattern
	SHA256 string `json:"sha256"`
}

func (p pattern) make(t *testing.T) string {
	t.Helper()
	var b strings.Builder
	rest := p.Template
	for i, f := range p.Fills {
		before, after, found := strings.Cut(rest, "@@")
		if !found {
			t.Fatalf("fill %d of %q has no @@ left", i, p.Template)
		}
		b.WriteString(before)
		var item string
		if raw := bytes.TrimSpace(f.Item); len(raw) > 0 && raw[0] == '"' {
			wiretest.Value(t, raw, &item)
		} else {
			var inner pattern
			wiretest.Value(t, raw, &inner)
			item = inner.make(t)
		}
		for n := 1; n <= f.Times; n++ {
			if n > 1 {
				b.WriteString(f.Joiner)
			}
			b.WriteString(strings.ReplaceAll(item, "{n}", strconv.Itoa(n)))
		}
		rest = after
	}
	if strings.Contains(rest, "@@") {
		t.Fatalf("%q has an @@ no fill fills", p.Template)
	}
	b.WriteString(rest)
	return b.String()
}

// synthesize is the text s makes, held to its digest before it is used.
func synthesize(t *testing.T, s synthesis) string {
	t.Helper()
	text := s.make(t)
	if got := digestOf(text); got != s.SHA256 {
		t.Fatalf("a synthesis makes %d bytes of sha256 %s; the vector says %s", len(text), got, s.SHA256)
	}
	return text
}

func digestOf(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

// textOf is an input's text: JSON text, {"base64": b} for bytes that are
// no UTF-8, or {"synthesize": s}.
func textOf(t *testing.T, raw json.RawMessage) string {
	t.Helper()
	if trimmed := bytes.TrimSpace(raw); len(trimmed) > 0 && trimmed[0] == '"' {
		var s string
		wiretest.Value(t, trimmed, &s)
		return s
	}
	var o struct {
		Base64     *string    `json:"base64"`
		Synthesize *synthesis `json:"synthesize"`
	}
	wiretest.Value(t, raw, &o)
	switch {
	case o.Base64 != nil && o.Synthesize == nil:
		b, err := base64.StdEncoding.Strict().DecodeString(*o.Base64)
		if err != nil {
			t.Fatalf("%s: %v", raw, err)
		}
		return string(b)
	case o.Synthesize != nil && o.Base64 == nil:
		return synthesize(t, *o.Synthesize)
	}
	t.Fatalf("a text of neither or both forms: %s", raw)
	return ""
}

// Every synthesis in the vector makes its digest's text, so Go makes the
// bytes Elixir made from the same grammar, the listener's, the client's
// and the log's among them.
func TestEverySynthesisMakesItsDigest(t *testing.T) {
	var v struct {
		InvalidRequests json.RawMessage `json:"invalid_requests"`
		RequestReads    json.RawMessage `json:"request_reads"`
		Writes          json.RawMessage `json:"writes"`
		Log             json.RawMessage `json:"log"`
		InvalidLines    json.RawMessage `json:"invalid_lines"`
		Lines           json.RawMessage `json:"lines"`
	}
	wiretest.Load(t, vectorFile, &v)
	for name, raw := range map[string]json.RawMessage{
		"invalid_requests": v.InvalidRequests, "request_reads": v.RequestReads, "writes": v.Writes,
		"log": v.Log, "invalid_lines": v.InvalidLines, "lines": v.Lines,
	} {
		made := 0
		var find func(json.RawMessage)
		find = func(raw json.RawMessage) {
			switch trimmed := bytes.TrimSpace(raw); trimmed[0] {
			case '{':
				var members map[string]json.RawMessage
				if err := json.Unmarshal(trimmed, &members); err != nil {
					t.Fatal(err)
				}
				for member, value := range members {
					if member != "synthesize" {
						find(value)
						continue
					}
					var s synthesis
					wiretest.Value(t, value, &s)
					synthesize(t, s)
					made++
				}
			case '[':
				var items []json.RawMessage
				if err := json.Unmarshal(trimmed, &items); err != nil {
					t.Fatal(err)
				}
				for _, item := range items {
					find(item)
				}
			}
		}
		find(raw)
		if made == 0 {
			t.Errorf("%s holds no synthesis", name)
		}
		t.Logf("%s: %d syntheses", name, made)
	}
}

// ————— the protocol's data and its keys —————

func TestTheProtocolsDataIsTheVectors(t *testing.T) {
	v := load(t)
	if v.Version != Version {
		t.Errorf("version %d; the vector's %d", Version, v.Version)
	}
	if v.Domain != macenvelope.Domain || v.Service != Service || v.AuthHeader != macenvelope.AuthHeader {
		t.Errorf("domain %q, service %q, header %q; the vector's %q, %q, %q",
			macenvelope.Domain, Service, macenvelope.AuthHeader, v.Domain, v.Service, v.AuthHeader)
	}
	if macenvelope.Label("builds") != v.Label || Label != v.Label {
		t.Errorf("label %q and %q; the vector's %q", macenvelope.Label("builds"), Label, v.Label)
	}
	if v.WindowMs != WindowMs {
		t.Errorf("window %d ms; the vector's %d", WindowMs, v.WindowMs)
	}
	if routes := map[string]string{"build": BuildRoute, "health": HealthRoute}; !maps.Equal(routes, v.Routes) {
		t.Errorf("routes %v; the vector's %v", routes, v.Routes)
	}
	if !maps.Equal(statuses, v.Statuses) {
		t.Errorf("statuses %v; the vector's %v", statuses, v.Statuses)
	}
	bounds := map[string]int64{
		"max_source_bytes":      MaxSourceBytes,
		"max_source_files":      MaxSourceFiles,
		"max_request_bytes":     MaxRequestBytes,
		"max_output_bytes":      MaxOutputBytes,
		"max_output_files":      MaxOutputFiles,
		"max_output_path_bytes": MaxOutputPathBytes,
		"max_output_line_bytes": MaxOutputLineBytes,
		"max_chunk_bytes":       MaxChunkBytes,
		"max_result_line_bytes": MaxResultLineBytes,
		"max_line_size":         MaxLineSize,
		"max_line_bytes":        MaxLineBytes,
		"max_log_bytes":         MaxLogBytes,
	}
	if !maps.Equal(bounds, v.Bounds) {
		t.Errorf("bounds %v; the vector's %v", bounds, v.Bounds)
	}
	if !slices.Equal(languages, v.Languages) || !maps.Equal(languageFor, v.LanguageFor) || !slices.Equal(stages, v.Stages) {
		t.Errorf("languages %v, pairs %v, stages %v; the vector's %v, %v, %v",
			languages, languageFor, stages, v.Languages, v.LanguageFor, v.Stages)
	}
	if ComponentWasm != v.ComponentWasm || ComponentLockfile != v.ComponentLockfile {
		t.Errorf("outputs %q and %q; the vector's %q and %q", ComponentWasm, ComponentLockfile, v.ComponentWasm, v.ComponentLockfile)
	}
}

func TestTheRequestKeyIsDerivedFromTheServiceKey(t *testing.T) {
	v := load(t)
	root, ok := macenvelope.DecodeRoot(v.KeyHex)
	if !ok {
		t.Fatal("key_hex does not read")
	}
	if got := string(RequestKey(root).AppendHex(nil)); got != v.RequestKeyHex {
		t.Errorf("the request key %s; the vector's %s", got, v.RequestKeyHex)
	}
	if !RequestKey(macenvelope.Key{}).Zero() {
		t.Error("the zero key derives a request key")
	}
	for _, text := range v.KeyText.Valid {
		if key, ok := macenvelope.DecodeRoot(text); !ok || string(key.AppendHex(nil)) != v.KeyHex {
			t.Errorf("%q does not read as key_hex", text)
		}
	}
	for _, text := range v.KeyText.Invalid {
		if _, ok := macenvelope.DecodeRoot(text); ok {
			t.Errorf("%q reads as a key", text)
		}
	}
}

func requestKey(t *testing.T, v vectors) macenvelope.Key {
	t.Helper()
	root, ok := macenvelope.DecodeRoot(v.KeyHex)
	if !ok {
		t.Fatal("key_hex does not read")
	}
	return RequestKey(root)
}

// ————— authentication —————

func TestTheVectorsRequestVerifiesAndReads(t *testing.T) {
	v := load(t)
	r := v.Request
	auth, bodyHash, reason := VerifyHeader(requestKey(t, v), r.Header, int64(r.Ts))
	if reason != "" || auth != (Auth{Ts: r.Ts, Nonce: r.Nonce}) {
		t.Fatalf("the request's header verifies to %+v, %q; the vector's ts %d, nonce %q", auth, reason, r.Ts, r.Nonce)
	}
	if lines := strings.Split(r.Canonical, "\n"); bodyHash != lines[len(lines)-1] {
		t.Errorf("the header names body %s; the canonical string %s", bodyHash, lines[len(lines)-1])
	}
	// CYFR's side, as every reader reproduces it: the canonical string and
	// the header signed from the vector's key and fields.
	m := macenvelope.Message{"ts": r.Ts, "nonce": r.Nonce}
	if canonical, err := request.Canonical(m, []byte(r.Body)); err != nil || canonical != r.Canonical {
		t.Errorf("the canonical string is %q, %v; the vector's %q", canonical, err, r.Canonical)
	}
	if header, err := request.Header(requestKey(t, v), m, []byte(r.Body)); err != nil || header != r.Header || !strings.HasSuffix(header, " mac="+r.MAC) {
		t.Errorf("the header signed is %q, %v; the vector's %q with mac %s", header, err, r.Header, r.MAC)
	}
	if !VerifyBody(bodyHash, []byte(r.Body)) {
		t.Error("the request's body is not the one its header names")
	}
	got, err := ReadRequest([]byte(r.Body))
	if err != nil {
		t.Fatalf("the request does not read: %+v", err)
	}
	compareRead(t, "request", got, r.Fields)

	if len(v.HealthRequest.AlsoRead) == 0 {
		t.Fatal("no further health bodies")
	}
	for _, body := range append([]string{v.HealthRequest.Body}, v.HealthRequest.AlsoRead...) {
		if err := ReadHealthRequest([]byte(body)); err != nil {
			t.Errorf("the health request %s does not read: %+v", body, err)
		}
	}
}

func TestARefusalOfNoClassIsWrittenNowhere(t *testing.T) {
	var none Refusal
	if line, err := EncodeRefusal(none); err == nil || err.Kind != "invalid_field" || err.Name != "class" || line != nil {
		t.Errorf("the zero refusal writes %q, %+v", line, err)
	}
	if none.Class() != "" || none.Status() != 0 {
		t.Errorf("the zero refusal has class %q at %d", none.Class(), none.Status())
	}
}

func TestTheZeroKeyVerifiesNothing(t *testing.T) {
	v := load(t)
	if _, _, reason := VerifyHeader(macenvelope.Key{}, v.Request.Header, int64(v.Request.Ts)); reason != "bad_mac" {
		t.Errorf("the zero key answers %q for the vector's header; bad_mac is due", reason)
	}
}

func TestEveryRefusedHeaderIsRefusedForItsReason(t *testing.T) {
	v := load(t)
	key := requestKey(t, v)
	if len(v.AuthRejected) == 0 {
		t.Fatal("no refused headers")
	}
	for _, c := range v.AuthRejected {
		auth, bodyHash, reason := VerifyHeader(key, c.Header, c.Now)
		if reason == "" {
			// A header that verifies is refused by its body.
			if VerifyBody(bodyHash, []byte(c.Body)) {
				reason = "verified"
			} else {
				reason = "bad_mac"
			}
		} else if auth != (Auth{}) || bodyHash != "" {
			t.Errorf("%s: refused %q with %+v and body %q", c.Name, reason, auth, bodyHash)
		}
		if reason != c.Refusal {
			t.Errorf("%s: %q; the vector's %q", c.Name, reason, c.Refusal)
		}
	}
}

func TestEveryAcceptedHeaderVerifies(t *testing.T) {
	v := load(t)
	key := requestKey(t, v)
	if len(v.AuthAccepted) == 0 {
		t.Fatal("no accepted headers")
	}
	for _, c := range v.AuthAccepted {
		auth, bodyHash, reason := VerifyHeader(key, c.Header, c.Now)
		if reason != "" || auth != (Auth{Ts: c.Ts, Nonce: c.Nonce}) {
			t.Errorf("%s: %+v, %q; the vector's ts %d, nonce %q", c.Name, auth, reason, c.Ts, c.Nonce)
			continue
		}
		if !VerifyBody(bodyHash, []byte(c.Body)) {
			t.Errorf("%s: the body is not the one its header names", c.Name)
		}
	}
}

// ————— reading —————

// read is a request as the vector states one: its sources by path, or
// their count and digest.
type read struct {
	AthanorID, Language, TargetType string
	Resolve                         bool
	Deadline                        string
	Count                           int
	Sources                         map[string]string
	SourcesSHA256                   string
}

func compareRead(t *testing.T, name string, got Request, f fields) {
	t.Helper()
	want := read{AthanorID: f.AthanorID, Language: f.Language, TargetType: f.TargetType, Resolve: f.Resolve, Deadline: f.Deadline.String()}
	have := read{AthanorID: got.AthanorID, Language: got.Language, TargetType: got.TargetType, Resolve: got.Resolve, Deadline: got.Deadline, Count: len(got.Sources)}
	switch {
	case f.Sources != nil && f.SourcesCount == nil && f.SourcesSHA256 == nil:
		want.Sources, want.Count = f.Sources, len(f.Sources)
		have.Sources = map[string]string{}
		for _, s := range got.Sources {
			have.Sources[s.Path] = base64.StdEncoding.EncodeToString(s.Bytes)
		}
	case f.Sources == nil && f.SourcesCount != nil && f.SourcesSHA256 != nil:
		want.Count, want.SourcesSHA256 = *f.SourcesCount, *f.SourcesSHA256
		sorted := slices.Clone(got.Sources)
		sort.Slice(sorted, func(i, j int) bool { return sorted[i].Path < sorted[j].Path })
		h := sha256.New()
		for _, s := range sorted {
			h.Write([]byte(s.Path))
			h.Write([]byte{0})
			h.Write(s.Bytes)
		}
		have.SourcesSHA256 = hex.EncodeToString(h.Sum(nil))
	default:
		t.Fatalf("%s: fields name their sources in neither or both forms", name)
	}
	if !reflect.DeepEqual(have, want) {
		t.Errorf("%s reads as\n%+v\nthe vector's\n%+v", name, have, want)
	}
}

func TestEveryRequestReadsToItsFields(t *testing.T) {
	v := load(t)
	if len(v.RequestReads) == 0 {
		t.Fatal("no request reads")
	}
	for _, c := range v.RequestReads {
		var body string
		switch {
		case c.Body != nil && c.Synthesize == nil:
			body = *c.Body
		case c.Synthesize != nil && c.Body == nil:
			body = synthesize(t, *c.Synthesize)
		default:
			t.Fatalf("%s: a body of neither or both forms", c.Name)
		}
		got, err := ReadRequest([]byte(body))
		if err != nil {
			t.Errorf("%s does not read: %+v", c.Name, err)
			continue
		}
		compareRead(t, c.Name, got, c.Fields)
	}
}

// refused holds one invalid body's error to its case: the kind, the
// refusal's class and status, and the answer's line, its sentence cut
// as the service cuts one.
func refused(t *testing.T, c invalidRequest, err *ReadError) {
	t.Helper()
	if err == nil {
		t.Errorf("%s reads; the vector refuses it %s", c.Name, c.Error)
		return
	}
	if err.Kind != c.Error {
		t.Errorf("%s: %q (%+v); the vector's %q", c.Name, err.Kind, err, c.Error)
		return
	}
	r := err.Refusal()
	if r.class != c.Class || r.Status() != c.Status {
		t.Errorf("%s: %s at %d; the vector's %s at %d", c.Name, r.class, r.Status(), c.Class, c.Status)
	}
	if c.Unknown != nil {
		if c.Answer != nil || c.Reason != nil {
			t.Fatalf("%s: a case of names it lacks carries an answer", c.Name)
		}
		if want := slices.Min(c.Unknown); err.Name != want {
			t.Errorf("%s names %q; the lesser of the vector's unknown is %q", c.Name, err.Name, want)
		}
		return
	}
	if c.Answer == nil {
		t.Fatalf("%s: no answer", c.Name)
	}
	answer, encodeErr := EncodeRefusal(Bounded(r))
	if encodeErr != nil || string(answer) != *c.Answer {
		t.Errorf("%s answers\n%.300s (%+v)\nthe vector's\n%.300s", c.Name, answer, encodeErr, *c.Answer)
	}
	// The case's class and reason are its answer's, so the vector carries
	// one answer, never two that disagree.
	var line struct {
		Class  string          `json:"class"`
		Reason json.RawMessage `json:"reason"`
	}
	if err := json.Unmarshal([]byte(*c.Answer), &line); err != nil || line.Class != c.Class || !sameJSON(line.Reason, c.Reason) {
		t.Errorf("%s: its class %s and reason %s are not its answer's %s and %s", c.Name, c.Class, c.Reason, line.Class, line.Reason)
	}
}

// sameJSON is whether a and b are one JSON value, whatever their spacing:
// a number by its literal, never through a float, so 3.0 is not 3 and
// 10^30 + 1 is not 10^30.
func sameJSON(a, b json.RawMessage) bool {
	x, okA := exactJSON(a)
	y, okB := exactJSON(b)
	return okA && okB && reflect.DeepEqual(x, y)
}

func exactJSON(raw json.RawMessage) (any, bool) {
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	var v any
	return v, d.Decode(&v) == nil
}

func TestEveryInvalidRequestIsRefused(t *testing.T) {
	v := load(t)
	if len(v.InvalidRequests) == 0 {
		t.Fatal("no invalid requests")
	}
	for _, c := range v.InvalidRequests {
		var err *ReadError
		switch {
		case c.DeclaredBytes != nil && c.Body == nil && c.Synthesize == nil:
			err = AdmitRequestBytes(*c.DeclaredBytes)
		case c.Body != nil && c.Synthesize == nil && c.DeclaredBytes == nil:
			_, err = ReadRequest([]byte(*c.Body))
		case c.Synthesize != nil && c.Body == nil && c.DeclaredBytes == nil:
			_, err = ReadRequest([]byte(synthesize(t, *c.Synthesize)))
		default:
			t.Fatalf("%s: a body of no one form", c.Name)
		}
		refused(t, c, err)
	}
}

func TestEveryInvalidHealthRequestIsRefused(t *testing.T) {
	v := load(t)
	if len(v.InvalidHealthRequests) == 0 {
		t.Fatal("no invalid health requests")
	}
	for _, c := range v.InvalidHealthRequests {
		if c.Body == nil || c.Synthesize != nil || c.DeclaredBytes != nil {
			t.Fatalf("%s: a health body is its text", c.Name)
		}
		refused(t, c, ReadHealthRequest([]byte(*c.Body)))
	}
}

// ————— writing —————

// refusalOf is the refusal of class whose reason the vector gives as the
// line carries it, made by the constructors; or why it is not one this
// end makes.
func refusalOf(t *testing.T, class string, raw json.RawMessage) (Refusal, string) {
	t.Helper()
	switch class {
	case "malformed":
		return Malformed(textOf(t, raw)), ""
	case "unavailable":
		return Unavailable(textOf(t, raw)), ""
	case "unauthorized":
		return Unauthorized(textOf(t, raw)), ""
	case "capacity":
		var r struct {
			Max uint64 `json:"max"`
		}
		wiretest.Value(t, raw, &r)
		return Capacity(r.Max), ""
	case "timeout":
		var r struct {
			BudgetMs uint64 `json:"budget_ms"`
		}
		wiretest.Value(t, raw, &r)
		return Timeout(r.BudgetMs), ""
	case "memory":
		var r struct {
			LimitBytes *uint64 `json:"limit_bytes"`
			Cause      *string `json:"cause"`
		}
		wiretest.Value(t, raw, &r)
		switch {
		case r.LimitBytes != nil && r.Cause == nil:
			return MemoryAt(*r.LimitBytes), ""
		case r.Cause != nil && r.LimitBytes == nil:
			return MemoryBy(*r.Cause), ""
		}
	case "failed":
		var r struct {
			Status *int64          `json:"status"`
			Signal json.RawMessage `json:"signal" wire:"optional"`
		}
		wiretest.Value(t, raw, &r)
		switch {
		case r.Status != nil && r.Signal == nil:
			return FailedStatus(*r.Status), ""
		case r.Signal != nil && r.Status == nil:
			return FailedSignal(textOf(t, r.Signal)), ""
		}
	case "no_memory":
		var r struct {
			Need uint64 `json:"need"`
			Free uint64 `json:"free"`
			Mine []struct {
				Kind    string `json:"kind"`
				Subject string `json:"subject" wire:"optional"`
				Bytes   uint64 `json:"bytes"`
			} `json:"mine"`
			Others uint64 `json:"others_bytes"`
		}
		wiretest.Value(t, raw, &r)
		held := protocol.Held{Need: r.Need, Free: r.Free, Mine: []protocol.Holding{}, Others: r.Others}
		for _, h := range r.Mine {
			held.Mine = append(held.Mine, protocol.Holding{Kind: h.Kind, Subject: h.Subject, Bytes: h.Bytes})
		}
		return NoMemory(held), ""
	case "protocol_mismatch":
		var r struct {
			Builder int          `json:"builder"`
			Client  *json.Number `json:"client" wire:"null,required"`
		}
		wiretest.Value(t, raw, &r)
		if r.Builder != Version {
			t.Fatalf("a mismatch at builder %d: this end writes only its own, %d", r.Builder, Version)
		}
		if r.Client == nil {
			return ProtocolMismatch(""), ""
		}
		return ProtocolMismatch(r.Client.String()), ""
	default:
		t.Fatalf("a refusal of class %q", class)
	}
	t.Fatalf("a %s reason of no one form: %s", class, raw)
	return Refusal{}, ""
}

func TestEveryLineIsWrittenAsItsBody(t *testing.T) {
	v := load(t)
	l := v.Lines
	check := func(name string, got []byte, err *ReadError, body string) {
		t.Helper()
		if err != nil || string(got) != body {
			t.Errorf("%s writes\n%s (%+v)\nthe vector's\n%s", name, got, err, body)
		}
	}

	got, err := EncodeProgress(l.Progress.Stage, l.Progress.Message)
	check("progress", got, err, l.Progress.Body)

	chunk, decodeErr := base64.StdEncoding.Strict().DecodeString(l.Output.Bytes)
	if decodeErr != nil {
		t.Fatal(decodeErr)
	}
	got, err = EncodeOutput(l.Output.Path, l.Output.Seq, chunk)
	check("output", got, err, l.Output.Body)

	for name, r := range map[string]resultLine{"component_result": l.ComponentResult, "tincture_result": l.TinctureResult} {
		got, err = EncodeResult(r.Language, r.TargetType, outputsOf(r.Outputs))
		check(name, got, err, r.Body)
	}

	toolchains := map[string]Toolchain{}
	for language, tc := range l.Health.Toolchains {
		toolchains[language] = Toolchain{Available: tc.Available, Command: tc.Command, Description: tc.Description}
	}
	got, err = EncodeHealth(toolchains)
	check("health", got, err, l.Health.Body)

	if len(l.Refusals) == 0 {
		t.Fatal("no refusals")
	}
	for i, c := range l.Refusals {
		name := fmt.Sprintf("refusals[%d] (%s)", i, c.Class)
		r, skip := refusalOf(t, c.Class, c.Reason)
		if skip != "" {
			t.Logf("%s not written: %s", name, skip)
			continue
		}
		got, err = EncodeRefusal(r)
		check(name, got, err, c.Body)
		if r.Status() != v.Statuses[c.Class] {
			t.Errorf("%s is answered at %d; the vector's %d", name, r.Status(), v.Statuses[c.Class])
		}
	}
}

func outputsOf(cases []outputCase) []Output {
	outputs := make([]Output, len(cases))
	for i, o := range cases {
		outputs[i] = Output{Path: o.Path, Size: o.Size, Digest: o.Digest}
	}
	return outputs
}

func TestEveryWriteIsTheVectors(t *testing.T) {
	v := load(t)
	if len(v.Writes) == 0 {
		t.Fatal("no writes")
	}
	for _, c := range v.Writes {
		var got []byte
		var err *ReadError
		switch c.Line {
		case "progress":
			var in struct {
				Stage   string          `json:"stage"`
				Message json.RawMessage `json:"message"`
			}
			wiretest.Value(t, c.Input, &in)
			got, err = EncodeProgress(in.Stage, textOf(t, in.Message))
		case "output":
			var in struct {
				Path  json.RawMessage `json:"path"`
				Seq   uint64          `json:"seq"`
				Chunk json.RawMessage `json:"chunk"`
			}
			wiretest.Value(t, c.Input, &in)
			chunk, decodeErr := base64.StdEncoding.Strict().DecodeString(textOf(t, in.Chunk))
			if decodeErr != nil {
				t.Fatalf("%s: %v", c.Name, decodeErr)
			}
			got, err = EncodeOutput(textOf(t, in.Path), in.Seq, chunk)
		case "result":
			var in struct {
				Language   string          `json:"language"`
				TargetType string          `json:"target_type"`
				Outputs    json.RawMessage `json:"outputs"`
			}
			wiretest.Value(t, c.Input, &in)
			list := in.Outputs
			if trimmed := bytes.TrimSpace(list); len(trimmed) == 0 || trimmed[0] != '[' {
				list = json.RawMessage(textOf(t, in.Outputs))
			}
			var outputs []outputCase
			wiretest.Value(t, list, &outputs)
			got, err = EncodeResult(in.Language, in.TargetType, outputsOf(outputs))
		case "refusal":
			var in struct {
				Class  string          `json:"class"`
				Reason json.RawMessage `json:"reason"`
			}
			wiretest.Value(t, c.Input, &in)
			r, skip := refusalOf(t, in.Class, in.Reason)
			if skip != "" {
				t.Fatalf("%s: %s", c.Name, skip)
			}
			got, err = EncodeRefusal(r)
		case "health":
			var in struct {
				Toolchains map[string]struct {
					Available   bool            `json:"available"`
					Command     json.RawMessage `json:"command"`
					Description json.RawMessage `json:"description"`
				} `json:"toolchains"`
			}
			wiretest.Value(t, c.Input, &in)
			toolchains := map[string]Toolchain{}
			for language, tc := range in.Toolchains {
				toolchains[language] = Toolchain{Available: tc.Available, Command: textOf(t, tc.Command), Description: textOf(t, tc.Description)}
			}
			got, err = EncodeHealth(toolchains)
		default:
			t.Fatalf("%s: a line %q", c.Name, c.Line)
		}
		wrote(t, c, got, err)
	}
}

// wrote holds an encoder's answer to its case: the body, or its size and
// digest, or the error and its sentence.
func wrote(t *testing.T, c write, got []byte, err *ReadError) {
	t.Helper()
	switch {
	case c.Error != nil && c.Sentence != nil && c.Body == nil && c.Bytes == nil && c.SHA256 == nil:
		if err == nil {
			t.Errorf("%s writes %.300s; the vector refuses it %s", c.Name, got, *c.Error)
		} else if err.Kind != *c.Error || err.Sentence() != *c.Sentence {
			t.Errorf("%s: %q, %q; the vector's %q, %q", c.Name, err.Kind, err.Sentence(), *c.Error, *c.Sentence)
		}
	case c.Body != nil && c.Error == nil && c.Sentence == nil && c.Bytes == nil && c.SHA256 == nil:
		if err != nil || string(got) != *c.Body {
			t.Errorf("%s writes\n%s (%+v)\nthe vector's\n%s", c.Name, got, err, *c.Body)
		}
	case c.Bytes != nil && c.SHA256 != nil && c.Body == nil && c.Error == nil && c.Sentence == nil:
		if err != nil || len(got) != *c.Bytes || digestOf(string(got)) != *c.SHA256 {
			t.Errorf("%s writes %d bytes of sha256 %s (%+v); the vector's %d of %s",
				c.Name, len(got), digestOf(string(got)), err, *c.Bytes, *c.SHA256)
		}
	default:
		t.Fatalf("%s: an outcome of no one form", c.Name)
	}
}

// ————— sentences —————

func TestEverySentenceIsTheVectors(t *testing.T) {
	v := load(t)
	l := v.Log
	if want := MaxLineBytes - len("validating: "); l.PieceBytes != want {
		t.Errorf("piece_bytes %d; the line bound less the longest prefix is %d", l.PieceBytes, want)
	}
	// Locus.Diagnostics keeps 16,384 bytes of the log for the builder's own
	// lines and says the rest of the build's own is cut past the remainder.
	if l.ReserveBytes != 16_384 {
		t.Errorf("reserve_bytes %d; Diagnostics keeps 16384", l.ReserveBytes)
	}
	if want := fmt.Sprintf("the build's log passed %d bytes; the rest of it is not kept", MaxLogBytes-16_384); l.CutMessage != want {
		t.Errorf("cut_message %q; Diagnostics says %q", l.CutMessage, want)
	}
	if len(l.Sentences) == 0 {
		t.Fatal("no sentences")
	}
	for _, c := range l.Sentences {
		got := Sentence(textOf(t, c.Text))
		switch {
		case c.Sentence != nil && c.SentenceBytes == nil && c.SentenceSHA256 == nil:
			if got != *c.Sentence {
				t.Errorf("%s: %q; the vector's %q", c.Name, got, *c.Sentence)
			}
		case c.SentenceBytes != nil && c.SentenceSHA256 != nil && c.Sentence == nil:
			if len(got) != *c.SentenceBytes || digestOf(got) != *c.SentenceSHA256 {
				t.Errorf("%s: %d bytes of sha256 %s; the vector's %d of %s", c.Name, len(got), digestOf(got), *c.SentenceBytes, *c.SentenceSHA256)
			}
		default:
			t.Fatalf("%s: a sentence of no one form", c.Name)
		}
	}
}

// Each maximal subpart of an ill-formed sequence is one U+FFFD, as
// Unicode's practice and Elixir's String.replace_invalid/1 replace them.
func TestReplaceInvalidReplacesEachMaximalSubpart(t *testing.T) {
	for _, c := range []struct{ name, in, want string }{
		{"a cut sequence, a letter and two lone bytes", "\xE2\x82\x41\xFF\xFF", "�A��"},
		{"E0 before a continuation it cannot take", "\xE0\x80", "��"},
		{"a surrogate", "\xED\xA0\x80", "���"},
		{"a four-byte sequence cut short", "\xF0\x90\x80", "�"},
		{"past U+10FFFF", "\xF4\x90", "��"},
		{"an overlong lead", "\xC0\x80", "��"},
		{"a lead no sequence takes", "\xF5", "�"},
		{"a lead at the end", "a\xC2", "a�"},
		{"an emoji", "a\U0001F600b", "a\U0001F600b"},
		{"an emoji and one cut short", "\U0001F600\xF0\x9F\x98", "\U0001F600�"},
		{"nothing", "", ""},
	} {
		if got := ReplaceInvalid(c.in); got != c.want {
			t.Errorf("%s: %+q; %+q is due", c.name, got, c.want)
		}
	}
}
