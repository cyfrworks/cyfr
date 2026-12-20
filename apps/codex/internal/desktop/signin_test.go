// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"html"
	"io"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/account/accounttest"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/shell"
)

// person is an account at a test's account service, with a key of theirs
// that changes it, as their passkey does, and its recovery code.
type person struct {
	identifier string
	key        ed25519.PrivateKey
	code       string
}

// signingApp is the app over the account service accounts, nobody signed in
// but whom dir says, its key under the system's key store unless typed.
func signingApp(t *testing.T, accounts *accounttest.Service, dir string, typed bool) *app {
	t.Helper()
	standInForOpening(t)
	a := &app{sent: make(chan Message, 64), toldList: make(chan Message, 64)}
	a.directory.Store(accounts.URL())
	a.Service = &Service{
		Token: "the-run-token", ReadToken: "the-read-token", Accounts: Accounts(filepath.Join(dir, "app")), Directory: accounts.URL(),
		Client: &http.Client{}, DisplayName: "laptop", Passkeys: !typed,
		Tell: func(m Message) {
			if m.Type == TypeHome {
				a.proposed.Store(m.Attempt)
			}
			if m.Type == TypeListed || m.Type == TypeUnlisted {
				a.toldList <- m
				return
			}
			a.sent <- m
		},
		Discover: func(context.Context, *http.Client, string) (account.Discovered, error) {
			a.discovered.Add(1)
			return account.Discovered{Directory: a.directory.Load().(string)}, nil
		},
		Shell: func(c *shell.Config) {
			c.Chip = func() bool { return false }
			c.Prove = func(context.Context, string) error { return nil }
		},
	}
	if !typed {
		a.Wrap, a.Prompt = testStore, true
	}
	if err := os.MkdirAll(string(a.Accounts), 0o700); err != nil {
		t.Fatal(err)
	}
	a.Start()
	t.Cleanup(a.End)
	return a
}

// person makes an account named name at accounts.
func newPerson(t *testing.T, accounts *accounttest.Service, name string) person {
	t.Helper()
	_, key, _ := ed25519.GenerateKey(nil)
	c, err := account.Directory{URL: accounts.URL()}.Config(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	now := func() int64 { return time.Now().UnixMilli() }
	a, secret, recovery, err := account.Begin(c, name, "", key.Public().(ed25519.PublicKey), now())
	if err == nil {
		err = account.Submit(t.Context(), &a, recovery, now, nil, func(account.Attempt) error { return nil })
	}
	if err != nil {
		t.Fatal(err)
	}
	code, err := account.EncodeRecoveryCode(a.Identifier, secret)
	if err != nil {
		t.Fatal(err)
	}
	return person{identifier: a.Identifier, key: key, code: code}
}

// add puts pub on p's account.
func (p person) add(t *testing.T, accounts *accounttest.Service, pub []byte) {
	t.Helper()
	if err := account.Approve(t.Context(), account.Directory{URL: accounts.URL()}, p.identifier, p.key.Public().(ed25519.PublicKey),
		func(m []byte) []byte { return ed25519.Sign(p.key, m) }, account.DeviceKey(pub), time.Now().UnixMilli()); err != nil {
		t.Fatal(err)
	}
}

// remove takes the key pub off p's account, as Remove on another device does.
func (p person) remove(t *testing.T, accounts *accounttest.Service, pub []byte) {
	t.Helper()
	entry, err := account.SignedBy(account.Next(accounts.State(t, p.identifier), "remove_key", map[string]any{"kid": account.Kid(pub)},
		time.Now().UnixMilli(), account.Kid(p.key.Public().(ed25519.PublicKey))), func(m []byte) []byte { return ed25519.Sign(p.key, m) })
	if err != nil {
		t.Fatal(err)
	}
	accounts.Append(t, p.identifier, entry)
}

// signInTyped signs p in by their recovery code where this computer's key is
// under a passphrase, and answers the passphrase.
func (a *app) signInTyped(t *testing.T, accounts *accounttest.Service, p person) string {
	t.Helper()
	passphrase, proof := a.typedFirst(t)
	a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {p.code}, "proof": {proof}})
	if m := a.next(t); m.Type != TypeSignedIn {
		t.Fatalf("main heard %+v: %s", m, a.page())
	}
	return passphrase
}

// typedFirst types the new passphrase the sign-in asks first where this
// computer's key is under one, as the page shows it: answers it, and the
// proof the page holds from then on.
func (a *app) typedFirst(t *testing.T) (passphrase, proof string) {
	t.Helper()
	m := shownPassphrase.FindStringSubmatch(a.press("/passphrase", url.Values{"way": {shell.WaySignIn}}).Body.String())
	if m == nil {
		t.Fatal("no passphrase was shown")
	}
	made := a.press("/make", url.Values{"way": {shell.WaySignIn}, "secret": {m[1]}, "again": {m[1]}}).Body.String()
	p := proofShape.FindStringSubmatch(made)
	if p == nil {
		t.Fatalf("the key made hands the page no proof:\n%s", made)
	}
	return m[1], p[1]
}

// slowly has the app's every request whose path holds part wait, once the
// test calls hold, until it calls what hold answers.
func (a *app) slowly(part string) (hold func() (release func())) {
	var until atomic.Pointer[chan struct{}]
	a.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		if wait := until.Load(); wait != nil && strings.Contains(r.URL.Path, part) {
			<-*wait
		}
		return http.DefaultTransport.RoundTrip(r)
	})}
	a.signInPages(nil, "")
	return func() func() {
		wait := make(chan struct{})
		until.Store(&wait)
		return func() { close(wait) }
	}
}

// press posts a form of the sign-in's pages.
func (a *app) press(path string, fields url.Values) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodPost, "http://"+shell.Listen+path, strings.NewReader(fields.Encode()))
	r.Host = shell.Listen
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	return w
}

// ways presses Yes, sign in, as a person does before any way in: under the
// system's key store it answers the proof the ways in carry, and "" where the
// key is under a passphrase, whose making issues it.
func (a *app) ways(t *testing.T) string {
	t.Helper()
	if p := proofShape.FindStringSubmatch(a.press("/ways", nil).Body.String()); p != nil {
		return p[1]
	}
	return ""
}

// window presses Use your passkey, on the ways in pressed a moment ago unless
// fields carry a proof, and answers what the passkey's page was opened with.
func (a *app) window(t *testing.T, fields url.Values) (Message, url.Values) {
	t.Helper()
	if fields == nil {
		fields = url.Values{}
	}
	if !fields.Has("proof") {
		fields.Set("proof", a.ways(t))
	}
	fields.Set("way", shell.WaySignIn)
	a.press("/window", fields)
	m := a.next(t)
	if m.Type != TypeAccount || m.ID == 0 || !strings.HasPrefix(m.URL, a.Directory+"/account/add#") {
		t.Fatalf("main heard %+v, not a passkey's page to open: %s", m, a.get("/").Body)
	}
	_, fragment, _ := strings.Cut(m.URL, "#")
	asked, err := url.ParseQuery(fragment)
	if err != nil {
		t.Fatal(err)
	}
	return m, asked
}

// answerAs is the account page's part once p proved themselves there: a key
// known here that their account lists answers, else the key offered is put
// on it. It answers the fragment the page ends at.
func (p person) answerAs(t *testing.T, accounts *accounttest.Service, asked url.Values) string {
	t.Helper()
	pub, _ := account.UnB64(asked.Get("key"), 32, 32)
	kid := account.Kid(pub)
	state := accounts.State(t, p.identifier)
	for _, known := range strings.Split(asked.Get("known"), ",") {
		if _, listed := state.Key(known); listed {
			return "done=" + p.identifier + "&kid=" + known + "&attempt=" + asked.Get("attempt")
		}
	}
	p.add(t, accounts, pub)
	return "done=" + p.identifier + "&kid=" + kid + "&attempt=" + asked.Get("attempt")
}

// signInBy signs p in through the passkey's page.
func (a *app) signInBy(t *testing.T, accounts *accounttest.Service, p person) url.Values {
	t.Helper()
	m, asked := a.window(t, nil)
	a.AccountDone(m.ID, p.answerAs(t, accounts, asked))
	if m := a.next(t); m.Type != TypeSignedIn || m.Rail != a.RailURL() {
		t.Fatalf("main heard %+v, not that %s signed in: %s", m, p.identifier, a.get("/").Body)
	}
	return asked
}

// none is the passkey's page's ending with no passkey used, for the attempt
// asked.
func none(asked url.Values) string { return "none&attempt=" + asked.Get("attempt") }

// page is what the app's content shows with no CYFR open, as a person reads
// its words.
func (a *app) page() string {
	return html.UnescapeString(handleSpan.ReplaceAllString(a.get("/").Body.String(), "$1"))
}

// handleSpan is an @name the pages keep on one line (shell's handles):
// page reads the sentence around it as it reads.
var handleSpan = regexp.MustCompile(`<span class="handle">([^<]*)</span>`)

// refusedOn waits for a sign-in that came to nothing, which main is told as
// that and no sign-out, and answers its page.
func (a *app) refusedOn(t *testing.T) string {
	t.Helper()
	if m := a.next(t); m.Type != TypeNotSignedIn {
		t.Fatalf("main heard %+v", m)
	}
	if a.account() != nil {
		t.Fatal("somebody is signed in")
	}
	return a.page()
}

// open opens the CYFR at home, as the person's press of it or the chooser's
// own does.
func (a *app) open(t *testing.T, home string) {
	t.Helper()
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	if m := a.next(t); m.Type != TypeHome || m.Home != home {
		t.Fatalf("main heard %+v", m)
	}
	a.ready(home)
	a.opened(t, home)
	if got := answered(t, done); got.Error != "" {
		t.Fatalf("answered %+v", got)
	}
}

func (a *app) listed() []string {
	homes := []string{}
	for _, c := range a.railNow().CYFRs {
		homes = append(homes, c.Home)
	}
	return homes
}

// erased is whether key signs nothing any more: an erased key panics.
func erased(key *holder.Key) (gone bool) {
	defer func() { gone = recover() != nil }()
	key.Sign([]byte("x"))
	return false
}

func currentOf(t *testing.T, a *app) string {
	t.Helper()
	raw, err := os.ReadFile(a.Accounts.currentFile())
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(raw))
}

// A recovery code, drawn with a break allowed after each group's hyphen
// (shell's groups), breaks only there, in the app's style and a box
// screen's: never inside a group.
func TestARecoveryCodeBreaksOnlyBetweenItsGroups(t *testing.T) {
	for name, css := range map[string]string{"the app": deviceCSS, "a box's screen": screenCSS} {
		if !strings.Contains(css, ".code.groups{word-break:normal;overflow-wrap:normal}") {
			t.Errorf("%s's style breaks a recovery code inside a group", name)
		}
	}
}

// What the account service's page is opened with and what it ends at are the
// contract's, which its own tests read too.
func TestThePasskeysPageContract(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "app_sign_in.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Opens []struct {
			Name, Attempt, Key, Fragment string
			Known                        []string
		} `json:"opens"`
		Dones []struct{ Name, Identifier, Kid, Attempt, Fragment string } `json:"dones"`
		Nones []struct{ Name, Attempt, Fragment string }                  `json:"nones"`
	}
	if err := json.Unmarshal(raw, &v); err != nil || len(v.Opens) == 0 || len(v.Dones) == 0 || len(v.Nones) == 0 {
		t.Fatalf("the contract reads as %d opens, %d dones and %d nones (%v)", len(v.Opens), len(v.Dones), len(v.Nones), err)
	}
	for _, c := range v.Nones {
		if attempt, ok := noneFragment(c.Fragment); !ok || attempt != c.Attempt {
			t.Errorf("%s: read as %q %v", c.Name, attempt, ok)
		}
		if _, _, _, ok := doneFragment(c.Fragment); ok {
			t.Errorf("%s: read as a done", c.Name)
		}
	}
	for _, c := range v.Opens {
		pub, _ := account.UnB64(c.Key, 32, 32)
		if got := openFragment(c.Attempt, pub, c.Known); got != c.Fragment {
			t.Errorf("%s: opened with\n%s\nwant\n%s", c.Name, got, c.Fragment)
		}
	}
	for _, c := range v.Dones {
		if identifier, kid, attempt, ok := doneFragment(c.Fragment); !ok || identifier != c.Identifier || kid != c.Kid || attempt != c.Attempt {
			t.Errorf("%s: read as %q %q %q %v", c.Name, identifier, kid, attempt, ok)
		}
	}
	for _, not := range []string{"", "done=per_x&kid=sha256:y&attempt=z", v.Dones[0].Fragment + "&more=1", v.Dones[0].Fragment + "&kid=" + v.Dones[0].Kid,
		v.Opens[0].Fragment} {
		if _, _, _, ok := doneFragment(not); ok {
			t.Errorf("%q was read as a page's end", not)
		}
		if _, ok := noneFragment(not); ok {
			t.Errorf("%q was read as no passkey used", not)
		}
	}
	for _, not := range []string{"none", "none=x&attempt=" + v.Nones[0].Attempt, v.Nones[0].Fragment + "&more=1", "attempt=" + v.Nones[0].Attempt} {
		if _, ok := noneFragment(not); ok {
			t.Errorf("%q was read as no passkey used", not)
		}
	}
}

// The recovery code typed on the app's own page signs its account in under a
// key of this computer's: the key offered is added, or, signed in before,
// the key kept here answers and nothing is added. A code that signs nobody
// in is said on that page, and main hears nothing.
func TestTheRecoveryCodeSignsInOnTheAppsOwnPage(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	last := ada.code[len(ada.code)-1:]
	typo := ada.code[:len(ada.code)-1] + map[bool]string{true: "Y", false: "X"}[last == "X"]
	if at := a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {typo}, "proof": {a.ways(t)}}).Header().Get("Location"); at != "/?way=signin" {
		t.Fatalf("a code with a typo went to %q", at)
	}
	a.quiet(t)
	if page := html.UnescapeString(a.get("/?way=signin").Body.String()); !strings.Contains(page, "That recovery code has a typo.") || a.account() != nil {
		t.Fatalf("a code with a typo:\n%s", page)
	}
	keys := len(accounts.State(t, ada.identifier).Keys)
	a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {ada.code}})
	a.quiet(t)
	if a.account() != nil || len(accounts.State(t, ada.identifier).Keys) != keys {
		t.Fatal("a code sent without the page's proof signed in")
	}
	a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {ada.code}, "proof": {a.ways(t)}})
	if m := a.next(t); m.Type != TypeSignedIn || a.account().rec.Handle != "ada" || currentOf(t, a) != ada.identifier {
		t.Fatalf("main heard %+v", m)
	}
	kept := a.account().rec.PublicKey
	if listed, ok := accounts.State(t, ada.identifier).Key(account.Kid(kept)); !ok || listed.Kind != "device" ||
		len(accounts.State(t, ada.identifier).Keys) != keys+1 {
		t.Fatal("the account does not list this computer's key alone more")
	}
	a.SignOut()
	a.next(t)
	a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {ada.code}, "proof": {a.ways(t)}})
	if m := a.next(t); m.Type != TypeSignedIn || !bytes.Equal(a.account().rec.PublicKey, kept) ||
		len(accounts.State(t, ada.identifier).Keys) != keys+1 {
		t.Fatalf("signed in again, main heard %+v, under the key kept %v", m, bytes.Equal(a.account().rec.PublicKey, kept))
	}
}

// Signed in once, by the passkey's page, the app holds one key: every CYFR
// in it opens under that same open key, the next one, one whose connection
// was lost and one come back to, with nothing asked and nothing opened again.
func TestOneSignInOpensEveryCYFR(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	if a.Ready().Rail != "" || !strings.Contains(a.page(), "Do you have an @name?") {
		t.Fatalf("with nobody signed in, ready is %+v", a.Ready())
	}
	var mu sync.Mutex
	var under []*holder.Key
	var shells []*shell.Config
	was := a.Shell
	a.Shell = func(c *shell.Config) {
		was(c)
		if c.SignIn == nil {
			mu.Lock()
			under, shells = append(under, c.Held), append(shells, c)
			mu.Unlock()
		}
	}
	a.signInBy(t, accounts, ada)
	if got := a.railNow(); got.Account != "@ada" || len(got.CYFRs) != 0 || currentOf(t, a) != ada.identifier {
		t.Fatalf("signed in, the rail shows %+v and current is %q", got, currentOf(t, a))
	}
	key := a.account().key
	const one, two = "https://one.example.com", "https://two.example.com"
	a.open(t, one)
	a.Leave(1)
	if m, left := a.next(t), a.next(t); m.Type != TypeLocked || left.Type != TypeLeft {
		t.Fatalf("leaving said %+v, %+v", m, left)
	}
	a.open(t, two)
	// The connection lost, as its shell tells it: the app lets go of that
	// CYFR, whose chooser opens it again by itself.
	shells[1].Restart()
	shells[1].Lost()
	if m := a.next(t); m.Type != TypeLocked || m.Home != "" {
		t.Fatalf("a lost connection said %+v", m)
	}
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got.Resume != two {
		t.Fatalf("after a lost connection the chooser shows %+v", got)
	}
	a.open(t, two)
	if len(under) != 3 || slices.ContainsFunc(under, func(k *holder.Key) bool { return k != key }) || len(key.Public()) == 0 {
		t.Fatalf("%d CYFRs opened, not all under the one key open", len(under))
	}
	a.quiet(t)
}

// Signing out forgets who was signed in before anything else, shows nothing
// of them, and stays so at the next start; the same account's return brings
// every CYFR back by the key this computer kept, and another account's sees
// none.
func TestSigningOutHidesEverythingUntilTheSameAccountReturns(t *testing.T) {
	accounts, dir := accounttest.New(t), t.TempDir()
	ada, bob := newPerson(t, accounts, "ada"), newPerson(t, accounts, "bob")
	a := signingApp(t, accounts, dir, false)
	first := a.signInBy(t, accounts, ada)
	const one, two = "https://one.example.com", "https://two.example.com"
	for _, home := range []string{one, two} {
		a.open(t, home)
		a.Leave(1)
		a.next(t)
		a.next(t)
	}
	key := a.account().key
	a.SignOut()
	if m := a.next(t); m.Type != TypeSignedOut {
		t.Fatalf("main heard %+v", m)
	}
	if currentOf(t, a) != "" || len(a.listed()) != 0 || a.railNow().Account != "" {
		t.Fatalf("signed out, current is %q and the rail shows %+v", currentOf(t, a), a.railNow())
	}
	if w := a.request(t.Context(), "/bootstrap/connect", map[string]string{"address": one}, nil); w.Code == http.StatusOK {
		t.Fatalf("signed out, the chooser answered %s", w.Body)
	}
	a.retiring.Wait()
	if !erased(key) {
		t.Fatal("the key is still open")
	}

	// Started again, nobody is signed in.
	a.End()
	a = signingApp(t, accounts, dir, false)
	if a.Ready().Rail != "" || len(a.listed()) != 0 {
		t.Fatalf("the next start is signed in: %+v, %v", a.Ready(), a.listed())
	}

	// Another account sees none of it.
	a.signInBy(t, accounts, bob)
	if got := a.railNow(); got.Account != "@bob" || len(got.CYFRs) != 0 {
		t.Fatalf("another account is shown %+v", got)
	}
	a.SignOut()
	a.next(t)

	// The same account's is all back, under the key kept here: its page was
	// offered another, and the kept one answered.
	again := a.signInBy(t, accounts, ada)
	if got := a.listed(); !slices.Equal(got, []string{one, two}) {
		t.Fatalf("the account's return shows %v", got)
	}
	if again.Get("key") == first.Get("key") || len(strings.Split(again.Get("known"), ",")) != 2 ||
		account.B64(a.account().rec.PublicKey) != first.Get("key") {
		t.Fatalf("returned under %s, offered %s, knowing %s", account.B64(a.account().rec.PublicKey), again.Get("key"), again.Get("known"))
	}
	if n := len(accounts.State(t, ada.identifier).Keys); n != 2 {
		t.Fatalf("the account lists %d keys, its own and this computer's", n)
	}
}

// A passkey's page that ended with no passkey used after its key landed on
// A's account: A's next sign-in and B's after it are each offered a key of
// their own, and no key is ever on two accounts.
func TestAnAttemptsKeyNeverReachesASecondAccount(t *testing.T) {
	accounts := accounttest.New(t)
	ada, bob := newPerson(t, accounts, "ada"), newPerson(t, accounts, "bob")
	a := signingApp(t, accounts, t.TempDir(), false)
	m, asked := a.window(t, nil)
	late := ada.answerAs(t, accounts, asked)
	a.AccountDone(m.ID, none(asked))
	a.refusedOn(t)
	a.AccountDone(m.ID, late) // its done, arriving after the page ended
	a.quiet(t)
	if a.account() != nil || currentOf(t, a) != "" {
		t.Fatal("a page that ended with no passkey signed somebody in")
	}
	second := a.signInBy(t, accounts, ada)
	a.SignOut()
	a.next(t)
	third := a.signInBy(t, accounts, bob)
	offered := []string{asked.Get("key"), second.Get("key"), third.Get("key")}
	if offered[0] == offered[1] || offered[1] == offered[2] || offered[0] == offered[2] {
		t.Fatalf("offered %v", offered)
	}
	for _, key := range accounts.State(t, ada.identifier).Keys {
		if _, shared := accounts.State(t, bob.identifier).Key(key.Kid); shared {
			t.Fatalf("%s is on two accounts", key.Kid)
		}
	}
}

// Only the live attempt's own answer signs anyone in, once, and only as the
// account whose log lists the key named.
func TestOnlyTheLiveAttemptsAnswerSignsIn(t *testing.T) {
	accounts := accounttest.New(t)
	ada, mallory := newPerson(t, accounts, "ada"), newPerson(t, accounts, "mallory")
	dir := t.TempDir()
	a := signingApp(t, accounts, dir, false)

	// An answer to the attempt before, word for word.
	_, before := a.window(t, nil)
	old := ada.answerAs(t, accounts, before)
	m, asked := a.window(t, nil)
	a.AccountDone(m.ID-1, old)
	a.quiet(t)
	a.AccountDone(m.ID, old)
	if page := a.refusedOn(t); !strings.Contains(page, "did not ask for") {
		t.Fatalf("an answer to another attempt:\n%s", page)
	}

	// An answer no account's log bears out.
	m, asked = a.window(t, nil)
	pub, _ := account.UnB64(asked.Get("key"), 32, 32)
	a.AccountDone(m.ID, "done="+ada.identifier+"&kid="+account.Kid(pub)+"&attempt="+asked.Get("attempt"))
	if page := a.refusedOn(t); !strings.Contains(page, "does not list this computer's key") {
		t.Fatalf("an answer the log does not bear out:\n%s", page)
	}

	// The log alone, with no answer: a stranger puts this computer's offered
	// key on their own account, and nobody is signed in.
	m, asked = a.window(t, nil)
	pub, _ = account.UnB64(asked.Get("key"), 32, 32)
	mallory.add(t, accounts, pub)
	a.AccountDone(m.ID, none(asked))
	a.refusedOn(t)
	if a.account() != nil {
		t.Fatal("a log alone signed somebody in")
	}

	// No passkey used, for another attempt.
	m, asked = a.window(t, nil)
	a.AccountDone(m.ID, none(before))
	if page := a.refusedOn(t); !strings.Contains(page, "did not ask for") {
		t.Fatalf("another attempt's no passkey:\n%s", page)
	}

	// A known key answers only for the account whose folder holds it: ada's,
	// put on mallory's account too, signs nobody in as mallory.
	a.signInBy(t, accounts, ada)
	kept := a.account().rec.PublicKey
	a.SignOut()
	a.next(t)
	mallory.add(t, accounts, kept)
	m, asked = a.window(t, nil)
	a.AccountDone(m.ID, mallory.answerAs(t, accounts, asked))
	if page := a.refusedOn(t); !strings.Contains(page, "did not ask for") || currentOf(t, a) != "" {
		t.Fatalf("ada's key on mallory's account:\n%s", page)
	}
	if _, err := os.Stat(a.Accounts.folder(mallory.identifier)); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("mallory has a folder here (%v)", err)
	}
}

// An account service this computer does not reach opens no window, and says
// so on the page.
func TestAnAccountServiceOutOfReachOpensNoWindow(t *testing.T) {
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	accounts.Down = true
	a.press("/window", url.Values{"way": {shell.WaySignIn}, "proof": {a.ways(t)}})
	a.quiet(t)
	if page := a.page(); !strings.Contains(page, "could not be reached at "+accounts.URL()) {
		t.Fatalf("the page says nothing of it:\n%s", page)
	}
}

// A fresh key for an account kept here takes its last one's place, and every
// CYFR of its list is to admit it anew, its link and name kept.
func TestAFreshKeyForAKeptAccountKeepsItsCYFRs(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, ada)
	const one = "https://one.example.com"
	a.open(t, one)
	homes := a.homes()
	if err := homes.Update(func(l *shell.HomeList) bool {
		rec := l.Homes[one]
		rec.ClientID, rec.Certificate, rec.Name = "pcl_1", json.RawMessage(`{}`), "Work"
		l.Homes[one] = rec
		return true
	}); err != nil {
		t.Fatal(err)
	}
	before := a.account().rec.PublicKey
	a.SignOut()
	a.next(t)
	a.retiring.Wait()
	// The key store opens the kept key no more, so it is offered to nobody.
	a.Wrap = bytes.Repeat([]byte{9}, holder.WrapSize)
	a.signInPages(nil, "")
	asked := a.signInBy(t, accounts, ada)
	list, err := a.homes().Load()
	if err != nil {
		t.Fatal(err)
	}
	if rec := list.Homes[one]; asked.Get("known") != "" || rec.ClientID != "" || rec.Certificate != nil || rec.Name != "Work" ||
		bytes.Equal(a.account().rec.PublicKey, before) {
		t.Fatalf("known %q, the CYFR kept as %+v", asked.Get("known"), rec)
	}
}

// Lock closes the app to the account that stays signed in: the key is
// erased, nothing of its CYFRs shows, and the system's prompt opens it again.
func TestALockAsksAgainAndKeepsTheAccountSignedIn(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, ada)
	a.open(t, "https://one.example.com")
	asked := 0
	was := a.Shell
	a.Shell = func(c *shell.Config) {
		was(c)
		c.Prove = func(context.Context, string) error { asked++; return nil }
	}
	a.Lock("Locked.")
	if m := a.next(t); m.Type != TypeSignedOut || a.account() != nil || currentOf(t, a) != ada.identifier {
		t.Fatalf("a lock said %+v, current %q", m, currentOf(t, a))
	}
	if page := a.page(); !strings.Contains(page, "Unlock CYFR as @ada") || strings.Contains(page, `name="secret"`) {
		t.Fatalf("the locked app shows:\n%s", page)
	}
	a.press("/unlock", nil)
	if m := a.next(t); m.Type != TypeSignedIn || asked != 1 || a.railNow().Account != "@ada" {
		t.Fatalf("unlocked with %d prompts, main heard %+v", asked, m)
	}
	a.quiet(t)
}

var (
	shownPassphrase   = regexp.MustCompile(`<p class="code">([a-z ]+)</p>`)
	shownRecoveryCode = regexp.MustCompile(`<p class="code groups">((?:[^<]+-<wbr>)*[^<]+)</p>`)
)

// Where the key is under a PIN or a passphrase, the passkey's page is offered
// the one made under what was typed first, the next start asks for it once,
// and a signed-out account returns by its name and it.
func TestAKeyUnderAPassphraseIsAskedForOnceAtEachStart(t *testing.T) {
	accounts, dir := accounttest.New(t), t.TempDir()
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, dir, true)
	a.Passkeys = true
	a.signInPages(nil, "")
	passphrase, proof := a.typedFirst(t)
	msg, asked := a.window(t, url.Values{"proof": {proof}})
	if asked.Get("known") != "" {
		t.Fatalf("a key nothing opened was named: %s", asked.Get("known"))
	}
	a.AccountDone(msg.ID, ada.answerAs(t, accounts, asked))
	if m := a.next(t); m.Type != TypeSignedIn {
		t.Fatalf("main heard %+v", m)
	}
	a.open(t, "https://one.example.com")
	a.End()

	a = signingApp(t, accounts, dir, true)
	if a.Ready().Rail != "" || len(a.listed()) != 0 || !strings.Contains(a.page(), "Unlock CYFR as @ada") {
		t.Fatalf("before its passphrase the next start shows %v", a.listed())
	}
	a.press("/unlock", url.Values{"secret": {passphrase}})
	if m := a.next(t); m.Type != TypeSignedIn || len(a.listed()) != 1 {
		t.Fatalf("main heard %+v, listed %v", m, a.listed())
	}
	a.SignOut()
	a.next(t)
	if page := a.page(); !strings.Contains(page, `action="/return"`) || strings.Contains(page, "ada") {
		t.Fatalf("signed out, the page names who was here, or offers no return:\n%s", page)
	}
	a.press("/return", url.Values{"name": {"bob"}, "secret": {passphrase}})
	a.quiet(t)
	a.press("/return", url.Values{"name": {"ada"}, "secret": {passphrase}})
	if m := a.next(t); m.Type != TypeSignedIn || len(a.listed()) != 1 {
		t.Fatalf("main heard %+v, listed %v: %s", m, a.listed(), a.get("/").Body)
	}
}

// The folder's word is read at every CYFR opened: an account it no longer
// names is signed out, and opens nothing.
func TestEveryCYFROpenedReadsWhoIsSignedIn(t *testing.T) {
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, newPerson(t, accounts, "ada"))
	if err := os.Remove(a.Accounts.currentFile()); err != nil {
		t.Fatal(err)
	}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": "one.example.com"}); got.Error == "" {
		t.Fatalf("answered %+v", got)
	}
	if m := a.next(t); m.Type != TypeSignedOut || a.discovered.Load() != 0 {
		t.Fatalf("main heard %+v, %d CYFRs read", m, a.discovered.Load())
	}
}

// A key its account lists no more, removed under Devices, signs the app out
// at the first CYFR that refuses it; a CYFR that only does not answer does
// not.
func TestAKeyTakenOffItsAccountSignsTheAppOut(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, ada)
	fails := shell.ErrUnavailable
	openAt = func(*shell.Shell, context.Context) (string, error) { return "", fails }
	try := func() answer {
		t.Helper()
		done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "one.example.com"})
		a.next(t)
		a.ready("https://one.example.com")
		return answered(t, done)
	}
	if got := try(); !got.Retry || a.account() == nil {
		t.Fatalf("a CYFR that does not answer: %+v", got)
	}
	fails = shell.ErrRevoked
	if got := try(); got.Retry || got.Error == "" || a.account() == nil {
		t.Fatalf("a CYFR that refuses a listed key: %+v", got)
	}
	ada.remove(t, accounts, a.account().rec.PublicKey)
	try()
	if m := a.next(t); m.Type != TypeSignedOut || a.account() != nil {
		t.Fatalf("main heard %+v", m)
	}
	if page := a.page(); !strings.Contains(page, "no longer lists this computer") || strings.Contains(page, `action="/return"`) ||
		!strings.Contains(page, "Yes, sign in") || currentOf(t, a) != "" {
		t.Fatalf("a key its account lists no more:\n%s", page)
	}
}

// A key taken off its account while nobody was signed in returns nobody: the
// account's log is read first, before anything is asked, the person is told
// and shown the other ways, and the key is offered no more. Their CYFRs are
// back once they sign in another way.
func TestAKeyTakenOffItsAccountReturnsNobody(t *testing.T) {
	for _, typed := range []bool{false, true} {
		accounts := accounttest.New(t)
		ada := newPerson(t, accounts, "ada")
		a := signingApp(t, accounts, t.TempDir(), typed)
		prompts, secret := 0, ""
		was := a.Shell
		a.Shell = func(c *shell.Config) {
			was(c)
			c.Prove = func(context.Context, string) error { prompts++; return nil }
		}
		if typed {
			secret = a.signInTyped(t, accounts, ada)
		} else {
			a.signInBy(t, accounts, ada)
		}
		a.open(t, "https://one.example.com")
		pub := a.account().rec.PublicKey
		a.SignOut()
		a.next(t)
		ada.remove(t, accounts, pub)
		for i, fields := range []url.Values{{"name": {"ada"}}, {"name": {"ada"}, "secret": {secret}}} {
			a.press("/return", fields)
			a.quiet(t)
			if a.account() != nil || prompts != 0 {
				t.Fatalf("typed %v: the removed key signed ada in, or was asked for %d times", typed, prompts)
			}
			page := a.page()
			if strings.Contains(page, `action="/return"`) || !strings.Contains(page, "Yes, sign in") {
				t.Fatalf("typed %v: the removed key is still offered, or no other way is:\n%s", typed, page)
			}
			if i == 0 && !strings.Contains(page, errTakenOff.Error()) {
				t.Fatalf("typed %v: the person is not told:\n%s", typed, page)
			}
		}
		if typed {
			a.signInTyped(t, accounts, ada)
		} else {
			a.signInBy(t, accounts, ada)
		}
		if got := a.listed(); len(got) != 1 {
			t.Fatalf("typed %v: signed in another way, ada's CYFRs are %v", typed, got)
		}
	}
}

// older has the app's account service answer p's log, once the test calls on,
// as it stands now.
func (a *app) older(t *testing.T, accounts *accounttest.Service, p person) (on func(bool)) {
	t.Helper()
	log := "/directory/v1/" + p.identifier
	resp, err := http.Get(accounts.URL() + log + "?after=-1")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("the log answered %d, %v", resp.StatusCode, err)
	}
	return a.logAnswers(log, http.StatusOK, string(body))
}

// logAnswers has the app's account service answer status and body to a read
// of the log at path while on is true.
func (a *app) logAnswers(path string, status int, body string) (on func(bool)) {
	var is atomic.Bool
	a.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		if is.Load() && r.URL.Path == path {
			return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"application/json"}},
				Body: io.NopCloser(strings.NewReader(body)), Request: r}, nil
		}
		return http.DefaultTransport.RoundTrip(r)
	})}
	a.signInPages(nil, "")
	return is.Store
}

// A log that never held this computer's key, as an older copy of it does not,
// shows nothing of that key: it is deleted neither by a CYFR's refusal nor by
// the account's return, which goes on.
func TestALogThatNeverHeldTheKeyDeletesNothing(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	older := a.older(t, accounts, ada)
	a.signInBy(t, accounts, ada)
	pub := a.account().rec.PublicKey
	older(true)
	openAt = func(*shell.Shell, context.Context) (string, error) { return "", shell.ErrRevoked }
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "one.example.com"})
	a.next(t)
	a.ready("https://one.example.com")
	if got := answered(t, done); got.Error == "" || a.account() == nil {
		t.Fatalf("a CYFR refused the key, which the log read never held: %+v", got)
	}
	a.SignOut()
	a.next(t)
	a.press("/return", url.Values{"name": {"ada"}})
	if m := a.next(t); m.Type != TypeSignedIn || !bytes.Equal(a.account().rec.PublicKey, pub) {
		t.Fatalf("main heard %+v: %s", m, a.page())
	}
}

// An account its service says is closed returns nobody, before anything is
// asked, and the person is told. Its key stays on this computer.
func TestAClosedAccountReturnsNobodyAndKeepsItsKey(t *testing.T) {
	for _, typed := range []bool{false, true} {
		accounts := accounttest.New(t)
		ada := newPerson(t, accounts, "ada")
		a := signingApp(t, accounts, t.TempDir(), typed)
		was, prompts := a.Shell, 0
		a.Shell = func(c *shell.Config) {
			was(c)
			c.Prove = func(context.Context, string) error { prompts++; return nil }
		}
		closed, secret := a.logAnswers("/directory/v1/"+ada.identifier, http.StatusGone, `{"error":"gone"}`), ""
		if typed {
			secret = a.signInTyped(t, accounts, ada)
		} else {
			a.signInBy(t, accounts, ada)
		}
		a.SignOut()
		a.next(t)
		closed(true)
		a.press("/return", url.Values{"name": {"ada"}, "secret": {secret}})
		a.quiet(t)
		if page := a.page(); a.account() != nil || prompts != 0 || !strings.Contains(page, "That account was closed.") {
			t.Fatalf("typed %v: signed in %v, after %d prompts:\n%s", typed, a.account() != nil, prompts, page)
		}
		if _, err := a.Accounts.load(ada.identifier); err != nil {
			t.Fatalf("typed %v: the key is gone: %v", typed, err)
		}
	}
}

// A key store that does not answer is said with nobody signed in too, where
// the app would keep its key in one.
func TestAKeyStoreThatDoesNotAnswerIsSaidWithNobodySignedIn(t *testing.T) {
	for _, prompt := range []bool{true, false} {
		a := signingApp(t, accounttest.New(t), t.TempDir(), false)
		a.Wrap, a.Prompt = nil, prompt
		a.Start()
		if page := a.page(); strings.Contains(page, noStoreSentence) != prompt || !strings.Contains(page, "Do you have an @name?") {
			t.Errorf("the system asks %v, and the page is:\n%s", prompt, page)
		}
	}
}

// Closed at the recovery code, the app opens on finishing that account, which
// the code does. Back gives it up for the first page, where the same name is
// still to be had.
func TestTheAppClosedAtTheRecoveryCodeFinishesOrBeginsAgain(t *testing.T) {
	for _, typed := range []bool{false, true} {
		for _, saved := range []bool{true, false} {
			accounts, dir := accounttest.New(t), t.TempDir()
			a := signingApp(t, accounts, dir, typed)
			fields := url.Values{"way": {shell.WayNew}, "name": {"ada"}}
			atTheCode := func() string {
				t.Helper()
				if typed {
					m := shownPassphrase.FindStringSubmatch(a.press("/passphrase", fields).Body.String())
					fields["secret"], fields["again"] = m[1:], m[1:]
				}
				page := a.press("/setup", fields).Body.String()
				m := shownRecoveryCode.FindStringSubmatch(page)
				if m == nil {
					t.Fatalf("typed %v: no recovery code is shown:\n%s", typed, page)
				}
				return strings.ReplaceAll(m[1], "<wbr>", "")
			}
			code := atTheCode()
			a.End()
			a = signingApp(t, accounts, dir, typed)
			if page := a.page(); !strings.Contains(page, "Finish getting your @name") || !strings.Contains(page, "@ada") ||
				accounts.Holder("ada") != "" {
				t.Fatalf("typed %v: opened again, the name held by %q:\n%s", typed, accounts.Holder("ada"), page)
			}
			if saved {
				a.press("/resume", url.Values{"code": {code}})
				if typed {
					a.press("/unlock", url.Values{"secret": fields["secret"]})
				}
				if m := a.next(t); m.Type != TypeSignedIn || a.account().rec.Handle != "ada" || accounts.Holder("ada") != currentOf(t, a) {
					t.Fatalf("typed %v: main heard %+v", typed, m)
				}
				continue
			}
			a.press("/back", nil)
			if page := a.page(); !strings.Contains(page, "Do you have an @name?") || !strings.Contains(page, "No, get your @name") {
				t.Fatalf("typed %v: given up:\n%s", typed, page)
			}
			if again := atTheCode(); again == code {
				t.Fatalf("typed %v: the code of the account given up is shown again", typed)
			}
		}
	}
}

// An account whose key the system's key store opens returns by its name and
// the system's prompt, so an account made in the app, which has no passkey,
// needs no recovery code. The signed-out page names nobody, and a name this
// computer does not keep is told so, with no way offered that the page has not.
func TestASignedOutAccountReturnsByItsNameAndThePrompt(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	prompts := 0
	was := a.Shell
	a.Shell = func(c *shell.Config) {
		was(c)
		c.Prove = func(context.Context, string) error { prompts++; return nil }
	}
	a.signInBy(t, accounts, ada)
	a.open(t, "https://one.example.com")
	a.SignOut()
	a.next(t)
	if page := a.page(); !strings.Contains(page, `action="/return"`) || strings.Contains(page, "ada") {
		t.Fatalf("signed out, the page names who was here, or offers no return:\n%s", page)
	}
	a.press("/return", url.Values{"name": {"bob"}})
	a.quiet(t)
	if page := a.page(); !strings.Contains(page, "keeps no sign-in of that @name") || strings.Contains(page, "phone") || prompts != 0 {
		t.Fatalf("a name not kept here, after %d prompts:\n%s", prompts, page)
	}
	// With the account service out of reach the key still opens, as at any
	// unlock.
	accounts.Down = true
	a.press("/return", url.Values{"name": {"ada"}})
	if m := a.next(t); m.Type != TypeSignedIn || prompts != 1 || len(a.listed()) != 1 || currentOf(t, a) != ada.identifier {
		t.Fatalf("main heard %+v after %d prompts, listed %v", m, prompts, a.listed())
	}
}

// A sign-out and a lock end the CYFR that is opening, whenever it finishes:
// nothing of it is left to the account signed in next.
func TestASignOutAndALockEndACYFRThatIsOpening(t *testing.T) {
	for _, locks := range []bool{false, true} {
		for _, meanwhile := range []bool{false, true} {
			accounts := accounttest.New(t)
			a := signingApp(t, accounts, t.TempDir(), false)
			a.signInBy(t, accounts, newPerson(t, accounts, "ada"))
			opening, release := make(chan struct{}), make(chan struct{})
			openAt = func(*shell.Shell, context.Context) (string, error) {
				close(opening)
				<-release
				return ticketed, nil
			}
			const one, two = "https://one.example.com", "https://two.example.com"
			done := a.connect(t, "/bootstrap/connect", map[string]string{"address": one})
			a.next(t)
			a.ready(one)
			<-opening
			was := a.Shell
			a.Shell = func(c *shell.Config) {
				was(c)
				if c.SignIn != nil && meanwhile {
					meanwhile = false
					close(release)
					answered(t, done)
				}
			}
			after := !meanwhile
			if locks {
				a.Lock("Locked.")
			} else {
				a.SignOut()
			}
			if after {
				close(release)
				answered(t, done)
			}
			for a.next(t).Type != TypeSignedOut {
			}
			a.retiring.Wait()
			if a.isOpen() {
				t.Fatalf("locked %v, finished after it %v: the CYFR is still open", locks, after)
			}
			openAt = func(*shell.Shell, context.Context) (string, error) { return ticketed, nil }
			if locks {
				a.unlocks(t)
			} else {
				a.signInBy(t, accounts, newPerson(t, accounts, "bob"))
			}
			a.open(t, two)
		}
	}
}

// What was begun to sign in before a sign-out, or before somebody else signed
// in, signs nobody in, however late it ends: an account page's answer whose
// log is slow, a key being opened, a window not yet opened.
func TestNothingBegunBeforeASignOutSignsAnybodyIn(t *testing.T) {
	nobody := func(t *testing.T, a *app) {
		t.Helper()
		a.quiet(t)
		if a.account() != nil || currentOf(t, a) != "" || strings.Contains(a.page(), `role="status"`) {
			t.Fatalf("%v is signed in, current %q:\n%s", a.account(), currentOf(t, a), a.page())
		}
	}
	t.Run("an answer", func(t *testing.T) {
		accounts := accounttest.New(t)
		ada, bob := newPerson(t, accounts, "ada"), newPerson(t, accounts, "bob")
		a := signingApp(t, accounts, t.TempDir(), false)
		hold := a.slowly(ada.identifier)
		m, asked := a.window(t, nil)
		answer := ada.answerAs(t, accounts, asked)
		o, release, arrived := a.answered(m.ID), hold(), make(chan struct{})
		go func() {
			defer close(arrived)
			a.arrive(o, answer)
		}()
		a.signInBy(t, accounts, bob)
		a.SignOut()
		a.next(t)
		release()
		<-arrived
		nobody(t, a)
		if !erased(o.key) {
			t.Fatal("the key it offered is still open")
		}
	})
	t.Run("a key being opened", func(t *testing.T) {
		accounts := accounttest.New(t)
		a := signingApp(t, accounts, t.TempDir(), false)
		a.signInBy(t, accounts, newPerson(t, accounts, "ada"))
		was := a.Shell
		a.Shell = func(c *shell.Config) {
			was(c)
			c.Prove = func(context.Context, string) error { a.SignOut(); return nil }
		}
		a.locks(t)
		a.press("/unlock", nil)
		if m := a.next(t); m.Type != TypeSignedOut {
			t.Fatalf("main heard %+v", m)
		}
		nobody(t, a)
	})
	t.Run("a window", func(t *testing.T) {
		accounts := accounttest.New(t)
		a := signingApp(t, accounts, t.TempDir(), false)
		asking := make(chan struct{})
		release := make(chan struct{})
		a.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			close(asking)
			<-release
			return http.DefaultTransport.RoundTrip(r)
		})}
		a.signInPages(nil, "")
		proof := a.ways(t)
		pressed := make(chan struct{})
		go func() {
			defer close(pressed)
			a.press("/window", url.Values{"way": {shell.WaySignIn}, "proof": {proof}})
		}()
		<-asking
		a.SignOut()
		a.next(t)
		close(release)
		<-pressed
		nobody(t, a)
	})
}

// An opening that came to nothing is no sign-out: cyfr tells main the sign-in
// says why (TypeNotSignedIn), the pages are the same, and the proof the page
// holds serves both ways in at the next press, whatever ended it: no passkey
// used (the page's Back, Escape and main's bound among it, which main
// answers as none), a page that failed, an answer refused.
func TestAnOpeningThatCameToNothingKeepsTheSignIn(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	proof := a.ways(t)
	a.mu.Lock()
	pages := a.signer
	a.mu.Unlock()
	endings := []struct {
		name string
		end  func(m Message, asked url.Values)
	}{
		{"no passkey used", func(m Message, asked url.Values) { a.AccountDone(m.ID, none(asked)) }},
		{"a page that failed", func(m Message, _ url.Values) { a.AccountFailed(m.ID) }},
		{"an answer refused", func(m Message, asked url.Values) {
			pub, _ := account.UnB64(asked.Get("key"), 32, 32)
			a.AccountDone(m.ID, "done="+ada.identifier+"&kid="+account.Kid(pub)+"&attempt="+asked.Get("attempt"))
		}},
	}
	for _, e := range endings {
		m, asked := a.window(t, url.Values{"proof": {proof}})
		e.end(m, asked)
		if m := a.next(t); m.Type != TypeNotSignedIn {
			t.Fatalf("%s: main heard %+v", e.name, m)
		}
		a.mu.Lock()
		same := a.signer == pages
		a.mu.Unlock()
		if !same || strings.Contains(a.page(), "This page is from before") {
			t.Fatalf("%s: the pages were made anew:\n%s", e.name, a.page())
		}
	}
	a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {ada.code}, "proof": {proof}})
	if m := a.next(t); m.Type != TypeSignedIn {
		t.Fatalf("the recovery code at the next press: main heard %+v:\n%s", m, a.page())
	}
}

// A lock with nobody signed in ends what was begun to sign in as a sign-out
// does, in one hold: the passkey's page's answer, valid as it is and however
// late, an answer being read, and a recovery code being sent sign nobody in;
// main is told to show the sign-in anew, which under a passphrase begins
// again, the key it made given up.
func TestALockEndsWhatWasBegunToSignIn(t *testing.T) {
	nobody := func(t *testing.T, a *app) {
		t.Helper()
		// An answer being read has been read.
		for deadline := time.Now().Add(5 * time.Second); ; {
			a.mu.Lock()
			reading := a.arriving != nil
			a.mu.Unlock()
			if !reading {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("the answer is still being read")
			}
			time.Sleep(time.Millisecond) // a bounded wait for the reading's end, which signals nothing
		}
		a.quiet(t)
		if a.account() != nil || currentOf(t, a) != "" {
			t.Fatalf("%v is signed in, current %q:\n%s", a.account(), currentOf(t, a), a.page())
		}
	}
	locked := func(t *testing.T, a *app) {
		t.Helper()
		a.Lock("Locked.")
		if m := a.next(t); m.Type != TypeSignedOut {
			t.Fatalf("the lock said %+v", m)
		}
	}
	t.Run("an opening", func(t *testing.T) {
		accounts := accounttest.New(t)
		ada := newPerson(t, accounts, "ada")
		a := signingApp(t, accounts, t.TempDir(), false)
		m, asked := a.window(t, nil)
		answer := ada.answerAs(t, accounts, asked)
		locked(t, a)
		a.AccountDone(m.ID, answer)
		nobody(t, a)
	})
	t.Run("an answer", func(t *testing.T) {
		accounts := accounttest.New(t)
		ada := newPerson(t, accounts, "ada")
		a := signingApp(t, accounts, t.TempDir(), false)
		hold := a.slowly(ada.identifier)
		m, asked := a.window(t, nil)
		answer := ada.answerAs(t, accounts, asked)
		release := hold()
		a.AccountDone(m.ID, answer)
		locked(t, a)
		release()
		nobody(t, a)
	})
	// The sign-in's own pages lock as the app does.
	t.Run("an opening, locked from its pages", func(t *testing.T) {
		accounts := accounttest.New(t)
		ada := newPerson(t, accounts, "ada")
		a := signingApp(t, accounts, t.TempDir(), false)
		m, asked := a.window(t, nil)
		answer := ada.answerAs(t, accounts, asked)
		a.get("/lock")
		if m := a.next(t); m.Type != TypeSignedOut {
			t.Fatalf("the pages' lock said %+v", m)
		}
		a.AccountDone(m.ID, answer)
		nobody(t, a)
	})
	// What is locked is decided in the hold that ends it: a recovery that
	// finishes while the lock makes its pages is locked too.
	t.Run("a recovery that finishes as the lock makes its pages", func(t *testing.T) {
		accounts := accounttest.New(t)
		ada := newPerson(t, accounts, "ada")
		a := signingApp(t, accounts, t.TempDir(), false)
		entered, release := make(chan struct{}), make(chan struct{})
		var hold atomic.Bool
		was := a.Shell
		a.Shell = func(c *shell.Config) {
			was(c)
			if hold.CompareAndSwap(true, false) {
				close(entered)
				<-release
			}
		}
		proof := a.ways(t)
		hold.Store(true)
		locking := make(chan struct{})
		go func() {
			defer close(locking)
			a.Lock("Locked.")
		}()
		<-entered
		a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {ada.code}, "proof": {proof}})
		if m := a.next(t); m.Type != TypeSignedIn {
			t.Fatalf("the recovery said %+v", m)
		}
		close(release)
		<-locking
		if m := a.next(t); m.Type != TypeSignedOut || a.account() != nil || currentOf(t, a) != ada.identifier {
			t.Fatalf("the lock said %+v, the account open %v, current %q", m, a.account() != nil, currentOf(t, a))
		}
		if page := a.page(); !strings.Contains(page, "Unlock CYFR as @ada") {
			t.Fatalf("after the lock:\n%s", page)
		}
	})
	t.Run("a code", func(t *testing.T) {
		accounts := accounttest.New(t)
		ada := newPerson(t, accounts, "ada")
		a := signingApp(t, accounts, t.TempDir(), true)
		asking, release := make(chan struct{}), make(chan struct{})
		var once sync.Once
		a.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			if strings.Contains(r.URL.Path, ada.identifier) {
				once.Do(func() { close(asking) })
				<-release
			}
			return http.DefaultTransport.RoundTrip(r)
		})}
		a.signInPages(nil, "")
		_, proof := a.typedFirst(t)
		sent := make(chan struct{})
		go func() {
			defer close(sent)
			a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {ada.code}, "proof": {proof}})
		}()
		<-asking
		locked(t, a)
		close(release)
		<-sent
		nobody(t, a)
		if page := a.page(); !strings.Contains(page, "Your sign-in was not finished, so it begins again.") {
			t.Fatalf("after the lock:\n%s", page)
		}
		if _, err := os.Stat(filepath.Join(string(a.Accounts), "new", "holder.json")); !errors.Is(err, fs.ErrNotExist) {
			t.Fatalf("the key the passphrase made is kept (%v)", err)
		}
	})
}

// A kept key's answer to the attempt before, word for word, signs nobody in
// at the next, though the account lists that key.
func TestAKeptKeysAnswerToTheAttemptBeforeSignsNobodyIn(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, ada)
	a.SignOut()
	a.next(t)
	m, asked := a.window(t, nil)
	before := ada.answerAs(t, accounts, asked)
	a.AccountDone(m.ID, none(asked))
	a.refusedOn(t)
	m, _ = a.window(t, nil)
	a.AccountDone(m.ID, before)
	if page := a.refusedOn(t); !strings.Contains(page, "did not ask for") || currentOf(t, a) != "" {
		t.Fatalf("an answer to the attempt before:\n%s", page)
	}
}

// Two sign-ins that end at once sign one in, the one the folder names.
func TestOfTwoSignInsEndingAtOnceOneSignsIn(t *testing.T) {
	a := newService(t, nil)
	standInForOpening(t)
	a.Accounts, a.Wrap, a.Prompt = Accounts(t.TempDir()), testStore, true
	a.Start()
	t.Cleanup(a.End)
	from := a.signer
	ended := make(chan error)
	for _, name := range []string{"ada", "bob"} {
		rec, err := holder.NewWrapped(testStore)
		if err != nil {
			t.Fatal(err)
		}
		rec.Identifier, rec.Directory, rec.Handle = identifierOf(name), account.DefaultDirectory, name
		key, err := rec.Open(testStore)
		if err != nil {
			t.Fatal(err)
		}
		go func() { ended <- a.signIn(context.Background(), from, rec, key) }()
	}
	if one, two := <-ended, <-ended; (one == nil) == (two == nil) || currentOf(t, a) != a.account().rec.Identifier {
		t.Fatalf("they ended %v and %v; the folder names %s, the app holds %s", one, two, currentOf(t, a), a.account().rec.Identifier)
	}
}

// The key drawn for a passkey's page that ended with no passkey used is
// erased, and the sign-in page shows again saying so, the recovery code
// first; while the page is open, the app's own page says it signs the person
// in.
func TestAPageThatEndedWithNoPasskeyErasesItsKey(t *testing.T) {
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	m, asked := a.window(t, nil)
	a.mu.Lock()
	key := a.opening.key
	a.mu.Unlock()
	if erased(key) {
		t.Fatal("the key is gone with its page open")
	}
	if page := a.page(); !strings.Contains(page, "Signing you in…") {
		t.Fatalf("with the passkey's page open:\n%s", page)
	}
	a.AccountDone(m.ID, none(asked))
	page := a.refusedOn(t)
	if !erased(key) {
		t.Fatal("the key is still open")
	}
	if !strings.Contains(page, "No passkey was used. If this computer has none saved for CYFR, sign in with your recovery code.") ||
		strings.Index(page, `action="/code"`) > strings.Index(page, "Try the passkey again") {
		t.Fatalf("no passkey used:\n%s", page)
	}
}

// A passkey's page that did not open is told on the sign-in page it was
// begun on, once, with its key erased, and the end of an opening before the
// live one changes nothing.
func TestAPageThatDidNotOpenIsTold(t *testing.T) {
	const said = "The account service's page did not open. Check this computer's connection, then try again."
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	a.window(t, nil)
	m, _ := a.window(t, nil)
	a.mu.Lock()
	key := a.opening.key
	a.mu.Unlock()
	a.AccountFailed(m.ID - 1)
	a.quiet(t)
	if erased(key) {
		t.Fatal("an opening before it ended the live one")
	}
	a.AccountFailed(m.ID)
	if page := a.refusedOn(t); !strings.Contains(page, said) || !strings.Contains(page, "Use your passkey") {
		t.Fatalf("a page that did not open says:\n%s", page)
	}
	if !erased(key) {
		t.Fatal("the key is still open")
	}
	a.AccountFailed(m.ID)
	a.quiet(t)
}

// An opening that failed while another was begun on the same pages says nothing
// and has main show nothing: the sign-in shown again would close the window of
// the one after it.
func TestAnOpeningThatFailedEndsNoneBegunSince(t *testing.T) {
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	old, _ := a.window(t, nil)
	waiting, resume := make(chan struct{}), make(chan struct{})
	a.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		close(waiting)
		<-resume
		return http.DefaultTransport.RoundTrip(r)
	})}
	proof := a.ways(t)
	go a.press("/window", url.Values{"way": {shell.WaySignIn}, "proof": {proof}})
	select {
	case <-waiting:
	case <-time.After(5 * time.Second):
		close(resume)
		t.Fatal("second opening never requested config")
	}
	failed := make(chan struct{})
	go func() { a.AccountFailed(old.ID); close(failed) }()
	deadline := time.After(3 * time.Second)
	for {
		a.mu.Lock()
		taken := a.opening == nil
		a.mu.Unlock()
		if taken {
			break
		}
		select {
		case <-deadline:
			close(resume)
			t.Fatal("not taken")
		default:
			runtime.Gosched()
		}
	}
	close(resume)
	select {
	case <-failed:
	case <-time.After(5 * time.Second):
		t.Fatal("first opening never returned")
	}
	first := a.next(t)
	if first.Type != TypeAccount || first.ID == old.ID {
		t.Fatalf("did not open the second: %s", first.Type)
	}
	select {
	case msg := <-a.sent:
		t.Errorf("after window %d, %s from failed window %d", first.ID, msg.Type, old.ID)
	default:
	}
}

// Who is signed in is written last: a sign-in whose key this computer could
// not keep leaves nobody signed in.
func TestASignInThatCouldNotBeKeptNamesNobody(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	if err := os.MkdirAll(a.Accounts.record(ada.identifier), 0o700); err != nil {
		t.Fatal(err)
	}
	m, asked := a.window(t, nil)
	a.AccountDone(m.ID, ada.answerAs(t, accounts, asked))
	if page := a.refusedOn(t); !strings.Contains(page, "could not keep your sign-in") || currentOf(t, a) != "" {
		t.Fatalf("current is %q:\n%s", currentOf(t, a), page)
	}
}

// Lock on Prism's Settings locks the app: its account's key is erased, not that
// CYFR's session alone ended.
func TestPrismsLockLocksTheApp(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, ada)
	a.open(t, "https://one.example.com")
	key := a.account().key
	a.get("/lock")
	if m := a.next(t); m.Type != TypeSignedOut || a.account() != nil || currentOf(t, a) != ada.identifier {
		t.Fatalf("main heard %+v", m)
	}
	a.retiring.Wait()
	if !erased(key) {
		t.Fatal("the key is still open")
	}
}

// A name the registry did not answer for at the sign-in is asked for again
// once the account is open, and as its person types it to return.
func TestANameTheRegistryDidNotAnswerForIsAskedAgain(t *testing.T) {
	accounts, dir := accounttest.New(t), t.TempDir()
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, dir, true)
	var down atomic.Bool
	a.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		if down.Load() && strings.HasSuffix(r.URL.Path, "/handle") {
			return nil, errors.New("down")
		}
		return http.DefaultTransport.RoundTrip(r)
	})}
	a.signInPages(nil, "")
	down.Store(true)
	secret := a.signInTyped(t, accounts, ada)
	if got := a.railNow().Account; got != ada.identifier[:12] {
		t.Fatalf("with no name known the rail shows %q", got)
	}
	a.SignOut()
	a.next(t)
	a.press("/return", url.Values{"name": {"ada"}})
	if page := a.page(); !strings.Contains(page, "could not be read. Check its connection") {
		t.Fatalf("with the registry still down:\n%s", page)
	}
	down.Store(false)
	a.press("/return", url.Values{"name": {"ada"}, "secret": {secret}})
	if m := a.next(t); m.Type != TypeSignedIn || a.railNow().Account != "@ada" {
		t.Fatalf("main heard %+v, the rail shows %q:\n%s", m, a.railNow().Account, a.page())
	}

	// Kept with no name, as a sign-in that met a registry down leaves it.
	rec := *a.account().rec
	rec.Handle = ""
	if err := rec.Save(a.Accounts.record(ada.identifier)); err != nil {
		t.Fatal(err)
	}
	a.End()
	a = signingApp(t, accounts, dir, true)
	a.press("/unlock", url.Values{"secret": {secret}})
	if m := a.next(t); m.Type != TypeSignedIn {
		t.Fatalf("main heard %+v", m)
	}
	for end := time.After(5 * time.Second); ; {
		a.mu.Lock()
		name, changed := a.who.called(), a.waitWoken()
		a.mu.Unlock()
		if name == "@ada" {
			break
		}
		select {
		case <-changed:
		case <-end:
			t.Fatalf("unlocked with the registry answering, the account is still called %s", name)
		}
	}
	if kept, err := a.Accounts.load(ada.identifier); err != nil || kept.Handle != "ada" {
		t.Fatalf("the name was not kept: %+v, %v", kept, err)
	}
}

// A CYFR whose people's accounts are at another account service is refused
// by name, with nothing sent there and nothing kept.
func TestACYFROfAnotherAccountServiceIsRefused(t *testing.T) {
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, newPerson(t, accounts, "ada"))
	a.directory.Store("https://accounts.example.com")
	got := a.post(t, "/bootstrap/connect", map[string]string{"address": "one.example.com"})
	want := "This device's account is at the account service " + accounts.URL() + ", not at https://accounts.example.com, which this CYFR uses, so nothing was sent there."
	if got.Error != want || len(a.listed()) != 0 {
		t.Fatalf("answered %+v, listed %v", got, a.listed())
	}
	a.quiet(t)
}

// What the person calls a CYFR is this computer's alone and stays until they
// forget that CYFR. The list is in the order of those names, whatever
// that of the addresses is.
func TestTheRailCallsACYFRWhatThePersonDoes(t *testing.T) {
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	a.signInBy(t, accounts, newPerson(t, accounts, "ada"))
	const one, two = "https://one.example.com", "https://also.example.com"
	for _, home := range []string{one, two} {
		a.open(t, home)
		a.Leave(1)
		a.next(t)
		a.next(t)
	}
	names := func() []string {
		out := []string{}
		for _, c := range a.railNow().CYFRs {
			out = append(out, c.Name)
		}
		return out
	}
	if got := names(); !slices.Equal(got, []string{"CYFR", "CYFR 2"}) {
		t.Fatalf("the CYFRs are called %q", got)
	}
	a.Name(one, "Work")
	if got := names(); !slices.Equal(got, []string{"CYFR 2", "Work"}) {
		t.Fatalf("renamed, they are called %q", got)
	}
	a.Forget(one)
	if got := a.listed(); !slices.Equal(got, []string{two}) {
		t.Fatalf("forgotten, %q are listed", got)
	}
}

// A Back is an end, as a lock is: a recovery code's sign-in it cut short
// signs nobody in, though its last answer, the account's name looked up,
// comes after the Back ended it.
func TestABackEndsTheSignInItCutShort(t *testing.T) {
	accounts := accounttest.New(t)
	ada := newPerson(t, accounts, "ada")
	a := signingApp(t, accounts, t.TempDir(), false)
	base := a.Client.Transport
	if base == nil {
		base = http.DefaultTransport
	}
	looking := make(chan struct{}, 1)
	a.Client.Transport = roundTrip(func(r *http.Request) (*http.Response, error) {
		if !strings.HasSuffix(r.URL.Path, "/handle") {
			return base.RoundTrip(r)
		}
		looking <- struct{}{}
		// The lookup answers once what it was asked for ended, or late.
		select {
		case <-r.Context().Done():
		case <-time.After(2 * time.Second):
		}
		return nil, context.Canceled
	})
	proof := a.ways(t)
	done := make(chan struct{})
	go func() {
		defer close(done)
		a.press("/code", url.Values{"way": {shell.WaySignIn}, "code": {ada.code}, "proof": {proof}})
	}()
	select {
	case <-looking:
	case <-time.After(10 * time.Second):
		t.Fatal("the sign-in never looked up the account's name")
	}
	a.press("/back", url.Values{"way": {shell.WaySignIn}})
	<-done
	if a.account() != nil {
		t.Fatalf("Back's cut sign-in signed %+v in", a.account().rec)
	}
	a.quiet(t)
}
