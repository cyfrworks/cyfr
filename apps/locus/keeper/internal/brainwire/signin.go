// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

// SignInWord, alone after a row's command on a terminal, runs the
// program's login there in place of the program (SignIn): the vector's
// `sign_in_word`, which CYFR opens a program's sign-in with.
const SignInWord = "cyfr-sign-in"

// SignIn is a program's own login as its vendor documents it, run on the
// terminal the person follows it on (runOnTerminal): Words follow the
// row's command in SignInWord's place, and Env is set in the terminal's
// environment for the login alone, over a row's own of the same names
// (environ). The driver is gone by then, so nothing
// of CYFR's reads what the login says or is told.
type SignIn struct {
	Words []string
	Env   []string
}

// command is the row's command for its login, for `command` ending in
// SignInWord, and the environment it runs in beside the driver's; any other
// command is run as it is given.
func (s SignIn) command(command []string) ([]string, []string) {
	last := len(command) - 1
	if last < 1 || command[last] != SignInWord || len(s.Words) == 0 {
		return command, nil
	}
	return append(append([]string{}, command[:last]...), s.Words...), s.Env
}
