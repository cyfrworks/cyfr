// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// account is what Codex's app-server answers `account/read` with
// (accountOf).
func account(p *brainwire.Probe) (brainwire.Account, error) {
	o, err := openOneOff(p.Spawn, p.Stop)
	if err != nil {
		return brainwire.Account{}, err
	}
	defer o.close()
	read, err := o.call(func(id string) []byte { return request(id, "account/read", map[string]any{}) })
	switch {
	case err != nil:
		return brainwire.Account{}, err
	case read.Error != nil:
		return brainwire.Account{}, errors.New("it refused to say")
	}
	return accountOf(read), nil
}

// check runs one turn of a thread Codex keeps nothing of, with no tool of
// CYFR's, a sandbox that writes nothing and no approval asked, and is ready
// once that turn completed having said something. A request of Codex's
// meanwhile ends it: a check answers no question.
func check(p *brainwire.Probe) error {
	o, err := openOneOff(p.Spawn, p.Stop)
	if err != nil {
		return err
	}
	defer o.close()
	started, err := o.call(func(id string) []byte {
		return request(id, "thread/start", map[string]any{"ephemeral": true, "sandbox": "read-only", "approvalPolicy": "never"})
	})
	if err != nil {
		return err
	}
	var thread struct {
		Thread struct {
			ID string `json:"id"`
		} `json:"thread"`
	}
	if started.Error != nil || json.Unmarshal(started.Result, &thread) != nil || thread.Thread.ID == "" {
		return errors.New("it started no thread")
	}
	said, ended := false, false
	var failed error
	o.heard = func(m rpc) {
		var n notice
		if json.Unmarshal(m.Params, &n) != nil || n.ThreadID != thread.Thread.ID {
			return
		}
		switch m.Method {
		case "item/completed":
			said = said || n.Item.Type == "agentMessage" && n.Item.Text != ""
		case "turn/completed":
			ended = true
			if n.Turn.Status != "completed" {
				var e struct {
					Message string `json:"message"`
				}
				_ = json.Unmarshal(n.Turn.Error, &e)
				if failed = errors.New(e.Message); e.Message == "" {
					failed = errors.New("its turn did not complete")
				}
			}
		}
	}
	o.asked = errors.New("it asked a question, which a check does not answer")
	turn, err := o.call(func(id string) []byte {
		return request(id, "turn/start", map[string]any{"threadId": thread.Thread.ID, "input": []any{textItem(brainwire.CheckMessage)}})
	})
	if err != nil {
		return err
	}
	if turn.Error != nil {
		return errors.New("it did not take the message")
	}
	if err := o.until(func() bool { return ended }); err != nil {
		return err
	}
	if failed == nil && !said {
		failed = errors.New("its answer was empty")
	}
	return failed
}
