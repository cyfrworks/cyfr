// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"

	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// What the keeper says of the VM a session runs in (package attested) goes with
// the answers by which a home finds a session again: an open's, and an owner's in
// a status. The keeper signs it, for this start of the service, the opening of the
// home that asked, and what that drew for the one question, so this role says
// nothing of a VM itself, and nothing that was said before is said again. An
// answer without it says nothing of one: there is none, or a status found it
// asleep.

// attested asks the keeper what it says of the VM that the session id runs in, for
// the home's opening g and its nonce, nil for nothing. With wakes a VM that sleeps
// is woken first.
func (t *table) attested(ctx context.Context, id string, g uint64, nonce string, wakes bool) (*lb.VM, error) {
	reply, err := t.keeper.Ask(ctx, protocol.Request{Type: protocol.TypeAttest, Place: id, Boot: t.boot, Generation: g, Nonce: nonce, Wakes: &wakes})
	if err != nil {
		return nil, err
	}
	said, is := reply.(protocol.Attested)
	if !is || said.VM == nil {
		return nil, nil
	}
	return &lb.VM{Incarnation: said.VM.Incarnation, Checkpoint: said.VM.Checkpoint, ID: said.VM.ID, Signature: said.VM.Signature}, nil
}

// opened answers an open whose session runs, once its VM does: what is sent there
// next finds the programs where the keeper says they are. One whose VM does not
// run, for want of room as it was to wake or since it has ended, is unavailable,
// which ends nothing: asked again it is the same session, or none. One whose
// process has ended meanwhile, with nothing said, is answered as ended: nothing is
// to be given to it, and its reader finds what it wrote and how it ended.
func (t *table) opened(ctx context.Context, s *session, g uint64, nonce string, resumed bool) answer {
	vm, err := t.attested(ctx, s.id, g, nonce, true)
	status := "running"
	switch {
	case ctx.Err() != nil:
		return answer{}
	case vm == nil && t.hasEnded(s):
		status = "ended"
	case err != nil:
		return refuse("unavailable")
	}
	return written(lb.WriteOpen(lb.OpenAnswer{Status: status, Session: s.id, Resumed: resumed, VM: vm}))
}

// hasEnded is whether s's process is gone.
func (t *table) hasEnded(s *session) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return s.stage >= stageEnded
}

// status answers a status whose owners are a's, each with what is said of the VM
// that one of its sessions runs in, by its place in the list: asked of the
// keeper in turn, on a goroutine of its own. Nothing wakes for it.
func (t *table) status(fx *later, held *listener.Held, a lb.StatusAnswer, nonce string, sessions map[int]string) <-chan answer {
	return t.job(fx, held, func(ctx context.Context) answer {
		for i := range a.Owners {
			if id, is := sessions[i]; is {
				a.Owners[i].VM, _ = t.attested(ctx, id, a.Owners[i].G, nonce, false)
			}
		}
		return written(lb.WriteStatus(a))
	})
}
