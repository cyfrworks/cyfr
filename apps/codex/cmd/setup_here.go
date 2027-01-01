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

// setupNext is how the first person of the CYFR at head, whose words are words, which
// no one is set up on yet, is set up with the setup link this run holds. First, and
// alone, is the way that was chosen for it: its browser address, or the CYFR app, with
// app, where it has none. The others come after it (setupWays), and what a person does
// who lost the link.
func setupNext(out io.Writer, head access.Head, words access.Words, app appWay) string {
	return setupWays(head, app, setupInBrowser(out, head, words)) + "\n\n" + setupLost
}

// appWay is how the CYFR app is brought to use the setup link this run holds, or why it
// cannot yet (setupInApp): says, "" where the private link is off, and whether it is ready.
type appWay struct {
	says    string
	isReady bool
}

// setupWays is how the setup link this run holds is used, in the CYFR app, app, and in a
// browser, browser: the app first where the CYFR at head has no address for a browser on
// another device, since it is then the way that was chosen, and after the browser
// otherwise, as where the app has no link yet.
func setupWays(head access.Head, app appWay, browser string) string {
	switch {
	case app.says == "":
		return browser
	case !app.isReady:
		return browser + "\n\n" + app.says
	case head.Browser == access.BrowserNone:
		return "In " + app.says + "\n\nOr, in a browser:\n" + browser
	}
	return browser + "\n\nOr in " + app.says
}

// setupInApp is how the CYFR app, on any computer, is brought to do what the
// setup link this run holds is for, by the private link l, as readyLink
// answered it with err. Whoever has that text gets in from anywhere, so it
// ends by itself, and is said to be a key. It ends on what that link goes
// through (relaySaid).
func setupInApp(l link.Link, err error, to string) appWay {
	if err != nil {
		return appWay{says: fmt.Sprintf("CYFR's private link is not ready yet (%v), so there is no setup link for the CYFR app. Once `cyfr access link show` prints the link, `cyfr setup-link` makes one.\n", err) + relaySaid()}
	}
	l.Role, l.Secret = link.Setup, setupMinted
	return appWay{isReady: true, says: "the CYFR app, on any computer, paste this under Add a CYFR to " + to + ":\n\n" + l.String() +
		"\n\nKeep it to yourself: the first person to use it becomes an administrator of this CYFR, from anywhere. It is good for an hour.\nThe app: " + appPage + "\n" + relaySaid()}
}

// relaySaid is what the private link of the CYFR in the working directory goes
// through, Tailscale's relays or one of its operator's own, and what turns the
// link off.
func relaySaid() string {
	through := "Tailscale's relays, which see who connects and from where, but never what"
	values, _ := access.ReadEnvValues(".env")
	if relay, ok := link.ParseRelay(strings.TrimSpace(values[link.RelayVar])); ok {
		through = "your own relay, " + relay.Name()
	}
	return "The private link goes through " + through + ". Turn it off with `cyfr access link off`."
}

// appPage is where a person gets the CYFR app.
const appPage = "https://github.com/cyfrworks/cyfr#the-cyfr-app"

// setupInBrowser is setupNext in a browser alone: at the browser address of the CYFR
// at head, whose words are words, where it has one, and then at its address on this computer
// for as long as that one does not answer, as a proxy of theirs that is still to serve
// it.
func setupInBrowser(out io.Writer, head access.Head, words access.Words) string {
	if words.Browser == "" {
		return openHere(out, words)
	}
	link, _ := setupLink(words.Browser)
	at := hyperlink(out, link)
	if head.Browser == access.BrowserTailnet {
		at += " on your phone or laptop, with Tailscale on,"
	}
	return "Open " + at + toSetUp + "\n\nUntil that address answers, use this instead:\n" + openHere(out, words)
}

// setupHereAlone is setupNext for a CYFR that started on this computer alone, its
// tailnet not ready to serve it: the setup link here, which opens, and what makes the
// one there once it does, then how the CYFR app does it, which the private link leads
// here all the same. Whatever kept it says what to do for that itself (startedLocally).
func setupHereAlone(out io.Writer, head access.Head, words access.Words, app appWay) string {
	return setupWays(head, app, openHere(out, words)+"\nIt opens in a browser only at this address. Once your tailnet serves CYFR, `cyfr setup-link` makes one that opens there.") + "\n\n" + setupLost
}

// toSetUp ends the sentence of a setup link that opens in a browser.
const toSetUp = " to set up its first administrator."

// openHere is what opens the setup link this run holds at words' private
// address. Over SSH that address opens nothing where the person sits, so it
// says how it is brought there (tunnelled).
func openHere(out io.Writer, words access.Words) string {
	link, _ := setupLink(words.Private)
	if machine.remote() {
		return tunnelled(words.Private) + "\n" +
			"Then open " + hyperlink(out, link) + " in a browser there" + toSetUp
	}
	return "Open " + hyperlink(out, link) + toSetUp
}

// setupLost is how long a setup link is good for, in whichever way it was said, and what
// a person does who has it no more.
const setupLost = "The setup link works once, wherever it is opened. If you lose it, run `cyfr setup-link` to make a new one."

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
	return address + " opens only on this machine. On your own computer, run this with the name you reached this machine by, and leave it open:\n" +
		"  ssh " + by + "-L " + port + ":127.0.0.1:" + port + " " + host
}
