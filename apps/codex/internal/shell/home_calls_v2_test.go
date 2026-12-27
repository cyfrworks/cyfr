// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/json"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
	"gopkg.in/yaml.v3"
)

// says has the card of the pending record ref say what in place of what
// the record makes it.
func (h *fakeHome) says(ref string, what map[string]any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.cardSays == nil {
		h.cardSays = map[string]map[string]any{}
	}
	h.cardSays[ref] = what
}

// fragmentOf is the fragment that carries v.
func fragmentOf(t *testing.T, v any) string {
	t.Helper()
	text, err := account.Fragment(normalJSON(v))
	if err != nil {
		t.Fatal(err)
	}
	return text
}

// Every call the shell makes of a CYFR is the catalog's: its name, the
// arguments it sends and the members of the answer it reads
// (contracts/catalog).
func TestCalls_AreTheCatalogs(t *testing.T) {
	type schema struct {
		Required   []string          `yaml:"required"`
		Properties map[string]schema `yaml:"properties"`
		Enum       []string          `yaml:"enum"`
	}
	type family struct {
		Operations map[string]struct {
			Args    schema            `yaml:"args"`
			Answers map[string]schema `yaml:"answers"`
		} `yaml:"operations"`
		Streams map[string]struct {
			Lane string `yaml:"lane"`
		} `yaml:"streams"`
		Defs map[string]schema `yaml:"$defs"`
	}
	read := func(name string) family {
		raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "contracts", "catalog", name+".yaml"))
		if err != nil {
			t.Fatal(err)
		}
		var f family
		if err := yaml.Unmarshal(raw, &f); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		return f
	}
	has := func(what string, s schema, names ...string) {
		t.Helper()
		for _, name := range names {
			if _, ok := s.Properties[name]; !ok {
				t.Errorf("%s has no %s", what, name)
			}
		}
	}
	session, pairing, system := read("session"), read("pairing"), read("system")

	unlock := session.Operations["session.unlock"]
	has("session.unlock's arguments", unlock.Args, "proof")
	if len(unlock.Args.Required) != 0 || len(unlock.Answers) != 2 {
		t.Errorf("session.unlock takes %v and answers %d ways", unlock.Args.Required, len(unlock.Answers))
	}
	if _, ok := unlock.Answers["challenge"]; !ok {
		t.Error("session.unlock answers no challenge")
	}
	has("session.unlock's ticket", unlock.Answers["ticketed"], "expires_at", "session_id", "ticket")
	lock := session.Operations["session.lock"]
	if _, ok := lock.Answers["locked"]; !ok || !slices.Equal(lock.Args.Required, []string{"proof"}) {
		t.Errorf("session.lock takes %v and answers %v", lock.Args.Required, slices.Collect(maps.Keys(lock.Answers)))
	}

	waiting := pairing.Operations["pairing.waiting"]
	if len(waiting.Args.Properties) != 0 {
		t.Errorf("pairing.waiting takes %v", waiting.Args.Properties)
	}
	has("pairing.waiting's answer", waiting.Answers["waiting"], "devices")
	has("a device that waits", pairing.Defs["Waiting"], "at", "device", "name")
	settle := pairing.Operations["pairing.settle"]
	if !slices.Equal(settle.Args.Required, []string{"device", "verdict"}) || !slices.Contains(settle.Args.Properties["verdict"].Enum, "admit") {
		t.Errorf("pairing.settle takes %v, a verdict of %v", settle.Args.Required, settle.Args.Properties["verdict"].Enum)
	}
	if _, ok := settle.Answers["admitted"]; !ok {
		t.Error("pairing.settle answers no admitted")
	}

	if cards, ok := system.Streams["system.cards"]; !ok || cards.Lane != "system" {
		t.Errorf("system.cards is %+v", cards)
	}
	has("a card", system.Defs["Card"], "card", "revision", "kind", "state", "sentence", "verdicts", "signing", "app")
	if kinds := system.Defs["Card"].Properties["kind"].Enum; !slices.Contains(kinds, "fresh_confirmation") {
		t.Errorf("a card is one of %v", kinds)
	}
	if states := system.Defs["Card"].Properties["state"].Enum; !slices.Contains(states, "open") {
		t.Errorf("a card is %v", states)
	}
	answer := system.Operations["system.settle"]
	has("system.settle's arguments", answer.Args, "signed")
	if !slices.Equal(answer.Args.Required, []string{"card", "revision", "verdict"}) || !slices.Contains(system.Defs["Verdict"].Enum, "sign") {
		t.Errorf("system.settle takes %v, a verdict of %v", answer.Args.Required, system.Defs["Verdict"].Enum)
	}
	if _, ok := answer.Answers["settled"]; !ok {
		t.Error("system.settle answers no settled")
	}
}

// A confirmation is settled as its card was drawn: by the card's id and
// revision, with the verdict sign and the device's answer to the request
// the card carried, which is its key's signature over that request's
// digest, the record and the title it carries included.
func TestCard_IsSettledWithTheDevicesSignatureOverItsRequest(t *testing.T) {
	home, b, p := confirmable(t)
	home.says("cnr_1", map[string]any{"revision": 3})
	var settled map[string]any
	home.mu.Lock()
	request := home.signing("cnr_1")
	home.answering = func(op string, args map[string]any) {
		if op == "system.settle" {
			settled = args
		}
	}
	home.mu.Unlock()
	if page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)); !strings.Contains(page, "Add the credential github?") ||
		!strings.Contains(page, "CYFR keeps the credential for this athanor.") {
		t.Fatalf("the card was not drawn from its record:\n%s", page)
	}
	if page := body(b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {p}})); !strings.Contains(page, "Confirmed") {
		t.Fatalf("the card was not settled:\n%s", page)
	}
	if settled["card"] != "cnr_1" || settled["verdict"] != "sign" || settled["revision"] != json.Number("3") || len(settled) != 4 {
		t.Fatalf("the card was settled with %v", settled)
	}
	answer, err := account.ParseFragment(stringOf(settled, "signed"))
	if err != nil || len(answer) != 3 {
		t.Fatalf("what was signed is no answer: %v (%v)", answer, err)
	}
	read, err := account.ReadRequest(normalJSON(request))
	if err != nil {
		t.Fatal(err)
	}
	rec, err := holder.Load(b.record)
	if err != nil {
		t.Fatal(err)
	}
	digest, _ := read.Digest()
	sig, _ := unb64(stringOf(answer, "sig"))
	if answer["challenge"] != request["challenge"] || answer["kid"] != account.Kid(rec.PublicKey) ||
		!ed25519.Verify(ed25519.PublicKey(rec.PublicKey), digest, sig) {
		t.Fatalf("the answer %v does not sign the card's request", answer)
	}
}

// Only an open confirmation this device may sign is drawn, and only from a
// request that is this CYFR's, for a confirmation, and carries the record
// its subject digests: any other card is said to be gone or unreadable,
// and nothing of it is shown or signed.
func TestCard_OnlyAnOpenConfirmationThisDeviceMaySignIsDrawn(t *testing.T) {
	const gone = "That change was made or ended already, so there is nothing to confirm."
	altered := func(change func(map[string]any)) func(*testing.T, *fakeHome) map[string]any {
		return func(t *testing.T, home *fakeHome) map[string]any {
			home.mu.Lock()
			request := home.signing("cnr_1")
			home.mu.Unlock()
			change(request)
			return map[string]any{"signing": fragmentOf(t, request)}
		}
	}
	plain := func(says map[string]any) func(*testing.T, *fakeHome) map[string]any {
		return func(*testing.T, *fakeHome) map[string]any { return says }
	}
	for _, c := range []struct {
		name, said string
		says       func(*testing.T, *fakeHome) map[string]any
	}{
		{"a card that asks something else", gone, plain(map[string]any{"kind": "line"})},
		{"a card that was settled", gone, plain(map[string]any{"state": "settled"})},
		{"another card", gone, plain(map[string]any{"card": "cnr_2"})},
		{"a card this device may not sign", unreadableConfirmation, plain(map[string]any{"verdicts": []any{"cancel"}})},
		{"a card with nothing to sign", unreadableConfirmation, plain(map[string]any{"signing": ""})},
		{"a request that is no fragment", unreadableConfirmation, plain(map[string]any{"signing": "not*a*fragment"})},
		{"a request to sign in", unreadableConfirmation, altered(func(r map[string]any) {
			r["purpose"] = "sign_in"
			delete(r, "subject")
			delete(r, "record")
			delete(r, "title")
		})},
		{"a request of another CYFR", unreadableConfirmation, altered(func(r map[string]any) {
			r["audience"], r["return"] = "https://mallory.example", "https://mallory.example/login"
		})},
		{"a record that is not the one signed", unreadableConfirmation, altered(func(r map[string]any) {
			r["record"] = map[string]any{"operation": "vault.create", "preview": map[string]any{"resource": "mallory"}}
		})},
		{"a request that carries no record", unreadableConfirmation, altered(func(r map[string]any) {
			delete(r, "record")
			delete(r, "title")
		})},
	} {
		t.Run(c.name, func(t *testing.T) {
			home, b, p := confirmable(t)
			home.says("cnr_1", c.says(t, home))
			page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil))
			if !strings.Contains(page, c.said) || strings.Contains(page, "github") || strings.Contains(page, "mallory") {
				t.Fatalf("the page:\n%s", page)
			}
			b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {p}})
			if home.heard("system.settle") {
				t.Fatal("the card was settled")
			}
		})
	}
}

// A card that is another question than the one drawn, by its revision or
// by the request it carries, is not signed, and nothing is sent for it.
func TestCard_AnotherQuestionThanTheOneDrawnIsNotSigned(t *testing.T) {
	for name, change := range map[string]func(*fakeHome){
		"another revision": func(h *fakeHome) { h.cardSays = map[string]map[string]any{"cnr_1": {"revision": 1}} },
		"another record":   func(h *fakeHome) { h.pending["cnr_1"]["preview"] = map[string]any{"resource": "gitlab"} },
	} {
		t.Run(name, func(t *testing.T) {
			home, b, p := confirmable(t)
			b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)
			home.mu.Lock()
			change(home)
			home.mu.Unlock()
			page := body(b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {p}}))
			if !strings.Contains(page, "The change CYFR holds is not the one shown, so nothing was signed.") || home.heard("system.settle") {
				t.Fatalf("another question was signed, or not said:\n%s", page)
			}
		})
	}
}

// The card of a change a tincture's app asked for says so.
func TestCard_ATincturesAppIsNamedAsTheAsker(t *testing.T) {
	home, b, _ := confirmable(t)
	home.says("cnr_1", map[string]any{"app": "t:local.kanban:1.4.1"})
	if page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)); !strings.Contains(page, "<dt>Asked by</dt><dd>the tincture t:local.kanban:1.4.1</dd>") {
		t.Fatalf("the page names no asker:\n%s", page)
	}
}

// An unlock's answers are read by the names the catalog gives them alone:
// a challenge under challenge, and a ticket for the session reserved under
// ticketed, whole. Anything else is no answer.
func TestUnlock_AnswersAreReadByTheirNames(t *testing.T) {
	if challenge, err := unlockChallenge(json.RawMessage(`{"challenge":{"nonce":"n"}}`)); err != nil || string(challenge) != `{"nonce":"n"}` {
		t.Errorf("a challenge read as %s (%v)", challenge, err)
	}
	for _, raw := range []string{`{"nonce":"n"}`, `{"challenge":{},"ticketed":{}}`, `[]`} {
		if _, err := unlockChallenge(json.RawMessage(raw)); err == nil {
			t.Errorf("%s read as a challenge", raw)
		}
	}
	if ticket, ok := unlockTicket(json.RawMessage(`{"ticketed":{"expires_at":1,"session_id":"ses_1","ticket":"T"}}`), "ses_1"); !ok || ticket != "T" {
		t.Errorf("a ticket read as %q, %v", ticket, ok)
	}
	for _, raw := range []string{
		`{"expires_at":1,"session_id":"ses_1","ticket":"T"}`,
		`{"ticketed":{"session_id":"ses_1","ticket":"T"}}`,
		`{"ticketed":{"expires_at":1,"session_id":"ses_2","ticket":"T"}}`,
		`{"ticketed":{"expires_at":1,"session_id":"ses_1","ticket":""}}`,
		`{"ticketed":{"expires_at":1,"session_id":"ses_1","ticket":"T"},"challenge":{}}`,
	} {
		if _, ok := unlockTicket(json.RawMessage(raw), "ses_1"); ok {
			t.Errorf("%s read as the ticket for ses_1", raw)
		}
	}
}

// deviceAsked sets a box up through to Prism and has a device wait at the
// CYFR to be let in as its person, under the id of its key.
func deviceAsked(t *testing.T) (*fakeHome, *box, string) {
	t.Helper()
	home, b, p, _, _ := passkeyAsked(t)
	return home, b, p
}

// The box lets a device that waits in: its page shows the name the device
// gave and the code of its key, the PIN is asked again, and the CYFR is
// told to admit exactly that device.
func TestDevice_TheBoxLetsTheWaitingDeviceIn(t *testing.T) {
	home, b, p := deviceAsked(t)
	page := body(b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil))
	if !strings.Contains(page, "<h1>Let A laptop in?</h1>") || !strings.Contains(page, `<p class="code">`+account.ShortCode(waitingRef)+`</p>`) ||
		!strings.Contains(page, `name="ref" value="`+waitingRef+`"`) {
		t.Fatalf("the device's page:\n%s", page)
	}
	digest := approvalDigest(waitingRef, account.Key{})
	wrong := body(b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {digest}, "decision": {"approve"}, "secret": {otherPassphrase(t, p)}}))
	if !strings.Contains(wrong, "not this device") || len(home.decided()) != 0 {
		t.Fatalf("a wrong passphrase let the device in, or was not said:\n%s", wrong)
	}
	done := body(b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {digest}, "decision": {"approve"}, "secret": {p}}))
	if got := home.decided(); !slices.Equal(got, []string{waitingRef + " admit"}) || !strings.Contains(done, "<h1>Done</h1>") {
		t.Fatalf("CYFR heard %v:\n%s", got, done)
	}
	if page := b.page(); !strings.Contains(page, "Let in. It signs in as you now.") {
		t.Fatalf("the box does not say the device is let in:\n%s", page)
	}
}

// A device that is not let in is told to nobody: a cancel, a page that
// shows another device than the one that waits now, a device that waits no
// more and one whose id is no key's each leave the CYFR as it was.
func TestDevice_AnUnapprovedRequestLetsNothingIn(t *testing.T) {
	digest := approvalDigest(waitingRef, account.Key{})
	for _, c := range []struct {
		name, said string
		decision   string
		change     func(*fakeHome)
	}{
		{"cancelled", "No device was let in.", "cancel", func(*fakeHome) {}},
		{"another name since it was drawn", "CYFR no longer holds that request, so no device was let in.", "approve", func(h *fakeHome) {
			h.waiting[waitingRef]["name"] = "Mallory's laptop"
		}},
		{"gone since it was drawn", "CYFR no longer holds that request, so no device was let in.", "approve", func(h *fakeHome) {
			delete(h.waiting, waitingRef)
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			home, b, p := deviceAsked(t)
			b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)
			home.mu.Lock()
			c.change(home)
			home.mu.Unlock()
			b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {digest}, "decision": {c.decision}, "secret": {p}})
			if page := b.page(); !strings.Contains(page, c.said) || len(home.decided()) != 0 {
				t.Fatalf("CYFR heard %v, and the box says:\n%s", home.decided(), page)
			}
		})
	}
	t.Run("an id that is no key's", func(t *testing.T) {
		home, b, _ := deviceAsked(t)
		home.mu.Lock()
		home.waiting["pkw_1"] = map[string]any{"at": 1, "device": "pkw_1", "name": "A laptop"}
		home.mu.Unlock()
		if page := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)); strings.Contains(page, "A laptop") ||
			!strings.Contains(page, "CYFR no longer holds that request, so no device was let in.") {
			t.Fatalf("a device named by no key's id was offered:\n%s", page)
		}
	})
}

// What the page of a device that waits carries back binds everything the
// CYFR said of it.
func TestDevice_TheApprovalIsBoundToWhatTheCYFRSaid(t *testing.T) {
	said := waitingPasskey(waitingRef, account.Key{})
	raw, _ := account.JCS(normalJSON(said))
	sum := sha256.Sum256(raw)
	if got := approvalDigest(waitingRef, account.Key{}); got != account.B64(sum[:]) {
		t.Fatalf("the digest is %s", got)
	}
	for field := range said {
		home, b, _ := deviceAsked(t)
		before := body(b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil))
		home.mu.Lock()
		home.waiting[waitingRef][field] = "sha256:" + strings.Repeat("0", 64)
		home.mu.Unlock()
		after := body(b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil))
		digest := `name="key" value="` + approvalDigest(waitingRef, account.Key{}) + `"`
		if !strings.Contains(before, digest) || strings.Contains(after, digest) {
			t.Errorf("a changed %s leaves the page's digest as it was", field)
		}
	}
}
