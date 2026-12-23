// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// failing is a driver whose every command ends it as `end` says.
type failing struct{ end error }

func (d *failing) Command(string, map[string]json.RawMessage) error { return d.end }
func (d *failing) Process() *Process                                { return nil }
func (d *failing) Line([]byte) error                                { return nil }
func (d *failing) Ended() error                                     { return nil }
func (d *failing) Close()                                           {}
func (d *failing) Deadline() <-chan time.Time                       { return nil }
func (d *failing) Expired() error                                   { return nil }
func (d *failing) Inbox() <-chan func() error                       { return nil }
func (d *failing) Begins([]byte) bool                               { return false }
func (d *failing) Quiet() bool                                      { return false }
func (d *failing) Over() error                                      { return nil }

// A driver's end tells the holder its Why alone, as its last line, and its
// reason, which may carry a path or the program's words, only its standard
// error.
func TestAnEndTellsTheHolderItsWhyAndNoMore(t *testing.T) {
	reason := "the harness did not start: exec /home/person/.local/bin/agy: no such file"
	var out, errOut bytes.Buffer
	c := NewConn("cyfr-test", &out, &errOut)
	in := strings.NewReader(`{"t":"models","id":"m1"}` + "\n")
	if status := Serve(c, &failing{Fail(4, WhyUnrunnable, reason)}, in, nil); status != 4 {
		t.Fatalf("the driver ends with the end's status: %d", status)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 || lines[1] != `{"t":"ending","why":"unrunnable"}` {
		t.Fatalf("hello, then the ending alone: %q", lines)
	}
	if _, _, err := ReadLine([]byte(lines[1]), Events); err != nil {
		t.Fatalf("the ending reads as the wire's: %v", err)
	}
	if strings.Contains(out.String(), "/home/person") || errOut.String() != "cyfr-test: "+reason+"\n" {
		t.Fatalf("the reason is the standard error's alone: %q %q", out.String(), errOut.String())
	}
}

// Every Why is one the wire reads, and an end cannot be made without one.
func TestEveryEndNamesAWhyTheWireReads(t *testing.T) {
	for _, why := range Whys {
		line, err := EncodeEvent(NewEvent("ending").Set("why", why.code))
		if err != nil {
			t.Fatalf("%s: %v", why.code, err)
		}
		if _, _, err := ReadLine(line, Events); err != nil {
			t.Fatalf("%s does not read: %v", why.code, err)
		}
	}
	defer func() {
		if recover() == nil {
			t.Fatal("an end with no Why was made")
		}
	}()
	_ = Fail(1, Why{}, "no code")
}

// A driver started with no harness to drive, off a terminal, ends as every
// other end does: its hello, then its ending, unrunnable, and its usage on
// standard error alone.
func TestADriverWithNoHarnessEndsUnrunnable(t *testing.T) {
	inR, inW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	outR, outW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	stdin, stdout := os.Stdin, os.Stdout
	os.Stdin, os.Stdout = inR, outW
	status := Main("cyfr-test", Program{}, nil, nil)
	os.Stdin, os.Stdout = stdin, stdout
	_ = outW.Close()
	_ = inW.Close()
	written, _ := io.ReadAll(outR)
	lines := strings.Split(strings.TrimSpace(string(written)), "\n")
	if status != 2 || len(lines) != 2 || lines[1] != `{"t":"ending","why":"unrunnable"}` {
		t.Fatalf("hello, then the ending alone, and 2: %d %q", status, lines)
	}
	if !strings.HasPrefix(lines[0], `{"t":"hello"`) {
		t.Fatalf("the first line is its hello: %q", lines[0])
	}
}

// streaming is a driver whose loop runs what a test hands it, and whose
// program says what a test has it say (rest_test.go).
type streaming struct {
	failing
	c       *Conn
	inbox   chan func() error
	handed  atomic.Int64
	program *Process
	busy    bool
}

func (d *streaming) Inbox() <-chan func() error { return d.inbox }

// streamed is a wire a test streams on: `run` does its work in the driver's
// loop, and `next` reads the wire's next event.
type streamed struct {
	t     *testing.T
	c     *Conn
	d     *streaming
	in    *io.PipeWriter
	lines chan map[string]any
}

func serveStreaming(t *testing.T) *streamed {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	s := &streamed{t: t, c: NewConn("cyfr-test", outW, io.Discard), d: &streaming{inbox: make(chan func() error)}, in: inW, lines: make(chan map[string]any, 4096)}
	s.d.c = s.c
	go func() {
		defer close(s.lines)
		lines := NewLineReader(outR, MaxLineBytes)
		for {
			line, err := lines.Next()
			if err != nil {
				return
			}
			var e map[string]any
			_ = json.Unmarshal(line, &e)
			s.lines <- e
		}
	}()
	go func() {
		Serve(s.c, s.d, inR, nil)
		_ = outW.Close()
	}()
	t.Cleanup(func() { _ = inW.Close() })
	s.expect("hello")
	return s
}

func (s *streamed) run(work func() error) {
	s.t.Helper()
	select {
	case s.d.inbox <- work:
	case <-time.After(10 * time.Second):
		s.t.Fatal("the driver's loop takes no work")
	}
}

func (s *streamed) next() map[string]any {
	s.t.Helper()
	select {
	case e := <-s.lines:
		return e
	case <-time.After(10 * time.Second):
		s.t.Fatal("the wire writes nothing more")
	}
	return nil
}

func (s *streamed) expect(t string) map[string]any {
	s.t.Helper()
	e := s.next()
	if e["t"] != t {
		s.t.Fatalf("the wire's next event is a %s: %.200v", t, e)
	}
	return e
}

// until reads the text of the message streamed until the event `t`, and how
// many lines it took; `t` is "" for the wire's end.
func (s *streamed) until(message, t string) (string, int) {
	s.t.Helper()
	said, count := "", 0
	for {
		e := s.next()
		if e == nil && t == "" || e != nil && e["t"] == t {
			return said, count
		}
		if e["t"] != "text" || e["message"] != message {
			s.t.Fatalf("only %s's text comes before the %q: %.200v", message, t, e)
		}
		said += e["delta"].(string)
		count++
	}
}

func text(message string) *Event {
	return NewEvent("text").Set("message", message)
}

func own(call string) *Event {
	return NewEvent("own").Set("call", call).Set("name", "Bash").Set("kind", KindRun).Set("phase", "start")
}

// A message's first piece is written at once, and the pieces that follow it
// closely in a few lines, all of them before what the driver writes next:
// another message's text, another event, the message whole, or its end.
func TestAMessagesTextIsGatheredInItsOrder(t *testing.T) {
	const pieces = 1000
	want := strings.Repeat("piece ", pieces)
	stream := func(c *Conn, message string) error {
		for range pieces {
			if err := c.Stream(text(message), "piece "); err != nil {
				return err
			}
		}
		return nil
	}
	gathered := func(s *streamed, message, then string) {
		t.Helper()
		if first := s.expect("text"); first["message"] != message || first["delta"] != "piece " {
			t.Fatalf("the message's first piece comes alone: %.200v", first)
		}
		rest, lines := s.until(message, then)
		if "piece "+rest != want || lines > pieces/10 {
			t.Fatalf("%d pieces are whole and gathered before the %q: %d bytes in %d lines", pieces, then, len(rest), lines)
		}
	}
	s := serveStreaming(t)
	s.run(func() error {
		if err := stream(s.c, "a"); err != nil {
			return err
		}
		return s.c.Emit(own("call_1"))
	})
	gathered(s, "a", "own")
	s.run(func() error {
		if err := stream(s.c, "b"); err != nil {
			return err
		}
		return s.c.EmitText(NewEvent("said").Set("message", "b"), "text", want)
	})
	gathered(s, "b", "said")
	s.run(func() error {
		if err := stream(s.c, "c"); err != nil {
			return err
		}
		if err := s.c.Stream(text("d"), "another"); err != nil {
			return err
		}
		return s.c.Emit(own("call_2"))
	})
	said := map[any]string{}
	for e := s.next(); e["t"] != "own"; e = s.next() {
		if said["d"] != "" {
			t.Fatalf("the message before another's is written first: %.200v", e)
		}
		said[e["message"]] += e["delta"].(string)
	}
	if said["c"] != want || said["d"] != "another" {
		t.Fatalf("each message's text is whole: %d and %q", len(said["c"]), said["d"])
	}
	s.run(func() error {
		if err := stream(s.c, "e"); err != nil {
			return err
		}
		return Fail(1, WhyEnded, "")
	})
	gathered(s, "e", "ending")
}

// Text that waits is written though nothing follows it, and before the
// driver ends with its input.
func TestWaitingTextIsWrittenWithNothingAfterIt(t *testing.T) {
	s := serveStreaming(t)
	two := func() error {
		if err := s.c.Stream(text("a"), "one "); err != nil {
			return err
		}
		return s.c.Stream(text("a"), "two")
	}
	s.run(two)
	if said := s.expect("text")["delta"].(string) + s.expect("text")["delta"].(string); said != "one two" {
		t.Fatalf("the text that waits is written by itself: %q", said)
	}
	s.run(two)
	_ = s.in.Close()
	if said, _ := s.until("a", ""); said != "one two" {
		t.Fatalf("the text that waits is written before the end: %q", said)
	}
}

// A text whose line is exactly as long as the wire takes is whole, and one a
// byte longer is cut to fit.
func TestTextIsCutOnlyPastTheWiresLine(t *testing.T) {
	bare, err := EncodeEvent(NewEvent("text").Set("gen", 0).Set("message", "a").Set("delta", ""))
	if err != nil {
		t.Fatal(err)
	}
	for _, over := range []int{0, 1} {
		s := serveStreaming(t)
		delta := strings.Repeat("x", MaxLineBytes-len(bare)+over)
		s.run(func() error {
			if err := s.c.Stream(text("a"), delta); err != nil {
				return err
			}
			return s.c.Emit(own("call_1"))
		})
		said, _ := s.until("a", "own")
		if cut := strings.HasSuffix(said, TextCutNote); cut != (over > 0) || !cut && said != delta {
			t.Fatalf("a line %d past the wire's: cut %t, %d bytes of %d", over, cut, len(said), len(delta))
		}
	}
}

// Pieces gathered past one line of the wire are written in several, none of
// them cut, whatever their bytes take in the line.
func TestGatheredTextIsNeverCut(t *testing.T) {
	s := serveStreaming(t)
	piece := strings.Repeat("\x01", 100_000)
	s.run(func() error {
		for range 6 {
			if err := s.c.Stream(text("a"), piece); err != nil {
				return err
			}
		}
		return s.c.Emit(own("call_1"))
	})
	if said, _ := s.until("a", "own"); said != strings.Repeat(piece, 6) {
		t.Fatalf("the text is whole: %d bytes", len(said))
	}
}
