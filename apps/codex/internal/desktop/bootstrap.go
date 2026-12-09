// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"strings"

	"github.com/cyfr/codex/internal/setup"
)

// The chooser's one page, style and script, the style and the script each
// allowed by its hash alone.
// The script holds no credential: main adds the run token to its
// requests (RunHeader). It takes everything off the address and writes
// answers as text, never markup.
// What main says, the road and the notices, is read from an address that
// names its road, which main's own loads do and no page's can reach
// (desktop/src/policy.js chooserPath refuses every navigation to the
// chooser's addresses, a frame's and a redirect's among them). It is kept in this
// entry of the history, where no page of another origin writes: a reload
// of main's load still shows it, and coming back to the entry by history
// (main refuses a page that move, and is not asked for the engine's own)
// shows the road and no notice.
// On the passkey road the script
// connects the CYFR elsewhere remembered by itself as the app starts,
// leaves a CYFR just connected to main, which opens it at its root, and
// asks main by addresses main alone answers to open the CYFR open again:
// at its sign-in page (the passkey's way on) or, where main says its page
// did not load, at its root (Try again). Main opens either in that CYFR's
// own view, with its kept sign-in, never in the chooser's, so each goes on
// (onward) only once a Connect at it, posted at the press, answers with
// next.
// With a CYFR open it goes on to the device's pages by itself only when
// it has nothing to tell (a notice main put in the address, or one
// cyfr's answer names): with a notice it stays, as it does on the
// passkey road, until the person takes a way on.
//
// The page, its style and its script are files of their own (assets/),
// embedded: the vocabulary check reads them as a person reads them. Each
// file's last newline is the file's, not the page's. The page's one script
// is the QR code reader its Connect reads a picture or the camera with
// (assets/jsqr.js, a third party's, its notice at its head), then the
// chooser's own, so the page fetches nothing to read a code.
var (
	//go:embed assets/chooser.css
	chooserStyle string
	//go:embed assets/jsqr.js
	readerScript string
	//go:embed assets/chooser.js
	chooserScript string
	//go:embed assets/chooser.html
	chooserMarkup string

	bootstrapStyle  = style(chooserStyle)
	bootstrapScript = strings.TrimSuffix(readerScript, "\n") + "\n" + strings.TrimSuffix(chooserScript, "\n")
)

// The console's look (assets/tokens.css), which each page of the app's own
// starts its style with.
//
//go:embed assets/tokens.css
var tokens string

// style is a page's whole style: the console's look, then the page's own.
func style(own string) string {
	return strings.TrimSuffix(tokens, "\n") + "\n" + strings.TrimSuffix(own, "\n")
}

// logo is CYFR's logo (setup.Logo) as the chooser's mark draws it: from the
// page itself, the one image its policy allows. Asked of cyfr beside the
// page's own requests, it could leave the engine a connection opened and
// never sent on, which the shell's close at the app's end waits for
// (runScreenShell).
var logo = "data:image/png;base64," + base64.StdEncoding.EncodeToString(setup.Logo)

var bootstrapPolicy = "default-src 'none'; script-src " + hash(bootstrapScript) + "; style-src " + hash(bootstrapStyle) +
	"; img-src data:; connect-src 'self'; form-action 'none'; frame-ancestors 'none'; base-uri 'none'"

func hash(s string) string {
	sum := sha256.Sum256([]byte(s))
	return "'sha256-" + base64.StdEncoding.EncodeToString(sum[:]) + "'"
}

var bootstrapPage = `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>CYFR</title><style>` + bootstrapStyle + `</style>
` + strings.Replace(strings.TrimSuffix(chooserMarkup, "\n"), `src="{logo}"`, `src="`+logo+`"`, 1) + `<script>` + bootstrapScript + `</script></html>`
