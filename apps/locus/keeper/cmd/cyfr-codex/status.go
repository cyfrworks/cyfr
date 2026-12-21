// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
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
	said, _ := accountOf(read)
	return said, nil
}
