// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/account/accounttest"
	"github.com/cyfr/codex/internal/disk"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/link"
)

// box is one screen under test: its shell, its pages and the CYFR it
// talks to.
type box struct {
	t        *testing.T
	home     *fakeHome
	shell    *Shell
	srv      *Server
	dir      string
	record   string
	restarts atomic.Int32
	// hidden hears each Restart, the hide a lock begins with.
	hidden chan struct{}
	now    atomic.Int64
	// proof is what the page's script keeps: the proof the last answer
	// that handed one over carried.
	proof string
}

// fixedDerivation puts back the derivation a person's key is made and
// opened under.
var fixedDerivation func()

// The shell's tests derive keys cheaply: their tables make and open a key a
// row, which at the fixed cost runs past the time Go and CI give a package.
func TestMain(m *testing.M) {
	fixedDerivation = holder.CheapDerivationForTests()
	os.Exit(m.Run())
}

// The shell makes a key, opens it and refuses a wrong passphrase under the
// fixed derivation too, on every system these tests run on.
func TestAKeyUnderTheFixedDerivationIsMadeOpenedAndRefused(t *testing.T) {
	t.Cleanup(func() { holder.CheapDerivationForTests() })
	fixedDerivation()
	home := newFakeHome(t)
	dir := t.TempDir()
	sh := device(t, home, dir, &memoryClients{}, "")
	p := enrolled(t, home, sh) // made, and opened by its first unlock
	rec, err := holder.Load(filepath.Join(dir, "key.json"))
	if err != nil {
		t.Fatal(err)
	}
	if b := rec.Software; b == nil || b.Time != 3 || b.MemoryKiB != 65536 || b.Threads != 4 || b.KeyLen != 32 {
		t.Fatalf("the key's record names %+v", b)
	}
	sh.Lock("")
	wrong := "abandon ability able about above zoo"
	sh.Unlock(t.Context(), []byte(wrong))
	if sh.Unlocked() || !strings.Contains(sh.View().Notice, "That is not this device's PIN or passphrase.") {
		t.Fatalf("a wrong passphrase: unlocked %v, %q", sh.Unlocked(), sh.View().Notice)
	}
	sh.Unlock(t.Context(), []byte(string(p)))
	if !sh.Unlocked() {
		t.Fatalf("the right passphrase did not open the key again: %q", sh.View().Notice)
	}
}

func newBox(t *testing.T, home *fakeHome, dir string) *box {
	t.Helper()
	return newBoxAt(t, home, dir, home.accounts.URL())
}

// newBoxAt is newBox at a CYFR whose account service is directory, its
// configuration changed by each of edit.
func newBoxAt(t *testing.T, home *fakeHome, dir, directory string, edit ...func(*Config)) *box {
	t.Helper()
	b := &box{t: t, home: home, dir: dir, record: filepath.Join(dir, "holder.json"), hidden: make(chan struct{}, 1)}
	b.now.Store(time.Now().UnixNano())
	cfg := Config{
		Address: home.address(), Client: home.srv.Client(), Record: b.record, DataDir: dir,
		Directory: directory,
		SetupToken: func(ctx context.Context) (string, http.RoundTripper) {
			if home.setupOpen(ctx) {
				return home.setupToken, nil
			}
			return "", nil
		},
		Restart: func() {
			b.restarts.Add(1)
			select {
			case b.hidden <- struct{}{}:
			default:
			}
		},
		Detect: func(string) disk.Report { return disk.Report{Root: disk.Encrypted, Data: disk.Unencrypted} },
		Now:    func() time.Time { return time.Unix(0, b.now.Load()) },
		Chip:   func() bool { return false },
		Style:  "main{margin:0}",
	}
	for _, e := range edit {
		e(&cfg)
	}
	sh, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	b.shell, b.srv = sh, &Server{Shell: sh, Work: NewWork(t.Context())}
	t.Cleanup(func() { sh.Lock("") })
	return b
}

func (b *box) do(method, path, origin string, fields url.Values) *httptest.ResponseRecorder {
	b.t.Helper()
	req := httptest.NewRequest(method, "http://"+Listen+path, strings.NewReader(fields.Encode()))
	if method == http.MethodPost {
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	if origin != "" {
		req.Header.Set("Origin", origin)
	}
	w := httptest.NewRecorder()
	b.srv.ServeHTTP(w, req)
	return w
}

// post is a form of the shell's own page, as its script sends it: with
// the proof the page keeps, unless the form names one, and keeping the
// proof an answer hands over.
func (b *box) post(path string, fields url.Values) *httptest.ResponseRecorder {
	if fields == nil {
		fields = url.Values{}
	}
	if !fields.Has("proof") {
		fields.Set("proof", b.proof)
	}
	w := b.do(http.MethodPost, path, Origin, fields)
	if p := proofIn(w); p != "" {
		b.proof = p
	}
	return w
}

func (b *box) page() string {
	return read(b.do(http.MethodGet, "/", "", nil).Body.String())
}

// handleSpan is an @name the pages keep on one line (handles).
var handleSpan = regexp.MustCompile(`<span class="handle">([^<]*)</span>`)

// read is a page's text as its sentences read: entities unescaped and each
// @name's span around it gone.
func read(page string) string { return html.UnescapeString(handleSpan.ReplaceAllString(page, "$1")) }

var refreshShape = regexp.MustCompile(`http-equiv="refresh" content="[0-9]+;url=([^"]+)"`)

// refreshed is the page the refresh of page goes to, which answers a GET.
func (b *box) refreshed(page string) string {
	b.t.Helper()
	m := refreshShape.FindStringSubmatch(page)
	if m == nil {
		b.t.Fatalf("the page names no page it refreshes to:\n%s", page)
	}
	w := b.do(http.MethodGet, m[1], "", nil)
	if w.Code != http.StatusOK {
		b.t.Fatalf("the refresh to %s answered %d", m[1], w.Code)
	}
	return body(w)
}

// hides waits for the hide a lock begins with. The lock marks the shell
// closed before it publishes its page and hides the screen, so a test that
// reads the page or the hides waits for this, not for Unlocked.
func (b *box) hides(what string) {
	b.t.Helper()
	select {
	case <-b.hidden:
	case <-time.After(10 * time.Second):
		b.t.Fatalf("never hidden: %s", what)
	}
}

func body(w *httptest.ResponseRecorder) string { return read(w.Body.String()) }

// otherPassphrase is a well-formed passphrase that is not p.
func otherPassphrase(t *testing.T, p string) string {
	for {
		q, err := holder.GeneratePassphrase()
		if err != nil {
			t.Fatal(err)
		}
		if q != p {
			return q
		}
	}
}

var codeShape = regexp.MustCompile(`<p class="code">([^<]+)</p>`)

// recoveryShape is a recovery code as the page draws it, each group's
// hyphen followed by the one place a line may break.
var recoveryShape = regexp.MustCompile(`<p class="code groups">((?:[^<]+-<wbr>)*[^<]+)</p>`)

// drawn is code as the recovery page draws it.
func drawn(code string) string { return strings.ReplaceAll(code, "-", "-<wbr>") }

// showsCode is whether page shows code, as typed or as the recovery page
// draws it.
func showsCode(page, code string) bool {
	return strings.Contains(page, code) || strings.Contains(page, drawn(code))
}

// shown is the passphrase a setup without a chip shows once, in the
// answer to Show the passphrase.
func (b *box) shown() string {
	b.t.Helper()
	w := b.post("/passphrase", url.Values{"way": {WayNew}}) // a page of the app's sign-in alone reads its way
	m := codeShape.FindStringSubmatch(body(w))
	if m == nil {
		b.t.Fatalf("Show the passphrase answered %d:\n%s", w.Code, body(w))
	}
	return m[1]
}

// setUp sets the box up as name, through the pages, to the recovery page,
// whose answer hands over the proof and shows the code, and answers its
// passphrase.
func (b *box) setUp(name string) string {
	b.t.Helper()
	p := b.shown()
	w := b.post("/setup", url.Values{"name": {name}, "secret": {p}, "again": {p}})
	if w.Code != http.StatusOK || proofIn(w) == "" || !recoveryShape.MatchString(w.Body.String()) {
		b.t.Fatalf("setup answered %d %q:\n%s", w.Code, w.Header().Get("Location"), w.Body.String())
	}
	return p
}

// recovery is the recovery code the page holding the proof fetches.
func (b *box) recovery() string {
	b.t.Helper()
	m := recoveryShape.FindStringSubmatch(body(b.post("/recovery", nil)))
	if m == nil {
		b.t.Fatal("the page holding the proof is shown no recovery code")
	}
	return strings.ReplaceAll(m[1], "<wbr>", "")
}

var toShape = regexp.MustCompile(`data-to="([^"]*)"`)

// ticketOf is the ticket an answer sends the browser on with: a redirect,
// or the page an unlock answers, whose script goes on to it.
func ticketOf(t *testing.T, w *httptest.ResponseRecorder, home *fakeHome) string {
	t.Helper()
	loc := w.Header().Get("Location")
	if m := toShape.FindStringSubmatch(w.Body.String()); w.Code == http.StatusOK && m != nil {
		loc = html.UnescapeString(m[1])
	}
	prefix := home.address() + "/auth/device/complete#"
	if (w.Code != http.StatusSeeOther && w.Code != http.StatusOK) || !strings.HasPrefix(loc, prefix) {
		t.Fatalf("answered %d %q, want to go on to %s<ticket>", w.Code, loc, prefix)
	}
	return strings.TrimPrefix(loc, prefix)
}

// client is the box's entry in its list of CYFRs, as the file holds it.
func (b *box) client() ClientRecord {
	l, err := Homes(filepath.Join(b.dir, "homes.json")).Load()
	if err != nil {
		b.t.Fatal(err)
	}
	return l.Homes[b.shell.cfg.Address]
}

// A device of a CYFR elsewhere keeps none of its data: its pages say
// nothing of a CYFR data volume, and still warn of its own system disk.
func TestADeviceOfACYFRElsewhereShowsNoDataVolume(t *testing.T) {
	home := newFakeHome(t)
	b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), func(c *Config) {
		c.DataDir = ""
		c.Detect = func(string) disk.Report { return disk.Report{Root: disk.Unencrypted, Data: disk.Unknown} }
	})
	page := b.page()
	if strings.Contains(page, "data volume") {
		t.Fatalf("a device of a CYFR elsewhere speaks of a data volume:\n%s", page)
	}
	if !strings.Contains(page, "whoever takes it reads what is on its system disk, which is not encrypted. ") {
		t.Fatalf("the device's own system disk is not warned of:\n%s", page)
	}
}

// A device whose disks both keep their data unencrypted is told so once,
// naming both, under the page's own heading.
func TestSetup_WarnsOnceOfEveryUnencryptedDisk(t *testing.T) {
	home := newFakeHome(t)
	for _, c := range []struct {
		both disk.State
		said string
	}{
		{disk.Unencrypted, "This device keeps data unencrypted: whoever takes it reads what is on its system disk and its CYFR data volume, which are not encrypted. " +
			"Keep this device where only people you trust can reach it, or install its system again with disk encryption turned on."},
		{disk.Unknown, "Whether this device's system disk and its CYFR data volume are encrypted could not be determined."},
	} {
		b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), func(cfg *Config) {
			cfg.Detect = func(string) disk.Report { return disk.Report{Root: c.both, Data: c.both} }
		})
		page := b.page()
		if strings.Count(page, `class="warn"`) != 1 || !strings.Contains(page, "<h1>Set up CYFR</h1>\n<p class=\"warn\">"+c.said+"</p>") {
			t.Errorf("both disks %v:\n%s", c.both, page)
		}
	}
}

// The page that asks the name says what it is, and the terms it names are a
// link the app opens in the person's browser; a box's screen, which has none,
// shows their address.
func TestSetup_SaysWhatTheNameIsAndLinksTheTerms(t *testing.T) {
	home := newFakeHome(t)
	home.accounts.Policy = &account.Policy{Version: "2026-10", URL: home.accounts.URL() + "/v1/legal/terms"}
	b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), func(c *Config) {
		c.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			if strings.HasSuffix(r.URL.Path, "/v1/legal/terms") {
				return nil, errors.New("the terms are out of reach")
			}
			return http.DefaultTransport.RoundTrip(r)
		})}
	})
	page := at(b, "/?way=new")
	if !strings.Contains(page, "One name for every CYFR. It's yours for life.") {
		t.Errorf("the name is asked for with no word on what it is:\n%s", page)
	}
	terms := home.accounts.Policy.URL
	if !strings.Contains(page, `The terms are at <span class="code"><a href="`+terms+`" target="_blank" rel="noopener">`+terms+`</a></span>`) {
		t.Errorf("the terms are no link:\n%s", page)
	}
	b.srv.Reachable = func(context.Context) error { return nil }
	becomesTrue(t, "the screen's setup page", func() bool { page = at(b, "/?way=new"); return strings.Contains(page, "The terms are at") })
	if !strings.Contains(page, `The terms are at <span class="code">`+terms+`</span>`) {
		t.Errorf("the box's screen:\n%s", page)
	}
}

// A box without a chip refuses six digits and sets up with the generated
// passphrase given twice: its key is written and its account composed,
// and the recovery code shown, before anything is sent; once the code is
// said saved, the account is made with the box its first device and the
// name its own, the box says hello under the setup token, and the browser
// goes into Prism with a one-time ticket in the fragment. Neither CYFR nor
// the account service hears the passphrase.
func TestSetup_MakesTheAccountAndOpensPrism(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())

	if !strings.Contains(b.page(), "This device keeps data unencrypted: whoever takes it reads what is on its CYFR data volume, which is not encrypted. "+
		"Keep this device where only people you trust can reach it, or install its system again with disk encryption turned on.") {
		t.Fatal("setup does not warn about the unencrypted data volume")
	}
	home.accounts.Down = true
	b.post("/setup", url.Values{"name": {"alice"}, "secret": {"123456"}, "again": {"123456"}})
	home.accounts.Down = false
	if page := b.page(); !strings.Contains(page, "needs the six-word passphrase") {
		t.Fatalf("six digits were not refused:\n%s", page)
	}
	if _, err := os.Stat(b.record); !os.IsNotExist(err) || home.heard("123456") || home.accounts.Writes != 0 {
		t.Fatal("a refused PIN made a key or reached anything")
	}

	p := b.setUp("alice")
	info, err := os.Stat(b.record)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("the key record: %v %v", info, err)
	}
	page := body(b.post("/recovery", nil))
	code := b.recovery()
	if !strings.HasPrefix(code, "CYFR-") || !strings.Contains(page, "<svg") || !strings.Contains(page, `id="print"`) || !strings.Contains(page, "@alice") {
		t.Fatalf("the recovery page shows no code, QR or Print:\n%s", page)
	}
	if home.accounts.Writes != 0 || len(home.hellosSeen()) != 0 {
		t.Fatal("something was sent before the recovery code was said saved")
	}
	w := b.post("/saved", nil)
	if ticket := ticketOf(t, w, home); ticket != "TICKET-ses_1" {
		t.Fatalf("ticket %q", ticket)
	}
	if showsCode(b.page(), code) {
		t.Fatal("the recovery code is still shown after I saved it")
	}
	rec, _ := holder.Load(b.record)
	identifier, _, err := account.DecodeRecoveryCode(code)
	if err != nil || rec.Identifier != identifier || rec.Directory != home.accounts.URL() {
		t.Fatalf("the record names %s, the code %s (%v)", rec.Identifier, identifier, err)
	}
	st := home.accounts.State(t, identifier)
	if _, listed := st.Key(account.Kid(rec.PublicKey)); !listed || home.accounts.Holder("alice") != identifier {
		t.Fatal("the account does not list the box, or does not hold the name")
	}
	hellos := home.hellosSeen()
	if len(hellos) != 1 || hellos[0]["identifier"] != identifier || hellos[0]["holder_kind"] != "software" ||
		hellos[0]["display_name"] != "CYFR screen" || hellos[0]["admission"].(map[string]any)["setup"] != home.setupToken {
		t.Fatalf("hellos %v", hellos)
	}
	if c := b.client(); c.ClientID != "pcl_1" || len(c.Certificate) == 0 {
		t.Fatalf("the client kept %+v", c)
	}
	if got := home.opsSeen(); !slices.Equal(got, []string{"session.unlock", "session.unlock"}) {
		t.Fatalf("operations %v", got)
	}
	if home.heard(p) || home.heard(strings.ReplaceAll(p, " ", "+")) {
		t.Fatal("CYFR heard the passphrase")
	}
	if caps := home.capabilities; len(caps) == 0 || !slices.Equal(caps[0], []string{"root_encrypted", "data_unencrypted"}) {
		t.Fatalf("capabilities %v", caps)
	}
}

// A lost answer to a write is sent again by Try again with the same bytes:
// the account is made once.
func TestSetup_ALostAnswerLandsOnce(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	b.setUp("alice")
	home.accounts.Lose = 1
	b.post("/saved", nil)
	if page := b.page(); !strings.Contains(page, "Finish getting your @name") || !strings.Contains(page, "could not be reached") {
		t.Fatalf("the lost answer says nothing:\n%s", page)
	}
	ticketOf(t, b.post("/saved", nil), home)
	rec, _ := holder.Load(b.record)
	if len(home.accounts.Log(rec.Identifier)) != 2 || home.accounts.Writes != 3 {
		t.Fatalf("the log holds %d entries after %d writes", len(home.accounts.Log(rec.Identifier)), home.accounts.Writes)
	}
}

// A box restarted while its account was being made finishes it from the
// recovery code alone, which re-derives the recovery key: the same
// account, never another.
func TestSetup_ARestartedBoxFinishesWithTheRecoveryCode(t *testing.T) {
	home := newFakeHome(t)
	dir := t.TempDir()
	b := newBox(t, home, dir)
	p := b.setUp("alice")
	code := b.recovery()
	home.accounts.Down = true
	b.post("/saved", nil)

	again := newBox(t, home, dir)
	if page := again.page(); !strings.Contains(page, "Finish getting your @name") || !strings.Contains(page, "@alice") {
		t.Fatalf("the restarted box does not offer to finish:\n%s", page)
	}
	home.accounts.Down = false
	again.post("/resume", url.Values{"code": {"CYFR-0000"}})
	if !strings.Contains(again.page(), "not a recovery code") {
		t.Fatal("a wrong code was not said")
	}
	w := again.post("/resume", url.Values{"code": {strings.ToLower(code)}})
	if w.Code != http.StatusOK || proofIn(w) == "" || !strings.Contains(body(w), "CYFR is locked") {
		t.Fatalf("resume answered %d %q", w.Code, w.Header().Get("Location"))
	}
	if !strings.Contains(again.page(), "CYFR is locked") {
		t.Fatalf("the finished account does not ask the passphrase:\n%s", again.page())
	}
	ticketOf(t, again.post("/unlock", url.Values{"secret": {p}}), home)
	if hellos := home.hellosSeen(); len(hellos) != 1 || hellos[0]["admission"].(map[string]any)["setup"] != home.setupToken {
		t.Fatalf("the restarted box's hello brought no setup token: %v", hellos)
	}
	identifier, _, _ := account.DecodeRecoveryCode(code)
	if home.accounts.Holder("alice") != identifier {
		t.Fatal("the resumed account does not hold its name")
	}
	if _, err := os.Stat(filepath.Join(dir, "attempt.json")); !os.IsNotExist(err) {
		t.Fatal("the finished attempt is still kept")
	}
}

// A name someone took after it was checked asks for another: the account
// is made, and takes the next free name.
func TestSetup_ATakenNameAsksAnother(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	b.setUp("alice")
	home.accounts.Hold("alice", "per_"+strings.Repeat("0", 64))
	b.post("/saved", nil)
	if page := b.page(); !strings.Contains(page, "Someone has @alice already.") || !strings.Contains(page, "What should we call you?") || !strings.Contains(page, `action="/name"`) {
		t.Fatalf("the taken name asks nothing:\n%s", page)
	}
	ticketOf(t, b.post("/name", url.Values{"name": {"alice2"}}), home)
	rec, _ := holder.Load(b.record)
	if home.accounts.Holder("alice2") != rec.Identifier || len(home.accounts.Log(rec.Identifier)) != 2 {
		t.Fatal("the account was made twice, or took no name")
	}
}

// A name the registry keeps reserved reads as free until its claim is
// refused; then another name is asked, as for a taken one, and the
// account made once takes it.
func TestSetup_AReservedNameAsksAnother(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	b.setUp(accounttest.Reserved)
	b.post("/saved", nil)
	if page := b.page(); !strings.Contains(page, "@"+accounttest.Reserved+" is reserved.") || !strings.Contains(page, `action="/name"`) {
		t.Fatalf("the reserved name asks nothing:\n%s", page)
	}
	ticketOf(t, b.post("/name", url.Values{"name": {"alice2"}}), home)
	rec, _ := holder.Load(b.record)
	if home.accounts.Holder("alice2") != rec.Identifier || len(home.accounts.Log(rec.Identifier)) != 2 {
		t.Fatal("the account was made twice, or took no name")
	}
}

// The lock page says what a lost PIN or passphrase leaves: the key cannot
// be opened, and the account service's pages remove it.
func TestLocked_SaysWhereALostKeyIsRemoved(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	setUpAndOpen(t, home, b)
	b.shell.Lock("")
	page := b.page()
	if !strings.Contains(page, "CYFR is locked") || !strings.Contains(page, home.accounts.URL()+"/account/devices") ||
		!strings.Contains(page, home.accounts.URL()+"/account/recover") {
		t.Fatalf("the lock page names no way on from a lost passphrase:\n%s", page)
	}
}

// termsShown is the fake account service's terms as a page shows them,
// unescaped (body): their title opens their text, which the page's script
// draws, outside the box's label. links is whether the page may link out,
// which a machine's own screen may not.
func termsShown(links bool) string {
	marked := ""
	if links {
		marked = " data-links"
	}
	return `<label class="box"><input type="checkbox" name="accept" value="yes" required title="">I accept the terms</label>
<details><summary>Terms of Service</summary><div class="terms"` + marked + `>` + accounttest.Terms + `</div></details><script type="module">` + termsScript + `</script>`
}

// A lock CYFR's going away made shows no form while CYFR does not answer,
// and asks again; once CYFR answers, the lock page shows its form, with
// no sentence that CYFR could not be reached. So it does for the app's
// pages of a CYFR elsewhere, by its address or its link, which have no
// Work (desktop's selectRemote).
func TestLocked_TheUnreachedSentenceGoesOnceCYFRAnswers(t *testing.T) {
	for _, work := range []bool{true, false} {
		t.Run(fmt.Sprintf("work %v", work), func(t *testing.T) { theUnreachedSentenceGoes(t, work) })
	}
}

func theUnreachedSentenceGoes(t *testing.T, work bool) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	if !work {
		b.srv = &Server{Shell: b.shell}
	}
	setUpAndOpen(t, home, b)
	home.down.Store(true)
	home.closeChannels(1011)
	b.hides("CYFR gone away")
	if page := b.page(); !strings.Contains(page, "<h1>CYFR could not be reached</h1>") || strings.Contains(page, `action="/unlock"`) ||
		!strings.Contains(page, `http-equiv="refresh"`) {
		t.Fatalf("the lock page CYFR's going away made:\n%s", page)
	}
	// Two readings asked while CYFR is down: the first one finished.
	becomesTrue(t, "a reading while CYFR is down", func() bool { b.page(); return home.downAsked.Load() >= 2 })
	if page := b.page(); !strings.Contains(page, "<h1>CYFR could not be reached</h1>") {
		t.Fatalf("a reading of CYFR down took the page away:\n%s", page)
	}
	home.down.Store(false)
	becomesTrue(t, "the lock form once CYFR answers", func() bool {
		page := b.page()
		return strings.Contains(page, `action="/unlock"`) && !strings.Contains(page, "could not be reached")
	})
}

// The app's lock page at a CYFR reached by its link asks the link as
// Connect does once that CYFR does not answer: silent to this computer, as
// one restored from a backup is until it lets it in again, the page shows
// this computer's request, its code and check, beside that CYFR may not be
// running; a relay out of reach is this computer's connection, and shows
// none. So it is whether the device locked as CYFR went or the person
// locked it before. Let in, the page asks for the passphrase again, and
// that one unlock opens CYFR.
func TestLocked_AnOpenAppLearnsItMustBeLetInAgain(t *testing.T) {
	for _, went := range []string{"open", "locked before"} {
		t.Run(went, func(t *testing.T) {
			home := newFakeHome(t)
			var asked atomic.Pointer[error]
			answer := func(err error) { asked.Store(&err) }
			answer(nil)
			key := link.NewInstallKey()
			k, err := link.ParseInstallKey(key)
			if err != nil {
				t.Fatal(err)
			}
			request := link.Request(link.InstallPublic(k))
			code, check := link.Code(link.InstallPublic(k))
			b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), func(c *Config) {
				c.Clients = &memoryClients{c: ClientRecord{InstallKey: key}}
				c.Ask = func(context.Context) error { return *asked.Load() }
				over := *home.srv.Client()
				over.Transport = roundTrip(func(r *http.Request) (*http.Response, error) {
					if home.down.Load() && "http://"+r.Host == home.address() {
						return nil, errors.New("no answer")
					}
					return http.DefaultTransport.RoundTrip(r)
				})
				c.Client = &over
			})
			b.srv = &Server{Shell: b.shell}
			p := b.setUp("alice")
			b.post("/saved", nil)
			if !b.shell.Unlocked() {
				t.Fatalf("the device did not open:\n%s", b.page())
			}
			if went == "locked before" {
				b.post("/lock", nil)
			}
			home.down.Store(true)
			answer(fmt.Errorf("%w (no answer)", link.ErrNotLetIn))
			home.restoreWithout()
			// From here the page is followed as the engine does, by its own
			// refresh: the answer to the unlock's POST too.
			page := ""
			if went == "open" {
				b.hides("CYFR gone away")
				page = b.page()
			} else {
				page = body(b.post("/unlock", url.Values{"secret": {p}}))
			}
			becomesTrue(t, "this computer's request on the lock page", func() bool {
				page = b.refreshed(page)
				return strings.Contains(page, request)
			})
			for _, want := range []string{code, check, "Check that it is running", "Devices", "<svg"} {
				if !strings.Contains(page, want) {
					t.Errorf("the page has no %q:\n%s", want, page)
				}
			}
			if strings.Contains(page, key) || strings.Contains(page, `action="/unlock"`) {
				t.Fatalf("the page shows the key itself, or a form:\n%s", page)
			}

			answer(fmt.Errorf("%w (refused)", link.ErrRelayUnreached))
			becomesTrue(t, "no request while the relay is out of reach", func() bool {
				page := b.page()
				return !strings.Contains(page, request) && strings.Contains(page, "<h1>CYFR could not be reached</h1>")
			})

			answer(nil)
			home.down.Store(false)
			becomesTrue(t, "the lock form once let in", func() bool {
				page := b.page()
				return strings.Contains(page, `action="/unlock"`) && !strings.Contains(page, "could not be reached")
			})
			b.post("/unlock", url.Values{"secret": {p}})
			if !b.shell.Unlocked() {
				t.Fatalf("the unlock once let in says:\n%s", b.page())
			}
		})
	}
}

// termsBlip refuses the first request for the terms' text, as a moment's
// loss of the network would, and passes every other.
type termsBlip struct {
	base   http.RoundTripper
	failed atomic.Bool
}

func (f *termsBlip) RoundTrip(r *http.Request) (*http.Response, error) {
	if strings.HasSuffix(r.URL.Path, "/v1/legal/terms") && f.failed.CompareAndSwap(false, true) {
		return nil, errors.New("a blip")
	}
	return f.base.RoundTrip(r)
}

// A read of the terms' text that failed keeps nothing: the next page
// reads it again, and shows it once the account service answers.
func TestSetup_ATermsReadThatFailedIsReadAgain(t *testing.T) {
	home := newFakeHome(t)
	home.accounts.Policy = &account.Policy{Version: "2026-10", URL: home.accounts.URL() + "/v1/legal/terms"}
	blip := &termsBlip{}
	b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), func(c *Config) {
		client := *c.Client
		blip.base = client.Transport
		if blip.base == nil {
			blip.base = http.DefaultTransport
		}
		client.Transport = blip
		c.Client = &client
	})
	at(b, "/?way=new")
	if !blip.failed.Load() {
		t.Fatal("the first page read no terms")
	}
	if shown := at(b, "/?way=new"); !strings.Contains(shown, termsShown(true)) {
		t.Fatalf("the account service answers the terms now, and the page shows none:\n%s", shown)
	}
}

// Where the account service names terms, setting up without accepting
// them makes nothing and shows them; accepted, the acceptance precedes the
// name's claim, and newer terms the registry asks for meanwhile are asked
// again before it.
func TestSetup_TheTermsAreAcceptedFirst(t *testing.T) {
	home := newFakeHome(t)
	terms := home.accounts.URL() + "/v1/legal/terms"
	home.accounts.Policy = &account.Policy{Version: "2026-10", URL: terms}
	b := newBox(t, home, t.TempDir())
	asked := b.do(http.MethodGet, "/?way=new", "", nil)
	if !strings.Contains(body(asked), termsShown(true)) || !strings.Contains(asked.Body.String(), "Be &lt;b&gt;kind&lt;/b&gt;.") {
		t.Fatalf("the setup page shows no terms, or not as text:\n%s", asked.Body)
	}
	p := b.shown()
	for _, fields := range []url.Values{{"name": {"alice"}}, {"name": {"alice"}, "secret": {p}, "again": {p}}} {
		b.post("/setup", fields)
		if _, err := os.Stat(b.record); !os.IsNotExist(err) || !strings.Contains(at(b, "/?way=new"), "accept the terms.") {
			t.Fatal("a name given without the terms made a key, or said nothing")
		}
	}
	b.post("/setup", url.Values{"name": {"alice"}, "secret": {p}, "again": {p}, "accept": {"yes"}})
	home.accounts.Policy = &account.Policy{Version: "2026-11", URL: terms}
	b.post("/saved", nil)
	if page := b.page(); !strings.Contains(page, "terms changed") || !strings.Contains(page, `name="accept"`) || !strings.Contains(page, termsShown(true)) {
		t.Fatalf("newer terms are not asked:\n%s", page)
	}
	ticketOf(t, b.post("/saved", url.Values{"accept": {"yes"}}), home)
	rec, _ := holder.Load(b.record)
	if home.accounts.Accepted(rec.Identifier) != "2026-11" || home.accounts.Holder("alice") != rec.Identifier {
		t.Fatal("the newer terms were not accepted before the name")
	}
}

// A refused Set up form shows the name typed again: the terms the page
// showed are refused unaccepted before the account service is asked, so
// with it out of reach too, and an account service out of reach is said
// with its address, in no transport's words.
func TestSetup_ARefusalKeepsTheNameAndSaysItsCause(t *testing.T) {
	home := newFakeHome(t)
	home.accounts.Policy = &account.Policy{Version: "2026-10", URL: home.accounts.URL() + "/v1/legal/terms"}
	b := newBox(t, home, t.TempDir())
	at(b, "/?way=new")
	p := b.shown()
	home.accounts.Down = true
	b.post("/setup", url.Values{"name": {"alice"}, "secret": {p}, "again": {p}})
	if page := at(b, "/?way=new"); !strings.Contains(page, "To get your @name, accept the terms.") || !strings.Contains(page, `name="name" value="alice"`) {
		t.Fatalf("an unaccepted setup does not say the terms, or drops the name:\n%s", page)
	}
	b.post("/setup", url.Values{"name": {"alice"}, "secret": {p}, "again": {p}, "accept": {"yes"}})
	page := at(b, "/?way=new")
	if !strings.Contains(page, "The account service could not be reached at "+home.accounts.URL()+" from this computer. Check its connection, then try again. Nothing was made.") ||
		strings.Contains(page, "unreachable") || strings.Contains(page, "HTTP 503") || !strings.Contains(page, `name="name" value="alice"`) {
		t.Fatalf("an account service out of reach is not said in a person's words, or the name is dropped:\n%s", page)
	}
	if _, err := os.Stat(b.record); !os.IsNotExist(err) {
		t.Fatal("a refused setup made a key")
	}
}

// The name is asked first, alone, on the box's screen as in the app, and the
// passphrase on the page after it, once the name is one nobody has: a name
// someone has, or of another shape, is refused where it was typed, and asks
// for nothing more. A passphrase that did not serve is said on its own page,
// the name kept.
func TestSetup_TheNameIsAskedFirstThenThePassphrase(t *testing.T) {
	for _, app := range []bool{false, true} {
		home := newFakeHome(t)
		var b *box
		if app {
			home, b, _ = signingIn(t, nil)
		} else {
			b = newBox(t, home, t.TempDir())
		}
		home.accounts.Hold("bob", "per_"+strings.Repeat("0", 64))
		get := map[bool]string{false: ">Get your @name</a>", true: ">No, get your @name</a>"}[app]
		if page := b.page(); !strings.Contains(page, `href="/?way=new"`) || !strings.Contains(page, get) || strings.Contains(page, `name="name"`) {
			t.Fatalf("app %v: the first page:\n%s", app, page)
		}
		for said, name := range map[string]string{"Someone has @bob already.": "bob", "Use lowercase letters, digits and single hyphens, 39 at most.": "Not One"} {
			w := b.post("/setup", url.Values{"way": {WayNew}, "name": {name}})
			page := at(b, "/?way=new")
			if w.Header().Get("Location") != "/?way=new" || !strings.Contains(page, said) || !strings.Contains(page, `value="`+name+`"`) ||
				!strings.Contains(page, "What should we call you?") || !strings.Contains(page, ">That's me</button>") ||
				strings.Contains(page, `name="secret"`) || strings.Contains(page, `action="/passphrase"`) {
				t.Fatalf("app %v: %q went to %q:\n%s", app, name, w.Header().Get("Location"), page)
			}
		}
		asks := func(page string) bool {
			return strings.Contains(page, "Your passphrase") && strings.Contains(page, `type="hidden" name="name" value="alice"`) &&
				!strings.Contains(page, "One name for every CYFR")
		}
		if page := body(b.post("/setup", url.Values{"way": {WayNew}, "name": {"@alice"}})); !asks(page) || !strings.Contains(page, "Show the passphrase") {
			t.Fatalf("app %v: a name nobody has is answered with:\n%s", app, page)
		}
		drew := body(b.post("/passphrase", url.Values{"way": {WayNew}, "name": {"alice"}}))
		m := codeShape.FindStringSubmatch(drew)
		if m == nil || !asks(drew) || !strings.Contains(drew, `name="again"`) {
			t.Fatalf("app %v: the passphrase shown:\n%s", app, drew)
		}
		if page := body(b.post("/setup", url.Values{"way": {WayNew}, "name": {"alice"}, "secret": {m[1]}, "again": {"another"}})); !asks(page) ||
			!strings.Contains(page, "The two entries differ.") {
			t.Fatalf("app %v: two that differ are answered with:\n%s", app, page)
		}
		if _, err := os.Stat(b.record); !os.IsNotExist(err) {
			t.Fatalf("app %v: a key was made before its passphrase served (%v)", app, err)
		}
		b.post("/setup", url.Values{"way": {WayNew}, "name": {"alice"}, "secret": {m[1]}, "again": {m[1]}})
		if code := b.recovery(); !strings.HasPrefix(code, "CYFR-") {
			t.Fatalf("app %v: the recovery code is %q", app, code)
		}
	}
}

// A box added to an account of the person's: its key made under the
// passphrase, its code and the address that adds it shown, and once a
// device of theirs approved it, the account's name typed finds it listed;
// its first unlock says hello with no capability, though .env holds the
// setup token, and the CYFR's door decides.
func TestSetup_AnAccountOfYoursAddsThisBox(t *testing.T) {
	home := newFakeHome(t)
	identifier, dev, _ := home.account(t, "mira")
	home.mu.Lock()
	home.members[identifier] = true
	home.mu.Unlock()
	b := newBox(t, home, t.TempDir())
	p := b.shown()
	b.post("/make", url.Values{"secret": {p}, "again": {p}})
	rec, _ := holder.Load(b.record)
	kid := account.Kid(rec.PublicKey)
	page := b.page()
	addURL := home.accounts.URL() + "/account/add#key=" + b64(rec.PublicKey) + "&alg=ed25519&kind=device&code=" + kid[7:23]
	if !strings.Contains(page, kid[7:23]) || !strings.Contains(page, addURL) || strings.Contains(page, "cyfr device approve") || !strings.Contains(page, "<svg") {
		t.Fatalf("the enroll page:\n%s", page)
	}
	old := enrollWait
	enrollWait = 50 * time.Millisecond
	t.Cleanup(func() { enrollWait = old })
	b.post("/enroll", url.Values{"name": {"mira"}})
	if !strings.Contains(b.page(), "not on @mira's account yet") {
		t.Fatal("an unapproved box says nothing")
	}
	home.approve(t, identifier, dev, rec.PublicKey)
	b.post("/enroll", url.Values{"name": {"@mira"}})
	if !strings.Contains(b.page(), "CYFR is locked") {
		t.Fatalf("the approved box does not ask its passphrase:\n%s", b.page())
	}
	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
	if hellos := home.hellosSeen(); len(hellos) != 1 || hellos[0]["identifier"] != identifier || hellos[0]["admission"] != nil {
		t.Fatalf("hellos %v", hellos)
	}
	home.mu.Lock()
	used := home.setupUsed
	home.mu.Unlock()
	if used {
		t.Fatal("the setup token was spent by a box added to an existing account")
	}
}

// addedBox makes a box's key, adds it to identifier's account by dev, a
// device the account lists, and answers the box with its passphrase and
// key record, locked and never connected.
func addedBox(t *testing.T, home *fakeHome, identifier string, dev ed25519.PrivateKey) (*box, string, *holder.Record) {
	t.Helper()
	b := newBox(t, home, t.TempDir())
	p := b.shown()
	b.post("/make", url.Values{"secret": {p}, "again": {p}})
	rec, err := holder.Load(b.record)
	if err != nil {
		t.Fatal(err)
	}
	home.approve(t, identifier, dev, rec.PublicKey)
	b.post("/enroll", url.Values{"name": {"mira"}})
	if !strings.Contains(b.page(), "CYFR is locked") {
		t.Fatalf("the approved box is not locked:\n%s", b.page())
	}
	return b, p, rec
}

// removeKey removes pub from identifier's account, signed by dev, another
// device the account lists, as the account pages remove a key.
func removeKey(t *testing.T, home *fakeHome, identifier string, dev ed25519.PrivateKey, pub []byte) {
	t.Helper()
	state := home.accounts.State(t, identifier)
	signer := dev.Public().(ed25519.PublicKey)
	entry, err := account.Sign(account.Next(state, "remove_key", map[string]any{"kid": account.Kid(pub)},
		time.Now().UnixMilli(), account.Kid(signer)), dev)
	if err != nil {
		t.Fatal(err)
	}
	home.accounts.Append(t, identifier, entry)
}

// A key the account's log still lists unlocks as before: the screen reads
// the log first, shows no code, keeps the record's account and goes
// straight to the hello.
func TestCheckListed_AListedKeyGoesStraightToTheHello(t *testing.T) {
	home := newFakeHome(t)
	identifier, dev, _ := home.account(t, "mira")
	home.mu.Lock()
	home.members[identifier] = true
	home.mu.Unlock()
	b, p, rec := addedBox(t, home, identifier, dev)

	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
	if after, _ := holder.Load(b.record); after.Identifier != identifier {
		t.Fatalf("the record names %q after the unlock", after.Identifier)
	}
	if hellos := home.hellosSeen(); len(hellos) != 1 || hellos[0]["identifier"] != identifier || hellos[0]["kid"] != account.Kid(rec.PublicKey) {
		t.Fatalf("hellos %v", hellos)
	}
}

// A key removed from the account is said so at the screen's unlock,
// before the key is opened: the record names no account, the certificate
// the removal retired at this CYFR is dropped, nothing reaches CYFR, and
// the same key's code, the address that adds it and the command are shown
// again. Approved again and its name typed, the same key is listed, and
// the unlock says hello and connects.
func TestCheckListed_ARemovedKeyIsAddedAgainAndSaysHello(t *testing.T) {
	home := newFakeHome(t)
	identifier, dev, _ := home.account(t, "mira")
	home.mu.Lock()
	home.members[identifier] = true
	home.mu.Unlock()
	b, p, rec := addedBox(t, home, identifier, dev)
	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
	b.post("/lock", nil)
	if c := b.client(); c.ClientID != "pcl_1" || len(c.Certificate) == 0 {
		t.Fatalf("the first hello left %+v", c)
	}

	// Another device of the person's removes the key, and the CYFR, once
	// it reads the removal, retires the client.
	removeKey(t, home, identifier, dev, rec.PublicKey)
	home.revoke()

	ops := len(home.opsSeen())
	b.post("/unlock", url.Values{"secret": {p}})
	code := account.ShortCode(account.Kid(rec.PublicKey))
	page := b.page()
	if !strings.Contains(page, "Your account no longer lists this device's key.") || !strings.Contains(page, code) ||
		strings.Contains(page, "cyfr device approve") || !strings.Contains(page, "<svg") {
		t.Fatalf("the removed key's page:\n%s", page)
	}
	if after, _ := holder.Load(b.record); after.Identifier != "" || after.Directory != "" || !bytes.Equal(after.PublicKey, rec.PublicKey) {
		t.Fatalf("the record after the removal: %+v", after)
	}
	if c := b.client(); c.ClientID != "pcl_1" || len(c.Certificate) != 0 {
		t.Fatalf("the client after the removal: %+v", c)
	}
	if len(home.hellosSeen()) != 1 || len(home.opsSeen()) != ops || b.shell.Unlocked() {
		t.Fatal("the removed key reached CYFR")
	}

	home.approve(t, identifier, dev, rec.PublicKey)
	b.post("/enroll", url.Values{"name": {"mira"}})
	if page := b.page(); !strings.Contains(page, "CYFR is locked") {
		t.Fatalf("the key added again:\n%s", page)
	}
	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
	hellos := home.hellosSeen()
	if len(hellos) != 2 || hellos[1]["identifier"] != identifier || hellos[1]["kid"] != account.Kid(rec.PublicKey) || hellos[1]["admission"] != nil {
		t.Fatalf("hellos %v", hellos)
	}
	if after, _ := holder.Load(b.record); !bytes.Equal(after.PublicKey, rec.PublicKey) {
		t.Fatal("the key was made again")
	}
}

// A box added to an account of the person's says its first hello with
// the setup token while no one is set up on the CYFR, since its first
// person binds the installation whoever they are; on a CYFR someone is set
// up on it brings nothing, and the door decides.
func TestSetup_AnAddedBoxBringsTheTokenOnlyWhileNoOneIsSetUp(t *testing.T) {
	for _, open := range []bool{true, false} {
		home := newFakeHome(t)
		identifier, dev, _ := home.account(t, "mira")
		if !open {
			home.mu.Lock()
			home.members[identifier] = true
			home.mu.Unlock()
		}
		b := newBox(t, home, t.TempDir())
		p := b.shown()
		b.post("/make", url.Values{"secret": {p}, "again": {p}})
		rec, _ := holder.Load(b.record)
		home.approve(t, identifier, dev, rec.PublicKey)
		b.post("/enroll", url.Values{"name": {"mira"}})
		ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
		hellos := home.hellosSeen()
		home.mu.Lock()
		used := home.setupUsed
		home.mu.Unlock()
		admission, _ := hellos[0]["admission"].(map[string]any)
		switch {
		case len(hellos) != 1:
			t.Fatalf("open %v: hellos %v", open, hellos)
		case open && (admission["setup"] != home.setupToken || !used):
			t.Fatalf("no one set up: the hello brought %v", hellos[0]["admission"])
		case !open && (hellos[0]["admission"] != nil || used):
			t.Fatalf("set up: the hello brought %v", hellos[0]["admission"])
		}
	}
}

// A box that makes its account on its setup page, on a CYFR someone is
// set up on and whose door is open, says its first hello with no
// capability: the setup token goes only while no one is set up, on every
// path, and the door admits the new person.
func TestSetup_ANewAccountOnASetUpCyfrBringsNoToken(t *testing.T) {
	home := newFakeHome(t)
	owner, _, _ := home.account(t, "owner")
	home.mu.Lock()
	home.members[owner] = true
	home.setupUsed = true
	home.openDoor = true
	home.mu.Unlock()
	b := newBox(t, home, t.TempDir())
	b.setUp("alice")
	answer := b.post("/saved", nil)
	hellos := home.hellosSeen()
	if len(hellos) != 1 || hellos[0]["admission"] != nil {
		t.Fatalf("hellos %v", hellos)
	}
	ticketOf(t, answer, home)
}

// setUpAndOpen sets a box up through to Prism and answers its passphrase.
func setUpAndOpen(t *testing.T, home *fakeHome, b *box) string {
	t.Helper()
	p := b.setUp("alice")
	ticketOf(t, b.post("/saved", nil), home)
	return p
}

// A lock hides the screen on the lock page, submits the pre-signed lock
// of each session the unlock reserved, redeemed or not, closes the
// channel and erases the key; a wrong passphrase after it is said and
// nothing reaches CYFR; the right one unlocks a new session.
func TestLock_RetiresEachSessionAndUnlockNeedsTheSecretAgain(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	p := setUpAndOpen(t, home, b)
	// A second ticket, never redeemed: a lock retires its reservation too.
	ticketOf(t, b.post("/open", nil), home)

	if w := b.do(http.MethodPost, "/lock", home.address(), nil); w.Code != http.StatusSeeOther {
		t.Fatalf("Prism's Lock answered %d", w.Code)
	}
	if !slices.Equal(home.locked, []string{"ses_1", "ses_2"}) || b.restarts.Load() != 1 || b.shell.Unlocked() {
		t.Fatalf("locked %v restarts %d unlocked %v", home.locked, b.restarts.Load(), b.shell.Unlocked())
	}
	if !strings.Contains(b.page(), "CYFR is locked") {
		t.Fatal("no lock page")
	}
	// A second lock tells the CYFR nothing more, and hides once more.
	b.post("/lock", nil)
	if len(home.locked) != 2 || b.restarts.Load() != 2 {
		t.Fatalf("a second lock did more, or did not hide: locked %v, %d hides", home.locked, b.restarts.Load())
	}

	ops := len(home.opsSeen())
	b.post("/unlock", url.Values{"secret": {otherPassphrase(t, p)}})
	if page := b.page(); !strings.Contains(page, "not this device") || len(home.opsSeen()) != ops {
		t.Fatalf("a wrong passphrase was not said, or reached CYFR:\n%s", page)
	}
	if ticket := ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home); ticket != "TICKET-ses_3" {
		t.Fatalf("the unlock's ticket %q", ticket)
	}
}

// leastTicket is the least ticket session.unlock declares (the operation
// contract's vector), for the session it reserved.
func leastTicket(t *testing.T, session string) map[string]any {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "operation_contract.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vector struct {
		Operations []struct {
			Tool    string                                `json:"tool"`
			Action  string                                `json:"action"`
			Answers map[string]map[string]json.RawMessage `json:"answers"`
		} `json:"operations"`
	}
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatal(err)
	}
	for _, op := range vector.Operations {
		if op.Tool == "session" && op.Action == "unlock" {
			var least map[string]any
			if err := json.Unmarshal(op.Answers["ticket"]["least"], &least); err != nil {
				t.Fatal(err)
			}
			least["session_id"] = session
			return least
		}
	}
	t.Fatal("the vector holds no session.unlock")
	return nil
}

// An unlock CYFR answered its least ticket for the session it reserved goes
// on to that ticket.
func TestUnlock_GoesOnToTheLeastTicket(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	setUpAndOpen(t, home, b)
	var issued string
	home.mu.Lock()
	home.ticket = func(session string) map[string]any {
		least := leastTicket(t, session)
		issued = least["ticket"].(string)
		return least
	}
	home.mu.Unlock()
	if ticket := ticketOf(t, b.post("/open", nil), home); ticket == "" || ticket != issued {
		t.Fatalf("the unlock went on to %q, want the ticket issued, %q", ticket, issued)
	}
}

// A ticket CYFR issued that this device cannot read as the ticket for the
// session it reserved (no expiry, no ticket, another session's) is no
// refusal of the device's proof: the screen says it could not read it, the
// ticket is in no sentence, and the lock kept before the ticket was asked
// for still retires the session reserved.
func TestUnlock_AnIssuedTicketItCannotReadIsNotARefusal(t *testing.T) {
	for name, answer := range map[string]func(session string) map[string]any{
		"no expiry": func(session string) map[string]any {
			return map[string]any{"ticket": "TICKET-unread", "session_id": session}
		},
		"no ticket": func(session string) map[string]any {
			return map[string]any{"session_id": session, "expires_at": 1}
		},
		"another session's": func(string) map[string]any {
			return map[string]any{"ticket": "TICKET-unread", "session_id": "ses_other", "expires_at": 1}
		},
		"a quoted expiry": func(session string) map[string]any {
			return map[string]any{"ticket": "TICKET-unread", "session_id": session, "expires_at": "1"}
		},
	} {
		t.Run(name, func(t *testing.T) {
			home := newFakeHome(t)
			b := newBox(t, home, t.TempDir())
			setUpAndOpen(t, home, b)
			home.mu.Lock()
			home.ticket = answer
			home.mu.Unlock()

			b.post("/open", nil)
			page := b.page()
			if strings.Contains(page, "did not accept this device's proof") ||
				!strings.Contains(page, "CYFR answered this unlock in a way this device does not read") ||
				strings.Contains(page, "TICKET-unread") {
				t.Fatalf("the screen says:\n%s", page)
			}

			b.post("/lock", nil)
			if !slices.Equal(home.locked, []string{"ses_1", "ses_2"}) {
				t.Fatalf("locked %v: the reservation of the unread ticket was not retired", home.locked)
			}
		})
	}
}

// A standing the CYFR ends locks the box, saying why, and drops the
// certificate: the next unlock says hello again, with no setup token, and
// the CYFR's door decides.
func TestChannel_AnEndedStandingLocksTheBox(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	p := setUpAndOpen(t, home, b)
	home.revoke()
	b.hides("an ended standing")
	if b.shell.Unlocked() || b.restarts.Load() != 1 || !strings.Contains(b.page(), "you are no longer in it, this device was taken off it") {
		t.Fatal("an ended standing did not lock the box")
	}
	// The record is written once the screen is hidden, as the lock ends.
	b.shell.Lock("")
	if c := b.client(); c.ClientID != "pcl_1" || len(c.Certificate) != 0 {
		t.Fatalf("the client kept %+v", c)
	}
	home.mu.Lock()
	home.members = map[string]bool{}
	home.mu.Unlock()
	b.post("/unlock", url.Values{"secret": {p}})
	if !strings.Contains(b.page(), "you are no longer in it, this device was taken off it") || b.shell.Unlocked() {
		t.Fatal("a box the door refuses unlocked")
	}
	home.mu.Lock()
	home.openDoor = true
	home.mu.Unlock()
	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
	hellos := home.hellosSeen()
	if len(hellos) != 3 || hellos[2]["admission"] != nil {
		t.Fatalf("hellos %v", hellos)
	}
	_ = websocket.StatusNormalClosure
}

// A CYFR restored from a copy that held this device suspends it, and one
// restored from a copy made before the device was added holds no row for
// it. Either way the one unlock after it drops the certificate CYFR does
// not take, says hello again with no capability and is admitted as the
// door decides: the person types once and reads of no refusal.
func TestUnlock_AfterARestoreTheOneUnlockSaysHelloAgain(t *testing.T) {
	for name, restore := range map[string]func(*fakeHome){
		"a copy that held it":     (*fakeHome).revoke,
		"a copy made before it":   (*fakeHome).restoreWithout,
		"the same copy once more": func(h *fakeHome) { h.revoke(); h.restoreWithout() },
	} {
		t.Run(name, func(t *testing.T) {
			home := newFakeHome(t)
			b := newBox(t, home, t.TempDir())
			p := setUpAndOpen(t, home, b)
			b.post("/lock", nil)
			held := b.client()
			restore(home)

			w := b.post("/unlock", url.Values{"secret": {p}})
			if !b.shell.Unlocked() {
				t.Fatalf("the unlock after a restore says:\n%s", b.page())
			}
			ticketOf(t, w, home)
			if said := body(w); strings.Contains(said, `class="notice"`) {
				t.Fatalf("the admitted device was told of a refusal:\n%s", said)
			}
			if hellos := home.hellosSeen(); len(hellos) != 2 || hellos[1]["admission"] != nil {
				t.Fatalf("hellos %v", hellos)
			}
			if c := b.client(); len(c.Certificate) == 0 || string(c.Certificate) == string(held.Certificate) {
				t.Fatalf("the client kept %+v", c)
			}
		})
	}
}

// What the person typed is erased as soon as the key has answered: none of
// it is left while the unlock goes on to CYFR, a second time after a
// restore, or asks the link; nor while a confirmation is answered.
func TestUnlock_TheTypedSecretIsGoneBeforeAnyNetwork(t *testing.T) {
	home, b, p := confirmable(t)
	b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)
	var typed []byte
	asked := 0
	gone := func(where string) {
		asked++
		if !bytes.Equal(typed, make([]byte, len(typed))) {
			t.Errorf("%s: the typed secret is still there", where)
		}
	}
	home.mu.Lock()
	home.answering = func(op string, _ map[string]any) {
		if op == "confirmation.request" {
			gone(op)
		}
	}
	home.mu.Unlock()
	typed = []byte(p)
	b.shell.Decide(t.Context(), "cnr_1", true, typed)
	if asked != 1 || len(home.confirmed) != 1 {
		t.Fatalf("the confirmation was asked %d times, confirmed %d", asked, len(home.confirmed))
	}

	b.shell.Lock("")
	home.revoke()
	down := false
	b.shell.cfg.Client.Transport = roundTrip(func(r *http.Request) (*http.Response, error) {
		if r.URL.Path == "/device/websocket" {
			gone("a connection to CYFR")
			if down {
				return nil, errors.New("no answer")
			}
		}
		return http.DefaultTransport.RoundTrip(r)
	})
	asked, typed = 0, []byte(p)
	b.shell.Unlock(t.Context(), typed)
	if asked != 2 || !b.shell.Unlocked() {
		t.Fatalf("the unlock after a restore connected %d times, unlocked %v", asked, b.shell.Unlocked())
	}

	b.shell.Lock("")
	down = true
	b.shell.cfg.Ask = func(context.Context) error { gone("the link"); return link.ErrNotLetIn }
	asked, typed = 0, []byte(p)
	b.shell.Unlock(t.Context(), typed)
	if asked != 2 {
		t.Fatalf("the unlock a silent CYFR met asked %d times", asked)
	}
}

// An old setup link pasted at a restored CYFR that does not know this
// device brings its token, which CYFR refuses each time, as it would one
// not its own: the person reads the way in that brings none, and that way,
// the entry the list keeps, opens. A pause says nothing of it.
func TestUnlock_AnOldSetupLinkARestoredCYFRRefusesSaysTheWayIn(t *testing.T) {
	home := newFakeHome(t)
	l := linkOf(t, "")
	clients := &memoryClients{c: ClientRecord{Link: l.String(), InstallKey: link.NewInstallKey()}}
	dir := t.TempDir()
	old := device(t, home, dir, clients, home.setupToken)
	p := enrolled(t, home, old)
	old.Lock("")
	home.restoreWithout()

	pasted := device(t, home, dir, clients, home.setupToken)
	pasted.Unlock(t.Context(), []byte(string(p)))
	if said := pasted.View().Notice; pasted.Unlocked() || !strings.Contains(said, "This setup link no longer works.") || !strings.HasSuffix(said, SetUpAlready) {
		t.Fatalf("the old setup link: unlocked %v, %q", pasted.Unlocked(), said)
	}
	pasted.Lock("")
	listed := device(t, home, dir, clients, "")
	listed.Unlock(t.Context(), []byte(string(p)))
	if !listed.Unlocked() {
		t.Fatalf("the CYFR kept in the list: %q", listed.View().Notice)
	}
}

// A device CYFR holds no row for is let in by no one but the door: refused
// there, it reads the door's own sentence, keeps no certificate, and each
// unlock says one hello.
func TestUnlock_ADeviceARestoreForgotIsNeverLetInUnallowed(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	p := setUpAndOpen(t, home, b)
	b.post("/lock", nil)
	home.restoreWithout()
	home.mu.Lock()
	home.members, home.doorTells = map[string]bool{}, true
	home.mu.Unlock()

	for n := 2; n <= 3; n++ {
		b.post("/unlock", url.Values{"secret": {p}})
		if page := b.page(); b.shell.Unlocked() || !strings.Contains(page, doorRefusal) || strings.Contains(page, "did not accept") {
			t.Fatalf("a device the door refuses: unlocked %v\n%s", b.shell.Unlocked(), page)
		}
		if c := b.client(); len(c.Certificate) != 0 || c.ClientID != "" {
			t.Fatalf("the client kept %+v", c)
		}
		if hellos := home.hellosSeen(); len(hellos) != n || hellos[n-1]["admission"] != nil {
			t.Fatalf("hellos %v", hellos)
		}
	}

	// Invited again, it brings that invitation as any new device does.
	home.mu.Lock()
	home.invitation = "inv_again"
	home.mu.Unlock()
	b = newBoxAt(t, home, b.dir, home.accounts.URL(), func(c *Config) { c.Invitation = "inv_again" })
	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
}

// A proof CYFR refuses, made against its own challenge, is no certificate
// it does not know: the unlock is refused as it is, says no hello, and the
// certificate stays.
func TestUnlock_ARefusedProofKeepsTheCertificateAndSaysNoHello(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	p := setUpAndOpen(t, home, b)
	b.post("/lock", nil)
	held := b.client()
	home.mu.Lock()
	home.refuseProofs = true
	home.mu.Unlock()

	b.post("/unlock", url.Values{"secret": {p}})
	if page := b.page(); b.shell.Unlocked() || !strings.Contains(page, "CYFR did not accept this device's proof.") {
		t.Fatalf("a refused proof: unlocked %v\n%s", b.shell.Unlocked(), page)
	}
	if c := b.client(); string(c.Certificate) != string(held.Certificate) || len(home.hellosSeen()) != 1 {
		t.Fatalf("the client %+v after %d hellos", c, len(home.hellosSeen()))
	}
}

// Whatever answers in CYFR's place and takes no certificate gets one hello
// an unlock, carrying no capability: the refusal after it ends the unlock.
func TestUnlock_ACYFRThatTakesNoCertificateGetsOneHello(t *testing.T) {
	for code, said := range map[websocket.StatusCode]string{4401: "CYFR did not accept this device's proof.", 4403: "CYFR does not open for you now"} {
		t.Run(fmt.Sprint(int(code)), func(t *testing.T) {
			home := newFakeHome(t)
			b := newBox(t, home, t.TempDir())
			p := setUpAndOpen(t, home, b)
			b.post("/lock", nil)
			home.mu.Lock()
			home.closeWith = code
			home.mu.Unlock()
			b.post("/unlock", url.Values{"secret": {p}})
			if page := b.page(); b.shell.Unlocked() || !strings.Contains(page, said) {
				t.Fatalf("unlocked %v\n%s", b.shell.Unlocked(), page)
			}
			if hellos := home.hellosSeen(); len(hellos) != 2 || hellos[1]["admission"] != nil {
				t.Fatalf("hellos %v", hellos)
			}
		})
	}
}

// A standing that ends with no announcement to the open channel is heard
// at the box's next report, as the CYFR reads the standing again at each
// one: the box locks, saying why, and drops the certificate.
func TestChannel_AStandingEndedUnannouncedEndsAtTheNextReport(t *testing.T) {
	oldEvery := reportEvery.Get()
	reportEvery.Set(50 * time.Millisecond)
	t.Cleanup(func() { reportEvery.Set(oldEvery) })
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	setUpAndOpen(t, home, b)
	home.endStanding()
	b.hides("a standing ended unannounced")
	if b.shell.Unlocked() || !strings.Contains(b.page(), "you are no longer in it, this device was taken off it") {
		t.Fatal("a standing ended unannounced did not lock the box at its next report")
	}
	// The record is written once the screen is hidden, as the lock ends.
	b.shell.Lock("")
	if c := b.client(); c.ClientID != "pcl_1" || len(c.Certificate) != 0 {
		t.Fatalf("the client kept %+v", c)
	}
}

// A change of CYFR's address leaves the box a certificate for its old
// address. The box does not present it, which the CYFR would answer with a
// challenge for that address, but drops it and says hello again with no
// capability, so the door admits it as it admits a terminal: refused, the
// certificate stays dropped; admitted, the box holds one for the address
// CYFR has now.
func TestChannel_ACertificateForAnotherAddressIsDroppedForAHello(t *testing.T) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	p := setUpAndOpen(t, home, b)
	b.post("/lock", nil)
	held := b.client()
	var cert map[string]any
	if err := json.Unmarshal(held.Certificate, &cert); err != nil {
		t.Fatal(err)
	}
	cert["audience"] = "https://cyfr-old.example"
	raw, _ := json.Marshal(cert)
	if err := b.shell.cfg.Clients.Update(func(c *ClientRecord) bool { c.Certificate = raw; return true }); err != nil {
		t.Fatal(err)
	}
	home.mu.Lock()
	home.clients[held.ClientID].cert = cert
	identifier := home.clients[held.ClientID].identifier
	home.members = map[string]bool{}
	home.mu.Unlock()

	// The screen starts again after the change of address.
	b = newBox(t, home, b.dir)
	b.post("/unlock", url.Values{"secret": {p}})
	if c := b.client(); b.shell.Unlocked() || c.ClientID != held.ClientID || len(c.Certificate) != 0 {
		t.Fatalf("a box the door refuses: unlocked %v, client %+v", b.shell.Unlocked(), c)
	}

	home.mu.Lock()
	home.members[identifier] = true
	home.mu.Unlock()
	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
	hellos := home.hellosSeen()
	if len(hellos) != 3 || hellos[1]["admission"] != nil || hellos[2]["admission"] != nil {
		t.Fatalf("hellos %v", hellos)
	}
	var now map[string]any
	if err := json.Unmarshal(b.client().Certificate, &now); err != nil || now["audience"] != home.address() {
		t.Fatalf("the box holds %v (%v)", now, err)
	}
}

// A connection the network silently drops, the home still standing, locks
// the box at the next report: the shell's ping goes unanswered within its
// bound, the channel ends as unreachable, and the lock page says so, not
// that the screen idled. From the hide the lock begins with, the box is
// locked, though the silent CYFR is still being told.
func TestChannel_ASilentlyDroppedConnectionLocksTheBox(t *testing.T) {
	oldEvery, oldWithin := reportEvery.Get(), heardWithin.Get()
	reportEvery.Set(200 * time.Millisecond)
	heardWithin.Set(300 * time.Millisecond)
	t.Cleanup(func() { reportEvery.Set(oldEvery); heardWithin.Set(oldWithin) })
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	setUpAndOpen(t, home, b)
	home.stall(t)
	select {
	case <-b.hidden:
	case <-time.After(30 * time.Second):
		t.Fatal("a dropped connection never locked the box")
	}
	unlocked := b.shell.Unlocked()
	page := b.page()
	if unlocked || !strings.Contains(page, "could not be reached") || strings.Contains(page, "five minutes") {
		t.Fatalf("a dropped connection did not lock the box as unreachable (unlocked=%v at the hide):\n%s", unlocked, page)
	}
}

// confirmable sets a box up, opens Prism and gives the home one pending
// confirmation.
func confirmable(t *testing.T) (*fakeHome, *box, string) {
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	p := setUpAndOpen(t, home, b)
	home.mu.Lock()
	home.pending["cnr_1"] = map[string]any{"operation": "vault.create", "preview": map[string]any{"resource": "github", "athanor": "Household"},
		"words": map[string]any{"title": "Add the credential", "sentence": "CYFR keeps the credential for this athanor."}}
	home.mu.Unlock()
	return home, b, p
}

// Confirm on this device draws the home's own preview, never what the
// page sent, and needs the passphrase again even while unlocked: a wrong
// one, a cancel, a timeout or a preview changed at the home signs
// nothing; the right one signs the home's challenge for that ref.
func TestConfirm_DrawsTheHomesPreviewAndNeedsTheSecretAgain(t *testing.T) {
	home, b, p := confirmable(t)
	page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1&preview=pay+mallory&challenge=x", "", nil))
	if !strings.Contains(page, "Add the credential github?") || strings.Contains(page, "mallory") {
		t.Fatalf("the confirmation page:\n%s", page)
	}
	w := b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {otherPassphrase(t, p)}})
	if len(home.confirmed) != 0 || !strings.Contains(body(w), "not this device") {
		t.Fatal("a wrong passphrase confirmed, or was not said")
	}
	// The same confirmation read again still says the passphrase was refused.
	if page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)); !strings.Contains(page, "not this device") || !strings.Contains(page, "Add the credential github?") {
		t.Fatalf("the confirmation read again after a wrong passphrase:\n%s", page)
	}
	w = b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {p}})
	if len(home.confirmed) != 1 || home.confirmed[0]["ref"] != "cnr_1" || !strings.Contains(body(w), "Confirmed on this device") {
		t.Fatalf("confirmed %v", home.confirmed)
	}
	// Confirmed, its window closes at once: no screen is left to dismiss.
	if page := body(w); !strings.Contains(page, "<h1>Confirmed</h1><script>"+nowScript+"</script>") || strings.Contains(page, "<h1>Done</h1>") {
		t.Fatalf("the confirmed window:\n%s", page)
	}
	if home.heard(p) {
		t.Fatal("CYFR heard the passphrase")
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

// A confirmation drawn after another was confirmed opens saying nothing of
// that one: its window shows only what it asks.
func TestConfirm_TheNextConfirmationOpensWithoutTheLastOnesAnswer(t *testing.T) {
	home, b, p := confirmable(t)
	b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)
	if w := b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {p}}); !strings.Contains(body(w), "Confirmed on this device") {
		t.Fatalf("the first confirmation was not confirmed:\n%s", body(w))
	}
	home.mu.Lock()
	home.pending["cnr_2"] = map[string]any{"operation": "key.create", "preview": map[string]any{"resource": "deploy"},
		"words": map[string]any{"title": "Make the API key", "sentence": "The key acts for you until it is revoked."}}
	home.mu.Unlock()
	page := body(b.do(http.MethodGet, "/confirm?ref=cnr_2", "", nil))
	if !strings.Contains(page, "Make the API key deploy?") || strings.Contains(page, "Confirmed on this device") {
		t.Fatalf("the next confirmation opens with the last one's answer:\n%s", page)
	}
}

// A wrong passphrase's sentence is said of the confirmation it was typed
// into, and of no other drawn after it.
func TestConfirm_AnotherConfirmationOpensWithoutAWrongPassphrasesSentence(t *testing.T) {
	home, b, p := confirmable(t)
	b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)
	if w := b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {otherPassphrase(t, p)}}); !strings.Contains(body(w), "not this device") {
		t.Fatalf("a wrong passphrase was not said:\n%s", body(w))
	}
	home.mu.Lock()
	home.pending["cnr_2"] = map[string]any{"operation": "key.create", "preview": map[string]any{"resource": "deploy"},
		"words": map[string]any{"title": "Make the API key", "sentence": "The key acts for you until it is revoked."}}
	home.mu.Unlock()
	page := body(b.do(http.MethodGet, "/confirm?ref=cnr_2", "", nil))
	if !strings.Contains(page, "Make the API key deploy?") || strings.Contains(page, "not this device") {
		t.Fatalf("another confirmation opens with the first one's refused passphrase:\n%s", page)
	}
}

// The confirmation page asks the change in the words its operation
// declares, as the CYFR's record carries them and
// tests/fixtures/confirmation_pending.json holds them: its title and
// resource as one question, then where it was asked and each detail by
// the label its preview carries, in the labels' order, a list a line an
// item, and nowhere the operation's tool.action name. Its sentence stands
// under the question, and an operation that declares none draws nothing there.
func TestConfirm_AsksTheChangeInItsOperationsWords(t *testing.T) {
	var v struct {
		Cases []struct {
			Entry    map[string]any `json:"entry"`
			Question string         `json:"question"`
			Rows     []struct {
				Label string   `json:"label"`
				Lines []string `json:"lines"`
			} `json:"rows"`
		} `json:"cases"`
	}
	fixture(t, "confirmation_pending.json", &v)
	if len(v.Cases) == 0 {
		t.Fatal("the vector holds no case")
	}
	home, b, _ := confirmable(t)
	for _, c := range v.Cases {
		ref, _ := c.Entry["ref"].(string)
		operation, _ := c.Entry["operation"].(string)
		home.mu.Lock()
		home.pending[ref] = c.Entry
		home.mu.Unlock()
		page := html.UnescapeString(body(b.do(http.MethodGet, "/confirm?ref="+ref, "", nil)))
		if !strings.Contains(page, "<h1>"+c.Question+"</h1>") || operation == "" || strings.Contains(page, operation) {
			t.Fatalf("%s is not asked as %q:\n%s", operation, c.Question, page)
		}
		words, _ := c.Entry["words"].(map[string]any)
		under := "</h1>\n"
		if sentence, _ := words["sentence"].(string); sentence != "" {
			under += "<p>" + sentence + "</p>"
		}
		if !strings.Contains(page, under+"\n<dl>") {
			t.Fatalf("%s does not draw %q alone under its question:\n%s", operation, under, page)
		}
		rest := page
		for _, row := range c.Rows {
			_, after, drawn := strings.Cut(rest, "<dt>"+row.Label+"</dt><dd><div>"+strings.Join(row.Lines, "</div><div>")+"</div></dd>")
			if !drawn {
				t.Fatalf("%s does not draw %q as %q, a line an item and in the preview's order:\n%s", operation, row.Lines, row.Label, page)
			}
			rest = after
		}
	}
}

// A removal of a person's disk is confirmed on this device knowing what
// goes: the home's preview carries it in its details, and the device draws
// every detail.
func TestConfirm_DrawsWhatARemovalOfAPersonsDiskTakes(t *testing.T) {
	home, b, _ := confirmable(t)
	said := "Remove @mira's disk? Their files in /work, every program's folder with the programs " +
		"they installed there, and those programs' sign-ins are removed from this CYFR. This " +
		"cannot be undone."
	home.mu.Lock()
	home.pending["cnr_2"] = map[string]any{"operation": "programs.remove_disk", "preview": map[string]any{
		"operation": "programs.remove_disk", "resource": "@mira", "athanor": "Household",
		"details": map[string]any{"name": "@mira", "consequences": said},
	}}
	home.mu.Unlock()
	page := html.UnescapeString(body(b.do(http.MethodGet, "/confirm?ref=cnr_2", "", nil)))
	// Its preview, stored without labels, reads by the details' own names.
	if !strings.Contains(page, "<dt>consequences</dt><dd><div>"+said+"</div></dd>") {
		t.Fatalf("the confirmation page does not say what goes:\n%s", page)
	}
}

// The window a confirmation is drawn in holds the keyboard in its
// passphrase box, the one box it has, after a refused passphrase too, and
// reads the change again once it waited past what its answer may sign: one
// still waiting is asked afresh, and one made or ended elsewhere is said
// to be, in a window that closes by itself and offers nothing more.
func TestConfirm_ItsWindowTakesTheKeyboardAndGoesOnceTheChangeIsOver(t *testing.T) {
	home, b, p := confirmable(t)
	const again = `<meta http-equiv="refresh" content="60;url=/confirm?ref=cnr_1">`
	asks := func(page string) {
		t.Helper()
		if strings.Count(page, "autofocus") != 1 || !strings.Contains(page, `autocomplete="off" autofocus></label>`) ||
			!strings.Contains(page, again) || !strings.Contains(page, "Add the credential github?") {
			t.Fatalf("the confirmation's window:\n%s", page)
		}
	}
	draw := func() string { return body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)) }
	asks(draw())
	asks(body(b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {otherPassphrase(t, p)}})))
	b.now.Add(int64(61 * time.Second))
	asks(draw())

	home.mu.Lock()
	delete(home.pending, "cnr_1")
	home.mu.Unlock()
	page := draw()
	if !strings.Contains(page, "<script>"+closeScript+"</script>") || !strings.Contains(page, "That change was made or ended already") ||
		strings.Contains(page, "<form") || strings.Contains(page, again) {
		t.Fatalf("the window of a change that is over:\n%s", page)
	}
}

func TestConfirm_CancelTimeoutOrAChangedPreviewSignsNothing(t *testing.T) {
	home, b, p := confirmable(t)
	decide := func(decision string) string {
		return body(b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {decision}, "secret": {p}}))
	}
	draw := func() { b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil) }

	draw()
	if page := decide("cancel"); len(home.confirmed) != 0 || !strings.Contains(page, "Nothing was confirmed") {
		t.Fatal("a cancel signed")
	}

	draw()
	b.now.Add(int64(61 * time.Second))
	if page := decide("confirm"); len(home.confirmed) != 0 || !strings.Contains(page, "waited too long") {
		t.Fatal("a timed-out confirmation signed")
	}

	draw()
	home.mu.Lock()
	home.pending["cnr_1"]["preview"] = map[string]any{"resource": "gitlab", "athanor": "Household"}
	home.mu.Unlock()
	if page := decide("confirm"); len(home.confirmed) != 0 || !strings.Contains(page, "not the one shown") {
		t.Fatal("a changed preview signed")
	}
}

// A locked box draws nothing and asks CYFR for nothing.
func TestConfirm_ALockedBoxFetchesNothing(t *testing.T) {
	home, b, _ := confirmable(t)
	b.post("/lock", nil)
	ops := len(home.opsSeen())
	w := b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)
	if len(home.opsSeen()) != ops || !strings.Contains(body(w), "Unlock this device first") {
		t.Fatal("a locked box fetched a confirmation")
	}
}

// A confirmation is read by its declaration (confirmation.pending's
// answer): a record the box cannot read, here words without the sentence
// every operation's words carry, is no confirmation it draws, and nothing
// of it is asked.
// unreadableConfirmation is what the box says of a confirmation CYFR holds
// by the name asked and the box cannot read.
const unreadableConfirmation = "CYFR holds a confirmation by that name that this device cannot read. Nothing is shown, and nothing is signed."

func TestConfirm_ARecordItCannotReadIsNotDrawn(t *testing.T) {
	home, b, _ := confirmable(t)
	home.mu.Lock()
	home.pending["cnr_1"]["words"] = map[string]any{"title": "Add the credential"}
	home.mu.Unlock()
	page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil))
	if !strings.Contains(page, unreadableConfirmation) || strings.Contains(page, "Add the credential") {
		t.Fatalf("a confirmation the box cannot read was drawn, or not said:\n%s", page)
	}
}

// A preview holding a number this box cannot read is not drawn: what the
// page shows before a person signs is what CYFR stored, or nothing.
func TestConfirm_APreviewNumberItCannotReadIsNotDrawn(t *testing.T) {
	for _, count := range []string{"100", "1" + strings.Repeat("0", 310)} {
		home, b, _ := confirmable(t)
		home.mu.Lock()
		home.pending["cnr_1"]["preview"].(map[string]any)["details"] = map[string]any{"count": json.Number(count)}
		home.mu.Unlock()
		page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil))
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

// A drawn confirmation read again is shown only as read now: a record CYFR
// still holds and this box cannot read is said to be unreadable, one CYFR
// no longer holds is said to be gone, and either way the earlier question
// is taken away and nothing is asked or signed for it.
func TestConfirm_ARefreshItCannotReadTakesTheQuestionAway(t *testing.T) {
	for _, tc := range []struct {
		name, said string
		change     func(home *fakeHome)
	}{
		{"held and unreadable", unreadableConfirmation, func(home *fakeHome) {
			delete(home.pending["cnr_1"]["words"].(map[string]any), "sentence")
		}},
		{"no longer held", "That change was made or ended already, so there is nothing to confirm.", func(home *fakeHome) {
			delete(home.pending, "cnr_1")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home, b, p := confirmable(t)
			if page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil)); !strings.Contains(page, "Add the credential github?") {
				t.Fatalf("the confirmation was not drawn:\n%s", page)
			}
			home.mu.Lock()
			tc.change(home)
			home.mu.Unlock()
			page := body(b.do(http.MethodGet, "/confirm?ref=cnr_1", "", nil))
			if !strings.Contains(page, tc.said) || strings.Contains(page, "Add the credential github?") {
				t.Fatalf("a refresh %s did not say %q alone:\n%s", tc.name, tc.said, page)
			}
			b.post("/confirm/decide", url.Values{"ref": {"cnr_1"}, "decision": {"confirm"}, "secret": {p}})
			home.mu.Lock()
			defer home.mu.Unlock()
			if len(home.asked) != 0 || len(home.confirmed) != 0 {
				t.Fatalf("a refresh %s was asked %d times and confirmed %d times", tc.name, len(home.asked), len(home.confirmed))
			}
		})
	}
}

// newPasskey is a passkey as a browser makes one: a P-256 point,
// uncompressed, and a random credential id.
func newPasskey(t *testing.T) account.Key {
	t.Helper()
	priv, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pub := priv.PublicKey().Bytes()
	cid := make([]byte, 16)
	_, _ = rand.Read(cid)
	return account.Key{Kid: account.Kid(pub), Alg: "es256", Kind: "passkey", Pub: pub, CredentialID: cid}
}

// waitingPasskey is the record pairing.waiting lists for key under ref.
func waitingPasskey(ref string, key account.Key) map[string]any {
	return map[string]any{"ref": ref, "code": account.ShortCode(key.Kid), "key": key.Map(), "asked_at": "2026-11-14T12:00:00Z"}
}

// passkeyAsked sets a box up through to Prism, its account's only key the
// box's own, and has the CYFR hold one passkey a browser asks to add under
// pkw_1. It answers the box's passphrase, its key record and the passkey.
func passkeyAsked(t *testing.T) (*fakeHome, *box, string, *holder.Record, account.Key) {
	t.Helper()
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	p := setUpAndOpen(t, home, b)
	rec, err := holder.Load(b.record)
	if err != nil {
		t.Fatal(err)
	}
	if st := home.accounts.State(t, rec.Identifier); len(st.Keys) != 1 || st.Keys[0].Kid != account.Kid(rec.PublicKey) {
		t.Fatalf("the account's keys are not the box's alone: %+v", st.Keys)
	}
	key := newPasskey(t)
	home.mu.Lock()
	home.waiting["pkw_1"] = waitingPasskey("pkw_1", key)
	home.mu.Unlock()
	return home, b, p, rec, key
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

func (d dropAppendAnswers) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := d.base.RoundTrip(r)
	if err == nil && r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/append") {
		resp.Body.Close()
		return nil, errors.New("the answer was lost")
	}
	return resp, err
}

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

func answered(status int, body string) *http.Response {
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"application/json"}},
		Body: io.NopCloser(strings.NewReader(body))}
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

// A CYFR whose bound is spent closes the channel 1013 with when to try
// again; any other try-again close is a CYFR not reachable now. The page
// says which.
func TestChannel_ASpentBoundIsToldApartFromAnUnreachableCYFR(t *testing.T) {
	for _, tc := range []struct{ reason, want string }{
		{"unavailable", "CYFR could not be reached"},
		{"rate_limited; retry_after_s=37", "CYFR is refusing attempts for the moment. Try again in 37 seconds."},
		{"rate_limited; retry_after_s=1", "CYFR is refusing attempts for the moment. Try again in 1 second."},
		{"rate_limited", "CYFR could not be reached"},
	} {
		t.Run(tc.reason, func(t *testing.T) {
			home := newFakeHome(t)
			b := newBox(t, home, t.TempDir())
			setUpAndOpen(t, home, b)
			home.mu.Lock()
			conns := home.conns
			home.conns = nil
			home.mu.Unlock()
			for _, c := range conns {
				c.Close(websocket.StatusTryAgainLater, tc.reason)
			}
			b.hides("a close to try again later")
			if page := b.page(); b.shell.Unlocked() || !strings.Contains(html.UnescapeString(page), tc.want) {
				t.Fatalf("the box did not lock saying %q: %s", tc.want, page)
			}
		})
	}
}

// Adding the device to an account reads that account's log at the
// account service the registry names. One other than this CYFR's, the one
// approved for it, is never contacted: the page says where the account is.
func TestEnroll_AnAccountServiceOtherThanThisCYFRsIsNeverContacted(t *testing.T) {
	var contacted atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		contacted.Add(1)
		http.NotFound(w, r)
	}))
	defer other.Close()
	var registry *httptest.Server
	registry = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/account/config.json":
			_ = json.NewEncoder(w).Encode(map[string]any{"directory": registry.URL, "registry": registry.URL, "policy": nil})
		case "/v1/handles/alice":
			_ = json.NewEncoder(w).Encode(map[string]any{"protocol": "cyfr-handle/v1", "registry": "127.0.0.1", "handle": "alice",
				"identifier": "per_" + strings.Repeat("ab", 32), "directory": other.URL})
		default:
			http.NotFound(w, r)
		}
	}))
	defer registry.Close()
	b := newBoxAt(t, newFakeHome(t), t.TempDir(), registry.URL)
	p := b.shown()
	b.post("/make", url.Values{"secret": {p}, "again": {p}})
	b.post("/enroll", url.Values{"name": {"alice"}})
	page := html.UnescapeString(b.page())
	if !strings.Contains(page, "@alice's account is at the account service "+other.URL+", not at "+registry.URL) {
		t.Fatalf("the page did not say where the account is:\n%s", page)
	}
	if n := contacted.Load(); n != 0 {
		t.Fatalf("the account service the registry named was contacted %d times", n)
	}
}

// A remote CYFR selected over a local project's working record that
// refuses the device's first hello (4403) changes nothing in the list:
// only an admission that succeeded adds the CYFR's entry.
func TestSelection_ARefusedFirstHelloLeavesTheWorkingRecord(t *testing.T) {
	home := newFakeHome(t)
	// Someone is set up there already, and the door admits no one new.
	home.mu.Lock()
	home.setupUsed = true
	home.mu.Unlock()
	file := Homes(filepath.Join(t.TempDir(), "homes.json"))
	box, err := file.SelectLocal("http://localhost:4000", "/home/ada/cyfr", Typed)
	if err == nil {
		err = box.Commit()
	}
	if err != nil {
		t.Fatal(err)
	}
	admit(t, box, "pcl_box", `{"box":1}`)
	before, _ := os.ReadFile(string(file))
	sel, err := file.Select(home.address(), Typed)
	if err != nil {
		t.Fatal(err)
	}
	b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), func(c *Config) { c.Clients = sel })
	b.setUp("alice")
	b.post("/saved", nil)
	if b.shell.Unlocked() || len(home.hellosSeen()) != 1 {
		t.Fatalf("the CYFR did not refuse the first hello: hellos %v", home.hellosSeen())
	}
	if after, _ := os.ReadFile(string(file)); string(after) != string(before) {
		t.Fatalf("a refused first hello replaced the working record:\n%s", after)
	}
}

// A device that locks itself unlocks only while what would lock it is
// known to work: otherwise no PIN or passphrase opens it and no open
// device hands out a ticket, and the page says why in place of the form.
func TestUnwatched_PermitsNoUnlock(t *testing.T) {
	const why = "This screen stays locked because it cannot tell when this device goes to sleep."
	home := newFakeHome(t)
	var unwatched atomic.Value
	unwatched.Store("")
	b := newBoxAt(t, home, t.TempDir(), home.accounts.URL(), func(c *Config) {
		c.Unwatched = func() string { return unwatched.Load().(string) }
	})
	p := b.setUp("alice")
	b.post("/saved", nil)
	if !b.shell.Unlocked() {
		t.Fatalf("a watched box did not finish its setup:\n%s", b.page())
	}

	unwatched.Store(why)
	if w := b.post("/open", nil); strings.Contains(w.Header().Get("Location")+w.Body.String(), "/auth/device/complete") {
		t.Fatal("an unwatched box handed out a ticket")
	}
	b.shell.Lock("")
	if w := b.post("/unlock", url.Values{"secret": {p}}); b.shell.Unlocked() || strings.Contains(w.Header().Get("Location")+w.Body.String(), "/auth/device/complete") {
		t.Fatal("an unwatched box unlocked")
	}
	page := b.page()
	if !strings.Contains(page, why) || strings.Contains(page, `action="/unlock"`) || strings.Contains(page, "CYFR is locked") {
		t.Fatalf("an unwatched box's page is\n%s", page)
	}

	unwatched.Store("")
	ticketOf(t, b.post("/unlock", url.Values{"secret": {p}}), home)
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

// No @name breaks over two lines at its hyphen: the pages keep each whole,
// in a heading and in a sentence (.handle, which their styles keep on one
// line: internal/desktop).
func TestPages_AnAtNameIsKeptWhole(t *testing.T) {
	if got := handles("Someone has @w22838c-iris already, not <b>."); got !=
		`Someone has <span class="handle">@w22838c-iris</span> already, not &lt;b&gt;.` {
		t.Fatalf("handles answered %s", got)
	}
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	b.setUp("ada-b")
	home.accounts.Hold("ada-b", "per_"+strings.Repeat("0", 64))
	b.post("/saved", nil)
	raw := b.do(http.MethodGet, "/", "", nil).Body.String()
	if !strings.Contains(raw, `<span class="handle">@ada-b</span>`) {
		t.Fatalf("the page keeps no @name whole:\n%s", raw)
	}
}
