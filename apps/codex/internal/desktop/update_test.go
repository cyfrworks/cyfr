// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/shell"
)

// The paces are set once for the whole run, since a service's work may still
// read them as its test ends.
func init() { runsPoll, lookTick = 5*time.Millisecond, 10*time.Millisecond }

// updatingApp is an app over the updates' stand-ins: what the newest release
// is (newest, or lookErr), whether this computer's own CYFR is behind, what
// each step's press answers (plans), and each run, which writes to its record
// and lasts until its end is let go (ends).
type updatingApp struct {
	*app
	mu       sync.Mutex
	newest   string
	lookErr  error
	looked   int
	behind   atomic.Bool
	plans    map[string]UpdatePlan
	asked    []string
	begun    []UpdatePlan
	record   *os.File
	ends     chan error
	refuse   error
	runsLock atomic.Bool
	told     []string
}

var appPlan = UpdatePlan{Step: StepApp, Target: "0.0.2", Args: []string{"update", "--version", "0.0.2"}}

var stackPlan = UpdatePlan{Step: StepStack, Title: "Update CYFR to 0.0.1?", Says: []string{"Nobody can use it until it has started again."},
	Details: "the whole change", Dir: localFolder, Args: []string{"update", "--version", "0.0.1", "--confirmed", "c0ffee"}}

func newUpdating(t *testing.T, a *app) *updatingApp {
	t.Helper()
	u := &updatingApp{app: a, ends: make(chan error, 4), plans: map[string]UpdatePlan{StepApp: appPlan, StepStack: stackPlan}}
	a.UpdateRecord = filepath.Join(t.TempDir(), "update.log")
	a.Look = func(context.Context) (string, error) {
		u.mu.Lock()
		defer u.mu.Unlock()
		u.looked++
		return u.newest, u.lookErr
	}
	a.Release, a.LooksItself = "0.0.1", true
	a.Behind = func(_ context.Context, project string) bool { return project == localFolder && u.behind.Load() }
	a.Offer = func(_ context.Context, step, target, project string) UpdatePlan {
		u.mu.Lock()
		defer u.mu.Unlock()
		u.asked = append(u.asked, step+" "+target+" "+project)
		return u.plans[step]
	}
	a.BeginUpdate = func(p UpdatePlan, record *os.File) (func() error, error) {
		u.mu.Lock()
		defer u.mu.Unlock()
		if u.refuse != nil {
			return nil, u.refuse
		}
		u.begun = append(u.begun, p)
		var err error
		if u.record, err = os.OpenFile(record.Name(), os.O_WRONLY|os.O_APPEND, 0); err != nil {
			t.Error(err)
		}
		return func() error { return <-u.ends }, nil
	}
	a.UpdateRuns = func(string) bool { return u.runsLock.Load() }
	tell := a.Tell
	a.Tell = func(m Message) {
		if m.Type == TypeUpdateShown || m.Type == TypeUpdateHidden {
			u.mu.Lock()
			u.told = append(u.told, m.Type)
			u.mu.Unlock()
			return
		}
		tell(m)
	}
	t.Cleanup(func() {
		close(u.ends)
		a.End()
		if u.record != nil {
			u.record.Close()
		}
	})
	return u
}

// says is what the run begun writes to its record.
func (u *updatingApp) says(t *testing.T, text string) {
	t.Helper()
	u.mu.Lock()
	defer u.mu.Unlock()
	if _, err := u.record.WriteString(text); err != nil {
		t.Fatal(err)
	}
}

func (u *updatingApp) runs() []UpdatePlan {
	u.mu.Lock()
	defer u.mu.Unlock()
	return slices.Clone(u.begun)
}

// readUpdate is a page's read, seen the change it last showed, with token.
func (a *app) readUpdate(ctx context.Context, token string, seen uint64) *httptest.ResponseRecorder {
	raw, _ := json.Marshal(map[string]any{"token": token, "seen": seen})
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, "http://"+shell.Listen+"/update/read", strings.NewReader(string(raw)))
	r.Host = shell.Listen
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	return w
}

// shown is the pages' read once it shows what want accepts, within 10 s.
func (a *app) shown(t *testing.T, want func(updateRead) bool) updateRead {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var got updateRead
	for {
		w := a.readUpdate(ctx, a.ReadToken, got.Seq)
		if ctx.Err() != nil {
			t.Fatalf("the pages never showed what was awaited, but %+v, card %+v", got.Control, got.Card)
		}
		got = updateRead{}
		if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
			t.Fatalf("the read answered %d %q", w.Code, w.Body)
		}
		if want(got) {
			return got
		}
	}
}

// labelled is a read whose control says label, "" for none, and nothing
// beside it; carded one whose card is of kind.
func labelled(label string) func(updateRead) bool {
	return func(r updateRead) bool {
		return r.Card == nil && (r.Control == nil && label == "" || r.Control != nil && r.Control.Label == label)
	}
}

func carded(kind string) func(updateRead) bool {
	return func(r updateRead) bool { return r.Card != nil && r.Card.Kind == kind }
}

// The card's page and the read take the read token and carry neither token,
// the run token reads nothing there, and what a run is stays cyfr's.
func TestTheUpdatesReadTakesTheReadTokenAlone(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	u := newUpdating(t, a)
	u.newest = "0.0.2"
	page := a.get("/update/")
	if page.Code != http.StatusOK || strings.Contains(page.Body.String(), a.Token) || strings.Contains(page.Body.String(), a.ReadToken) ||
		!strings.Contains(page.Header().Get("Content-Security-Policy"), "default-src 'none'") {
		t.Fatalf("the page answered %d %v", page.Code, page.Header())
	}
	if !strings.HasSuffix(a.UpdateURL(), "/update/#read="+a.ReadToken) || strings.Contains(a.UpdateURL(), a.Token) {
		t.Fatalf("the page's address is %s", a.UpdateURL())
	}
	a.BeginUpdates()
	for _, token := range []string{a.Token, "", "the-read-token-not"} {
		if w := a.readUpdate(context.Background(), token, 0); w.Code != http.StatusForbidden {
			t.Errorf("the read with %q answered %d", token, w.Code)
		}
	}
	a.shown(t, labelled("Update app"))
	if body := a.readUpdate(context.Background(), a.ReadToken, 0).Body.String(); strings.Contains(body, "--version") {
		t.Fatalf("the read gives the page what the run is: %s", body)
	}
	for path := range chooserRoutes {
		body := map[string]string{"token": a.ReadToken, "address": "https://other.example.com", "epoch": "0"}
		if w := a.request(context.Background(), path, body, nil); w.Code != http.StatusForbidden {
			t.Errorf("%s with the read token answered %d", path, w.Code)
		}
	}
}

// The app's own update goes through Downloading, Installing and Restarting,
// each shown in turn, whatever the installer writes between two reads and in
// whichever order: one that closes the app before it installs, and one that
// says much more than the end of a record holds.
func TestTheControlSaysEachStageOfTheAppsUpdateInTurn(t *testing.T) {
	long := strings.Repeat("Processing triggers for shared-mime-info ...\n", 2*maxRecordShown/44)
	for name, says := range map[string][]string{
		"both lines between two reads": {InstallingApp + "...\n" + ClosingApp + "\n"},
		"the app closed first":         {ClosingApp + "\n" + InstallingApp + " with Windows Installer...\n"},
		"no line of its installing":    {ClosingApp + "\n"},
		"much said while it installs":  {InstallingApp + "...\n", long, ClosingApp + "\n"},
		"much said once it closes":     {InstallingApp + "...\n" + ClosingApp + "\n" + long},
	} {
		t.Run(name, func(t *testing.T) {
			a := newApp(t, t.TempDir(), offline())
			u := newUpdating(t, a)
			u.newest = "0.0.2"
			a.BeginUpdates()
			a.shown(t, labelled("Update app"))
			a.Press(StepApp)
			first := a.shown(t, labelled("Downloading"))
			within(t, func() bool { return len(u.runs()) == 1 })
			for _, line := range says {
				u.says(t, line)
				time.Sleep(5 * runsPoll) // sleep-ok: the reads that must take the control no step back
			}
			// Each change the pages were given is counted, seen here or not.
			if last := a.shown(t, labelled("Restarting")); last.Seq != first.Seq+2 {
				t.Errorf("from Downloading to Restarting the control changed %d times, want once to Installing and once more", last.Seq-first.Seq)
			}
		})
	}
}

// One press on Update app downloads and restarts, asking nothing more: its
// run starts once, its output a record made anew for this account alone, and
// the control says how far it is. A run that ends with this app still open
// went wrong, and the card says cyfr's one sentence, the record behind it.
// Try again is the same press.
func TestOnePressUpdatesTheAppAndTheControlSaysHowFarItIs(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	u := newUpdating(t, a)
	u.newest = "0.0.2"
	if err := os.WriteFile(a.UpdateRecord, []byte("the last update's\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	a.BeginUpdates()
	if c := a.shown(t, labelled("Update app")).Control; c.Step != StepApp || c.Title != "Update the app to 0.0.2" || c.Busy {
		t.Fatalf("the control is %+v", c)
	}
	a.Press(StepApp)
	a.Press(StepApp)
	if c := a.shown(t, labelled("Downloading")).Control; !c.Busy {
		t.Fatalf("the control is %+v", c)
	}
	a.Press(StepApp)
	within(t, func() bool { return len(u.runs()) == 1 })
	if got := u.runs(); !reflect.DeepEqual(got, []UpdatePlan{appPlan}) || !slices.Equal(u.asked, []string{"app 0.0.2 "}) {
		t.Fatalf("started %+v, worked out for %q", got, u.asked)
	}
	if data, err := os.ReadFile(a.UpdateRecord); err != nil || len(data) != 0 {
		t.Fatalf("the record holds %q (%v)", data, err)
	}
	if info, _ := os.Stat(a.UpdateRecord); runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("the record's mode is %v", info.Mode())
	}
	u.says(t, "Downloading the CYFR app...\n"+InstallingApp+"'s package with apt...\n")
	if c := a.shown(t, labelled("Installing")).Control; !c.Busy || c.Step != StepApp {
		t.Fatalf("the control is %+v", c)
	}
	// A long wait for another installer pushes that line far back.
	u.says(t, strings.Repeat("Waiting for cache lock: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4242 (unattended-upgr)...\n", 900))
	time.Sleep(5 * runsPoll) // sleep-ok: another label is what must not come in this while
	a.shown(t, labelled("Installing"))
	u.says(t, ClosingApp+"\n")
	a.shown(t, labelled("Restarting"))
	u.says(t, "The CYFR app of release 0.0.2 did not verify (x); nothing was changed\nError: The download did not pass its check, so it was not installed.\n")
	u.ends <- errors.New("exit status 1")
	got := a.shown(t, carded(cardFailed))
	if c := got.Card; !slices.Equal(c.Says, []string{"The download did not pass its check, so it was not installed."}) || c.Step != StepApp ||
		!strings.Contains(c.Details, "did not verify (x)") {
		t.Fatalf("the card is %+v", c)
	}
	if c := got.Control; c.Label != "Not updated" || !c.Failed || c.Step != StepApp {
		t.Fatalf("the control is %+v", c)
	}
	a.Press(StepApp)
	within(t, func() bool { return len(u.runs()) == 2 })
	u.ends <- nil
	if c := a.shown(t, carded(cardFailed)).Card; !slices.Equal(c.Says, []string{"The update did not finish. The app is still 0.0.1."}) {
		t.Fatalf("a run that ended saying nothing is told as %+v", c)
	}
	a.CloseCard()
	a.shown(t, labelled("Update app"))
	u.mu.Lock()
	defer u.mu.Unlock()
	if want := []string{TypeUpdateShown, TypeUpdateHidden, TypeUpdateShown, TypeUpdateHidden}; !slices.Equal(u.told, want) {
		t.Fatalf("main was told %q, want %q", u.told, want)
	}
}

// within waits for what, 10 s at most.
func within(t *testing.T, what func() bool) {
	t.Helper()
	for until := time.Now().Add(10 * time.Second); !what(); time.Sleep(time.Millisecond) { // sleep-ok: the gap between two reads of a state awaited, bounded
		if time.Now().After(until) {
			t.Fatal("what was awaited never came")
		}
	}
}

// The two updates are never under one press. With both to offer the control
// is the app's, and a press meant for the CYFR's starts nothing; once the app
// is current it is the CYFR's, and one meant for the app starts nothing. The
// CYFR's own press starts nothing either: it asks, and only the yes to the
// question shown now starts it, once.
func TestTheAppsUpdateAndTheCYFRsAreNeverOnePress(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	u := newUpdating(t, a)
	u.newest = "0.0.2"
	u.behind.Store(true)
	a.BeginUpdates()
	a.shown(t, labelled("Update app"))
	a.openedFolder(t)
	within(t, func() bool { a.mu.Lock(); defer a.mu.Unlock(); return a.update.behind != "" })
	a.Press(StepStack)
	if got := a.shown(t, func(updateRead) bool { return true }); got.Control.Step != StepApp || got.Control.Busy || got.Card != nil {
		t.Fatalf("with both to offer the control is %+v, the card %+v", got.Control, got.Card)
	}

	u.mu.Lock()
	u.newest = ""
	u.mu.Unlock()
	if _, err := a.look(context.Background()); err != nil {
		t.Fatal(err)
	}
	if c := a.shown(t, labelled("Update CYFR")).Control; c.Step != StepStack || c.Title != "Update CYFR to "+a.Release {
		t.Fatalf("the control is %+v", c)
	}
	a.Press(StepApp)
	a.shown(t, labelled("Update CYFR"))
	a.Press(StepStack)
	q := a.shown(t, carded(cardQuestion)).Card
	if q.Title != stackPlan.Title || !slices.Equal(q.Says, stackPlan.Says) || q.Details != stackPlan.Details || q.Offer != 1 {
		t.Fatalf("the question is %+v", q)
	}
	a.Yes(2)
	a.Yes(0)
	if len(u.runs()) != 0 {
		t.Fatalf("started %+v with no yes to the question shown", u.runs())
	}
	a.CloseCard()
	a.Yes(1)
	if len(u.runs()) != 0 {
		t.Fatal("a yes to a question closed started its update")
	}
	a.Press(StepStack)
	a.shown(t, carded(cardQuestion))
	a.Yes(2)
	a.Yes(2)
	a.shown(t, labelled("Updating"))
	if got := u.runs(); !reflect.DeepEqual(got, []UpdatePlan{stackPlan}) {
		t.Fatalf("started %+v", got)
	}
	u.behind.Store(false)
	u.says(t, "Updated to release 0.0.1.\nCYFR is running on release 0.0.1.\n")
	u.ends <- nil
	if c := a.shown(t, carded(cardLine)); !slices.Equal(c.Card.Says, []string{"CYFR is running on release 0.0.1."}) {
		t.Fatalf("the card is %+v", c.Card)
	}
	a.CloseCard()
	a.shown(t, labelled(""))
	if !slices.Equal(u.asked, []string{"stack  " + localFolder, "stack  " + localFolder}) {
		t.Fatalf("worked out %q", u.asked)
	}
}

// An update of the app that has something to say first is asked: the press
// starts nothing, and the yes to the question shown starts it once.
func TestAnUpdateOfTheAppWithAQuestionWaitsForItsYes(t *testing.T) {
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, new(atomic.Bool))
	u := newUpdating(t, a)
	asks := appPlan
	asks.Title, asks.Says, asks.Details = "Update the app to 0.0.2?", []string{"The CYFR on this computer stays."}, "why"
	u.newest, u.plans[StepApp] = "0.0.2", asks
	a.BeginUpdates()
	a.shown(t, labelled("Update app"))
	a.Press(StepApp)
	q := a.shown(t, carded(cardQuestion))
	if c := q.Card; c.Title != asks.Title || !slices.Equal(c.Says, asks.Says) || c.Details != "why" || c.Offer != 1 || q.Control.Busy || len(u.runs()) != 0 {
		t.Fatalf("the question is %+v, the control %+v, started %+v", q.Card, q.Control, u.runs())
	}
	a.Yes(1)
	a.Yes(1)
	a.shown(t, labelled("Downloading"))
	if got := u.runs(); !reflect.DeepEqual(got, []UpdatePlan{asks}) {
		t.Fatalf("started %+v", got)
	}
}

// The app looks for a newer release as it opens and again and again while it
// stays open, after a look that failed too, so one left open across a release
// shows it; a look installs nothing. Told not to look by itself it never
// does, and still looks as the person asks.
func TestAnAppLeftOpenShowsAReleaseAndNeverLooksWhereItIsToldNotTo(t *testing.T) {
	looked := func(u *updatingApp) int { u.mu.Lock(); defer u.mu.Unlock(); return u.looked }

	u := newUpdating(t, newApp(t, t.TempDir(), offline()))
	u.lookErr = errors.New("dial tcp: no such host")
	u.BeginUpdates()
	within(t, func() bool { return looked(u) >= 2 })
	u.mu.Lock()
	u.lookErr = nil
	u.mu.Unlock()
	n := looked(u)
	within(t, func() bool { return looked(u) >= n+2 })
	u.shown(t, labelled(""))
	u.mu.Lock()
	u.newest = "0.0.2"
	u.mu.Unlock()
	u.shown(t, labelled("Update app"))
	if len(u.runs()) != 0 || len(u.asked) != 0 {
		t.Fatalf("a look started %+v, worked out %q", u.runs(), u.asked)
	}

	off := newUpdating(t, newApp(t, t.TempDir(), offline()))
	off.LooksItself, off.newest = false, "0.0.2"
	off.BeginUpdates()
	time.Sleep(5 * lookTick) // sleep-ok: a look made at all is what must not happen in this while
	if got := looked(off); got != 0 {
		t.Fatalf("told not to look, it looked %d times", got)
	}
	off.Press(StepCheck)
	off.shown(t, labelled("Update app"))
	if got := looked(off); got != 1 || len(off.runs()) != 0 {
		t.Fatalf("asked to look, it looked %d times and started %+v", got, off.runs())
	}
}

// Check for updates says the app is up to date, and at which release, why
// where the
// newest release cannot be read, and shows this computer's own CYFR's update
// where that has one its folder alone does not say.
func TestCheckForUpdatesAlwaysAnswers(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	u := newUpdating(t, a)
	a.BeginUpdates()
	a.Press(StepCheck)
	if c := a.shown(t, carded(cardLine)); !slices.Equal(c.Card.Says, []string{"The app is up to date at 0.0.1."}) || c.Control != nil {
		t.Fatalf("the card is %+v beside %+v", c.Card, c.Control)
	}
	u.mu.Lock()
	u.lookErr = errors.New("dial tcp: no such host")
	u.mu.Unlock()
	a.Press(StepCheck)
	if c := a.shown(t, carded(cardFailed)); !slices.Equal(c.Card.Says, []string{"The newest release could not be read. Try again later."}) ||
		c.Card.Details != "dial tcp: no such host" || c.Card.Step != "" || c.Control != nil {
		t.Fatalf("the card is %+v beside %+v", c.Card, c.Control)
	}
	u.mu.Lock()
	u.lookErr = nil
	u.mu.Unlock()
	a.openedFolder(t)
	a.Press(StepCheck)
	a.shown(t, labelled("Update CYFR"))
	if len(u.runs()) != 0 {
		t.Fatalf("a look started %+v", u.runs())
	}
}

// What the app cannot run itself it does not start: the card gives the
// command, or says who may.
func TestAPressTheAppCannotCarryOutStartsNothing(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	u := newUpdating(t, a)
	u.newest = "0.0.2"
	u.plans[StepApp] = UpdatePlan{Says: []string{"Run this in a terminal:"}, Terminal: "cyfr update --version 0.0.2"}
	a.BeginUpdates()
	a.shown(t, labelled("Update app"))
	a.Press(StepApp)
	if c := a.shown(t, carded(cardTerminal)); c.Card.Command != "cyfr update --version 0.0.2" || c.Control.Label != "Update app" {
		t.Fatalf("the card is %+v beside %+v", c.Card, c.Control)
	}
	u.mu.Lock()
	u.plans[StepApp] = UpdatePlan{Refused: "Only an administrator of this computer can update the app.", Details: "why"}
	u.mu.Unlock()
	a.Press(StepApp)
	if c := a.shown(t, carded(cardFailed)).Card; !slices.Equal(c.Says, []string{"Only an administrator of this computer can update the app."}) || c.Details != "why" {
		t.Fatalf("the card is %+v", c)
	}
	if len(u.runs()) != 0 {
		t.Fatalf("started %+v", u.runs())
	}
}

// A run that cannot start, and one while another update holds its lock,
// start nothing and leave the last update's record as it was, its time too.
func TestAPressThatStartsNothingKeepsTheLastRecord(t *testing.T) {
	for name, c := range map[string]struct {
		refuse error
		lock   bool
		says   string
	}{
		"cannot start":        {refuse: errors.New("Access is denied."), says: "The update could not be started. Nothing was changed."},
		"another update runs": {lock: true, says: "Another update is changing CYFR on this computer. Nothing was started."},
	} {
		t.Run(name, func(t *testing.T) {
			a := newApp(t, t.TempDir(), offline())
			u := newUpdating(t, a)
			u.newest, u.refuse = "0.0.2", c.refuse
			u.runsLock.Store(c.lock)
			at := time.Date(2026, 11, 25, 12, 0, 0, 0, time.UTC)
			if err := os.WriteFile(a.UpdateRecord, []byte("the last update's\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.Chtimes(a.UpdateRecord, at, at); err != nil {
				t.Fatal(err)
			}
			a.BeginUpdates()
			a.shown(t, labelled("Update app"))
			a.Press(StepApp)
			if got := a.shown(t, carded(cardFailed)).Card; !slices.Equal(got.Says, []string{c.says}) || got.Step != StepApp {
				t.Fatalf("the card is %+v", got)
			}
			info, err := os.Stat(a.UpdateRecord)
			if data, _ := os.ReadFile(a.UpdateRecord); err != nil || string(data) != "the last update's\n" || !info.ModTime().Equal(at) || len(u.runs()) != 0 {
				t.Fatalf("the record is %q of %v (%v), started %+v", data, info.ModTime(), err, u.runs())
			}
		})
	}
}

// The stack's own lock, held by an update run at a terminal, refuses the yes
// for the CYFR in that folder.
func TestAYesAsksTheFoldersOwnLock(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	u := newUpdating(t, a)
	u.behind.Store(true)
	a.UpdateRuns = func(project string) bool { return project == localFolder }
	a.BeginUpdates()
	a.openedFolder(t)
	a.shown(t, labelled("Update CYFR"))
	a.Press(StepStack)
	a.Yes(a.shown(t, carded(cardQuestion)).Card.Offer)
	if c := a.shown(t, carded(cardFailed)).Card; !strings.HasPrefix(c.Says[0], "Another update is changing CYFR on this computer") || len(u.runs()) != 0 {
		t.Fatalf("the card is %+v, started %+v", c, u.runs())
	}
}

// A question is the CYFR's open at a time: a lock, the service's or the
// shell's own, drops it, and its yes then starts nothing. What a failed
// update said stays: the CYFR it started again opens a moment later.
func TestAQuestionIsDroppedAtALockAndAFailureIsNot(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	u := newUpdating(t, a)
	u.behind.Store(true)
	a.BeginUpdates()
	for name, lock := range map[string]func(){
		"the shell's": func() { a.sh.Lock("Device locked."); a.next(t) },
		"the app's":   func() { a.locks(t); a.unlocks(t) },
	} {
		a.openedFolder(t)
		a.shown(t, labelled("Update CYFR"))
		a.Press(StepStack)
		n := a.shown(t, carded(cardQuestion)).Card.Offer
		lock()
		a.shown(t, labelled(""))
		a.Yes(n)
		if len(u.runs()) != 0 {
			t.Fatalf("a yes to a question %s lock dropped started its update", name)
		}
	}
	a.openedFolder(t)
	a.shown(t, labelled("Update CYFR"))
	a.Press(StepStack)
	a.Yes(a.shown(t, carded(cardQuestion)).Card.Offer)
	a.shown(t, labelled("Updating"))
	a.sh.Lock("Device locked.")
	a.next(t)
	u.says(t, "Error: The snapshot failed: no space left on device.\nThe old stack was started again\n")
	u.ends <- errors.New("exit status 1")
	a.shown(t, carded(cardFailed))
	a.openedFolder(t)
	if got := a.shown(t, carded(cardFailed)); got.Control.Label != "Not updated" || !strings.Contains(got.Card.Details, "no space left on device") {
		t.Fatalf("the failure is told as %+v beside %+v", got.Card, got.Control)
	}
}

// A press on Update app, and Try again, goes to the newest release as it is
// then, not as a look up to a day before found it.
func TestAPressOnTheAppsUpdateGoesToTheNewestReleaseNow(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	u := newUpdating(t, a)
	u.newest = "0.0.2"
	a.BeginUpdates()
	a.shown(t, labelled("Update app"))
	for i, newest := range []string{"0.0.3", "0.0.4"} {
		u.mu.Lock()
		u.newest = newest
		u.mu.Unlock()
		a.Press(StepApp)
		within(t, func() bool { return len(u.runs()) == i+1 })
		u.says(t, "Error: The download did not finish. Nothing was changed.\n")
		u.ends <- errors.New("exit status 1")
		a.shown(t, carded(cardFailed))
	}
	u.mu.Lock()
	defer u.mu.Unlock()
	if want := []string{"app 0.0.3 ", "app 0.0.4 "}; !slices.Equal(u.asked, want) {
		t.Fatalf("the presses went to %q, want %q", u.asked, want)
	}
}

// At every opening the app says how its own update went, where that is still
// to be said, once the update holds no lock: from the release it is, beside
// the one it was and the one asked for, and never from the record's having no
// refusal in it. It says it once, and keeps what it said. A record cut off,
// empty or unreadable is an update that did not finish. An app of neither
// release says nothing: another was installed since.
func TestTheAppSaysOnceAtItsNextOpeningHowItsUpdateWent(t *testing.T) {
	const from, to = "0.0.1", "0.0.2"
	refused := ClosingApp + "\nwhy\nError: The update did not install. The app is still 0.0.1.\n"
	unfinished := []string{"The update did not finish. The app is still 0.0.1."}
	for name, c := range map[string]struct {
		is, asked, record string
		want              *UpdateCard
	}{
		"installed":                       {to, "", ClosingApp + "\nThe CYFR app is release 0.0.2.\n", lineCard("The app is now 0.0.2.")},
		"installed, a refusal after it":   {to, "", refused, lineCard("The app is now 0.0.2.")},
		"refused":                         {from, "", refused, &UpdateCard{Kind: cardFailed, Says: []string{"The update did not install. The app is still 0.0.1."}, Details: refused, Step: StepApp}},
		"cut off, or its words unwritten": {from, "", ClosingApp + "\n", &UpdateCard{Kind: cardFailed, Says: unfinished, Details: ClosingApp + "\n", Step: StepApp}},
		"a tool's own error last but one": {from, "", "Error: a tool's\n" + ClosingApp + "\n", &UpdateCard{Kind: cardFailed, Says: unfinished, Details: "Error: a tool's\n" + ClosingApp + "\n", Step: StepApp}},
		"no record":                       {from, "", "", &UpdateCard{Kind: cardFailed, Says: unfinished, Step: StepApp}},
		"what was asked unreadable":       {from, "{", ClosingApp + "\n", &UpdateCard{Kind: cardFailed, Says: unfinished, Details: ClosingApp + "\n", Step: StepApp}},
		"to run by hand":                  {from, "", RefusalLines("Run this in a terminal:", "cyfr update --version 0.0.2"), &UpdateCard{Kind: cardTerminal, Says: []string{"Run this in a terminal:"}, Command: "cyfr update --version 0.0.2"}},
		"another release since":           {"0.0.5", "", refused, nil},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			opened := func() *updatingApp {
				a := newApp(t, t.TempDir(), offline())
				u := newUpdating(t, a)
				a.Release, a.UpdateRecord = c.is, filepath.Join(dir, "update.log")
				return u
			}
			u := opened()
			if err := u.keepAsked(asked{From: from, To: to}); err != nil {
				t.Fatal(err)
			}
			if c.asked != "" {
				if err := os.WriteFile(u.askedPath(), []byte(c.asked), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if c.record != "" {
				if err := os.WriteFile(u.UpdateRecord, []byte(c.record), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			u.runsLock.Store(true)
			u.BeginUpdates()
			if got := u.shown(t, func(r updateRead) bool { return r.Control != nil }).Control; got.Label != stages[stageOf(u.UpdateRecord)] || !got.Busy {
				t.Fatalf("while the update holds its lock the control is %+v", got)
			}
			u.runsLock.Store(false)
			got := u.shown(t, func(r updateRead) bool { return r.Card != nil || r.Control == nil || !r.Control.Busy })
			if !reflect.DeepEqual(got.Card, c.want) {
				t.Fatalf("the card is %+v, want %+v", got.Card, c.want)
			}
			if a, untold := u.askedFor(); untold || c.want != nil && a.Said != strings.Join(c.want.Says, " ") {
				t.Fatalf("it kept that it said %q", a.Said)
			}
			again := opened()
			again.BeginUpdates()
			if got := again.shown(t, func(updateRead) bool { return true }); got.Control != nil || got.Card != nil {
				t.Fatalf("opened once more it says %+v, %+v", got.Control, got.Card)
			}
		})
	}
}

// The app opens after its update with nobody signed in, asking for its
// passphrase, say: what it says of the update stays until somebody has
// unlocked it, and leaves by itself from then on.
func TestWhatTheAppIsNowStaysUntilSomebodyUnlocksIt(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	newUpdating(t, a)
	a.Release = "0.0.2"
	a.locks(t)
	if err := errors.Join(a.keepAsked(asked{From: "0.0.1", To: "0.0.2"}), os.WriteFile(a.UpdateRecord, []byte(AppIs("0.0.2")+"\n"), 0o600)); err != nil {
		t.Fatal(err)
	}
	a.BeginUpdates()
	want := lineCard("The app is now 0.0.2.")
	want.Stays = true
	if got := a.shown(t, carded(cardLine)).Card; !reflect.DeepEqual(got, want) {
		t.Fatalf("locked, the card is %+v, want %+v", got, want)
	}
	a.unlocks(t)
	want.Stays = false
	got := a.shown(t, func(r updateRead) bool { return r.Card == nil || !r.Card.Stays }).Card
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("unlocked, the card is %+v, want %+v", got, want)
	}
}

// What the app asked for is kept from before its run starts, and one that
// went wrong with the app still open is said there and then, so the next
// opening says nothing of it.
func TestWhatTheAppAskedForIsKeptBeforeItsRunStarts(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	u := newUpdating(t, a)
	u.newest = "0.0.2"
	a.BeginUpdates()
	a.shown(t, labelled("Update app"))
	a.Press(StepApp)
	within(t, func() bool { return len(u.runs()) == 1 })
	if got, untold := a.askedFor(); !untold || got != (asked{From: "0.0.1", To: "0.0.2"}) {
		t.Fatalf("it kept %+v, still to be said %v", got, untold)
	}
	u.says(t, "Error: The download did not finish. Nothing was changed.\n")
	u.ends <- errors.New("exit status 1")
	a.shown(t, carded(cardFailed))
	if got, untold := a.askedFor(); untold || got.Said != "The download did not finish. Nothing was changed." {
		t.Fatalf("it kept %+v, still to be said %v", got, untold)
	}
}

// The person opened the app while its update was being installed, with nothing
// of it on the screen: this app is the one before, and the record ends on the
// release asked for. It says a restart is wanted, no failure, and Restart
// starts that release's run at once, looking for no other. The app opened next
// still says how it went.
func TestTheAppOpenedWhileItsUpdateInstalledOffersTheRestart(t *testing.T) {
	a := newApp(t, t.TempDir(), offline())
	u := newUpdating(t, a)
	u.newest = "0.0.3"
	record := "Updating the CYFR app from 0.0.1 to 0.0.2...\n" + ClosingApp + "\n" + AppIs("0.0.2") + "\n"
	if err := errors.Join(a.keepAsked(asked{From: "0.0.1", To: "0.0.2"}), os.WriteFile(a.UpdateRecord, []byte(record), 0o600)); err != nil {
		t.Fatal(err)
	}
	u.runsLock.Store(true)
	a.LooksItself = false
	a.BeginUpdates()
	a.shown(t, labelled("Restarting"))
	if _, err := a.look(t.Context()); err != nil {
		t.Fatal(err)
	}
	u.runsLock.Store(false)
	got := a.shown(t, func(r updateRead) bool { return r.Card != nil })
	if want := (&UpdateCard{Kind: cardRestart, Says: []string{"Restart the app to finish the update to 0.0.2."}, Step: StepApp}); !reflect.DeepEqual(got.Card, want) {
		t.Fatalf("the card is %+v, want %+v", got.Card, want)
	}
	if c := got.Control; c.Label != "Restart app" || c.Step != StepApp || c.Failed || c.Busy {
		t.Fatalf("the control is %+v", c)
	}
	if _, untold := a.askedFor(); !untold {
		t.Fatal("the app opened next would say nothing")
	}
	a.CloseCard()
	a.shown(t, labelled("Restart app"))
	a.Press(StepApp)
	if c := a.shown(t, labelled("Restarting")).Control; !c.Busy {
		t.Fatalf("the control is %+v", c)
	}
	within(t, func() bool { return len(u.runs()) == 1 })
	u.mu.Lock()
	defer u.mu.Unlock()
	if !slices.Equal(u.asked, []string{"app 0.0.2 "}) || u.looked != 1 {
		t.Fatalf("Restart went to %q, having looked %d times", u.asked, u.looked)
	}
}

// The service's end stops what goes on beside it for the updates and waits
// for it, a look and the reading of whether the CYFR open is behind, once it
// has locked and erased the account's key.
func TestTheServicesEndWaitsForWhatTheUpdatesBegan(t *testing.T) {
	var running, stopped, read atomic.Bool
	running.Store(true)
	a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
	newUpdating(t, a)
	looking, reading, let := make(chan struct{}), make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(let) })
	defer release()
	a.Look = func(ctx context.Context) (string, error) {
		close(looking)
		<-ctx.Done()
		stopped.Store(true)
		return "", ctx.Err()
	}
	a.Behind = func(context.Context, string) bool {
		close(reading)
		<-let
		read.Store(true)
		return true
	}
	a.BeginUpdates()
	<-looking
	a.openedFolder(t)
	<-reading
	key := a.account().key
	ended := make(chan struct{})
	go func() {
		a.End()
		close(ended)
	}()
	within(t, stopped.Load)
	select {
	case <-ended:
		t.Fatal("the service ended with a reading still going on")
	case <-time.After(50 * time.Millisecond):
	}
	if !erased(key) {
		t.Fatal("the key is still open while the end waits")
	}
	release()
	<-ended
	if !read.Load() {
		t.Fatal("the reading was not waited for")
	}
}

// What a CYFR's update said is whoever was signed in's to read: it goes as
// they sign out, and one that ends after that is said to nobody.
func TestWhatACYFRsUpdateSaidGoesAtSignOut(t *testing.T) {
	for _, first := range []string{"it failed first", "signed out first"} {
		t.Run(first, func(t *testing.T) {
			var running atomic.Bool
			running.Store(true)
			a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
			u := newUpdating(t, a)
			u.behind.Store(true)
			a.BeginUpdates()
			a.openedFolder(t)
			a.shown(t, labelled("Update CYFR"))
			a.Press(StepStack)
			a.Yes(a.shown(t, carded(cardQuestion)).Card.Offer)
			a.shown(t, labelled("Updating"))
			ends := func() {
				u.says(t, "Error: Release 0.0.1 did not start.\n")
				u.ends <- errors.New("exit status 1")
			}
			if first == "it failed first" {
				ends()
				a.shown(t, carded(cardFailed))
			}
			a.SignOut()
			if m := a.next(t); m.Type != TypeSignedOut {
				t.Fatalf("main heard %+v", m)
			}
			if first != "it failed first" {
				ends()
			}
			a.shown(t, labelled(""))
		})
	}
}

// A lock is no Sign out: how a CYFR's update went, whether it was said before
// the lock or came during it, is hidden while the app is locked, a press then
// losing nothing of it, and shows once the same account unlocks.
func TestWhatACYFRsUpdateSaidWaitsForTheUnlock(t *testing.T) {
	for _, first := range []string{"it failed first", "locked first"} {
		t.Run(first, func(t *testing.T) {
			var running atomic.Bool
			running.Store(true)
			a := rememberLocal(t, t.TempDir(), account.DefaultDirectory, &running)
			u := newUpdating(t, a)
			u.behind.Store(true)
			a.BeginUpdates()
			a.openedFolder(t)
			a.shown(t, labelled("Update CYFR"))
			a.Press(StepStack)
			a.Yes(a.shown(t, carded(cardQuestion)).Card.Offer)
			a.shown(t, labelled("Updating"))
			ends := func() {
				u.says(t, "Error: Release 0.0.1 did not start.\nrestore it with:\n  cyfr restore x\n")
				u.ends <- errors.New("exit status 1")
			}
			if first == "it failed first" {
				ends()
				a.shown(t, carded(cardFailed))
			}
			a.locks(t)
			if first != "it failed first" {
				ends()
			}
			a.shown(t, labelled(""))
			a.Press(StepCheck)
			a.shown(t, carded(cardLine))
			a.CloseCard()
			a.shown(t, labelled(""))
			a.CloseCard()
			a.unlocks(t)
			got := a.shown(t, carded(cardFailed))
			if got.Control.Step != StepStack || !got.Control.Failed || !strings.Contains(got.Card.Details, "cyfr restore x") {
				t.Fatalf("unlocked, the control is %+v, the card %+v", got.Control, got.Card)
			}
			a.CloseCard()
			a.shown(t, labelled(""))
		})
	}
}

// How the CYFR's update went is read from what it said last: that the CYFR
// runs, the refusal beside that, or that it was not updated.
func TestHowTheCYFRsUpdateWent(t *testing.T) {
	ran := "Updated to release 0.0.2.\n" + RunningOn + "0.0.2.\n"
	for record, want := range map[string]*UpdateCard{
		ran: lineCard("CYFR is running on release 0.0.2."),
		ran + "Error: It answers on this machine only.\n": {Kind: cardFailed, Says: []string{"CYFR is running on release 0.0.2.", "It answers on this machine only."}},
		"Error: Release 0.0.2 did not start.\nrestore it with:\n  cyfr restore x\n": {Kind: cardFailed,
			Says: []string{"CYFR was not updated. Details says why, and what to do."}, Step: StepStack},
		"": {Kind: cardFailed, Says: []string{"CYFR was not updated. Details says why, and what to do."}, Step: StepStack},
	} {
		if want.Kind == cardFailed {
			want.Details = record
		}
		if got := cyfrWent(record); !reflect.DeepEqual(got, want) {
			t.Errorf("%q is told as %+v, want %+v", record, got, want)
		}
	}
}

// On a box's screen nothing of an update shows or starts while it is locked.
func TestABoxUpdatesOnlyWhileUnlocked(t *testing.T) {
	var open atomic.Bool
	unlockedAs(t, &open)
	b := newOnBox(t)
	u := newUpdating(t, b.app)
	u.newest = "0.0.2"
	b.openBox(t, localAddress)
	b.BeginUpdates()
	within(t, func() bool { u.mu.Lock(); defer u.mu.Unlock(); return u.looked >= 1 })
	if got := b.shown(t, func(updateRead) bool { return true }); got.Control != nil {
		t.Fatalf("a locked box shows %+v", got.Control)
	}
	for _, step := range []string{StepApp, StepStack, StepCheck} {
		b.Press(step)
		b.Service.mu.Lock()
		working := b.update.working
		b.Service.mu.Unlock()
		if working != "" {
			t.Fatalf("a locked box took the press %q", step)
		}
	}
	turn := func(unlocked bool) {
		open.Store(unlocked)
		b.Service.mu.Lock()
		b.changed()
		b.Service.mu.Unlock()
	}
	turn(true)
	b.shown(t, labelled("Update app"))
	turn(false)
	b.Press(StepApp)
	b.shown(t, labelled(""))
	if len(u.runs()) != 0 || len(u.asked) != 0 {
		t.Fatalf("a locked box started %+v, worked out %q", u.runs(), u.asked)
	}
	turn(true)
	b.shown(t, labelled("Update app"))
	b.Press(StepApp)
	within(t, func() bool { return len(u.runs()) == 1 })
}
