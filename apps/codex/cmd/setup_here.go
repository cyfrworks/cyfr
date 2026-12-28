// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
	"io"
	"net/url"
	"os"
	"strings"

	"github.com/cyfr/codex/internal/access"
)

// setupHere is how the first person of a CYFR is set up at its address on
// this computer, words' private one, with the setup link this run holds: "" with
// none. Over SSH that address opens nothing where the person sits, so it
// says how it is brought there (tunnelled).
func setupHere(out io.Writer, words access.Words) string {
	values, _ := access.ReadEnvValues(".env")
	link, ok := setupLink(words.Private, values)
	if !ok || words.Private == "" {
		return ""
	}
	said := "Open " + hyperlink(out, link) + " to set up its first person."
	if machine.remote() {
		said = tunnelled(words.Private) + "\n" +
			"Then open " + hyperlink(out, link) + " in a browser there to set up its first person."
	}
	return said + "\n" + setupLost
}

// setupLost is what a person does who has a setup link no more.
const setupLost = "Should you lose this link, run `" + setupLinkAgain + "` " + setupLinkHow + "."

// tunnelled is what a person who reached this machine over SSH runs on their
// own computer so that address, which this machine alone answers at, opens
// there: the same port, brought through SSH. The machine is named by its own
// address in this session, which one behind another's is not reached at from
// outside.
func tunnelled(address string) string {
	port := "80"
	if u, err := url.Parse(address); err == nil {
		port = cmp.Or(u.Port(), port)
	}
	host, by := "<this machine>", ""
	// SSH_CONNECTION is the client's address and port, then this machine's.
	if at := strings.Fields(os.Getenv("SSH_CONNECTION")); len(at) == 4 {
		host = at[2]
		if at[3] != "22" {
			by = "-p " + at[3] + " "
		}
	}
	if user := os.Getenv("USER"); user != "" {
		host = user + "@" + host
	}
	return "This CYFR's address answers on this machine alone. On your own computer, run this and leave it open, with the name you reached this machine by:\n" +
		"  ssh " + by + "-L " + port + ":127.0.0.1:" + port + " " + host
}
