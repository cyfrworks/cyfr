// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// checkWait bounds a check's asking: the wire's bound less what closing its
// app-server may take.
const checkWait = brainwire.CheckWait - 6*time.Second

// checkMessage is the one short message a check sends.
const checkMessage = "Reply with the single word OK."

// switchedOff is the configuration of a check's thread, over the person's
// own: every switch of Codex's for a tool, a hook or a notifier that runs,
// off, and each of the person's MCP servers with them.
//
// It is not every tool: a model may bring a patch and a script of its own,
// which Codex has no switch for, runs without a word to its client, and
// asks the model again after. So a check may cost more than one model call,
// and `ready` never says that nothing ran. What holds is the read-only
// sandbox with nobody to ask, tried with each such tool on 0.167.0 and
// 0.179.0: no file is made, changed or removed, in the folder or beside it,
// no command runs, and a script has no network, no file and no module. A
// patch that does not fit reads the file it names to say so, and says no
// more of it. A tool Codex does report, as an item, fails the check.
func switchedOff(persons []string) map[string]any {
	features := map[string]any{}
	for _, name := range []string{"shell_tool", "view_image", "image_generation", "apps", "plugins", "hooks", "goals", "sleep_tool",
		"tool_suggest", "memories", "multi_agent", "multi_agent_v2"} {
		features[name] = false
	}
	servers := map[string]any{}
	for _, name := range persons {
		servers[name] = map[string]any{"enabled": false}
	}
	off := map[string]any{"enabled": false}
	return map[string]any{
		"features": features, "agents": off, "web_search": "disabled", "notify": []string{}, "mcp_servers": servers,
		"tools": map[string]any{"update_plan": off, "experimental_request_user_input": off},
	}
}

// plainItems are the thread items of a turn that reports no tool.
var plainItems = map[string]bool{"userMessage": true, "agentMessage": true, "reasoning": true}

// check asks Codex one short question of `model`, or of its own default
// for none, in a thread it does not keep (`ephemeral`), in an app-server of
// the check's own.
func (d *driver) check(id, model string) error {
	bound := checkWait
	if d.c.CheckWait > 0 {
		bound = d.c.CheckWait
	}
	failed := func(err error) error {
		return d.c.Refuse(id, "OpenAI Codex did not answer CYFR's check: "+err.Error()+".")
	}
	return d.once(bound, failed, func(c *client) func() error {
		standing, reason, err := checked(c, model)
		return func() error {
			switch {
			case err != nil:
				return failed(err)
			case standing == brainwire.SignedOut:
				return d.c.RefuseSignedOut(id, signedOutSentence)
			case reason != "":
				return d.c.Refuse(id, reason)
			}
			return d.c.Emit(brainwire.NewEvent("ready").Set("id", id))
		}
	})
}

// checked is the check's asking: SignedOut when Codex answers that it needs
// a sign-in, the reason it did not pass, or neither when it did.
func checked(c *client, model string) (standing, reason string, err error) {
	raw, refused, err := c.answer(func(id string) []byte { return request(id, "account/read", map[string]any{}) })
	if err != nil {
		return "", "", err
	}
	if said, _ := accountOf(raw, refused != nil); said.Standing == brainwire.SignedOut {
		return said.Standing, "", nil
	}
	persons, err := personsServers(c)
	if err != nil {
		return "", "", err
	}
	params := map[string]any{"ephemeral": true, "approvalPolicy": "never", "sandbox": "read-only", "config": switchedOff(persons)}
	if model != "" {
		params["model"] = model
	}
	var opened struct {
		Model  string `json:"model"`
		Thread struct {
			ID        string `json:"id"`
			Ephemeral bool   `json:"ephemeral"`
		} `json:"thread"`
	}
	if refused, err = c.ask("thread/start", params, &opened); err != nil {
		return "", "", err
	}
	const lead = "OpenAI Codex did not take CYFR's check"
	switch {
	case refused != nil:
		return "", brainwire.Reason(lead, []byte(refused.Message)), nil
	case !opened.Thread.Ephemeral:
		return "", lead + ": it would keep its session.", nil
	case model != "" && opened.Model != model:
		return "", lead + " for the model chosen, but for another.", nil
	}
	var turn struct {
		Turn struct {
			ID string `json:"id"`
		} `json:"turn"`
	}
	c.kept = nil
	refused, err = c.ask("turn/start", map[string]any{"threadId": opened.Thread.ID, "input": []any{textItem(checkMessage)}}, &turn)
	if err != nil {
		return "", "", err
	}
	if refused != nil {
		return "", brainwire.Reason(lead, []byte(refused.Message)), nil
	}
	c.farewell = request("cyfr-stop", "turn/interrupt", map[string]any{"threadId": opened.Thread.ID, "turnId": turn.Turn.ID})
	return checkTurn(c, opened.Thread.ID, turn.Turn.ID)
}

// checkTurn reads the check's turn to its end: it passes when Codex says it
// completed, having answered something, by the model asked, and reported no
// tool.
func checkTurn(c *client, thread, turn string) (standing, reason string, err error) {
	const ran = "OpenAI Codex ran something of its own to answer CYFR's check, so it did not pass."
	said := false
	kept := c.kept
	for {
		var line []byte
		if len(kept) > 0 {
			line, kept = kept[0], kept[1:]
		} else if _, line, err = c.next(); err != nil {
			return "", "", err
		}
		var m rpc
		var n notice
		if json.Unmarshal(line, &m) != nil || m.Method == "" || json.Unmarshal(m.Params, &n) != nil || n.ThreadID == "" {
			continue
		}
		switch {
		case n.ThreadID != thread:
			return "", ran, nil
		case (m.Method == "item/started" || m.Method == "item/completed") && !plainItems[n.Item.Type]:
			return "", ran, nil
		case m.Method == "item/completed" && n.Item.Type == "agentMessage":
			said = said || strings.TrimSpace(n.Item.Text) != ""
		case m.Method == "model/rerouted":
			return "", "OpenAI Codex answered CYFR's check with another model than the one chosen.", nil
		case m.Method == "turn/completed" && n.Turn.ID == turn:
			return "", checkEnd(n, said), nil
		}
	}
}

// checkEnd is why the check's ended turn did not pass, or "".
func checkEnd(n notice, said bool) string {
	switch {
	case n.Turn.Status == "completed" && said:
		return ""
	case n.Turn.Status == "completed":
		return "OpenAI Codex answered CYFR's check with nothing."
	case n.Turn.Status == "failed":
		var failure struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(n.Turn.Error, &failure)
		return brainwire.Reason(turnSentence(errorKind(n.Turn.Error), 0), []byte(failure.Message))
	}
	return "OpenAI Codex's answer to CYFR's check was cut short."
}

// checks says that every version the driver drives answers a check.
func checks(*brainwire.Probe) bool { return true }
