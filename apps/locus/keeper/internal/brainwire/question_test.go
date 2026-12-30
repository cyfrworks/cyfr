// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package brainwire

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
	"time"
)

// asking is a stand-in driver whose program asks its person one question
// in its turn and waits: the work goes on only once the reply comes, and
// the reply's outcome is what the program was given.
type asking struct {
	c     *Conn
	q     Question
	given chan Reply
}

func (d *asking) Command(t string, members map[string]json.RawMessage) error {
	switch t {
	case "work":
		if err := d.c.Accept(Str(members, "id")); err != nil {
			return err
		}
		return d.c.Ask(d.q)
	case "reply":
		r := ReadReply(members)
		if r.Question != d.q.ID {
			return d.c.Refuse(r.ID, "The program no longer waits on that question.")
		}
		d.given <- r
		if err := d.c.Accept(r.ID); err != nil {
			return err
		}
		return d.c.Emit(NewEvent("idle").Set("answered", []string{}).Set("stop", "end_turn"))
	}
	return Fail(1, WhyBroken, "a command the stand-in does not take: "+t)
}
func (d *asking) Process() *Process          { return nil }
func (d *asking) Line([]byte) error          { return nil }
func (d *asking) Ended() error               { return nil }
func (d *asking) Close()                     {}
func (d *asking) Deadline() <-chan time.Time { return nil }
func (d *asking) Expired() error             { return nil }
func (d *asking) Inbox() <-chan func() error { return nil }
func (d *asking) Begins([]byte) bool         { return false }
func (d *asking) Quiet() bool                { return false }
func (d *asking) Over() error                { return nil }

// A question is carried in the program's words, waits for its reply, and
// the reply reaches the program whole: nothing answers it but the reply.
func TestAQuestionWaitsForItsReplyAndTheReplyReachesTheProgram(t *testing.T) {
	permission := Question{ID: "perm_1", Kind: QuestionPermission, Text: "Run npm test?", Decline: false,
		Options: []Option{{"allow_once", "Allow once", AllowOnce}, {"allow_always", "Always allow", AllowAlways}, {"reject_once", "Deny", RejectOnce}},
		About:   &About{Name: "Bash", Kind: KindRun, Detail: "npm test"}}
	form := Question{ID: "ask_1", Kind: QuestionForm, Text: "Which colour?", Decline: true, Form: &Form{Fields: []Field{
		{Name: "color", Title: "Colour", Type: "enum", Options: []FieldOption{{"red", "Red"}, {"blue", "Blue"}}, Other: true},
		{Name: "sizes", Title: "Sizes", Type: "enums", Options: []FieldOption{{"s", "Small"}, {"l", "Large"}}},
	}}}
	for _, c := range []struct {
		q     Question
		reply string
		want  Reply
	}{
		{permission, `{"t":"reply","id":"r1","question":"perm_1","outcome":"chosen","choice":"allow_always"}`,
			Reply{ID: "r1", Question: "perm_1", Outcome: Chosen, Choice: "allow_always"}},
		{form, `{"t":"reply","id":"r1","question":"ask_1","outcome":"submitted","form":{"color":"green","sizes":["s"]}}`,
			Reply{ID: "r1", Question: "ask_1", Outcome: Submitted, Form: map[string]json.RawMessage{"color": json.RawMessage(`"green"`), "sizes": json.RawMessage(`["s"]`)}}},
		{form, `{"t":"reply","id":"r1","question":"ask_1","outcome":"declined"}`, Reply{ID: "r1", Question: "ask_1", Outcome: Declined}},
	} {
		in, holder := io.Pipe()
		out, events := io.Pipe()
		d := &asking{q: c.q, given: make(chan Reply, 1)}
		d.c = NewConn("cyfr-stand-in", events, io.Discard)
		done := make(chan int)
		go func() { done <- Serve(d.c, d, in, nil); _ = events.Close() }()
		read := bufio.NewScanner(out)
		next := func() map[string]json.RawMessage {
			if !read.Scan() {
				t.Fatalf("%s: no line", c.q.ID)
			}
			_, members, err := ReadLine(read.Bytes(), Events)
			if err != nil {
				t.Fatalf("%s: %s does not read: %v", c.q.ID, read.Text(), err)
			}
			return members
		}
		write := func(line string) {
			if _, err := holder.Write([]byte(line + "\n")); err != nil {
				t.Fatal(err)
			}
		}
		next() // hello
		write(`{"t":"work","id":"w","work":"trn_1"}`)
		if got := Str(next(), "id"); got != "w" {
			t.Fatalf("the work is accepted: %s", got)
		}
		asked := next()
		if Str(asked, "t") != "question" || Str(asked, "question") != c.q.ID || Str(asked, "work") != "trn_1" || Str(asked, "text") != c.q.Text {
			t.Fatalf("the program's question, in its words: %v", asked)
		}
		select {
		case r := <-d.given:
			t.Fatalf("nothing answers the question but its reply: %+v", r)
		case <-time.After(50 * time.Millisecond): // sleep-ok: a bounded look for an answer that must not come
		}
		write(c.reply)
		got := <-d.given
		if got.ID != c.want.ID || got.Question != c.want.Question || got.Outcome != c.want.Outcome || got.Choice != c.want.Choice ||
			!sameForm(got.Form, c.want.Form) {
			t.Fatalf("the reply reaches the program whole: %+v, not %+v", got, c.want)
		}
		if Str(next(), "t") != "accepted" || Str(next(), "t") != "idle" {
			t.Fatal("the reply is accepted, and the work goes on")
		}
		_ = holder.Close()
		<-done
	}
}

func sameForm(a, b map[string]json.RawMessage) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if !bytes.Equal(v, b[k]) {
			return false
		}
	}
	return true
}

// A question outside the wire's shapes is not carried: the driver gets
// ErrNotCarried and writes nothing, to end `asked`.
func TestAQuestionTheWireCannotCarryIsWrittenNowhere(t *testing.T) {
	var out bytes.Buffer
	c := NewConn("cyfr-stand-in", &out, io.Discard)
	many := make([]Option, MaxOptions+1)
	for i := range many {
		many[i] = Option{ID: strings.Repeat("o", i+1), Label: "O", Is: OptionOther}
	}
	for _, q := range []Question{
		{ID: "q", Kind: QuestionChoice, Text: "Pick", Options: many},
		{ID: "q", Kind: QuestionForm, Text: "Fill", Form: &Form{Fields: []Field{{Name: "d", Title: "When", Type: "date"}}}},
		{ID: "q", Kind: QuestionPermission, Text: "Run?"},
		{ID: "q", Kind: QuestionChoice, Text: strings.Repeat("x", MaxQuestionBytes+1), Options: many[:1]},
		// What a mask is written as is no mask yet: each byte of it counts,
		// wherever the program has it in what it asks.
		{ID: "q", Kind: QuestionChoice, Text: withMark(MaxQuestionBytes + 1), Options: many[:1]},
		{ID: "q", Kind: QuestionChoice, Text: "Pick", Options: []Option{{ID: "o", Label: withMark(MaxQuestionBytes + 1), Is: OptionOther}}},
		{ID: "q", Kind: QuestionForm, Form: &Form{Fields: []Field{{Name: "d", Title: withMark(MaxQuestionBytes + 1), Type: "string"}}}},
	} {
		if err := c.Ask(q); !errors.Is(err, ErrNotCarried) {
			t.Fatalf("%+v is not carried: %v", q, err)
		}
	}
	if out.Len() != 0 {
		t.Fatalf("nothing is written of it: %s", out.String())
	}
	if err := c.Ask(Question{ID: "q", Kind: QuestionChoice, Text: withMark(MaxQuestionBytes), Options: many[:1]}); err != nil {
		t.Fatalf("one at its bound is written: %v", err)
	}
}

// withMark is a text of so many bytes with what a mask is written as in it.
func withMark(size int) string {
	const mark = "[REDACTED] "
	return mark + strings.Repeat("x", size-len(mark))
}
