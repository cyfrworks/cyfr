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
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
	"golang.org/x/net/proxy"

	"github.com/cyfr/codex/internal/account"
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
	return linkedOn(t, newApp(t, dir, nil))
}

// linkedOn is a, an app or a box's screen, as a linkedApp.
func linkedOn(t *testing.T, a *app) *linkedApp {
	t.Helper()
	la := &linkedApp{app: a}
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
	la.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		la.mu.Lock()
		la.own = append(la.own, r.URL.String())
		la.mu.Unlock()
		return nil, fmt.Errorf("offline")
	})}
	shellOf := la.Shell
	la.Shell = func(c *shell.Config) {
		shellOf(c)
		if c.SignIn != nil {
			return
		}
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

// paste is the chooser's Connect of the link text.
func paste(text string) map[string]string { return map[string]string{"address": text} }

// A link's Connect, the person's own press, joins its CYFR at once, asking
// nothing more: the chooser is told the account it joins as from its first
// read, which keeps nothing of a link, opens no tunnel and asks no CYFR
// anything; a yes to a question is no field the chooser may send. One that
// admitted this computer before opens the same way, and so does a box's
// screen, which has no account.
func TestALinksConnectJoinsAtOnce(t *testing.T) {
	text, l := linkVector(t, "invite")
	home := l.Public().Address(l.Port)
	la := newLinkedApp(t, t.TempDir())
	la.in.Store(true)
	if got := la.post(t, "/bootstrap/state", map[string]string{}); got.Account != "@ada" {
		t.Fatalf("the chooser's first read answered %+v", got)
	}
	if w := la.request(t.Context(), "/bootstrap/connect", map[string]string{"address": text, "join": "true"}, nil); w.Code != http.StatusBadRequest {
		t.Fatalf("a request naming a yes answered %d", w.Code)
	}
	if list, _ := la.homes().Load(); len(list.Homes) != 0 || len(la.tunnels) != 0 || len(la.hosts) != 0 {
		t.Fatalf("before its Connect the list keeps %+v, with %d tunnels, and the CYFR was asked for %v", list, len(la.tunnels), la.hosts)
	}
	la.quiet(t)
	opens := func(la *linkedApp, body map[string]string) {
		t.Helper()
		done := la.connect(t, "/bootstrap/connect", body)
		if m := la.next(t); m.Type != TypeHome || m.Home != home {
			t.Fatalf("main heard %+v", m)
		}
		la.ready(home)
		if got := answered(t, done); got.Next != "/" {
			t.Fatalf("Connect answered %+v", got)
		}
		la.opened(t, home)
	}
	opens(la, paste(text))

	// Left, that CYFR having admitted this computer.
	la.Leave(1)
	la.next(t)
	la.next(t)
	if err := la.homes().Update(func(list *shell.HomeList) bool {
		rec := list.Homes[home]
		rec.ClientID, rec.Certificate = "pcl_1", json.RawMessage(`{"a":1}`)
		list.Homes[home] = rec
		return true
	}); err != nil {
		t.Fatal(err)
	}
	opens(la, map[string]string{"address": text})

	box := linkedOn(t, newOnBox(t).app)
	box.in.Store(true)
	opens(box, map[string]string{"address": text})
}

// A link pasted into the chooser makes this computer's installation key
// for that CYFR, kept with the link alone in its entry at the private
// address, and shows the request that key names, its code and check and
// its QR code, at once, asking nothing, as no one can have let that key in
// yet; pasted again, after a Cancel too, it asks first and shows the same
// request, and the chooser's ask asks through the same tunnel. Once let in, the
// CYFR's sign-in page is read through the tunnel at its private address,
// the CYFR is proposed at that address with the engine's route, a proxy
// that reaches it through the tunnel, and opened. Nothing for the CYFR
// reaches any other address, and the app's own client is not used for it;
// the device's shell there reaches its account service as the app's own
// client does, and never through the tunnel. Leaving it ends the tunnel
// and the route.
func TestALinkJoinsOnceLetInAndReachesItsPrivateAddressAlone(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)

	first := la.post(t, "/bootstrap/connect", paste(" "+text+" "))
	if first.Join == nil || first.Join.Before || first.Home != home || first.Next != "" || first.Error != "" {
		t.Fatalf("an installation not let in answered %+v", first)
	}
	if len(la.tunnels) != 1 || la.tunnels[0].asks != 0 {
		t.Fatalf("the request was shown after asking: %d tunnels, %d asks", len(la.tunnels), la.tunnels[0].asks)
	}
	list, err := la.homes().Load()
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
	again := la.post(t, "/bootstrap/connect", paste(text))
	if again.Join == nil || again.Join.Request != first.Join.Request || len(la.tunnels) != 1 || la.tunnels[0].asks != 1 {
		t.Fatalf("pasted again: %+v, %d tunnels, %d asks", again, len(la.tunnels), la.tunnels[0].asks)
	}
	if asked := la.post(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"}); asked.Join == nil ||
		asked.Join.Request != first.Join.Request || len(la.tunnels) != 1 || la.tunnels[0].asks != 2 {
		t.Fatalf("asked again: %+v, %d tunnels", asked, len(la.tunnels))
	}
	la.post(t, "/bootstrap/cancel", map[string]string{"cyfr": home})
	if after := la.post(t, "/bootstrap/connect", paste(text)); after.Join == nil ||
		after.Join.Request != first.Join.Request || len(la.tunnels) != 2 || la.tunnels[1].asks != 1 {
		t.Fatalf("pasted after a Cancel: %+v, %d tunnels", after, len(la.tunnels))
	}
	la.quiet(t)
	if len(la.hosts) != 0 {
		t.Fatalf("the CYFR was reached before it let this computer in: %v", la.hosts)
	}

	la.in.Store(true)
	done := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
	m := la.next(t)
	if m.Type != TypeHome || m.Home != home ||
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
	if a := la.post(t, "/bootstrap/connect", paste(text)); a.Join == nil {
		t.Fatalf("the link answered %+v", a)
	}
	w := <-read
	var got railList
	if w.Body.Len() == 0 || json.Unmarshal(w.Body.Bytes(), &got) != nil {
		t.Fatalf("the rail did not hear the link's CYFR listed: %d %q", w.Code, w.Body)
	}
	if want := []RailCYFR{{Home: l.Public().Address(l.Port), Name: "CYFR"}}; len(got.CYFRs) != 1 || got.CYFRs[0] != want[0] {
		t.Fatalf("the rail shows %+v", got.CYFRs)
	}
}

// A link of a higher version says to update the app, and one that is not
// a whole link says to copy it again, whole, quoting nothing of it and
// naming no reason of the parser's: neither keeps anything or opens a
// tunnel.
func TestALinkTheAppCannotReadSaysWhyAndKeepsNothing(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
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
	if list, _ := la.homes().Load(); len(list.Homes) != 0 || len(la.tunnels) != 0 {
		t.Fatalf("a refused link kept %+v and opened %d tunnels", list, len(la.tunnels))
	}
}

// A setup link's token and an invitation link's code each go to the
// device's first hello alone, at its first Connect, which asks first: a CYFR
// with no person lets every installation in, and an invitation lets in the
// one it was made for. Main is told of neither. The list keeps the setup
// link's token never, and the invitation's link whole until the device's
// first hello spends its code (shell.Homes.Join), in the list's own file,
// private to its owner; once handed on neither is held with the tunnel or
// the CYFR committed.
func TestALinksRoleGoesToTheFirstHelloAlone(t *testing.T) {
	for _, role := range []string{"setup", "invite"} {
		t.Run(role, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			la.in.Store(true)
			text, l := linkVector(t, role)
			hello, invitation := la.broughtBy()
			done := la.connect(t, "/bootstrap/connect", paste(text))
			m := la.next(t)
			want := Message{Type: TypeHome, Home: l.Public().Address(l.Port), Attempt: 1, Proxy: m.Proxy}
			if !reflect.DeepEqual(m, want) || (role == "setup") != (*hello == l.Secret) || role == "invite" && *hello != "" ||
				(role == "invite") != (*invitation == l.Secret) || role == "setup" && *invitation != "" {
				t.Fatalf("main heard %+v, the first hello brings the token %q and the code %q", m, *hello, *invitation)
			}
			la.ready(want.Home)
			if got := answered(t, done); got.Next != "/" {
				t.Fatalf("Connect answered %+v", got)
			}
			la.app.mu.Lock()
			linked, committed := la.linked, la.committed
			la.app.mu.Unlock()
			if linked == nil || linked.held() != "" || !reflect.DeepEqual(committed, want) {
				t.Fatalf("the CYFR open still holds the link's secret: %+v", committed)
			}
			file := string(la.homes())
			raw, _ := os.ReadFile(file)
			if strings.Contains(string(raw), l.Secret) != (role == "invite") {
				t.Fatalf("the list keeps the link's secret %v: %s", role == "invite", raw)
			}
			if info, err := os.Stat(file); err != nil || info.Mode().Perm() != 0o600 {
				t.Fatalf("the list's file is %v, %v", info.Mode(), err)
			}
			list, _ := la.homes().Load()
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
// shell, whose first hello brings it, and never to main; a row whose CYFR
// does not let this computer in asks first, as the invitation's paste did,
// and shows the request, as every press that brought no invitation does:
// the code kept decides nothing of the page.
func TestAnInvitationsCodeKeptOverAQuitGoesToTheFirstHelloAlone(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	text, l := linkVector(t, "invite")
	home := l.Public().Address(l.Port)
	if first := la.post(t, "/bootstrap/connect", paste(text)); first.Error != InvitationRefused || la.tunnels[0].asks != 1 {
		t.Fatalf("an invitation not let in yet answered %+v, asking %d times", first, la.tunnels[0].asks)
	}

	// A new run: the CYFR has not let this computer in yet.
	waiting := newLinkedApp(t, dir)
	if got := waiting.post(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"}); got.Error != "" || got.Join == nil ||
		waiting.tunnels[0].asks != 1 {
		t.Fatalf("the row answered %+v, asking %d times", got, waiting.tunnels[0].asks)
	}

	// Another run, once it has.
	again := newLinkedApp(t, dir)
	again.in.Store(true)
	_, invitation := again.broughtBy()
	done := again.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	m := again.next(t)
	if !reflect.DeepEqual(m, Message{Type: TypeHome, Home: home, Attempt: 1, Proxy: m.Proxy}) || *invitation != l.Secret {
		t.Fatalf("main heard %+v, and the first hello brings %q", m, *invitation)
	}
	again.ready(home)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("the row answered %+v", got)
	}
	if list, err := again.homes().Load(); err != nil || list.Homes[home].Link != text {
		t.Fatalf("the list keeps %+v", list.Homes[home])
	}
}

// A CYFR this computer reaches by its link, pressed on the rail by its
// private address, connects through the link and the installation key
// its entry keeps, which that CYFR may have let in meanwhile, so it is asked
// first: the same request is shown until it lets this computer in.
func TestARowReachedByItsLinkAsksWithTheKeyItKeeps(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	first := la.post(t, "/bootstrap/connect", paste(text))
	if first.Join == nil {
		t.Fatalf("answered %+v", first)
	}
	// A new run of the app: a service of its own over the same list.
	again := newLinkedApp(t, dir)
	got := again.post(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	if got.Join == nil || got.Join.Request != first.Join.Request || len(again.keys) != 1 || again.keys[0] != la.keys[0] ||
		again.tunnels[0].asks != 1 {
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
// given for at once: the person's Cancel of the request, Forget of that CYFR,
// a lock and a sign-out. The link's secret goes with it, nothing of that link
// is held after it, and the chooser's next ask opens no tunnel and asks
// nothing.
func TestEveryWayAwayFromALinksRequestClosesItsTunnel(t *testing.T) {
	for name, away := range map[string]func(la *linkedApp, home string){
		"Cancel": func(la *linkedApp, home string) {
			if got := la.post(t, "/bootstrap/cancel", map[string]string{"cyfr": home}); got.Error != "" {
				t.Fatalf("Cancel answered %+v", got)
			}
		},
		"Forget":     func(la *linkedApp, home string) { la.Forget(home) },
		"a lock":     func(la *linkedApp, _ string) { la.locks(t) },
		"a sign-out": func(la *linkedApp, _ string) { la.SignOut(); la.next(t) },
	} {
		t.Run(name, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			text, l := linkVector(t, "setup")
			home := l.Public().Address(l.Port)
			if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil {
				t.Fatalf("a link given first answered %+v", got)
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
			joining := la.joining
			la.mu.Unlock()
			if joining != nil || held.held() != "" {
				t.Fatalf("still held: joining %v, secret %q", joining, held.held())
			}
			if la.account() == nil { // signed in again, by the key kept here
				la.signedInAgain(t)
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
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil {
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
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil {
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
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil || la.tunnels[0].asks != 1 {
		t.Fatalf("answered %+v after %d asks", got, la.tunnels[0].asks)
	}
}

// An invitation's link whose CYFR does not let this computer in says why
// that may be, never its request: a CYFR lets in any computer while an
// invitation is open, so it is starting again or too many are joining at
// once, which a minute mends and which is said first, or this one was used,
// cancelled or expired. A plain link's refusal still shows the request.
func TestAnInvitationsLinkNotLetInSaysWhyAndShowsNoRequest(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, _ := linkVector(t, "invite")
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join != nil || got.Error != InvitationRefused || la.tunnels[0].asks != 1 {
		t.Fatalf("answered %+v after %d asks", got, la.tunnels[0].asks)
	}
	wait, spent := strings.Index(InvitationRefused, "try again in a minute"), strings.Index(InvitationRefused, "been used")
	if wait < 0 || spent < wait {
		t.Fatalf("the sentence blames the invitation before it says to try again: %s", InvitationRefused)
	}
	text, _ = linkVector(t, "")
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil || got.Error != "" {
		t.Fatalf("a plain link answered %+v", got)
	}
}

// An ask whose relay this computer cannot reach shows the request all the
// same, saying so; reached again, the screen says nothing of it.
func TestAnAskWhoseRelayIsOutOfReachShowsTheRequestSayingSo(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, _ := linkVector(t, "")
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil || got.Join.Offline {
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

// While this computer's request shows, a CYFR that lets it in and does not
// answer yet, at its sign-in page, as it opens or of its account, ends no
// wait: the same request stays shown, and the next ask goes through a tunnel
// of its own, the one before closed, until that CYFR opens. A refusal ends the
// wait.
func TestAWaitToBeLetInLastsUntilTheCYFROpensOrRefuses(t *testing.T) {
	// How the CYFR answers: at its sign-in page, then as it opens.
	var page, opening error
	for name, yet := range map[string]func(){
		"its sign-in page":   func() { page = account.ErrUnreachable },
		"its opening":        func() { opening = shell.ErrUnavailable },
		"its account's keys": func() { opening = account.ErrUnreachable },
	} {
		for end, want := range map[string]error{"opens": nil, "refuses": shell.ErrRevoked} {
			t.Run(name+", then "+end, func(t *testing.T) {
				la := newLinkedApp(t, t.TempDir())
				openAt = func(*shell.Shell, context.Context) (string, error) { return ticketed, opening }
				la.Discover = func(ctx context.Context, c *http.Client, home string) (account.Discovered, error) {
					if page != nil {
						return account.Discovered{}, page
					}
					return account.Discover(ctx, c, home)
				}
				text, l := linkVector(t, "")
				home := l.Public().Address(l.Port)
				ask := func() answer {
					t.Helper()
					done := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
					if page == nil {
						if m := la.next(t); m.Type != TypeHome {
							t.Fatalf("main heard %+v", m)
						}
						la.ready(home)
					}
					return answered(t, done)
				}
				first := la.post(t, "/bootstrap/connect", paste(text))
				la.in.Store(true)
				page, opening = nil, nil
				yet()
				for range 2 {
					n := len(la.tunnels)
					if got := ask(); got.Join == nil || got.Join.Request != first.Join.Request || got.Error != "" || got.Home != home {
						t.Fatalf("not answering yet, the ask was answered %+v", got)
					}
					if len(la.tunnels) != n+1 || !la.tunnels[n-1].isClosed() || la.tunnels[n].isClosed() {
						t.Fatalf("the next ask has no tunnel of its own, of %d", len(la.tunnels))
					}
				}
				page, opening = nil, want
				got := ask()
				if want == nil && got.Next != "/" || want != nil && (got.Join != nil || got.Error != shell.Sentence(want)) {
					t.Fatalf("at the end the ask was answered %+v", got)
				}
			})
		}
	}
}

// The chooser bounds its own request: a CYFR still opening as that bound ends
// has answered nothing, so the same request stays shown.
func TestAWaitOutlastsTheChoosersOwnDeadline(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	first := la.post(t, "/bootstrap/connect", paste(text))
	if first.Join == nil {
		t.Fatal("no request")
	}
	la.in.Store(true)
	originalBound := chooserBound
	t.Cleanup(func() { chooserBound = originalBound })
	chooserBound = time.Second
	openAt = func(_ *shell.Shell, ctx context.Context) (string, error) {
		<-ctx.Done()
		return "", ctx.Err()
	}
	poll := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
	if m := la.next(t); m.Type != TypeHome {
		t.Fatalf("no home proposal: %s", m.Type)
	}
	la.ready(home)
	got := answered(t, poll)
	if got.Join == nil || got.Join.Request != first.Join.Request {
		t.Errorf("wait ended on an unanswered session.unlock: %q, retry=%v", got.Error, got.Retry)
	}
}

// A wait goes on through a tunnel made anew: whatever ends the join while that
// one is made, the person's Cancel, a departure, a lock, a sign-out or the
// chooser shown anew, ends it too, and the ask answers no wait.
func TestAJoinEndedWhileItsTunnelIsMadeLeavesNone(t *testing.T) {
	for _, end := range []string{"cancel", "leave", "lock", "signout", "state"} {
		t.Run(end, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			text, l := linkVector(t, "")
			home := l.Public().Address(l.Port)
			if a := la.post(t, "/bootstrap/connect", paste(text)); a.Join == nil {
				t.Fatal("no request")
			}
			la.in.Store(true)
			la.Discover = func(context.Context, *http.Client, string) (account.Discovered, error) {
				return account.Discovered{}, account.ErrUnreachable
			}
			original := la.Tunnel
			started, resume := make(chan struct{}), make(chan struct{})
			la.Tunnel = func(l link.Link, key string) (Tunnel, error) {
				close(started)
				<-resume
				return original(l, key)
			}
			poll := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
			select {
			case <-started:
			case a := <-poll:
				t.Fatalf("ended without replacement: %s", a.Error)
			case <-time.After(5 * time.Second):
				close(resume)
				t.Fatal("did not start replacement")
			}
			switch end {
			case "cancel":
				la.post(t, "/bootstrap/cancel", map[string]string{"cyfr": home})
			case "leave":
				la.Leave(1)
			case "lock":
				la.Lock("Locked.")
			case "signout":
				la.SignOut()
			case "state":
				la.post(t, "/bootstrap/state", nil)
			}
			close(resume)
			answer := answered(t, poll)
			closedWithin(t, la.tunnels[1])
			if la.joiningAt(home) != nil || answer.Join != nil {
				t.Errorf("after %s: joining=%v, answered waiting=%v", end, la.joiningAt(home) != nil, answer.Join != nil)
			}
		})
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
	got := la.post(t, "/bootstrap/connect", paste(text))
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
// its tunnel and the route served for its proposal close with that error.
func TestALinksCommitEndingInAnErrorClosesItsTunnel(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil {
		t.Fatalf("a link given first answered %+v", got)
	}
	la.in.Store(true)
	readOnly(t, filepath.Dir(string(la.homes())))
	done := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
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
		if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil {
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
		if got := la.post(t, "/bootstrap/connect", paste(moved.String())); got.Join == nil || len(la.tunnels) != 2 {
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
	la := newLinkedApp(t, t.TempDir())
	text, _ := linkVector(t, "")
	if got := la.post(t, "/bootstrap/connect", paste(text)); got.Join == nil {
		t.Fatalf("a link given first answered %+v", got)
	}
	if err := os.WriteFile(string(la.homes()), []byte("not a list"), 0o600); err != nil {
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

// openLinked opens the CYFR the link vectors' link reaches, once let in,
// and answers its address and that link.
func (la *linkedApp) openLinked(t *testing.T) (home, text string) {
	t.Helper()
	la.in.Store(true)
	text, l := linkVector(t, "")
	home = l.Public().Address(l.Port)
	la.post(t, "/bootstrap/connect", paste(text))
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

// The tunnel of the CYFR open through its link ends as the app lets go of that
// CYFR, however it does: left, locked, signed out, its connection lost or the
// app ended.
func TestTheTunnelOfALinksCYFREndsAsTheAppLetsGoOfIt(t *testing.T) {
	for name, letGo := range map[string]func(la *linkedApp, open *shell.Config){
		"left":       func(la *linkedApp, _ *shell.Config) { la.Leave(1) },
		"locked":     func(la *linkedApp, _ *shell.Config) { la.Lock("Locked."); la.retiring.Wait() },
		"signed out": func(la *linkedApp, _ *shell.Config) { la.SignOut(); la.retiring.Wait() },
		// As the shell does at its channel's end: its lock, then that its
		// channel has been closed.
		"lost":  func(la *linkedApp, open *shell.Config) { la.sh.Lock("CYFR stopped answering."); open.Lost() },
		"ended": func(la *linkedApp, _ *shell.Config) { la.End() },
	} {
		t.Run(name, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			var open *shell.Config
			adapt := la.Shell
			la.Shell = func(c *shell.Config) {
				adapt(c)
				if c.SignIn == nil {
					open = c
				}
			}
			la.openLinked(t)
			if la.tunnels[0].isClosed() {
				t.Fatal("the tunnel of the CYFR open is closed")
			}
			letGo(la, open)
			if !la.tunnels[0].isClosed() {
				t.Fatal("the tunnel of the CYFR let go of is open")
			}
		})
	}
}

// requestOf is the request of the installation key the list keeps for home.
func (la *linkedApp) requestOf(t *testing.T, home string) string {
	t.Helper()
	list, err := la.homes().Load()
	if err != nil {
		t.Fatal(err)
	}
	k, err := link.ParseInstallKey(list.Homes[home].InstallKey)
	if err != nil {
		t.Fatal(err)
	}
	return link.Request(link.InstallPublic(k))
}

// A CYFR reached by its link that ends this computer's connection and lets it
// in no more, as after a restore, is let go of, and the chooser's own press of
// it asks that link first: not let in any more, it answers this computer's
// request, the same one, and opens nothing, and once let in, opens it.
func TestALinksCYFRLostAnswersTheRequestOnceItNoLongerLetsThisComputerIn(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	home, _ := la.openLinked(t)
	// The client its hello names, which the stand-in for opening gives none of.
	if err := la.homes().Update(func(l *shell.HomeList) bool {
		rec := l.Homes[home]
		rec.ClientID = "pcl_1"
		l.Homes[home] = rec
		return true
	}); err != nil {
		t.Fatal(err)
	}
	request := la.requestOf(t, home)
	la.in.Store(false)
	la.sh.Lock("CYFR stopped answering.") // as the shell locks at its channel's end
	if m := la.next(t); !reflect.DeepEqual(m, Message{Type: TypeLocked}) {
		t.Fatalf("a lost connection said %+v", m)
	}
	if got := la.post(t, "/bootstrap/state", map[string]string{}); got.Resume != home {
		t.Fatalf("the chooser shows %+v", got)
	}
	for _, body := range []map[string]string{{"address": home, "kept": "true"}, {"address": home, "kept": "true", "again": "true"}} {
		if got := la.post(t, "/bootstrap/connect", body); got.Join == nil || got.Join.Request != request || !got.Join.Before || got.Home != home || got.Next != "" {
			t.Fatalf("its press answered %+v", got)
		}
	}
	la.offline.Store(true)
	if got := la.post(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"}); got.Join == nil || !got.Join.Offline {
		t.Fatalf("with the relay out of reach its press answered %+v", got)
	}
	la.quiet(t)
	la.offline.Store(false)
	la.in.Store(true)
	done := la.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true", "again": "true"})
	if m := la.next(t); m.Type != TypeHome || m.Home != home {
		t.Fatalf("main heard %+v", m)
	}
	la.ready(home)
	if got := answered(t, done); got.Next != "/" || got.Join != nil {
		t.Fatalf("let in, its press answered %+v", got)
	}
	la.opened(t, home)
}

// The setup link of the CYFR in this computer's own folder, or its address
// typed, pasted into Connect opens that folder's CYFR as Open CYFR does,
// its first hello bringing its setup token, and the list keeps it as that folder's: never as a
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
		token, _ := a.broughtBy()
		done := a.connect(t, "/bootstrap/connect", paste(typed))
		if m := a.next(t); m.Type != TypeHome || m.Home != home || *token != "a-setup-token" {
			t.Fatalf("%s: main heard %+v, its first hello bringing %q, not the folder's CYFR with its setup token", typed, m, *token)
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

// A press on the rail while a CYFR connects is carried out: the Connect its
// page's end cut short is waited for to its end, and the next one, the
// press's, goes on then, never told the app is connecting already. A
// Connect still wanted keeps the next one out.
func TestAConnectCutShortIsWaitedForAndThePressAfterItGoesOn(t *testing.T) {
	const alpha, beta = "https://alpha.example", "https://beta.example"
	a := newApp(t, t.TempDir(), offline())
	discovering, unwind := make(chan string, 4), make(chan struct{})
	discover := a.Discover
	a.Discover = func(ctx context.Context, c *http.Client, home string) (account.Discovered, error) {
		discovering <- home
		if home == alpha {
			select {
			case <-ctx.Done():
				<-unwind
				return account.Discovered{}, ctx.Err()
			case <-unwind:
				return account.Discovered{}, account.ErrUnreachable
			}
		}
		return discover(ctx, c, home)
	}
	still := a.connect(t, "/bootstrap/connect", map[string]string{"address": alpha})
	if home := <-discovering; home != alpha {
		t.Fatalf("discovered %s", home)
	}
	if got := a.post(t, "/bootstrap/connect", map[string]string{"address": beta}); got.Error != busySentence {
		t.Fatalf("a Connect while one still wanted runs answered %+v", got)
	}
	close(unwind)
	answered(t, still)
	unwind = make(chan struct{})

	cut, cancel := context.WithCancel(context.Background())
	first := make(chan *httptest.ResponseRecorder, 1)
	go func() { first <- a.request(cut, "/bootstrap/connect", map[string]string{"address": alpha}, nil) }()
	if home := <-discovering; home != alpha {
		t.Fatalf("discovered %s", home)
	}
	// The rail's press: the chooser that asked is gone, and the next asks.
	cancel()
	next := a.connect(t, "/bootstrap/connect", map[string]string{"address": beta})
	select {
	case got := <-next:
		t.Fatalf("the press's Connect answered %+v before the one it cut short ended", got)
	case <-time.After(200 * time.Millisecond):
	}
	close(unwind)
	<-first
	if home := <-discovering; home != beta {
		t.Fatalf("the press's Connect discovered %s", home)
	}
	if m := a.next(t); m.Type != TypeHome || m.Home != beta {
		t.Fatalf("main heard %+v", m)
	}
	a.ready(beta)
	if got := answered(t, next); got.Error == busySentence || got.Next != "/" {
		t.Fatalf("the press's Connect answered %+v", got)
	}
}
