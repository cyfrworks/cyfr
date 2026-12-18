// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/presence"
)

// taken is what the app was given by its sign-in's pages, and kept the record
// it answers for the one account kept here, ada's.
type taken struct {
	windows  int
	refuse   error
	offered  *holder.Record
	codes    []string
	answer   error
	underway bool
	kept     *holder.Record
	opened   []*holder.Record
	key      *holder.Key
}

// signingIn is the app's sign-in over the account service home's people
// use, keeping its key under a passphrase unless edit says otherwise.
func signingIn(t *testing.T, edit func(*Config)) (*fakeHome, *box, *taken) {
	t.Helper()
	home := newFakeHome(t)
	b, got := signingInAt(t, home, t.TempDir(), edit)
	return home, b, got
}

// signingInAt is signingIn's pages over what dir keeps, as the app's next
// pages, of another run or after a lock, find it.
func signingInAt(t *testing.T, home *fakeHome, dir string, edit func(*Config)) (*box, *taken) {
	t.Helper()
	got := &taken{}
	b := newBoxAt(t, home, dir, home.accounts.URL(), func(c *Config) {
		c.Address, c.SetupToken, c.DataDir = "", nil, ""
		c.SignIn = &SignIn{
			// A page that cannot be opened (got.refuse) leaves the key the
			// caller's.
			Window: func(_ context.Context, rec *holder.Record, key *holder.Key) error {
				if got.refuse != nil {
					return got.refuse
				}
				got.windows, got.offered = got.windows+1, rec
				key.Erase()
				return nil
			},
			// A code signs in as got.answer says, which a test sets, and
			// got.codes keeps the account each named.
			Code: func(_ context.Context, r *account.Recovery, rec *holder.Record, key *holder.Key) error {
				got.codes, got.offered = append(got.codes, r.Identifier), rec
				if got.answer != nil {
					return got.answer
				}
				got.opened, got.key = append(got.opened, rec), key
				return nil
			},
			Underway: func() bool { return got.underway },
			Kept:     func() bool { return got.kept != nil },
			Return: func(_ context.Context, handle string) (*holder.Record, error) {
				if got.kept == nil || handle != "ada" {
					return nil, errors.New("Nobody of that name is kept here.")
				}
				return got.kept, nil
			},
			Opened: func(_ context.Context, rec *holder.Record, key *holder.Key) error {
				got.opened, got.key = append(got.opened, rec), key
				return nil
			},
		}
		if edit != nil {
			edit(c)
		}
	})
	return b, got
}

var theStore = bytes.Repeat([]byte{7}, holder.WrapSize)

// byStore keeps the app's key under the system's key store, whose prompt
// answers as prompt does.
func byStore(prompt func(reason string) error) func(*Config) {
	return func(c *Config) {
		c.Wrap, c.ByStore = theStore, true
		c.Prove = func(_ context.Context, reason string) error { return prompt(reason) }
	}
}

func at(b *box, path string) string { return body(b.do(http.MethodGet, path, "", nil)) }

// aCode is a recovery code, and the account it names, which no account
// service holds.
func aCode(t *testing.T) (code, identifier string) {
	t.Helper()
	secret := account.NewRecoverySecret()
	rk := account.RecoveryKey(secret)
	pub := rk.Public().(ed25519.PublicKey)
	genesis, err := account.Sign(account.Genesis("https://accounts.test", [][]byte{pub}, 1_700_000_000_000, account.RecoverySigner(pub)), rk)
	if err != nil {
		t.Fatal(err)
	}
	if identifier, err = account.Identifier(genesis); err != nil {
		t.Fatal(err)
	}
	if code, err = account.EncodeRecoveryCode(identifier, secret); err != nil {
		t.Fatal(err)
	}
	return code, identifier
}

// The app's first page asks one question, whether the person has an @name,
// or, where an account kept here can be opened, asks for that @name first and
// never says whose; its sign-in page offers a passkey where the app uses them
// and an approval on a phone where it does not, and the recovery code
// beside either. Where keys are kept under a PIN or a passphrase, that page
// asks the new one first. Update CYFR is no page's: the app's foot under
// them holds it (desktop/assets/rail.js).
func TestSignIn_OffersWhatThisComputerCanDo(t *testing.T) {
	kept := func(c *Config) { c.SignIn.Kept = func() bool { return true } }
	for _, c := range []struct {
		name          string
		edit          func(*Config)
		first, signIn []string
		not           []string
	}{
		{"a computer under a passphrase, with nothing kept", nil,
			[]string{"Welcome to CYFR", "Do you have an @name?", `action="/ways"`, "Yes, sign in", "No, get your @name"},
			[]string{"Sign in to CYFR", "First, a new passphrase for this computer.", `action="/passphrase"`},
			[]string{"passkey", `action="/return"`, "Approve on your phone", "recovery code"}},
		{"a computer under a passphrase, with an account kept", kept,
			[]string{`action="/return" data-signing`, "Your @name", `action="/ways"`, "Sign in another way", "Get your @name"},
			[]string{"First, a new passphrase for this computer."},
			[]string{"passkey", `type="password"`, "Do you have an @name?", "@ada"}},
		{"a computer under the system's key store", aMac,
			[]string{"Do you have an @name?", "Yes, sign in", "No, get your @name"},
			[]string{"Sign in to CYFR", "With a passkey saved on this computer or in your password manager:", `action="/window" data-signing`, "Use your passkey",
				"No passkey saved? Use your recovery code:", `action="/code" data-signing`, `name="code" type="password"`, "Sign in with the code",
				`action="/back"`},
			[]string{"Approve on your phone", "Try the passkey again", `name="secret"`}},
		{"a computer under the system's key store, with an account kept", func(c *Config) { aMac(c); kept(c) },
			[]string{`action="/return" data-signing`, "Sign in another way", "Get your @name"},
			[]string{"Use your passkey", "Sign in with the code"},
			[]string{`name="secret"`, "Do you have an @name?"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			_, b, _ := signingIn(t, c.edit)
			first, signIn := at(b, "/"), at(b, "/?way=signin")
			for page, words := range map[string][]string{first: c.first, signIn: c.signIn} {
				for _, w := range words {
					if !strings.Contains(page, w) {
						t.Errorf("the page does not show %q:\n%s", w, page)
					}
				}
			}
			for _, w := range c.not {
				if strings.Contains(first, w) {
					t.Errorf("the first page shows %q:\n%s", w, first)
				}
			}
			for _, w := range []string{"Mac", "Windows", "Linux"} {
				if strings.Contains(first+signIn, w) {
					t.Errorf("a page names the system, %q", w)
				}
			}
			if strings.Contains(first, `action="/back"`) || strings.Contains(first, ">Back<") {
				t.Errorf("the first page goes back:\n%s", first)
			}
			for _, way := range []string{"", "?way=new", "?way=signin"} {
				if page := at(b, "/"+way); strings.Contains(page, "/rail/update") {
					t.Errorf("%q draws an Update CYFR of its own:\n%s", way, page)
				}
			}
		})
	}
	// Under a PIN or a passphrase the sign-in page follows the new one: the
	// recovery code, and a passkey or an approval on a phone.
	for _, passkeys := range []bool{false, true} {
		_, b, _ := signingIn(t, func(c *Config) { c.SignIn.Passkeys = passkeys })
		p := b.shown()
		b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
		page := b.page()
		offer, not := "Approve on your phone", "Use your passkey"
		if passkeys {
			offer, not = not, offer
		}
		for _, w := range []string{"Sign in to CYFR", offer, `action="/code" data-signing`, `action="/back"`} {
			if !strings.Contains(page, w) {
				t.Errorf("passkeys %v: the page after the passphrase does not show %q:\n%s", passkeys, w, page)
			}
		}
		if strings.Contains(page, not) || strings.Contains(page, `name="secret"`) || strings.Contains(page, "Get your @name") {
			t.Errorf("passkeys %v: the page after the passphrase:\n%s", passkeys, page)
		}
		if !passkeys {
			// The approval's page shows the key's QR code once its press
			// showed it to the phone, and not by its address alone.
			if before := at(b, "/?way=phone"); !strings.Contains(before, `action="/phone"`) || strings.Contains(before, `class="qr"`) {
				t.Errorf("the approval's address before its press:\n%s", before)
			}
			if to := b.post("/phone", nil).Header().Get("Location"); to != "/?way=phone" {
				t.Errorf("Approve on your phone went to %q", to)
			}
			qr := at(b, "/?way=phone")
			if !strings.Contains(qr, "Approve on your phone") || !strings.Contains(qr, `class="qr"`) || !strings.Contains(qr, `action="/enroll" data-signing`) ||
				!strings.Contains(qr, `name="way" value="phone"`) || !strings.Contains(qr, `<form method="post" action="/back"><input type="hidden" name="proof"><input type="hidden" name="way" value="signin"><button class="link">Back</button></form>`) {
				t.Errorf("the approval's page:\n%s", qr)
			}
		}
	}
}

// An account made on the app's own pages, its key under the system's key
// store: nothing is typed but the name, the recovery code is shown before
// anything is sent, and the app is given the account's open key, which a
// lock of the pages erases no more.
func TestSignIn_AnAccountMadeUnderTheKeyStoreAsksForNoPIN(t *testing.T) {
	home, b, got := signingIn(t, byStore(func(string) error { t.Error("a setup asked the system's prompt"); return nil }))
	page := at(b, "/?way=new")
	if !strings.Contains(page, `action="/setup"`) || strings.Contains(page, `name="secret"`) || strings.Contains(page, `action="/passphrase"`) {
		t.Fatalf("the page that makes an account:\n%s", page)
	}
	b.post("/setup", url.Values{"way": {"new"}, "name": {"ada"}})
	if code := b.recovery(); code == "" || home.accounts.Holder("ada") != "" || len(got.opened) != 0 {
		t.Fatalf("before the code was said saved: code %q, the name held by %q", code, home.accounts.Holder("ada"))
	}
	// I saved it waits on the account service: it says "Signing you in" in
	// the page's place as it is sent, and is pressed once.
	if page := b.page(); !strings.Contains(page, `action="/saved" data-signing`) || !strings.Contains(page, `<template id="signing">`) ||
		!strings.Contains(page, "<script>"+signingScript+"</script>") {
		t.Fatalf("the recovery code's page:\n%s", page)
	}
	b.post("/saved", nil)
	if len(got.opened) != 1 || got.opened[0].Handle != "ada" || got.opened[0].Identifier != home.accounts.Holder("ada") ||
		!got.opened[0].ByStore() || got.opened[0].Kind != holder.KindSoftware {
		t.Fatalf("the app was given %+v", got.opened)
	}
	b.shell.Lock("")
	if !bytes.Equal(got.key.Public(), got.opened[0].PublicKey) {
		t.Fatal("the app's key is not the account's")
	}
	if len(home.hellosSeen()) != 0 {
		t.Fatal("signing in reached a CYFR")
	}
}

// The passkey's page is offered a key of its own at each press, which no
// file holds: drawn then under the system's key store, or, under a
// passphrase, the one the passphrase typed a moment ago made, for the page
// holding its proof, which the page's attempt takes and this computer keeps
// no more.
func TestSignIn_ThePasskeysPageIsOfferedAKeyOfItsOwnEachTime(t *testing.T) {
	_, b, got := signingIn(t, aMac)
	// Under the system's key store too, only the page that holds the proof
	// the ways in were answered with opens the passkey's page.
	b.post("/window", url.Values{"way": {WaySignIn}})
	if page := b.page(); got.windows != 0 || !strings.Contains(page, "This page is from before, so it signs nobody in.") {
		t.Fatalf("a request without the page's proof opened %d pages:\n%s", got.windows, page)
	}
	if ways := b.post("/ways", nil); proofIn(ways) == "" || !strings.Contains(body(ways), `action="/window" data-signing`) {
		t.Fatalf("the ways in answered %d:\n%s", ways.Code, body(ways))
	}
	b.post("/window", url.Values{"way": {WaySignIn}})
	first := got.offered
	b.post("/window", url.Values{"way": {WaySignIn}})
	if got.windows != 2 || bytes.Equal(first.PublicKey, got.offered.PublicKey) || !first.ByStore() {
		t.Fatalf("offered %d times, the same key %v", got.windows, bytes.Equal(first.PublicKey, got.offered.PublicKey))
	}
	if _, err := os.Stat(b.record); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a file holds a key offered (%v)", err)
	}

	_, b, got = signingIn(t, func(c *Config) { c.SignIn.Passkeys = true })
	// Under a passphrase the ways in follow the new one, which issues the
	// proof as it makes the key.
	if ways := b.post("/ways", nil); ways.Header().Get("Location") != "/?way="+WaySignIn || proofIn(ways) != "" {
		t.Fatalf("the ways in answered %d at %q", ways.Code, ways.Header().Get("Location"))
	}
	p := b.shown()
	b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
	made, err := holder.Load(b.record)
	if err != nil {
		t.Fatal(err)
	}
	b.post("/window", url.Values{"way": {WaySignIn}, "proof": {"not the page's"}})
	if got.windows != 0 {
		t.Fatal("a request without the page's proof offered the key the passphrase made")
	}
	// An account service out of reach opens no page, and the key stays for
	// the next press, said on the page it was pressed on.
	got.refuse = errors.New("The account service could not be reached.")
	if at := b.post("/window", url.Values{"way": {WaySignIn}}).Header().Get("Location"); at != "/" {
		t.Fatalf("a page that did not open went to %q", at)
	}
	if page := b.page(); !strings.Contains(page, "The account service could not be reached.") || !strings.Contains(page, "Use your passkey") {
		t.Fatalf("a page that did not open:\n%s", page)
	}
	if _, err := os.Stat(b.record); err != nil {
		t.Fatalf("a page that did not open took the key (%v)", err)
	}
	got.refuse = nil
	b.post("/window", url.Values{"way": {WaySignIn}})
	if got.windows != 1 || !bytes.Equal(got.offered.PublicKey, made.PublicKey) {
		t.Fatalf("offered %d times, not the key the passphrase made", got.windows)
	}
	if _, err := os.Stat(b.record); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("this computer keeps the key the attempt took (%v)", err)
	}
	if page := b.page(); !strings.Contains(page, "First, a new passphrase for this computer.") && !strings.Contains(page, "Do you have an @name?") {
		t.Fatalf("after the attempt took the key:\n%s", page)
	}
}

// aMac keeps the app's keys under the system's key store, and uses passkeys.
func aMac(c *Config) { c.SignIn.Passkeys = true; byStore(func(string) error { return nil })(c) }

// The recovery code is typed on the app's own page and sent to its own cyfr
// alone, from the page that holds the proof, which takes it with the key
// offered; the person is shown "Signing you in" as it is sent. One that is no
// code, or signs nobody in, is said on the page it was typed on.
func TestSignIn_TheRecoveryCodeIsTypedOnTheAppsOwnPage(t *testing.T) {
	code, ada := aCode(t)
	_, b, got := signingIn(t, aMac)
	b.post("/code", url.Values{"way": {WaySignIn}, "code": {code}})
	if len(got.codes) != 0 {
		t.Fatal("a request without the page's proof sent a code")
	}
	b.post("/ways", nil)
	typo := []byte(code)
	typo[10] = map[bool]byte{true: '2', false: '3'}[typo[10] == '3']
	for typed, says := range map[string]string{string(typo): "That recovery code has a typo.", "CYFR-NOPE": "That is not a recovery code."} {
		w := b.post("/code", url.Values{"way": {WaySignIn}, "code": {typed}})
		if at := w.Header().Get("Location"); at != "/?way=signin" || !strings.Contains(body(b.do(http.MethodGet, at, "", nil)), says) {
			t.Fatalf("%q went to %q", typed, at)
		}
	}
	got.answer = errors.New("That recovery code was replaced. Use your newest one.")
	b.post("/code", url.Values{"way": {WaySignIn}, "code": {code}})
	if page := at(b, "/?way=signin"); !strings.Contains(page, "That recovery code was replaced.") || len(got.codes) != 1 || got.codes[0] != ada {
		t.Fatalf("sent %v:\n%s", got.codes, page)
	}
	got.answer = nil
	b.post("/code", url.Values{"way": {WaySignIn}, "code": {code}})
	if len(got.opened) != 1 || !got.opened[0].ByStore() || !bytes.Equal(got.key.Public(), got.opened[0].PublicKey) {
		t.Fatalf("the app was given %+v", got.opened)
	}
	if page := b.page() + at(b, "/?way=signin"); strings.Contains(page, code) || strings.Contains(page, string(typo)) {
		t.Fatal("a page shows the code typed")
	}
}

// The code typed is erased, the request's bytes of it among them, before the
// account service is asked anything: what reaches the way in is the key it
// derives alone.
func TestSignIn_TheCodeTypedIsErasedBeforeAnythingIsAsked(t *testing.T) {
	code, _ := aCode(t)
	_, b, _ := signingIn(t, aMac)
	b.post("/ways", nil)
	typed := []byte(code)
	var held []byte
	b.shell.cfg.SignIn.Code = func(_ context.Context, _ *account.Recovery, _ *holder.Record, key *holder.Key) error {
		held = bytes.Clone(typed)
		key.Erase()
		return errors.New("Your account did not answer in time. Try again.")
	}
	b.shell.code(t.Context(), typed, []byte(b.proof))
	if held == nil || !bytes.Equal(held, make([]byte, len(typed))) {
		t.Fatalf("the account service was asked with the code typed held as %q", held)
	}
}

// One attempt, one key, one account (C1). Under a passphrase the key it made
// is bound, once a way in offers it, to the account it may be on from then on:
// that one may finish with it, a retry after a lost answer among it. Offered
// to another, by another code or after the approval's page showed it to a
// phone, it is given up, and the pages ask for a new passphrase, which makes
// another; Back from the approval's page makes another too. The phone and
// the passkey's page are each a place of its own.
func TestSignIn_AKeyOfferedToAnAccountIsOfferedToNoOther(t *testing.T) {
	codeA, ada := aCode(t)
	codeB, _ := aCode(t)
	for _, first := range []string{"a code refused", "a code unanswered", "the approval's page"} {
		_, b, got := signingIn(t, nil)
		p := b.shown()
		b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
		made, err := holder.Load(b.record)
		if err != nil {
			t.Fatal(err)
		}
		switch first {
		case "the approval's page":
			b.post("/phone", nil)
		default:
			got.answer = errors.New("That recovery code was replaced. Use your newest one.")
			if first == "a code unanswered" {
				got.answer = fmt.Errorf("Your account did not answer in time. Try again. (%w)", account.ErrUnanswered)
			}
			b.post("/code", url.Values{"way": {WaySignIn}, "code": {codeA}})
			b.post("/code", url.Values{"way": {WaySignIn}, "code": {codeA}})
			if len(got.codes) != 2 || got.codes[1] != ada || !bytes.Equal(got.offered.PublicKey, made.PublicKey) {
				t.Fatalf("%s: the same account's next try was given %v, the key made %v", first, got.codes, bytes.Equal(got.offered.PublicKey, made.PublicKey))
			}
		}
		got.answer = nil
		sent := len(got.codes)
		b.post("/code", url.Values{"way": {WaySignIn}, "code": {codeB}})
		_, kept := os.Stat(b.record)
		page := b.page()
		if len(got.codes) != sent || len(got.opened) != 0 || !errors.Is(kept, fs.ErrNotExist) ||
			!strings.Contains(page, "The key this computer offered before may be on another account, so it makes a new one.") ||
			!strings.Contains(page, "First, a new passphrase for this computer.") {
			t.Fatalf("%s, then another account's code: sent %v, opened %v, the key kept %v:\n%s", first, got.codes[sent:], got.opened, kept, page)
		}
		p = b.shown()
		b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
		b.post("/code", url.Values{"way": {WaySignIn}, "code": {codeB}})
		if len(got.opened) != 1 || bytes.Equal(got.opened[0].PublicKey, made.PublicKey) {
			t.Fatalf("%s: the new key's try opened %+v", first, got.opened)
		}
	}

	// The phone and the passkey's page are two places a key may go: the
	// passkey's page is offered none the phone was shown.
	_, b, got := signingIn(t, func(c *Config) { c.SignIn.Passkeys = true })
	p := b.shown()
	b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
	b.post("/phone", nil)
	b.post("/window", url.Values{"way": {WaySignIn}})
	if _, kept := os.Stat(b.record); got.windows != 0 || !errors.Is(kept, fs.ErrNotExist) {
		t.Fatalf("the passkey's page was offered the key the phone was shown: %d pages, the key kept %v", got.windows, kept)
	}

	_, b, _ = signingIn(t, nil)
	p = b.shown()
	b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
	b.post("/phone", nil)
	if to := b.post("/back", url.Values{"way": {WaySignIn}}).Header().Get("Location"); to != "/?way="+WaySignIn {
		t.Fatalf("Back from the approval's page went to %q", to)
	}
	if _, err := os.Stat(b.record); !errors.Is(err, fs.ErrNotExist) || !strings.Contains(at(b, "/?way="+WaySignIn), "First, a new passphrase for this computer.") {
		t.Fatalf("Back from the approval's page kept the key (%v)", err)
	}
}

// A key made for a sign-in that pages before these began, of a run before
// this one or before a lock, is given up, and the sign-in begins again with
// a word: no field shows that the key it would offer cannot answer.
func TestSignIn_ASignInBegunBeforeBeginsAgain(t *testing.T) {
	home, b, _ := signingIn(t, nil)
	p := b.shown()
	b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
	again, _ := signingInAt(t, home, b.dir, nil)
	if _, err := os.Stat(b.record); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("the key made before is kept (%v)", err)
	}
	if page := again.page(); !strings.Contains(page, "Your sign-in was not finished, so it begins again.") || !strings.Contains(page, "Do you have an @name?") ||
		strings.Contains(page, `action="/code"`) {
		t.Fatalf("the next pages:\n%s", page)
	}
	if page := at(again, "/?way="+WaySignIn); !strings.Contains(page, "First, a new passphrase for this computer.") {
		t.Fatalf("Yes, sign in, then:\n%s", page)
	}
}

// While the passkey's page is open, or its answer is being read, the app's
// own page says it signs the person in; a page that ended with no passkey used
// shows the sign-in page again with the recovery code first, and Back
// leaves it.
func TestSignIn_ThePasskeysPageEndsOnTheAppsOwnPage(t *testing.T) {
	_, b, got := signingIn(t, aMac)
	got.underway = true
	page := b.page()
	if !strings.Contains(page, "Signing you in…") || !strings.Contains(page, `class="spinner"`) || !strings.Contains(page, `http-equiv="refresh"`) ||
		strings.Contains(page, "<form") {
		t.Fatalf("under way:\n%s", page)
	}
	got.underway = false
	b.shell.Ended(ErrNoPasskey, func() bool { return true })
	page = b.page()
	code, again := strings.Index(page, `action="/code"`), strings.Index(page, "Try the passkey again")
	if code < 0 || again < code || !strings.Contains(page, "No passkey was used. If this computer has none saved for CYFR, sign in with your recovery code.") ||
		strings.Contains(page, "No passkey saved?") {
		t.Fatalf("no passkey used:\n%s", page)
	}
	b.post("/back", nil)
	if page := b.page(); !strings.Contains(page, "Do you have an @name?") || strings.Contains(page, "No passkey was used") {
		t.Fatalf("Back from there:\n%s", page)
	}
	b.shell.Ended(errors.New("The account service's page did not open."), func() bool { return true })
	if page := b.page(); !strings.Contains(page, "The account service's page did not open.") || !strings.Contains(page, "Use your passkey") ||
		strings.Contains(page, "Try the passkey again") {
		t.Fatalf("the passkey's page failed:\n%s", page)
	}
	b.shell.Ended(ErrNoPasskey, func() bool { return false })
	if page := b.page(); strings.Contains(page, "No passkey was used") {
		t.Fatal("an ending for pages the app shows no more was shown")
	}
}

// I approved it keeps what was typed and its way back: refused, its @name
// stays in its field, and while it waits "Signing you in" offers Back,
// whose press ends that wait at once.
func TestSignIn_IApprovedItKeepsTheNameAndItsWayBack(t *testing.T) {
	reading := make(chan struct{}, 1)
	home, b, _ := signingIn(t, func(c *Config) {
		base := c.Client.Transport
		if base == nil {
			base = http.DefaultTransport
		}
		c.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			if strings.Contains(r.URL.Path, "/directory/v1/") {
				select {
				case reading <- struct{}{}:
				default:
				}
			}
			return base.RoundTrip(r)
		})}
	})
	home.account(t, "ada")
	p := b.shown()
	b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
	b.post("/phone", nil)
	old := enrollWait
	enrollWait = 50 * time.Millisecond
	t.Cleanup(func() { enrollWait = old })
	b.post("/enroll", url.Values{"name": {"ada"}, "way": {WayPhone}})
	page := at(b, "/?way=phone")
	if !strings.Contains(page, "not on @ada's account yet") || !strings.Contains(page, `name="name" value="ada"`) {
		t.Fatalf("refused, the approval's page:\n%s", page)
	}
	waiting, _, _ := strings.Cut(page[strings.Index(page, `<template id="signing">`)+1:], "</template>")
	if !strings.Contains(waiting, "Signing you in") || !strings.Contains(waiting, `action="/back"`) || !strings.Contains(waiting, `name="way" value="signin"`) {
		t.Fatalf("while it waits the page shows:\n%s", waiting)
	}

	// Back's press ends the request that waits, and so the wait.
	enrollWait = time.Minute
	select {
	case <-reading:
	default:
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		form := url.Values{"name": {"ada"}, "way": {WayPhone}, "proof": {b.proof}}
		req := httptest.NewRequest(http.MethodPost, "http://"+Listen+"/enroll", strings.NewReader(form.Encode())).WithContext(ctx)
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		req.Header.Set("Origin", Origin)
		b.srv.ServeHTTP(httptest.NewRecorder(), req)
	}()
	select {
	case <-reading:
	case <-time.After(10 * time.Second):
		t.Fatal("I approved it read nothing")
	}
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the wait outlived the request that waits")
	}
	if to := b.post("/back", url.Values{"way": {WaySignIn}}).Header().Get("Location"); to != "/?way="+WaySignIn {
		t.Fatalf("Back went to %q", to)
	}
}

// An account kept here under a passphrase returns by its name, then that
// passphrase, asked only once the name is one this computer keeps.
func TestSignIn_AnAccountKeptHereReturnsByItsNameThenItsPassphrase(t *testing.T) {
	_, b, got := signingIn(t, nil)
	p, err := holder.GeneratePassphrase()
	if err != nil {
		t.Fatal(err)
	}
	if got.kept, err = holder.NewSoftware([]byte(p)); err != nil {
		t.Fatal(err)
	}
	refused := b.post("/return", url.Values{"name": {"bob"}})
	if page := b.page(); refused.Header().Get("Location") != "/" || !strings.Contains(page, "Nobody of that name is kept here.") || strings.Contains(page, `type="password"`) {
		t.Fatalf("a name nobody has here is answered %d:\n%s\n%s", refused.Code, body(refused), page)
	}
	if page := b.page(); !strings.Contains(page, `name="name" value="bob"`) {
		t.Fatalf("the @name typed is not in its field after the refusal:\n%s", page)
	}
	asks := func(page string) bool {
		return strings.Contains(page, "Sign in as @ada") && strings.Contains(page, `name="name" value="ada"`) && strings.Contains(page, `name="secret"`)
	}
	if page := body(b.post("/return", url.Values{"name": {" @ada "}})); !asks(page) || strings.Contains(page, `role="status"`) || len(got.opened) != 0 {
		t.Fatalf("her name is answered with:\n%s", page)
	}
	if page := body(b.post("/return", url.Values{"name": {"ada"}, "secret": {otherPassphrase(t, p)}})); !asks(page) ||
		!strings.Contains(page, "That is not this device's PIN or passphrase") || len(got.opened) != 0 {
		t.Fatalf("another passphrase is answered with:\n%s", page)
	}
	b.post("/return", url.Values{"name": {"ada"}, "secret": {p}})
	if len(got.opened) != 1 || got.opened[0] != got.kept || !bytes.Equal(got.key.Public(), got.kept.PublicKey) {
		t.Fatalf("the app was given %+v", got.opened)
	}
}

// One kept under the system's key store returns by its name and the system's
// prompt, with nothing more typed; refused there, the page offers it again.
func TestSignIn_AnAccountKeptUnderTheKeyStoreReturnsByItsNameAndThePrompt(t *testing.T) {
	answer, asked := presence.ErrNotProved, 0
	_, b, got := signingIn(t, byStore(func(string) error { asked++; return answer }))
	var err error
	if got.kept, err = holder.NewWrapped(theStore); err != nil {
		t.Fatal(err)
	}
	page := body(b.post("/return", url.Values{"name": {"ada"}}))
	if asked != 1 || !strings.Contains(page, "did not get your confirmation") || !strings.Contains(page, "Sign in as @ada") ||
		strings.Contains(page, `name="secret"`) || len(got.opened) != 0 {
		t.Fatalf("refused at the prompt, asked %d times:\n%s", asked, page)
	}
	answer = nil
	b.post("/return", url.Values{"name": {"ada"}})
	if asked != 2 || len(got.opened) != 1 || !bytes.Equal(got.key.Public(), got.kept.PublicKey) {
		t.Fatalf("asked %d times, the app was given %+v", asked, got.opened)
	}
}

// A phone's approval signs the account of the name typed in, and no other:
// this computer's key on a stranger's account signs nobody in.
func TestSignIn_AKeyOnAStrangersAccountSignsNobodyIn(t *testing.T) {
	home, b, got := signingIn(t, nil)
	p := b.shown()
	b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
	rec, err := holder.Load(b.record)
	if err != nil {
		t.Fatal(err)
	}
	mine, _, _ := home.account(t, "ada")
	stranger, device, _ := home.account(t, "mallory")
	home.approve(t, stranger, device, rec.PublicKey)
	if _, listed := home.accounts.State(t, stranger).Key(account.Kid(rec.PublicKey)); !listed {
		t.Fatal("the stranger's account does not list the key")
	}
	b.shell.enrollByPage(t.Context(), "ada", 10*time.Millisecond, nil)
	if rec, _ := holder.Load(b.record); rec.Identifier != "" || len(got.opened) != 0 {
		t.Fatalf("%s's key on a stranger's account signed in %q", mine, rec.Identifier)
	}
}

// An approval signs in at once, under the key the person's passphrase made a
// moment ago, from the page it was typed on; any other page leaves the
// account locked, for that passphrase.
func TestSignIn_AnApprovalAsksForThePassphraseNoMore(t *testing.T) {
	for _, typed := range []bool{true, false} {
		home, b, got := signingIn(t, nil)
		p := b.shown()
		b.post("/make", url.Values{"way": {WaySignIn}, "secret": {p}, "again": {p}})
		rec, err := holder.Load(b.record)
		if err != nil {
			t.Fatal(err)
		}
		ada, device, _ := home.account(t, "ada")
		home.approve(t, ada, device, rec.PublicKey)
		if !typed {
			b.proof = ""
		}
		b.post("/enroll", url.Values{"name": {"ada"}})
		switch asks := strings.Contains(b.page(), `action="/unlock"`); {
		case typed && (len(got.opened) != 1 || got.opened[0].Identifier != ada || got.opened[0].Handle != "ada" || !bytes.Equal(got.key.Public(), rec.PublicKey)):
			t.Errorf("approved, the app was given %+v:\n%s", got.opened, b.page())
		case !typed && (len(got.opened) != 0 || !asks):
			t.Errorf("from another page the app was given %+v:\n%s", got.opened, b.page())
		}
	}
}

// Back gives up the key being made and its record, so the first page is
// back and another account never meets that key.
func TestSignIn_AnotherWayGivesUpTheKeyBeingMade(t *testing.T) {
	_, b, _ := signingIn(t, nil)
	p := b.shown()
	b.post("/setup", url.Values{"way": {"new"}, "name": {"ada"}, "secret": {p}, "again": {p}})
	if _, err := os.Stat(b.record); err != nil {
		t.Fatal(err)
	}
	b.post("/back", nil)
	if entries, _ := os.ReadDir(b.dir); len(entries) != 0 {
		t.Fatalf("given up, the folder holds %v", entries)
	}
	if page := b.page(); !strings.Contains(page, "Do you have an @name?") {
		t.Fatalf("after Back:\n%s", page)
	}
}

// The locked account's page opens its key and gives it to the app; its Sign
// out is the app's, and gives up nothing here.
func TestSignIn_TheLockedAccountsPageOpensItOrSignsOut(t *testing.T) {
	home, b, got := signingIn(t, nil)
	p := b.setUp("ada")
	b.post("/saved", nil)
	rec := got.opened[0]
	left := 0
	locked := newBoxAt(t, home, b.dir, home.accounts.URL(), func(c *Config) {
		c.Address, c.SetupToken = "", nil
		c.SignIn = &SignIn{Leave: func() { left++ }, Opened: func(_ context.Context, rec *holder.Record, key *holder.Key) error { got.key = key; return nil }}
	})
	if page := locked.page(); !strings.Contains(page, "Unlock CYFR as @ada") || !strings.Contains(page, `action="/signout"`) ||
		strings.Contains(page, `action="/back"`) {
		t.Fatalf("the locked account's page:\n%s", page)
	}
	got.key = nil
	locked.post("/unlock", url.Values{"secret": {otherPassphrase(t, p)}})
	if got.key != nil {
		t.Fatal("another passphrase opened the key")
	}
	locked.post("/unlock", url.Values{"secret": {p}})
	if got.key == nil || !bytes.Equal(got.key.Public(), rec.PublicKey) {
		t.Fatal("its passphrase did not open the key")
	}
	locked.post("/back", nil)
	locked.post("/signout", nil)
	if _, err := os.Stat(locked.record); err != nil || left != 1 {
		t.Fatalf("signed out %d times, the record %v", left, err)
	}
}

// A box's screen has none of the sign-in's routes.
func TestSignIn_ABoxHasNoneOfItsRoutes(t *testing.T) {
	_, b := aBox(t, func(*Config) {})
	for _, path := range []string{"/window", "/return", "/back", "/signout"} {
		if w := b.post(path, nil); w.Code != http.StatusNotFound {
			t.Errorf("%s answered %d on a box", path, w.Code)
		}
	}
}

// appAt is the app's shell at home, under the key of an account home admits.
func appAt(t *testing.T, edit func(*Config)) (*fakeHome, *box, *holder.Key) {
	t.Helper()
	home, b, got := signingIn(t, byStore(func(string) error { return nil }))
	b.post("/setup", url.Values{"way": {"new"}, "name": {"ada"}})
	b.post("/saved", nil)
	home.mu.Lock()
	home.openDoor = true
	home.mu.Unlock()
	app := newBoxAt(t, home, b.dir, home.accounts.URL(), func(c *Config) {
		byStore(func(string) error { return nil })(c)
		c.Held = got.key
		c.SetupToken = nil
		if edit != nil {
			edit(c)
		}
	})
	return home, app, got.key
}

// A CYFR in the app opens under the key the app holds, with nothing typed,
// and no lock of that CYFR's, the person's or a lost connection's, erases
// it: the same key opens it again.
func TestHeld_ACYFROpensUnderTheAppsKeyAndLeavesItOpen(t *testing.T) {
	var home *fakeHome
	lost := make(chan struct{}, 4)
	home, app, key := appAt(t, func(c *Config) { c.Lost = func() { lost <- struct{}{} } })
	open := func() {
		t.Helper()
		address, err := app.shell.Open(t.Context())
		if err != nil || !strings.HasPrefix(address, home.address()+"/auth/device/complete#") || !app.shell.Unlocked() {
			t.Fatalf("opened at %q, %v", address, err)
		}
		if len(key.Public()) == 0 {
			t.Fatal("the app's key is gone")
		}
	}
	open()
	app.shell.Lock("")
	select {
	case <-lost:
		t.Fatal("a lock was told as a lost connection")
	default:
	}
	open()
	home.closeChannels(1001)
	select {
	case <-lost:
	case <-time.After(10 * time.Second):
		t.Fatal("a lost connection was not told")
	}
	open()
	if n := len(home.hellosSeen()); n != 1 {
		t.Fatalf("the CYFR was introduced %d times", n)
	}
}

// A change is confirmed by the system's prompt, which names it, each time:
// refused there, nothing is signed, and the change stays to be confirmed.
func TestHeld_AChangeIsConfirmedByTheSystemsPrompt(t *testing.T) {
	var asked []string
	var answer error
	home, app, _ := appAt(t, func(c *Config) {
		c.Prove = func(_ context.Context, reason string) error { asked = append(asked, reason); return answer }
	})
	if _, err := app.shell.Open(t.Context()); err != nil {
		t.Fatal(err)
	}
	home.mu.Lock()
	home.pending["cnr_1"] = map[string]any{"operation": "vault.create", "preview": map[string]any{"resource": "github"}}
	home.mu.Unlock()
	page := at(app, "/confirm?ref=cnr_1")
	if !strings.Contains(page, "vault.create github?") || strings.Contains(page, `name="secret"`) {
		t.Fatalf("the confirmation's page:\n%s", page)
	}
	decide := url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}}
	answer = presence.ErrNotProved
	if page := body(app.post("/confirm/decide", decide)); !strings.Contains(page, "did not get your confirmation") || home.heard("confirmation.confirm") {
		t.Fatalf("refused at the prompt:\n%s", page)
	}
	answer = nil
	if page := body(app.post("/confirm/decide", decide)); !strings.Contains(page, "Confirmed on this device") || !home.heard("confirmation.confirm") {
		t.Fatalf("confirmed at the prompt:\n%s", page)
	}
	if len(asked) != 2 || asked[0] != "confirm “vault.create github”" {
		t.Fatalf("the prompt was asked %q", asked)
	}
}

// A change CYFR ships, which this device's own press asked for, is
// confirmed in one step: the page Prism opened shows nothing and sends its
// own Confirm, the system's prompt names the change in the change's own
// words, and the window closes at once, keeping the title the app hides it
// by (tests/fixtures/device_unlock.json, exchange.shell.confirm.one_step).
// Only the CYFR's stored record makes it one: a record it does not say so
// of, or one this device cannot read, is the ordinary page.
func TestHeld_AChangeCYFRShipsIsConfirmedByTheSystemsPromptAlone(t *testing.T) {
	var v struct {
		Exchange struct {
			Shell struct {
				Confirm struct {
					OneStep struct{ Query, Value, Title string } `json:"one_step"`
				} `json:"confirm"`
			} `json:"shell"`
		} `json:"exchange"`
	}
	fixture(t, "device_unlock.json", &v)
	one := v.Exchange.Shell.Confirm.OneStep
	var asked []string
	home, app, _ := appAt(t, func(c *Config) {
		c.Prove = func(_ context.Context, reason string) error { asked = append(asked, reason); return nil }
	})
	if _, err := app.shell.Open(t.Context()); err != nil {
		t.Fatal(err)
	}
	words := map[string]any{"title": "Add the program", "sentence": "It runs on this CYFR as listed.", "labels": map[string]any{}}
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
	if !strings.Contains(page, title) || !strings.Contains(page, "<h1>Confirmed</h1>") || !home.heard("confirmation.confirm") {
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

// A passkey a browser asks for is approved by the system's prompt too, which
// names its code.
func TestHeld_APasskeyIsApprovedByTheSystemsPrompt(t *testing.T) {
	var asked []string
	answer := presence.ErrNotProved
	home, app, _ := appAt(t, func(c *Config) {
		c.Prove = func(_ context.Context, reason string) error { asked = append(asked, reason); return answer }
	})
	if _, err := app.shell.Open(t.Context()); err != nil {
		t.Fatal(err)
	}
	key := newPasskey(t)
	home.mu.Lock()
	home.waiting["pkw_1"] = waitingPasskey("pkw_1", key)
	home.mu.Unlock()
	if page := at(app, "/passkey?ref=pkw_1"); strings.Contains(page, `name="secret"`) {
		t.Fatalf("the passkey's page asks for a PIN:\n%s", page)
	}
	decide := url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}}
	identifier := home.accounts.Holder("ada")
	app.post("/passkey/decide", decide)
	if _, listed := home.accounts.State(t, identifier).Key(key.Kid); listed {
		t.Fatal("refused at the prompt, the passkey was added")
	}
	answer = nil
	app.post("/passkey/decide", decide)
	if _, listed := home.accounts.State(t, identifier).Key(key.Kid); !listed || len(asked) != 2 ||
		asked[1] != "add the passkey "+account.ShortCode(key.Kid)+" to your account" {
		t.Fatalf("approved at the prompt, listed %v, asked %q", listed, asked)
	}
}

// anActionsTime is a request's time, over once the test says so.
type anActionsTime struct {
	context.Context
	over chan struct{}
}

func (a anActionsTime) Done() <-chan struct{} { return a.over }

func (a anActionsTime) Err() error {
	select {
	case <-a.over:
		return context.DeadlineExceeded
	default:
		return nil
	}
}

// The system's prompt, left standing until the time of what asked it is over,
// is said in words, and the same button asks again: the change and the passkey
// shown have not waited too long for that.
func TestHeld_APromptLeftStandingIsSaidAndAsksAgain(t *testing.T) {
	key := newPasskey(t)
	for _, c := range []struct {
		page, button string
		decide       url.Values
		done         func(*fakeHome) bool
	}{
		{"/confirm", "Confirm</button>", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}},
			func(home *fakeHome) bool { return home.heard("confirmation.confirm") }},
		{"/passkey", "Approve</button>", url.Values{"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}},
			func(home *fakeHome) bool {
				_, listed := home.accounts.State(t, home.accounts.Holder("ada")).Key(key.Kid)
				return listed
			}},
	} {
		within := anActionsTime{t.Context(), make(chan struct{})}
		left := true
		var home *fakeHome
		var app *box
		home, app, _ = appAt(t, func(c *Config) {
			c.Prove = func(ctx context.Context, _ string) error {
				if !left {
					return nil
				}
				app.now.Add(int64(confirmWindow))
				close(within.over)
				<-ctx.Done()
				return ctx.Err()
			}
		})
		if _, err := app.shell.Open(t.Context()); err != nil {
			t.Fatal(err)
		}
		home.mu.Lock()
		home.pending["cnr_1"] = map[string]any{"operation": "vault.create", "preview": map[string]any{"resource": "github"}}
		home.waiting["pkw_1"] = waitingPasskey("pkw_1", key)
		home.mu.Unlock()
		at(app, c.page+"?ref="+c.decide.Get("ref"))
		r := httptest.NewRequestWithContext(within, http.MethodPost, "http://"+Listen+c.page+"/decide", strings.NewReader(c.decide.Encode()))
		r.Header.Set("Origin", Origin)
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		w := httptest.NewRecorder()
		app.srv.ServeHTTP(w, r)
		if page := body(w); !strings.Contains(page, "Nobody answered this computer's prompt, so nothing was done.") || strings.Contains(page, "deadline") ||
			!strings.Contains(page, c.button) || c.done(home) {
			t.Errorf("%s, left standing, shows:\n%s", c.page, page)
		}
		left = false
		if page := body(app.post(c.page+"/decide", c.decide)); !c.done(home) {
			t.Errorf("%s, asked again, shows:\n%s", c.page, page)
		}
	}
}

// A window closed at the system's prompt leaves no words for the next one,
// which shows what it was asked for and asks again.
func TestHeld_AWindowClosedAtThePromptLeavesNoWords(t *testing.T) {
	key := newPasskey(t)
	for page, decide := range map[string]url.Values{
		"/confirm": {"ref": {"cnr_1"}, "decision": {"confirm"}},
		"/passkey": {"ref": {"pkw_1"}, "key": {keyDigest(key)}, "decision": {"approve"}},
	} {
		window, closes := context.WithCancel(t.Context())
		home, app, _ := appAt(t, func(c *Config) {
			c.Prove = func(ctx context.Context, _ string) error { closes(); <-ctx.Done(); return ctx.Err() }
		})
		if _, err := app.shell.Open(t.Context()); err != nil {
			t.Fatal(err)
		}
		home.mu.Lock()
		home.pending["cnr_1"] = map[string]any{"operation": "vault.create", "preview": map[string]any{"resource": "github"}}
		home.waiting["pkw_1"] = waitingPasskey("pkw_1", key)
		home.mu.Unlock()
		at(app, page+"?ref="+decide.Get("ref"))
		r := httptest.NewRequestWithContext(window, http.MethodPost, "http://"+Listen+page+"/decide", strings.NewReader(decide.Encode()))
		r.Header.Set("Origin", Origin)
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		app.srv.ServeHTTP(httptest.NewRecorder(), r)
		if window.Err() == nil {
			t.Fatalf("%s: the prompt was never asked", page)
		}
		if next := at(app, page+"?ref="+decide.Get("ref")); strings.Contains(next, `class="notice"`) || !strings.Contains(next, `action="`+page+`/decide"`) {
			t.Errorf("%s, opened again, shows:\n%s", page, next)
		}
	}
}

// Prism's Lock locks the app where the app says what it does, not the CYFR's
// shell alone.
func TestHeld_PrismsLockIsTheApps(t *testing.T) {
	_, app, _ := appAt(t, nil)
	if _, err := app.shell.Open(t.Context()); err != nil {
		t.Fatal(err)
	}
	said := ""
	app.srv.Lock = func(why string) { said = why }
	if w := app.do(http.MethodGet, "/lock", "", nil); w.Code != http.StatusSeeOther || said != "Locked." || !app.shell.Unlocked() {
		t.Fatalf("Prism's Lock answered %d, told the app %q", w.Code, said)
	}
}

// The pages' style is the one given, allowed by its hash alone.
func TestStyle_IsTheOneGiven(t *testing.T) {
	_, b, _ := signingIn(t, func(c *Config) { c.Style = "body{color:red}main>p{margin:0}" })
	w := b.do(http.MethodGet, "/", "", nil)
	if page := w.Body.String(); !strings.Contains(page, "<style>body{color:red}main>p{margin:0}</style>") ||
		!strings.Contains(w.Header().Get("Content-Security-Policy"), "style-src "+hash("body{color:red}main>p{margin:0}")+";") {
		t.Fatalf("%s\n%s", w.Header().Get("Content-Security-Policy"), page)
	}
	if b.srv.homeOrigin() != "" || strings.Contains(w.Header().Get("Content-Security-Policy"), "://") {
		t.Fatalf("a sign-in names an origin of a CYFR's: %s", w.Header().Get("Content-Security-Policy"))
	}
}
