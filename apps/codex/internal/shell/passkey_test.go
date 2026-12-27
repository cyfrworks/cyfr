// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package shell

import (
	"context"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
)

// confirmRef and otherRef name the confirmations the tests have the CYFR
// hold.
const (
	confirmRef = "cnr_1"
	otherRef   = "cnr_2"
)

// shownOf is what the page of the confirmation drawn under ref carries
// back beside its ref: nothing.
func shownOf(*box, string) string { return "" }

// shownForm is a confirmation's form with what its page carries back.
func shownForm(b *box, fields url.Values) url.Values {
	bindShown(b, fields)
	return fields
}

// atHome is text of the vectors as a record of the CYFR home says it: as
// it is, the record being the vectors' own.
func atHome(_ *fakeHome, text string) string { return text }

// confirmingLost is what the box says of a confirmation whose answer did
// not arrive before its time, ended with deadline.
func confirmingLost(deadline string) string {
	return "CYFR did not take the confirmation: " + deadline
}

// refOf is the reference a vector's entry named given is held under.
func refOf(given string) string { return given }

// bindShown puts in a confirmation's form what its page carries back
// beside its ref: nothing.
func bindShown(*box, url.Values) {}

// waitingRef names the passkey request the tests have the CYFR hold.
const waitingRef = "pkw_1"

// What gates the approval of a passkey once the PIN opened the key: its
// request to the account's directory.
const approvalIntent = ""

var approvalRequest = func(r *http.Request) bool { return !theDial(r) }

// approveButton is the button that approves a drawn passkey request.
const approveButton = "Approve</button>"

// untitledReason is how the system's prompt names a change of vault.create
// to github whose operation declares no words.
const untitledReason = "confirm “vault.create github”"

// approvalReason is how the system's prompt names the approval of key.
func approvalReason(_ string, key account.Key) string {
	return "add the passkey " + account.ShortCode(key.Kid) + " to your account"
}

// approved is whether the account of name lists key.
func approved(t *testing.T, home *fakeHome, name string, key account.Key) bool {
	_, listed := home.accounts.State(t, home.accounts.Holder(name)).Key(key.Kid)
	return listed
}

// approveLocked is what a locked device says where it is asked to approve.
const approveLocked = "Unlock this device first, then approve the passkey again in Settings, under Devices."

// approvalOpen is what a plain read says while a passkey request is drawn.
const approvalOpen = "<h1>A passkey request is open</h1>"

// approvalCode is the code the page of the passkey request for key shows.
func approvalCode(_ string, key account.Key) string { return account.ShortCode(key.Kid) }

// approvalDigest is the digest the page of the passkey request for key
// carries back.
func approvalDigest(_ string, key account.Key) string { return keyDigest(key) }

// waitingPasskey is the record pairing.waiting lists for key under ref.
func waitingPasskey(ref string, key account.Key) map[string]any {
	return map[string]any{"ref": ref, "code": account.ShortCode(key.Kid), "key": key.Map(), "asked_at": "2026-11-14T12:00:00Z"}
}

func keysOf(keys []account.Key) string {
	maps := make([]any, len(keys))
	for i, k := range keys {
		maps[i] = k.Map()
	}
	return jcsString(maps)
}

// A browser asks to add a passkey to an account whose only key is the
// box's: the box draws the request from CYFR and shows the code it derives
// from the key, and its passphrase, typed again, adds the passkey to the
// account's log by an add_key the box's key signs. The window says so and
// closes, and CYFR never hears the passphrase.
func TestPasskey_TheBoxAddsTheWaitingPasskeyToItsAccount(t *testing.T) {
	home, b, p, rec, key := passkeyAsked(t)
	before := home.accounts.State(t, rec.Identifier)

	page := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil))
	if !strings.Contains(page, "<h1>Add a passkey to your account</h1>") ||
		!strings.Contains(page, "Approve it only if the browser that asks shows this same code:") ||
		!strings.Contains(page, `<p class="code">`+account.ShortCode(key.Kid)+`</p>`) || !strings.Contains(page, `name="ref" value="pkw_1"`) {
		t.Fatalf("the passkey page:\n%s", page)
	}
	if !strings.Contains(page, `name="key" value="`+keyDigest(key)+`"`) {
		t.Fatalf("the form does not carry the key it shows:\n%s", page)
	}
	page = body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}, "secret": {p}}))
	if !strings.Contains(page, "Added to your account. The browser that asked signs in with its passkey now.") || !strings.Contains(page, "<h1>Done</h1>") {
		t.Fatalf("the answer:\n%s", page)
	}
	after := home.accounts.State(t, rec.Identifier)
	if got, want := keysOf(after.Keys), keysOf([]account.Key{before.Keys[0], key}); got != want {
		t.Fatalf("the account lists\n %s\nwant %s", got, want)
	}
	log := home.accounts.Log(rec.Identifier)
	last := log[len(log)-1].(map[string]any)
	if last["kind"] != "add_key" || last["signer"] != account.Kid(rec.PublicKey) || after.Seq != before.Seq+1 {
		t.Fatalf("the last entry %v", last)
	}
	if home.heard(p) || home.heard(strings.ReplaceAll(p, " ", "+")) {
		t.Fatal("CYFR heard the passphrase")
	}
	if got := home.decided(); !slices.Equal(got, []string{"pkw_1"}) {
		t.Fatalf("CYFR heard %v decided, want pkw_1 once", got)
	}
}

// A request the person did not approve adds nothing: a decision with no
// request drawn, a cancel, a request that waited past its minute, one CYFR
// no longer holds or holds with another key under the same ref, and a
// wrong passphrase, which leaves the request drawn: the right one then
// adds it, once.
func TestPasskey_AnUnapprovedRequestAddsNothing(t *testing.T) {
	home, b, p, rec, key := passkeyAsked(t)
	entries := len(home.accounts.Log(rec.Identifier))
	decide := func(decision, secret string) string {
		t.Helper()
		page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {decision}, "secret": {secret}}))
		if n := len(home.accounts.Log(rec.Identifier)); n != entries {
			t.Fatalf("the log holds %d entries, %d before:\n%s", n, entries, page)
		}
		return page
	}
	draw := func() {
		t.Helper()
		if page := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)); !strings.Contains(page, account.ShortCode(key.Kid)) {
			t.Fatalf("not drawn:\n%s", page)
		}
	}
	hold := func(k account.Key) {
		home.mu.Lock()
		home.waiting["pkw_1"] = waitingPasskey("pkw_1", k)
		home.mu.Unlock()
	}

	if page := decide("approve", p); strings.Contains(page, "Added") || strings.Contains(page, account.ShortCode(key.Kid)) {
		t.Fatalf("a decision with nothing drawn:\n%s", page)
	}

	draw()
	if page := decide("cancel", p); !strings.Contains(page, "Nothing was added.") || !strings.Contains(page, "<h1>Done</h1>") {
		t.Fatalf("a cancel:\n%s", page)
	}
	if got := home.decided(); !slices.Equal(got, []string{"pkw_1"}) {
		t.Fatalf("CYFR heard %v decided by the cancel, want pkw_1", got)
	}

	draw()
	b.now.Add(int64(61 * time.Second))
	if page := decide("approve", p); !strings.Contains(page, "That request waited too long, so nothing was added. Approve it again in Settings, under Devices.") {
		t.Fatalf("a request past its minute:\n%s", page)
	}

	draw()
	home.mu.Lock()
	delete(home.waiting, "pkw_1")
	home.mu.Unlock()
	if page := decide("approve", p); !strings.Contains(page, "CYFR no longer holds that request, so nothing was added.") {
		t.Fatalf("a request CYFR no longer holds:\n%s", page)
	}

	hold(key)
	draw()
	hold(newPasskey(t))
	if page := decide("approve", p); !strings.Contains(page, "CYFR no longer holds that request, so nothing was added.") {
		t.Fatalf("a request whose key changed at CYFR:\n%s", page)
	}

	hold(key)
	draw()
	if page := decide("approve", otherPassphrase(t, p)); !strings.Contains(page, "That is not this device's PIN or passphrase.") ||
		!strings.Contains(page, `<p class="code">`+account.ShortCode(key.Kid)+`</p>`) {
		t.Fatalf("a wrong passphrase:\n%s", page)
	}
	page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}, "secret": {p}}))
	if _, listed := home.accounts.State(t, rec.Identifier).Key(key.Kid); !listed || len(home.accounts.Log(rec.Identifier)) != entries+1 ||
		!strings.Contains(page, "<h1>Done</h1>") {
		t.Fatalf("the right passphrase after a wrong one:\n%s", page)
	}
}

// A box locked since the draw asks CYFR for nothing and adds nothing: it
// says to unlock first.
func TestPasskey_ALockedBoxAddsNothing(t *testing.T) {
	home, b, p, rec, _ := passkeyAsked(t)
	b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)
	b.post("/lock", nil)
	entries, ops := len(home.accounts.Log(rec.Identifier)), len(home.opsSeen())
	says := "Unlock this device first, then approve the passkey again in Settings, under Devices."
	drawn := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil))
	decided := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "decision": {"approve"}, "secret": {p}}))
	if !strings.Contains(drawn, says) || !strings.Contains(decided, says) || len(home.opsSeen()) != ops ||
		len(home.accounts.Log(rec.Identifier)) != entries {
		t.Fatalf("a locked box: the draw\n%s\nthe decision\n%s", drawn, decided)
	}
}

// A page approves only the key it showed. Drawn again under the same ref
// with another key, as a second window opened from Settings, Devices does, the
// first window's approval adds nothing, says the request changed, and
// opens no key: even a wrong passphrase there is not tried. The window
// showing the new key then adds that one.
func TestPasskey_AnEarlierPageApprovesOnlyTheKeyItShowed(t *testing.T) {
	home, b, p, rec, first := passkeyAsked(t)
	shown := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil))
	if !strings.Contains(shown, account.ShortCode(first.Kid)) {
		t.Fatalf("the first key is not drawn:\n%s", shown)
	}
	entries := len(home.accounts.Log(rec.Identifier))
	second := newPasskey(t)
	home.mu.Lock()
	home.waiting["pkw_1"] = waitingPasskey("pkw_1", second)
	home.mu.Unlock()
	if again := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)); !strings.Contains(again, account.ShortCode(second.Kid)) {
		t.Fatalf("the second key is not drawn:\n%s", again)
	}

	changed := "That request changed since this window showed its code, so nothing was added. Approve it again in Settings, under Devices."
	for _, secret := range []string{otherPassphrase(t, p), p} {
		page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(first)}, "decision": {"approve"}, "secret": {secret}}))
		if !strings.Contains(page, changed) || strings.Contains(page, "That is not this device's PIN or passphrase.") ||
			len(home.accounts.Log(rec.Identifier)) != entries {
			t.Fatalf("the earlier page's approval:\n%s", page)
		}
	}

	page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(second)}, "decision": {"approve"}, "secret": {p}}))
	st := home.accounts.State(t, rec.Identifier)
	_, firstListed := st.Key(first.Kid)
	_, secondListed := st.Key(second.Kid)
	if firstListed || !secondListed || len(home.accounts.Log(rec.Identifier)) != entries+1 || !strings.Contains(page, "<h1>Done</h1>") {
		t.Fatalf("the second page's approval lists the first %v, the second %v:\n%s", firstListed, secondListed, page)
	}
}

// From the decision's last read of the request to its signature the shell
// holds its one lock: a draw of another key under the same ref that
// arrives meanwhile waits, and the key signed is the one the page showed.
func TestPasskey_ARedrawDuringTheDecisionWaitsForIt(t *testing.T) {
	home, b, p, rec, first := passkeyAsked(t)
	b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)
	second := newPasskey(t)
	redrawn := make(chan string, 1)
	home.onWaiting = func(ref string) {
		home.onWaiting = nil
		home.waiting[ref] = waitingPasskey(ref, second)
		go func() { redrawn <- body(b.do(http.MethodGet, "/passkey?ref="+ref, "", nil)) }()
	}
	page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(first)}, "decision": {"approve"}, "secret": {p}}))
	st := home.accounts.State(t, rec.Identifier)
	_, firstListed := st.Key(first.Kid)
	_, secondListed := st.Key(second.Kid)
	if !firstListed || secondListed || !strings.Contains(page, "Added to your account.") {
		t.Fatalf("the decision lists the shown key %v, the redrawn %v:\n%s", firstListed, secondListed, page)
	}
	if again := <-redrawn; !strings.Contains(again, account.ShortCode(second.Kid)) {
		t.Fatalf("the redraw, once the decision ended:\n%s", again)
	}
}

// dropAppendAnswers keeps every request's effect and loses the answer to
// each append, as a link that fails on the way back does.
type dropAppendAnswers struct{ base http.RoundTripper }

// An approval whose answers were lost does not know whether the passkey
// was added, and says so with where to look; one whose account could not
// be read sent nothing, and says nothing was added.
func TestPasskey_ALostAnswerIsNotSaidToAddNothing(t *testing.T) {
	home, b, p, rec, key := passkeyAsked(t)
	b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)
	client := http.Client{Transport: dropAppendAnswers{base: http.DefaultTransport}}
	if b.shell.cfg.Client != nil && b.shell.cfg.Client.Transport != nil {
		client.Transport = dropAppendAnswers{base: b.shell.cfg.Client.Transport}
	}
	b.shell.cfg.Client = &client
	page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}, "secret": {p}}))
	_, listed := home.accounts.State(t, rec.Identifier).Key(key.Kid)
	if !listed || strings.Contains(page, "Nothing was added") || strings.Contains(page, "was not added") ||
		!strings.Contains(page, "Your account's answer did not arrive, so this device does not know whether the passkey was added. "+
			"Sign in with it in the browser that asked, or look at your account's devices page, which lists every key.") {
		t.Fatalf("listed %v:\n%s", listed, page)
	}

	second := newPasskey(t)
	home.mu.Lock()
	home.waiting["pkw_2"] = waitingPasskey("pkw_2", second)
	home.mu.Unlock()
	b.do(http.MethodGet, "/passkey?ref=pkw_2", "", nil)
	entries := len(home.accounts.Log(rec.Identifier))
	home.accounts.Down = true
	page = body(b.post("/passkey/decide", url.Values{"ref": {"pkw_2"}, "key": {keyDigest(second)}, "decision": {"approve"}, "secret": {p}}))
	home.accounts.Down = false
	if !strings.Contains(page, "Your account could not be reached just now. Nothing was added; approve it again in Settings, under Devices.") ||
		len(home.accounts.Log(rec.Identifier)) != entries {
		t.Fatalf("an account that could not be read:\n%s", page)
	}
}

// The page's approval is bound to the whole key it drew, every field its
// add_key holds: drawn again under the same ref with any field changed,
// the earlier window's approval adds nothing, says the request changed and
// opens no key. A changed credential id or point is another valid key; a
// changed kid, alg or kind is no passkey at all, and the redraw drops the
// request.
func TestPasskey_AnApprovalIsBoundToEveryFieldOfTheKeyShown(t *testing.T) {
	changed := "That request changed since this window showed its code, so nothing was added. Approve it again in Settings, under Devices."
	for _, c := range []struct {
		field  string
		change func(k account.Key) map[string]any
	}{
		{"credential_id", func(k account.Key) map[string]any {
			k.CredentialID = []byte("another credential of the same key")
			return k.Map()
		}},
		{"pub", func(account.Key) map[string]any { return newPasskey(t).Map() }},
		{"kid", func(k account.Key) map[string]any {
			m := k.Map()
			m["kid"] = newPasskey(t).Kid
			return m
		}},
		{"alg", func(k account.Key) map[string]any {
			m := k.Map()
			m["alg"] = "ed25519"
			return m
		}},
		{"kind", func(k account.Key) map[string]any {
			m := k.Map()
			m["kind"] = "device"
			return m
		}},
	} {
		t.Run(c.field, func(t *testing.T) {
			home, b, p, rec, key := passkeyAsked(t)
			if page := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)); !strings.Contains(page, `name="key" value="`+keyDigest(key)+`"`) {
				t.Fatalf("not drawn:\n%s", page)
			}
			entries := len(home.accounts.Log(rec.Identifier))
			home.mu.Lock()
			record := waitingPasskey("pkw_1", key)
			record["key"] = c.change(key)
			home.waiting["pkw_1"] = record
			home.mu.Unlock()
			b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)
			for _, secret := range []string{otherPassphrase(t, p), p} {
				page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}, "secret": {secret}}))
				if !strings.Contains(page, changed) || strings.Contains(page, "That is not this device's PIN or passphrase.") ||
					len(home.accounts.Log(rec.Identifier)) != entries {
					t.Fatalf("the earlier window's approval:\n%s", page)
				}
			}
		})
	}
}

// lostThenAnswered keeps the first append's effect and loses its answer,
// then answers the same bytes sent again with second, or, when second is
// nil, as the directory does.
type lostThenAnswered struct {
	base   http.RoundTripper
	second *http.Response
	sends  int
}

// A first send whose answer was lost is settled only by an answer to the
// same bytes sent again that shows the entry's state: the directory's
// exists, duplicate_key, or stale_head, after which the log is read again.
// A rate limit or a server error says nothing of the first send, so the
// page says it does not know. In each case the first send landed.
func TestPasskey_ALostSendIsSettledOnlyByAnAnswerThatShowsTheLog(t *testing.T) {
	unknown := "Your account's answer did not arrive, so this device does not know whether the passkey was added."
	for _, c := range []struct {
		name   string
		second *http.Response
		says   string
	}{
		{"rate limited", answered(http.StatusTooManyRequests, `{"error":"rate_limited","retry_after":60}`), unknown},
		{"server error", answered(http.StatusBadGateway, `{"error":"unavailable"}`), unknown},
		{"exists", nil, "Added to your account. The browser that asked signs in with its passkey now."},
		{"duplicate key", answered(http.StatusConflict, `{"error":"duplicate_key"}`), "Your account lists that passkey already."},
		{"stale head", answered(http.StatusConflict, `{"error":"stale_head"}`), "Your account lists that passkey already."},
	} {
		t.Run(c.name, func(t *testing.T) {
			home, b, p, rec, key := passkeyAsked(t)
			b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil)
			base := http.DefaultTransport
			if b.shell.cfg.Client != nil && b.shell.cfg.Client.Transport != nil {
				base = b.shell.cfg.Client.Transport
			}
			transport := &lostThenAnswered{base: base, second: c.second}
			b.shell.cfg.Client = &http.Client{Transport: transport}
			page := body(b.post("/passkey/decide", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}, "secret": {p}}))
			_, listed := home.accounts.State(t, rec.Identifier).Key(key.Kid)
			if transport.sends != 2 || !listed || !strings.Contains(page, c.says) || strings.Contains(page, "not added") ||
				strings.Contains(page, "Nothing was added") {
				t.Fatalf("sent %d, listed %v:\n%s", transport.sends, listed, page)
			}
		})
	}
}

// A waiting passkey the CYFR lists without its code, its time, its key or
// its ref is no request to draw: the box offers none.
func TestPasskey_AnIncompleteWaitingRequestIsNotOffered(t *testing.T) {
	for _, field := range []string{"code", "asked_at", "key", "ref"} {
		t.Run(field, func(t *testing.T) {
			home, b, _, _, _ := passkeyAsked(t)
			home.mu.Lock()
			delete(home.waiting["pkw_1"], field)
			home.mu.Unlock()
			page := body(b.do(http.MethodGet, "/passkey?ref=pkw_1", "", nil))
			if strings.Contains(page, "<h1>Add a passkey to your account</h1>") {
				t.Error("offered an incomplete request")
			}
		})
	}
}

func (d dropAppendAnswers) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := d.base.RoundTrip(r)
	if err == nil && r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/append") {
		resp.Body.Close()
		return nil, errors.New("the answer was lost")
	}
	return resp, err
}

func (d *lostThenAnswered) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.Method != http.MethodPost || !strings.HasSuffix(r.URL.Path, "/append") {
		return d.base.RoundTrip(r)
	}
	d.sends++
	if d.sends == 1 {
		resp, err := d.base.RoundTrip(r)
		if err == nil {
			resp.Body.Close()
		}
		return nil, errors.New("the answer was lost")
	}
	if d.second == nil {
		return d.base.RoundTrip(r)
	}
	resp := *d.second
	resp.Request = r
	return &resp, nil
}

// The lock a channel's end makes waits for no decision in flight either.
func TestLock_AChannelsEndWaitsForNoWorkInFlight(t *testing.T) {
	home := newFakeHome(t)
	g := newGate(t)
	b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), gated(g, func(r *http.Request) bool { return !theDial(r) }))
	p := setUpAndOpen(t, home, b)
	key := newPasskey(t)
	home.mu.Lock()
	home.waiting[waitingRef] = waitingPasskey(waitingRef, key)
	home.mu.Unlock()
	b.do(http.MethodGet, "/passkey?ref="+waitingRef, "", nil)
	g.shut()
	decided := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		decided <- b.post("/passkey/decide", url.Values{"ref": {waitingRef}, "key": {approvalDigest(waitingRef, key)}, "decision": {"approve"}, "secret": {p}})
	}()
	g.reached(t)
	home.closeChannels(4403)
	var w *httptest.ResponseRecorder
	returns(t, "the decision the channel's end cut short", func() { w = <-decided })
	if w.Code != http.StatusSeeOther {
		t.Fatalf("the decision cut short answered %d:\n%s", w.Code, body(w))
	}
	b.hides("the channel's end")
	if b.shell.Unlocked() {
		t.Fatal("the channel's end hid the screen and left the shell unlocked")
	}
	if page := b.page(); !strings.Contains(page, "you are no longer in it, this device was taken off it") {
		t.Fatalf("the lock page does not say why the channel ended:\n%s", page)
	}
}

// A device whose key the system's store does not open types its PIN or
// passphrase on the ordinary page, a one step asked for or not: the page
// shows the stored change, who asked, and the one Confirm.
func TestConfirm_TheOneStepOnADeviceWithNoSystemPromptIsTheOrdinaryPage(t *testing.T) {
	home, b, _ := confirmable(t)
	home.mu.Lock()
	home.pending["cnr_1"]["one_step"] = true
	home.pending["cnr_1"]["asker"] = map[string]any{"kind": "session", "name": "unlock"}
	home.mu.Unlock()
	page := html.UnescapeString(body(b.do(http.MethodGet, "/confirm?ref=cnr_1&one=1", "", nil)))
	if strings.Contains(page, `<form id="one"`) || !strings.Contains(page, "<h1>Add the credential github?</h1>") ||
		!strings.Contains(page, `name="secret"`) || !strings.Contains(page, "<dt>Asked by</dt><dd>the CYFR app</dd>") ||
		strings.Contains(page, "cnr_1</dd>") {
		t.Fatalf("the ordinary page:\n%s", page)
	}
}

// oneStepConfirms is a change CYFR ships, which this device's own press
// asked for, confirmed in one step, by the address the vector gives
// (query, value) and under the title it gives: the page Prism opened shows
// nothing and sends its own Confirm, the system's prompt names the change
// in the change's own words, and the window closes at once, keeping the
// title the app hides it by. Only the CYFR's stored record makes it one: a
// record it does not say so of, or one this device cannot read, is the
// ordinary page.
func oneStepConfirms(t *testing.T, one struct{ Query, Value, Title string }) {
	var asked []string
	home, app, _ := appAt(t, func(c *Config) {
		c.Prove = func(_ context.Context, reason string) error { asked = append(asked, reason); return nil }
	})
	if _, err := app.shell.Open(t.Context()); err != nil {
		t.Fatal(err)
	}
	words := map[string]any{"title": "Add the program", "sentence": "It runs on this CYFR as listed."}
	home.mu.Lock()
	home.pending["cnr_1"] = map[string]any{"operation": "programs.create", "one_step": true, "words": words,
		"preview": map[string]any{"resource": "antigravity", "athanor": "Household", "known": true}}
	home.pending["cnr_2"] = map[string]any{"operation": "programs.create", "one_step": false, "words": words,
		"preview": map[string]any{"resource": "antigravity", "athanor": "Household"}}
	home.pending["cnr_3"] = map[string]any{"operation": "programs.create", "one_step": true, "words": words, "preview": "unreadable"}
	home.mu.Unlock()
	title := "<title>" + one.Title + "</title>"
	page := at(app, "/confirm?ref=cnr_1&"+one.Query+"="+one.Value)
	if !strings.Contains(page, title) || !strings.Contains(page, `<form id="one"`) || strings.Contains(page, "Add the program antigravity?") {
		t.Fatalf("the one step's page:\n%s", page)
	}
	decide := url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "one": {"1"}}
	page = body(app.post("/confirm/decide", decide))
	if !strings.Contains(page, title) || !strings.Contains(page, "<h1>Confirmed</h1>") || !home.heard(callConfirm) {
		t.Fatalf("the one step, confirmed:\n%s", page)
	}
	if len(asked) != 1 || asked[0] != "add the program antigravity" {
		t.Fatalf("the system's prompt was asked %q", asked)
	}
	// The ordinary page, shown: a record not said to be one step, and one
	// this device cannot read, however the address asks.
	for ref, says := range map[string]string{"cnr_2": "<h1>Add the program antigravity?</h1>", "cnr_3": "cannot read"} {
		page := at(app, "/confirm?ref="+ref+"&"+one.Query+"="+one.Value)
		if strings.Contains(page, title) || strings.Contains(page, `<form id="one"`) || !strings.Contains(page, says) {
			t.Fatalf("%s is not the ordinary page:\n%s", ref, page)
		}
	}
	if len(asked) != 1 {
		t.Fatalf("the system's prompt was asked without the one step: %q", asked)
	}
}

// A preview holding a number this box cannot read is not drawn: what the
// page shows before a person signs is what CYFR stored, or nothing.
func TestConfirm_APreviewNumberItCannotReadIsNotDrawn(t *testing.T) {
	for _, count := range []string{"100", "1" + strings.Repeat("0", 310)} {
		home, b, _ := confirmable(t)
		home.mu.Lock()
		home.pending[confirmRef]["preview"].(map[string]any)["details"] = map[string]any{"count": json.Number(count)}
		home.mu.Unlock()
		page := body(b.do(http.MethodGet, "/confirm?ref="+confirmRef, "", nil))
		drawn := strings.Contains(page, "Add the credential github?")
		if drawn && !strings.Contains(page, count) {
			t.Errorf("a preview counting %d digits was drawn without its count:\n%s", len(count), page)
		}
		if len(count) == 3 && !drawn {
			t.Errorf("a preview counting 100 was not drawn:\n%s", page)
		}
		if !drawn && !strings.Contains(page, unreadableConfirmation) {
			t.Errorf("a preview counting %d digits was neither drawn nor said:\n%s", len(count), page)
		}
	}
}
