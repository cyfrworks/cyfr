// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/account/accounttest"
	"github.com/cyfr/codex/internal/shell"
)

// readRail is the rail's read of the list, seen the change it last
// showed, as its page sends it with token.
func (a *app) readRail(ctx context.Context, token string, seen uint64) *httptest.ResponseRecorder {
	raw, _ := json.Marshal(map[string]any{"token": token, "seen": seen})
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, "http://"+shell.Listen+"/rail/list", strings.NewReader(string(raw)))
	r.Host = shell.Listen
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	return w
}

func (a *app) rail(t *testing.T, seen uint64) railList {
	t.Helper()
	w := a.readRail(context.Background(), a.ReadToken, seen)
	var got railList
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil {
		t.Fatalf("the rail's read answered %d %s", w.Code, w.Body)
	}
	return got
}

// The rail's credential reads the list and nothing else: every request of
// the chooser's refuses it, however well formed, changing nothing and
// telling main nothing; and neither the rail's page, its address nor its
// read carries the run token.
func TestTheRailsReadTokenChangesNothing(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), "https://work.example.com", shell.ClientRecord{})
	before := a.record(t)
	for path := range chooserRoutes {
		body := map[string]string{"token": a.ReadToken, "address": "https://other.example.com", "epoch": "0", "run": "0"}
		if w := a.request(context.Background(), path, body, nil); w.Code != http.StatusForbidden {
			t.Errorf("%s with the rail's token answered %d %s", path, w.Code, w.Body)
		}
	}
	if got := a.record(t); got != before {
		t.Fatalf("the list became %s", got)
	}
	a.quiet(t)
	page := a.get("/rail/")
	if page.Code != http.StatusOK || strings.Contains(page.Body.String(), a.Token) {
		t.Fatalf("the rail's page answered %d, or carries the run token", page.Code)
	}
	if strings.Contains(a.RailURL(), a.Token) || !strings.HasSuffix(a.RailURL(), "#read="+a.ReadToken) {
		t.Fatalf("the rail's address is %s", a.RailURL())
	}
	if w := a.readRail(context.Background(), a.ReadToken, 0); w.Code != http.StatusOK || strings.Contains(w.Body.String(), a.Token) {
		t.Fatalf("the rail's read answered %d %s", w.Code, w.Body)
	}
	if w := a.readRail(context.Background(), a.Token, 0); w.Code != http.StatusForbidden {
		t.Fatalf("the rail's read took the run token: %d", w.Code)
	}
	if w := a.readRail(context.Background(), "", 0); w.Code != http.StatusForbidden {
		t.Fatalf("the rail's read took no token: %d", w.Code)
	}
}

// The rail's page as it is served, before any script of it runs, one for
// the app and for a box's screen, offers no Set up, and Update as a row of
// the list only once a box's list says it is unlocked (rail.js): in the app
// Update is the foot's and the person's menu's, the foot holding it from the
// first paint, with nobody signed in too.
func TestTheRailsPageOffersNoSetUpAndUpdateAtItsFoot(t *testing.T) {
	for name, page := range map[string]string{"the app": newApp(t, t.TempDir(), offline()).get("/rail/").Body.String(),
		"a box": newOnBox(t).get("/rail/").Body.String()} {
		if strings.Contains(page, `id="setup"`) || !strings.Contains(page, `<li hidden><a class="way" id="update"`) ||
			!strings.Contains(page, `<a href="/rail/update" id="updates">Update CYFR</a>`) {
			t.Errorf("%s's rail as served:\n%s", name, page)
		}
	}
}

// The rail's read answers the list at once when it has not seen this
// change, and otherwise waits for the next one.
func TestTheRailWaitsForTheListsNextChange(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), "https://work.example.com", shell.ClientRecord{})
	first := a.rail(t, 0)
	if want := []RailCYFR{{Home: "https://work.example.com", Name: "CYFR"}}; !reflect.DeepEqual(first.CYFRs, want) {
		t.Fatalf("the rail shows %+v", first.CYFRs)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	if w := a.readRail(ctx, a.ReadToken, first.Seq); w.Body.Len() != 0 {
		t.Fatalf("a read of the change seen answered at once: %s", w.Body)
	}
	got := make(chan railList, 1)
	go func() { got <- a.rail(t, first.Seq) }()
	a.Forget("https://work.example.com")
	select {
	case l := <-got:
		if len(l.CYFRs) != 0 || l.Seq == first.Seq {
			t.Fatalf("the rail shows %+v at %d", l.CYFRs, l.Seq)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the rail did not hear the list change")
	}
}

// held is the entry the list f holds at home, if any.
func held(t *testing.T, f shell.Homes, home string) (shell.ClientRecord, bool) {
	t.Helper()
	l, err := f.Load()
	if err != nil {
		t.Fatal(err)
	}
	rec, ok := l.Homes[home]
	return rec, ok
}

// Forget removes a CYFR at once, as the one selected last too, and nothing of
// it is kept here. A row the rail showed before it, pressed after, adds
// nothing: a press of a CYFR this computer keeps is answered with a
// sentence, asks the CYFR nothing and lists it no more; Connect is the one
// way to add it again.
func TestAPressOfARowForgottenMeanwhileAddsNothing(t *testing.T) {
	const home = "https://work.example.com"
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), home, shell.ClientRecord{ClientID: "pcl_1", Certificate: json.RawMessage(`{"a":1}`)})
	a.Forget(home)
	a.quiet(t)
	if last, _ := a.last(t); last != "" || strings.Contains(a.record(t), "pcl_1") || len(a.rail(t, 0).CYFRs) != 0 {
		t.Fatalf("forgotten, %q is selected last and the list is %s", last, a.record(t))
	}
	asked := a.discovered.Load()
	got := a.post(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	if !strings.Contains(got.Error, "no longer keeps "+home) {
		t.Fatalf("the press answered %+v", got)
	}
	a.quiet(t)
	if _, ok := held(t, a.homes(), home); ok || a.discovered.Load() != asked {
		t.Fatalf("the press added the CYFR (%v) or asked it (%d)", ok, a.discovered.Load()-asked)
	}
	again := a.connect(t, "/bootstrap/connect", map[string]string{"address": home})
	a.next(t)
	a.ready(home)
	if got := answered(t, again); got.Next != "/" {
		t.Fatalf("Connect to the CYFR forgotten answered %+v", got)
	}
	if rec, ok := held(t, a.homes(), home); !ok || rec.ClientID != "" {
		t.Fatalf("connected to again, its entry is %+v %v", rec, ok)
	}
}

// The open CYFR is not forgotten: main leaves it first.
func TestTheOpenCYFRIsNotForgotten(t *testing.T) {
	const home = "https://work.example.com"
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), home, shell.ClientRecord{})
	a.mu.Lock()
	a.pages, a.committed = &shell.Server{}, Message{Type: TypeHome, Home: home}
	a.mu.Unlock()
	before := a.record(t)
	a.Forget(home)
	a.quiet(t)
	if a.record(t) != before {
		t.Fatal("the open CYFR was forgotten")
	}
}

// What the person calls a CYFR, as main's name says it, is kept in that
// CYFR's entry of the list; a CYFR the list does not hold is given no entry.
func TestTheNameMainGivesIsKeptInTheCYFRsEntry(t *testing.T) {
	const home, other = "https://work.example.com", "https://other.example.com"
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), home, shell.ClientRecord{})
	in, out := io.Pipe()
	ran := make(chan error, 1)
	go func() { ran <- a.Run(in) }()
	for _, h := range []string{home, other} {
		fmt.Fprintf(out, `{"version":%d,"type":"name","home":%q,"name":"Ada's work"}`+"\n", Version, h)
	}
	fmt.Fprintf(out, `{"version":%d,"type":"shutdown"}`+"\n", Version)
	select {
	case err := <-ran:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("cyfr did not end")
	}
	if rec, ok := held(t, a.homes(), home); !ok || rec.Name != "Ada's work" {
		t.Fatalf("the CYFR's entry is %+v %v", rec, ok)
	}
	if rec, ok := held(t, a.homes(), other); ok {
		t.Fatalf("a name added an entry: %+v", rec)
	}
}

// The rail's list carries the person signed in and, beside each CYFR's
// address, what this computer calls it (shell.ClientRecord.Name), in those
// names' order: the
// person's own name, the one it was given as it was added, or a folder's
// CYFR its folder's name where the person gave it none.
func TestTheRailsListCarriesWhatEachCYFRIsCalled(t *testing.T) {
	const second = "http://h-xeypbemm44chehc5.localhost:4100"
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), "https://work.example.com", shell.ClientRecord{Name: "Work"})
	seed(t, a.homes(), "https://other.example.com", shell.ClientRecord{})
	seed(t, a.homes(), localAddress, shell.ClientRecord{Project: localFolder})
	seed(t, a.homes(), second, shell.ClientRecord{Project: "/home/ada/lab", Name: "The lab"})
	w := a.readRail(context.Background(), a.ReadToken, 0)
	var got struct {
		Account string           `json:"account"`
		CYFRs   []map[string]any `json:"cyfrs"`
	}
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil {
		t.Fatalf("the rail's read answered %d %s", w.Code, w.Body)
	}
	want := []map[string]any{
		{"cyfr": localAddress, "name": "cyfr"},
		{"cyfr": "https://other.example.com", "name": "CYFR"},
		{"cyfr": second, "name": "The lab"},
		{"cyfr": "https://work.example.com", "name": "Work"},
	}
	if got.Account != "@ada" || !reflect.DeepEqual(got.CYFRs, want) {
		t.Fatalf("the rail shows %s and %v", got.Account, got.CYFRs)
	}
}

// A press of a row reads its CYFR's sign-in page, then waits for main to get
// ready; the rail is free meanwhile, so the person can Forget that row before
// it opens. The press opens the row it began from, and finds none: it adds
// nothing, and main is told nothing opened.
func TestAPressOfARowForgottenWhileItOpensAddsNothing(t *testing.T) {
	const home = "https://work.example.com"
	for _, at := range []string{"its sign-in page read", "main getting ready"} {
		t.Run(at, func(t *testing.T) {
			a := newApp(t, t.TempDir(), offline())
			seed(t, a.homes(), home, shell.ClientRecord{})
			discover := a.Discover
			a.Discover = func(ctx context.Context, c *http.Client, home string) (account.Discovered, error) {
				if at == "its sign-in page read" {
					a.Forget(home)
				}
				return discover(ctx, c, home)
			}
			press := a.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
			if at == "main getting ready" {
				if m := a.next(t); m.Type != TypeHome || m.Home != home {
					t.Fatalf("main heard %+v", m)
				}
				a.Forget(home)
				a.ready(home)
			}
			if got := answered(t, press); got.Next != "" || got.Error == "" {
				t.Fatalf("the press answered %+v", got)
			}
			if _, ok := held(t, a.homes(), home); ok || a.isOpen() {
				t.Fatalf("the press added the forgotten CYFR again (%v) or opened it (%v)", ok, a.isOpen())
			}
			a.quiet(t)
		})
	}
}

// A press of a folder's row whose Forget ends while the folder is asked
// whether its CYFR answers adds the folder's CYFR again on no road.
func TestAFolderPressForgottenDuringItsCheckAddsNothing(t *testing.T) {
	const home = "http://h-xeypbemm44chehc5.localhost:4100"
	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), home, shell.ClientRecord{Project: localFolder})
	a.Local = func(string) (Local, error) {
		return Local{
			Shell: shell.Config{Address: home, Client: offline(), Directory: account.DefaultDirectory},
			Answers: func(context.Context) error {
				a.Forget(home)
				return nil
			},
		}, nil
	}
	done := a.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	select {
	case m := <-a.sent:
		if m.Type != TypeHome || m.Home != home {
			t.Fatalf("unexpected message %+v", m)
		}
		a.ready(home)
		a.opened(t, home)
		got := answered(t, done)
		if _, ok := held(t, a.homes(), home); ok {
			t.Fatalf("the kept press put the forgotten folder back on the rail: %+v", got)
		}
	case got := <-done:
		if got.Error == "" {
			t.Fatalf("the kept press answered %+v", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the kept press neither proposed nor answered")
	}
}

// A press of a folder's row is answered from the one reading of the list
// that began it: a folder Forget removed after that reading is opened from
// what the reading held, and its commit refused, never taken for a CYFR
// elsewhere at the saved address; one removed before it is refused at
// once. Neither asks any server.
func TestAForgottenFolderPressAsksNoServer(t *testing.T) {
	const home = "https://folder.example.test"
	answering := func(string) (Local, error) {
		return Local{Shell: shell.Config{Address: home, Client: offline(), Directory: account.DefaultDirectory},
			Answers: func(context.Context) error { return nil }}, nil
	}
	forget := func(a *app) {
		a.Forget(home)
		if _, ok := held(t, a.homes(), home); ok {
			t.Fatal("Forget did not remove the row")
		}
	}

	a := newApp(t, t.TempDir(), offline())
	seed(t, a.homes(), home, shell.ClientRecord{Project: localFolder})
	a.Local = answering
	pressed, rec, err := a.homes().Row(home)
	if err != nil {
		t.Fatal(err)
	}
	forget(a)
	if got := a.folderRow(t.Context(), 0, home, rec.Project, pressed); got.Error == "" {
		t.Fatalf("the forgotten folder's press answered %+v", got)
	}
	if _, ok := held(t, a.homes(), home); ok || a.discovered.Load() != 0 {
		t.Fatalf("the press put the row back (%v) or asked %d servers", ok, a.discovered.Load())
	}

	b := newApp(t, t.TempDir(), offline())
	seed(t, b.homes(), home, shell.ClientRecord{Project: localFolder})
	b.Local = answering
	forget(b)
	if got := b.post(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"}); got.Error == "" || b.discovered.Load() != 0 {
		t.Fatalf("a press of the row Forget removed answered %+v and asked %d servers", got, b.discovered.Load())
	}
	a.quiet(t)
	b.quiet(t)
}

// Main is told whether the list of CYFRs of the account signed in holds any,
// in the hold that changed it: never before its ready (Readied), at that
// ready where it holds one, then as the first CYFR comes and the last goes,
// a sign-out and the next sign-in among them, nothing in between, and
// nothing once cyfr ends. With nobody signed in it holds none, main's own
// first state.
func TestMainIsToldWhetherTheListHoldsAny(t *testing.T) {
	accounts := accounttest.New(t)
	a := signingApp(t, accounts, t.TempDir(), false)
	ada := newPerson(t, accounts, "ada")
	heard := func(want string) {
		t.Helper()
		select {
		case m := <-a.toldList:
			if m.Type != want {
				t.Fatalf("main heard %s, want %s", m.Type, want)
			}
		default:
			t.Fatalf("main heard nothing, want %s", want)
		}
	}
	none := func() {
		t.Helper()
		select {
		case m := <-a.toldList:
			t.Fatalf("main heard %s", m.Type)
		default:
		}
	}
	const one, two = "https://one.example.com", "https://two.example.com"
	a.signInBy(t, accounts, ada)
	a.open(t, one)
	none() // before its ready
	a.Readied()
	heard(TypeListed)
	a.Leave(1)
	a.next(t)
	a.next(t)
	a.open(t, two)
	none()
	a.SignOut()
	a.next(t)
	heard(TypeUnlisted)
	a.signInBy(t, accounts, ada)
	heard(TypeListed)
	for _, home := range []string{one, two} {
		a.Forget(home)
	}
	heard(TypeUnlisted)
	a.End()
	a.mu.Lock()
	a.changed()
	a.mu.Unlock()
	none()
}

// Whose list it is, the list and the number of its change are one reading:
// a read of one account's list that is held while that account signs out,
// and another signs in or nobody does, answers the list of whoever is signed
// in at its answer, under their name, never the first's.
func TestTheRailNeverShowsOneAccountsListUnderAnothersName(t *testing.T) {
	accounts := accounttest.New(t)
	ana, bea := newPerson(t, accounts, "ana"), newPerson(t, accounts, "bea")
	was := readList
	t.Cleanup(func() { readList = was })
	for _, then := range []string{"@bea", ""} {
		a := signingApp(t, accounts, t.TempDir(), false)
		a.signInBy(t, accounts, ana)
		a.open(t, "https://ana.example.com")
		held, release := make(chan struct{}), make(chan struct{})
		var once sync.Once
		readList = func(h shell.Homes) (shell.HomeList, error) {
			l, err := was(h)
			once.Do(func() {
				close(held)
				<-release
			})
			return l, err
		}
		got := make(chan railList, 1)
		go func() { got <- a.railNow() }()
		<-held
		a.SignOut()
		a.next(t)
		if then != "" {
			a.signInBy(t, accounts, bea)
		}
		close(release)
		if l := <-got; l.Account != then || len(l.CYFRs) != 0 {
			t.Errorf("held across a sign-out, then %q: the rail answered %q with %+v", then, l.Account, l.CYFRs)
		}
		readList = was
	}
}
