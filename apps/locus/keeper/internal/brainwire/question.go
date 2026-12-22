// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package brainwire

import (
	"encoding/json"
	"errors"
)

// Question is one question a program asks its person during a turn, as the
// wire's `question` carries it: the program's own words and options, in its
// order, never the driver's. A driver carries each once, under an id unique
// in its boot (ID), and answers nothing of it itself.
type Question struct {
	Gen  int64
	Work string
	ID   string
	// Kind is QuestionPermission, QuestionChoice or QuestionForm.
	Kind string
	// Text is the program's words: a permission's and a choice's always, a
	// form's only where the program gives some beyond its fields' titles.
	Text string
	// Decline says the program documents a way to decline or cancel the
	// question beside its options.
	Decline bool
	Options []Option
	Form    *Form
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

// Form is a form's fields.
type Form struct {
	Fields []Field `json:"fields"`
}

// Field is one field of a form. Type is one of "string", "number",
// "integer", "boolean", "enum" (one of Options) and "enums" (several);
// Other lets an enum or enums take the person's own words; Secret marks a
// string whose value is the person's secret, which no side keeps or logs.
type Field struct {
	Name        string        `json:"name"`
	Title       string        `json:"title"`
	Type        string        `json:"type"`
	Description string        `json:"description,omitempty"`
	Required    bool          `json:"required,omitempty"`
	Secret      bool          `json:"secret,omitempty"`
	Options     []FieldOption `json:"options,omitempty"`
	Other       bool          `json:"other,omitempty"`
	// The limits the program documents for the value, each beside its type
	// alone (the wire's `form`): a number's least and most, a string's
	// least and most length in characters and its Format (one of email,
	// uri, date, date-time), an enums' least and most picks. Absent is none.
	Minimum   *float64 `json:"minimum,omitempty"`
	Maximum   *float64 `json:"maximum,omitempty"`
	MinLength *int64   `json:"min_length,omitempty"`
	MaxLength *int64   `json:"max_length,omitempty"`
	Format    string   `json:"format,omitempty"`
	MinItems  *int64   `json:"min_items,omitempty"`
	MaxItems  *int64   `json:"max_items,omitempty"`
}

// FieldOption is one option of an enum or enums field.
type FieldOption struct {
	Value string `json:"value"`
	Label string `json:"label"`
}

// ErrNotCarried is a question outside the wire's shapes or past its
// bounds: the driver cannot carry it, and ends `asked` (WhyAsked).
var ErrNotCarried = errors.New("a question the wire cannot carry")

// Event is the question as the wire's `question`, or ErrNotCarried for
// one the wire does not take.
func (q Question) Event() (*Event, error) {
	e := NewEvent("question").Set("gen", q.Gen).SetOptional("work", q.Work).Set("question", q.ID).
		Set("kind", q.Kind).SetOptional("text", q.Text).Set("decline", q.Decline)
	if q.Options != nil {
		e.Set("options", q.Options)
	}
	if q.Form != nil {
		e.Set("form", q.Form)
	}
	if q.About != nil {
		e.Set("about", q.About)
	}
	if _, err := EncodeEvent(e); err != nil {
		return nil, ErrNotCarried
	}
	return e, nil
}

// Ask writes the question, or answers ErrNotCarried and writes nothing.
func (c *Conn) Ask(q Question) error {
	e, err := q.Event()
	if err != nil {
		return err
	}
	return c.Emit(e)
}

// Unasked says the program no longer waits on the question `id`.
func (c *Conn) Unasked(gen int64, work, id string) error {
	return c.Emit(NewEvent("unasked").Set("gen", gen).SetOptional("work", work).Set("question", id))
}

// Reply is a `reply` as read: the holder's id, the question it answers and
// its outcome (Chosen with Choice, Submitted with Form, or Declined). Form
// holds the person's values, a secret's among them: a driver passes them to
// its program and never keeps, logs or echoes them.
type Reply struct {
	ID       string
	Question string
	Outcome  string
	Choice   string
	Form     map[string]json.RawMessage
}

// ReadReply reads a `reply` command's members, as Serve hands them to a
// driver's Command.
func ReadReply(members map[string]json.RawMessage) Reply {
	r := Reply{ID: Str(members, "id"), Question: Str(members, "question"), Outcome: Str(members, "outcome"), Choice: Str(members, "choice")}
	if raw, ok := members["form"]; ok {
		_ = json.Unmarshal(raw, &r.Form)
	}
	return r
}
