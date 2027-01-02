// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package brainwire

import (
	"encoding/json"
	"errors"
	"strings"
)

// Question is one question a program asks its person during a turn, as the
// wire's `question` carries it: the program's own words and options, in its
// order, never the driver's. A driver carries each once, under an id unique
// in its boot (ID), and answers nothing of it itself.
type Question struct {
	ID string
	// Kind is QuestionPermission, QuestionChoice or QuestionForm.
	Kind string
	// Text is the program's words: a permission's and a choice's always, a
	// form's only where the program gives some above it.
	Text string
	// Decline says the program documents a way to decline or cancel the
	// question beside its options.
	Decline bool
	Options []Option
	About   *About
}

// Option is one of a question's options: the program's id and label for
// it, and what it is (AllowOnce, AllowAlways, RejectOnce, RejectAlways or
// OptionOther).
type Option struct {
	ID    string `json:"id"`
	Label string `json:"label"`
	Is    string `json:"is"`
}

// About is the program's own tool a permission is for, as `own` names one.
type About struct {
	Name   string `json:"name"`
	Kind   string `json:"kind"`
	Detail string `json:"detail,omitempty"`
}

// FormQuestion is a program's form, or whatever else it would have its person
// fill in or open elsewhere, as the question it is carried as: the program's
// words above it, if any, and that it can be declined. What it asks for stays
// with the program, since nobody fills it in, so a driver reads none of it and
// carries each, whatever it holds.
func FormQuestion(words string) Question {
	return Question{Kind: QuestionForm, Text: cutAt(strings.ToValidUTF8(words, "\uFFFD"), MaxQuestionBytes), Decline: true}
}

// ErrNotCarried is a question outside the wire's shapes or past its
// bounds: the driver cannot carry it, and ends `asked` (WhyAsked).
var ErrNotCarried = errors.New("a question the wire cannot carry")

// event is the question as the wire's `question`.
func (q Question) event() *Event {
	e := NewEvent("question").Set("question", q.ID).Set("kind", q.Kind).SetOptional("text", q.Text).Set("decline", q.Decline)
	if q.Options != nil {
		e.Set("options", q.Options)
	}
	if q.About != nil {
		e.Set("about", q.About)
	}
	return e
}

// Ask writes the question, or answers ErrNotCarried and writes nothing.
func (c *Conn) Ask(q Question) error {
	e := q.event()
	if !c.Carries(e) {
		return ErrNotCarried
	}
	return c.Emit(e)
}

// Unasked says the program no longer waits on the question `id`.
func (c *Conn) Unasked(id string) error { return c.Emit(NewEvent("unasked").Set("question", id)) }

// Reply is a `reply` as read: the holder's id, the question it answers and
// its outcome, Chosen with Choice or Declined.
type Reply struct {
	ID       string
	Question string
	Outcome  string
	Choice   string
}

// ReadReply reads a `reply` command's members, as Serve hands them to a
// driver's Command.
func ReadReply(members map[string]json.RawMessage) Reply {
	return Reply{ID: Str(members, "id"), Question: Str(members, "question"), Outcome: Str(members, "outcome"), Choice: Str(members, "choice")}
}
