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

// standings are the `authMethod`s Claude Code documents for a program that
// has one, each as the wire's account: a claude.ai sign-in, or its token,
// is an account, and a key, a key's helper and another provider's
// credential are keys set up in it.
var standings = map[string]string{
	"claude.ai": brainwire.SignedIn, "oauth_token": brainwire.SignedIn,
	"api_key": brainwire.KeySet, "api_key_helper": brainwire.KeySet, "third_party": brainwire.KeySet,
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

// checkWords send Claude Code one message in a session it does not keep,
// with its own tools and the person's servers off, answered as one JSON
// result.
var checkWords = []string{"-p", "--output-format", "json", "--no-session-persistence", "--tools", "", "--strict-mcp-config", brainwire.CheckMessage}

// check is ready once Claude Code's result is no error and holds text. Its
// `is_error` says so, never its `subtype`, which reads success beside an
// error of its API, nor its exit; an error's words are the result's.
func check(p *brainwire.Probe) error {
	ran, err := p.Run(checkWords...)
	if err != nil {
		return err
	}
	var answer struct {
		Type    string `json:"type"`
		IsError *bool  `json:"is_error"`
		Result  string `json:"result"`
	}
	switch {
	case json.Unmarshal(ran.Out, &answer) != nil || answer.Type != "result" || answer.IsError == nil:
		return fmt.Errorf("it gave no result, and status %d", ran.Status)
	case *answer.IsError && answer.Result != "":
		return errors.New(answer.Result)
	case *answer.IsError || ran.Status != 0:
		return fmt.Errorf("it ended with an error, and status %d", ran.Status)
	case answer.Result == "":
		return errors.New("its answer was empty")
	}
	return nil
}
