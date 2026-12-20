// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/account/accounttest"
	"github.com/cyfr/codex/internal/disk"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/refusal"
	"github.com/cyfr/codex/internal/setup"
	"github.com/cyfr/codex/internal/shell"
)

// app is a Service under test: the messages it sends main, the attempt it
// proposed last, how many sign-in pages it read and the directory each names.
type app struct {
	*Service
	// sent is every message but listed and unlisted, which go to toldList.
	sent       chan Message
	toldList   chan Message
	proposed   atomic.Uint64
	discovered atomic.Int32
	directory  atomic.Value
}

// app is a Service as the app's cyfr runs it, signed in as @ada, over an
// account's folder of its own, with the messages it sends main collected and
// the directory each CYFR names set by the test. A CYFR selected opens as
// openAt stands in for it, with no channel. Over the folder of an app before
// it, it is that app started again, signed in under the same key.
func newApp(t *testing.T, dir string, client *http.Client) *app {
	t.Helper()
	a := newService(t, client)
	standInForOpening(t)
	a.Accounts, a.Wrap, a.Prompt = Accounts(filepath.Join(dir, "app")), testStore, true
	a.signedInAs(t, "ada")
	return a
}

// newService is a Service that is no one's yet: newApp's, or a box's screen's
// (newOnBox), whose list, key and shells are its own.
func newService(t *testing.T, client *http.Client) *app {
	t.Helper()
	a := &app{sent: make(chan Message, 16), toldList: make(chan Message, 64)}
	a.directory.Store(account.DefaultDirectory)
	a.Service = &Service{
		Token:       "the-run-token",
		ReadToken:   "the-read-token",
		Client:      client,
		DisplayName: "laptop",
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
		Discover: func(_ context.Context, _ *http.Client, home string) (account.Discovered, error) {
			a.discovered.Add(1)
			d := a.directory.Load().(string)
			origin, _, _ := account.DirectoryOrigin(d)
			return account.Discovered{Directory: d, Origin: origin}, nil
		},
		Shell: func(c *shell.Config) {
			c.Chip = func() bool { return false }
			c.Detect = func(string) disk.Report { return disk.Report{Root: disk.Unknown, Data: disk.Unknown} }
			c.Prove = func(context.Context, string) error { return nil }
		},
	}
	// Registered after the test's folders' own removal, so it runs before it.
	t.Cleanup(func() { a.setupGone(t) })
	return a
}

// testStore is the wrapping key the system's key store keeps in a test.
var testStore = bytes.Repeat([]byte{7}, holder.WrapSize)

// ticketed is the address that signs the app's pages in at a CYFR it opened,
// as standInForOpening answers it.
const ticketed = "https://cyfr.test/auth/device/complete#ticket"

// standInForOpening has every CYFR the app selects open at once, its
// connection standing, at an address that signs the app's pages in.
func standInForOpening(t *testing.T) {
	t.Helper()
	wasOpen, wasUnlocked := openAt, unlocked
	openAt = func(*shell.Shell, context.Context) (string, error) {
		return ticketed, nil
	}
	unlocked = func(*shell.Shell) bool { return true }
	t.Cleanup(func() { openAt, unlocked = wasOpen, wasUnlocked })
}

// identifierOf is a stand-in account's identifier, its own for each name.
func identifierOf(name string) string { return fmt.Sprintf("per_%064x", name) }

// signedInAs starts the app signed in as name, under the key its folder keeps
// for that account or, where it keeps none, a new one under the system's key
// store.
func (a *app) signedInAs(t *testing.T, name string) {
	t.Helper()
	rec, err := a.Accounts.load(identifierOf(name))
	if err != nil {
		if rec, err = holder.NewWrapped(testStore); err != nil {
			t.Fatal(err)
		}
		rec.Identifier, rec.Directory, rec.Handle = identifierOf(name), account.DefaultDirectory, name
	}
	if err := a.Accounts.signIn(rec); err != nil {
		t.Fatal(err)
	}
	a.Start()
}

// signsInAs signs name's account in on the sign-in's pages a sign-out left,
// its key under the system's key store: main hears signed-in.
func (a *app) signsInAs(t *testing.T, name string) {
	t.Helper()
	rec, err := holder.NewWrapped(testStore)
	if err != nil {
		t.Fatal(err)
	}
	rec.Identifier, rec.Directory, rec.Handle = identifierOf(name), account.DefaultDirectory, name
	key, err := rec.Open(testStore)
	if err != nil {
		t.Fatal(err)
	}
	a.mu.Lock()
	signer := a.signer
	a.mu.Unlock()
	if err := a.signIn(context.Background(), signer, rec, key); err != nil {
		t.Fatal(err)
	}
	if m := a.next(t); m.Type != TypeSignedIn {
		t.Fatalf("main heard %+v, not %s signed in", m, name)
	}
}

// locks locks the app, which closes its account: main hears signed-out, and
// the account stays signed in.
func (a *app) locks(t *testing.T) {
	t.Helper()
	a.Lock("Locked.")
	if m := a.next(t); m.Type != TypeSignedOut {
		t.Fatalf("main heard %+v, not the app locked", m)
	}
}

// unlocks is the person's Unlock on the locked app's page: the system's prompt
// finds them there, and main hears signed-in.
func (a *app) unlocks(t *testing.T) {
	t.Helper()
	a.press("/unlock", nil)
	if m := a.next(t); m.Type != TypeSignedIn {
		t.Fatalf("main heard %+v, not the app unlocked", m)
	}
}

// signedInAgain signs @ada in again, locked or signed out, under the key kept
// here, as the passkey page's answer does.
func (a *app) signedInAgain(t *testing.T) {
	t.Helper()
	rec, err := a.Accounts.load(identifierOf("ada"))
	if err != nil {
		t.Fatal(err)
	}
	key, err := rec.Open(testStore)
	if err == nil {
		err = a.signIn(context.Background(), a.signer, rec, key)
	}
	if err != nil {
		t.Fatal(err)
	}
	if m := a.next(t); m.Type != TypeSignedIn {
		t.Fatalf("main heard %+v", m)
	}
}

// isOpen is whether the app holds a CYFR open.
func (a *app) isOpen() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.pages != nil
}

// broughtBy has each CYFR selected from now on say what its shell's first
// hello would bring: the setup token, and the invitation's code.
func (a *app) broughtBy() (setup, invitation *string) {
	setup, invitation = new(string), new(string)
	adapt := a.Shell
	a.Shell = func(c *shell.Config) {
		adapt(c)
		if c.SignIn != nil {
			return
		}
		*setup, *invitation = "", c.Invitation
		if c.SetupToken != nil {
			*setup, _ = c.SetupToken(context.Background())
		}
	}
	return setup, invitation
}

// setupGone waits, within 10 s, for a setup begun to have ended: its work
// writes the list into the test's folder after the stand-in
// setup returns (remember), and is gone once the state says done or
// failed, which it sets last. A setup the test left running fails it.
func (a *app) setupGone(t *testing.T) {
	t.Helper()
	bound := time.After(10 * time.Second)
	for {
		a.mu.Lock()
		s := a.setting
		if s == nil || s.Done || s.Error != "" {
			a.mu.Unlock()
			return
		}
		woken := a.waitWoken()
		run := *s
		a.mu.Unlock()
		select {
		case <-woken:
		case <-bound:
			t.Errorf("a setup still ran as the test ended: %+v", run)
			return
		}
	}
}

// request is a request as the chooser's page sends it, main's RunHeader
// added (body's "token" in its place, none where that is empty), changed by
// edit: in the epoch now unless body names one, its numbers as numbers and
// kept, again and join as bools.
func (a *app) request(ctx context.Context, path string, body map[string]string, edit func(*http.Request)) *httptest.ResponseRecorder {
	token, named := body["token"]
	if !named {
		token = a.Token
	}
	delete(body, "token")
	sent := map[string]any{}
	for k, v := range body {
		sent[k] = v
		if n, err := strconv.ParseUint(v, 10, 64); err == nil && (k == "epoch" || k == "run") {
			sent[k] = n
		}
		if k == "kept" || k == "again" || k == "join" {
			sent[k] = v == "true"
		}
	}
	if _, ok := body["epoch"]; !ok {
		a.mu.Lock()
		sent["epoch"] = a.epoch
		a.mu.Unlock()
	}
	raw, _ := json.Marshal(sent)
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, "http://"+shell.Listen+path, strings.NewReader(string(raw)))
	r.Host = shell.Listen
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/json")
	if token != "" {
		r.Header.Set(RunHeader, token)
	}
	if edit != nil {
		edit(r)
	}
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	return w
}

func (a *app) post(t *testing.T, path string, body map[string]string) answer {
	t.Helper()
	w := a.request(context.Background(), path, body, nil)
	var got answer
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil {
		t.Fatalf("%s answered %d %s", path, w.Code, w.Body)
	}
	return got
}

// connect posts path as a goroutine: a selection waits for main's
// home-ready.
func (a *app) connect(t *testing.T, path string, body map[string]string) <-chan answer {
	out := make(chan answer, 1)
	go func() { out <- a.post(t, path, body) }()
	return out
}

func (a *app) next(t *testing.T) Message {
	t.Helper()
	select {
	case m := <-a.sent:
		return m
	case <-time.After(5 * time.Second):
		t.Fatal("cyfr sent main nothing")
	}
	return Message{}
}

// ready is main's home-ready for home, echoing the last attempt proposed.
func (a *app) ready(home string) { a.HomeReady(home, a.proposed.Load()) }

// opened is cyfr telling main it committed home, which it says once a
// selection opened and never before: in the app with the address that signs
// its pages in there, on a box's screen with none.
func (a *app) opened(t *testing.T, home string) {
	t.Helper()
	m := a.next(t)
	want := Message{Type: TypeOpened, Home: home, Attempt: a.proposed.Load()}
	if a.Box == "" {
		want.URL = ticketed
	}
	if !reflect.DeepEqual(m, want) {
		t.Fatalf("main heard %+v, not that %s opened", m, home)
	}
}

func (a *app) quiet(t *testing.T) {
	t.Helper()
	select {
	case m := <-a.sent:
		t.Fatalf("cyfr sent main %+v", m)
	default:
	}
}

func (a *app) get(path string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodGet, "http://"+shell.Listen+path, nil)
	r.Host = shell.Listen
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	return w
}

// offline is a client that reaches nothing, as the device's pages read
// the account service.
func offline() *http.Client {
	return &http.Client{Transport: roundTrip(func(*http.Request) (*http.Response, error) {
		return nil, errors.New("offline")
	})}
}

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func answered(t *testing.T, ch <-chan answer) answer {
	t.Helper()
	select {
	case a := <-ch:
		return a
	case <-time.After(5 * time.Second):
		t.Fatal("the chooser's request did not answer")
	}
	return answer{}
}

// Only the chooser's own page, its requests carrying the run token main
// adds as their header, is answered; anything else reads no CYFR, and a
// token in a request's body, where a page would hold it, is refused with
// the request.
func TestTheChoosersTokenIsMainsHeaderAlone(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	inBody := func(r *http.Request) {
		r.Body = io.NopCloser(strings.NewReader(fmt.Sprintf(`{"token":%q,"address":"cyfr.example.com"}`, a.Token)))
	}
	for name, c := range map[string]struct {
		edit func(*http.Request)
		code int
	}{
		"the token in the body beside the header": {inBody, http.StatusBadRequest},
		"the token in the body alone":             {func(r *http.Request) { inBody(r); r.Header.Del(RunHeader) }, http.StatusBadRequest},
		"the token in the address":                {func(r *http.Request) { r.Header.Del(RunHeader); r.URL.RawQuery = "token=" + a.Token }, http.StatusForbidden},
	} {
		for _, path := range []string{"/bootstrap/state", "/bootstrap/connect", "/bootstrap/cancel", "/bootstrap/docker",
			"/bootstrap/start", "/bootstrap/setup", "/bootstrap/open"} {
			// Bounded: a request taken would wait at a setup.
			ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
			if w := a.request(ctx, path, map[string]string{}, c.edit); w.Code != c.code {
				t.Errorf("%s at %s answered %d, want %d: %s", name, path, w.Code, c.code, w.Body)
			}
			cancel()
		}
	}
	a.quiet(t)
}

// Only the chooser's own page, carrying the run token main adds, is
// answered; anything else reads no CYFR.
func TestTheChooserAnswersOnlyItsOwnPage(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	for _, tc := range []struct {
		name string
		edit func(*http.Request)
		body map[string]string
		code int
	}{
		{"another token", nil, map[string]string{"token": "a-guess", "address": "cyfr.example.com"}, 403},
		{"no token", nil, map[string]string{"token": "", "address": "cyfr.example.com"}, 403},
		{"another origin", func(r *http.Request) { r.Header.Set("Origin", "https://evil.example") }, map[string]string{"address": "cyfr.example.com"}, 403},
		{"no origin", func(r *http.Request) { r.Header.Del("Origin") }, map[string]string{"address": "cyfr.example.com"}, 403},
		{"a rebinding name", func(r *http.Request) { r.Host = "evil.example:7340" }, map[string]string{"address": "cyfr.example.com"}, 421},
		{"a form", func(r *http.Request) { r.Header.Set("Content-Type", "application/x-www-form-urlencoded") }, map[string]string{"address": "cyfr.example.com"}, 415},
		{"an unknown field", nil, map[string]string{"address": "cyfr.example.com", "setup": "x"}, 400},
		{"a GET", func(r *http.Request) { r.Method = http.MethodGet }, map[string]string{"address": "cyfr.example.com"}, 404},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if w := a.request(context.Background(), "/bootstrap/connect", tc.body, tc.edit); w.Code != tc.code {
				t.Fatalf("answered %d, want %d: %s", w.Code, tc.code, w.Body)
			}
		})
	}
	if n := a.discovered.Load(); n != 0 {
		t.Fatalf("%d CYFRs were read", n)
	}
	a.quiet(t)
}

func TestTheChooserTakesOnlyAnHTTPSAddress(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	for _, address := range []string{"http://cyfr.example.com", "https://cyfr.example.com/path", "https://user@cyfr.example.com", "", "ftp://x"} {
		if got := a.post(t, "/bootstrap/connect", map[string]string{"address": address}); got.Error == "" {
			t.Errorf("%q was taken: %+v", address, got)
		}
	}
	if n := a.discovered.Load(); n != 0 {
		t.Fatalf("%d CYFRs were read", n)
	}
}

// A CYFR of the app's own account service opens at once: main hears home, and
// only once main answers home-ready for that CYFR is it opened, with the
// address that signs the app's pages in there, which main alone is given. The
// app's own address is the chooser's throughout.
func TestACYFROnTheDefaultDirectoryOpensOnceMainIsReady(t *testing.T) {
	const home = "https://cyfr.example.com"
	a := newApp(t, t.TempDir(), offline())
	toChooser := func(when string) {
		t.Helper()
		if w := a.get("/"); w.Code != http.StatusSeeOther || w.Header().Get("Location") != "/bootstrap/" {
			t.Fatalf("%s / answered %d %s", when, w.Code, w.Header().Get("Location"))
		}
	}
	toChooser("before a CYFR is selected")
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": " CYFR.example.com/ "})
	if m := a.next(t); !reflect.DeepEqual(m, Message{Type: TypeHome, Home: home, Attempt: 1}) {
		t.Fatalf("main heard %+v", m)
	}
	a.ready("https://another.example.com")
	if a.isOpen() {
		t.Fatal("the CYFR was opened before main was ready")
	}
	a.ready(home)
	if got := answered(t, done); got != (answer{Home: home, Next: "/"}) {
		t.Fatalf("answered %+v", got)
	}
	a.opened(t, home)
	toChooser("with a CYFR open")
	if last, c := a.last(t); last != home || c.Name != "CYFR" || c.Project != "" {
		t.Fatalf("remembered %s as %+v", last, c)
	}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": "another.example.com"}); got.Error == "" {
		t.Fatalf("a second CYFR was selected in one run: %+v", got)
	}
	a.quiet(t)
}

// main's home-ready for another CYFR opens nothing: the selection waits,
// and ends unopened when its request does.
func TestAHomeReadyForAnotherCYFROpensNothing(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		done <- a.request(ctx, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"}, nil)
	}()
	a.next(t)
	a.ready("https://another.example.com")
	cancel()
	w := <-done
	var got answer
	_ = json.Unmarshal(w.Body.Bytes(), &got)
	if got.Next != "" || got.Error == "" {
		t.Fatalf("answered %+v", got)
	}
	if a.isOpen() {
		t.Fatal("a CYFR was opened")
	}
	a.quiet(t)
}

// The chooser's answers and requests name a CYFR by the field its script
// reads and sends, cyfr: the page and the service are one exchange.
func TestTheChooserAndTheServiceNameACYFRAlike(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	seed(t, a.homes(), "https://cyfr.example.com", shell.ClientRecord{})
	w := a.request(context.Background(), "/bootstrap/state", map[string]string{}, nil)
	var raw map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &raw); err != nil || raw["cyfr"] != "https://cyfr.example.com" {
		t.Fatalf("answered %s", w.Body)
	}
	for _, read := range []string{"a.cyfr", "{cyfr:at}"} {
		if !strings.Contains(bootstrapScript, read) {
			t.Fatalf("the chooser's script does not use %q", read)
		}
	}
}

// A CYFR of another account service than this one's is refused in one
// sentence naming both, before anything contacts that service, whether it is
// elsewhere or the CYFR of this computer's folder: nothing is proposed, and the
// list stays as it was. This one's is the app's own, or on a box's screen the
// one its folder names.
func TestAnotherDirectoryIsRefusedBeforeAnythingContactsIt(t *testing.T) {
	const elsewhere = "https://cyfr.example.com"
	var contacted atomic.Int32
	service := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		contacted.Add(1)
		http.NotFound(w, r)
	}))
	defer service.Close()
	custom := service.URL + "/accounts"
	for name, on := range map[string]func() *app{
		"the app": func() *app {
			a := newApp(t, t.TempDir(), service.Client())
			a.Folder = localFolder
			a.Local = func(string) (Local, error) {
				return Local{Shell: shell.Config{Address: localAddress, Client: service.Client(), Directory: custom},
					Answers: func(context.Context) error { contacted.Add(1); return nil }}, nil
			}
			return a
		},
		"a box's screen": func() *app {
			b := newOnBox(t)
			b.Client = service.Client()
			return b.app
		},
	} {
		t.Run(name, func(t *testing.T) {
			a := on()
			a.directory.Store(custom)
			want := answer{Error: "This device's account is at the account service " + account.DefaultDirectory + ", not at " + custom +
				", which this CYFR uses, so nothing was sent there."}
			asks := map[string]map[string]string{"/bootstrap/connect": {"address": elsewhere}}
			if a.Box == "" {
				asks["/bootstrap/open"] = map[string]string{}
			}
			for path, body := range asks {
				if got := answered(t, a.connect(t, path, body)); got != want {
					t.Errorf("%s answered %+v, want %+v", path, got, want)
				}
			}
			a.quiet(t)
			if l, err := a.homes().Load(); err != nil || len(l.Homes) != 0 || contacted.Load() != 0 {
				t.Errorf("refused, the list is %+v (%v) and the service was contacted %d times", l, err, contacted.Load())
			}
		})
	}
}

// A failed or unfinished selection leaves the list as it was, and one
// opened adds its own entry beside the others, which keep their clients
// whatever the app selects.
func TestASelectionThatDidNotSucceedLeavesTheList(t *testing.T) {
	const home = "https://cyfr.example.com"
	// An entry that holds a client reads as let in (shell.Homes.Load).
	working := shell.ClientRecord{Project: "/home/ada/cyfr", ClientID: "pcl_box", Certificate: json.RawMessage(`{"box":1}`), Admitted: true}
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), localAddress, working)
	before := a.record(t)

	giveUp := a.cancellable(t, home)
	a.next(t)
	giveUp()
	if after := a.record(t); after != before {
		t.Fatalf("after a selection cancelled before main was ready, the list became %s", after)
	}

	opened := a.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	a.next(t)
	a.ready(home)
	if got := answered(t, opened); got.Next != "/" {
		t.Fatalf("answered %+v", got)
	}
	l, err := a.homes().Load()
	if err != nil || !sameEntry(l.Homes[localAddress], working) || l.Homes[home].ClientID != "" || l.Last != home {
		t.Fatalf("after a selection opened but never admitted, the list is %+v (%v)", l, err)
	}
}

// A lock while the app waits for main's home-ready ends that selection:
// a home-ready after it opens nothing.
func TestALockEndsASelectionWaitingForMain(t *testing.T) {
	const home = "https://cyfr.example.com"
	a := newApp(t, t.TempDir(), offline())
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	a.next(t)
	a.locks(t)
	a.ready(home)
	if got := answered(t, done); got != (answer{Error: lockedSentence}) {
		t.Fatalf("a locked selection answered %+v", got)
	}
	if a.isOpen() {
		t.Fatal("a CYFR was opened after the lock")
	}
	// main keeps no CYFR from this Connect: cyfr never said it opened one,
	// and proposes again for the next.
	a.quiet(t)
	a.unlocks(t)
	again := a.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	if m := a.next(t); m.Type != TypeHome {
		t.Fatalf("the next Connect proposed nothing: %+v", m)
	}
	a.ready(home)
	answered(t, again)
	a.opened(t, home)
}

var (
	proofShape = regexp.MustCompile(`data-proof="([^"]+)"`)
	codeShape  = regexp.MustCompile(`<p class="code">([^<]+)</p>`)
	// A recovery code as the page draws it, a break allowed after each
	// group's hyphen.
	recoveryShape = regexp.MustCompile(`<p class="code groups">((?:[^<]+-<wbr>)*[^<]+)</p>`)
)

// A lock at the recovery-code page of a box's screen, before the device's
// first connection, erases the key that setup holds and the page's proof: the
// code no longer shows to the page that holds the proof.
func TestALockBeforeTheFirstConnectionErasesTheKeyAndTheProof(t *testing.T) {
	accounts := accounttest.NewTLS(t)
	b := newOnBox(t)
	folder := b.Local
	b.Local = func(project string) (Local, error) {
		l, err := folder(project)
		l.Shell.Directory, l.Shell.Client = accounts.URL(), accounts.Client()
		return l, err
	}
	b.openBox(t, localAddress)
	b.answered(t)

	drawn := codeShape.FindStringSubmatch(b.press("/passphrase", nil).Body.String())
	if drawn == nil {
		t.Fatal("no passphrase was drawn")
	}
	setup := b.press("/setup", url.Values{"name": {"alice"}, "secret": {drawn[1]}, "again": {drawn[1]}}).Body.String()
	proof, code := proofShape.FindStringSubmatch(setup), recoveryShape.FindStringSubmatch(setup)
	if proof == nil || code == nil {
		t.Fatalf("setup did not reach the recovery code:\n%s", setup)
	}
	if !strings.Contains(b.press("/recovery", url.Values{"proof": {proof[1]}}).Body.String(), code[1]) {
		t.Fatal("the page holding the proof is shown no recovery code before the lock")
	}
	b.Lock("Locked.")
	if m := b.next(t); m.Type != TypeLocked {
		t.Fatalf("main heard %+v", m)
	}
	// Neither as drawn nor as typed.
	if page := b.press("/recovery", url.Values{"proof": {proof[1]}}).Body.String(); strings.Contains(page, code[1]) ||
		strings.Contains(page, strings.ReplaceAll(code[1], "<wbr>", "")) {
		t.Fatalf("the proof still shows the recovery code after the lock:\n%s", page)
	}
}

// Every end of main's messages locks the device and says none of it:
// shutdown, the pipe's end and a line that is not main's, which also ends
// the run with its refusal. Only main's lock is answered, signed-out. That an
// end locked shows in the selection it ended.
func TestEveryEndOfMainsMessagesLocksAndSaysNoLock(t *testing.T) {
	for _, tc := range []struct {
		name, in string
		said     int
		refused  bool
	}{
		{"lock, then the pipe's end", `{"version":2,"type":"lock"}` + "\n", 1, false},
		{"shutdown, unread after", `{"version":2,"type":"shutdown"}` + "\n" + `{"version":2,"type":"lock"}` + "\n", 0, false},
		{"a line that is not main's", `{"type":"lock"}` + "\n", 0, true},
		{"a line past the bound", strings.Repeat("x", MaxLine+2) + "\n", 0, true},
		{"the pipe's end alone", "", 0, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := newApp(t, t.TempDir(), offline())
			selecting := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
			if m := a.next(t); m.Type != TypeHome {
				t.Fatalf("main heard %+v", m)
			}
			err := a.Run(strings.NewReader(tc.in))
			if tc.refused != errors.Is(err, ErrRefused) {
				t.Fatalf("the run ended with %v", err)
			}
			if got := answered(t, selecting); got.Error != lockedSentence {
				t.Fatalf("the end did not lock: the selection answered %+v", got)
			}
			for range tc.said {
				if m := a.next(t); m.Type != TypeSignedOut {
					t.Fatalf("main heard %+v", m)
				}
			}
			a.quiet(t)
		})
	}
}

// The chooser's page runs its one script and style, each by its hash, and
// sets CYFR up in its folder, offering no other.
func TestTheChooserPageRunsOnlyItsOwnScript(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	w := a.get("/bootstrap/")
	policy := w.Header().Get("Content-Security-Policy")
	if w.Code != http.StatusOK || !strings.Contains(policy, "script-src "+hash(bootstrapScript)+";") ||
		strings.Contains(policy, "unsafe") || !strings.Contains(policy, "frame-ancestors 'none'") ||
		!strings.Contains(w.Body.String(), "<script>"+bootstrapScript+"</script>") {
		t.Fatalf("served %d under %q", w.Code, policy)
	}
	if !strings.Contains(w.Body.String(), "Set one up on this computer") || !strings.Contains(w.Body.String(), `In the folder <span class="code" id="folder">`) {
		t.Fatal("the chooser does not offer to set up CYFR on this computer in its folder")
	}
	// CYFR's folder is the one: the setup offers no other.
	for _, other := range []string{`id="change"`, "Change…", "/bootstrap/pick", "/bootstrap/folder"} {
		if strings.Contains(w.Body.String(), other) {
			t.Errorf("the chooser offers another folder: it carries %s", other)
		}
	}
}

// The app's own pages draw in the console's look: each one's style starts
// with the token file and is allowed by its hash alone, and the chooser
// shows CYFR's logo, the one image any of them may draw, from the page
// itself: none of them asks cyfr for an image.
func TestTheAppsPagesDrawInTheConsolesLook(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	for _, path := range []string{"/bootstrap/", "/rail/", "/update/"} {
		w := a.get(path)
		body, policy := w.Body.String(), w.Header().Get("Content-Security-Policy")
		start := strings.Index(body, "<style>")
		end := strings.Index(body, "</style>")
		if w.Code != http.StatusOK || start < 0 || end < start {
			t.Fatalf("%s answered %d with no style", path, w.Code)
		}
		style := body[start+len("<style>") : end]
		if !strings.HasPrefix(style, strings.TrimSuffix(tokens, "\n")+"\n") || !strings.Contains(policy, "style-src "+hash(style)+";") {
			t.Errorf("%s's style does not start with the token file, or is not allowed by its hash: %q", path, policy)
		}
		images := strings.Count(policy, "img-src")
		if path == "/bootstrap/" && (images != 1 || !strings.Contains(policy, "; img-src data:;")) ||
			path != "/bootstrap/" && images != 0 {
			t.Errorf("%s's policy allows images other than the chooser's logo alone: %q", path, policy)
		}
		mark := `<img class="mark" src="data:image/png;base64,` + base64.StdEncoding.EncodeToString(setup.Logo) + `"`
		if sources := strings.Count(body, "src="); path == "/bootstrap/" && (len(setup.Logo) == 0 || sources != 1 || !strings.Contains(body, mark)) ||
			path != "/bootstrap/" && sources != 0 {
			t.Errorf("%s draws other than the chooser's logo from the page itself: %d sources", path, sources)
		}
	}
}

// One rule for a lock: nothing a request began before it publishes
// anything after it. A Connect still reading the CYFR's sign-in page when
// the lock is acknowledged sends main nothing more, and a home-ready after
// it opens nothing.
func TestALockDuringDiscoveryEndsTheConnect(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	reading, release := make(chan struct{}), make(chan struct{})
	discover := a.Discover
	a.Discover = func(ctx context.Context, c *http.Client, home string) (account.Discovered, error) {
		close(reading)
		<-release
		return discover(ctx, c, home)
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
	<-reading
	a.locks(t)
	close(release)
	if got := answered(t, done); got.Next != "" || got.Error == "" {
		t.Fatalf("a Connect begun before the lock answered %+v", got)
	}
	a.ready("https://cyfr.example.com")
	a.quiet(t)
	if a.isOpen() {
		t.Fatal("a CYFR was opened after the lock")
	}
}

// signalling is a request body that says when the handler first reads it.
type signalling struct {
	io.Reader
	once    sync.Once
	reading chan struct{}
}

func (b *signalling) Read(p []byte) (int, error) {
	b.once.Do(func() { close(b.reading) })
	return b.Reader.Read(p)
}

// A request belongs to the lock time it arrived in, taken before its body
// is read: a Connect whose body is still arriving when the lock lands
// publishes nothing after it.
func TestAConnectStillArrivingWhenTheLockLandsPublishesNothing(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	pr, pw := io.Pipe()
	body := &signalling{Reader: pr, reading: make(chan struct{})}
	r := httptest.NewRequest(http.MethodPost, "http://"+shell.Listen+"/bootstrap/connect", body)
	r.Host = shell.Listen
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set(RunHeader, a.Token)
	w := httptest.NewRecorder()
	served := make(chan struct{})
	go func() { a.ServeHTTP(w, r); close(served) }()
	<-body.reading
	a.locks(t)
	_, _ = io.WriteString(pw, `{"address":"cyfr.example.com"}`)
	pw.Close()
	<-served
	var got answer
	_ = json.Unmarshal(w.Body.Bytes(), &got)
	if got.Error != lockedSentence {
		t.Fatalf("a Connect that arrived before the lock answered %+v", got)
	}
	a.ready("https://cyfr.example.com")
	a.quiet(t)
	if n := a.discovered.Load(); n != 0 {
		t.Fatalf("it read %d CYFRs", n)
	}
}

// The chooser is one page: while one Connect is in flight a second is
// refused, in words the page shows, and the first goes on unharmed.
func TestASecondConnectWhileOneIsInFlightIsRefused(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	first := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
	if m := a.next(t); m.Type != TypeHome {
		t.Fatalf("main heard %+v", m)
	}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": "another.example.com"}); got.Error != busySentence {
		t.Fatalf("a second Connect answered %+v", got)
	}
	a.quiet(t)
	a.ready("https://cyfr.example.com")
	if got := answered(t, first); got.Next != "/" {
		t.Fatalf("the first Connect answered %+v", got)
	}
}

// Every exit of a Connect leaves the service able to take the next: one
// whose CYFR main got ready for but that could not be remembered ends
// unopened, the connection its shell made there locked, and the next Connect
// goes on.
func TestAConnectThatFailsAfterHomeReadyLeavesTheServiceFree(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	record := string(a.homes())
	var locked atomic.Int32
	adapt := a.Shell
	a.Shell = func(c *shell.Config) {
		adapt(c)
		was := c.Restart
		c.Restart = func() { locked.Add(1); was() }
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
	a.next(t)
	if err := os.Mkdir(record, 0o700); err != nil {
		t.Fatal(err)
	}
	a.ready("https://cyfr.example.com")
	if got := answered(t, done); got.Next != "" || got.Error == "" {
		t.Fatalf("a Connect that could not remember its CYFR answered %+v", got)
	}
	if n := locked.Load(); n != 1 || a.isOpen() {
		t.Fatalf("the shell it opened was locked %d times, a CYFR open %v", n, a.isOpen())
	}
	if err := os.Remove(record); err != nil {
		t.Fatal(err)
	}
	again := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
	if m := a.next(t); m.Type != TypeHome {
		t.Fatalf("the next Connect did not go on: %+v", m)
	}
	a.ready("https://cyfr.example.com")
	if got := answered(t, again); got.Next != "/" {
		t.Fatalf("the next Connect answered %+v", got)
	}
	a.opened(t, "https://cyfr.example.com")
}

// On a box's screen an open CYFR's answer offers the device's pages, and so
// does the chooser shown again after a lock, which keeps that CYFR: it names
// no address of that CYFR to load.
func TestAnOpenCYFRAnswersEveryChooserAlike(t *testing.T) {
	const home = "https://cyfr.example.com"
	b := newOnBox(t)
	done := b.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	b.next(t)
	b.ready(home)
	want := answer{Home: home, Next: "/"}
	if got := answered(t, done); got != want {
		t.Fatalf("answered %+v", got)
	}
	b.opened(t, home)
	b.Lock("")
	b.next(t)
	want.Epoch = 1 // the time since that lock, which the page's requests that act carry
	if got := b.post(t, "/bootstrap/state", map[string]string{}); got != want {
		t.Fatalf("the chooser after a lock shows %+v", got)
	}
}

// At launch the chooser is given the CYFR remembered, which it connects by
// itself, once a run: after any Connect began it is given none.
func TestARememberedCYFRResumesOnce(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), "https://cyfr.example.com", shell.ClientRecord{})
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got.Resume != "https://cyfr.example.com" || got.Home != "https://cyfr.example.com" {
		t.Fatalf("the chooser shows %+v", got)
	}
	a.Discover = func(context.Context, *http.Client, string) (account.Discovered, error) {
		return account.Discovered{}, errors.New("unreachable")
	}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"}); got.Error == "" {
		t.Fatalf("an unreachable CYFR answered %+v", got)
	}
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got.Resume != "" || got.Home != "https://cyfr.example.com" {
		t.Fatalf("a Connect that failed is tried again by itself: %+v", got)
	}
}

// Main's leave (a departure: a press on the rail for another CYFR) lets go
// of the CYFR open, locked and named in no locked, answered left with its
// id once it let go, for a Connect to the next, which is then the one
// remembered. No page of cyfr's can do it.
func TestALeaveLetsGoOfTheCYFROpen(t *testing.T) {
	const first, second = "https://cyfr.example.com", "https://bob.example.com"
	open := func(a *app, home string) {
		t.Helper()
		done := a.connect(t, "/bootstrap/connect", map[string]string{"address": home})
		if m := a.next(t); m.Type != TypeHome || m.Home != home {
			t.Fatalf("main heard %+v", m)
		}
		a.ready(home)
		if got := answered(t, done); got.Next != "/" {
			t.Fatalf("Connect answered %+v", got)
		}
		a.opened(t, home)
	}
	a := newApp(t, t.TempDir(), offline())
	open(a, first)
	if w := a.get("/bootstrap/another"); w.Code != http.StatusNotFound {
		t.Fatalf("cyfr serves Connect to another itself: %d", w.Code)
	}
	a.quiet(t)
	in, main := io.Pipe()
	ran := make(chan error, 1)
	go func() { ran <- a.Run(in) }()
	t.Cleanup(func() {
		main.Close()
		<-ran
	})
	if _, err := io.WriteString(main, `{"version":2,"type":"leave","id":1}`+"\n"); err != nil {
		t.Fatal(err)
	}
	if m := a.next(t); m.Type != TypeLocked || m.Home != "" {
		t.Fatalf("main heard %+v, not a lock keeping to none", m)
	}
	if m := a.next(t); !reflect.DeepEqual(m, Message{Type: TypeLeft, ID: 1}) {
		t.Fatalf("main heard %+v, not its leave answered", m)
	}
	a.quiet(t)
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got.Next != "" || got.Resume != "" || got.Home != first {
		t.Fatalf("the chooser shows %+v", got)
	}
	if w := a.get("/confirm"); a.isOpen() || w.Code != http.StatusSeeOther {
		t.Fatalf("the device's pages of the CYFR left still answer %d", w.Code)
	}
	open(a, second)
	if home, _ := a.last(t); home != second {
		t.Fatalf("launch would open %s, not the CYFR chosen last", home)
	}
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got.Home != second {
		t.Fatalf("the chooser names %+v", got)
	}
}

// On a box's screen every locked names the CYFR cyfr holds committed, as home
// named it, and none before one is committed: main keeps to what it names.
func TestLockedNamesTheCommittedCYFR(t *testing.T) {
	const home = "https://cyfr.example.com"
	b := newOnBox(t)
	b.Lock("Locked.")
	if m := b.next(t); !reflect.DeepEqual(m, Message{Type: TypeLocked}) {
		t.Fatalf("before a commit main heard %+v", m)
	}
	done := b.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	b.next(t)
	b.ready(home)
	answered(t, done)
	b.opened(t, home)
	b.Lock("Locked.")
	if m := b.next(t); m.Type != TypeLocked || m.Home != home {
		t.Fatalf("after the commit main heard %+v", m)
	}
}

const (
	localFolder  = "/home/ada/cyfr"
	localAddress = "http://h-xeypbemm44chehc5.localhost:4000"
)

// rememberLocal is a over a list whose CYFR selected last is a folder on
// this computer, whose CYFR's settings name directory and which answers while
// running holds.
func rememberLocal(t *testing.T, dir, directory string, running *atomic.Bool) *app {
	t.Helper()
	a := newApp(t, dir, offline())
	seed(t, a.homes(), localAddress, shell.ClientRecord{Project: localFolder})
	a.Local = func(project string) (Local, error) {
		if project != localFolder {
			t.Errorf("the app read %s, not the folder remembered", project)
		}
		return Local{Shell: shell.Config{Address: localAddress, Client: offline(), Directory: directory},
			Answers: func(context.Context) error {
				if running.Load() {
					return nil
				}
				return errors.New("The CYFR in " + localFolder + " is not running.")
			}}, nil
	}
	return a
}

// record is the list of CYFRs as its file holds it.
func (a *app) record(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(string(a.homes()))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return string(raw)
}

// last is the CYFR the list holds as selected last, and its entry.
func (a *app) last(t *testing.T) (string, shell.ClientRecord) {
	t.Helper()
	l, err := a.homes().Load()
	if err != nil {
		t.Fatal(err)
	}
	return l.Last, l.Homes[l.Last]
}

// seed adds rec to the list f at home, as the CYFR selected last.
func seed(t *testing.T, f shell.Homes, home string, rec shell.ClientRecord) {
	t.Helper()
	if err := f.Update(func(l *shell.HomeList) bool {
		l.Generations++
		rec.Generation = l.Generations
		l.Homes[home] = rec
		l.Last = home
		return true
	}); err != nil {
		t.Fatal(err)
	}
}

// sameEntry is whether two entries hold the same standing, whatever their
// numbers.
func sameEntry(a, b shell.ClientRecord) bool {
	a.Generation, b.Generation = 0, 0
	x, _ := json.Marshal(a)
	y, _ := json.Marshal(b)
	return string(x) == string(y)
}

// A remembered local CYFR whose folder names its own address as its
// account service opens nothing, and says the app takes an https one: no
// CYFR serves accounts, its own private address included.
func TestALocalCYFRNamingItsOwnAddressAsItsAccountServiceIsRefused(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), localAddress, &running)
	got := a.post(t, "/bootstrap/connect", map[string]string{"address": localAddress})
	want := "The CYFR in " + localFolder + " names " + localAddress + " as its account service. The app takes an https address."
	if got.Error != want {
		t.Fatalf("answered %+v, not %q", got, want)
	}
	a.quiet(t)
}

// The folder remembered opens on one press: its address is in the
// chooser's field and the one the chooser presses by itself (Resume), and
// that press opens it with the account service its own settings name, the
// app's own, cyfr.run or not, reading no sign-in page and asking nothing.
func TestARememberedLocalCYFROpensOnOnePress(t *testing.T) {
	for _, tc := range []struct{ name, directory string }{
		{"cyfr.run", account.DefaultDirectory},
		{"another https service", "https://accounts.example.com/cyfr"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var running atomic.Bool
			running.Store(true)
			a := rememberLocal(t, t.TempDir(), tc.directory, &running)
			a.Directory = tc.directory
			_, before := a.last(t)
			shown := a.post(t, "/bootstrap/state", map[string]string{})
			if shown != (answer{Home: localAddress, Resume: localAddress, Name: "cyfr", Account: "@ada"}) {
				t.Fatalf("the chooser shows %+v", shown)
			}
			done := a.connect(t, "/bootstrap/connect", map[string]string{"address": shown.Home})
			if m := a.next(t); !reflect.DeepEqual(m, Message{Type: TypeHome, Home: localAddress, Attempt: 1}) {
				t.Fatalf("main heard %+v", m)
			}
			if a.isOpen() {
				t.Fatal("the CYFR was opened before main was ready")
			}
			a.ready(localAddress)
			want := answer{Home: localAddress, Next: "/"}
			if got := answered(t, done); got != want {
				t.Fatalf("answered %+v", got)
			}
			a.opened(t, localAddress)
			if n := a.discovered.Load(); n != 0 {
				t.Fatalf("%d sign-in pages were read", n)
			}
			if last, got := a.last(t); last != localAddress || !reflect.DeepEqual(got, before) {
				t.Fatalf("the list holds %s last, its entry %+v", last, got)
			}
			want.Account = "@ada" // the chooser's read names the account signed in
			if got := a.post(t, "/bootstrap/state", map[string]string{}); got != want {
				t.Fatalf("the chooser of the open CYFR shows %+v", got)
			}
			a.locks(t)
			a.quiet(t)
		})
	}
}

// A CYFR on this computer that does not answer is named and opens nothing;
// the same press opens it once it answers.
func TestALocalCYFRThatDoesNotAnswerIsNamedAndOpensNothing(t *testing.T) {
	var running atomic.Bool
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	before := a.record(t)
	got := a.post(t, "/bootstrap/connect", map[string]string{"address": localAddress})
	want := "The CYFR in /home/ada/cyfr is not running."
	if got != (answer{Error: want, Retry: true}) {
		t.Fatalf("answered %+v", got)
	}
	a.quiet(t)
	if a.isOpen() || a.record(t) != before {
		t.Fatal("a CYFR that does not answer opened or changed the record")
	}
	running.Store(true)
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": localAddress})
	if m := a.next(t); m.Type != TypeHome {
		t.Fatalf("main heard %+v", m)
	}
	a.ready(localAddress)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("answered %+v", got)
	}
}

// The edges of plain http: a local CYFR naming any origin but its own,
// this computer's others included, opens nothing and is sent nothing.
func TestALocalCYFRTakesPlainHTTPOnlyAtItsOwnOrigin(t *testing.T) {
	for _, directory := range []string{"http://h-xeypbemm44chehc5.localhost:4100", "http://localhost:4000", "http://127.0.0.1:4000", "http://127.0.0.1:7340",
		"http://accounts.example.com", "not an address"} {
		var asked atomic.Bool
		var running atomic.Bool
		running.Store(true)
		a := rememberLocal(t, t.TempDir(), directory, &running)
		read := a.Local
		a.Local = func(project string) (Local, error) {
			l, err := read(project)
			l.Answers = func(context.Context) error { asked.Store(true); return nil }
			return l, err
		}
		if got := a.post(t, "/bootstrap/connect", map[string]string{"address": localAddress}); got.Next != "" || !strings.Contains(got.Error, directory) {
			t.Errorf("%s: answered %+v", directory, got)
		}
		a.quiet(t)
		if asked.Load() {
			t.Errorf("%s: the CYFR was asked anything", directory)
		}
	}
}

// The other edge: a CYFR elsewhere that names this computer, or any plain
// http address, as its account service is refused by the reader, and
// nothing of the app goes there.
func TestACYFRElsewhereNamingPlainHTTPIsRefused(t *testing.T) {
	for _, directory := range []string{localAddress, "http://accounts.example.com"} {
		var reached []string
		client := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			reached = append(reached, r.URL.String())
			page := `<div data-account-directory="` + directory + `"></div>`
			return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(page)), Request: r}, nil
		})}
		a := newApp(t, t.TempDir(), client)
		a.Discover = account.Discover
		if got := a.post(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"}); got.Next != "" || got.Error == "" {
			t.Errorf("%s: answered %+v", directory, got)
		}
		a.quiet(t)
		if len(reached) != 1 || reached[0] != "https://cyfr.example.com/login" {
			t.Errorf("%s: the app reached %v", directory, reached)
		}
	}
}

// A Connect that reads no CYFR's sign-in page says which case the app
// can tell it is, and what to check, in a sentence of its own: no
// computer by that name, nothing answering at that port, a certificate
// this computer does not trust, or something answering that is not a CYFR,
// which alone is not tried again by itself (Retry).
func TestAConnectThatReadsNoCYFRSaysWhichCase(t *testing.T) {
	notCYFR := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		io.WriteString(w, "<p>A shop.</p>")
	}))
	t.Cleanup(notCYFR.Close)
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	closed := "https://" + l.Addr().String()
	l.Close()
	// A computer whose resolver it cannot reach, as one offline: Go's own
	// resolver and dialer make the error.
	offline := &net.Dialer{Resolver: &net.Resolver{PreferGo: true, Dial: func(context.Context, string, string) (net.Conn, error) {
		return nil, errors.New("network is unreachable")
	}}}
	// A proxy in front of a CYFR that is not answering yet.
	starting := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	}))
	t.Cleanup(starting.Close)
	// A CYFR past one of its bounds on joining, which answers its own
	// refusal: a CYFR, told in its words, never as a wrong address.
	bound := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusTooManyRequests)
		io.WriteString(w, `{"code":"rate_limited","message":"This computer asked this CYFR too often just now. Try again in a minute."}`)
	}))
	t.Cleanup(bound.Close)
	// A dial that finds no such name, as the system's resolver says it.
	unnamed := &http.Transport{DialContext: func(_ context.Context, network, address string) (net.Conn, error) {
		host, _, _ := net.SplitHostPort(address)
		return nil, &net.OpError{Op: "dial", Net: network, Err: &net.DNSError{Err: "no such host", Name: host, IsNotFound: true}}
	}}
	for _, c := range []struct {
		name, address string
		transport     http.RoundTripper
		want          string
	}{
		{"no such name", "cyfr.example.com", unnamed, "No computer is named cyfr.example.com. Check the address for a typing mistake."},
		{"nothing there", closed, &http.Transport{}, "Nothing answers at " + closed + ". Check that CYFR is running there, and the address's port."},
		{"untrusted", notCYFR.URL, &http.Transport{}, notCYFR.URL + " answered with a certificate this computer does not trust. Check the address."},
		{"not a CYFR", notCYFR.URL, notCYFR.Client().Transport, "Something answers at " + notCYFR.URL + ", but not as a CYFR. Check the address, its port included."},
		{"no resolver", "cyfr.example.com", &http.Transport{DialContext: offline.DialContext},
			"https://cyfr.example.com did not answer. Check the address and this computer's connection."},
		{"starting", starting.URL, starting.Client().Transport, starting.URL + " did not answer. Check the address and this computer's connection."},
		{"a bound", bound.URL, bound.Client().Transport, "This computer asked this CYFR too often just now. Try again in a minute."},
	} {
		a := newApp(t, t.TempDir(), &http.Client{Transport: c.transport})
		a.Discover = account.Discover
		retry := c.name != "not a CYFR" && c.name != "a bound"
		if got := a.post(t, "/bootstrap/connect", map[string]string{"address": c.address}); got != (answer{Error: c.want, Retry: retry}) {
			t.Errorf("%s: answered %+v, want %q", c.name, got, c.want)
		}
		a.quiet(t)
	}
}

// Plain http opens the remembered folder's CYFR and nothing else: with no
// folder remembered, or at another address, Connect takes https alone.
func TestOnlyTheRememberedFolderOpensOverPlainHTTP(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	a.Local = func(string) (Local, error) {
		t.Error("a folder was read with none remembered")
		return Local{}, errors.New("none")
	}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": localAddress}); got.Error == "" {
		t.Fatalf("no folder remembered: answered %+v", got)
	}
	var running atomic.Bool
	running.Store(true)
	b := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	if got := b.post(t, "/bootstrap/connect", map[string]string{"address": "http://h-xeypbemm44chehc5.localhost:4100"}); got.Error == "" {
		t.Fatalf("another local address: answered %+v", got)
	}
	a.quiet(t)
	b.quiet(t)
}

// A folder that cannot be read says so at its press, and Connect to a
// CYFR elsewhere still goes on; the chooser's list asks no folder.
func TestAFolderThatCannotBeReadLeavesConnect(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), localAddress, shell.ClientRecord{Project: localFolder})
	read := 0
	a.Local = func(string) (Local, error) { read++; return Local{}, errors.New("no .env") }
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got != (answer{Home: localAddress, Resume: localAddress, Name: "cyfr", Account: "@ada"}) || read != 0 {
		t.Fatalf("the chooser shows %+v, the folder read %d times", got, read)
	}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": localAddress, "kept": "true"}); got.Error != "The app cannot read the CYFR in /home/ada/cyfr (no .env)." {
		t.Fatalf("the press answered %+v", got)
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
	if m := a.next(t); m.Type != TypeHome || m.Home != "https://cyfr.example.com" {
		t.Fatalf("main heard %+v", m)
	}
	a.ready("https://cyfr.example.com")
	answered(t, done)
}

// The chooser shown again offers the CYFR open, never the one selected
// last before it.
func TestTheChooserOffersTheCYFROpenNotTheLastBefore(t *testing.T) {
	for home, held := range map[string]shell.ClientRecord{localAddress: {Project: localFolder},
		"https://first.example.com": {}} {
		a := newApp(t, t.TempDir(), offline())
		held.ClientID, held.Certificate = "pcl_held", json.RawMessage(`{"held":1}`)
		seed(t, a.homes(), home, held)
		done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "second.example.com"})
		a.next(t)
		a.ready("https://second.example.com")
		answered(t, done)
		a.opened(t, "https://second.example.com")
		want := answer{Home: "https://second.example.com", Next: "/", Account: "@ada"}
		if got := a.post(t, "/bootstrap/state", map[string]string{}); got != want {
			t.Errorf("over %+v the chooser shows %+v", held, got)
		}
	}
}

// Connect takes a folder's address, as the list keeps it, in every
// spelling of it and opens it in its one.
func TestConnectTakesEverySpellingOfTheFoldersAddress(t *testing.T) {
	for _, tc := range []struct{ home, typed string }{
		{"http://h-xeypbemm44chehc5.localhost", "http://h-xeypbemm44chehc5.localhost"},
		{"http://h-xeypbemm44chehc5.localhost", "http://h-xeypbemm44chehc5.localhost:80"},
		{"http://h-xeypbemm44chehc5.localhost", " HTTP://H-XEYPBEMM44CHEHC5.LocalHost:80/ "},
		{"https://cyfr.example.com", "cyfr.example.com:443"},
		{localAddress, localAddress + "/"},
	} {
		a := newApp(t, t.TempDir(), offline())
		seed(t, a.homes(), tc.home, shell.ClientRecord{Project: localFolder})
		a.Local = func(string) (Local, error) {
			return Local{Shell: shell.Config{Address: tc.home, Client: offline(), Directory: account.DefaultDirectory},
				Answers: func(context.Context) error { return nil }}, nil
		}
		done := a.connect(t, "/bootstrap/connect", map[string]string{"address": tc.typed})
		if m := a.next(t); m.Type != TypeHome || m.Home != tc.home {
			t.Fatalf("%q: main heard %+v", tc.typed, m)
		}
		a.ready(tc.home)
		if got := answered(t, done); got.Next != "/" {
			t.Fatalf("%q answered %+v", tc.typed, got)
		}
		if n := a.discovered.Load(); n != 0 {
			t.Fatalf("%q was discovered", tc.typed)
		}
	}
}

// The folder is read as its row is pressed: a folder that names another
// address now opens nothing, adds nothing, and the chooser says the one it
// has now, which only a new entry opens.
func TestAnAddressFromAnEarlierReadingOpensNothing(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), localAddress, shell.ClientRecord{Project: localFolder})
	now := localAddress
	a.Local = func(string) (Local, error) {
		return Local{Shell: shell.Config{Address: now, Client: offline(), Directory: account.DefaultDirectory},
			Answers: func(context.Context) error { return nil }}, nil
	}
	shown := a.post(t, "/bootstrap/state", map[string]string{}).Home
	now = "http://h-xeypbemm44chehc5.localhost:4200"
	got := a.post(t, "/bootstrap/connect", map[string]string{"address": shown})
	if got.Next != "" || got.Error != "The CYFR in /home/ada/cyfr is at "+now+" now, not "+localAddress+". Connect to "+now+" to add it." {
		t.Fatalf("answered %+v", got)
	}
	if _, held := held(t, a.homes(), now); held {
		t.Fatal("the new address was added")
	}
	a.quiet(t)
}

// openedFolder is a with the folder's CYFR open, as a press of Connect
// leaves it.
func (a *app) openedFolder(t *testing.T) {
	t.Helper()
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": localAddress})
	a.next(t)
	a.ready(localAddress)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("Connect answered %+v", got)
	}
	a.opened(t, localAddress)
}

// The connection to a folder's CYFR lost, the app lets go of it, and the
// chooser main then shows presses it again by itself: that press asks the
// folder's CYFR, and opens it only on its answer. The chooser shown asks it
// nothing.
func TestAFolderWhoseConnectionWasLostOpensAgainOnceItAnswers(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	var asked atomic.Int32
	read := a.Local
	a.Local = func(project string) (Local, error) {
		l, err := read(project)
		answers := l.Answers
		l.Answers = func(ctx context.Context) error {
			asked.Add(1)
			return answers(ctx)
		}
		return l, err
	}
	a.openedFolder(t)
	running.Store(false)
	a.sh.Lock("CYFR stopped answering.") // as the shell locks at its channel's end
	if m := a.next(t); !reflect.DeepEqual(m, Message{Type: TypeLocked}) {
		t.Fatalf("a lost connection said %+v", m)
	}
	asked.Store(0)
	shown := a.post(t, "/bootstrap/state", map[string]string{})
	if shown != (answer{Home: localAddress, Resume: localAddress, Name: "cyfr", Epoch: 1, Account: "@ada"}) || asked.Load() != 0 {
		t.Fatalf("the chooser shows %+v, having asked %d times", shown, asked.Load())
	}
	gone := answer{Error: "The CYFR in " + localFolder + " is not running.", Retry: true}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": shown.Resume, "kept": "true"}); got != gone {
		t.Fatalf("with the folder's CYFR gone the press answered %+v", got)
	}
	a.quiet(t)
	running.Store(true)
	a.openedFolder(t)
	a.quiet(t)
	if asked.Load() != 2 || a.discovered.Load() != 0 {
		t.Fatalf("two presses asked %d times and read %d sign-in pages", asked.Load(), a.discovered.Load())
	}
}

// A lock ends a press of a folder's CYFR while it asks whether that CYFR
// answers, and a second press waits for none.
func TestALockEndsAFoldersPressWhileItAsks(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	var once sync.Once
	asking := make(chan struct{})
	read := a.Local
	a.Local = func(project string) (Local, error) {
		l, err := read(project)
		l.Answers = func(ctx context.Context) error {
			once.Do(func() { close(asking) })
			<-ctx.Done()
			return nil // an answer that came as the lock did
		}
		return l, err
	}
	press := a.connect(t, "/bootstrap/connect", map[string]string{"address": localAddress})
	select {
	case <-asking:
	case got := <-press:
		t.Fatalf("the press answered %+v and asked nothing", got)
	case <-time.After(5 * time.Second):
		t.Fatal("the press asked nothing")
	}
	second := a.connect(t, "/bootstrap/connect", map[string]string{"address": localAddress})
	if got := answered(t, second); got != (answer{Error: busySentence}) {
		t.Fatalf("a second press answered %+v", got)
	}
	a.locks(t)
	if got := answered(t, press); got != (answer{Error: lockedSentence}) {
		t.Fatalf("a press the lock ended answered %+v", got)
	}
	a.quiet(t)
}

// Main's leave lets go of the folder's CYFR whole: the CYFR chosen next opens,
// and is shown open, asking that folder nothing.
func TestAFolderLeftIsAskedNoMore(t *testing.T) {
	const next = "https://bob.example.com"
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	a.openedFolder(t)
	a.lock("", true) // main's leave, as Run takes it
	if m := a.next(t); m.Type != TypeLocked || m.Home != "" {
		t.Fatalf("main heard %+v, not a lock naming none", m)
	}
	running.Store(false)
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": next})
	a.next(t)
	a.ready(next)
	answered(t, done)
	a.opened(t, next)
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": next}); got != (answer{Home: next, Next: "/"}) {
		t.Fatalf("the press at the CYFR chosen next answered %+v", got)
	}
}

// With a CYFR open, Connect takes that CYFR's own address alone, a CYFR
// elsewhere's too, whose press reads and proposes nothing.
func TestConnectOfAnOpenCYFRTakesItsOwnAddressAlone(t *testing.T) {
	const home = "https://cyfr.example.com"
	a := newApp(t, t.TempDir(), offline())
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	a.next(t)
	a.ready(home)
	answered(t, done)
	a.opened(t, home)
	a.discovered.Store(0)
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": home}); got != (answer{Home: home, Next: "/"}) {
		t.Fatalf("its own address answered %+v", got)
	}
	for _, other := range []string{"https://bob.example.com", "https://cyfr.example.com:8443", localAddress, "not an address", ""} {
		if got := a.post(t, "/bootstrap/connect", map[string]string{"address": other}); got.Next != "" || !strings.Contains(got.Error, "connected to a CYFR already") {
			t.Errorf("%q answered %+v", other, got)
		}
	}
	if n := a.discovered.Load(); n != 0 {
		t.Fatalf("%d sign-in pages were read", n)
	}
	a.quiet(t)
}

// The folder selected last is the one the chooser presses by itself at
// launch (Resume), as any CYFR selected last is, and the press opens it,
// asking the folder alone whether its CYFR answers; the next launch offers
// it again.
func TestTheLastFolderOpensAtLaunch(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	dir := t.TempDir()
	first := rememberLocal(t, dir, account.DefaultDirectory, &running)
	shown := first.post(t, "/bootstrap/state", map[string]string{})
	if shown != (answer{Home: localAddress, Resume: localAddress, Name: "cyfr", Account: "@ada"}) {
		t.Fatalf("a launch shows %+v", shown)
	}
	done := first.connect(t, "/bootstrap/connect", map[string]string{"address": shown.Resume, "kept": "true"})
	if m := first.next(t); !reflect.DeepEqual(m, Message{Type: TypeHome, Home: localAddress, Attempt: 1}) {
		t.Fatalf("main heard %+v", m)
	}
	first.ready(localAddress)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("the press answered %+v", got)
	}
	if n := first.discovered.Load(); n != 0 {
		t.Fatalf("the folder's CYFR was asked as one elsewhere %d times", n)
	}
	first.opened(t, localAddress)
	first.End()
	again := newApp(t, dir, offline())
	again.Local = first.Local
	if got := again.post(t, "/bootstrap/state", map[string]string{}); got != (answer{Home: localAddress, Resume: localAddress, Name: "cyfr", Account: "@ada"}) {
		t.Fatalf("the next launch shows %+v", got)
	}
	again.quiet(t)
}

// A CYFR elsewhere selected last beside a folder stays one elsewhere: the
// launch offers it, and its press asks it, reading no folder and bringing it
// no setup token.
func TestTheLastElsewhereBesideAFolderStaysElsewhere(t *testing.T) {
	const elsewhere = "https://second.example.com"
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	seed(t, a.homes(), elsewhere, shell.ClientRecord{})
	token, _ := a.broughtBy()
	read := a.Local
	reads := 0
	a.Local = func(project string) (Local, error) { reads++; return read(project) }
	shown := a.post(t, "/bootstrap/state", map[string]string{})
	if shown != (answer{Home: elsewhere, Resume: elsewhere, Name: "CYFR", Account: "@ada"}) {
		t.Fatalf("a launch shows %+v", shown)
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": shown.Resume, "kept": "true"})
	if m := a.next(t); m.Type != TypeHome || m.Home != elsewhere || *token != "" {
		t.Fatalf("main heard %+v, and the first hello brings %q", m, *token)
	}
	a.ready(elsewhere)
	answered(t, done)
	if reads != 0 || a.discovered.Load() != 1 {
		t.Fatalf("the folder was read %d times, the CYFR elsewhere asked %d", reads, a.discovered.Load())
	}
}

// A last that fails opens neither: a folder whose CYFR does not answer says
// why and opens nothing, nothing asks its address as a CYFR elsewhere, and
// the CYFR elsewhere beside it is not opened in its place; the list keeps
// both, the folder still the one selected last.
func TestALastThatFailsOpensNeither(t *testing.T) {
	const elsewhere = "https://second.example.com"
	var running atomic.Bool
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	seed(t, a.homes(), elsewhere, shell.ClientRecord{})
	seed(t, a.homes(), localAddress, shell.ClientRecord{Project: localFolder})
	before := a.record(t)
	shown := a.post(t, "/bootstrap/state", map[string]string{})
	if shown.Resume != localAddress {
		t.Fatalf("a launch shows %+v", shown)
	}
	got := a.post(t, "/bootstrap/connect", map[string]string{"address": shown.Resume, "kept": "true"})
	if got.Next != "" || got.Error != "The CYFR in "+localFolder+" is not running." {
		t.Fatalf("the press answered %+v", got)
	}
	if n := a.discovered.Load(); n != 0 {
		t.Fatalf("%d CYFRs were asked as ones elsewhere", n)
	}
	if after := a.record(t); after != before {
		t.Fatalf("the list changed from %s to %s", before, after)
	}
	a.quiet(t)
}

// cancellable is a Connect to address whose chooser gives up when the test
// says, as its sixty seconds passing do, and its answer once it has.
func (a *app) cancellable(t *testing.T, address string) (giveUp func() answer) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		done <- a.request(ctx, "/bootstrap/connect", map[string]string{"address": address}, nil)
	}()
	return func() answer {
		t.Helper()
		cancel()
		var got answer
		_ = json.Unmarshal((<-done).Body.Bytes(), &got)
		return got
	}
}

// Ownership has one attempt at a time: a Connect that timed out, followed
// by another and by the first's CYFR again, is numbered anew each time, and
// main's answer to an earlier number neither opens nor ends the one waiting,
// though it names the same CYFR.
func TestAnAnswerToAnEarlierAttemptChangesNothing(t *testing.T) {
	const first, second = "https://cyfr.example.com:8443", "https://cyfr.example.com:9443"
	a := newApp(t, t.TempDir(), offline())
	var attempts []uint64
	for _, home := range []string{first, second} {
		giveUp := a.cancellable(t, home)
		m := a.next(t)
		if m.Type != TypeHome || m.Home != home {
			t.Fatalf("main heard %+v", m)
		}
		attempts = append(attempts, m.Attempt)
		if got := giveUp(); got.Next != "" || got.Error == "" {
			t.Fatalf("a Connect given up answered %+v", got)
		}
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": first})
	current := a.next(t).Attempt
	if attempts[0] != 1 || attempts[1] != 2 || current != 3 {
		t.Fatalf("the attempts were numbered %v and %d", attempts, current)
	}
	for _, stale := range []uint64{attempts[0], attempts[1], current + 1} {
		a.HomeReady(first, stale)
		a.HomeReady(second, stale)
	}
	a.HomeReady(second, current)
	select {
	case got := <-done:
		t.Fatalf("an answer to another attempt ended the one waiting: %+v", got)
	case <-time.After(100 * time.Millisecond): // sleep-ok: how long the test watches for what must not happen
	}
	a.quiet(t)
	if a.isOpen() {
		t.Fatal("an answer to another attempt opened a CYFR")
	}
	a.HomeReady(first, current)
	if got := answered(t, done); got.Next != "/" || got.Home != first {
		t.Fatalf("the current attempt answered %+v", got)
	}
	a.opened(t, first)
}

// An answer for a Connect that timed out, arriving while the next reads
// its CYFR, locks nothing and ends nothing: that Connect proposes and opens.
func TestALateAnswerDuringTheNextDiscoveryChangesNothing(t *testing.T) {
	const first, second = "https://cyfr.example.com", "https://bob.example.com"
	a := newApp(t, t.TempDir(), offline())
	giveUp := a.cancellable(t, first)
	timedOut := a.next(t)
	giveUp()
	reading, release := make(chan struct{}), make(chan struct{})
	discover := a.Discover
	a.Discover = func(ctx context.Context, c *http.Client, home string) (account.Discovered, error) {
		close(reading)
		<-release
		if err := ctx.Err(); err != nil {
			return account.Discovered{}, err
		}
		return discover(ctx, c, home)
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": second})
	<-reading
	a.HomeReady(first, timedOut.Attempt)
	a.quiet(t)
	close(release)
	if m := a.next(t); m.Type != TypeHome || m.Home != second {
		t.Fatalf("the Connect in discovery proposed nothing: %+v", m)
	}
	a.ready(second)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("the Connect in discovery answered %+v", got)
	}
}

// Nothing is written to main while holding what a lock needs: with main's
// pipe never read, and every message given to it through the writer's
// queue, as desktop-serve gives them (cmd's runDesktopServe), a lock
// returns within its bound while a Connect's proposal waits for main, and
// once main was told the CYFR opened.
func TestALockWaitsOnNoProposalOrOpenedMainHasNotRead(t *testing.T) {
	for _, at := range []string{"the proposal", "opened"} {
		t.Run(at, func(t *testing.T) {
			a := newApp(t, t.TempDir(), offline())
			read, write := io.Pipe()
			t.Cleanup(func() { read.Close() })
			to := NewWriter(write, nil)
			heard := a.Tell
			a.Tell = func(m Message) {
				heard(m)
				_ = to.Queue(m)
			}
			done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
			if m := a.next(t); m.Type != TypeHome {
				t.Fatalf("main was proposed %+v", m)
			}
			if at == "opened" {
				// Main's answer waits on nothing of the test's: a write held
				// under the service's mutex shows as no answer to the Connect.
				go a.ready("https://cyfr.example.com")
				if got := answered(t, done); got.Next != "/" {
					t.Fatalf("Connect answered %+v", got)
				}
				a.opened(t, "https://cyfr.example.com")
			}
			locked := make(chan struct{})
			go func() {
				defer close(locked)
				a.Lock("Locked.")
			}()
			select {
			case <-locked:
			case <-time.After(2 * time.Second):
				t.Fatal("the lock waited on main")
			}
		})
	}
}

// Everything begun for a folder's CYFR ends as the app lets go of it: a
// reading the app made and did not select at once (a press whose CYFR did
// not answer), the CYFR selected as the app leaves it, locks, signs out, ends
// or loses its connection, and none before.
func TestTheAppEndsWhatAFolderBeganAsItLetsGo(t *testing.T) {
	for name, letGo := range map[string]func(a *app, open *shell.Config){
		"left":       func(a *app, _ *shell.Config) { a.Leave(1) },
		"ended":      func(a *app, _ *shell.Config) { a.End() },
		"locked":     func(a *app, _ *shell.Config) { a.Lock("Locked."); a.retiring.Wait() },
		"signed out": func(a *app, _ *shell.Config) { a.SignOut(); a.retiring.Wait() },
		// As the shell does at its channel's end: its lock, then that its
		// channel has been closed.
		"lost": func(a *app, open *shell.Config) { a.sh.Lock("CYFR stopped answering."); open.Lost() },
	} {
		t.Run(name, func(t *testing.T) {
			var running atomic.Bool
			a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
			var works []*shell.Work
			var mu sync.Mutex
			read := a.Local
			a.Local = func(project string) (Local, error) {
				l, err := read(project)
				l.Work = shell.NewWork(t.Context())
				mu.Lock()
				works = append(works, l.Work)
				mu.Unlock()
				return l, err
			}
			// The lock's hide, the first act after locked, finds the CYFR's
			// Work not yet ended: the lock's one entry runs before the let-go.
			var hides, endedAtHide atomic.Int32
			var open *shell.Config
			adapt := a.Shell
			a.Shell = func(c *shell.Config) {
				adapt(c)
				if c.SignIn != nil {
					return
				}
				open = c
				hide := c.Restart
				c.Restart = func() {
					mu.Lock()
					hides.Add(1)
					if works[len(works)-1].Context().Err() != nil {
						endedAtHide.Add(1)
					}
					mu.Unlock()
					hide()
				}
			}
			a.post(t, "/bootstrap/connect", map[string]string{"address": localAddress, "kept": "true"})
			running.Store(true)
			a.openedFolder(t)
			mu.Lock()
			unselected, selected := works[:len(works)-1], works[len(works)-1]
			mu.Unlock()
			if len(unselected) == 0 {
				t.Fatal("the app read the folder only to select it")
			}
			for _, w := range unselected {
				if w.Context().Err() == nil {
					t.Fatal("a reading the app did not select was not ended")
				}
			}
			if selected.Context().Err() != nil {
				t.Fatal("the CYFR selected was ended while the app held it")
			}
			letGo(a, open)
			if selected.Context().Err() == nil {
				t.Fatal("the CYFR the app let go of was not ended")
			}
			if hides.Load() != 1 || endedAtHide.Load() != 0 {
				t.Fatalf("%d hides, %d of which found the CYFR's Work ended already: the let-go ran before the lock", hides.Load(), endedAtHide.Load())
			}
		})
	}
}

// waiting is whether ch has not answered within a moment.
func waiting(ch <-chan *httptest.ResponseRecorder) bool {
	select {
	case <-ch:
		return false
	case <-time.After(100 * time.Millisecond):
		return true
	}
}

// The chooser shows CYFR's folder, the one the service was given, and
// nothing changes it: the routes that once asked main for another folder
// are refused as any route the chooser does not have, with its token and
// its headers, and main has no message that names one.
func TestTheChooserShowsCYFRsFolderAlone(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got.Folder != "/home/ada/cyfr" {
		t.Fatalf("the chooser was shown %+v", got)
	}
	unknown := a.request(t.Context(), "/bootstrap/unknown", map[string]string{}, nil)
	if unknown.Code != http.StatusNotFound {
		t.Fatalf("a route the chooser does not have answered %d %s", unknown.Code, unknown.Body)
	}
	for _, path := range []string{"/bootstrap/folder", "/bootstrap/pick"} {
		if w := a.request(t.Context(), path, map[string]string{}, nil); w.Code != unknown.Code || w.Body.String() != unknown.Body.String() {
			t.Errorf("%s answered %d %s, not as a route the chooser does not have", path, w.Code, w.Body)
		}
	}
	if _, err := ReadFromMain([]byte(`{"version":2,"type":"folder-picked","path":"/home/ada/elsewhere","epoch":0,"pick":0}`)); !errors.Is(err, ErrRefused) {
		t.Errorf("main's folder-picked was read (%v)", err)
	}
	if got := a.post(t, "/bootstrap/state", map[string]string{}); got.Folder != "/home/ada/cyfr" {
		t.Fatalf("the chooser was shown %+v after", got)
	}
	a.quiet(t)
}

// The chooser's Docker check is cyfr's question, asked at each press, and
// its answer is what Docker said: a lock meanwhile answers locked.
func TestTheChooserAsksDockerAtEachCheck(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	if got := a.post(t, "/bootstrap/docker", map[string]string{}); got.Docker != nil || got.Error == "" {
		t.Fatalf("an app that cannot set CYFR up here answered %+v", got)
	}
	var asked atomic.Int32
	answers := []DockerAnswer{
		{Sentence: "Docker does not answer this account", Commands: []string{"sudo apt-get update"}, Profile: "the profile"},
		{Ready: true},
	}
	a.Docker = func(context.Context) DockerAnswer { return answers[asked.Add(1)-1] }
	if got := a.post(t, "/bootstrap/docker", map[string]string{}); got.Docker == nil || got.Docker.Ready ||
		got.Docker.Sentence != answers[0].Sentence || len(got.Docker.Commands) != 1 || got.Docker.Profile != answers[0].Profile {
		t.Fatalf("the first check answered %+v", got)
	}
	if got := a.post(t, "/bootstrap/docker", map[string]string{}); got.Docker == nil || !got.Docker.Ready {
		t.Fatalf("Check again answered %+v", got)
	}
	if n := asked.Load(); n != 2 {
		t.Fatalf("Docker was asked %d times for two checks", n)
	}
	held, entered := make(chan struct{}), make(chan struct{})
	a.Docker = func(context.Context) DockerAnswer { close(entered); <-held; return DockerAnswer{Ready: true} }
	check := a.connect(t, "/bootstrap/docker", map[string]string{})
	<-entered
	a.locks(t)
	close(held)
	if got := answered(t, check); got.Docker != nil || got.Error != lockedSentence {
		t.Fatalf("a check across a lock answered %+v", got)
	}
}

// settingUp is a Setup the test drives: each run's steps and end come from
// the test, and runs counts the runs begun.
type settingUp struct {
	runs    atomic.Int32
	steps   chan string
	stepped chan struct{}
	ends    chan error
	ctxs    chan context.Context
}

func driveSetup(a *app) *settingUp {
	d := &settingUp{steps: make(chan string), stepped: make(chan struct{}), ends: make(chan error), ctxs: make(chan context.Context, 4)}
	a.Setup = func(ctx context.Context, _ string, step func(string)) error {
		d.runs.Add(1)
		d.ctxs <- ctx
		for {
			select {
			case s := <-d.steps:
				step(s)
				d.stepped <- struct{}{}
			case err := <-d.ends:
				return err
			}
		}
	}
	return d
}

// step has the setup begin its step s, and returns once the service
// holds it: what the chooser reads next includes it.
func (d *settingUp) step(s string) {
	d.steps <- s
	<-d.stepped
}

// The service's end ends the chooser's unbounded wait for a setup's next
// step, and an ended service offers no setup's state.
// A setup in flight is a person's run: the service's end does not stop
// it; cyfr's exit after it ends the run's stdin, which part B's work
// stops at, never killed (tests/setup-proof/app.sh, its quit row).
func TestTheServicesEndEndsTheChoosersWaitsAndLeavesASetupRunning(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	d := driveSetup(a)
	started := a.post(t, "/bootstrap/start", map[string]string{})
	setupCtx := <-d.ctxs
	step := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		raw, _ := json.Marshal(map[string]any{"seen": started.Setup.Seq})
		r := httptest.NewRequest(http.MethodPost, "http://"+shell.Listen+"/bootstrap/setup", strings.NewReader(string(raw)))
		r.Host = shell.Listen
		r.Header.Set("Origin", shell.Origin)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set(RunHeader, a.Token)
		w := httptest.NewRecorder()
		a.ServeHTTP(w, r)
		step <- w
	}()
	if !waiting(step) {
		t.Fatal("the wait answered before anything happened")
	}
	a.End()
	select {
	case w := <-step:
		if w.Code != http.StatusServiceUnavailable || strings.Contains(w.Body.String(), "steps") {
			t.Fatalf("the setup's wait answered %d %s at the service's end", w.Code, w.Body)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the setup's wait outlived the service")
	}
	for _, path := range []string{"/bootstrap/state", "/bootstrap/setup"} {
		if w := a.request(context.Background(), path, map[string]string{}, nil); w.Code != http.StatusServiceUnavailable || strings.Contains(w.Body.String(), "steps") {
			t.Fatalf("the ended service answered %s %d %s", path, w.Code, w.Body)
		}
	}
	if setupCtx.Err() != nil {
		t.Fatal("the service's end stopped the person's setup")
	}
	d.ends <- nil
}

// A chooser request that passed ServeHTTP's check before End finished
// is admitted or refused in the hold that decides the end: it answers 503
// at once and never parks, a setup's wait among them, and one that acts
// begins nothing.
func TestARequestThatLostTheRaceWithTheEndAnswersAtOnce(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	d := driveSetup(a)
	started := a.post(t, "/bootstrap/start", map[string]string{})
	<-d.ctxs
	t.Cleanup(func() { d.ends <- nil })
	a.End()
	for _, c := range []struct{ path, body string }{
		{"/bootstrap/setup", `{"seen":` + strconv.FormatUint(started.Setup.Seq, 10) + `}`},
		// A request that acts is refused there too, and begins nothing.
		{"/bootstrap/start", `{"run":1}`},
	} {
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		r := httptest.NewRequestWithContext(ctx, http.MethodPost, "http://"+shell.Listen+c.path, strings.NewReader(c.body))
		r.Host = shell.Listen
		r.Header.Set("Origin", shell.Origin)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set(RunHeader, a.Token)
		w := httptest.NewRecorder()
		// Past ServeHTTP's check, as a request is that paused there.
		a.bootstrap(w, r)
		parked := ctx.Err() != nil
		cancel()
		if parked || w.Code != http.StatusServiceUnavailable {
			t.Fatalf("%s after the end answered %d %s, parked until its deadline: %v", c.path, w.Code, w.Body, parked)
		}
	}
	if d.runs.Load() != 1 {
		t.Fatalf("%d setups ran", d.runs.Load())
	}
}

// setupAfter is the setup's state once it changed past seen, within 5 s.
func (a *app) setupAfter(t *testing.T, seen uint64) SetupState {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	raw, _ := json.Marshal(map[string]any{"seen": seen})
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, "http://"+shell.Listen+"/bootstrap/setup", strings.NewReader(string(raw)))
	r.Host = shell.Listen
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set(RunHeader, a.Token)
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	var got answer
	if json.Unmarshal(w.Body.Bytes(), &got) != nil || got.Setup == nil {
		t.Fatalf("the setup answered %d %s", w.Code, w.Body)
	}
	return *got.Setup
}

// Set up and start sets up the folder shown, one at a time: pressed again
// while one runs it begins none, and again after one failed it begins the
// next. Its steps and its end reach the chooser as they come.
func TestSetUpAndStartRunsOneSetupAtATime(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	if got := a.post(t, "/bootstrap/start", map[string]string{}); got.Setup != nil || got.Error == "" {
		t.Fatalf("an app that cannot set CYFR up here answered %+v", got)
	}
	d := driveSetup(a)
	first := a.post(t, "/bootstrap/start", map[string]string{})
	if first.Setup == nil || first.Setup.Folder != "/home/ada/cyfr" || len(first.Setup.Steps) != 0 {
		t.Fatalf("Set up and start answered %+v", first)
	}
	<-d.ctxs
	d.step("files")
	if s := a.setupAfter(t, first.Setup.Seq); !slices.Equal(s.Steps, []string{"files"}) || s.Done || s.Error != "" {
		t.Fatalf("the first step answered %+v", s)
	}
	if again := a.post(t, "/bootstrap/start", map[string]string{}); again.Setup == nil || !slices.Equal(again.Setup.Steps, []string{"files"}) {
		t.Fatalf("pressed again while one runs, it answered %+v, not the run in progress", again)
	}
	seen := a.setupAfter(t, 0).Seq
	d.ends <- errors.New("Docker does not answer this account. Nothing was written")
	failed := a.setupAfter(t, seen)
	if failed.Error != "Docker does not answer this account. Nothing was written" || failed.Done {
		t.Fatalf("a failed setup answered %+v", failed)
	}
	if got := a.post(t, "/bootstrap/open", map[string]string{"run": "1"}); got.Next != "" || got.Error == "" {
		t.Fatalf("a failed setup opened: %+v", got)
	}
	retry := a.post(t, "/bootstrap/start", map[string]string{"run": strconv.FormatUint(failed.Run, 10)})
	<-d.ctxs
	if retry.Setup == nil || retry.Setup.Error != "" || len(retry.Setup.Steps) != 0 || retry.Setup.Seq <= failed.Seq || d.runs.Load() != 2 {
		t.Fatalf("Try again answered %+v after %d runs", retry, d.runs.Load())
	}
	d.ends <- nil
	if s := a.setupAfter(t, retry.Setup.Seq); !s.Done {
		t.Fatalf("the setup ended %+v", s)
	}
	a.quiet(t)
}

// No lock ends a setup: its run goes on, the chooser shown once the app is
// unlocked shows its progress again, and nothing opens by itself.
func TestASetupGoesOnThroughALockAndShowsAgain(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	d := driveSetup(a)
	a.post(t, "/bootstrap/start", map[string]string{})
	ctx := <-d.ctxs
	d.step("files")
	a.locks(t)
	d.step("settings")
	a.unlocks(t)
	shown := a.post(t, "/bootstrap/state", map[string]string{})
	if shown.Setup == nil || !slices.Equal(shown.Setup.Steps, []string{"files", "settings"}) || shown.Next != "" {
		t.Fatalf("the chooser after the lock was shown %+v", shown)
	}
	if ctx.Err() != nil {
		t.Fatal("the lock ended the setup")
	}
	d.ends <- nil
	if s := a.setupAfter(t, shown.Setup.Seq); !s.Done {
		t.Fatalf("the setup ended %+v", s)
	}
	a.quiet(t)
}

// A lock ends the chooser's wait for the setup's next step.
func TestALockEndsTheWaitForASetupsStep(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	d := driveSetup(a)
	started := a.post(t, "/bootstrap/start", map[string]string{})
	<-d.ctxs
	raw, _ := json.Marshal(map[string]any{"seen": started.Setup.Seq})
	waited := make(chan answer, 1)
	go func() {
		r := httptest.NewRequest(http.MethodPost, "http://"+shell.Listen+"/bootstrap/setup", strings.NewReader(string(raw)))
		r.Host = shell.Listen
		r.Header.Set("Origin", shell.Origin)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set(RunHeader, a.Token)
		w := httptest.NewRecorder()
		a.ServeHTTP(w, r)
		var got answer
		_ = json.Unmarshal(w.Body.Bytes(), &got)
		waited <- got
	}()
	select {
	case got := <-waited:
		t.Fatalf("the wait answered before anything happened: %+v", got)
	case <-time.After(100 * time.Millisecond):
	}
	a.Lock("Locked.")
	if got := answered(t, waited); got.Error != lockedSentence {
		t.Fatalf("a lock left the wait %+v", got)
	}
	d.ends <- nil
}

// The CYFR set up opens on Open, or on the chooser that pressed Set up and
// start as it ends, as a folder's CYFR opens: main told home, then opened,
// its first hello bringing the setup token while no one is set up there,
// which main is told nothing of. Nothing opens while
// no CYFR is set up in the folder, or while its setup runs.
func TestTheCYFRSetUpOpensOnceDone(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	a.Folder = localFolder
	var setUp atomic.Bool
	a.Local = settingUpLocal(&setUp, func() string { return "a-setup-token" })
	d := driveSetup(a)
	token, _ := a.broughtBy()
	if got := a.post(t, "/bootstrap/open", map[string]string{}); got.Error == "" || got.Next != "" {
		t.Fatalf("nothing set up opened: %+v", got)
	}
	a.post(t, "/bootstrap/start", map[string]string{})
	<-d.ctxs
	if got := a.post(t, "/bootstrap/open", map[string]string{"run": "1"}); got.Error == "" {
		t.Fatalf("a setup still running opened: %+v", got)
	}
	seen := a.setupAfter(t, 0).Seq
	setUp.Store(true)
	d.ends <- nil
	if s := a.setupAfter(t, seen); !s.Done {
		t.Fatalf("the setup ended %+v", s)
	}
	done := a.connect(t, "/bootstrap/open", map[string]string{"run": "1"})
	if m := a.next(t); !reflect.DeepEqual(m, Message{Type: TypeHome, Home: localAddress, Attempt: 1}) || *token != "a-setup-token" {
		t.Fatalf("main heard %+v, and the first hello brings %q, not the folder's setup token", m, *token)
	}
	a.ready(localAddress)
	if got := answered(t, done); got.Next != "/" || got.Home != localAddress {
		t.Fatalf("Open answered %+v", got)
	}
	a.opened(t, localAddress)
}

// The setup token follows the CYFR's state, not the press: after a
// relaunch, the first hello of Connect to the folder just set up brings it
// while no one is set up there, and none once someone is.
func TestAFolderCarriesItsSetupTokenWhileNoOneIsSetUpThere(t *testing.T) {
	for _, c := range []struct {
		name, token string
	}{{"no one set up", "a-setup-token"}, {"its first person set up", ""}} {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			setUp := new(atomic.Bool)
			first := newApp(t, dir, offline())
			first.Folder = localFolder
			first.Local = settingUpLocal(setUp, func() string { return c.token })
			first.Setup = func(context.Context, string, func(string)) error { setUp.Store(true); return nil }
			started := first.post(t, "/bootstrap/start", map[string]string{})
			if s := first.setupAfter(t, started.Setup.Seq); !s.Done {
				t.Fatalf("the setup ended %+v", s)
			}
			first.End()
			next := newApp(t, dir, offline())
			next.Local = settingUpLocal(setUp, func() string { return c.token })
			brought, _ := next.broughtBy()
			shown := next.post(t, "/bootstrap/state", map[string]string{})
			done := next.connect(t, "/bootstrap/connect", map[string]string{"address": shown.Home})
			m := next.next(t)
			next.ready(localAddress)
			answered(t, done)
			if m.Type != TypeHome || *brought != c.token {
				t.Fatalf("Connect after the relaunch proposed %+v, its first hello bringing %q, want %q", m, *brought, c.token)
			}
		})
	}
}

// A setup that finished while the list holds another CYFR adds the folder
// beside it, as the CYFR selected last, and the folder it set up opens from
// the setup screen, its folder chosen: Open CYFR is offered there for a
// folder set up already.
func TestASetupBesideAnotherCYFRIsAddedAndOpensFromItsFolder(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	dir := t.TempDir()
	a := rememberLocal(t, dir, account.DefaultDirectory, &running)
	other := "/home/ada/new-cyfr"
	a.Folder = other
	setUp := new(atomic.Bool)
	remembered := a.Local
	a.Local = func(project string) (Local, error) {
		if project == localFolder {
			return remembered(project)
		}
		if !setUp.Load() || project != other {
			return Local{}, errors.New("no CYFR is set up in " + project)
		}
		return Local{Shell: shell.Config{Address: "http://h-xeypbemm44chehc5.localhost:4100", Client: offline(), Directory: account.DefaultDirectory},
			Answers: func(context.Context) error { return nil }}, nil
	}
	a.Setup = func(context.Context, string, func(string)) error { setUp.Store(true); return nil }
	started := a.post(t, "/bootstrap/start", map[string]string{})
	done := a.setupAfter(t, started.Setup.Seq)
	if !done.Done || done.Error != "" {
		t.Fatalf("the setup ended %+v", done)
	}
	if home, c := a.last(t); home != "http://h-xeypbemm44chehc5.localhost:4100" || c.Project != other {
		t.Fatalf("the list's last is %s, %+v", home, c)
	}
	if l, _ := a.homes().Load(); l.Homes[localAddress].Project != localFolder {
		t.Fatalf("the CYFR beside it is gone: %+v", l)
	}
	// The app started again: the CYFR set up last is offered, and the
	// folder set up, once chosen, offers Open CYFR, which opens it.
	a.End()
	next := newApp(t, dir, offline())
	next.Folder, next.Local = other, a.Local
	shown := next.post(t, "/bootstrap/state", map[string]string{})
	if shown.Home != "http://h-xeypbemm44chehc5.localhost:4100" || shown.Folder != other || !shown.Found {
		t.Fatalf("the app started again shows %+v", shown)
	}
	opening := next.connect(t, "/bootstrap/open", map[string]string{})
	if m := next.next(t); m.Type != TypeHome || m.Home != "http://h-xeypbemm44chehc5.localhost:4100" {
		t.Fatalf("Open CYFR proposed %+v", m)
	}
	next.ready("http://h-xeypbemm44chehc5.localhost:4100")
	if got := answered(t, opening); got.Next != "/" {
		t.Fatalf("Open CYFR answered %+v", got)
	}
}

// settingUpLocal reads localFolder's CYFR once setUp holds, answering, its
// setup token what token answers (none once its first person is set up).
func settingUpLocal(setUp *atomic.Bool, token func() string) func(string) (Local, error) {
	return func(project string) (Local, error) {
		if !setUp.Load() || project != localFolder {
			return Local{}, errors.New("no CYFR is set up in " + project)
		}
		return Local{Shell: shell.Config{Address: localAddress, Client: offline(), Directory: account.DefaultDirectory,
			SetupToken: func(context.Context) (string, http.RoundTripper) { return token(), nil }},
			Answers: func(context.Context) error { return nil }}, nil
	}
}

// Images take their time to download: the wait for a setup's next step
// outlives the bound every other chooser request has.
func TestASetupsStepIsWaitedForUnbounded(t *testing.T) {
	bound := chooserBound
	chooserBound = 20 * time.Millisecond
	t.Cleanup(func() { chooserBound = bound })
	a := newApp(t, t.TempDir(), nil)
	d := driveSetup(a)
	started := a.post(t, "/bootstrap/start", map[string]string{})
	<-d.ctxs
	next := make(chan SetupState, 1)
	go func() { next <- a.setupAfter(t, started.Setup.Seq) }()
	time.Sleep(100 * time.Millisecond) // past the bound, with no step
	d.step("images")
	select {
	case s := <-next:
		if !slices.Equal(s.Steps, []string{"images"}) {
			t.Fatalf("the wait answered %+v", s)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the wait did not answer the step")
	}
	d.ends <- nil
}

// A setup's Start sets CYFR up in CYFR's folder, the one the service was
// given, and answers it.
func TestStartSetsUpCYFRsFolder(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	ran := make(chan string, 1)
	a.Setup = func(_ context.Context, folder string, _ func(string)) error { ran <- folder; return nil }
	if got := a.post(t, "/bootstrap/start", map[string]string{}); got.Setup == nil || got.Setup.Folder != a.Folder {
		t.Fatalf("Start answered %+v", got)
	}
	if folder := <-ran; folder != a.Folder {
		t.Fatalf("setup ran in %s", folder)
	}
}

// A Start that arrives again, late, for a setup already begun does
// nothing: the setup done stays done, and none runs again.
func TestADuplicateStartDoesNothing(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	var runs atomic.Int32
	a.Setup = func(context.Context, string, func(string)) error { runs.Add(1); return nil }
	started := a.post(t, "/bootstrap/start", map[string]string{})
	if s := a.setupAfter(t, started.Setup.Seq); !s.Done {
		t.Fatal("the setup did not finish")
	}
	again := a.post(t, "/bootstrap/start", map[string]string{})
	if again.Setup == nil || !again.Setup.Done || again.Setup.Run != 1 || runs.Load() != 1 {
		t.Fatalf("a duplicate Start answered %+v after %d runs", again, runs.Load())
	}
}

// Set up and start pressed on a page that names the setup done, as every
// chooser loaded after it does, sets CYFR up again: a CYFR stopped since is
// started, and the page is never left with a setup it cannot start.
func TestStartAfterASetupDoneSetsUpAgain(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	var runs atomic.Int32
	a.Setup = func(context.Context, string, func(string)) error { runs.Add(1); return nil }
	started := a.post(t, "/bootstrap/start", map[string]string{})
	if s := a.setupAfter(t, started.Setup.Seq); !s.Done {
		t.Fatal("the setup did not finish")
	}
	shown := a.post(t, "/bootstrap/state", map[string]string{})
	again := a.post(t, "/bootstrap/start", map[string]string{"run": strconv.FormatUint(shown.Setup.Run, 10)})
	if again.Setup == nil || again.Setup.Done || again.Setup.Run != 2 {
		t.Fatalf("Set up and start after a setup done answered %+v", again)
	}
	if s := a.setupAfter(t, again.Setup.Seq); !s.Done || runs.Load() != 2 {
		t.Fatalf("the second setup ended %+v after %d runs", s, runs.Load())
	}
}

// The chooser that pressed Set up and start opens its CYFR as the setup
// ends: from before a lock, however late it arrives, the app unlocked again
// too, it opens nothing.
func TestAnOpenFromBeforeALockOpensNothing(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	a.Folder = localFolder
	a.Setup = func(context.Context, string, func(string)) error { return nil }
	before := a.post(t, "/bootstrap/state", map[string]string{}).Epoch
	started := a.post(t, "/bootstrap/start", map[string]string{})
	if s := a.setupAfter(t, started.Setup.Seq); !s.Done {
		t.Fatal("the setup did not finish")
	}
	a.locks(t)
	a.unlocks(t)
	got := a.post(t, "/bootstrap/open", map[string]string{"run": "1", "epoch": strconv.FormatUint(before, 10)})
	if got.Error != lockedSentence || got.Next != "" {
		t.Fatalf("an open from before the lock answered %+v", got)
	}
	a.quiet(t)
}

// What a person set up is remembered as the setup ends: the app started
// again offers it, its address in the field, as the CYFR selected last,
// which the chooser presses by itself once.
func TestTheFolderSetUpIsOfferedAfterTheAppStartsAgain(t *testing.T) {
	dir := t.TempDir()
	a := newApp(t, dir, nil)
	a.Folder = localFolder
	a.Setup = func(context.Context, string, func(string)) error { return nil }
	local := func(string) (Local, error) {
		return Local{Shell: shell.Config{Address: "http://box.example.test:4000", Directory: account.DefaultDirectory},
			Answers: func(context.Context) error { return nil }}, nil
	}
	a.Local = local
	started := a.post(t, "/bootstrap/start", map[string]string{})
	if s := a.setupAfter(t, started.Setup.Seq); !s.Done {
		t.Fatalf("the setup ended %+v", s)
	}
	// Open proposes it; this cyfr ends before main answers.
	opening := a.connect(t, "/bootstrap/open", map[string]string{"run": "1"})
	if m := a.next(t); m.Type != TypeHome {
		t.Fatalf("Open proposed %+v", m)
	}
	a.End()
	answered(t, opening)
	next := newApp(t, dir, nil)
	next.Local = local
	if shown := next.post(t, "/bootstrap/state", map[string]string{}); shown.Home != "http://box.example.test:4000" || shown.Resume != "http://box.example.test:4000" {
		t.Fatalf("the app started again shows %+v", shown)
	}
	next.quiet(t)
}

// Every chooser request that acts and every message of main's that
// answers something carries what it was issued under, and is refused by
// the one rule (stale) when any of it is no longer so, changing nothing:
// what the chooser is shown, Resume included, the record, and what main
// hears. A route or a message added that acts and is not in these tables
// fails here by being absent.
func TestEveryRequestAndMessageThatActsIsRefusedWhenStale(t *testing.T) {
	routes := map[string]generation{
		"/bootstrap/connect": carriesEpoch,
		"/bootstrap/cancel":  carriesEpoch,
		"/bootstrap/start":   carriesEpoch | carriesRun,
		"/bootstrap/open":    carriesEpoch | carriesRun,
		"/bootstrap/box":     carriesEpoch,
		"/bootstrap/preview": carriesEpoch,
		"/bootstrap/change":  carriesEpoch,
	}
	for path, route := range chooserRoutes {
		if route.carries != routes[path] {
			t.Errorf("%s carries %b, and the table says %b", path, route.carries, routes[path])
		}
	}
	messages := map[string]generation{
		TypeHomeReady: carriesAttempt,
	}
	for _, typ := range fromMain {
		if mainCarries[typ] != messages[typ] {
			t.Errorf("%s carries %b, and the table says %b", typ, mainCarries[typ], messages[typ])
		}
	}
	fields := map[generation]string{carriesEpoch: "epoch", carriesRun: "run"}
	// A setup done (run 1) and a lock (epoch 1), the app unlocked again, with
	// a CYFR elsewhere remembered (Resume): what the page shows.
	shown := func(t *testing.T) (*app, *atomic.Int32) {
		a := newApp(t, t.TempDir(), offline())
		a.Folder = localFolder
		a.Local = func(string) (Local, error) {
			return Local{Shell: shell.Config{Address: localAddress, Client: offline(), Directory: account.DefaultDirectory},
				Answers: func(context.Context) error { return nil }}, nil
		}
		var runs atomic.Int32
		a.Setup = func(context.Context, string, func(string)) error { runs.Add(1); return nil }
		started := a.post(t, "/bootstrap/start", map[string]string{})
		a.setupAfter(t, started.Setup.Seq)
		// A CYFR elsewhere that admitted this device, selected last.
		seed(t, a.homes(), "https://cyfr.example.com", shell.ClientRecord{ClientID: "pcl_1", Certificate: json.RawMessage(`{"a":1}`)})
		a.locks(t)
		a.unlocks(t)
		return a, &runs
	}
	unchanged := func(t *testing.T, a *app, before answer, record string, runs *atomic.Int32, what string) {
		t.Helper()
		if after := a.post(t, "/bootstrap/state", map[string]string{}); !reflect.DeepEqual(after, before) || a.record(t) != record || runs.Load() != 1 {
			t.Fatalf("%s changed the chooser from %+v to %+v, the record from %s to %s, after %d runs", what, before, after, record, a.record(t), runs.Load())
		}
		a.quiet(t)
	}
	for path, carries := range routes {
		for field, name := range fields {
			if carries&field == 0 {
				continue
			}
			t.Run(path+" "+name, func(t *testing.T) {
				a, runs := shown(t)
				before, record := a.post(t, "/bootstrap/state", map[string]string{}), a.record(t)
				if before.Resume == "" || before.Epoch != 1 || before.Setup == nil || before.Setup.Run != 1 {
					t.Fatalf("the page shows %+v", before)
				}
				body := map[string]string{"epoch": "1", "run": "1", "address": localAddress}
				body[name] = "0"
				got := a.post(t, path, body)
				if got.Next != "" {
					t.Fatalf("with a stale %s, %s answered %+v", name, path, got)
				}
				if field == carriesEpoch && got.Error != lockedSentence {
					t.Fatalf("with a stale epoch, %s answered %+v", path, got)
				}
				unchanged(t, a, before, record, runs, path+" with a stale "+name)
			})
		}
	}
	// Answers to a proposal that is not the one waiting open nothing; the
	// one waiting is TestAnAnswerToAnEarlierAttemptChangesNothing's.
	a, runs := shown(t)
	before, record := a.post(t, "/bootstrap/state", map[string]string{}), a.record(t)
	a.HomeReady(localAddress, 7)
	unchanged(t, a, before, record, runs, "a home-ready to no proposal")
}

// A write to main that fails ends the service, the app being gone: with
// main's pipe closed after it read the proposal, before opened is written,
// the service ends once that write fails, and serves nothing afterwards,
// neither the device's pages nor the chooser.
func TestAWriteToMainThatFailsEndsTheService(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	read, write := io.Pipe()
	to := NewWriter(write, a.End)
	heard := a.Tell
	a.Tell = func(m Message) {
		heard(m)
		_ = to.Queue(m)
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": "cyfr.example.com"})
	if m := a.next(t); m.Type != TypeHome {
		t.Fatalf("main was proposed %+v", m)
	}
	if _, err := bufio.NewReader(read).ReadString('\n'); err != nil {
		t.Fatal(err)
	}
	read.Close()
	a.ready("https://cyfr.example.com")
	answered(t, done)
	a.opened(t, "https://cyfr.example.com")
	deadline := time.Now().Add(5 * time.Second)
	for a.get("/").Code != http.StatusServiceUnavailable && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond) // sleep-ok: polls the writer's own goroutine, bounded
	}
	if w := a.get("/"); w.Code != http.StatusServiceUnavailable {
		t.Fatalf("after the write of opened failed the device's pages answered %d", w.Code)
	}
	if w := a.get("/bootstrap/"); w.Code != http.StatusServiceUnavailable {
		t.Fatalf("after the write of opened failed the chooser answered %d", w.Code)
	}
}

// A lock tells main without waiting for main to take it: with main reading
// nothing, the lock returns all the same.
func TestALockTellsMainWithoutWaiting(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	told := make(chan Message, 1)
	a.Tell = func(m Message) { told <- m }
	locked := make(chan struct{})
	go func() {
		defer close(locked)
		a.Lock("Locked.")
	}()
	select {
	case <-locked:
	case <-time.After(2 * time.Second):
		t.Fatal("the lock waited for main")
	}
	if m := <-told; m.Type != TypeSignedOut {
		t.Fatalf("main was told %+v", m)
	}
}

// folderWork is the app with the folder remembered, every reading of it
// under the one Work returned.
func folderWork(t *testing.T) (*app, *shell.Work) {
	t.Helper()
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	work := shell.NewWork(t.Context())
	read := a.Local
	a.Local = func(project string) (Local, error) {
		l, err := read(project)
		l.Work = work
		return l, err
	}
	return a, work
}

// A folder's Work has its holder with no gap: the service holds it by the
// time main is told opened, under the same hold of its mutex that
// publishes the pages, so the End a failed write of opened makes ends it,
// and nothing attaches it after that End.
func TestAFailedOpenedWriteEndsTheFolderWork(t *testing.T) {
	a, work := folderWork(t)
	r, w := io.Pipe()
	t.Cleanup(func() { r.Close(); w.Close() })
	ended := make(chan struct{})
	to := NewWriter(w, func() {
		a.End()
		close(ended)
	})
	var heldAtOpened atomic.Bool
	tell := a.Tell
	a.Tell = func(m Message) {
		tell(m)
		if m.Type == TypeOpened {
			// Told under the service's mutex, which guards here.
			heldAtOpened.Store(a.here != nil && a.here.Work == work)
		}
		if err := to.Queue(m); err != nil {
			t.Error(err)
		}
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": localAddress})
	if _, err := bufio.NewReader(r).ReadString('\n'); err != nil {
		t.Fatal(err)
	}
	a.next(t)
	r.Close()
	a.ready(localAddress)
	answered(t, done)
	select {
	case <-ended:
	case <-time.After(5 * time.Second):
		t.Fatal("the failed write of opened did not end the service")
	}
	if !heldAtOpened.Load() {
		t.Fatal("main was told opened before the service held the folder's Work")
	}
	if work.Context().Err() == nil {
		t.Fatal("the failed write's End left the folder's Work alive")
	}
}

// A lock that lets go of the folder ends its Work on every way out: a hide
// that panics still ends it.
func TestLeavingEndsTheFolderWorkThoughTheHidePanics(t *testing.T) {
	a, work := folderWork(t)
	adapt := a.Shell
	a.Shell = func(c *shell.Config) {
		adapt(c)
		c.Restart = func() { panic("hide interrupted") }
	}
	a.openedFolder(t)
	func() {
		defer func() {
			if recover() != "hide interrupted" {
				t.Error("the hide did not panic")
			}
		}()
		a.lock("", true)
	}()
	if work.Context().Err() == nil {
		t.Fatal("the folder's Work outlived the panicking lock that let go of it")
	}
}

// A selection whose request ended while main's home-ready for it was also
// waiting commits nothing, whichever the service reads first: last stays
// the CYFR committed before it, in the app and on a box's screen.
func TestACancelledSelectionCommitsNothing(t *testing.T) {
	const first, next = "https://a.example.com", "https://b.example.com"
	for name, on := range map[string]func() *app{
		"the app":        func() *app { return newApp(t, t.TempDir(), offline()) },
		"a box's screen": func() *app { return newOnBox(t).app },
	} {
		t.Run(name, func(t *testing.T) {
			a := on()
			f := a.homes()
			seed(t, f, first, shell.ClientRecord{})
			for range 64 {
				sel, err := f.Select(next, shell.Typed)
				if err != nil {
					t.Fatal(err)
				}
				ctx, cancel := context.WithCancel(context.Background())
				// Both pending before the selection reads either: main's
				// answer and the request's end.
				a.Tell = func(m Message) {
					if m.Type == TypeHome {
						a.Service.ready <- struct{}{}
						cancel()
					}
				}
				got := a.selectHome(ctx, 0, sel, shell.Config{Address: next, Client: offline()}, nil, nil)
				cancel()
				if got.Next != "" || got.Error == "" {
					t.Fatalf("a cancelled selection answered %+v", got)
				}
				if l, err := f.Load(); err != nil || l.Last != first || len(l.Homes) != 1 {
					t.Fatalf("a cancelled selection moved the list to %+v (%v)", l, err)
				}
			}
		})
	}
}

// Where Connect refused a link's own text as not a whole link, the answer
// says so (Unread), for the chooser to say where to find the link again; a
// newer app's link is whole, and says to update the app alone.
func TestALinkNotWholeIsAnsweredUnread(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, _ := linkVector(t, "setup")
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text[:len(text)-3]}); got.Error == "" || !got.Unread {
		t.Fatalf("a cut link answered %+v", got)
	}
	newer := strings.Replace(text, "cyfr://link/1/", "cyfr://link/2/", 1)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": newer}); got.Error == "" || got.Unread {
		t.Fatalf("a newer link answered %+v", got)
	}
}

// A CYFR that could not be reached is said on the page in one sentence. The
// app's own output says of it the CYFR's scheme and host and, in fixed
// words, what kind of failure it was: never what the error says, which may
// quote an address with a setup token, an invitation or a ticket.
func TestWhyACYFRCouldNotBeReachedIsInTheAppsOutputInFixedWords(t *testing.T) {
	const secret = "c0ffee-secret"
	asked := func(err error) error {
		return &url.Error{Op: "Get", URL: "https://x.test/auth/passkey/complete/" + secret + "?token=" + secret, Err: err}
	}
	// What a client answers for a relative redirect that does not read: it
	// quotes it.
	broken := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", "auth/passkey/complete/"+secret+"%zz?token="+secret)
		w.WriteHeader(http.StatusFound)
	}))
	defer broken.Close()
	_, redirected := http.Get(broken.URL)
	if redirected == nil || !strings.Contains(redirected.Error(), secret) {
		t.Fatalf("the redirect was read, or its error holds nothing: %v", redirected)
	}
	gone, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	gone.Close()
	_, refused := http.Get("http://" + gone.Addr().String() + "/setup?token=" + secret)
	a := newApp(t, t.TempDir(), &http.Client{})
	for _, c := range []struct {
		err  error
		want string
	}{
		{refused, "refused"},
		{asked(syscall.ECONNRESET), "reset"},
		{asked(io.ErrUnexpectedEOF), "reset"},
		{asked(context.DeadlineExceeded), "timed out"},
		{asked(os.ErrDeadlineExceeded), "timed out"},
		{asked(&net.DNSError{Err: secret, Name: secret, IsNotFound: true}), "the name was not found"},
		{asked(&tls.CertificateVerificationError{Err: errors.New(secret)}), "the certificate"},
		{refusal.Status(http.StatusBadGateway), "an answer of status 502"},
		{websocket.CloseError{Code: websocket.StatusTryAgainLater, Reason: secret}, "an answer of status 1013"},
		{redirected, "other"},
		{errors.New("cyfr://link/1/4100/tcp/invite#" + secret + " Bearer " + secret + "\n" + secret), "other"},
	} {
		for _, kind := range []error{shell.ErrUnavailable, account.ErrUnreachable} {
			got, said := a.notOpenedSaying(t, "https://ada:"+secret+"@x.test:8443/setup?token="+secret+"#"+secret, fmt.Errorf("%w (%w)", kind, c.err))
			if !got.Retry || got.Error != shell.Sentence(kind) {
				t.Errorf("the page is told %+v", got)
			}
			if want := "the CYFR at https://x.test:8443 did not open: " + c.want + "\n"; said != want {
				t.Errorf("for %v the app's output held %q, not %q", c.err, said, want)
			}
		}
	}
}

// A CYFR's connection and an account service's keep the kind of what ended
// them, which the app's output says (why).
func TestWhatEndedARequestKeepsItsKind(t *testing.T) {
	down := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusServiceUnavailable) }))
	defer down.Close()
	gone := httptest.NewServer(http.NotFoundHandler())
	gone.Close()
	closing := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if c, err := websocket.Accept(w, r, nil); err == nil {
			c.Close(websocket.StatusTryAgainLater, "unavailable")
		}
	}))
	defer closing.Close()
	for _, c := range []struct{ at, want string }{
		{down.URL, "an answer of status 503"}, {gone.URL, "refused"}, {closing.URL, "an answer of status 1013"},
	} {
		_, err := shell.Dialer{Address: c.at}.Hello(t.Context(), shell.Hello{Key: []byte("key")}, nil, nil, nil, nil)
		if got := why(err); !errors.Is(err, shell.ErrUnavailable) || got != c.want {
			t.Errorf("a connection to it ended as %q (%v), not %q", got, err, c.want)
		}
	}
	for at, want := range map[string]string{down.URL: "an answer of status 503", gone.URL: "refused"} {
		_, err := account.Directory{URL: at}.Read(t.Context(), "ada")
		if got := why(err); !errors.Is(err, account.ErrUnreachable) || got != want {
			t.Errorf("an account service's request ended as %q (%v), not %q", got, err, want)
		}
	}
}

// notOpenedSaying is notOpened's answer for err, and what it wrote to the
// app's own output.
func (a *app) notOpenedSaying(t *testing.T, home string, err error) (answer, string) {
	t.Helper()
	r, w, piped := os.Pipe()
	if piped != nil {
		t.Fatal(piped)
	}
	stderr := os.Stderr
	os.Stderr = w
	got := a.notOpened(t.Context(), a.epoch, home, &signedIn{rec: &holder.Record{}}, err)
	os.Stderr = stderr
	w.Close()
	said, read := io.ReadAll(r)
	if read != nil {
		t.Fatal(read)
	}
	return got, string(said)
}
