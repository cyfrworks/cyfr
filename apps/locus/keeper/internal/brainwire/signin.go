// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import "slices"

// SignInWord, alone after a row's command on a terminal, has the program sign
// its person in there by its own way (Program.SignIn): the
// vector's `sign_in_word`, which CYFR opens a program's sign-in with. The
// driver is gone by then, so nothing of CYFR's reads what the login says or
// is told.
const SignInWord = "cyfr-sign-in"

// loginOf is the row's command for its sign-in, for `command` ending in
// SignInWord; any other command is run as it is given.
func (p *Program) loginOf(command []string) []string {
	last := len(command) - 1
	if last < 1 || command[last] != SignInWord {
		return command
	}
	return slices.Concat(command[:last], p.SignIn)
}
