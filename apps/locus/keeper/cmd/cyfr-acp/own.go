// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"regexp"
	"sort"
	"strings"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// The program's own tool calls, as its ACP tool_call updates show them, by
// their documented fields: the call's id, `name`, `kind`, `status`,
// `rawInput`, `locations` and `diff` content. A call is CYFR's by what it
// is, the server it names being the one CYFR's took in this session
// (profile.mcpCall): it is never an own row and carries no detail, whether
// the socket took it, its gate refused it or it never reached the socket,
// so nothing the gate withholds reaches the wire as what a call ran. Every
// other call is the program's own, a person's server's among them, shown
// from the update that has it run (in_progress), by when its input shows
// what it runs, until its end, or else at its end, start and end together.
//
// Nothing of this grows through a turn: a call is dropped when it ends, and
// the turn's end drops the rest. A call still open when the turn ends, the
// session closes or the program dies is shown first, so nothing that ran is
// missing from the activity. Such a call, ended by the turn's end and not
// by the program, is shown once: Antigravity can complete in the next
// prompt a call it left pending, and an update of a call the turn's end
// ended changes nothing until its own end, which forgets it. A call the
// program ended is not remembered, so an id used again is a new call.

// flushedKept bounds the calls a session remembers as ended by a turn's
// end, the oldest forgotten first: a late update of one forgotten shows it
// again, a start and an end of its own.
const flushedKept = brainwire.MaxList

// toolCall is what the driver reads of a tool_call or tool_call_update.
type toolCall struct {
	ID        string          `json:"toolCallId"`
	Name      string          `json:"name"`
	Status    string          `json:"status"`
	Kind      string          `json:"kind"`
	Title     string          `json:"title"`
	Input     json.RawMessage `json:"rawInput"`
	Output    json.RawMessage `json:"rawOutput"`
	Content   json.RawMessage `json:"content"`
	Locations []struct {
		Path string `json:"path"`
	} `json:"locations"`
}

// over says the update is of a call that has ended.
func (u toolCall) over() bool { return u.Status == "completed" || u.Status == "failed" }

// ownCall is one of the program's tool calls, by its call id, the `call`
// its start and end carry, with the tool's name and ACP kind as last given
// and what it runs.
type ownCall struct {
	// title is the program's own words for the call, as last given, which a
	// permission that names the call by its id alone is asked in (never
	// shown as what ran: it may carry a folder's path).
	id, name, kind, runs, title string
	seen                        int
	// running is one the program last said runs.
	running bool
	// started is a call shown from its start, ours one that is CYFR's
	// (cyfrs), never shown, and named one some update of which says what tool
	// it is: its name, or a kind that says one, which is any but other.
	started, ours, named bool
}

// words are what a call left running is told by: what it runs, or its
// tool's name where that is no more than its input whole.
func (c *ownCall) words() string {
	if json.Valid([]byte(c.runs)) {
		return c.name
	}
	return c.runs
}

// acpKinds are the tool kinds ACP names; any other is shown as other.
var acpKinds = map[string]bool{"read": true, "edit": true, "delete": true, "move": true, "search": true,
	"execute": true, "think": true, "fetch": true, "switch_mode": true, "other": true}

// ownKinds are the wire's kinds of ACP's own (`own.kind`): a kind not
// named here, `think`, `switch_mode` and `other` among them, is other.
var ownKinds = map[string]string{"read": brainwire.KindRead, "edit": brainwire.KindEdit, "delete": brainwire.KindEdit,
	"move": brainwire.KindEdit, "search": brainwire.KindSearch, "execute": brainwire.KindRun, "fetch": brainwire.KindFetch}

// ownKind is what a call's run does as the wire names it: an MCP call's
// is other, whatever kind the program gave it.
func ownKind(call *ownCall) string {
	if kind, ok := ownKinds[call.kind]; ok && !strings.HasPrefix(call.name, "mcp:") {
		return kind
	}
	return brainwire.KindOther
}

// namePart is a server's or a tool's name as an own call shows it.
var namePart = regexp.MustCompile(`^[A-Za-z0-9_.-]{1,64}$`)

// ownName is what is shown of a call: an MCP call's `mcp:<server>/<tool>`,
// each part a bounded name of a few characters; the tool's name, where it is
// one such; or else its ACP kind, never a title, which may carry a folder's
// path.
func (d *driver) ownName(call *ownCall, u toolCall) string {
	if server, tool, ok := d.p.mcpCall(d, u.Name, u.Input); ok && namePart.MatchString(server) && namePart.MatchString(tool) {
		return "mcp:" + server + "/" + tool
	}
	switch {
	case strings.HasPrefix(call.name, "mcp:"):
		return call.name
	case namePart.MatchString(u.Name):
		return u.Name
	case call.name != "":
		return call.name
	case acpKinds[call.kind]:
		return call.kind
	}
	return "other"
}

// runs says what a call's input runs: its command, else the first place it
// acts on, else its whole input.
func (d *driver) runs(u toolCall) string {
	var input map[string]json.RawMessage
	var command string
	if json.Unmarshal(u.Input, &input) == nil && json.Unmarshal(input[d.p.command], &command) == nil && command != "" {
		return brainwire.Detail(command)
	}
	if len(u.Locations) > 0 && u.Locations[0].Path != "" {
		return brainwire.Detail(u.Locations[0].Path)
	}
	return brainwire.InputDetail(u.Input, "", "")
}

// ownUpdate reads one tool_call update.
func (d *driver) ownUpdate(u toolCall) error {
	if u.ID == "" {
		return nil
	}
	call, seen := d.own[u.ID]
	if !seen {
		call = &ownCall{id: u.ID, seen: len(d.own)}
		d.own[u.ID] = call
	}
	if u.Kind != "" {
		call.kind = u.Kind
	}
	if u.Title != "" {
		call.title = u.Title
	}
	_, says := ownKinds[u.Kind]
	call.named = call.named || u.Name != "" || says
	call.ours = call.ours || d.cyfrs(u)
	if !call.ours {
		call.name = d.ownName(call, u)
		// An update without the input names the place alone.
		if runs := d.runs(u); runs != "" && (call.runs == "" || len(u.Input) > 0) {
			call.runs = runs
		}
	}
	if u.Status != "" {
		call.running = u.Status == "in_progress"
	}
	if !call.ours && !call.started && call.running {
		if err := d.startOwn(call); err != nil {
			return err
		}
	}
	if !u.over() {
		return nil
	}
	delete(d.own, u.ID)
	if d.p.leaves != nil {
		if pid := d.p.leaves(u.Output); pid != 0 {
			if err := d.c.Behind(u.ID, brainwire.Left{Words: call.words(), PID: pid}); err != nil {
				return err
			}
		}
	}
	return d.showOwn(call, changes(u.Content))
}

// cyfrs says a call is one of CYFR's own tools by what it is: the server it
// names is the one CYFR's took in this session.
func (d *driver) cyfrs(u toolCall) bool {
	server, _, ok := d.p.mcpCall(d, u.Name, u.Input)
	return ok && d.server != "" && server == d.server
}

// late says an update is of a call the turn's end ended, and so shows and
// changes nothing; its own end forgets the call.
func (d *driver) late(u toolCall) bool {
	if _, ok := d.flushed[u.ID]; !ok {
		return false
	}
	if u.over() {
		delete(d.flushed, u.ID)
	}
	return true
}

// flushedEnd remembers that the turn's end ended the call `id`, as the
// latest so remembered. The one structure holds each id once, by when it
// was last remembered: forgetting it forgets it everywhere, and at the
// bound the one remembered longest ago is forgotten.
func (d *driver) flushedEnd(id string) {
	if d.flushed == nil {
		d.flushed = map[string]uint64{}
	}
	if _, ok := d.flushed[id]; !ok && len(d.flushed) >= flushedKept {
		oldest, at := "", ^uint64(0)
		for other, when := range d.flushed {
			if when < at {
				oldest, at = other, when
			}
		}
		delete(d.flushed, oldest)
	}
	d.flushedAt++
	d.flushed[id] = d.flushedAt
}

// changes are the file changes a tool call's content shows, its diffs.
func changes(content json.RawMessage) []brainwire.Change {
	var blocks []struct {
		Type    string `json:"type"`
		Path    string `json:"path"`
		OldText string `json:"oldText"`
		NewText string `json:"newText"`
	}
	_ = json.Unmarshal(content, &blocks)
	var out []brainwire.Change
	for _, b := range blocks {
		if b.Type == "diff" {
			out = append(out, brainwire.Change{Path: b.Path, Old: b.OldText, New: b.NewText})
		}
	}
	return out
}

// detail is the one gate a call's detail passes, at its start and at its
// end: a call no update says what tool it is has none of any kind, since it
// may be one CYFR's gate refused.
func (c *ownCall) detail(text string) string {
	if !c.named {
		return ""
	}
	return text
}

// startOwn shows a call's start, with what its input shows it runs.
func (d *driver) startOwn(call *ownCall) error {
	call.started = true
	return d.c.Emit(brainwire.NewEvent("own").Set("call", brainwire.CallID(call.id)).Set("name", call.name).Set("kind", ownKind(call)).Set("phase", "start").
		SetOptional("detail", call.detail(call.runs)))
}

// showOwn shows a call's end, and its start first if it was not shown, the
// end with the changes it made.
func (d *driver) showOwn(call *ownCall, made []brainwire.Change) error {
	if call.ours {
		return nil
	}
	if !call.started {
		if err := d.startOwn(call); err != nil {
			return err
		}
	}
	did := ""
	if len(made) > 0 {
		did = brainwire.ChangeDetail(made)
	}
	return d.c.Emit(brainwire.NewEvent("own").Set("call", brainwire.CallID(call.id)).Set("name", call.name).Set("kind", ownKind(call)).Set("phase", "end").
		SetOptional("detail", call.detail(did)))
}

// flushOwn shows each own call still open, in the order they were first
// seen, drops everything held of the turn's calls, and says which they were.
func (d *driver) flushOwn() ([]*ownCall, error) {
	open := make([]*ownCall, 0, len(d.own))
	for _, call := range d.own {
		open = append(open, call)
	}
	d.own = map[string]*ownCall{}
	sort.Slice(open, func(i, j int) bool { return open[i].seen < open[j].seen })
	for _, call := range open {
		d.flushedEnd(call.id)
		if err := d.showOwn(call, nil); err != nil {
			return nil, err
		}
	}
	return open, nil
}
