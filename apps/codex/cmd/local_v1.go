// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"net/http"
	"strings"

	"github.com/cyfr/codex/internal/access"
)

// The setup token of this build's CYFR is in the folder's .env, for good: a
// reading of it, and of whether anyone is set up yet, is asked of setup's work
// as each first hello is made.
const workToken = "token"

const (
	workUse   = "setup-project probe | run DIR | look DIR | token DIR HOLDER | access DIR look|preview|change [WAY]"
	workUsage = "setup-project takes probe, run or look and a folder's whole path, token, that path and who asks, or access, that path, look, preview or change, and the way asked"
)

// workOfItsOwn are the readings this build alone asks setup's work for, each
// of a folder and by who asks.
var workOfItsOwn = map[string]func(ctx context.Context, dir, holder string) (*folderLook, error){workToken: lookForToken}

// keptToken is the setup token .env's values keep.
func keptToken(values map[string]string) string { return strings.TrimSpace(values[setupTokenVar]) }

// setUpLook is what a run of setup answers of the folder beside its end:
// nothing, since its .env has all there is.
func setUpLook(string) *folderLook { return nil }

// keepSetup keeps what a run of setup answered: nothing.
func keepSetup(workMessage) {}

// setupToken is the setup token for a first hello and the one transport
// it may be sent by, or "": what one reading in setup's work offers
// (lookForToken), only where that reading names the CYFR opened. The
// transport connects to that reading's container alone, by its id and
// start, so the token reaches no other.
func (f *localFolder) setupToken(ctx context.Context) (string, http.RoundTripper) {
	ctx, cancel := context.WithTimeout(ctx, localDialWithin)
	defer cancel()
	look, err := f.look(ctx, workToken, f.dir, f.holder)
	if err != nil || look.Token == "" {
		return "", nil
	}
	return look.Token, f.transport(&look.Container)
}

// lookForToken is lookInFolder under the stack's lock, holder its name
// there, with the setup token where that one reading may offer it: that
// same container's log since its start says no one is set up. The log is
// a reason to offer the token and no more. It is a snapshot, and can lag
// an admission that has committed: the CYFR decides again in its own
// transaction. The lock is taken without waiting: held by a command
// changing the stack, or with anything unread, no token is offered and
// the door decides. .env keeps the token after setup, so it is never
// offered for being there.
func lookForToken(ctx context.Context, dir, holder string) (*folderLook, error) {
	e, err := openEngine(dir)
	if err != nil {
		return nil, engineFailure(err)
	}
	unlock, err := e.Lock(holder)
	if err != nil {
		return nil, engineFailure(err)
	}
	defer unlock()
	read, err := readFolder(dir)
	if err != nil {
		return nil, engineFailure(err)
	}
	look := lookedAt(ctx, dir, read)
	if look.Refused != "" || read.token == "" {
		return look, nil
	}
	res, err := e.Docker().Run(ctx, access.Call{
		Args:     []string{"logs", "--since", look.Container.Started, look.Container.ID},
		Deadline: composeRunTimeout,
	})
	if err == nil && res.ExitCode == 0 && setUpIn(res) == setUpNone {
		look.Token = read.token
	}
	return look, nil
}
