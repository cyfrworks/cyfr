// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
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
	"github.com/cyfr/codex/internal/confirmation"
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

	// One card is read by the reference its record carries. Where the
	// catalog declares that read, it is held to what the shell sends and
	// reads.
	if one, declared := system.Operations["system.card"]; declared {
		if _, ok := one.Answers["card"]; !ok || !slices.Equal(one.Args.Required, []string{"reference"}) {
			t.Errorf("system.card takes %v and answers %v", one.Args.Required, slices.Collect(maps.Keys(one.Answers)))
		}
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

// A confirmation is read as one card, by the reference its record carries,
// and settled as that card was drawn: by the card's own id, which is not
// the reference and which no page is told, at its revision, with the
// verdict sign and the device's answer to the request the card carried,
// which is its key's signature over that request's digest, the record and
// the title it carries included.
func TestCard_IsReadByItsReferenceAndSettledByItsOwnID(t *testing.T) {
	home, b, p := confirmable(t)
	home.says(confirmRef, map[string]any{"revision": 3})
	var read, settled map[string]any
	home.mu.Lock()
	request := home.signing(confirmRef)
	home.answering = func(op string, args map[string]any) {
		switch op {
		case "system.card":
			read = args
		case "system.settle":
			settled = args
		}
	}
	home.mu.Unlock()
	if confirmRef == confirmCard || request["record"].(map[string]any)["id"] != confirmRef {
		t.Fatalf("the record is named %v, its card %s", request["record"].(map[string]any)["id"], confirmCard)
	}
	page := body(b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil))
	if !strings.Contains(page, "Add the credential github?") || !strings.Contains(page, "CYFR keeps the credential for this athanor.") ||
		strings.Contains(page, confirmCard) {
		t.Fatalf("the card was not drawn from its record, or its page holds its id:\n%s", page)
	}
	if len(read) != 1 || read["reference"] != confirmRef {
		t.Fatalf("the card was read with %v", read)
	}
	if page := body(b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "decision": {"confirm"}, "secret": {p}})); !strings.Contains(page, "Confirmed") {
		t.Fatalf("the card was not settled:\n%s", page)
	}
	if settled["card"] != confirmCard || settled["verdict"] != "sign" || settled["revision"] != json.Number("3") || len(settled) != 4 {
		t.Fatalf("the card was settled with %v", settled)
	}
	answer, err := account.ParseFragment(stringOf(settled, "signed"))
	if err != nil || len(answer) != 3 {
		t.Fatalf("what was signed is no answer: %v (%v)", answer, err)
	}
	asked, err := account.ReadRequest(normalJSON(request))
	if err != nil {
		t.Fatal(err)
	}
	rec, err := holder.Load(b.record)
	if err != nil {
		t.Fatal(err)
	}
	digest, _ := asked.Digest()
	sig, _ := unb64(stringOf(answer, "sig"))
	if answer["challenge"] != request["challenge"] || answer["kid"] != account.Kid(rec.PublicKey) ||
		!ed25519.Verify(ed25519.PublicKey(rec.PublicKey), digest, sig) {
		t.Fatalf("the answer %v does not sign the card's request", answer)
	}
}

// resigned is the request of the pending record ref with its record
// changed, its subject the changed record's own digest.
func resigned(t *testing.T, home *fakeHome, ref string, change func(record map[string]any)) map[string]any {
	t.Helper()
	home.mu.Lock()
	request := home.signing(ref)
	home.mu.Unlock()
	record := maps.Clone(request["record"].(map[string]any))
	change(record)
	raw, err := account.JCS(normalJSON(record))
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(raw)
	request["record"], request["subject"] = record, "sha256:"+hex.EncodeToString(sum[:])
	return request
}

// Only an open confirmation this device may sign is drawn, and only from a
// card that has an id of its own and a request that is this CYFR's, for a
// confirmation, and carries the record its subject digests, named by the
// very reference asked for: any other is said to be gone or unreadable,
// and nothing of it is shown or signed.
func TestCard_OnlyAnOpenConfirmationThisDeviceMaySignIsDrawn(t *testing.T) {
	const gone = "That change was made or ended already, so there is nothing to confirm."
	altered := func(change func(map[string]any)) func(*testing.T, *fakeHome) map[string]any {
		return func(t *testing.T, home *fakeHome) map[string]any {
			home.mu.Lock()
			request := home.signing(confirmRef)
			home.mu.Unlock()
			change(request)
			return map[string]any{"signing": fragmentOf(t, request)}
		}
	}
	another := func(change func(map[string]any)) func(*testing.T, *fakeHome) map[string]any {
		return func(t *testing.T, home *fakeHome) map[string]any {
			return map[string]any{"signing": fragmentOf(t, resigned(t, home, confirmRef, change))}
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
		{"a card named by its reference", unreadableConfirmation, plain(map[string]any{"card": confirmRef})},
		{"a card with no id", unreadableConfirmation, plain(map[string]any{"card": ""})},
		{"a card with no revision", unreadableConfirmation, plain(map[string]any{"revision": nil})},
		{"a card of a revision below none", unreadableConfirmation, plain(map[string]any{"revision": -1})},
		{"a card of the last revision, which none follows", unreadableConfirmation, plain(map[string]any{"revision": 1<<53 - 1})},
		{"a card of a revision past the last", unreadableConfirmation, plain(map[string]any{"revision": 1 << 53})},
		{"a card of a revision that is no integer", unreadableConfirmation, plain(map[string]any{"revision": 1.5})},
		{"another card than the reference is of", unreadableConfirmation, plain(map[string]any{"card": otherCard})},
		{"a card whose id is under a member in capitals", unreadableConfirmation, plain(map[string]any{"card": nil, "Card": confirmCard})},
		{"a card with a member the catalog has none of", unreadableConfirmation, plain(map[string]any{"note": "sign this"})},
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
			record := maps.Clone(r["record"].(map[string]any))
			record["action"] = "another_act"
			r["record"] = record
		})},
		{"a request that carries no record", unreadableConfirmation, altered(func(r map[string]any) {
			delete(r, "record")
			delete(r, "title")
		})},
		{"a record named by another reference", unreadableConfirmation, another(func(record map[string]any) {
			record["id"] = otherRef
		})},
		{"a record of another home", unreadableConfirmation, another(func(record map[string]any) {
			preview := maps.Clone(record["preview"].(map[string]any))
			preview["home"] = "https://mallory.example"
			record["home"], record["rp_id"], record["preview"] = "https://mallory.example", "mallory.example", preview
		})},
		{"a record no person may be shown", unreadableConfirmation, another(func(record map[string]any) {
			preview := maps.Clone(record["preview"].(map[string]any))
			preview["resource"] = "github\u202e"
			record["preview"] = preview
		})},
	} {
		t.Run(c.name, func(t *testing.T) {
			home, b, p := confirmable(t)
			home.says(confirmRef, c.says(t, home))
			page := body(b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil))
			if !strings.Contains(page, c.said) || strings.Contains(page, "github") || strings.Contains(page, "mallory") {
				t.Fatalf("the page:\n%s", page)
			}
			b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "decision": {"confirm"}, "secret": {p}})
			if home.heard("system.settle") {
				t.Fatal("the card was settled")
			}
		})
	}
	// A card whose id no CYFR mints is not drawn, though the reference is
	// that id's own.
	for name, id := range map[string]string{
		"an id of another version": "card_01a09fee-045b-470b-b745-a62792bb8798",
		"an id of another variant": "card_01a09fee-045b-770b-c745-a62792bb8798",
		"an id in capitals":        "card_01A09FEE-045B-770B-B745-A62792BB8798",
	} {
		t.Run(name, func(t *testing.T) {
			home, b, _ := confirmable(t)
			ref := confirmation.Ref(id)
			home.mu.Lock()
			home.pending[ref] = home.pending[confirmRef]
			home.cardSays = map[string]map[string]any{ref: {"card": id}}
			home.mu.Unlock()
			if page := body(b.do(http.MethodGet, "/confirm?ref="+ref, "", nil)); !strings.Contains(page, unreadableConfirmation) || strings.Contains(page, "github") {
				t.Fatalf("the page:\n%s", page)
			}
		})
	}
	// The last revision a settlement can follow is drawn.
	t.Run("the last revision but one", func(t *testing.T) {
		home, b, _ := confirmable(t)
		home.says(confirmRef, map[string]any{"revision": 1<<53 - 2})
		if page := body(b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)); !strings.Contains(page, "Add the credential github?") {
			t.Fatalf("the page:\n%s", page)
		}
	})
	t.Run("a card the CYFR does not hold", func(t *testing.T) {
		_, b, _ := confirmable(t)
		if page := body(b.do(http.MethodGet, "/confirm?ref="+otherRef, "", nil)); !strings.Contains(page, gone) {
			t.Fatalf("the page:\n%s", page)
		}
	})
	// A card's own id, and anything else that is no reference, is asked of
	// nobody.
	for _, ref := range []string{confirmCard, "cnr_1", ""} {
		home, b, _ := confirmable(t)
		if page := body(b.do(http.MethodGet, "/confirm?ref="+ref, "", nil)); !strings.Contains(page, gone) || home.heard("system.card") {
			t.Fatalf("%q was asked of the CYFR, or not said to be gone:\n%s", ref, page)
		}
	}
}

// A card that is another question than the one drawn, by its id, its
// revision or the request it carries, is not signed, and nothing is sent
// for it.
func TestCard_AnotherQuestionThanTheOneDrawnIsNotSigned(t *testing.T) {
	for name, change := range map[string]func(*fakeHome){
		"another revision": func(h *fakeHome) { h.cardSays = map[string]map[string]any{confirmRef: {"revision": 1}} },
		"another record":   func(h *fakeHome) { h.pending[confirmRef]["preview"] = map[string]any{"resource": "gitlab"} },
	} {
		t.Run(name, func(t *testing.T) {
			home, b, p := confirmable(t)
			b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)
			home.mu.Lock()
			change(home)
			home.mu.Unlock()
			page := body(b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "decision": {"confirm"}, "secret": {p}}))
			if !strings.Contains(page, "The change CYFR holds is not the one shown, so nothing was signed.") || home.heard("system.settle") {
				t.Fatalf("another question was signed, or not said:\n%s", page)
			}
		})
	}
}

// shownIn is what the form of a drawn confirmation's page carries back.
func shownIn(t *testing.T, page string) string {
	t.Helper()
	_, after, found := strings.Cut(page, `<input type="hidden" name="card" value="`)
	shown, _, closed := strings.Cut(after, `"`)
	if !found || !closed || shown == "" {
		t.Fatalf("the page's form carries nothing of the card it shows:\n%s", page)
	}
	return shown
}

// A window answers only for the card it showed. One drawn at a revision,
// left open while the CYFR's card became another and a newer window drew
// that one, signs nothing and settles nothing with the form it holds, and
// neither does a form that carries nothing of a card; the window that
// shows the card as it is now confirms it.
func TestCard_AStaleWindowSettlesNothing(t *testing.T) {
	const stale = "That change is not the one this window showed any more, so nothing was signed."
	for name, change := range map[string]func(*fakeHome){
		"another revision": func(h *fakeHome) { h.cardSays = map[string]map[string]any{confirmRef: {"revision": 1}} },
		"another record":   func(h *fakeHome) { h.pending[confirmRef]["preview"] = map[string]any{"resource": "gitlab"} },
	} {
		t.Run(name, func(t *testing.T) {
			home, b, p := confirmable(t)
			old := shownIn(t, body(b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)))
			home.mu.Lock()
			change(home)
			home.mu.Unlock()
			now := shownIn(t, body(b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)))
			if now == old {
				t.Fatal("the page of another card carries back what the first did")
			}
			for held, form := range map[string]url.Values{
				"the first window's": {"ref": {confirmRef}, "card": {old}, "decision": {"confirm"}, "secret": {p}},
				"one of no card":     {"ref": {confirmRef}, "card": {""}, "decision": {"confirm"}, "secret": {p}},
			} {
				page := body(b.post("/confirm/decide", form))
				if !strings.Contains(page, stale) || home.heard("system.settle") || len(home.confirmed) != 0 {
					t.Fatalf("the form %s settled the card, or was not said to be stale:\n%s", held, page)
				}
			}
			page := body(b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "card": {now}, "decision": {"confirm"}, "secret": {p}}))
			if !strings.Contains(page, "Confirmed") || len(home.confirmed) != 1 {
				t.Fatalf("the window that shows the card as it is did not confirm it:\n%s", page)
			}
		})
	}
}

// unknownConfirmation is what the box says of a card it does not know to be
// settled.
const unknownConfirmation = "so it does not know whether the change was confirmed. Look at the page that asked."

// A card is confirmed once the CYFR answers that very card settled, at the
// revision after the one drawn and with the verdict sign. An answer that
// is any other, one that does not arrive, and a refusal by which the CYFR
// says it does not know or failed part way, are said as not knowing
// whether the change was confirmed, which the CYFR may have recorded; only
// its plain refusal is said as not taken.
func TestCard_AnAnswerThatIsNoSettlementIsNotSaidAsConfirmedOrAsRefused(t *testing.T) {
	settled := func(card string, revision any, verdict string) map[string]any {
		return map[string]any{"settled": map[string]any{"card": card, "revision": revision, "verdict": verdict}}
	}
	for name, answer := range map[string]map[string]any{
		"an empty answer":                  {},
		"an empty settlement":              {"settled": map[string]any{}},
		"another card's settlement":        settled(otherCard, 1, "sign"),
		"the reference for the card":       settled(confirmRef, 1, "sign"),
		"the revision drawn":               settled(confirmCard, 0, "sign"),
		"a revision two on":                settled(confirmCard, 2, "sign"),
		"no revision":                      {"settled": map[string]any{"card": confirmCard, "verdict": "sign"}},
		"a denial":                         settled(confirmCard, 1, "deny"),
		"a cancellation":                   settled(confirmCard, 1, "cancel"),
		"a settlement under no name":       {"card": confirmCard, "revision": 1, "verdict": "sign"},
		"a settlement beside another":      {"settled": map[string]any{"card": confirmCard, "revision": 1, "verdict": "sign"}, "refused": map[string]any{}},
		"the CYFR not knowing":             refuses("uncertain", "It may have been done."),
		"an answer it could not read":      {"class": "internal", "reason": "answer_unreadable", "message": "Something went wrong.", "stage": "handler"},
		"a call it stopped part way":       refuses("cancelled", "Stopped."),
		"a call that took too long":        refuses("timeout", "It took too long."),
		"a member in capitals":             {"settled": map[string]any{"Card": confirmCard, "revision": 1, "verdict": "sign"}},
		"a verdict in capitals":            {"settled": map[string]any{"card": confirmCard, "revision": 1, "VERDICT": "sign", "verdict": nil}},
		"a member the catalog has none of": {"settled": map[string]any{"card": confirmCard, "revision": 1, "verdict": "sign", "note": "done"}},
		"a revision that is text":          settled(confirmCard, "1", "sign"),
		"a settlement that is no object":   {"settled": "sign"},
	} {
		t.Run(name, func(t *testing.T) {
			home, b, p := confirmable(t)
			b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)
			home.mu.Lock()
			home.settledAs = answer
			home.mu.Unlock()
			page := body(b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "decision": {"confirm"}, "secret": {p}}))
			if !strings.Contains(page, unknownConfirmation) || strings.Contains(page, "Confirmed") || strings.Contains(page, "did not take") {
				t.Fatalf("an answer that is no settlement is said as:\n%s", page)
			}
		})
	}
	// A refusal that names no class this device reads says nothing of
	// whether the card was settled.
	for name, refusal := range unreadRefusals() {
		t.Run(name, func(t *testing.T) {
			home, b, p := confirmable(t)
			b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)
			home.mu.Lock()
			home.settleRefused = refusal
			home.mu.Unlock()
			page := body(b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "decision": {"confirm"}, "secret": {p}}))
			if !strings.Contains(page, unknownConfirmation) || strings.Contains(page, "Confirmed") || strings.Contains(page, "did not take") {
				t.Fatalf("%s is said as:\n%s", name, page)
			}
		})
	}
	t.Run("an answer that is lost", func(t *testing.T) {
		home, b, p := confirmable(t)
		b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)
		shown := shownOf(b, confirmRef)
		ctx, lose := context.WithCancel(t.Context())
		home.mu.Lock()
		home.answering = func(op string, _ map[string]any) {
			if op == "system.settle" {
				lose()
			}
		}
		home.mu.Unlock()
		confirmed := b.shell.Decide(ctx, confirmRef, shown, true, []byte(p))
		if confirmed || len(home.confirmed) != 1 {
			t.Fatalf("confirmed %v, and the CYFR settled %d", confirmed, len(home.confirmed))
		}
		if page := b.page(); !strings.Contains(page, unknownConfirmation) || strings.Contains(page, "did not take") {
			t.Fatalf("a lost answer is said as:\n%s", page)
		}
	})
	t.Run("a refusal", func(t *testing.T) {
		home, b, p := confirmable(t)
		b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)
		home.mu.Lock()
		home.settledAs = refuses("conflict", "That card was answered already.")
		home.mu.Unlock()
		page := body(b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "decision": {"confirm"}, "secret": {p}}))
		if !strings.Contains(page, "CYFR did not take the confirmation: That card was answered already.") || strings.Contains(page, unknownConfirmation) {
			t.Fatalf("a refusal is said as:\n%s", page)
		}
	})
}

// The card of a change a tincture's app asked for says so.
func TestCard_ATincturesAppIsNamedAsTheAsker(t *testing.T) {
	home, b, _ := confirmable(t)
	home.says(confirmRef, map[string]any{"app": "t:local.kanban:1.4.1"})
	if page := body(b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)); !strings.Contains(page, "<dt>Asked by</dt><dd>the tincture t:local.kanban:1.4.1</dd>") {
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
		`{"ticketed":{"expires_at":1,"session_id":"ses_1","Ticket":"T"}}`,
		`{"ticketed":{"expires_at":1,"SESSION_ID":"ses_1","session_id":null,"ticket":"T"}}`,
		`{"ticketed":{"expires_at":1,"session_id":"ses_1","ticket":"T","cookie":"c"}}`,
		`{"ticketed":"T"}`,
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
		{"cancelled", "No device was let in. It still waits: you can refuse it in CYFR, under Devices.", "cancel", func(*fakeHome) {}},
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
	// The name is the device's own word: one that reorders what is read
	// after it, holds a control character or is longer than a name is not
	// offered, whatever it says.
	for name, called := range map[string]string{
		"a name that reorders what follows": "A laptop\u202e",
		"a name with an isolate":            "\u2066A laptop",
		"a name of two lines":               "A laptop\nCode: 0000000000000000",
		"a name past its bound":             strings.Repeat("a", 65),
		"no name":                           "",
	} {
		t.Run(name, func(t *testing.T) {
			home, b, _ := deviceAsked(t)
			home.mu.Lock()
			home.waiting[waitingRef]["name"] = called
			home.mu.Unlock()
			if page := body(b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)); strings.Contains(page, "<h1>Let ") ||
				!strings.Contains(page, "CYFR no longer holds that request, so no device was let in.") {
				t.Fatalf("a device that calls itself %q was offered:\n%s", called, page)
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

// An admission whose answer does not arrive, or is none this device reads,
// is said as not knowing whether the device was let in, which the CYFR may
// have recorded; only the CYFR's own refusal is said as not let in.
func TestDevice_AnAnswerThatIsNoAdmissionIsNotSaidToLetNothingIn(t *testing.T) {
	const unknown = "so it does not know whether the device was let in. Look at your devices in CYFR."
	digest := approvalDigest(waitingRef, account.Key{})
	t.Run("an answer that is lost", func(t *testing.T) {
		home, b, p := deviceAsked(t)
		b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)
		ctx, lose := context.WithCancel(t.Context())
		home.mu.Lock()
		home.answering = func(op string, _ map[string]any) {
			if op == "pairing.settle" {
				lose()
			}
		}
		home.mu.Unlock()
		settled := b.shell.DecidePasskey(ctx, waitingRef, digest, true, []byte(p))
		if got := home.decided(); settled || !slices.Equal(got, []string{waitingRef + " admit"}) {
			t.Fatalf("settled %v, and CYFR heard %v", settled, got)
		}
		if page := b.page(); !strings.Contains(page, unknown) || strings.Contains(page, "was not let in") {
			t.Fatalf("a lost answer is said as:\n%s", page)
		}
	})
	for name, answer := range map[string]map[string]any{
		"an answer that refuses":           {"refused": map[string]any{"device": waitingRef}},
		"an admission of another":          {"admitted": map[string]any{"device": "sha256:" + strings.Repeat("0", 64)}},
		"an admission that names none":     {"admitted": map[string]any{}},
		"an answer of two":                 {"admitted": map[string]any{"device": waitingRef}, "refused": map[string]any{"device": waitingRef}},
		"an answer under no name":          {"device": waitingRef},
		"the CYFR not knowing":             refuses("uncertain", "It may have been done."),
		"an answer it could not read":      {"class": "internal", "reason": "answer_unreadable", "message": "Something went wrong.", "stage": "handler"},
		"a member in capitals":             {"admitted": map[string]any{"DEVICE": waitingRef}},
		"a device in capitals beside none": {"admitted": map[string]any{"Device": waitingRef, "device": nil}},
		"a member the catalog has none of": {"admitted": map[string]any{"device": waitingRef, "at": 1}},
		"an admission that is no object":   {"admitted": waitingRef},
	} {
		t.Run(name, func(t *testing.T) {
			home, b, p := deviceAsked(t)
			b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)
			home.mu.Lock()
			home.admitted = answer
			home.mu.Unlock()
			done := body(b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {digest}, "decision": {"approve"}, "secret": {p}}))
			if page := b.page(); !strings.Contains(page, unknown) || strings.Contains(done, "<h1>Done</h1>") || strings.Contains(page, "Let in.") {
				t.Fatalf("an answer that is no admission is said as:\n%s", page)
			}
		})
	}
	// A refusal that names no class this device reads says nothing of
	// whether the device was let in.
	for name, refusal := range unreadRefusals() {
		t.Run(name, func(t *testing.T) {
			home, b, p := deviceAsked(t)
			b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)
			home.mu.Lock()
			home.admitRefused = refusal
			home.mu.Unlock()
			b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {digest}, "decision": {"approve"}, "secret": {p}})
			if page := b.page(); !strings.Contains(page, unknown) || strings.Contains(page, "was not let in") || strings.Contains(page, "Let in.") {
				t.Fatalf("%s is said as:\n%s", name, page)
			}
		})
	}
	t.Run("a refusal", func(t *testing.T) {
		home, b, p := deviceAsked(t)
		b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)
		home.mu.Lock()
		home.admitted = refuses("forbidden", "You may not let devices in here.")
		home.mu.Unlock()
		b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {digest}, "decision": {"approve"}, "secret": {p}})
		if page := b.page(); !strings.Contains(page, "The device was not let in: You may not let devices in here.") || strings.Contains(page, unknown) {
			t.Fatalf("a refusal is said as:\n%s", page)
		}
	})
}

// unreadRefusals are refusals this device does not read whole, each of
// which says nothing of whether the CYFR did what was asked.
func unreadRefusals() map[string]map[string]any {
	whole := func(change func(map[string]any)) map[string]any {
		refusal := refuses("forbidden", "No.")
		change(refusal)
		return refusal
	}
	set := func(name string, value any) map[string]any {
		return whole(func(m map[string]any) { m[name] = value })
	}
	without := func(name string) map[string]any {
		return whole(func(m map[string]any) { delete(m, name) })
	}
	return map[string]map[string]any{
		"a refusal of no class":                    {},
		"a refusal that names its class alone":     {"class": "forbidden"},
		"a refusal whose class is a number":        set("class", 42),
		"a refusal whose class is empty":           set("class", ""),
		"a refusal whose class is in capitals":     set("class", "Internal"),
		"a refusal of a class there is none of":    set("class", "teapot"),
		"a refusal under a member in capitals":     whole(func(m map[string]any) { delete(m, "class"); m["Class"] = "forbidden" }),
		"a refusal whose message is a number":      set("message", 42),
		"a refusal with no message":                without("message"),
		"a refusal with no reason":                 without("reason"),
		"a refusal whose reason is empty":          set("reason", ""),
		"a refusal with no stage":                  without("stage"),
		"a refusal whose stage is none":            set("stage", nil),
		"a refusal at a stage there is none of":    set("stage", "gate"),
		"a refusal at a stage in capitals":         set("stage", "Handler"),
		"a confirmation asked for by no card's id": whole(func(m map[string]any) { m["class"], m["card"] = "confirmation_required", "x" }),
		"a confirmation asked for by a reference":  whole(func(m map[string]any) { m["class"], m["card"] = "confirmation_required", confirmRef }),
		"a refusal with a member there is none of": set("note", "No."),
		"a refusal with a card it asks nothing by": set("card", confirmCard),
		"a confirmation asked for with no card":    set("class", "confirmation_required"),
	}
}

// A refusal read whole is the CYFR's word that nothing was done only by
// the classes that say so; by the others, and by one that is not read, it
// is left open whether it was.
func TestRefusal_OnlyAClassByWhichNothingIsDoneSaysSo(t *testing.T) {
	refused := func(refusal map[string]any) error {
		raw, _ := json.Marshal(refusal)
		return &IntentError{Raw: raw}
	}
	for _, stage := range refusalStages {
		refusal := refuses("forbidden", "No.")
		refusal["stage"] = stage
		if _, read := refusalClass(refused(refusal)); !read || len(refusalStages) != 12 {
			t.Errorf("a refusal at %s, one of %d stages, is not read", stage, len(refusalStages))
		}
	}
	for _, class := range definiteClasses {
		refusal := refuses(class, "No.")
		if class == "confirmation_required" {
			refusal["card"] = confirmCard
		}
		if named, read := refusalClass(refused(refusal)); !read || named != class || unknownOutcome(refused(refusal)) {
			t.Errorf("%s reads as %q (%v) and leaves the outcome open", class, named, read)
		}
	}
	for _, class := range openClasses {
		if named, read := refusalClass(refused(refuses(class, "No."))); !read || named != class || !unknownOutcome(refused(refuses(class, "No."))) {
			t.Errorf("%s reads as %q (%v) and says nothing was done", class, named, read)
		}
	}
	if len(definiteClasses) != 12 || len(openClasses) != 4 {
		t.Errorf("%d classes say nothing was done and %d leave it open", len(definiteClasses), len(openClasses))
	}
	for name, refusal := range unreadRefusals() {
		if _, read := refusalClass(refused(refusal)); read || !unknownOutcome(refused(refusal)) {
			t.Errorf("%s is read, or says nothing was done", name)
		}
	}
	if unknownOutcome(nil) || !unknownOutcome(context.DeadlineExceeded) {
		t.Error("no failure leaves the outcome open, or an answer that did not arrive closes it")
	}
}

// An object is read as it was written: a member named twice, anything but
// one object, and anything after it make it none.
func TestReadObject_TakesNoMemberTwiceAndNothingAfter(t *testing.T) {
	if members, ok := readObject([]byte(` {"a": {"b":1,"c":2}, "c" : [1, {"d":1}, {"d":1}] } `)); !ok || len(members) != 2 ||
		string(members["a"]) != `{"b":1,"c":2}` || string(members["c"]) != `[1, {"d":1}, {"d":1}]` {
		t.Errorf("an object reads as %s (%v)", members, ok)
	}
	if members, ok := readObject([]byte(`{}`)); !ok || len(members) != 0 {
		t.Errorf("an empty object reads as %v (%v)", members, ok)
	}
	nested := func(depth int) string {
		return strings.Repeat(`{"a":[`, depth) + `1` + strings.Repeat(`]}`, depth)
	}
	if _, ok := readObject([]byte(nested(maxDepth / 2))); !ok {
		t.Error("an object as deep as is read is not read")
	}
	for _, raw := range []string{
		`{"a":{"b":1,"b":2}}`, `{"a":{"b":1,"\u0062":1}}`, `{"a":[{"b":1},{"b":1,"b":1}]}`, `{"a":[[{"c":{"d":1,"d":1}}]]}`,
		`{"a":1,"b":{"a":1,"c":{"a":1,"a":1}}}`, nested(maxDepth/2 + 1), `{"a":[1}`, `{"a":{"b":1]}`,
	} {
		if members, ok := readObject([]byte(raw)); ok {
			t.Errorf("%.60s reads as %v", raw, members)
		}
	}
	for _, raw := range []string{
		`{"a":1,"a":1}`, `{"a":1,"b":2,"a":3}`, `{"a":1,"\u0061":2}`, `{"a":1}{"b":2}`, `{"a":1} 2`, `{"a":1}}`,
		`{"a":1`, `{"a"}`, `{"a":}`, `{a:1}`, `[]`, `"a"`, `null`, `1`, ``, `{"a":1,}`,
	} {
		if members, ok := readObject([]byte(raw)); ok {
			t.Errorf("%s reads as %v", raw, members)
		}
	}
}

// A member named twice makes an answer none and a refusal unread, at
// either depth, whichever of the two a reader that took one would take.
func TestAnswers_AMemberNamedTwiceIsNoAnswer(t *testing.T) {
	var device struct {
		Device string `json:"device"`
	}
	if !answerNamed(json.RawMessage(`{"admitted":{"device":"d"}}`), "admitted", &device) || device.Device != "d" {
		t.Fatal("an admission is not read")
	}
	for _, raw := range []string{
		`{"admitted":{"device":"d","device":"d"}}`,
		`{"admitted":{"device":"e","device":"d"}}`,
		`{"admitted":{"device":"d"},"admitted":{"device":"d"}}`,
		`{"refused":{"device":"d"},"admitted":{"device":"d"}}`,
		`{"admitted":{"device":"d"}} {}`,
	} {
		if answerNamed(json.RawMessage(raw), "admitted", &device) {
			t.Errorf("%s is read as an admission", raw)
		}
	}
	var challenge json.RawMessage
	if answerNamed(json.RawMessage(`{"challenge":{},"challenge":{}}`), "challenge", &challenge) {
		t.Error("a challenge named twice is read")
	}
	// A challenge is handed on as it was written, to be read and signed: one
	// that names a member twice, however it spells it, is handed to nobody.
	if got, err := unlockChallenge(json.RawMessage(`{"challenge":{"purpose":"unlock","nonce":"n"}}`)); err != nil || string(got) != `{"purpose":"unlock","nonce":"n"}` {
		t.Errorf("a challenge reads as %s (%v)", got, err)
	}
	for _, raw := range []string{
		`{"challenge":{"purpose":"lock","purp\u006fse":"unlock"}}`,
		`{"challenge":{"purpose":"unlock","purpose":"unlock"}}`,
		`{"challenge":{"purpose":"unlock","bound":{"home":"a","home":"b"}}}`,
	} {
		if got, err := unlockChallenge(json.RawMessage(raw)); err == nil {
			t.Errorf("%s is handed on as %s", raw, got)
		}
	}
	var waiting struct {
		Devices []map[string]any `json:"devices"`
	}
	if !answerNamed(json.RawMessage(`{"waiting":{"devices":[{"at":1,"device":"d","name":"n"},{"at":1,"device":"e","name":"n"}]}}`), "waiting", &waiting) || len(waiting.Devices) != 2 {
		t.Error("the devices that wait are not read")
	}
	for _, raw := range []string{
		`{"waiting":{"devices":[{"at":1,"device":"d","name":"Mallory","name":"n"}]}}`,
		`{"waiting":{"devices":[{"at":1,"device":"d","name":"n"},{"at":1,"device":"e","device":"d","name":"n"}]}}`,
		`{"waiting":{"devices":[{"at":1,"device":"d","n\u0061me":"n","name":"n"}]}}`,
	} {
		if answerNamed(json.RawMessage(raw), "waiting", &waiting) {
			t.Errorf("%s is read as the devices that wait", raw)
		}
	}
	for _, raw := range []string{
		`{"class":"internal","class":"forbidden","reason":"example","message":"No.","stage":"handler"}`,
		`{"class":"forbidden","class":"internal","reason":"example","message":"No.","stage":"handler"}`,
		`{"class":"forbidden","reason":"example","message":"No.","stage":"handler","stage":"handler"}`,
		`{"class":"forbidden","reason":"example","message":"No.","stage":"handler"} {}`,
	} {
		err := &IntentError{Raw: json.RawMessage(raw)}
		if class, read := refusalClass(err); read || !unknownOutcome(err) {
			t.Errorf("%s is read as %q, or says nothing was done", raw, class)
		}
	}
}

// What a CYFR wrote with a member named twice says nothing of whether it
// settled the card or let the device in, as a refusal and as an answer.
func TestAnswers_AMemberNamedTwiceLeavesTheOutcomeUnknown(t *testing.T) {
	const twice = `{"class":"internal","class":"forbidden","reason":"example","message":"No.","stage":"handler"}`
	settlements := map[string]written{
		"a refusal of two classes":          {refusal: twice},
		"a settlement of two verdicts":      {answer: `{"settled":{"card":"` + confirmCard + `","revision":1,"verdict":"deny","verdict":"sign"}}`},
		"a settlement of two cards":         {answer: `{"settled":{"card":"` + otherCard + `","card":"` + confirmCard + `","revision":1,"verdict":"sign"}}`},
		"a settlement named twice":          {answer: `{"settled":{"card":"` + confirmCard + `","revision":1,"verdict":"sign"},"settled":{"card":"` + confirmCard + `","revision":1,"verdict":"sign"}}`},
		"a settlement with something after": {answer: `[{"settled":{"card":"` + confirmCard + `","revision":1,"verdict":"sign"}}]`},
	}
	for name, sent := range settlements {
		t.Run(name, func(t *testing.T) {
			home, b, p := confirmable(t)
			b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil)
			home.mu.Lock()
			home.settleWritten = &sent
			home.mu.Unlock()
			page := body(b.post("/confirm/decide", url.Values{"ref": {confirmRef}, "decision": {"confirm"}, "secret": {p}}))
			if !strings.Contains(page, unknownConfirmation) || strings.Contains(page, "Confirmed") || strings.Contains(page, "did not take") {
				t.Fatalf("%s is said as:\n%s", name, page)
			}
		})
	}
	const unknown = "so it does not know whether the device was let in. Look at your devices in CYFR."
	digest := approvalDigest(waitingRef, account.Key{})
	admissions := map[string]written{
		"a refusal of two classes": {refusal: twice},
		"an admission of two":      {answer: `{"admitted":{"device":"sha256:` + strings.Repeat("0", 64) + `","device":"` + waitingRef + `"}}`},
		"an admission named twice": {answer: `{"admitted":{"device":"` + waitingRef + `"},"admitted":{"device":"` + waitingRef + `"}}`},
	}
	for name, sent := range admissions {
		t.Run(name, func(t *testing.T) {
			home, b, p := deviceAsked(t)
			b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)
			home.mu.Lock()
			home.admitWritten = &sent
			home.mu.Unlock()
			b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {digest}, "decision": {"approve"}, "secret": {p}})
			if page := b.page(); !strings.Contains(page, unknown) || strings.Contains(page, "was not let in") || strings.Contains(page, "Let in.") {
				t.Fatalf("%s is said as:\n%s", name, page)
			}
		})
	}
}

// A device that waits is offered only from a list no entry of which names
// a member twice: of two names, or two ids, nobody says which is meant.
func TestDevice_AnEntryThatNamesAMemberTwiceIsNotOffered(t *testing.T) {
	for name, entry := range map[string]string{
		"two names":             `{"at":1790000000000,"device":"` + waitingRef + `","name":"Mallory's","name":"A laptop"}`,
		"two ids":               `{"at":1790000000000,"device":"sha256:` + strings.Repeat("0", 64) + `","device":"` + waitingRef + `","name":"A laptop"}`,
		"a name spelled out":    `{"at":1790000000000,"device":"` + waitingRef + `","n\u0061me":"Mallory's","name":"A laptop"}`,
		"another entry's twice": `{"at":1790000000000,"device":"` + waitingRef + `","name":"A laptop"},{"at":1,"at":2,"device":"x","name":"y"}`,
	} {
		t.Run(name, func(t *testing.T) {
			home, b, _ := deviceAsked(t)
			home.mu.Lock()
			home.waitingWritten = &written{answer: `{"waiting":{"devices":[` + entry + `]}}`}
			home.mu.Unlock()
			if page := body(b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)); strings.Contains(page, "<h1>Let ") ||
				!strings.Contains(page, "CYFR no longer holds that request, so no device was let in.") {
				t.Fatalf("a device was offered from a list with %s:\n%s", name, page)
			}
		})
	}
	// The same list with each member once is offered.
	home, b, _ := deviceAsked(t)
	home.mu.Lock()
	home.waitingWritten = &written{answer: `{"waiting":{"devices":[{"at":1790000000000,"device":"` + waitingRef + `","name":"A laptop"}]}}`}
	home.mu.Unlock()
	if page := body(b.do(http.MethodGet, "/passkey?ref="+url.QueryEscape(waitingRef), "", nil)); !strings.Contains(page, "<h1>Let A laptop in?</h1>") {
		t.Fatalf("the device is not offered:\n%s", page)
	}
}
