// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// acpStates are ACP's `auth/status` states as the wire's accounts.
var acpStates = map[string]string{
	"authenticated": brainwire.SignedIn, "unauthenticated": brainwire.SignedOut, "not_required": brainwire.NotNeeded,
}

// acpAccount asks a program its account in ACP's own way, `auth/status`,
// which only one that advertises it may be asked; one that does not has no
// way to say. What else it can do is a session's to need.
func acpAccount(p *profile, probe *brainwire.Probe) (brainwire.Account, error) {
	o, err := newDriver(p, probe.Command(), probe.Conn()).greet(probe.Stop)
	if err != nil {
		return brainwire.Account{}, err
	}
	defer o.close()
	account := brainwire.Account{Standing: brainwire.Unknown}
	if !offered(o.caps.Auth.Status) {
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

// agyStatusFloor is the first Antigravity with `agy login --status`.
var agyStatusFloor = [3]int{1, 5, 28}

// agyAccount is `agy login --status`'s exit, all it is documented by: "0 if
// signed in, 1 otherwise". Any other, and a death by a signal, is no
// answer. Its words are not read. An earlier version is asked in ACP's way
// (acpAccount).
func agyAccount(p *brainwire.Probe) (brainwire.Account, error) {
	if !p.AtLeast(agyStatusFloor) {
		return acpAccount(antigravity, p)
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

// openCodeAccount is what OpenCode lists of the connections set up in it.
// One of its type `env` is a key, named by its provider; one stored in it
// (`credential`) may be a key or a sign-in, which the list does not say, and
// so says nothing here. `--standalone` keeps it from leaving a server of its
// own running.
func openCodeAccount(p *brainwire.Probe) (brainwire.Account, error) {
	ran, err := p.Run("auth", "list", "--format", "json", "--standalone")
	if err != nil {
		return brainwire.Account{}, err
	}
	var listed []struct {
		Name        string `json:"name"`
		Connections []struct {
			Type string `json:"type"`
		} `json:"connections"`
	}
	if ran.Status != 0 || json.Unmarshal(ran.Out, &listed) != nil || listed == nil {
		return brainwire.Account{}, fmt.Errorf("it gave no list the driver reads, and status %d", ran.Status)
	}
	account := brainwire.Account{Standing: brainwire.Unknown}
	for _, provider := range listed {
		for _, connection := range provider.Connections {
			if connection.Type == "env" {
				account.Standing = brainwire.KeySet
				account.Connections = append(account.Connections, provider.Name)
				break
			}
		}
	}
	return account, nil
}

// grokSignedIn is whether `grok whoami --format json` names an account. Grok
// uses that one before XAI_API_KEY, its authentication page says, and names no
// way to have it do otherwise but signing out.
func grokSignedIn(p *brainwire.Probe) (bool, error) {
	ran, err := p.Run("whoami", "--format", "json")
	if err != nil {
		return false, err
	}
	var said struct {
		SignedIn *bool `json:"isAuthenticated"`
	}
	if ran.Status != 0 || json.Unmarshal(ran.Out, &said) != nil || said.SignedIn == nil {
		return false, fmt.Errorf("it gave no answer the driver reads, and status %d", ran.Status)
	}
	return *said.SignedIn, nil
}

// grokAccount is what `grok whoami --format json` answers of the account
// signed in. It says nothing of a key, which Grok takes from XAI_API_KEY where
// nobody is signed in, or from the person's own settings, so without an
// account and with that key set the key is what stands.
func grokAccount(p *brainwire.Probe) (brainwire.Account, error) {
	signedIn, err := grokSignedIn(p)
	switch {
	case err != nil:
		return brainwire.Account{}, err
	case signedIn:
		return brainwire.Account{Standing: brainwire.SignedIn}, nil
	case os.Getenv("XAI_API_KEY") != "":
		return brainwire.Account{Standing: brainwire.KeySet, Connections: []string{"xAI"}}, nil
	}
	return brainwire.Account{Standing: brainwire.SignedOut}, nil
}
