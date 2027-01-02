// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// keyed is a driver whose program was given a key: how it is told to ask, and
// the wire a test plays the holder on.
type keyed struct {
	t      *testing.T
	in     *io.PipeWriter
	events chan map[string]any
	ended  chan int
	keys   chan []keyrelay.Key
	errOut *bytes.Buffer
	busy   chan struct{}
}

// holding is a driver that answers a listing, and keeps its loop at a post
// until a test lets it go.
type holding struct {
	failing
	c    *Conn
	busy chan struct{}
}

func (d *holding) Command(t string, members map[string]json.RawMessage) error {
	switch t {
	case "models":
		return d.c.Emit(NewEvent("models").Set("id", Str(members, "id")).Set("models", []Model{}).Set("access", []Choice{}))
	case "answer":
		<-d.busy
		return d.c.Refuse(Str(members, "id"), "no")
	}
	return Fail(2, WhyBroken, "a command of no kind")
}

// giving serves a driver of a program that is there, whose own sign-in is as
// signedIn says.
func giving(t *testing.T, signedIn func(*Probe) (bool, error)) *keyed {
	t.Helper()
	home := t.TempDir()
	program := filepath.Join(home, "stand-in")
	if err := os.WriteFile(program, []byte("#!/bin/sh\necho 1.2.3\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	k := &keyed{t: t, events: make(chan map[string]any, 100), ended: make(chan int, 1), keys: make(chan []keyrelay.Key, 1), errOut: &bytes.Buffer{}, busy: make(chan struct{})}
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	k.in = inW
	c := NewConn("cyfr-test", outW, k.errOut)
	c.Runs(Program{Title: "Stand-in", Word: program, VersionWords: []string{"--version"}, VersionLine: "%s", SignedIn: signedIn,
		KeyEnv: func(keys []keyrelay.Key) ([]string, error) {
			k.keys <- keys
			return []string{"STAND_IN_AT=" + keys[0].At()}, nil
		}}, []string{program}, home)
	go func() {
		status := Serve(c, &holding{c: c, busy: k.busy}, inR, nil)
		_ = outW.Close()
		k.ended <- status
	}()
	go func() {
		defer close(k.events)
		lines := bufio.NewScanner(outR)
		lines.Buffer(nil, 2*MaxLineBytes)
		for lines.Scan() {
			if _, _, err := ReadLine(lines.Bytes(), Events); err != nil {
				t.Errorf("the driver wrote what the wire does not read (%v): %s", err, lines.Text())
			}
			var e map[string]any
			_ = json.Unmarshal(lines.Bytes(), &e)
			k.events <- e
		}
	}()
	t.Cleanup(func() { _ = inW.Close() })
	k.hears("hello")
	return k
}

func (k *keyed) tells(line string, args ...any) {
	k.t.Helper()
	if _, err := fmt.Fprintf(k.in, line+"\n", args...); err != nil {
		k.t.Fatal(err)
	}
}

func (k *keyed) hears(want string) map[string]any {
	k.t.Helper()
	select {
	case e := <-k.events:
		if e["t"] != want {
			k.t.Fatalf("the driver says %v, not a %s (%s)", e, want, k.errOut)
		}
		return e
	case <-time.After(10 * time.Second):
		k.t.Fatalf("the driver says no %s (%s)", want, k.errOut)
		return nil
	}
}

type reply struct {
	status int
	body   string
	err    error
}

func post(url, body string) <-chan reply {
	done := make(chan reply, 1)
	go func() {
		resp, err := http.Post(url, "application/json", strings.NewReader(body))
		if err != nil {
			done <- reply{err: err}
			return
		}
		defer resp.Body.Close()
		b, err := io.ReadAll(resp.Body)
		done <- reply{resp.StatusCode, string(b), err}
	}()
	return done
}

func (k *keyed) gets(done <-chan reply) reply {
	k.t.Helper()
	select {
	case r := <-done:
		return r
	case <-time.After(10 * time.Second):
		k.t.Fatal("the program is answered nothing")
		return reply{}
	}
}

// A request of the program's goes over the wire and its answer comes back,
// also while the driver's loop is at something else.
func TestARequestGoesByTheWireBesideWhateverTheDriverIsAt(t *testing.T) {
	k := giving(t, nil)
	k.tells(`{"t":"models","id":"m","keys":["anthropic"]}`)
	key := (<-k.keys)[0]
	k.hears("models")
	k.tells(`{"t":"answer","id":"f","ask":"a","content":"","is_error":false}`)
	body := strings.Repeat("é", MaxDataBytes)
	done := post(key.At()+"/v1/messages?beta=true", body)
	asked := k.hears("request")
	if asked["provider"] != "anthropic" || asked["path"] != "/v1/messages?beta=true" || asked["bytes"] != float64(len(body)) || strings.Contains(fmt.Sprint(asked), key.Token) {
		t.Fatalf("the holder is told %v", asked)
	}
	k.hears("more")
	k.tells(`{"t":"more","id":"r1","bytes":%d}`, len(body))
	var got []byte
	for range 2 {
		data, _ := base64.StdEncoding.DecodeString(k.hears("body")["data"].(string))
		got = append(got, data...)
	}
	if string(got) != body {
		t.Fatal("the body arrives as it was sent")
	}
	k.tells(`{"t":"response","id":"r1","status":200,"headers":[{"name":"content-type","value":"text/event-stream"}]}`)
	k.tells(`{"t":"body","id":"r1","data":"%s"}`, base64.StdEncoding.EncodeToString([]byte("data: hi\n\n")))
	if e := k.hears("more"); e["bytes"] != float64(10) {
		t.Fatalf("it asks for as much as was read: %v", e)
	}
	k.tells(`{"t":"over","id":"r1"}`)
	if r := k.gets(done); r.status != 200 || r.body != "data: hi\n\n" || r.err != nil {
		t.Fatalf("the program is answered %+v", r)
	}
	close(k.busy)
	k.hears("refused")
}

// Nothing listens for a program that was given no key, and a line about a
// request nobody made ends the driver.
func TestALineOfNoRequestEndsTheDriver(t *testing.T) {
	for name, lines := range map[string][]string{
		"with no key":  {`{"t":"more","id":"r1","bytes":1}`},
		"of none made": {`{"t":"models","id":"m","keys":["xai"]}`, `{"t":"more","id":"r1","bytes":1}`},
	} {
		k := giving(t, nil)
		for i, line := range lines {
			k.tells("%s", line)
			if i < len(lines)-1 {
				k.hears("models")
			}
		}
		if e := k.hears("ending"); e["why"] != "broken" || <-k.ended != 2 {
			t.Errorf("%s: it ends %v", name, e)
		}
	}
}

// The driver's end is the end of each request, and nothing is said of one
// after the ending.
func TestTheDriversEndIsEachRequests(t *testing.T) {
	k := giving(t, nil)
	k.tells(`{"t":"models","id":"m","keys":["openai"]}`)
	at := (<-k.keys)[0].At()
	k.hears("models")
	done := post(at+"/responses", "{}")
	k.hears("request")
	k.hears("more")
	k.tells(`{"t":"work","id":"w","work":"w"}`)
	k.hears("ending")
	if r := k.gets(done); r.err == nil {
		t.Fatalf("a request outlives its driver: %+v", r)
	}
	if e, more := <-k.events; more {
		t.Fatalf("the driver says %v past its ending", e)
	}
	if r := k.gets(post(at+"/responses", "{}")); r.err == nil {
		t.Fatalf("it listens still: %+v", r)
	}
}

// A program with a key is asked nothing of its own sign-in: the key is what it
// asks with, by whose provider's name, never by any of the key.
func TestAStatusOfAProgramWithAKeySaysSo(t *testing.T) {
	k := giving(t, nil)
	k.tells(`{"t":"status","id":"s","keys":["openai"]}`)
	<-k.keys
	if e := k.hears("status"); e["account"] != "key" || fmt.Sprint(e["connections"]) != "[openai]" || e["program"] != "available" {
		t.Fatalf("it stands %v", e)
	}
}

// A program that puts a sign-in of its own before any key is run with none
// while it has one, and says why.
func TestAProgramSignedInWhereThatGoesFirstIsNotRunWithAKey(t *testing.T) {
	signedIn := func(answer bool, err error) func(*Probe) (bool, error) {
		return func(p *Probe) (bool, error) {
			if p.Version != "1.2.3" {
				t.Errorf("it is asked at the version %q", p.Version)
			}
			return answer, err
		}
	}
	k := giving(t, signedIn(true, nil))
	k.tells(`{"t":"status","id":"s","keys":["xai"]}`)
	if e := k.hears("status"); e["account"] != "signed_in" || e["connections"] != nil {
		t.Fatalf("it stands %v", e)
	}
	k.tells(`{"t":"models","id":"m","keys":["xai"]}`)
	if e := k.hears("refused"); !strings.Contains(e["reason"].(string), "Stand-in is signed in, and uses that before the key") {
		t.Fatalf("it is refused %v", e)
	}
	for name, c := range map[string]struct {
		signedIn func(*Probe) (bool, error)
		why      string
	}{"signed in": {signedIn(true, nil), "signed_in"}, "no answer": {signedIn(false, ErrUnanswered), "unanswered"}} {
		k = giving(t, c.signedIn)
		k.tells(`{"t":"start","gen":1,"config":{},"keys":["xai"]}`)
		if e := k.hears("ending"); e["why"] != c.why {
			t.Errorf("%s: a start ends %v", name, e)
		}
	}
	// Without a key its own sign-in is what it is to use.
	k = giving(t, signedIn(true, nil))
	k.tells(`{"t":"models","id":"m"}`)
	k.hears("models")
	// And signed out it runs with the key.
	k = giving(t, signedIn(false, nil))
	k.tells(`{"t":"models","id":"m","keys":["xai"]}`)
	k.hears("models")
}
