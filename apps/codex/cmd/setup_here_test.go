// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strings"
	"testing"
)

// sshLine is what a person who is here over SSH, as overSSH has them, runs on
// their own computer for a CYFR on port 4000.
const sshLine = "  ssh -p 2222 -L 4000:127.0.0.1:4000 ops@203.0.113.7"

// overSSH has the test's commands find the session of the account ops, who
// reached this machine at 203.0.113.7, port 2222.
func overSSH(t *testing.T) {
	t.Helper()
	t.Setenv("USER", "ops")
	t.Setenv("SSH_CONNECTION", "198.51.100.4 50000 203.0.113.7 2222")
}

// tunnelledTo is how a first start over SSH (overSSH) says its setup link of
// token at the address private, which this computer alone answers at.
func tunnelledTo(private, token string) string {
	return "\n" + tunnelled(private) + "\nThen open " + private + "/setup#" + token + " in a browser there to set up its first administrator.\n" + lostLink
}

// hereAlone is what follows a setup link of a CYFR that started on this
// computer alone.
const hereAlone = "It opens in a browser only at this address. Once your tailnet serves CYFR, `cyfr setup-link` makes one that opens there.\n"

// besides is how a first start over SSH (overSSH) says its setup link of token
// at both of its addresses: the browser's, at, first, with what it opens on, and
// private for as long as that one does not answer.
func besides(private, at, token, on string) string {
	return atFirst(at, token, on) + strings.TrimPrefix(tunnelledTo(private, token), "\n")
}

// hereAnd is besides at this computer's own terminal.
func hereAnd(private, at, token, on string) string {
	return atFirst(at, token, on) + strings.TrimPrefix(setHere(private, token), "\n")
}

// atFirst is how a setup link of token is said at the browser's address, at, with what
// leads from it to the one on this computer.
func atFirst(at, token, on string) string {
	return "\nOpen " + at + "/setup#" + token + on + " to set up its first administrator.\n\nUntil your CYFR opens there, use this instead:\n"
}

// The command that brings an address of this machine to the person's own
// computer names its port at both ends and this machine as SSH reached it: its
// port where that is not SSH's own, and a place to fill in where the session
// does not say.
func TestAnAddressIsBroughtOverSSH(t *testing.T) {
	const said = "The link below opens only on the machine CYFR runs on. On your own computer, run this with the name you reached that machine by, and leave it open:\n"
	for name, c := range map[string]struct{ address, connection, user, want string }{
		"SSH's own port":     {"http://localhost:4123", "198.51.100.4 50000 203.0.113.7 22", "ops", "  ssh -L 4123:127.0.0.1:4123 ops@203.0.113.7"},
		"another":            {"http://localhost:4000", "198.51.100.4 50000 203.0.113.7 2222", "ops", sshLine},
		"an IPv6 address":    {"http://localhost:4000", "2001:db8::4 50000 2001:db8::7 22", "ops", "  ssh -L 4000:127.0.0.1:4000 ops@2001:db8::7"},
		"a session unsaid":   {"http://localhost:4000", "", "ops", "  ssh -L 4000:127.0.0.1:4000 ops@<this machine>"},
		"an account unsaid":  {"http://localhost:4000", "198.51.100.4 50000 203.0.113.7 22", "", "  ssh -L 4000:127.0.0.1:4000 203.0.113.7"},
		"an address no port": {"http://localhost", "198.51.100.4 50000 203.0.113.7 22", "ops", "  ssh -L 80:127.0.0.1:80 ops@203.0.113.7"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Setenv("USER", c.user)
			t.Setenv("SSH_CONNECTION", c.connection)
			if got := tunnelled(c.address); got != said+c.want {
				t.Errorf("it says\n%s\nwant\n%s", got, said+c.want)
			}
		})
	}
}
