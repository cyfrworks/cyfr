// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"context"
	"crypto/sha256"
	"net/url"
	"slices"
	"strings"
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

// waitingDevice is what pairing.waiting lists of the device ref names.
func waitingDevice(ref string) map[string]any {
	return map[string]any{"at": 1790000000000, "device": ref, "name": "A laptop"}
}

// What gates letting a device in once the PIN opened the key: the call
// that tells the CYFR.
const approvalIntent = "pairing.settle"

// approveButton is the button that lets a drawn device in.
const approveButton = "Let it in</button>"

// untitledReason is how the system's prompt names a change of vault.create
// to github, whose card is titled by its operation.
const untitledReason = "vault.create github"

// approvalReason is how the system's prompt names letting the device in.
var approvalReason = "let the device A laptop, whose key's code is " + account.ShortCode(waitingRef) + ", in"

// letIn is whether the CYFR was told to let the device in.
func letIn(home *fakeHome) bool { return slices.Contains(home.decided(), waitingRef+" admit") }

// approveLocked is what a locked device says where it is asked to approve.
const approveLocked = "Unlock this device first, then let the device in again from the page that asked."

// approvalOpen is what a plain read says while a device that waits is
// drawn.
const approvalOpen = "<h1>A device asks to be let in</h1>"

// approvalDigest is the digest the page of the device that waits under ref
// carries back.
func approvalDigest(ref string) string {
	raw, _ := account.JCS(normalJSON(waitingDevice(ref)))
	sum := sha256.Sum256(raw)
	return account.B64(sum[:])
}
