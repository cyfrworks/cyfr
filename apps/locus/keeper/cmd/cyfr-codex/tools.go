// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// CYFR's tools reach Codex as one MCP server of the thread's own
// configuration, given on `thread/start` and `thread/resume` and written
// nowhere: CYFR's stub, whose listing and calls come to the driver's socket
// (toolsock). A call comes twice, over the socket and as the thread's
// `mcpToolCall` item, and nothing orders the two: the driver shows a call
// once it has both, since the item alone says whose thread and turn it is.

// defaultStub is CYFR's MCP server in the image.
const defaultStub = "/opt/cyfr/bin/cyfr-stub"

// toolWait is how long Codex waits for a call's answer, in seconds. CYFR's
// answer has no clock, since it may wait for a person, and Codex takes no
// call without one.
const toolWait = 30 * 24 * 60 * 60

// toolServer is CYFR's MCP server as Codex's configuration writes one. A
// thread it does not start for does not start (`required`), its calls run
// side by side, its tools are in the model's first listing and not behind
// a search, and their parameters are not compacted. With cyfrsToolsAllowed,
// Codex allows its calls without asking, whatever policy it runs under.
func (d *driver) toolServer() map[string]any {
	server := map[string]any{
		"command": d.stub, "args": []string{"--socket", d.socketName}, "required": true, "supports_parallel_tool_calls": true,
		"omit_tools_from": []string{"deferred"}, "tool_timeout_sec": toolWait, "tool_input_schema_max_bytes": brainwire.MaxLineBytes,
	}
	if cyfrsToolsAllowed {
		server["default_tools_approval_mode"] = "approve"
	}
	return server
}

// personsServers are the names of the MCP servers the person's
// configuration holds, as Codex answers it for the folder it runs in
// (`config/read`). Nothing else of them is read.
func personsServers(c *client) ([]string, error) {
	params := map[string]any{}
	if folder, err := os.Getwd(); err == nil {
		params["cwd"] = folder
	}
	var answer struct {
		Config *struct {
			Servers map[string]json.RawMessage `json:"mcp_servers"`
		} `json:"config"`
	}
	refused, err := c.ask("config/read", params, &answer)
	if err == nil && (refused != nil || answer.Config == nil) {
		err = errors.New("it did not answer its configuration")
	}
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(answer.Config.Servers))
	for name := range answer.Config.Servers {
		names = append(names, name)
	}
	return names, nil
}

// serverFor is the name CYFR's server takes beside `persons`: `cyfr`, or
// the first of `cyfr-2`, `cyfr-3`… under which no tool of theirs could be
// spelled as one of CYFR's. Codex names a tool `mcp__<server>__<tool>`,
// each character but a letter, a digit and `_` as `_`.
func serverFor(persons []string) string {
	spelled := func(name string) string {
		return strings.Map(func(r rune) rune {
			if r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' {
				return r
			}
			return '_'
		}, name)
	}
	taken := func(name string) bool {
		for _, other := range persons {
			if other := spelled(other); other == spelled(name) || strings.HasPrefix(other, spelled(name)+"_") {
				return true
			}
		}
		return false
	}
	name := "cyfr"
	for n := 2; taken(name); n++ {
		name = fmt.Sprintf("cyfr-%d", n)
	}
	return name
}

// bound says why the thread does not hold CYFR's server `name` with
// exactly `tools`, as Codex answers for the thread it runs
// (`mcpServerStatus/list`), or nil once it does.
func bound(c *client, thread, name string, tools []brainwire.Tool) error {
	entries, refused, err := c.pages("mcpServerStatus/list", map[string]any{"threadId": thread, "serverName": name, "detail": "toolsAndAuthOnly"})
	if err != nil {
		return err
	}
	if refused != nil || len(entries) != 1 {
		return errors.New("it did not name CYFR's server")
	}
	var status struct {
		Name    string                     `json:"name"`
		Runtime string                     `json:"runtimeStatus"`
		Plugin  *string                    `json:"pluginId"`
		Tools   map[string]json.RawMessage `json:"tools"`
	}
	if json.Unmarshal(entries[0], &status) != nil || status.Name != name || status.Plugin != nil || status.Runtime != "connected" {
		return errors.New("CYFR's server is not connected")
	}
	if len(status.Tools) != len(tools) {
		return errors.New("it does not hold every tool")
	}
	for _, t := range tools {
		if _, held := status.Tools[t.Name]; !held {
			return errors.New("it does not hold every tool")
		}
	}
	return nil
}

// call is one of CYFR's tools running in a thread Codex runs, by its item:
// what it calls, whose turn it is, and the ask it is held under once its
// request has come.
type call struct {
	item, thread, turn, what, ask string
}

// early is a call that came over the socket before its item.
type early struct {
	ask, name, what string
	arguments       json.RawMessage
}

// The driver is its tool socket's handler (toolsock.Handler).

func (d *driver) Tools() []brainwire.Tool { return d.tools }

// Listed says nothing: Codex's own answer for its thread proves the
// binding (bound).
func (d *driver) Listed() error { return nil }

// strangersCall answers a call of a sub-agent's thread, and lostCall one
// Codex ended before its answer came.
const (
	strangersCall = "CYFR runs no call of a thread but its session's."
	lostCall      = "OpenAI Codex ended this call before CYFR answered it."
)

// Called pairs a call with its item and shows it, or keeps it until its
// item comes.
func (d *driver) Called(ask, name string, arguments json.RawMessage) (string, error) {
	if !d.running() {
		return "CYFR runs no call before its session has started.", nil
	}
	e := early{ask: ask, name: name, what: whatOf(name, arguments), arguments: arguments}
	for _, c := range d.calls {
		if c.ask == "" && c.what == e.what {
			return d.shown(c, e)
		}
	}
	d.early = append(d.early, e)
	return "", nil
}

// calling is a call's item, begun.
func (d *driver) calling(thread, turn string, i item) error {
	c := &call{item: i.ID, thread: thread, turn: turn, what: whatOf(i.Tool, i.Arguments)}
	d.calls = append(d.calls, c)
	for n, e := range d.early {
		if e.what != c.what {
			continue
		}
		d.early = append(d.early[:n:n], d.early[n+1:]...)
		refusal, err := d.shown(c, e)
		if refusal != "" {
			d.sock.Answer(e.ask, refusal, true)
		}
		return err
	}
	return nil
}

// shown shows the call as the wire's ask, or answers why it is not.
func (d *driver) shown(c *call, e early) (string, error) {
	c.ask = e.ask
	if c.thread != d.session {
		return strangersCall, nil
	}
	event, refusal := toolsock.Shown(d.gen, d.workOf(c.turn), e.ask, e.name, e.arguments)
	if refusal != "" {
		return refusal, nil
	}
	return "", d.c.Emit(event)
}

// called ends the calls `over` holds for: an ask still held under one is
// Codex's no longer, and a later answer finds none.
func (d *driver) called(over func(*call) bool) {
	left := d.calls[:0]
	for _, c := range d.calls {
		if !over(c) {
			left = append(left, c)
			continue
		}
		if c.ask != "" {
			d.sock.Answer(c.ask, lostCall, true)
		}
	}
	d.calls = left
}

// whatOf is what a call calls, the same however its arguments are spaced
// and ordered: MCP's are optional, and none are an empty object.
func whatOf(name string, arguments json.RawMessage) string {
	var value any
	decoder := json.NewDecoder(bytes.NewReader(arguments))
	decoder.UseNumber()
	if decoder.Decode(&value) != nil || value == nil {
		value = map[string]any{}
	}
	said, _ := json.Marshal([]any{name, value})
	return string(said)
}
