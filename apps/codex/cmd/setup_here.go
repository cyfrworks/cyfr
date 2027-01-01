// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
	"fmt"
	"io"
	"net/url"
	"os"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
)

// setupNext is how the first person of the CYFR at head, whose words are
// words, which no one is set up on yet, is set up in a browser with the setup
// link this run holds. Over SSH it is always at its address on this computer,
// with what brings that to the person's own (tunnelled), and at its browser
// address beside it where it has one: that one may not answer yet, as a proxy
// of theirs that is still to serve it. On this computer it is at its browser
// address, or at the one here where it has none. app is how it is done in the
// CYFR app (setupInApp), which comes first; "" where the private link is off.
func setupNext(out io.Writer, head access.Head, words access.Words, app string) string {
	return beforeBrowser(app) + setupInBrowser(out, head, words)
}

// beforeBrowser is app, how something is done in the CYFR app, with what leads
// from it to how a browser does it; "" for no app.
func beforeBrowser(app string) string {
	if app == "" {
		return ""
	}
	return app + "\n\nOr, in a browser:\n"
}

// setupInApp is how the CYFR app, on any computer, is brought to do what the
// setup link this run holds is for, by the private link l, as readyLink
// answered it with err. Whoever has that text gets in from anywhere, so it
// ends by itself, and is said to be a key.
func setupInApp(l link.Link, err error, to string) string {
	if err != nil {
		return fmt.Sprintf("CYFR's private link is not ready yet (%v), so there is no setup link for the CYFR app. `cyfr setup-link` makes one once `cyfr access link show` prints the link.", err)
	}
	l.Role, l.Secret = link.Setup, setupMinted
	return "In the CYFR app, on any computer, paste this under Add a CYFR to " + to + ":\n\n" + l.String() +
		"\n\nIt is a key: whoever uses it first administers this CYFR, from anywhere. It is good for an hour.\nThe app: " + appPage
}

// appPage is where a person gets the CYFR app.
const appPage = "https://github.com/cyfrworks/cyfr#the-cyfr-app"

// setupInBrowser is setupNext in a browser alone.
func setupInBrowser(out io.Writer, head access.Head, words access.Words) string {
	if words.Browser == "" {
		return setupHere(out, words)
	}
	link, _ := setupLink(words.Browser)
	at := hyperlink(out, link)
	if head.Browser == access.BrowserTailnet {
		at += " on your phone or laptop, with Tailscale on,"
	}
	if machine.remote() {
		return openHere(out, words) + "\nOr open " + at + " to do it there, once that address answers.\n" + setupLost
	}
	return "Open " + at + " to set up its first administrator.\n" + setupLost
}

// setupHere is how the first person of a CYFR is set up at its address on
// this computer, words' private one, with the setup link this run holds
// (openHere).
func setupHere(out io.Writer, words access.Words) string {
	return openHere(out, words) + "\n" + setupLost
}

// setupHereAlone is setupHere for a CYFR that started on this computer alone,
// its tailnet not ready to serve it: how the CYFR app does it, which the
// private link leads here all the same (app, as in setupNext), the setup link
// here, which opens, and what makes the one there once it does. Whatever kept it says what to do for
// that itself (startedLocally).
func setupHereAlone(out io.Writer, words access.Words, app string) string {
	return beforeBrowser(app) + setupHere(out, words) + "\nA browser opens it at this address alone. Once your tailnet serves CYFR, `cyfr setup-link` makes one that opens there."
}

// openHere is what opens the setup link this run holds at words' private
// address. Over SSH that address opens nothing where the person sits, so it
// says how it is brought there (tunnelled).
func openHere(out io.Writer, words access.Words) string {
	link, _ := setupLink(words.Private)
	if machine.remote() {
		return tunnelled(words.Private) + "\n" +
			"Then open " + hyperlink(out, link) + " in a browser there to set up its first administrator."
	}
	return "Open " + hyperlink(out, link) + " to set up its first administrator."
}

// setupLost is what a person does who has a setup link no more.
const setupLost = "Should you lose this link, run `cyfr setup-link` to make its setup link."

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
	return address + " answers on this machine alone. On your own computer, run this and leave it open, with the name you reached this machine by:\n" +
		"  ssh " + by + "-L " + port + ":127.0.0.1:" + port + " " + host
}
