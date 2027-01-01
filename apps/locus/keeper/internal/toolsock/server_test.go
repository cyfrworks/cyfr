// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package toolsock

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// loop stands for a driver: what it is handed runs in the test's own
// goroutine, as a driver's loop runs it.
type loop struct {
	inbox  chan func() error
	listed int
	asks   []string
	refuse string
}

func (l *loop) Tools() []brainwire.Tool {
	return []brainwire.Tool{{Name: "files", Parameters: json.RawMessage(`{}`)}}
}
func (l *loop) Listed() error { l.listed++; return nil }
func (l *loop) Called(ask, use, name string, arguments json.RawMessage) (string, error) {
	if l.refuse != "" {
		return l.refuse, nil
	}
	l.asks = append(l.asks, ask+" "+name+use+" "+string(arguments))
	return "", nil
}

// asked is a request sent as the stub sends one, its answer read.
func asked[A any](name string, r Request) chan A {
	answered := make(chan A, 1)
	go func() {
		var answer A
		_ = Ask(name, r, &answer)
		answered <- answer
	}()
	return answered
}

func TestAServerListsHoldsAnswersAndCloses(t *testing.T) {
	name := filepath.Join(os.TempDir(), fmt.Sprintf("cyfr-toolsock-test-%d", os.Getpid()))
	l := &loop{inbox: make(chan func() error)}
	s, err := Serve(name, l.inbox, l)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close(time.Time{})
	if _, err := Serve(name, l.inbox, l); err == nil {
		t.Fatal("a space has one listener")
	}
	turn := func() {
		t.Helper()
		if err := (<-l.inbox)(); err != nil {
			t.Fatal(err)
		}
	}

	listing := asked[Listing](name, Request{Op: "list"})
	turn()
	if got := <-listing; len(got.Tools) != 1 || got.Tools[0].Name != "files" || l.listed != 1 {
		t.Fatalf("a listing is the start's tools: %v, told %d times", got, l.listed)
	}

	// A call is held until its answer, one with no arguments as an empty
	// object, and an answer to none it holds is said so.
	call := asked[Result](name, Request{Op: "call", Name: "files"})
	turn()
	ask, rest, _ := strings.Cut(l.asks[0], " ")
	if rest != "files {}" || !s.Holding() {
		t.Fatalf("the call is shown and held: %q", l.asks[0])
	}
	if held, _ := s.Answer("another", "x", false); held {
		t.Fatal("no call is held under another's id")
	}
	if held, written := s.Answer(ask, "three lines", false); !held || !written {
		t.Fatalf("the call takes its answer: %v %v", held, written)
	}
	if got := <-call; got.Text != "three lines" || got.IsError || s.Holding() {
		t.Fatalf("the answer reaches the caller once: %v", got)
	}

	for refusal, r := range map[string]Request{
		"one object": {Op: "call", Name: "files", Arguments: json.RawMessage(`[1]`)},
		"not now":    {Op: "call", Name: "files", Arguments: json.RawMessage(`{}`)},
	} {
		l.refuse = "not now"
		call := asked[Result](name, r)
		turn()
		if got := <-call; !got.IsError || !strings.Contains(got.Text, refusal) || s.Holding() {
			t.Fatalf("a call that is not shown is answered why, and held by nobody: %v", got)
		}
	}

	l.refuse = ""
	last := asked[Result](name, Request{Op: "call", Name: "files"})
	turn()
	s.Close(time.Time{})
	if got := <-last; !got.IsError || !strings.Contains(got.Text, "closed the session") {
		t.Fatalf("a call held at the close is answered an error: %v", got)
	}
	if err := Ask(name, Request{Op: "list"}, &Listing{}); err == nil {
		t.Fatal("nothing listens once it is closed")
	}
}

// Arguments past a line of the wire refuse the call with words its model
// reads, and no part of them is in the refusal.
func TestACallPastALineIsNotShown(t *testing.T) {
	c := brainwire.NewConn("test", io.Discard, io.Discard)
	numbers := func(many int) string { return "[" + strings.Repeat("0,", many-1) + "0]" }
	for _, big := range []string{
		`{"text":"` + strings.Repeat("CANARY", brainwire.MaxLineBytes/6) + `"}`,
		`{"CANARY":` + numbers(brainwire.MaxLineValues) + `}`,
		`{"CANARY":` + strings.Repeat("[", 200) + strings.Repeat("]", 200) + `}`,
	} {
		if e, refusal := Shown(c, "a", "files", json.RawMessage(big)); e != nil || !strings.Contains(refusal, "past what CYFR takes") || strings.Contains(refusal, "CANARY") {
			t.Fatalf("refused in the driver's words: %.200s", refusal)
		}
	}
	if e, refusal := Shown(c, "a", "run_start", json.RawMessage(`{"input":{"samples":`+numbers(65_536)+`}}`)); e == nil || refusal != "" {
		t.Fatalf("a run's samples are shown: %q", refusal)
	}
	if e, refusal := Shown(c, "a", "files", json.RawMessage(`{}`)); e == nil || refusal != "" {
		t.Fatalf("a call of no work is shown: %q", refusal)
	}
}
