// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"context"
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
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
	"golang.org/x/net/proxy"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/shell"
)

// linkVector is the link vectors' link of role, from tests/fixtures/link.json.
func linkVector(t *testing.T, role string) (text string, l link.Link) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "link.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Links []struct {
			Text string `json:"text"`
			Role string `json:"role"`
		} `json:"links"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	for _, row := range v.Links {
		if row.Role == role {
			l, err := link.ParseLink(row.Text)
			if err != nil {
				t.Fatal(err)
			}
			return row.Text, l
		}
	}
	t.Fatalf("link.json holds no %q link", role)
	return "", l
}

// tunnelTo is a fake tunnel to a stub CYFR: it lets the installation in
// once in is set, records every address dialled and reaches the stub for
// the link's host alone.
type tunnelTo struct {
	host string
	stub string
	in   *atomic.Bool
	// offline is the relay out of reach, every ask answered so.
	offline *atomic.Bool
	mu      sync.Mutex
	dialed  []string
	asks    int
	closed  bool
}

func (f *tunnelTo) Ask(context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.asks++
	if f.closed {
		return net.ErrClosed
	}
	if f.offline != nil && f.offline.Load() {
		return fmt.Errorf("%w (refused)", link.ErrRelayUnreached)
	}
	if !f.in.Load() {
		return fmt.Errorf("%w (no answer)", link.ErrNotLetIn)
	}
	return nil
}

func (f *tunnelTo) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	f.mu.Lock()
	f.dialed = append(f.dialed, addr)
	closed := f.closed
	f.mu.Unlock()
	if closed || addr != f.host || !f.in.Load() {
		return nil, fmt.Errorf("the fake tunnel reaches %s alone", f.host)
	}
	var d net.Dialer
	return d.DialContext(ctx, network, f.stub)
}

func (f *tunnelTo) Close() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.closed = true
	return nil
}

func (f *tunnelTo) isClosed() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.closed
}

// linkedApp is an app whose links open fake tunnels to one stub CYFR,
// whose sign-in page names cyfr.run, with the service's ordinary client
// failing the test at any use, and account.Discover reading through the
// client it is given.
type linkedApp struct {
	*app
	in      atomic.Bool
	offline atomic.Bool
	stub    *httptest.Server
	mu      sync.Mutex
	hosts   []string
	tunnels []*tunnelTo
	keys    []string
	// own is every request the app's own client was given; shell is the
	// client the device's shell at the CYFR was made with.
	own   []string
	shell *http.Client
}

func newLinkedApp(t *testing.T, dir string) *linkedApp {
	t.Helper()
	la := &linkedApp{}
	la.stub = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		la.mu.Lock()
		la.hosts = append(la.hosts, r.Host)
		la.mu.Unlock()
		if r.URL.Path == "/login" {
			fmt.Fprintf(w, `<main data-account-directory="%s"></main>`, la.directory.Load().(string))
			return
		}
		io.WriteString(w, "prism")
	}))
	t.Cleanup(la.stub.Close)
	la.app = newApp(t, dir, &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		la.mu.Lock()
		la.own = append(la.own, r.URL.String())
		la.mu.Unlock()
		return nil, fmt.Errorf("offline")
	})})
	shellOf := la.Shell
	la.Shell = func(c *shell.Config) {
		shellOf(c)
		la.mu.Lock()
		la.shell = c.Client
		la.mu.Unlock()
	}
	la.Discover = account.Discover
	la.Tunnel = func(l link.Link, key string) (Tunnel, error) {
		if l.Role != link.Reach || l.Secret != "" {
			t.Errorf("a tunnel was opened for the link %+v, its role and secret beside it", l)
		}
		f := &tunnelTo{host: link.Host(l), stub: la.stub.Listener.Addr().String(), in: &la.in, offline: &la.offline}
		la.mu.Lock()
		la.tunnels = append(la.tunnels, f)
		la.keys = append(la.keys, key)
		la.mu.Unlock()
		return f, nil
	}
	return la
}

// A link pasted into the chooser makes this computer's installation key
// for that CYFR, kept with the link alone in its entry at the private
// address, and shows the request that key names, its code and check and
// its QR code, at once, asking nothing, while that CYFR never opened here;
// pasted again, after a Cancel too, it shows the same request at once,
// and the chooser's ask asks through the same tunnel. Once let in, the
// CYFR's sign-in page is read through the tunnel at its private address,
// the CYFR is proposed at that address with the engine's route, a proxy
// that reaches it through the tunnel, and opened. Nothing for the CYFR
// reaches any other address, and the app's own client is not used for it;
// the device's shell there reaches its account service as the app's own
// client does, and never through the tunnel. Leaving it ends the tunnel
// and the route.
func TestALinkJoinsOnceLetInAndReachesItsPrivateAddressAlone(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)

	first := la.post(t, "/bootstrap/connect", map[string]string{"address": " " + text + " "})
	if first.Join == nil || first.Home != home || first.Next != "" || first.Error != "" {
		t.Fatalf("an installation not let in answered %+v", first)
	}
	if len(la.tunnels) != 1 || la.tunnels[0].asks != 0 {
		t.Fatalf("the request was shown after asking: %d tunnels, %d asks", len(la.tunnels), la.tunnels[0].asks)
	}
	list, err := la.Homes.Load()
	if err != nil {
		t.Fatal(err)
	}
	rec := list.Homes[home]
	if rec.Link != text || rec.InstallKey != la.keys[0] || rec.ClientID != "" || len(list.Homes) != 1 {
		t.Fatalf("the list holds %+v", list)
	}
	k, err := link.ParseInstallKey(rec.InstallKey)
	if err != nil {
		t.Fatal(err)
	}
	code, check := link.Code(link.InstallPublic(k))
	if first.Join.Request != link.Request(link.InstallPublic(k)) || first.Join.Code != code || first.Join.Check != check ||
		first.Join.Size < 21 || !strings.HasPrefix(first.Join.Path, "M") {
		t.Fatalf("the request shown is %+v", first.Join)
	}
	again := la.post(t, "/bootstrap/connect", map[string]string{"address": text})
	if again.Join == nil || again.Join.Request != first.Join.Request || len(la.tunnels) != 1 || la.tunnels[0].asks != 0 {
		t.Fatalf("pasted again: %+v, %d tunnels", again, len(la.tunnels))
	}
	if asked := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"}); asked.Join == nil ||
		asked.Join.Request != first.Join.Request || len(la.tunnels) != 1 || la.tunnels[0].asks != 1 {
		t.Fatalf("asked again: %+v, %d tunnels", asked, len(la.tunnels))
	}
	la.post(t, "/bootstrap/cancel", map[string]string{"cyfr": home})
	if after := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); after.Join == nil ||
		after.Join.Request != first.Join.Request || len(la.tunnels) != 2 || la.tunnels[1].asks != 0 {
		t.Fatalf("pasted after a Cancel: %+v, %d tunnels", after, len(la.tunnels))
	}
	la.quiet(t)
	if len(la.hosts) != 0 {
		t.Fatalf("the CYFR was reached before it let this computer in: %v", la.hosts)
	}

	la.in.Store(true)
	done := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
	m := la.next(t)
	if m.Type != TypeHome || m.Home != home || m.Account != account.DefaultDirectory || m.Setup != "" || m.Invite != "" ||
		!strings.HasPrefix(m.Proxy, "socks5://127.0.0.1:") {
		t.Fatalf("main heard %+v", m)
	}
	la.ready(home)
	if got := answered(t, done); got.Next != "/" || got.Error != "" {
		t.Fatalf("Connect answered %+v", got)
	}
	la.opened(t, home)

	// The engine's route: the proxy main is told carries the private
	// address to the CYFR, and refuses any other.
	socks, err := proxy.SOCKS5("tcp", strings.TrimPrefix(m.Proxy, "socks5://"), nil, proxy.Direct)
	if err != nil {
		t.Fatal(err)
	}
	engine := &http.Client{Transport: &http.Transport{Dial: socks.Dial}}
	resp, err := engine.Get(home + "/")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if string(body) != "prism" {
		t.Fatalf("the route answered %q", body)
	}
	if _, err := engine.Get("http://h-aaaaaaaaaaaaaaaa.localhost:" + fmt.Sprint(l.Port) + "/"); err == nil {
		t.Fatal("the route carried another private name")
	}
	la.mu.Lock()
	own, sh := len(la.own), la.shell
	la.mu.Unlock()
	if own != 0 {
		t.Fatalf("the app's own client was given %v", la.own)
	}
	if resp, err := sh.Get(home + "/login"); err != nil {
		t.Fatalf("the shell's client did not reach the CYFR: %v", err)
	} else {
		resp.Body.Close()
	}
	if _, err := sh.Get(account.DefaultDirectory + "/directory"); err == nil {
		t.Fatal("the offline account service answered")
	}
	la.mu.Lock()
	if len(la.own) != 1 || !strings.HasPrefix(la.own[0], account.DefaultDirectory) {
		t.Errorf("the account service was asked as %v", la.own)
	}
	la.mu.Unlock()
	tun := la.tunnels[1]
	tun.mu.Lock()
	for _, at := range tun.dialed {
		if at != link.Host(l) {
			t.Errorf("the tunnel was asked for %s", at)
		}
	}
	tun.mu.Unlock()
	la.mu.Lock()
	for _, h := range la.hosts {
		if h != strings.TrimPrefix(home, "http://") {
			t.Errorf("the CYFR was asked for host %s", h)
		}
	}
	la.mu.Unlock()

	in, main := io.Pipe()
	ran := make(chan error, 1)
	go func() { ran <- la.Run(in) }()
	t.Cleanup(func() {
		main.Close()
		<-ran
	})
	io.WriteString(main, `{"version":2,"type":"leave","id":1}`+"\n")
	if m := la.next(t); m.Type != TypeLocked {
		t.Fatalf("main heard %+v", m)
	}
	if m := la.next(t); m.Type != TypeLeft {
		t.Fatalf("main heard %+v", m)
	}
	if !tun.isClosed() {
		t.Error("the tunnel of the CYFR left is open")
	}
	if _, err := engine.Get(home + "/"); err == nil {
		t.Error("the route of the CYFR left still carries it")
	}
}

// A link pasted into the chooser lists its CYFR, at its private address,
// on the rail as its request shows: the rail waiting on the list it showed
// hears the change.
func TestALinksRequestListsItsCYFROnTheRail(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "")
	before := la.rail(t, 0)
	if len(before.CYFRs) != 0 {
		t.Fatalf("the rail shows %+v before the link", before.CYFRs)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	read := make(chan *httptest.ResponseRecorder, 1)
	go func() { read <- la.readRail(ctx, la.ReadToken, before.Seq) }()
	if a := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); a.Join == nil {
		t.Fatalf("the link answered %+v", a)
	}
	w := <-read
	var got railList
	if w.Body.Len() == 0 || json.Unmarshal(w.Body.Bytes(), &got) != nil {
		t.Fatalf("the rail did not hear the link's CYFR listed: %d %q", w.Code, w.Body)
	}
	if want := []RailCYFR{{Home: l.Public().Address(l.Port)}}; len(got.CYFRs) != 1 || got.CYFRs[0] != want[0] {
		t.Fatalf("the rail shows %+v", got.CYFRs)
	}
}

// A link of a higher version says to update the app, and one that is not
// a whole link says to copy it again, whole, quoting nothing of it and
// naming no reason of the parser's: neither keeps anything or opens a
// tunnel.
func TestALinkTheAppCannotReadSaysWhyAndKeepsNothing(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	text, _ := linkVector(t, "setup")
	newer := strings.Replace(text, "cyfr://link/1/", "cyfr://link/2/", 1)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": newer}); !strings.Contains(got.Error, "newer CYFR app") ||
		!strings.Contains(got.Error, "Update this app") {
		t.Fatalf("a newer link answered %+v", got)
	}
	cut := text[:len(text)-3]
	got := la.post(t, "/bootstrap/connect", map[string]string{"address": cut})
	if got.Error != "That is not a whole CYFR link. Copy it again, whole." {
		t.Fatalf("a cut link answered %+v", got)
	}
	if list, _ := la.Homes.Load(); len(list.Homes) != 0 || len(la.tunnels) != 0 {
		t.Fatalf("a refused link kept %+v and opened %d tunnels", list, len(la.tunnels))
	}
}

// A setup link's token and an invitation link's code each go to main with
// the proposal and to the device's first hello, at its first
// Connect, which asks first: a CYFR with no person lets every
// installation in, and an invitation lets in the one it was made for. The
// list keeps the setup link's token never, and the invitation's link whole
// until the device's first hello spends its code (shell.Homes.Join), in
// the list's own file, private to its owner; once handed on neither is
// held with the tunnel or the CYFR committed.
func TestALinksRoleGoesWithItsProposal(t *testing.T) {
	for _, role := range []string{"setup", "invite"} {
		t.Run(role, func(t *testing.T) {
			dir := t.TempDir()
			la := newLinkedApp(t, dir)
			la.in.Store(true)
			text, l := linkVector(t, role)
			var hello, invitation string
			la.Shell = func(c *shell.Config) {
				c.Chip = func() bool { return false }
				if c.SetupToken != nil {
					hello, _ = c.SetupToken(context.Background())
				}
				invitation = c.Invitation
			}
			done := la.connect(t, "/bootstrap/connect", map[string]string{"address": text})
			m := la.next(t)
			want := Message{Type: TypeHome, Home: l.Public().Address(l.Port), Account: account.DefaultDirectory, Attempt: m.Attempt, Proxy: m.Proxy}
			if role == "setup" {
				want.Setup = l.Secret
			} else {
				want.Invite = l.Secret
			}
			if m != want || (role == "setup") != (hello == l.Secret) || role == "invite" && hello != "" ||
				(role == "invite") != (invitation == l.Secret) || role == "setup" && invitation != "" {
				t.Fatalf("main heard %+v, the first hello brings the token %q and the code %q", m, hello, invitation)
			}
			la.ready(want.Home)
			if got := answered(t, done); got.Next != "/" {
				t.Fatalf("Connect answered %+v", got)
			}
			la.mu.Lock()
			linked, committed := la.linked, la.committed
			la.mu.Unlock()
			if linked == nil || linked.held() != "" || committed.Setup != "" || committed.Invite != "" || committed.Home != want.Home {
				t.Fatalf("the CYFR open still holds the link's secret: %+v", committed)
			}
			file := filepath.Join(dir, "homes.json")
			raw, _ := os.ReadFile(file)
			if strings.Contains(string(raw), l.Secret) != (role == "invite") {
				t.Fatalf("the list keeps the link's secret %v: %s", role == "invite", raw)
			}
			if info, err := os.Stat(file); err != nil || info.Mode().Perm() != 0o600 {
				t.Fatalf("the list's file is %v, %v", info.Mode(), err)
			}
			list, _ := la.Homes.Load()
			kept := l
			if role == "setup" {
				kept.Role, kept.Secret = link.Reach, ""
			}
			if list.Homes[want.Home].Link != kept.String() {
				t.Fatalf("the list keeps %+v", list.Homes[want.Home])
			}
		})
	}
}

// A newcomer who pasted an invitation's link and quit before the device's
// first hello brought its code finds it kept: in a new run of the app,
// the CYFR's row pressed hands the code its entry keeps to the device's
// shell, whose first hello brings it, and never to main, which opens no
// invitation's page for it; a row whose CYFR has not let this computer in
// yet asks first, as the invitation's paste did.
func TestAnInvitationsCodeKeptOverAQuitGoesToTheFirstHelloAlone(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	text, l := linkVector(t, "invite")
	home := l.Public().Address(l.Port)
	if first := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); first.Join == nil || la.tunnels[0].asks != 1 {
		t.Fatalf("an invitation not let in yet answered %+v, asking %d times", first, la.tunnels[0].asks)
	}

	// A new run: the CYFR has not let this computer in yet.
	waiting := newLinkedApp(t, dir)
	if got := waiting.post(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"}); got.Join == nil ||
		waiting.tunnels[0].asks != 1 {
		t.Fatalf("the row answered %+v, asking %d times", got, waiting.tunnels[0].asks)
	}

	// Another run, once it has.
	again := newLinkedApp(t, dir)
	again.in.Store(true)
	var invitation string
	again.Shell = func(c *shell.Config) { invitation = c.Invitation }
	done := again.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	m := again.next(t)
	if m.Type != TypeHome || m.Home != home || m.Invite != "" || invitation != l.Secret {
		t.Fatalf("main heard %+v, and the first hello brings %q", m, invitation)
	}
	again.ready(home)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("the row answered %+v", got)
	}
	if list, _ := again.Homes.Load(); list.Homes[home].Link != text {
		t.Fatalf("the list keeps %+v", list.Homes[home])
	}
}

// A CYFR this computer reaches by its link, pressed on the rail by its
// private address, connects through the link and the installation key
// its entry keeps: the same request, asked again, until it lets this
// computer in, shown at once, as that CYFR never opened here.
func TestARowReachedByItsLinkAsksWithTheKeyItKeeps(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	first := la.post(t, "/bootstrap/connect", map[string]string{"address": text})
	if first.Join == nil {
		t.Fatalf("answered %+v", first)
	}
	// A new run of the app: a service of its own over the same list.
	again := newLinkedApp(t, dir)
	got := again.post(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	if got.Join == nil || got.Join.Request != first.Join.Request || len(again.keys) != 1 || again.keys[0] != la.keys[0] ||
		again.tunnels[0].asks != 0 {
		t.Fatalf("the row answered %+v, keys %v then %v", got, la.keys, again.keys)
	}
}

// held is the role's secret t holds.
func (t *through) held() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.secret
}

// Each way away from a link's request closes the tunnel its link was
// given for at once: the person's Cancel of the request, their Cancel of
// the account service asked about, Forget of that CYFR, and a lock. The
// link's secret goes with it, nothing of that link is held after it, the
// chooser's next ask opens no tunnel and asks nothing, and the account
// service declined cannot be approved.
func TestEveryWayAwayFromALinksRequestClosesItsTunnel(t *testing.T) {
	for name, away := range map[string]func(la *linkedApp, home string){
		"Cancel": func(la *linkedApp, home string) {
			if got := la.post(t, "/bootstrap/cancel", map[string]string{"cyfr": home}); got.Error != "" {
				t.Fatalf("Cancel answered %+v", got)
			}
		},
		"Cancel of the account service": func(la *linkedApp, home string) {
			if got := la.post(t, "/bootstrap/cancel", map[string]string{"cyfr": home}); got.Error != "" {
				t.Fatalf("Cancel answered %+v", got)
			}
			if got := la.post(t, "/bootstrap/approve", map[string]string{"cyfr": home, "directory": "https://accounts.example.com/directory"}); got.Error == "" {
				t.Fatalf("an account service declined was approved: %+v", got)
			}
		},
		"Forget": func(la *linkedApp, home string) { la.Forget(home) },
		"a lock": func(la *linkedApp, _ string) {
			la.Lock("the test")
			if m := la.next(t); m.Type != TypeLocked {
				t.Fatalf("main heard %+v", m)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			text, l := linkVector(t, "setup")
			home := l.Public().Address(l.Port)
			if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil {
				t.Fatalf("a link given first answered %+v", got)
			}
			if name == "Cancel of the account service" {
				la.directory.Store("https://accounts.example.com/directory")
				la.in.Store(true)
				if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"}); got.Confirm == "" {
					t.Fatalf("the CYFR's account service was not asked about: %+v", got)
				}
			}
			la.mu.Lock()
			held := la.joining
			la.mu.Unlock()
			if held == nil || held.held() != l.Secret {
				t.Fatal("no tunnel holds the link given")
			}
			away(la, home)
			tun := la.tunnels[0]
			for bound := time.Now().Add(5 * time.Second); !tun.isClosed(); {
				if time.Now().After(bound) {
					t.Fatal("the tunnel is still open")
				}
				time.Sleep(10 * time.Millisecond) // sleep-ok: a lock closes the tunnel apart from its answer; bounded above
			}
			la.mu.Lock()
			joining, pending := la.joining, la.pending
			la.mu.Unlock()
			if joining != nil || pending != nil || held.held() != "" {
				t.Fatalf("still held: joining %v, pending %v, secret %q", joining, pending, held.held())
			}
			asks := tun.asks
			got := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
			if got.Join != nil || got.Error != stoppedAsking(home) || len(la.tunnels) != 1 || tun.asks != asks {
				t.Fatalf("the chooser's next ask answered %+v, %d tunnels, %d asks", got, len(la.tunnels), tun.asks)
			}
		})
	}
}

// A Cancel while the CYFR a link reaches is proposed to main opens
// nothing: the home-ready that follows commits nothing, and the route
// served for that proposal ends with its tunnel.
func TestACancelWhileItsCYFRIsProposedOpensNothing(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil {
		t.Fatalf("a link given first answered %+v", got)
	}
	la.in.Store(true)
	done := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
	m := la.next(t)
	if m.Type != TypeHome || m.Proxy == "" {
		t.Fatalf("main heard %+v", m)
	}
	if got := la.post(t, "/bootstrap/cancel", map[string]string{"cyfr": home}); got.Error != "" {
		t.Fatalf("Cancel answered %+v", got)
	}
	la.ready(home)
	if got := answered(t, done); got.Next != "" || got.Error != stoppedAsking(home) {
		t.Fatalf("Connect answered %+v", got)
	}
	la.quiet(t)
	la.mu.Lock()
	pages, linked := la.pages, la.linked
	la.mu.Unlock()
	if pages != nil || linked != nil || !la.tunnels[0].isClosed() {
		t.Fatalf("the CYFR opened: pages %v, linked %v, tunnel closed %v", pages, linked, la.tunnels[0].isClosed())
	}
	socks, err := proxy.SOCKS5("tcp", strings.TrimPrefix(m.Proxy, "socks5://"), nil, proxy.Direct)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := (&http.Client{Transport: &http.Transport{Dial: socks.Dial}}).Get(home + "/"); err == nil {
		t.Error("the route served for the proposal still carries the CYFR")
	}
}

// A chooser shown anew, by the rail, a reload or its page's loss, asks
// first for what it shows: the tunnel kept for a link's request no page
// shows any more closes then, with its secret.
func TestAChooserShownAnewClosesALinksTunnel(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "setup")
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil {
		t.Fatalf("a link given first answered %+v", got)
	}
	la.mu.Lock()
	held := la.joining
	la.mu.Unlock()
	la.post(t, "/bootstrap/state", map[string]string{})
	la.mu.Lock()
	joining := la.joining
	la.mu.Unlock()
	if !la.tunnels[0].isClosed() || joining != nil || held.held() != "" {
		t.Fatalf("a fresh chooser left the tunnel open (%v) or held (%v)", !la.tunnels[0].isClosed(), joining)
	}
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"}); got.Error != stoppedAsking(l.Public().Address(l.Port)) {
		t.Fatalf("the old page's ask answered %+v", got)
	}
}

// A setup link whose CYFR does not let this computer in shows its request
// after asking, at its first Connect: asked once.
func TestASetupLinkNotLetInAsksBeforeItShowsItsRequest(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, _ := linkVector(t, "setup")
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil || la.tunnels[0].asks != 1 {
		t.Fatalf("answered %+v after %d asks", got, la.tunnels[0].asks)
	}
}

// An ask whose relay this computer cannot reach shows the request all the
// same, saying so; reached again, the screen says nothing of it.
func TestAnAskWhoseRelayIsOutOfReachShowsTheRequestSayingSo(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, _ := linkVector(t, "")
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil || got.Join.Offline {
		t.Fatalf("the first Connect answered %+v", got)
	}
	la.offline.Store(true)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"}); got.Join == nil || !got.Join.Offline || got.Error != "" {
		t.Fatalf("with the relay out of reach the ask answered %+v", got)
	}
	la.offline.Store(false)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"}); got.Join == nil || got.Join.Offline {
		t.Fatalf("with the relay reached the ask answered %+v", got)
	}
}

// A link's Connect that ends in an error before any request showed
// closes its tunnel with the link's secret: a setup link let in, whose
// CYFR's sign-in page cannot be read.
func TestALinksConnectEndingInAnErrorClosesItsTunnel(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	la.in.Store(true)
	text, _ := linkVector(t, "setup")
	var held *through
	la.Discover = func(context.Context, *http.Client, string) (account.Discovered, error) {
		la.mu.Lock()
		held = la.joining
		la.mu.Unlock()
		return account.Discovered{}, fmt.Errorf("its sign-in page did not answer")
	}
	got := la.post(t, "/bootstrap/connect", map[string]string{"address": text})
	if got.Error == "" || got.Join != nil || got.Next != "" {
		t.Fatalf("Connect answered %+v", got)
	}
	la.mu.Lock()
	joining := la.joining
	la.mu.Unlock()
	if held == nil || held.held() != "" || joining != nil || !la.tunnels[0].isClosed() {
		t.Fatalf("after the error: secret %q, joining %v, tunnel closed %v", held.held(), joining, la.tunnels[0].isClosed())
	}
}

// A link's CYFR whose selection cannot be remembered opens nothing, and
// its tunnel and the route served for its proposal close with that error:
// at the chooser's ask, and at the approval of an account service asked
// about.
func TestALinksCommitEndingInAnErrorClosesItsTunnel(t *testing.T) {
	for _, way := range []string{"the ask", "the approval"} {
		t.Run(way, func(t *testing.T) {
			dir := t.TempDir()
			la := newLinkedApp(t, dir)
			text, l := linkVector(t, "")
			home := l.Public().Address(l.Port)
			if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil {
				t.Fatalf("a link given first answered %+v", got)
			}
			la.in.Store(true)
			var done <-chan answer
			if way == "the approval" {
				const other = "https://accounts.example.com/directory"
				la.directory.Store(other)
				if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"}); got.Confirm == "" {
					t.Fatalf("the account service was not asked about: %+v", got)
				}
				readOnly(t, dir)
				done = la.connect(t, "/bootstrap/approve", map[string]string{"cyfr": home, "directory": other})
			} else {
				readOnly(t, dir)
				done = la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
			}
			m := la.next(t)
			if m.Type != TypeHome || m.Proxy == "" {
				t.Fatalf("main heard %+v", m)
			}
			la.ready(home)
			if got := answered(t, done); got.Next != "" || !strings.Contains(got.Error, "could not remember") {
				t.Fatalf("answered %+v", got)
			}
			la.quiet(t)
			la.mu.Lock()
			joining, linked := la.joining, la.linked
			la.mu.Unlock()
			if joining != nil || linked != nil || !la.tunnels[0].isClosed() {
				t.Fatalf("after the error: joining %v, linked %v, tunnel closed %v", joining, linked, la.tunnels[0].isClosed())
			}
			socks, err := proxy.SOCKS5("tcp", strings.TrimPrefix(m.Proxy, "socks5://"), nil, proxy.Direct)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := (&http.Client{Transport: &http.Transport{Dial: socks.Dial}}).Get(home + "/"); err == nil {
				t.Error("the route served for the proposal still carries the CYFR")
			}
		})
	}
}

// readOnly makes dir, the list's folder, refuse every write until the
// test ends.
func readOnly(t *testing.T, dir string) {
	t.Helper()
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(dir, 0o700) })
}

// closedWithin waits, within five seconds, for f to be closed.
func closedWithin(t *testing.T, f *tunnelTo) {
	t.Helper()
	for bound := time.Now().Add(5 * time.Second); !f.isClosed(); {
		if time.Now().After(bound) {
			t.Fatal("the tunnel is still open")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: some ends close the tunnel apart from their answer; bounded above
	}
}

// The app's end, another link given for the same CYFR and another CYFR
// opened each close the tunnel a link's request was shown for.
func TestTheEndAnotherLinkAndAnotherCYFREachCloseALinksTunnel(t *testing.T) {
	text, l := linkVector(t, "")
	shown := func(t *testing.T) *linkedApp {
		la := newLinkedApp(t, t.TempDir())
		if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil {
			t.Fatalf("a link given first answered %+v", got)
		}
		return la
	}
	t.Run("the app's end", func(t *testing.T) {
		la := shown(t)
		la.End()
		closedWithin(t, la.tunnels[0])
	})
	t.Run("another link", func(t *testing.T) {
		la := shown(t)
		ci, err := tailcat.ParseAddr(l.Tailcat)
		if err != nil {
			t.Fatal(err)
		}
		ci.Region[0].Nodes[0].HostName = "moved.example.com"
		moved := l
		moved.Tailcat = ci.Addr()
		if got := la.post(t, "/bootstrap/connect", map[string]string{"address": moved.String()}); got.Join == nil || len(la.tunnels) != 2 {
			t.Fatalf("the link given anew answered %+v, %d tunnels", got, len(la.tunnels))
		}
		closedWithin(t, la.tunnels[0])
		if la.tunnels[1].isClosed() {
			t.Fatal("the new link's tunnel is closed")
		}
	})
	t.Run("another CYFR", func(t *testing.T) {
		la := shown(t)
		la.Discover = func(context.Context, *http.Client, string) (account.Discovered, error) {
			return account.Discovered{Directory: account.DefaultDirectory, Origin: "https://cyfr.run"}, nil
		}
		done := la.connect(t, "/bootstrap/connect", map[string]string{"address": "https://cyfr.example.com"})
		if m := la.next(t); m.Type != TypeHome || m.Home != "https://cyfr.example.com" {
			t.Fatalf("main heard %+v", m)
		}
		la.ready("https://cyfr.example.com")
		if got := answered(t, done); got.Next != "/" {
			t.Fatalf("Connect answered %+v", got)
		}
		closedWithin(t, la.tunnels[0])
	})
}

// A later ask that fails before its link is read, at the reading of the
// list, answers its error the one way too: the tunnel closes.
func TestAnAskWhoseListCannotBeReadClosesItsTunnel(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	text, _ := linkVector(t, "")
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); got.Join == nil {
		t.Fatalf("a link given first answered %+v", got)
	}
	if err := os.WriteFile(filepath.Join(dir, "homes.json"), []byte("not a list"), 0o600); err != nil {
		t.Fatal(err)
	}
	got := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
	if got.Error == "" || got.Join != nil {
		t.Fatalf("the ask answered %+v", got)
	}
	la.mu.Lock()
	joining := la.joining
	la.mu.Unlock()
	if joining != nil || !la.tunnels[0].isClosed() {
		t.Fatalf("after the error: joining %v, tunnel closed %v", joining, la.tunnels[0].isClosed())
	}
}

// The passphrase a setup showed is the run's: the CYFR left, a lock, and
// opened again in the same run shows the setup the same one, and a new
// run of the app keeps nothing of it.
func TestASetupLeftAndComeBackToInOneRunKeepsItsPassphrase(t *testing.T) {
	dir := t.TempDir()
	open := func(la *linkedApp, body map[string]string) string {
		t.Helper()
		la.Shell = func(c *shell.Config) { c.Chip = func() bool { return false } }
		done := la.connect(t, "/bootstrap/connect", body)
		m := la.next(t)
		for m.Type != TypeHome {
			m = la.next(t)
		}
		la.ready(m.Home)
		if got := answered(t, done); got.Next != "/" {
			t.Fatalf("Connect answered %+v", got)
		}
		la.mu.Lock()
		sh := la.sh
		la.mu.Unlock()
		return sh.View().Passphrase
	}
	la := newLinkedApp(t, dir)
	la.in.Store(true)
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	if first := la.post(t, "/bootstrap/connect", map[string]string{"address": text}); first.Join == nil {
		t.Fatalf("answered %+v", first)
	}
	p := open(la, map[string]string{"address": text, "again": "true"})
	if p == "" {
		t.Fatal("the setup shows no passphrase")
	}
	la.Leave(1)
	if again := open(la, map[string]string{"address": home, "kept": "true"}); again != p {
		t.Fatalf("the setup come back to in the same run shows %q, not %q", again, p)
	}
	other := newLinkedApp(t, dir)
	other.in.Store(true)
	if next := open(other, map[string]string{"address": home, "kept": "true"}); next == p || next == "" {
		t.Fatalf("a new run shows %q", next)
	}
}

// openLinked opens the CYFR the link vectors' link reaches, once let in,
// and answers its address and that link.
func (la *linkedApp) openLinked(t *testing.T) (home, text string) {
	t.Helper()
	la.in.Store(true)
	text, l := linkVector(t, "")
	home = l.Public().Address(l.Port)
	la.post(t, "/bootstrap/connect", map[string]string{"address": text})
	done := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
	if m := la.next(t); m.Type != TypeHome {
		t.Fatalf("main heard %+v", m)
	}
	la.ready(home)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("Connect answered %+v", got)
	}
	la.opened(t, home)
	return home, text
}

// requestOf is the request of the installation key the list keeps for home.
func (la *linkedApp) requestOf(t *testing.T, home string) string {
	t.Helper()
	list, err := la.Homes.Load()
	if err != nil {
		t.Fatal(err)
	}
	k, err := link.ParseInstallKey(list.Homes[home].InstallKey)
	if err != nil {
		t.Fatal(err)
	}
	return link.Request(link.InstallPublic(k))
}

// An app left open at a CYFR reached by its link, which that CYFR lets in
// no more, as after a restore, shows this computer's request on the
// device's lock page, the same one a reopened app shows, once the link is
// silent; let in again, the page asks for the passphrase.
func TestAnOpenAppShowsItsRequestOnceItsCYFRNoLongerLetsItIn(t *testing.T) {
	dir := t.TempDir()
	const phrase = "abandon ability able about above absent"
	la := newLinkedApp(t, dir)
	rec, err := holder.NewSoftware([]byte(phrase))
	if err != nil {
		t.Fatal(err)
	}
	rec.Identifier, rec.Directory = "per_"+strings.Repeat("e", 64), account.DefaultDirectory
	if err := rec.Save(la.Record); err != nil {
		t.Fatal(err)
	}
	home, _ := la.openLinked(t)
	request := la.requestOf(t, home)

	la.in.Store(false)
	la.stub.CloseClientConnections() // as the restore ends every one
	la.form("/unlock", url.Values{"secret": {phrase}})
	page := ""
	for deadline := time.Now().Add(10 * time.Second); !strings.Contains(page, request); time.Sleep(10 * time.Millisecond) { // sleep-ok: the page's next reading
		if page = la.get("/").Body.String(); time.Now().After(deadline) {
			t.Fatalf("the open app never showed its request:\n%s", page)
		}
	}
	la.in.Store(true)
	for deadline := time.Now().Add(10 * time.Second); !strings.Contains(page, `action="/unlock"`); time.Sleep(10 * time.Millisecond) { // sleep-ok: the page's next reading
		if page = la.get("/").Body.String(); time.Now().After(deadline) {
			t.Fatalf("let in again, the page does not ask for the passphrase:\n%s", page)
		}
	}
}

// On the passkey road the chooser's Try again at the CYFR open, reached by
// its link, asks that link first: not let in any more, it answers this
// computer's request and loads nothing, and once let in, the way on.
func TestTryAgainAtALinksCYFRAnswersTheRequestOnceItNoLongerLetsThisComputerIn(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	home, _ := la.openLinked(t)
	la.in.Store(false)
	for _, body := range []map[string]string{{"address": home}, {"address": home, "again": "true"}} {
		if got := la.post(t, "/bootstrap/connect", body); got.Join == nil || got.Join.Request != la.requestOf(t, home) || got.Home != home || got.Next != "" {
			t.Fatalf("Try again answered %+v", got)
		}
	}
	la.offline.Store(true)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": home}); got.Join == nil || !got.Join.Offline {
		t.Fatalf("with the relay out of reach Try again answered %+v", got)
	}
	la.offline.Store(false)
	la.in.Store(true)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": home, "again": "true"}); got.Next != "/" || got.Join != nil {
		t.Fatalf("let in, Try again answered %+v", got)
	}
}

// The setup link of the CYFR in this computer's own folder, or its address
// typed, pasted into Connect opens that folder's CYFR as Open CYFR does,
// with its setup token, and the list keeps it as that folder's: never as a
// CYFR elsewhere, which Open CYFR would then refuse.
func TestTheFoldersOwnLinkOrAddressOpensTheFoldersCYFR(t *testing.T) {
	text, l := linkVector(t, "setup")
	home := l.Public().Address(l.Port)
	for _, typed := range []string{text, home} {
		a := newApp(t, t.TempDir(), offline())
		a.Folder = localFolder
		a.Local = func(project string) (Local, error) {
			if project != localFolder {
				return Local{}, errors.New("no CYFR is set up in " + project)
			}
			return Local{Shell: shell.Config{Address: home, Client: offline(), Directory: account.DefaultDirectory,
				SetupToken: func(context.Context) (string, http.RoundTripper) { return "a-setup-token", nil }},
				Answers: func(context.Context) error { return nil }}, nil
		}
		done := a.connect(t, "/bootstrap/connect", map[string]string{"address": typed})
		if m := a.next(t); m.Type != TypeHome || m.Home != home || m.Setup != "a-setup-token" {
			t.Fatalf("%s: main heard %+v, not the folder's CYFR with its setup token", typed, m)
		}
		a.ready(home)
		if got := answered(t, done); got.Next != "/" || got.Home != home {
			t.Fatalf("%s: Connect answered %+v", typed, got)
		}
		a.opened(t, home)
		if at, c := a.last(t); at != home || c.Project != localFolder || c.Link != "" {
			t.Fatalf("%s: the list keeps %s as %+v, not as the folder's", typed, at, c)
		}
	}
}
