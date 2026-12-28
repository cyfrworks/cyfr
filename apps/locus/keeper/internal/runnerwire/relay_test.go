// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runnerwire

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

type codeRow struct {
	Code string `json:"code"`
	Why  string `json:"why"`
}

type heldRow struct {
	Bytes int `json:"bytes"`
	Held  int `json:"held"`
}

// relayVectors is contracts/vectors/runner_relay.json, the vectors of
// Prima.RunnerRelay, but its call_checks, which the service's relay
// plays.
type relayVectors struct {
	Version               int      `json:"version"`
	Attempt               string   `json:"attempt"`
	MaxBodyBytes          int      `json:"max_body_bytes"`
	MaxFrameBytes         int      `json:"max_frame_bytes"`
	InitialCredit         int      `json:"initial_credit"`
	MaxHeaders            int      `json:"max_headers"`
	MaxHeaderNameBytes    int      `json:"max_header_name_bytes"`
	MaxHeaderValueBytes   int      `json:"max_header_value_bytes"`
	MaxSignedHeaderBytes  int      `json:"max_signed_header_bytes"`
	MaxAttachedFrameBytes int      `json:"max_attached_frame_bytes"`
	Ops                   []string `json:"ops"`
	Methods               []string `json:"methods"`
	Purposes              []string `json:"purposes"`
	MaxPathBytes          int      `json:"max_path_bytes"`
	MaxURLBytes           int      `json:"max_url_bytes"`
	MaxCalls              int      `json:"max_calls"`
	MaxFetches            int      `json:"max_fetches"`
	MaxCallDepth          int      `json:"max_call_depth"`
	Codes                 struct {
		FetchEnd []codeRow `json:"fetch_end"`
		Close    []codeRow `json:"close"`
	} `json:"codes"`
	Exchange       json.RawMessage `json:"exchange"`
	Refusals       json.RawMessage `json:"refusals"`
	EncodeRefusals json.RawMessage `json:"encode_refusals"`
	Counted        struct {
		AnswerRoom int `json:"answer_room"`
		Bodies     []struct {
			Bytes  int `json:"bytes"`
			Frames int `json:"frames"`
			Held   int `json:"held"`
		} `json:"bodies"`
		ChunkBytes     int       `json:"chunk_bytes"`
		EnvelopeBytes  int       `json:"envelope_bytes"`
		Pieces         []heldRow `json:"pieces"`
		ReadAheadBytes uint64    `json:"read_ahead_bytes"`
		ReadAheadRoom  int       `json:"read_ahead_room"`
		Refusals       []heldRow `json:"refusals"`
		Heads          []struct {
			Headers [][2]string `json:"headers"`
			Held    int         `json:"held"`
		} `json:"heads"`
	} `json:"counted"`
}

func loadRelay(t *testing.T) relayVectors {
	t.Helper()
	var v relayVectors
	load(t, "runner_relay.json", &v)
	return v
}

// exchangeCase is one frame of the exchange: its sender and its JSON.
type exchangeCase struct {
	Why           string    `json:"why"`
	From          string    `json:"from"`
	JSON          *string   `json:"json"`
	JSONFill      *repeated `json:"json_fill"`
	EncodedSHA256 *string   `json:"encoded_sha256"`
}

func (c exchangeCase) json() []byte {
	if c.JSON != nil {
		return []byte(*c.JSON)
	}
	return c.JSONFill.bytes()
}

func exchange(t *testing.T, v relayVectors) []exchangeCase {
	t.Helper()
	var cases []exchangeCase
	for _, raw := range wiretest.Cases(t, v.Exchange, 17) {
		var c exchangeCase
		wiretest.Decode(t, raw, &c, []string{"why", "from"})
		if (c.JSON == nil) == (c.JSONFill == nil) {
			t.Fatalf("%s: a json or a json_fill, and not both", c.Why)
		}
		cases = append(cases, c)
	}
	return cases
}

// withFrame is json behind its 4-byte big-endian length.
func withFrame(json []byte) []byte {
	return append(binary.BigEndian.AppendUint32(nil, uint32(len(json))), json...)
}

// frameOf is the frame a vector's JSON spells, as Encode takes it and
// with its seq: every body and attached frame its bytes, a null status
// 0, null headers nil and a null error "".
func frameOf(t *testing.T, data []byte) Frame {
	t.Helper()
	var w struct {
		V          *int         `json:"v"`
		Attempt    string       `json:"attempt"`
		Seq        uint64       `json:"seq"`
		Kind       string       `json:"kind"`
		Op         string       `json:"op"`
		Header     string       `json:"header"`
		Body       *string      `json:"body"`
		Re         uint64       `json:"re"`
		Status     *int         `json:"status"`
		Headers    *[][2]string `json:"headers"`
		Pin        string       `json:"pin"`
		Method     string       `json:"method"`
		Path       string       `json:"path"`
		CallID     string       `json:"call_id"`
		AskNo      uint64       `json:"ask_no"`
		Connection string       `json:"connection"`
		Purpose    string       `json:"purpose"`
		URL        string       `json:"url"`
		Error      *string      `json:"error"`
		Bytes      uint64       `json:"bytes"`
		Reason     string       `json:"reason"`
		Frame      *string      `json:"frame"`
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&w); err != nil {
		t.Fatalf("no frame: %v", err)
	}
	f := Frame{Kind: Kind(w.Kind), Attempt: w.Attempt, Seq: w.Seq, Op: w.Op, Header: w.Header, Re: w.Re, Pin: w.Pin,
		Method: w.Method, Path: w.Path, CallID: w.CallID, AskNo: w.AskNo, Connection: w.Connection, Purpose: w.Purpose, URL: w.URL,
		Bytes: w.Bytes, Reason: w.Reason}
	decoded := func(text *string) []byte {
		if text == nil {
			return nil
		}
		b, err := base64.StdEncoding.DecodeString(*text)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	f.Body, f.Frame = decoded(w.Body), decoded(w.Frame)
	if w.Status != nil {
		f.Status = *w.Status
	}
	if w.Headers != nil {
		f.Headers = append([][2]string{}, *w.Headers...)
	}
	if w.Error != nil {
		f.Error = *w.Error
	}
	return f
}

func sameFrame(a, b Frame) bool {
	return bytes.Equal(a.Body, b.Body) && bytes.Equal(a.Frame, b.Frame) && reflect.DeepEqual(a.Headers, b.Headers) &&
		reflect.DeepEqual(cleared(a), cleared(b))
}

func cleared(f Frame) Frame {
	f.Body, f.Frame, f.Headers = nil, nil, nil
	return f
}

func newChannel(t *testing.T, side Side, attempt string) *Channel {
	t.Helper()
	c, err := NewChannel(side, attempt)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// clone is a copy of c that shares nothing with it.
func clone(c *Channel) *Channel {
	d := *c
	d.attempts, d.calls, d.fetches = maps.Clone(c.attempts), maps.Clone(c.calls), maps.Clone(c.fetches)
	return &d
}

func other(side Side) Side {
	if side == Runner {
		return Service
	}
	return Runner
}

// played are the runner's and the service's channels after each count of
// the exchange's frames, from none to all, the exchange played in order
// between them: the sender encodes each frame to exactly its bytes and
// the receiver decodes it to the frame sent, numbered.
type played []map[Side]*Channel

func play(t *testing.T, v relayVectors) played {
	t.Helper()
	channels := map[Side]*Channel{Runner: newChannel(t, Runner, v.Attempt), Service: newChannel(t, Service, v.Attempt)}
	states := played{{Runner: clone(channels[Runner]), Service: clone(channels[Service])}}
	for _, c := range exchange(t, v) {
		from := Side(c.From)
		data := c.json()
		want := withFrame(data)
		sent := frameOf(t, data)
		got, err := channels[from].Encode(sent)
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("%s: encodes to %d bytes, %v", c.Why, len(got), err)
		}
		if c.EncodedSHA256 != nil {
			if sum := sha256.Sum256(got); hex.EncodeToString(sum[:]) != *c.EncodedSHA256 {
				t.Fatalf("%s: the frame's digest", c.Why)
			}
		}
		frames, rest, err := channels[other(from)].Decode(want)
		if err != nil || len(frames) != 1 || len(rest) != 0 || !sameFrame(frames[0], sent) {
			t.Fatalf("%s: decodes to %v, %d bytes left, %v", c.Why, frames, len(rest), err)
		}
		states = append(states, map[Side]*Channel{Runner: clone(channels[Runner]), Service: clone(channels[Service])})
	}
	return states
}

// after is side's channel after count frames of the exchange, a copy.
func (p played) after(count int, side Side) *Channel { return clone(p[count][side]) }

func TestTheRelayFiguresAreTheVectorsAndTheirOwners(t *testing.T) {
	v := loadRelay(t)
	got := []int{RelayVersion, MaxBodyBytes, MaxFrameBytes, InitialCredit, MaxHeaders, MaxHeaderNameBytes,
		MaxHeaderValueBytes, workerauth.MaxCallHeaderBytes, workerauth.MaxFrameBytes, MaxPathBytes, MaxURLBytes,
		MaxCalls, MaxFetches, MaxCallDepth}
	want := []int{v.Version, v.MaxBodyBytes, v.MaxFrameBytes, v.InitialCredit, v.MaxHeaders, v.MaxHeaderNameBytes,
		v.MaxHeaderValueBytes, v.MaxSignedHeaderBytes, v.MaxAttachedFrameBytes, v.MaxPathBytes, v.MaxURLBytes,
		v.MaxCalls, v.MaxFetches, v.MaxCallDepth}
	if !slices.Equal(got, want) || MaxBodyBytes != hostapi.MaxAnswerBytes {
		t.Fatalf("the figures %v, the vectors' %v", got, want)
	}
	if !slices.Equal(Ops(), v.Ops) || !slices.Equal(network.Methods(), v.Methods) || !slices.Equal(Purposes(), v.Purposes) {
		t.Errorf("the ops %v, methods %v and purposes %v", Ops(), network.Methods(), Purposes())
	}
	// A host_call names every host API callback but the ones a service
	// makes itself.
	for callback := range hostapi.Retries() {
		own := callback == "attached_fetch" || callback == "runner_exited" || callback == "report_events"
		if slices.Contains(Ops(), callback) == own {
			t.Errorf("%s is an op: %v", callback, !own)
		}
	}
	for _, op := range Ops() {
		if _, ok := hostapi.Route(op); !ok {
			t.Errorf("%s is no callback", op)
		}
	}
	// The largest body in base64 fits a frame with room for its envelope.
	if (MaxBodyBytes+2)/3*4+65_536 >= MaxFrameBytes {
		t.Error("the largest body leaves a frame no room")
	}
}

func TestWhatAServiceHoldsOfTheFramesItWritesIsTheCountedVectors(t *testing.T) {
	v := loadRelay(t).Counted
	if len(v.Bodies) < 10 || len(v.Pieces) < 8 || len(v.Refusals) < 4 {
		t.Fatalf("%d bodies, %d pieces, %d refusals", len(v.Bodies), len(v.Pieces), len(v.Refusals))
	}
	if EnvelopeBytes != v.EnvelopeBytes || ChunkBytes != v.ChunkBytes || AnswerRoom != v.AnswerRoom ||
		*locusroles.Runtime.Memory.FetchReadAheadBytes != v.ReadAheadBytes || ReadAheadRoom != v.ReadAheadRoom {
		t.Errorf("envelope %d, chunk %d, answer room %d, read-ahead room %d", EnvelopeBytes, ChunkBytes, AnswerRoom, ReadAheadRoom)
	}
	for _, r := range v.Bodies {
		if got := Held(r.Bytes, r.Frames); got != r.Held {
			t.Errorf("%d bytes in %d frames hold %d", r.Bytes, r.Frames, got)
		}
	}
	for _, r := range v.Pieces {
		if got := PieceHeld(r.Bytes); got != r.Held {
			t.Errorf("a piece of %d bytes holds %d", r.Bytes, got)
		}
	}
	for _, r := range v.Refusals {
		if got := RefusalHeld(r.Bytes); got != r.Held {
			t.Errorf("a refusal of %d bytes holds %d", r.Bytes, got)
		}
	}
	if len(v.Heads) < 6 {
		t.Fatalf("%d heads", len(v.Heads))
	}
	for _, r := range v.Heads {
		if got := HeadHeld(r.Headers); got != r.Held {
			t.Errorf("a head of %d headers holds %d; the vector's %d", len(r.Headers), got, r.Held)
		}
	}
}

func TestTheCodesAreTheVectorsAndEachPinCodeReadsBackToItsWhy(t *testing.T) {
	v := loadRelay(t)
	rows := func(codes []Code) []codeRow {
		var out []codeRow
		for _, c := range codes {
			out = append(out, codeRow(c))
		}
		return out
	}
	if !slices.Equal(rows(FetchEndCodes()), v.Codes.FetchEnd) || len(v.Codes.FetchEnd) < 26 {
		t.Errorf("the fetch_end codes %v", FetchEndCodes())
	}
	if !slices.Equal(rows(CloseCodes()), v.Codes.Close) || len(v.Codes.Close) < 25 {
		t.Errorf("the close codes %v", CloseCodes())
	}
	grammar := regexp.MustCompile(`\A[a-z][a-z0-9_]{0,63}\z`)
	for _, c := range append(FetchEndCodes(), CloseCodes()...) {
		if !grammar.MatchString(c.Code) {
			t.Errorf("%q is no code", c.Code)
		}
	}
	for _, why := range append(pinned.Refusals(), "unavailable", "lost", "elsewhere", "expired") {
		code := PinCode(why)
		if !slices.Contains(rows(FetchEndCodes()), codeRow{code, "the service's own ask for the fetch's pin was answered " + why}) {
			t.Errorf("%s's code %s is no fetch_end code", why, code)
		}
		if back, ok := PinWhy(code); !ok || back != why {
			t.Errorf("%s reads back as %q, %v", code, back, ok)
		}
	}
	if PinCode("anything_else") != "pin_lost" {
		t.Error("another why is not a lost answer")
	}
	for _, code := range []string{"timeout", "pin_anything", "pin_"} {
		if why, ok := PinWhy(code); ok {
			t.Errorf("%s reads as %s", code, why)
		}
	}
}

func TestAChannelClosesWithACodeOfTheRosterAndWithNoOther(t *testing.T) {
	v := loadRelay(t)
	for r, want := range map[Refusal]string{{TooManyFetches, ""}: "too_many_fetches", {MissingField, "seq"}: "malformed",
		{UnknownField, ""}: "malformed", {CreditExceeded, ""}: "credit_exceeded", {Done, ""}: "done"} {
		if code, ok := CloseCode(r); !ok || code != want {
			t.Errorf("%v closes with %q, %v", r, code, ok)
		}
	}
	for _, r := range []Reason{"not_a_code", UnknownType, OversizeLine} {
		if code, ok := CloseCode(Refusal{Reason: r}); ok {
			t.Errorf("%s closes with %s", r, code)
		}
	}
	for _, c := range refusals(t, v) {
		if _, ok := CloseCode(c.refusal()); !ok {
			t.Errorf("%s: no close code", c.Why)
		}
	}
}

func TestTheExchangeHoldsOneFrameOfEveryKindEachSentByItsSide(t *testing.T) {
	v := loadRelay(t)
	kinds := map[Kind]bool{}
	for _, c := range exchange(t, v) {
		f := frameOf(t, c.json())
		if s := f.Kind.Sender(); s != Side(c.From) && s != Either {
			t.Errorf("%s: a %s sent by the %s", c.Why, f.Kind, c.From)
		}
		kinds[f.Kind] = true
	}
	for _, k := range Kinds() {
		if !kinds[k] {
			t.Errorf("no %s", k)
		}
	}
	if len(kinds) != len(Kinds()) {
		t.Errorf("frames of %d kinds", len(kinds))
	}
}

func TestTheExchangeEncodesToItsBytesAndDecodesToTheFramesSent(t *testing.T) {
	v := loadRelay(t)
	states := play(t, v)
	end := states[len(states)-1]
	for side, c := range end {
		if len(c.calls) != 0 || len(c.fetches) != 0 {
			t.Errorf("the %s's channel holds %d calls and %d fetches", side, len(c.calls), len(c.fetches))
		}
	}
}

func TestTheExchangeDecodesAsOneBufferSplitAnywhere(t *testing.T) {
	v := loadRelay(t)
	var buffer []byte
	var want []Frame
	for _, c := range exchange(t, v) {
		if c.From == string(Runner) && len(want) < 2 {
			buffer = append(buffer, withFrame(c.json())...)
			want = append(want, frameOf(t, c.json()))
		}
	}
	for cut := range len(buffer) + 1 {
		service := newChannel(t, Service, v.Attempt)
		head, waiting, err := service.Decode(buffer[:cut])
		if err != nil {
			t.Fatalf("at %d: %v", cut, err)
		}
		tail, rest, err := service.Decode(append(slices.Clone(waiting), buffer[cut:]...))
		got := append(head, tail...)
		if err != nil || len(rest) != 0 || len(got) != 2 || !sameFrame(got[0], want[0]) || !sameFrame(got[1], want[1]) {
			t.Fatalf("at %d: %v, %d bytes left, %v", cut, got, len(rest), err)
		}
	}
}

func TestAFetchsCreditIsSpentByChunksAndGrantedAgain(t *testing.T) {
	v := loadRelay(t)
	states := play(t, v)
	service := states.after(5, Service)
	if credit, open := service.Credit(1); credit != 0 || !open {
		t.Fatalf("a credit of %d, open %v", credit, open)
	}
	chunk := Frame{Kind: KindFetchChunk, Attempt: v.Attempt, Re: 1, Body: []byte("a")}
	if _, err := service.Encode(chunk); refusal(err) != (Refusal{CreditExceeded, ""}) || service.sent != states[5][Service].sent {
		t.Errorf("a chunk past the credit: %v", err)
	}
	service = states.after(6, Service)
	if credit, _ := service.Credit(1); credit != 1024 {
		t.Fatalf("a credit of %d", credit)
	}
	chunk.Body = bytes.Repeat([]byte("a"), 1025)
	if _, err := service.Encode(chunk); refusal(err) != (Refusal{CreditExceeded, ""}) {
		t.Errorf("a chunk past the credit: %v", err)
	}
	chunk.Body = chunk.Body[:1024]
	if _, err := service.Encode(chunk); err != nil {
		t.Fatal(err)
	}
	if credit, open := service.Credit(1); credit != 0 || !open {
		t.Errorf("a credit of %d", credit)
	}
	if credit, open := service.Credit(99); credit != 0 || open {
		t.Errorf("no fetch has a credit of %d, open %v", credit, open)
	}
}

// refusalCase is a frame its receiver refuses after the exchange's first
// frames.
type refusalCase struct {
	Why        string    `json:"why"`
	Receiver   string    `json:"receiver"`
	After      int       `json:"after"`
	JSON       *string   `json:"json"`
	JSONFill   *repeated `json:"json_fill"`
	EncodedHex *string   `json:"encoded_hex"`
	Reason     string    `json:"reason"`
	Field      *string   `json:"field"`
}

func refusals(t *testing.T, v relayVectors) []refusalCase {
	t.Helper()
	var cases []refusalCase
	for _, raw := range wiretest.Cases(t, v.Refusals, 54) {
		var c refusalCase
		wiretest.Decode(t, raw, &c, []string{"why", "receiver", "after", "reason"})
		cases = append(cases, c)
	}
	return cases
}

func (c refusalCase) refusal() Refusal {
	r := Refusal{Reason: Reason(c.Reason)}
	if c.Field != nil {
		r.Field = *c.Field
	}
	return r
}

func (c refusalCase) bytes(t *testing.T) []byte {
	t.Helper()
	switch {
	case c.EncodedHex != nil:
		b, err := hex.DecodeString(*c.EncodedHex)
		if err != nil {
			t.Fatal(err)
		}
		return b
	case c.JSON != nil:
		return withFrame([]byte(*c.JSON))
	}
	return withFrame(c.JSONFill.bytes())
}

func TestEveryRefusalClosesTheChannelWithItsReason(t *testing.T) {
	v := loadRelay(t)
	states := play(t, v)
	for _, c := range refusals(t, v) {
		frames, rest, err := states.after(c.After, Side(c.Receiver)).Decode(c.bytes(t))
		if refusal(err) != c.refusal() || frames != nil || rest != nil {
			t.Errorf("%s: %v, %v where %v is due", c.Why, frames, err, c.refusal())
		}
	}
}

func TestTheRefusalsAreTheChannelsTypedReasonsAndTheRunnersHalfMeetsEveryOne(t *testing.T) {
	v := loadRelay(t)
	all, runner := map[Reason]bool{}, map[Reason]bool{}
	for _, c := range refusals(t, v) {
		all[Reason(c.Reason)] = true
		if c.Receiver == string(Runner) {
			runner[Reason(c.Reason)] = true
		}
	}
	want := []Reason{FrameTooLarge, Malformed, BadVersion, UnknownKind, WrongDirection, UnknownField, MissingField,
		WrongType, InvalidField, BodyTooLarge, OutOfOrder, UnknownAttempt, UnknownReference, WrongAnswer, CreditExceeded}
	for _, r := range want {
		if !all[r] || !runner[r] {
			t.Errorf("%s: refused %v, by the runner %v", r, all[r], runner[r])
		}
	}
	if len(all) != len(want) {
		t.Errorf("refusals of %d reasons", len(all))
	}
}

// Each frame a runner's channel refuses to send is refused for the member
// it names or what the channel's state does not take, before anything is
// numbered or recorded.
func TestEveryFrameARunnerRefusesToSendIsRefusedBeforeItIsNumbered(t *testing.T) {
	v := loadRelay(t)
	states := play(t, v)
	kinds := map[Kind]bool{}
	for _, raw := range wiretest.Cases(t, v.EncodeRefusals, 30) {
		var c struct {
			Why    string          `json:"why"`
			After  int             `json:"after"`
			Frame  json.RawMessage `json:"frame"`
			Member *string         `json:"member"`
			Reason *string         `json:"reason"`
		}
		wiretest.Decode(t, raw, &c, []string{"why", "after", "frame"})
		want := Refusal{}
		switch {
		case c.Member != nil && c.Reason == nil:
			want = Refusal{InvalidField, *c.Member}
		case c.Member == nil && c.Reason != nil:
			want = Refusal{Reason: Reason(*c.Reason)}
		default:
			t.Fatalf("%s: a member or a reason, and not both", c.Why)
		}
		f := frameOf(t, c.Frame)
		kinds[f.Kind] = true
		runner := states.after(c.After, Runner)
		if got, err := runner.Encode(f); got != nil || refusal(err) != want {
			t.Errorf("%s: %v where %v is due", c.Why, err, want)
		}
		if before := states[c.After][Runner]; !reflect.DeepEqual(runner, before) {
			t.Errorf("%s: the channel changed", c.Why)
		}
	}
	if got := slices.Sorted(maps.Keys(kinds)); !slices.Equal(got, []Kind{KindClose, KindCredit, KindFetch, KindHostCall}) {
		t.Errorf("the encoder refuses frames of %v", got)
	}
}

func TestAPinnedFetchsPathIsHeldToItsBound(t *testing.T) {
	v := loadRelay(t)
	runner := play(t, v).after(2, Runner)
	fetch := frameOf(t, exchange(t, v)[2].json())
	fetch.Path = "/" + strings.Repeat("a", v.MaxPathBytes-1)
	if _, err := clone(runner).Encode(fetch); err != nil {
		t.Errorf("a path at the bound: %v", err)
	}
	fetch.Path += "a"
	if _, err := runner.Encode(fetch); refusal(err) != (Refusal{InvalidField, "path"}) {
		t.Errorf("a path past the bound: %v", err)
	}
}

func anAttachedFetch(attempt string) Frame {
	return Frame{Kind: KindFetch, Attempt: attempt, CallID: "AAECAwQFBgcICQoLDA0ODw", AskNo: 2, Connection: "api_key",
		Purpose: "fetch", Method: "GET", URL: "https://api.example.com/v1", Headers: [][2]string{}}
}

// fetched is a service's channel after it read the attached fetch f.
func fetched(t *testing.T, f Frame) *Channel {
	t.Helper()
	runner, service := newChannel(t, Runner, f.Attempt), newChannel(t, Service, f.Attempt)
	data, err := runner.Encode(f)
	if err != nil {
		t.Fatal(err)
	}
	if frames, _, err := service.Decode(data); err != nil || len(frames) != 1 {
		t.Fatalf("%v, %v", frames, err)
	}
	return service
}

// An attached fetch names its connection, call id and number and no pin,
// a pinned one a pin and no connection: one naming both, or neither, never
// encodes, and neither does a number outside 1 to 2^53 − 1.
func TestAnAttachedFetchNamesAConnectionAndNoPin(t *testing.T) {
	v := loadRelay(t)
	runner := newChannel(t, Runner, v.Attempt)
	fetch := anAttachedFetch(v.Attempt)
	if _, err := clone(runner).Encode(fetch); err != nil {
		t.Fatal(err)
	}
	with := func(change func(*Frame)) Frame {
		f := fetch
		change(&f)
		return f
	}
	for i, c := range []struct {
		f    Frame
		want Refusal
	}{
		{with(func(f *Frame) { f.Pin = "pin_1" }), Refusal{UnknownField, "pin"}},
		{with(func(f *Frame) { f.Path = "/v1" }), Refusal{UnknownField, "path"}},
		{with(func(f *Frame) { f.CallID = "AAECAwQFBgcICQoLDA0OD" }), Refusal{InvalidField, "call_id"}},
		{with(func(f *Frame) { f.CallID = "AAECAwQFBgcICQoLDA0ODx" }), Refusal{InvalidField, "call_id"}},
		{with(func(f *Frame) { f.AskNo = 0 }), Refusal{InvalidField, "ask_no"}},
		{with(func(f *Frame) { f.AskNo = wirejson.MaxSafeInteger + 1 }), Refusal{InvalidField, "ask_no"}},
		{with(func(f *Frame) { f.Connection = "Api_Key" }), Refusal{InvalidField, "connection"}},
		{with(func(f *Frame) { f.Purpose = "redirect" }), Refusal{InvalidField, "purpose"}},
		{with(func(f *Frame) { f.URL = "ftp://api.example.com/" }), Refusal{InvalidField, "url"}},
		{with(func(f *Frame) { f.URL = "/v1/relative" }), Refusal{InvalidField, "url"}},
		{with(func(f *Frame) { f.Connection = "" }), Refusal{UnknownField, "ask_no"}},
		{with(func(f *Frame) { f.Connection, f.AskNo = "", 0 }), Refusal{UnknownField, "call_id"}},
		{Frame{Kind: KindFetch, Attempt: v.Attempt, Pin: "pin_1", Method: "GET", Path: "/", URL: "https://api.example.com/"},
			Refusal{UnknownField, "url"}},
	} {
		if _, err := clone(runner).Encode(c.f); refusal(err) != c.want {
			t.Errorf("%d: %v where %v is due", i, err, c.want)
		}
	}
}

// An attached fetch is answered by frames within its credit, never by
// chunks, and by one refusal before any frame and none after it; a
// pinned fetch never by frames.
func TestAnAttachedFetchIsAnsweredByFramesWithinItsCreditOrOneRefusal(t *testing.T) {
	v := loadRelay(t)
	fetch := anAttachedFetch(v.Attempt)
	service := fetched(t, fetch)
	if credit, _ := service.Credit(0); credit != InitialCredit {
		t.Fatalf("a credit of %d", credit)
	}
	frame := Frame{Kind: KindAttachedFrame, Attempt: v.Attempt, Re: 0, Frame: append([]byte("h"), bytes.Repeat([]byte("a"), 99)...)}
	if _, err := service.Encode(frame); err != nil {
		t.Fatal(err)
	}
	if credit, _ := service.Credit(0); credit != InitialCredit-100 {
		t.Errorf("a credit of %d", credit)
	}
	refused := Frame{Kind: KindAttachedRefusal, Attempt: v.Attempt, Re: 0, Header: "h", Body: []byte("x")}
	for _, f := range []Frame{{Kind: KindFetchChunk, Attempt: v.Attempt, Re: 0, Status: 200, Headers: [][2]string{}}, refused} {
		if _, err := service.Encode(f); refusal(err) != (Refusal{WrongAnswer, ""}) {
			t.Errorf("a %s after a frame: %v", f.Kind, err)
		}
	}
	spent := clone(service)
	state := spent.fetches[0]
	state.credit = 10
	spent.fetches[0] = state
	if _, err := spent.Encode(frame); refusal(err) != (Refusal{CreditExceeded, ""}) {
		t.Errorf("a frame past the credit: %v", err)
	}
	for _, bad := range [][]byte{[]byte("h"), bytes.Repeat([]byte("h"), workerauth.MaxFrameBytes+1)} {
		if _, err := service.Encode(Frame{Kind: KindAttachedFrame, Attempt: v.Attempt, Re: 0, Frame: bad}); refusal(err) != (Refusal{InvalidField, "frame"}) {
			t.Errorf("a frame of %d bytes: %v", len(bad), err)
		}
	}

	service = fetched(t, fetch)
	if _, err := service.Encode(refused); err != nil {
		t.Fatal(err)
	}
	for _, f := range []Frame{{Kind: KindAttachedFrame, Attempt: v.Attempt, Re: 0, Frame: []byte("hh")}, refused} {
		if _, err := service.Encode(f); refusal(err) != (Refusal{WrongAnswer, ""}) {
			t.Errorf("a %s after a refusal: %v", f.Kind, err)
		}
	}
	if _, err := service.Encode(Frame{Kind: KindFetchEnd, Attempt: v.Attempt, Re: 0, Error: "refused"}); err != nil {
		t.Errorf("the refused fetch's end: %v", err)
	}
}

// The service's decoder decides each refusal before the next.
func TestTheDecodersRefusalsComeInTheirOrder(t *testing.T) {
	v := loadRelay(t)
	call := func(change func(map[string]any)) map[string]any {
		m := map[string]any{"v": 1, "attempt": v.Attempt, "seq": 0, "kind": "host_call", "op": "renew", "header": "h", "body": ""}
		change(m)
		return m
	}
	one := func(side Side, object any) error {
		data, err := json.Marshal(object)
		if err != nil {
			t.Fatal(err)
		}
		_, _, err = newChannel(t, side, v.Attempt).Decode(withFrame(data))
		return err
	}
	for data, want := range map[string]Refusal{"not json": {Malformed, ""}, `{"v":1.0,"kind":"host_call"}`: {BadVersion, ""}} {
		if _, _, err := newChannel(t, Service, v.Attempt).Decode(withFrame([]byte(data))); refusal(err) != want {
			t.Errorf("%s: %v", data, err)
		}
	}
	for i, c := range []struct {
		side   Side
		object map[string]any
		want   Refusal
	}{
		{Service, call(func(m map[string]any) { m["v"] = 2 }), Refusal{BadVersion, ""}},
		{Service, call(func(m map[string]any) { m["kind"] = "exec" }), Refusal{UnknownKind, ""}},
		{Runner, call(func(map[string]any) {}), Refusal{WrongDirection, ""}},
		{Service, call(func(m map[string]any) { m["extra"] = 1 }), Refusal{UnknownField, "extra"}},
		{Service, call(func(m map[string]any) { delete(m, "op") }), Refusal{MissingField, "op"}},
		{Service, call(func(m map[string]any) { m["seq"] = "0" }), Refusal{WrongType, "seq"}},
		{Service, call(func(m map[string]any) { m["op"] = "runner_exited" }), Refusal{InvalidField, "op"}},
		{Service, call(func(m map[string]any) { m["body"] = "!!" }), Refusal{InvalidField, "body"}},
		{Service, call(func(m map[string]any) { m["attempt"], m["seq"] = "", 1 }), Refusal{InvalidField, "attempt"}},
		{Service, call(func(m map[string]any) { m["attempt"], m["seq"] = "att_other", 1 }), Refusal{OutOfOrder, ""}},
		{Service, call(func(m map[string]any) { m["attempt"] = "att_other" }), Refusal{UnknownAttempt, ""}},
	} {
		if err := one(c.side, c.object); refusal(err) != c.want {
			t.Errorf("%d: %v where %v is due", i, err, c.want)
		}
	}
	answer := map[string]any{"v": 1, "attempt": v.Attempt, "seq": 0, "kind": "host_answer", "re": 0, "status": 200, "body": ""}
	chunk := map[string]any{"v": 1, "attempt": v.Attempt, "seq": 0, "kind": "fetch_chunk", "re": 0, "status": 200, "headers": []any{}, "body": ""}
	for _, object := range []map[string]any{answer, chunk} {
		if err := one(Runner, object); refusal(err) != (Refusal{UnknownReference, ""}) {
			t.Errorf("a %s naming nothing open: %v", object["kind"], err)
		}
	}
}

func TestAChannelCarriesTheAttemptsItAdmitsAndAnAnswerItsCallsOwn(t *testing.T) {
	v := loadRelay(t)
	child := "att_01a09fee-0bbb-7ccc-8ddd-eeeeeeeeeeee"
	call := Frame{Kind: KindHostCall, Attempt: child, Op: "renew", Header: "h"}
	runner := newChannel(t, Runner, v.Attempt)
	if _, err := runner.Encode(call); refusal(err) != (Refusal{UnknownAttempt, ""}) {
		t.Errorf("a call of an attempt not admitted: %v", err)
	}
	if err := runner.Admit(child); err != nil {
		t.Fatal(err)
	}
	data, err := runner.Encode(call)
	if err != nil {
		t.Fatal(err)
	}
	service := newChannel(t, Service, v.Attempt)
	if _, _, err := clone(service).Decode(data); refusal(err) != (Refusal{UnknownAttempt, ""}) {
		t.Errorf("a call of an attempt not admitted: %v", err)
	}
	if err := service.Admit(child); err != nil {
		t.Fatal(err)
	}
	if frames, _, err := service.Decode(data); err != nil || len(frames) != 1 || frames[0].Attempt != child {
		t.Fatalf("%v, %v", frames, err)
	}
	answer := Frame{Kind: KindHostAnswer, Attempt: v.Attempt, Re: 0, Status: 200}
	if _, err := service.Encode(answer); refusal(err) != (Refusal{UnknownAttempt, ""}) {
		t.Errorf("an answer naming another attempt than its call's: %v", err)
	}
	if err := service.Admit("att 1"); refusal(err) != (Refusal{InvalidField, "attempt"}) {
		t.Errorf("an attempt that is no id: %v", err)
	}
	if _, err := NewChannel(Either, v.Attempt); !errors.Is(err, ErrSide) {
		t.Errorf("a channel of either side: %v", err)
	}
	if _, err := NewChannel(Runner, ""); refusal(err) != (Refusal{InvalidField, "attempt"}) {
		t.Errorf("a channel of no attempt: %v", err)
	}
}

// A runner assigned again keeps its channel: each side's seq carries to
// the next attempt, which alone the channel then carries, and only once
// nothing of the last is open.
func TestAChannelRebindsToTheNextAttemptOnceNothingIsOpen(t *testing.T) {
	v := loadRelay(t)
	states := play(t, v)
	next := "att_01a09fee-0ccc-7ddd-8eee-ffffffffffff"
	open := states.after(1, Service)
	if err := open.Rebind(next); !errors.Is(err, ErrOpen) || !reflect.DeepEqual(open, states[1][Service]) {
		t.Errorf("a channel with a call open: %v", err)
	}
	runner, service := states.after(len(states)-1, Runner), states.after(len(states)-1, Service)
	for _, c := range []*Channel{runner, service} {
		if err := c.Rebind(next); err != nil {
			t.Fatal(err)
		}
	}
	call := Frame{Kind: KindHostCall, Attempt: next, Op: "renew", Header: "h"}
	data, err := runner.Encode(call)
	if err != nil {
		t.Fatal(err)
	}
	frames, _, err := service.Decode(data)
	if err != nil || len(frames) != 1 || frames[0].Seq != 6 {
		t.Fatalf("%v, %v", frames, err)
	}
	call.Attempt = v.Attempt
	if _, err := runner.Encode(call); refusal(err) != (Refusal{UnknownAttempt, ""}) {
		t.Errorf("a call of the last attempt: %v", err)
	}
}

// The encoder refuses what the decoder refuses as malformed, a kind of no
// frame, and one this side does not send.
func TestTheEncoderRefusesWhatTheDecoderRefuses(t *testing.T) {
	v := loadRelay(t)
	runner, service := newChannel(t, Runner, v.Attempt), newChannel(t, Service, v.Attempt)
	call := Frame{Kind: KindHostCall, Attempt: v.Attempt, Op: "renew", Header: "h"}
	fetch := Frame{Kind: KindFetch, Attempt: v.Attempt, Pin: "p", Method: "GET", Path: "/"}
	with := func(f Frame, change func(*Frame)) Frame {
		change(&f)
		return f
	}
	for i, c := range []struct {
		f    Frame
		want Refusal
	}{
		{with(call, func(f *Frame) { f.Op = "runner_exited" }), Refusal{InvalidField, "op"}},
		{with(call, func(f *Frame) { f.Header = "has\ttab" }), Refusal{InvalidField, "header"}},
		{with(call, func(f *Frame) { f.Header = "é" }), Refusal{InvalidField, "header"}},
		{with(call, func(f *Frame) { f.Header = strings.Repeat("a", workerauth.MaxCallHeaderBytes+1) }), Refusal{InvalidField, "header"}},
		{with(call, func(f *Frame) { f.Header = "" }), Refusal{InvalidField, "header"}},
		{with(call, func(f *Frame) { f.Body = make([]byte, MaxBodyBytes+1) }), Refusal{InvalidField, "body"}},
		{with(call, func(f *Frame) { f.Re = 1 }), Refusal{UnknownField, "re"}},
		{with(call, func(f *Frame) { f.Attempt = "" }), Refusal{InvalidField, "attempt"}},
		{with(fetch, func(f *Frame) { f.Pin = "not a pin" }), Refusal{InvalidField, "pin"}},
		{with(fetch, func(f *Frame) { f.Method = "TRACE" }), Refusal{InvalidField, "method"}},
		{with(fetch, func(f *Frame) { f.Path = "relative" }), Refusal{InvalidField, "path"}},
		{with(fetch, func(f *Frame) { f.Headers = [][2]string{{"bad name", "v"}} }), Refusal{InvalidField, "headers"}},
		{with(fetch, func(f *Frame) { f.Headers = [][2]string{{"x", "a\nb"}} }), Refusal{InvalidField, "headers"}},
		{with(fetch, func(f *Frame) { f.Headers = [][2]string{{"x", "a\x7fb"}} }), Refusal{InvalidField, "headers"}},
		{with(fetch, func(f *Frame) { f.Headers = [][2]string{{"x", "\xff"}} }), Refusal{InvalidField, "headers"}},
		{Frame{Kind: KindCredit, Attempt: v.Attempt, Re: 0, Bytes: 0}, Refusal{InvalidField, "bytes"}},
		{Frame{Kind: KindClose, Attempt: v.Attempt, Reason: "Not A Code"}, Refusal{InvalidField, "reason"}},
		{Frame{Kind: KindClose, Attempt: v.Attempt}, Refusal{InvalidField, "reason"}},
		{Frame{Kind: KindHostAnswer, Attempt: v.Attempt}, Refusal{WrongDirection, ""}},
		{Frame{Kind: "exec", Attempt: v.Attempt}, Refusal{UnknownKind, ""}},
	} {
		if got, err := clone(runner).Encode(c.f); got != nil || refusal(err) != c.want {
			t.Errorf("%d: %v where %v is due", i, err, c.want)
		}
	}
	if _, err := service.Encode(call); refusal(err) != (Refusal{WrongDirection, ""}) {
		t.Errorf("a service's host_call: %v", err)
	}
	// Encode numbers a frame itself.
	data, err := runner.Encode(with(call, func(f *Frame) { f.Seq = 7 }))
	if err != nil || !bytes.Contains(data, []byte(`"seq":0,`)) {
		t.Errorf("%s, %v", data, err)
	}
	// A pinned fetch's head at its bounds, its body at the bound beside
	// it, passes a frame's bound.
	big := with(fetch, func(f *Frame) {
		f.Body = make([]byte, MaxBodyBytes)
		for range MaxHeaders {
			f.Headers = append(f.Headers, [2]string{strings.Repeat("n", MaxHeaderNameBytes), strings.Repeat(`"`, MaxHeaderValueBytes)})
		}
	})
	if _, err := clone(runner).Encode(big); refusal(err) != (Refusal{FrameTooLarge, ""}) {
		t.Errorf("a frame past the bound: %v", err)
	}
}

func TestAFetchsHeadIsHeldToTheAttachedRequestsBoundsAtThemAndOnePast(t *testing.T) {
	v := loadRelay(t)
	runner := newChannel(t, Runner, v.Attempt)
	url := "https://api.example.com/"
	name, value := strings.Repeat("n", MaxHeaderNameBytes), strings.Repeat("v", MaxHeaderValueBytes)
	at := anAttachedFetch(v.Attempt)
	at.URL = url + strings.Repeat("a", MaxURLBytes-len(url))
	at.Headers = [][2]string{{name, value}}
	for range MaxHeaders - 1 {
		at.Headers = append(at.Headers, [2]string{"x", "y"})
	}
	if _, err := clone(runner).Encode(at); err != nil {
		t.Fatal(err)
	}
	for i, change := range []func(*Frame){
		func(f *Frame) { f.URL += "a" },
		func(f *Frame) { f.Headers = append(f.Headers, [2]string{"x", "y"}) },
		func(f *Frame) { f.Headers = [][2]string{{name + "n", "v"}} },
		func(f *Frame) { f.Headers = [][2]string{{"x", value + "v"}} },
	} {
		over := at
		over.Headers = slices.Clone(at.Headers)
		change(&over)
		if _, err := clone(runner).Encode(over); refusal(err).Reason != InvalidField {
			t.Errorf("%d: %v", i, err)
		}
	}
}

// No way of printing a frame shows its signed header, its body, its
// attached frame, its headers, its path or its URL.
func TestNoFramePrintsItsHeaderBodyOrHead(t *testing.T) {
	v := loadRelay(t)
	secret := "s3cr3t-v4lue"
	frames := []Frame{
		{Kind: KindHostCall, Attempt: v.Attempt, Op: "renew", Header: "v1 mac=" + secret, Body: []byte(secret)},
		{Kind: KindFetch, Attempt: v.Attempt, Pin: "p", Method: "GET", Path: "/?key=" + secret, Headers: [][2]string{{"authorization", secret}}, Body: []byte(secret)},
		{Kind: KindFetch, Attempt: v.Attempt, CallID: "AAECAwQFBgcICQoLDA0ODw", AskNo: 2, Connection: "api_key", Purpose: "fetch", Method: "GET", URL: "https://h/?k=" + secret},
		{Kind: KindAttachedFrame, Attempt: v.Attempt, Frame: []byte("h" + secret)},
		{Kind: KindAttachedRefusal, Attempt: v.Attempt, Header: secret, Body: []byte(secret)},
	}
	encoded := base64.StdEncoding.EncodeToString([]byte(secret))
	for _, verb := range []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%X"} {
		for _, f := range frames {
			for _, p := range []any{f, &f, []Frame{f}} {
				got := fmt.Sprintf(verb, p)
				if strings.Contains(got, secret) || strings.Contains(got, encoded) || strings.Contains(got, hex.EncodeToString([]byte(secret))) {
					t.Errorf("%s of a %s prints %q", verb, f.Kind, got)
				}
			}
		}
	}
	if got := fmt.Sprint(frames[0]); !strings.Contains(got, `op "renew"`) || !strings.Contains(got, "body 12 bytes") {
		t.Errorf("a host_call prints %q", got)
	}
}
