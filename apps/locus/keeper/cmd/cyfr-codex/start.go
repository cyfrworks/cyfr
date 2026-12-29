// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// starting is a start as the holder asked for it.
type starting struct {
	session, system string
	pending         []string
	tools           []brainwire.Tool
	config          brainwire.Config
	policy          threadPolicy
	// roots are the `skills/` folders of the athanor's packs in the space
	// (packRoots), named to Codex before the thread starts or resumes.
	roots []string
}

// opened is a thread Codex opened for a start.
type opened struct {
	session, model, server string
	account                brainwire.Account
	signedIn               bool
	held                   []string
}

// unlistedAccess ends the driver on a start naming an access it does not
// list.
const unlistedAccess = "The crew member's access is not one CYFR runs OpenAI Codex with, so nothing ran."

// start starts Codex's app-server, and in it a new thread or the one the
// start names, with the start's tools, under the policy of its access. An
// access the driver does not list ends the driver.
func (d *driver) start(members map[string]json.RawMessage, str func(string) string) error {
	if d.h != nil || d.aside != nil {
		return brainwire.Fail(2, brainwire.WhyBroken, "a start while the harness runs")
	}
	s := starting{session: str("session"), system: str("system"), roots: packRoots()}
	_ = json.Unmarshal(members["config"], &s.config)
	if raw, ok := members["pending"]; ok {
		_ = json.Unmarshal(raw, &s.pending)
	}
	if raw, ok := members["tools"]; ok {
		_ = json.Unmarshal(raw, &s.tools)
	}
	access, listed := brainwire.Choose(accessChoices, s.config.Access)
	if !listed {
		return brainwire.Fail(2, brainwire.WhyUnfit, unlistedAccess)
	}
	s.policy = access.Native
	if len(s.tools) > 0 {
		sock, err := toolsock.Serve(d.socketName, d.inbox, d)
		if err != nil {
			return brainwire.Fail(1, brainwire.WhyUnrunnable, "CYFR's tool socket: "+err.Error())
		}
		d.sock, d.tools = sock, s.tools
	}
	d.apart(func(stop <-chan struct{}) (func() error, *client) {
		c, err := openClient(d.spawn, stop)
		if err != nil {
			return func() error {
				return startFailed(nil, err, brainwire.WhyRefused, "OpenAI Codex did not start its app-server")
			}, nil
		}
		t, err := d.open(c, s)
		if errors.Is(err, errGone) {
			c.close()
			return func() error {
				d.closeTools()
				return d.c.Emit(brainwire.NewEvent("gone"))
			}, nil
		}
		return func() error {
			d.h = c.p
			if err != nil {
				return err
			}
			return d.started(s, t, c.kept)
		}, c
	})
	return nil
}

// errGone is a session Codex's own answers say is not there.
var errGone = errors.New("the session is gone")

// startFailed ends the driver for a start's step that did not come: `why`
// and `words`, but for an app-server that never ran, ended, did not answer
// in time or asked the person something.
func startFailed(c *client, err error, why brainwire.Why, words string) error {
	switch {
	case errors.Is(err, brainwire.ErrNotStarted):
		// Spawn has said why on the driver's standard error.
		return brainwire.Fail(1, brainwire.WhyUnrunnable, "")
	case errors.Is(err, errAsked):
		why = brainwire.WhyAsked
	case errors.Is(err, brainwire.ErrUnanswered):
		why = brainwire.WhyUnanswered
	case errors.Is(err, errEnded):
		status := 1
		if c != nil {
			status = max(c.p.Status, 1)
		}
		return brainwire.Fail(status, brainwire.WhyEnded, words+": "+err.Error())
	}
	return brainwire.Fail(1, why, words+": "+err.Error())
}

// open is the start's handshake, in order: the sign-in read, the packs'
// skill roots when the space holds any, the names of the person's MCP
// servers when the start has tools, the thread started or resumed, the
// binding of CYFR's server proved, and which pending posts the thread
// holds.
func (d *driver) open(c *client, s starting) (opened, error) {
	var t opened
	raw, refused, err := c.answer(func(id string) []byte { return request(id, "account/read", map[string]any{}) })
	if err != nil {
		return t, startFailed(c, err, brainwire.WhyUnreadable, "OpenAI Codex's account")
	}
	t.account, t.signedIn = accountOf(raw, refused != nil)
	if len(d.c.Keys()) > 0 {
		t.account, t.signedIn = brainwire.Account{Standing: brainwire.KeySet}, true
	}
	if len(s.roots) > 0 {
		_, refused, err := c.answer(func(id string) []byte { return extraRootsLine(id, s.roots) })
		if refused != nil {
			err = errors.New("it refused them")
		}
		if err != nil {
			return t, startFailed(c, err, brainwire.WhyRefused, "the packs' skill folders as extra roots")
		}
	}
	var server map[string]any
	if len(s.tools) > 0 {
		persons, err := personsServers(c)
		if err != nil {
			return t, startFailed(c, err, brainwire.WhyServersUnlisted, "OpenAI Codex did not list its MCP servers, so no name for CYFR's could be chosen beside the person's own")
		}
		t.server = serverFor(persons)
		server = map[string]any{t.server: d.toolServer()}
	}
	var answer struct {
		Model  string `json:"model"`
		Thread struct {
			ID string `json:"id"`
		} `json:"thread"`
	}
	refused, err = c.read(func(id string) []byte {
		if s.session != "" {
			return threadResume(id, s.session, s.system, server, s.config, s.policy, d.c.Keys())
		}
		return threadStart(id, s.system, server, s.config, s.policy, d.c.Keys())
	}, &answer)
	if err != nil {
		return t, startFailed(c, err, brainwire.WhyUnreadable, "OpenAI Codex's thread")
	}
	if refused != nil && s.session == "" {
		return t, brainwire.Fail(1, brainwire.WhyRefused, "OpenAI Codex refused to start the session")
	}
	if refused != nil {
		return t, notResumed(c, s.session, *refused)
	}
	t.session, t.model = answer.Thread.ID, answer.Model
	if !brainwire.IsID(t.session) || s.session != "" && t.session != s.session {
		return t, brainwire.Fail(1, brainwire.WhyUnreadable, "OpenAI Codex started no thread the driver can name")
	}
	if len(s.tools) > 0 {
		if err := bound(c, t.session, t.server, s.tools); err != nil {
			return t, startFailed(c, err, brainwire.WhyUnanswered, "CYFR's tools did not reach OpenAI Codex")
		}
	}
	t.held = []string{}
	if s.session != "" && len(s.pending) > 0 {
		if t.held, err = heldPosts(c, t.session, s.pending); err != nil {
			return t, startFailed(c, err, brainwire.WhyUnreadable, "OpenAI Codex's thread")
		}
	}
	return t, nil
}

// notResumed is what a refused resume says of its session. It is gone when
// Codex refused the request as one it cannot act on and its own complete
// listing lacks the thread: a failure inside Codex may have met the
// thread, and a listing passes over one with no message yet. Anything less
// leaves the session as it is, uncertain.
func notResumed(c *client, session string, refused refusal) error {
	if refused.Code == invalidRequest {
		absent, err := c.absent(session)
		if err != nil {
			return startFailed(c, err, brainwire.WhyUncertain, "OpenAI Codex refused to resume the session")
		}
		if absent {
			return errGone
		}
	}
	return brainwire.Fail(1, brainwire.WhyUncertain, "OpenAI Codex refused to resume the session, and did not say that it is gone")
}

// heldPosts are the posts of `pending` the thread holds, as Codex reads its
// turns back (`thread/turns/list`, each whole: a turn's summary leaves out
// a post steered into it): a user message under the uuid derived from the
// post's id (its `clientUserMessageId`). A post it leaves out is not
// established, never proved absent: Codex records one once its turn takes
// it in, which `accepted` does not wait for.
func heldPosts(c *client, thread string, pending []string) ([]string, error) {
	held := []string{}
	turns, refused, err := c.pages("thread/turns/list", map[string]any{"threadId": thread, "itemsView": "full"})
	if errors.Is(err, errUnreadable) || refused != nil {
		return held, nil
	}
	if err != nil {
		return held, err
	}
	found := map[string]bool{}
	for _, raw := range turns {
		var turn struct {
			Items []struct {
				Type     string `json:"type"`
				ClientID string `json:"clientId"`
			} `json:"items"`
		}
		_ = json.Unmarshal(raw, &turn)
		for _, i := range turn.Items {
			found[i.ClientID] = found[i.ClientID] || i.Type == "userMessage"
		}
	}
	for _, id := range pending {
		if found[brainwire.PostUUID(id)] && len(held) < brainwire.MaxList {
			held = append(held, id)
		}
	}
	return held, nil
}

// started takes the thread the start opened as the session's, says so, and
// reads what Codex wrote meanwhile.
func (d *driver) started(s starting, t opened, kept [][]byte) error {
	d.session, d.model, d.server = t.session, t.model, t.server
	d.config, d.signedIn = s.config, t.signedIn
	d.resumed = s.session != ""
	switch {
	case s.system == "":
	case d.resumed && !wasHanded(d.home, d.session, s.system):
		d.handing = s.system
	// A new thread has them from its start. One started signed out takes no
	// post, and CYFR keeps no session of it.
	case !d.resumed && t.account.Standing != brainwire.SignedOut:
		recordHanded(d.home, d.session, s.system)
	}
	if err := d.c.Emit(brainwire.NewEvent("started").Set("session", d.session).Set("fresh", !d.resumed).Set("held", t.held).
		SetOptional("account", signedOut(t.account.Standing)).SetOptional("version", d.c.Version())); err != nil {
		return err
	}
	for _, line := range kept {
		if err := d.Line(line); err != nil {
			return err
		}
	}
	return nil
}
