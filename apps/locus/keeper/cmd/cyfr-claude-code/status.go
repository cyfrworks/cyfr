// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"fmt"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// standings are the `authMethod`s Claude Code documents for a program that
// has one, each as the wire's account: a claude.ai sign-in, or its token,
// is an account, and a key or a key's helper is a key set up in it. Another
// provider's (`third_party`) says neither: it answers so with a cloud
// chosen and nothing set up for it.
var standings = map[string]string{
	"claude.ai": brainwire.SignedIn, "oauth_token": brainwire.SignedIn,
	"api_key": brainwire.KeySet, "api_key_helper": brainwire.KeySet,
}

// account is what `claude auth status` says, in its JSON and its exit, 0
// signed in and 1 not, which must agree. A method it does not document is
// one the driver cannot place, and an answer that is not its JSON is none.
// Nothing else it says is read.
func account(p *brainwire.Probe) (brainwire.Account, error) {
	ran, err := p.Run("auth", "status")
	if err != nil {
		return brainwire.Account{}, err
	}
	var answer struct {
		LoggedIn *bool  `json:"loggedIn"`
		Method   string `json:"authMethod"`
	}
	if json.Unmarshal(ran.Out, &answer) != nil || answer.LoggedIn == nil || ran.Status > 1 {
		return brainwire.Account{}, fmt.Errorf("it gave no answer the driver reads, and status %d", ran.Status)
	}
	standing := brainwire.Unknown
	switch {
	case ran.Status == 1 && !*answer.LoggedIn && answer.Method == "none":
		standing = brainwire.SignedOut
	case ran.Status == 0 && *answer.LoggedIn && standings[answer.Method] != "":
		standing = standings[answer.Method]
	}
	return brainwire.Account{Standing: standing}, nil
}
