// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"cmp"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// What Claude Code asks in a turn, as the Agent SDK hands it to the bridge.
// The driver carries it as a `question` and gives the holder's `reply` to the
// SDK once, by its documented way.
//
//   - A permission (`canUseTool`, any tool but AskUserQuestion) is the
//     options the SDK documents for its callback (the SDK's "Handle approvals
//     and user input", "Respond to tool requests"), each named as that page
//     names it: Approve, the call allowed; Approve and remember, allowed with
//     the suggestions Claude Code gave that are an allow rule kept in the
//     person's own settings (`addRules`, `allow`, destination
//     `localSettings`, as that page's example keeps them), never one that sets
//     a mode or adds folders, offered only where there is one and Claude Code
//     does not say to leave the choice out; and Reject, the call denied with
//     the reason CYFR gives, after which Claude goes on.
//   - AskUserQuestion is a form with no words above it. Declining denies the
//     call.
//   - What an MCP server asks (`onElicitation`), a form or a page to open, is a
//     form under the server's own message. Declining is MCP's `decline`.
//
// Nobody fills a form in, so what one asks for is not read (brainwire's
// FormQuestion). A permission past the wire's bounds ends the turn `asked`.

// rejected tells Claude why a turn gives no leave.
const rejected = "CYFR does not grant permission in a turn."

// question is one question carried and not yet answered or withdrawn: the
// bridge's id for it, and the SDK's result for each of its options and for
// declining it, nil where it cannot be declined.
type question struct {
	bridge   string
	results  map[string]json.RawMessage
	declined json.RawMessage
	// replied says the reply was given and the bridge has not yet said what
	// became of it.
	replied bool
}

// asking is one `question` line of the bridge's.
type asking struct {
	ID      string          `json:"id"`
	Via     string          `json:"via"`
	Tool    string          `json:"tool"`
	Input   json.RawMessage `json:"input"`
	Context struct {
		Title                   string            `json:"title"`
		DisplayName             string            `json:"displayName"`
		Description             string            `json:"description"`
		DecisionReason          string            `json:"decisionReason"`
		Suggestions             []json.RawMessage `json:"suggestions"`
		SuppressAlwaysAllowRule bool              `json:"suppressAlwaysAllowRule"`
		AutoModeUnchecked       bool              `json:"autoModeUnchecked"`
	} `json:"context"`
	Request struct {
		Message string `json:"message"`
	} `json:"request"`
}

// carried is a question of the bridge's as the wire's, and what answers it.
func carried(a asking) (brainwire.Question, *question) {
	held := &question{bridge: a.ID}
	var q brainwire.Question
	switch {
	case a.Via == "elicitation":
		q, held.declined = brainwire.FormQuestion(a.Request.Message), mustJSON(map[string]any{"action": "decline"})
	case a.Tool == "AskUserQuestion":
		q, held.declined = brainwire.FormQuestion(""), mustJSON(map[string]any{"behavior": "deny", "message": rejected})
	default:
		q, held.results = permission(a)
	}
	return q, held
}

// permission is a tool's permission, with the SDK's result for each option.
func permission(a asking) (brainwire.Question, map[string]json.RawMessage) {
	c := a.Context
	words := []string{}
	for _, w := range []string{cmp.Or(c.Title, c.DisplayName), c.Description, c.DecisionReason} {
		if w != "" && !slices.Contains(words, w) {
			words = append(words, w)
		}
	}
	q := brainwire.Question{Kind: brainwire.QuestionPermission, Text: strings.Join(words, "\n"),
		About: &brainwire.About{Name: ownName(a.Tool), Kind: ownKind(a.Tool), Detail: brainwire.InputDetail(a.Input, "command", "file_path")}}
	results := map[string]json.RawMessage{}
	add := func(id, label, is string, result any) {
		q.Options = append(q.Options, brainwire.Option{ID: id, Label: label, Is: is})
		results[id] = mustJSON(result)
	}
	add("approve", "Approve", brainwire.AllowOnce, map[string]any{"behavior": "allow"})
	var kept []json.RawMessage
	for _, s := range c.Suggestions {
		var rule struct {
			Type, Behavior, Destination string
		}
		if json.Unmarshal(s, &rule) == nil && rule.Type == "addRules" && rule.Behavior == "allow" && rule.Destination == "localSettings" {
			kept = append(kept, s)
		}
	}
	if len(kept) > 0 && !c.SuppressAlwaysAllowRule && !c.AutoModeUnchecked {
		add("remember", "Approve and remember", brainwire.AllowAlways, map[string]any{"behavior": "allow", "updatedPermissions": kept})
	}
	add("reject", "Reject", brainwire.RejectOnce, map[string]any{"behavior": "deny", "message": rejected})
	return q, results
}

// result is the SDK's result for the reply to `q`, or the sentence that
// refuses a reply that does not fit it.
func (q *question) result(r brainwire.Reply) (json.RawMessage, string) {
	if r.Outcome == brainwire.Chosen {
		if result, ok := q.results[r.Choice]; ok {
			return result, ""
		}
		return nil, "Claude Code did not offer that choice."
	}
	if q.declined == nil {
		return nil, "Claude Code offers no way to decline that question."
	}
	return q.declined, ""
}

// question carries one question of the bridge's, or ends the turn `asked`
// when it cannot.
func (d *driver) question(a asking) error {
	if d.starting != nil {
		return askedEnd()
	}
	if d.asked {
		return nil
	}
	q, held := carried(a)
	d.questions++
	q.ID = fmt.Sprintf("question-%d", d.questions)
	err := d.c.Ask(q)
	if err == nil {
		d.waiting[q.ID] = held
	}
	if err != brainwire.ErrNotCarried {
		return err
	}
	// Nobody answers it: the turn is stopped the program's way.
	d.asked, d.due = true, time.Now().Add(askedWait)
	return d.h.Write(job(map[string]any{"op": "interrupt"}))
}

// reply gives the holder's reply to the program, once, and answers it once
// the bridge has said the program took it.
func (d *driver) reply(r brainwire.Reply) error {
	q, ok := d.waiting[r.Question]
	if !ok || q.replied || !d.running() {
		return d.c.Refuse(r.ID, "Claude Code no longer waits on that question.")
	}
	result, refusal := q.result(r)
	if refusal != "" {
		return d.c.Refuse(r.ID, refusal)
	}
	// The question stays until the bridge says what became of it, so that a
	// withdrawal meanwhile is still said.
	q.replied = true
	d.replies[q.bridge] = r.ID
	return d.h.Write(job(map[string]any{"op": "answer", "id": q.bridge, "result": result}))
}

// answered answers the reply the bridge gave: the program took it, or no
// longer waited on its question.
func (d *driver) answered(bridge string, gone bool) error {
	for wire, q := range d.waiting {
		if q.bridge == bridge {
			delete(d.waiting, wire)
			if gone {
				if err := d.c.Unasked(wire); err != nil {
					return err
				}
			}
			break
		}
	}
	id, ok := d.replies[bridge]
	if !ok {
		return nil
	}
	delete(d.replies, bridge)
	if gone {
		return d.c.Refuse(id, "Claude Code no longer waits on that question.")
	}
	return d.c.Accept(id)
}

// withdrawn says that the program stopped waiting on a question by itself.
func (d *driver) withdrawn(bridge string) error {
	for id, q := range d.waiting {
		if q.bridge == bridge {
			delete(d.waiting, id)
			if d.asked {
				return nil
			}
			return d.c.Unasked(id)
		}
	}
	return nil
}

func mustJSON(v any) json.RawMessage {
	line, _ := brainwire.Marshal(v)
	return line
}
