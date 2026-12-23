// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
)

type frameVectors struct {
	Start       string `json:"start"`
	MaxToHost   int    `json:"max_to_host"`
	MaxToDriver int    `json:"max_to_driver"`
	MaxResponse int    `json:"max_response"`
	EndMS       int    `json:"end_ms"`
	PageHost    string `json:"page_host"`
	Screen      struct {
		PartBytes int `json:"part_bytes"`
		InFlight  int `json:"in_flight"`
	} `json:"screen"`
	Put struct {
		MaxBytes  int `json:"max_bytes"`
		MaxFiles  int `json:"max_files"`
		PartBytes int `json:"part_bytes"`
	} `json:"put"`
	Call struct {
		MaxBody int `json:"max_body"`
	} `json:"call"`
	// PageEvent is how a page hears an event of its call's run: a DOM
	// event of Type whose detail is Detail's JSON text.
	PageEvent struct {
		Type   string          `json:"type"`
		Detail json.RawMessage `json:"detail"`
	} `json:"page_event"`
	Messages map[string]struct {
		From    string          `json:"from"`
		Fields  []string        `json:"fields"`
		Example json.RawMessage `json:"example"`
	} `json:"messages"`
	Encode []struct {
		Name, Body, Frame string
	} `json:"encode"`
	Decode []struct {
		Name   string   `json:"name"`
		Max    int      `json:"max"`
		Stream []string `json:"stream"`
		Frames []string `json:"frames"`
		Rest   string   `json:"rest"`
	} `json:"decode"`
	Person struct {
		Accept []struct {
			Name      string            `json:"name"`
			Person    map[string]string `json:"person"`
			Argv      []string          `json:"argv"`
			Switches  []string          `json:"switches"`
			TZ        string            `json:"tz"`
			Languages []string          `json:"languages"`
		} `json:"accept"`
		Refuse []struct {
			Name   string          `json:"name"`
			Person json.RawMessage `json:"person"`
		} `json:"refuse"`
		RefuseValues []struct {
			Name  string `json:"name"`
			Value string `json:"value"`
		} `json:"refuse_values"`
	} `json:"person"`
}

func loadFrameVectors(t *testing.T) frameVectors {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "..", "tests", "fixtures", "browser_frames.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v frameVectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

func TestFrameBounds(t *testing.T) {
	v := loadFrameVectors(t)
	if v.Start != "\x1eB1" || v.MaxToHost != maxToHost || v.MaxToDriver != maxToDriver {
		t.Fatalf("the vectors' start and bounds are %q, %d, %d; the driver's \\x1eB1, %d, %d",
			v.Start, v.MaxToHost, v.MaxToDriver, maxToHost, maxToDriver)
	}
	if v.MaxResponse != maxResponse {
		t.Fatalf("the vectors bound a response at %d bytes; the driver at %d", v.MaxResponse, maxResponse)
	}
	if body := len(must(json.Marshal(resMessage{"res", 1 << 53, 1 << 30, 1 << 30, strings.Repeat("A", 4*((maxChunk+2)/3))}))); body > maxToHost {
		t.Fatalf("a res frame of the largest chunk holds %d bytes, past the host's %d", body, maxToHost)
	}
}

// A window's tabs fit one frame, however long their addresses, and the last
// look at them and Chrome's own close take less than the host waits for the
// driver's bye.
func TestTheTabsFitAFrameAndTheEndItsTime(t *testing.T) {
	m := tabsMessage{T: "tabs", Win: strings.Repeat("w", 64), Front: maxOthers}
	address := "https://example.com/?" + strings.Repeat("&", maxAddress)
	for range maxOthers + 1 {
		m.Tabs = append(m.Tabs, openTab{URL: address[:maxAddress], By: byPerson})
	}
	if !kindled(m.Tabs[0].URL, byPerson) || kindled(address, byPerson) {
		t.Fatalf("an address of %d bytes is not the longest told", maxAddress)
	}
	s, h, _ := newTestSlot(defaultChunk, time.Minute)
	if err := s.write(m); err != nil {
		t.Fatal(err)
	}
	if got := h.in.feed(h.out.Bytes()); len(got) != 1 {
		t.Fatalf("a window's longest tabs went out in %d bytes, of which the host takes %d messages", h.out.Len(), len(got))
	}
	if v := loadFrameVectors(t); time.Duration(v.EndMS)*time.Millisecond < lastLook+closeWait+time.Second {
		t.Fatalf("the driver has %d ms to end, and may take %v", v.EndMS, lastLook+closeWait)
	} else if v.PageHost != reservedHost {
		t.Fatalf("the host takes %q for the host of a page put into a window, which is %q", v.PageHost, reservedHost)
	}
}

// The screen's bytes are bounded as the vectors bound them, and as many as
// may be unacknowledged, with a response's chunk, a call of the largest
// body and what acknowledges as many of the host's, are within the 256 KiB
// tail a session's terminal keeps, so none is lost to it.
func TestTheScreensBytesFitTheTail(t *testing.T) {
	const tail = 256 << 10
	v := loadFrameVectors(t)
	if v.Screen.PartBytes != screenPart || v.Screen.InFlight != screenInFlight {
		t.Fatalf("the vectors bound the screen at %d bytes a message and %d on their way; the driver at %d and %d",
			v.Screen.PartBytes, v.Screen.InFlight, screenPart, screenInFlight)
	}
	size := func(message any) int { return len(encode(must(json.Marshal(message)))) }
	drawn := size(screenMessage{T: "screen", ID: 1 << 40, Seq: 1 << 40, Bytes: base64.StdEncoding.EncodeToString(make([]byte, screenPart))})
	chunk := size(resMessage{"res", 1 << 40, 1 << 20, 1 << 20, base64.StdEncoding.EncodeToString(make([]byte, defaultChunk))})
	call := size(callMessage{T: "call", ID: 1 << 40, Win: strings.Repeat("w", 64), Put: 1 << 40, Op: "action",
		Body: base64.StdEncoding.EncodeToString(make([]byte, maxCallBody))})
	acked := size(screenackMessage{T: "screenack", ID: 1 << 40, Seq: 1 << 40})
	if all := screenInFlight*(drawn+acked) + chunk + call; all > tail {
		t.Fatalf("what may be on its way at once holds %d bytes, past the tail's %d", all, tail)
	}
}

// A put and a call are bounded as the vectors bound them; a part of the
// largest size fits a frame the driver takes, and a call of the largest
// body one the host takes.
func TestPutAndCallBounds(t *testing.T) {
	v := loadFrameVectors(t)
	if v.Put.MaxBytes != maxPutBytes || v.Put.MaxFiles != maxPutFiles || v.Put.PartBytes != partBytes || v.Call.MaxBody != maxCallBody {
		t.Fatalf("the vectors bound a put at %d bytes, %d files and %d bytes a part, and a call's body at %d; the driver at %d, %d, %d and %d",
			v.Put.MaxBytes, v.Put.MaxFiles, v.Put.PartBytes, v.Call.MaxBody, maxPutBytes, maxPutFiles, partBytes, maxCallBody)
	}
	part := map[string]any{"t": "part", "id": 1 << 53, "seq": 1 << 53, "part": strings.Repeat("A", 4*((partBytes+2)/3))}
	if body := len(must(json.Marshal(part))); body > maxToDriver {
		t.Fatalf("a part of the largest size holds %d bytes, past the driver's %d", body, maxToDriver)
	}
	call := callMessage{T: "call", ID: 1 << 53, Win: strings.Repeat("w", 256), Put: 1 << 53, Op: "action",
		Body: base64.StdEncoding.EncodeToString(make([]byte, maxCallBody))}
	if body := len(must(json.Marshal(call))); body > maxToHost {
		t.Fatalf("a call of the largest body holds %d bytes, past the host's %d", body, maxToHost)
	}
}

// Every message's example holds exactly its fields; the driver's own page
// messages marshal to their examples, field order included, and the
// host's parse to what they carry.
func TestPageMessages(t *testing.T) {
	v := loadFrameVectors(t)
	examples := map[string]string{}
	for name, m := range v.Messages {
		var example map[string]json.RawMessage
		if err := json.Unmarshal(m.Example, &example); err != nil {
			t.Fatalf("%s: its example is no object: %v", name, err)
		}
		keys := make([]string, 0, len(example))
		for key := range example {
			keys = append(keys, key)
		}
		if !reflect.DeepEqual(sorted(keys), sorted(m.Fields)) {
			t.Errorf("%s: its example holds %v, its fields are %v", name, keys, m.Fields)
		}
		var compact bytes.Buffer
		if err := json.Compact(&compact, m.Example); err != nil {
			t.Fatal(err)
		}
		examples[name] = compact.String()
	}
	for name, message := range map[string]any{
		"call": callMessage{T: "call", ID: 3, Win: "thr_01", Put: 14, Op: "invoke",
			Body: base64.StdEncoding.EncodeToString([]byte(`{"ref":"local.counter:0.1.0"}`))},
		"callend":   callendMessage{T: "callend", ID: 3},
		"screen":    screenMessage{T: "screen", ID: 12, Bytes: base64.StdEncoding.EncodeToString([]byte("RFB 003.008\n"))},
		"screenack": screenackMessage{T: "screenack", ID: 12},
		"screenend": screenendMessage{T: "screenend", ID: 12},
		"windows":   windowsMessage{T: "windows", Names: []string{"thr_01"}},
		"tabs": tabsMessage{T: "tabs", Win: "thr_01", Tabs: []openTab{{URL: "https://example.com/?q=a&n=2", By: byAqua},
			{URL: "https://example.org/", By: byPerson}}, Front: 1},
	} {
		if got := string(must(marshal(message))); got != examples[name] {
			t.Errorf("%s: marshals to %s, want %s", name, got, examples[name])
		}
	}
	part, ok := parse([]byte(examples["part"]))
	if !ok || part.kind != "part" || part.id != 14 || part.seq != 0 || string(part.text) != "<!doctype html>" || part.failed {
		t.Errorf("the part's example parses to %+v", part)
	}
	for name, want := range map[string]string{"screen": "RFB 003.008\n", "screenack": "", "screenend": ""} {
		if got, ok := parse([]byte(examples[name])); !ok || got.kind != name || got.id != 12 || got.seq != 0 || string(got.text) != want || got.failed {
			t.Errorf("the %s's example parses to %+v", name, got)
		}
	}
	if got, ok := parse([]byte(examples["screensize"])); !ok || got.kind != "screensize" || got.id != 12 || got.view != (size{990, 760}) {
		t.Errorf("the screensize's example parses to %+v", got)
	}
	if _, ok := parse([]byte(`{"t":"screensize","id":12,"width":990}`)); ok {
		t.Error("a screensize of no height parses")
	}
	if got, ok := parse([]byte(examples["which"])); !ok || got.kind != "which" {
		t.Errorf("the which's example parses to %+v", got)
	}
	if got, ok := parse([]byte(examples["end"])); !ok || got.kind != "finish" {
		t.Errorf("the end's example parses to %+v", got)
	}
	got, ok := parse([]byte(examples["answer"]))
	if !ok || got.kind != "answer" || got.id != 3 || got.status != 200 || got.body != `{"ok":true}` {
		t.Errorf("the answer's example parses to %+v", got)
	}
	var detail struct {
		Ev    string          `json:"ev"`
		Event json.RawMessage `json:"event"`
	}
	if err := json.Unmarshal(v.PageEvent.Detail, &detail); err != nil || v.PageEvent.Type != pageEventType {
		t.Fatalf("the page's event is %s of %s; the driver dispatches %s", v.PageEvent.Type, v.PageEvent.Detail, pageEventType)
	}
	if got, ok := parse([]byte(examples["event"])); !ok || got.kind != "event" || got.id != 3 || got.ev != detail.Ev ||
		!jsonSame(got.text, detail.Event) {
		t.Errorf("the event's example parses to %+v, not the page event's token and event", got)
	}
	for _, bad := range []string{`{"t":"event","id":3,"event":{}}`, `{"t":"event","id":3,"ev":"x"}`,
		`{"t":"event","id":3,"ev":"x","event":[1]}`} {
		if _, ok := parse([]byte(bad)); ok {
			t.Errorf("%s parses", bad)
		}
	}
	req, ok := parse([]byte(examples["req"]))
	if !ok || req.kind != "req" || req.req.Of != 0 {
		t.Errorf("the request's example parses to %+v", req)
	}
	put, ok := parse([]byte(`{"t":"req","id":14,"win":"thr_01","op":"page","of":3,"args":{}}`))
	if !ok || put.req.Of != 3 || put.req.Op != "page" {
		t.Errorf("a put's request parses to %+v", put)
	}
}

// jsonSame says two JSON texts hold the same value.
func jsonSame(a, b []byte) bool {
	var x, y any
	return json.Unmarshal(a, &x) == nil && json.Unmarshal(b, &y) == nil && reflect.DeepEqual(x, y)
}

func sorted(list []string) []string {
	list = append([]string{}, list...)
	slices.Sort(list)
	return list
}

func TestEncodeVectors(t *testing.T) {
	for _, c := range loadFrameVectors(t).Encode {
		if got := string(encode([]byte(c.Body))); got != c.Frame {
			t.Errorf("%s: encoded %q, want %q", c.Name, got, c.Frame)
		}
	}
}

// The driver's own messages marshal to the vectors' bodies, field order
// included.
func TestMessageBodies(t *testing.T) {
	bodies := map[string]string{}
	for _, c := range loadFrameVectors(t).Encode {
		bodies[c.Name] = c.Body
	}
	for name, message := range map[string]any{
		"hello":            helloMessage{T: "hello", V: 1, Chunk: defaultChunk, KeepMS: defaultKeepMS},
		"a response chunk": resMessage{T: "res", ID: 7, Seq: 0, Of: 1, Part: "eyJvayI6eyJ0aXRsZSI6IkV4YW1wbGUifX0="},
		"gone":             goneMessage{T: "gone", ID: 7},
		"bye":              byeMessage{T: "bye"},
	} {
		if got := string(must(json.Marshal(message))); got != bodies[name] {
			t.Errorf("%s: marshals to %s, want %s", name, got, bodies[name])
		}
	}
}

// Every decode case, fed in its pieces and fed a byte at a time, gives its
// bodies and holds its rest.
func TestDecodeVectors(t *testing.T) {
	for _, c := range loadFrameVectors(t).Decode {
		var bytewise []string
		for _, piece := range c.Stream {
			for i := range len(piece) {
				bytewise = append(bytewise, piece[i:i+1])
			}
		}
		for how, pieces := range map[string][]string{"in pieces": c.Stream, "a byte at a time": bytewise} {
			r := reader{max: c.Max}
			got := []string{}
			for _, piece := range pieces {
				for _, body := range r.feed([]byte(piece)) {
					got = append(got, string(body))
				}
			}
			if !reflect.DeepEqual(got, append([]string{}, c.Frames...)) || string(r.buf) != c.Rest {
				t.Errorf("%s, %s: took %q holding %q, want %q holding %q", c.Name, how, got, r.buf, c.Frames, c.Rest)
			}
		}
	}
}

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

// The driver is started with its person as the vectors spell it: each
// accepted argv reads as its person, who gives Chrome the vectors'
// switches, its process the vectors' TZ, and its pages exactly the
// language reported, nothing added; no argument is Chrome's own; and each
// refused person and refused value is refused, so the driver does not
// start and Chrome never judges it.
func TestPersonVectors(t *testing.T) {
	v := loadFrameVectors(t)
	if len(v.Person.Accept) == 0 || len(v.Person.Refuse) == 0 || len(v.Person.RefuseValues) == 0 {
		t.Fatal("the vectors hold no person")
	}
	for _, c := range v.Person.Accept {
		value := ""
		if len(c.Argv) > 0 {
			if len(c.Argv) != 2 || c.Argv[0] != "--person" {
				t.Fatalf("%s: argv %q is not --person and its value", c.Name, c.Argv)
			}
			value = c.Argv[1]
		}
		got, err := readPerson(value)
		if err != nil || got != (person{Locale: c.Person["locale"], TimeZone: c.Person["time_zone"]}) {
			t.Errorf("%s: %q read as %+v (%v), want %v", c.Name, value, got, err, c.Person)
		}
		tz := ""
		if env := got.env(); len(env) == 1 {
			tz = strings.TrimPrefix(env[0], "TZ=")
		}
		if switches := got.switches(); !slices.Equal(switches, c.Switches) && !(switches == nil && len(c.Switches) == 0) || tz != c.TZ {
			t.Errorf("%s: Chrome is given %q and TZ %q, want %q and %q", c.Name, switches, tz, c.Switches, c.TZ)
		}
		if languages := []string{got.Locale}; got.Locale != "" && !slices.Equal(languages, c.Languages) {
			t.Errorf("%s: the languages read %q, want %q", c.Name, languages, c.Languages)
		}
	}
	for _, c := range v.Person.Refuse {
		if got, err := readPerson(string(c.Person)); err == nil {
			t.Errorf("%s: %s was read as %+v", c.Name, c.Person, got)
		}
	}
	for _, c := range v.Person.RefuseValues {
		if got, err := readPerson(c.Value); err == nil {
			t.Errorf("%s: %q was read as %+v", c.Name, c.Value, got)
		}
	}
}
