// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// A native session is a Codex thread, which Codex keeps in its own folder
// and the driver never looks for there: it asks Codex to read, list and
// delete one. `thread/delete` removes the thread's rollout and rows and
// those of the sub-agents it started, and refuses while another process
// has it open or a thread attached to it stands (0.167.0 to 0.179.0). The
// shell snapshots older versions kept, which hold the environment a
// thread's commands ran in, may remain (`leaves`, package drivers). The one
// file of the driver's own is the record of the thread's instructions
// (instructions.go).

// oneOffWait bounds a removal's and a listing's app-server.
const oneOffWait = 150 * time.Second

// forget has Codex delete the thread `session`, and nothing else: another
// thread, and the sign-in, stay. The thread that runs here is not removed:
// Codex would end it. `forgot` is Codex's own answer that it deleted it.
// A refusal by which nothing was removed may be asked again; a removal
// that did not answer, or a thread Codex no longer lists, is confirmed by
// nothing, and is asked for no more.
func (d *driver) forget(id, session string) error {
	if d.h != nil && d.session == session {
		return d.c.Refuse(id, "That session runs now; it is closed before it is forgotten.")
	}
	failed := func(err error) error {
		return d.c.Refuse(id, "OpenAI Codex could not be asked to remove the session's thread: "+err.Error()+".")
	}
	return d.once(oneOffWait, failed, func(c *client) func() error {
		refuse := func(why, reason string) func() error {
			return func() error {
				if why == "" {
					return d.c.Refuse(id, reason)
				}
				clearHanded(d.home, session)
				return d.c.RefuseAs(id, why, reason)
			}
		}
		var read struct {
			Thread struct {
				ID         string  `json:"id"`
				Originator string  `json:"originator"`
				Parent     *string `json:"parentThreadId"`
			} `json:"thread"`
		}
		refused, err := c.ask("thread/read", map[string]any{"threadId": session}, &read)
		if err != nil {
			return func() error { return failed(err) }
		}
		if refused != nil {
			absent, err := c.absent(session)
			switch {
			case err != nil:
				return func() error { return failed(err) }
			case absent:
				return refuse(brainwire.Uncertain, "OpenAI Codex lists no such session, so it confirmed no removal of it.")
			}
			return refuse("", "OpenAI Codex could not read the session's thread, so it was not removed.")
		}
		if read.Thread.ID != session || read.Thread.Originator != originator || read.Thread.Parent != nil {
			return refuse(brainwire.Skipped, "That is not a session CYFR started in OpenAI Codex, so it stays.")
		}
		refused, err = c.ask("thread/delete", map[string]any{"threadId": session}, &struct{}{})
		switch {
		case err != nil:
			return refuse(brainwire.Uncertain, "OpenAI Codex did not confirm the removal of the session's thread: "+err.Error()+".")
		case refused != nil && refused.Code == invalidRequest:
			return refuse("", brainwire.Reason("OpenAI Codex did not remove the session's thread", []byte(refused.Message)))
		case refused != nil:
			return refuse(brainwire.Uncertain, brainwire.Reason("OpenAI Codex failed as it removed the session's thread", []byte(refused.Message)))
		}
		return func() error {
			clearHanded(d.home, session)
			return d.c.Emit(brainwire.NewEvent("forgot").Set("id", id).Set("session", session))
		}
	})
}
