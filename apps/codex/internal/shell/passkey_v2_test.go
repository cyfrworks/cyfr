// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

import (
	"context"
	"crypto/sha256"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/confirmation"
)

// The cards the tests have the CYFR hold, by their own ids, and the
// references their records are named by, which is all a page is told.
const (
	confirmCard = "card_01a09fee-045b-770b-b745-a62792bb8798"
	otherCard   = "card_01a09fee-045b-770b-b745-a62792bb8799"
)

var (
	confirmRef = confirmation.Ref(confirmCard)
	otherRef   = confirmation.Ref(otherCard)
)

// shownOf is what the page of the confirmation drawn under ref carries
// back beside its ref, "" where none is drawn under it.
func shownOf(b *box, ref string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if v, ok := b.shell.confirmView(ctx, ref); ok && v.Confirm != nil {
		return v.Confirm.Bound()
	}
	return ""
}

// shownForm is a confirmation's form with what its page carries back.
func shownForm(b *box, fields url.Values) url.Values {
	bindShown(b, fields)
	return fields
}

// atHome is text of the vectors as a record of the CYFR home says it: with
// the vectors' home read as this one, whose own every record it raises is.
func atHome(home *fakeHome, text string) string {
	return strings.ReplaceAll(text, "https://cyfr.example", home.srv.URL)
}

// refOf is the reference a vector's entry named given is held under: that
// of a card made of the name.
func refOf(given string) string {
	card := cardNamed(given)
	named.Store(confirmation.Ref(card), card)
	return confirmation.Ref(card)
}

// confirmingLost is what the box says of a confirmation whose answer did
// not arrive before its time, ended with deadline: that it does not know.
func confirmingLost(string) string { return unknownConfirmation }

// bindShown puts in a confirmation's form what its page carries back
// beside its ref, as the form of the page drawn now has it, unless the
// form names it.
func bindShown(b *box, fields url.Values) {
	if !fields.Has("card") {
		fields.Set("card", shownOf(b, fields.Get("ref")))
	}
}

// waitingRef names the device the tests have wait at the CYFR: the id of
// its key.
const waitingRef = "sha256:b2fe501dbcb6a282eb0562ecfc93ab8e4f20a118b0616aeb0836c4d91ba2134a"

// waitingPasskey is what pairing.waiting lists of the device ref names.
func waitingPasskey(ref string, _ account.Key) map[string]any {
	return map[string]any{"at": 1790000000000, "device": ref, "name": "A laptop"}
}

// What gates letting a device in once the PIN opened the key: the call
// that tells the CYFR.
const approvalIntent = "pairing.settle"

var approvalRequest func(*http.Request) bool

// approveButton is the button that lets a drawn device in.
const approveButton = "Let it in</button>"

// untitledReason is how the system's prompt names a change of vault.create
// to github, whose card is titled by its operation.
const untitledReason = "vault.create github"

// approvalReason is how the system's prompt names letting the device in.
func approvalReason(ref string, _ account.Key) string {
	return "let the device A laptop, whose key's code is " + account.ShortCode(ref) + ", in"
}

// approved is whether the CYFR was told to let the device in.
func approved(_ *testing.T, home *fakeHome, _ string, _ account.Key) bool {
	return slices.Contains(home.decided(), waitingRef+" admit")
}

// approveLocked is what a locked device says where it is asked to approve.
const approveLocked = "Unlock this device first, then let the device in again from the page that asked."

// approvalOpen is what a plain read says while a device that waits is
// drawn.
const approvalOpen = "<h1>A device asks to be let in</h1>"

// approvalCode is the code the page of the device that waits under ref
// shows.
func approvalCode(ref string, _ account.Key) string { return account.ShortCode(ref) }

// approvalDigest is the digest the page of the device that waits under ref
// carries back.
func approvalDigest(ref string, key account.Key) string {
	raw, _ := account.JCS(normalJSON(waitingPasskey(ref, key)))
	sum := sha256.Sum256(raw)
	return account.B64(sum[:])
}

// oneStepConfirms is a confirmation asked for in one step, by the address
// the vector gives (query, value): a card says of no change that it is one
// step, so its page is the ordinary one, which shows the change and asks.
func oneStepConfirms(t *testing.T, one struct{ Query, Value, Title string }) {
	var asked []string
	home, app, _ := appAt(t, func(c *Config) {
		c.Prove = func(_ context.Context, reason string) error { asked = append(asked, reason); return nil }
	})
	if _, err := app.shell.Open(t.Context()); err != nil {
		t.Fatal(err)
	}
	home.mu.Lock()
	home.pending[confirmRef] = map[string]any{"operation": "programs.create", "words": map[string]any{"title": "Add the program"},
		"preview": map[string]any{"resource": "antigravity", "athanor": "Household", "known": true}}
	home.mu.Unlock()
	page := at(app, "/confirm?ref="+confirmRef+"&"+one.Query+"="+one.Value)
	if strings.Contains(page, "<title>"+one.Title+"</title>") || strings.Contains(page, `<form id="one"`) ||
		!strings.Contains(page, "<h1>Add the program antigravity?</h1>") || len(asked) != 0 {
		t.Fatalf("a card's page asked for in one step, the prompt asked %q:\n%s", asked, page)
	}
}
