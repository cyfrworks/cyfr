// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// probing is a driver of the profile for one status or check, its program
// run as `probe` runs it.
func probing(p *profile, probe *brainwire.Probe) *driver {
	d := newDriver(p, probe.Command(), probe.Conn(), probe.Home)
	d.stop = probe.Stop
	return d
}

// acpStates are ACP's `auth/status` states as the wire's accounts.
var acpStates = map[string]string{
	"authenticated": brainwire.SignedIn, "unauthenticated": brainwire.SignedOut, "not_required": brainwire.NotNeeded,
}

// acpAccount asks a program its account in ACP's own way, `auth/status`,
// which only one that advertises it may be asked; one that does not has no
// way to say.
func acpAccount(p *profile) func(*brainwire.Probe) (brainwire.Account, error) {
	return func(probe *brainwire.Probe) (brainwire.Account, error) {
		o, err := probing(p, probe).openOneOff()
		if err != nil {
			return brainwire.Account{}, err
		}
		defer o.close()
		account := brainwire.Account{Standing: brainwire.Unknown}
		if status := o.caps.Auth.Status; len(status) == 0 || string(status) == "null" {
			return account, nil
		}
		answer, err := o.call("auth/status", map[string]any{})
		var said struct {
			State string `json:"state"`
		}
		switch {
		case err != nil:
			return brainwire.Account{}, err
		case answer.Error != nil:
			return brainwire.Account{}, errors.New("it refused to say")
		}
		_ = json.Unmarshal(answer.Result, &said)
		if standing := acpStates[said.State]; standing != "" {
			account.Standing = standing
		}
		return account, nil
	}
}

// agyStatusFloor is the first Antigravity with `agy login --status`; an
// earlier one has no way to say.
var agyStatusFloor = [3]int{1, 5, 28}

// agyAccount is `agy login --status`'s exit, all it is documented by: 0
// signed in, 1 not. Its words are not read.
func agyAccount(p *brainwire.Probe) (brainwire.Account, error) {
	if !p.AtLeast(agyStatusFloor) {
		return brainwire.Account{Standing: brainwire.Unknown}, nil
	}
	ran, err := p.Run("login", "--status")
	switch {
	case err != nil:
		return brainwire.Account{}, err
	case ran.Status == 0:
		return brainwire.Account{Standing: brainwire.SignedIn}, nil
	case ran.Status == 1:
		return brainwire.Account{Standing: brainwire.SignedOut}, nil
	}
	return brainwire.Account{}, fmt.Errorf("it ended with status %d", ran.Status)
}

// openCodeAccount is what OpenCode lists of the connections set up in it,
// each a credential for one provider, which says nothing of whether it is
// valid. With none, whether a model needs one is not said: its own free
// models need none. `--standalone` keeps it from leaving a server of its
// own running.
func openCodeAccount(p *brainwire.Probe) (brainwire.Account, error) {
	ran, err := p.Run("auth", "list", "--format", "json", "--standalone")
	if err != nil {
		return brainwire.Account{}, err
	}
	var listed []struct {
		Name        string            `json:"name"`
		Connections []json.RawMessage `json:"connections"`
	}
	if ran.Status != 0 || json.Unmarshal(ran.Out, &listed) != nil || listed == nil {
		return brainwire.Account{}, fmt.Errorf("it gave no list the driver reads, and status %d", ran.Status)
	}
	account := brainwire.Account{Standing: brainwire.Unknown}
	for _, provider := range listed {
		if len(provider.Connections) > 0 {
			account.Standing = brainwire.KeySet
			account.Connections = append(account.Connections, provider.Name)
		}
	}
	return account, nil
}

// toolsOff is the configuration OpenCode reads in a check's own folder: its
// documented permissions, each denied.
const toolsOff = `{"$schema":"https://opencode.ai/config.json","permissions":[{"action":"*","resource":"*","effect":"deny"}]}
`

// acpCheck sends the program one message in a session of the driver's own,
// in a folder whose `config` file turns its tools off, and is ready once
// the prompt ended its turn having said something. The session is deleted
// after, as a listing's is.
func acpCheck(p *profile, config, content string) func(*brainwire.Probe) error {
	return func(probe *brainwire.Probe) error {
		d := probing(p, probe)
		return d.inSession(map[string]string{config: content}, func(o *oneOff, session sessionAnswer) error {
			said := false
			o.heard = func(m rpc) {
				var n struct {
					SessionID string `json:"sessionId"`
					Update    struct {
						Kind    string `json:"sessionUpdate"`
						Content struct {
							Text string `json:"text"`
						} `json:"content"`
					} `json:"update"`
				}
				if m.Method == "session/update" && json.Unmarshal(m.Params, &n) == nil && n.SessionID == session.SessionID {
					said = said || n.Update.Kind == "agent_message_chunk" && n.Update.Content.Text != ""
				}
			}
			// A check answers no question: the prompt is cancelled, and its
			// answer awaited.
			asked := false
			o.asked = func(m rpc) {
				asked = true
				o.p.WriteUnchecked(answerLine(m.ID, map[string]any{"outcome": map[string]any{"outcome": "cancelled"}}))
				o.p.WriteUnchecked(notification("session/cancel", map[string]any{"sessionId": session.SessionID}))
			}
			answer, err := o.call("session/prompt", map[string]any{"sessionId": session.SessionID, "prompt": []any{textBlock(brainwire.CheckMessage)}})
			o.heard, o.asked = nil, nil
			var ended struct {
				Reason string `json:"stopReason"`
			}
			_ = json.Unmarshal(answer.Result, &ended)
			switch {
			case err != nil:
				return err
			case asked:
				return errors.New("it asked a question, which a check does not answer")
			case answer.Error != nil:
				return errors.New(answer.Error.Message)
			case ended.Reason != "end_turn":
				return errors.New("its turn did not end")
			case !said:
				return errors.New("its answer was empty")
			}
			return nil
		})
	}
}
