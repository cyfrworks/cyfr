// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"context"
	"errors"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/shell"
)

const boxFolder = "/home/box/cyfr"

// onBox is a over a box's screen whose folder (Box) names the address
// *at, whose CYFR answers while answers holds, every lock of it hidden
// through a hide that writes "hidden" to the log before it tells main,
// whose messages are logged by type too.
type onBox struct {
	*app
	at      atomic.Value
	answers atomic.Bool
	// tokens counts the reads of the folder's setup token.
	tokens atomic.Int32
	// hangs holds every ask whether its CYFR answers until the asker ends.
	hangs atomic.Bool
	// unread is whether the folder cannot be read.
	unread atomic.Bool
	mu     sync.Mutex
	log    []string
}

func newOnBox(t *testing.T) *onBox {
	t.Helper()
	b := &onBox{app: newService(t, offline())}
	device := t.TempDir()
	b.Homes, b.Record = shell.Homes(filepath.Join(device, "homes.json")), filepath.Join(device, "holder.json")
	b.at.Store(localAddress)
	b.answers.Store(true)
	b.Box = boxFolder
	tell := b.Tell
	b.Tell = func(m Message) {
		b.note(m.Type)
		tell(m)
	}
	b.Hide = func(tell func()) {
		b.note("hidden")
		tell()
	}
	b.Local = func(project string) (Local, error) {
		if project != boxFolder {
			t.Errorf("the box read %s, not its folder", project)
		}
		if b.unread.Load() {
			return Local{}, errors.New("its .env cannot be read")
		}
		return Local{Shell: shell.Config{Address: b.at.Load().(string), Client: offline(), Directory: account.DefaultDirectory,
			SetupToken: func(context.Context) (string, http.RoundTripper) {
				b.tokens.Add(1)
				return strings.Repeat("cd", 32), nil
			}},
			Answers: func(ctx context.Context) error {
				if b.hangs.Load() {
					<-ctx.Done()
					return ctx.Err()
				}
				if b.answers.Load() {
					return nil
				}
				return errors.New("CYFR is not running in " + boxFolder + ".")
			}, Work: shell.NewWork(t.Context())}, nil
	}
	return b
}

func (b *onBox) note(what string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.log = append(b.log, what)
}

// said is what the log holds since the last said, joined.
func (b *onBox) said() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := strings.Join(b.log, ", ")
	b.log = nil
	return out
}

// openBox presses This box and answers its proposal, which must name
// home, as main does.
func (b *onBox) openBox(t *testing.T, home string) {
	t.Helper()
	done := b.connect(t, "/bootstrap/box", map[string]string{})
	if m := b.next(t); m.Type != TypeHome || m.Home != home {
		t.Fatalf("This box proposed %+v, not %s", m, home)
	}
	b.ready(home)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("This box's press answered %+v", got)
	}
	b.opened(t, home)
}

// answered is This box's page once its reading said it answers: the
// pages read it apart, and show it starting until then.
func (b *onBox) answered(t *testing.T) string {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; {
		page := b.get("/").Body.String()
		if !strings.Contains(page, "CYFR is starting") || time.Now().After(deadline) {
			return page
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: polls the pages' own reading, which runs apart
	}
}

// Every lock on a box's screen hides what it shows before main is told:
// with no CYFR open, with This box open, a departure's, and the service's
// end, whose hide says ending in place of locked, once; nothing is said
// after it.
func TestEveryLockOnABoxHidesBeforeMainIsTold(t *testing.T) {
	b := newOnBox(t)
	b.Lock("Locked after five minutes without use.")
	if got := b.said(); got != "hidden, locked" {
		t.Fatalf("a lock with no CYFR open: %s", got)
	}
	b.next(t)
	b.openBox(t, localAddress)
	b.said()
	b.Lock("Locked.")
	if got := b.said(); got != "hidden, locked" {
		t.Fatalf("a lock with This box open: %s", got)
	}
	if m := b.next(t); m.Type != TypeLocked || m.Home != localAddress {
		t.Fatalf("the lock named %+v", m)
	}
	b.Leave(1)
	if got := b.said(); got != "hidden, locked, left" {
		t.Fatalf("a departure: %s", got)
	}
	b.next(t)
	b.next(t)
	b.End()
	b.End()
	b.Leave(2)
	b.Lock("Locked.")
	if got := b.said(); got != "hidden, ending" {
		t.Fatalf("the end: %s", got)
	}
	b.next(t)
	b.quiet(t)
}

// This box is no row of the list: on a first start, with no entry, the
// chooser presses it by itself and the rail shows it first, at the
// address its folder names; its press reads the folder now and opens the CYFR it names,
// waiting for it to answer rather than refusing; after a lock the last
// selected is offered instead. A folder at a new address opens that address
// as an entry of its own, the entry the old reading made left as it was
// and shown as a row of its own, called by its address, which Forget forgets,
// the box unlocked, while This box's is never forgotten.
func TestThisBoxOpensWhatItsFolderNamesNow(t *testing.T) {
	b := newOnBox(t)
	if got := b.post(t, "/bootstrap/state", map[string]string{}); got != (answer{ResumeBox: true}) {
		t.Fatalf("a first start shows %+v", got)
	}
	if got := b.rail(t, 0).CYFRs; len(got) != 1 || got[0] != (RailCYFR{Home: localAddress, Box: true}) {
		t.Fatalf("a first start's rail shows %+v", got)
	}
	b.answers.Store(false)
	b.openBox(t, localAddress)
	if w := b.get("/"); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "CYFR is starting") {
		t.Fatalf("This box not answering yet does not wait for it: %d %s", w.Code, w.Body)
	}
	b.answers.Store(true)
	if got := b.rail(t, 0).CYFRs; len(got) != 1 || got[0] != (RailCYFR{Home: localAddress, Box: true, Open: true}) {
		t.Fatalf("the rail shows %+v", got)
	}
	old, _ := held(t, b.Homes, localAddress)

	const moved = "http://h-xeypbemm44chehc5.localhost:4402"
	b.Leave(1)
	b.next(t)
	b.next(t)
	b.at.Store(moved)
	b.openBox(t, moved)
	if was, _ := held(t, b.Homes, localAddress); !sameEntry(was, old) || was.Generation != old.Generation {
		t.Fatalf("the old reading's entry changed: %+v, was %+v", was, old)
	}
	if now, ok := held(t, b.Homes, moved); !ok || now.Project != boxFolder || now.ClientID != "" {
		t.Fatalf("the new address's entry is %+v", now)
	}
	rail := b.rail(t, 0).CYFRs
	if len(rail) != 2 || rail[0] != (RailCYFR{Home: moved, Box: true, Open: true}) ||
		rail[1] != (RailCYFR{Home: localAddress, Name: localAddress}) {
		t.Fatalf("the rail shows %+v", rail)
	}
	var open atomic.Bool
	open.Store(true)
	unlockedAs(t, &open)
	b.Forget(localAddress)
	if rec, ok := held(t, b.Homes, localAddress); ok {
		t.Fatalf("the old reading's entry is still %+v", rec)
	}
	// Not even once it is left, the box unlocked as it was.
	b.Leave(2)
	b.next(t)
	b.next(t)
	b.Forget(moved)
	b.quiet(t)
	if rec, ok := held(t, b.Homes, moved); !ok || rec.Project != boxFolder {
		t.Fatalf("This box's entry was forgotten: %+v", rec)
	}
}

// Try again, which the chooser offers for This box when its first opening
// failed (main set no route, and the press's page was left), sends what
// it sends for any CYFR offered again: its address, kept. On a box that is
// This box's press, its folder read anew, on a first start with no entry
// of the list too: This box is proposed again and opens.
func TestTryAgainOnThisBoxsFirstOpeningPressesThisBox(t *testing.T) {
	b := newOnBox(t)
	ctx, leave := context.WithCancel(context.Background())
	first := make(chan struct{})
	go func() {
		defer close(first)
		b.request(ctx, "/bootstrap/box", map[string]string{}, nil)
	}()
	if m := b.next(t); m.Type != TypeHome || m.Home != localAddress {
		t.Fatalf("This box's press proposed %+v", m)
	}
	leave()
	<-first
	if _, kept := held(t, b.Homes, localAddress); kept {
		t.Fatal("a first opening that failed left an entry")
	}
	done := b.connect(t, "/bootstrap/connect", map[string]string{"address": localAddress, "kept": "true"})
	if m := b.next(t); m.Type != TypeHome || m.Home != localAddress {
		t.Fatalf("Try again proposed %+v, not This box", m)
	}
	b.ready(localAddress)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("Try again answered %+v", got)
	}
	b.opened(t, localAddress)
	if rec, ok := held(t, b.Homes, localAddress); !ok || rec.Project != boxFolder {
		t.Fatalf("This box's entry is %+v", rec)
	}
}

// After a CYFR was selected, a box's start offers it, not This box.
func TestABoxOffersTheLastSelectedOverThisBox(t *testing.T) {
	b := newOnBox(t)
	seed(t, b.Homes, "https://work.example.com", shell.ClientRecord{})
	if got := b.post(t, "/bootstrap/state", map[string]string{}); got != (answer{Home: "https://work.example.com", Resume: "https://work.example.com", Name: "CYFR"}) {
		t.Fatalf("a start shows %+v", got)
	}
}

// On a box's screen only This box's shell makes the machine's key: on a
// new box, a CYFR elsewhere opened first shows where the key is made,
// offers no way to make it there and makes none, whatever is posted; This
// box then opens for its owner and makes it.
func TestOnlyThisBoxMakesTheKey(t *testing.T) {
	const work = "https://work.example.com"
	b := newOnBox(t)
	done := b.connect(t, "/bootstrap/connect", map[string]string{"address": work})
	b.next(t)
	b.ready(work)
	answered(t, done)
	b.opened(t, work)
	if page := b.get("/").Body.String(); !strings.Contains(page, "This box makes its key") || strings.Contains(page, `href="/?way=`) {
		t.Fatalf("a CYFR elsewhere on a new box offers to make the key:\n%s", page)
	}
	pass := "correct horse battery staple again twice"
	if drawn := codeShape.FindStringSubmatch(b.press("/passphrase", nil).Body.String()); drawn != nil {
		pass = drawn[1]
	}
	for _, path := range []string{"/make", "/setup"} {
		b.press(path, url.Values{"name": {"alice"}, "secret": {pass}, "again": {pass}})
	}
	if _, err := os.Stat(b.Record); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a key was made at a CYFR elsewhere (%v)", err)
	}
	if page := b.get("/").Body.String(); !strings.Contains(page, "This box makes its key") {
		t.Fatalf("the refusal does not say where the key is made:\n%s", page)
	}
	b.Leave(1)
	b.next(t)
	b.next(t)
	b.openBox(t, localAddress)
	if page := b.answered(t); strings.Contains(page, "This box makes its key") || !strings.Contains(page, `href="/?way=new"`) {
		t.Fatalf("This box does not offer to make the key:\n%s", page)
	}
	drawn := codeShape.FindStringSubmatch(b.press("/passphrase", nil).Body.String())
	if drawn == nil {
		t.Fatal("This box drew no passphrase")
	}
	b.press("/make", url.Values{"secret": {drawn[1]}, "again": {drawn[1]}})
	if _, err := os.Stat(b.Record); err != nil {
		t.Fatalf("This box made no key (%v)", err)
	}
}

// unlockedAs stands in for whether a device's shell is unlocked, by open,
// for the test.
func unlockedAs(t *testing.T, open *atomic.Bool) {
	t.Helper()
	was := unlocked
	unlocked = func(*shell.Shell) bool { return open.Load() }
	t.Cleanup(func() { unlocked = was })
}

// On a box's screen the list is changed only while the box is unlocked,
// and only for another CYFR than the one open and than This box: the
// rail's read says locked while no CYFR's device is unlocked, every lock
// and every unlock telling it. No permission outlives the unlock it rests
// on: a departure from an unlocked CYFR, to Connect or with a second lock
// on its way, leaves the box locked, and that CYFR's Forget is refused
// like any other's.
func TestABoxForgetsOnlyAnotherWhileUnlocked(t *testing.T) {
	const work, other = "https://work.example.com", "https://other.example.com"
	var open atomic.Bool
	unlockedAs(t, &open)
	b := newOnBox(t)
	seed(t, b.Homes, other, shell.ClientRecord{})
	seed(t, b.Homes, work, shell.ClientRecord{})
	refused := func(why, home string) {
		t.Helper()
		b.Forget(home)
		b.quiet(t)
		if _, ok := held(t, b.Homes, home); !ok {
			t.Fatalf("%s: %s was forgotten", why, home)
		}
	}

	b.openBox(t, localAddress)
	if list := b.rail(t, 0); !list.Locked {
		t.Fatalf("a box locked reads %+v", list)
	}
	refused("while the box is locked", other)
	open.Store(true)
	if list := b.rail(t, 0); list.Locked {
		t.Fatalf("a box unlocked reads %+v", list)
	}
	refused("This box", localAddress)
	seen := b.rail(t, 0).Seq
	b.Lock("Locked.")
	b.next(t)
	if list := b.rail(t, seen); list.Seq == seen {
		t.Fatal("the rail did not hear the lock")
	}

	// The CYFR open, unlocked.
	b.Leave(1)
	b.next(t)
	b.next(t)
	selectWork := func() {
		t.Helper()
		done := b.connect(t, "/bootstrap/connect", map[string]string{"address": work, "kept": "true"})
		b.next(t)
		b.ready(work)
		answered(t, done)
		b.opened(t, work)
	}
	selectWork()
	refused("the CYFR open", work)

	// Left for Connect, from unlocked: the chooser's state read, nothing
	// confirmed, the box locked.
	b.Leave(2)
	b.next(t)
	b.next(t)
	open.Store(false)
	b.post(t, "/bootstrap/state", map[string]string{})
	refused("left for Connect", work)

	// Left while a second lock was on its way.
	selectWork()
	open.Store(true)
	b.Leave(3)
	b.Lock("Locked.")
	open.Store(false)
	for range 3 {
		b.next(t)
	}
	refused("left with a second lock on its way", work)

	// Another CYFR, the box unlocked at the CYFR open: forgotten.
	selectWork()
	open.Store(true)
	b.Forget(other)
	if rec, ok := held(t, b.Homes, other); ok {
		t.Fatalf("with the box unlocked %s is still %+v", other, rec)
	}
	b.quiet(t)
}

// A box's selections start locked and nothing late of one publishes: This
// box opened shows the device's own page, unlocked by nothing and handing
// no ticket on; a press answered after a lock opens nothing; and its
// setup token is read only at the device's first hello, never at the
// press. A CYFR elsewhere gets nothing of the box's folder: no work begun
// for it, no setup token, and the folder read for its account service alone,
// each such reading ended.
func TestABoxsSelectionsStartLockedAndGiveACYFRElsewhereNothing(t *testing.T) {
	b := newOnBox(t)
	b.openBox(t, localAddress)
	if page := b.answered(t); b.sh.Unlocked() || strings.Contains(page, "data-to=") {
		t.Fatalf("This box opened unlocked, or handed a ticket on:\n%s", page)
	}
	if n := b.tokens.Load(); n != 0 {
		t.Fatalf("This box's press read its setup token %d times", n)
	}
	// A press waits on no CYFR: with its CYFR never answering, This box
	// opens all the same.
	b.hangs.Store(true)
	b.Leave(1)
	b.next(t)
	b.next(t)
	b.openBox(t, localAddress)
	b.hangs.Store(false)
	b.Leave(2)
	b.next(t)
	b.next(t)

	done := b.connect(t, "/bootstrap/box", map[string]string{})
	b.next(t)
	b.Lock("Locked.")
	b.next(t)
	b.ready(localAddress)
	if got := answered(t, done); got.Next != "" {
		t.Fatalf("a press answered after a lock opened: %+v", got)
	}
	b.quiet(t)

	var readings []*shell.Work
	read := b.Local
	b.Local = func(project string) (Local, error) {
		l, err := read(project)
		readings = append(readings, l.Work)
		return l, err
	}
	token, _ := b.broughtBy()
	done = b.connect(t, "/bootstrap/connect", map[string]string{"address": "https://work.example.com"})
	if m := b.next(t); m.Type != TypeHome || *token != "" {
		t.Fatalf("a CYFR elsewhere was proposed %+v, its first hello bringing %q", m, *token)
	}
	b.ready("https://work.example.com")
	answered(t, done)
	b.opened(t, "https://work.example.com")
	b.Service.mu.Lock()
	here := b.here
	b.Service.mu.Unlock()
	kept := slices.ContainsFunc(readings, func(w *shell.Work) bool { return w.Context().Err() == nil })
	if here != nil || kept || b.tokens.Load() != 0 {
		t.Fatalf("a CYFR elsewhere got the box's folder: its work %v, a reading kept %v, %d setup tokens", here, kept, b.tokens.Load())
	}
}

// What This box's selection begins is that selection's own: its Work lasts
// through a lock, which keeps that CYFR, and ends as the box leaves it, as a selection of it that does not open ends (a
// lock before main answered), and as the service ends, while the service,
// its listener and the watches above it, goes on to open This box again.
func TestThisBoxsWorkEndsWithItsSelection(t *testing.T) {
	b := newOnBox(t)
	var mu sync.Mutex
	var readings []*shell.Work
	local := b.Local
	b.Local = func(project string) (Local, error) {
		l, err := local(project)
		mu.Lock()
		readings = append(readings, l.Work)
		mu.Unlock()
		return l, err
	}
	// ends is every work begun for the box's folder so far ended.
	ends := func(what string) {
		t.Helper()
		mu.Lock()
		defer mu.Unlock()
		for _, w := range readings {
			select {
			case <-w.Context().Done():
			case <-time.After(5 * time.Second):
				t.Fatalf("This box's work outlived %s", what)
			}
		}
	}
	lives := func(what string, w *shell.Work) {
		t.Helper()
		if w.Context().Err() != nil {
			t.Fatalf("This box's work ended %s", what)
		}
	}

	b.openBox(t, localAddress)
	w := b.here.Work
	lives("while it is open", w)
	b.Lock("Locked.")
	b.next(t)
	lives("at a lock, which keeps the CYFR open", w)
	b.Leave(1)
	b.next(t)
	b.next(t)
	ends("the departure from it")

	done := b.connect(t, "/bootstrap/box", map[string]string{})
	if m := b.next(t); m.Type != TypeHome {
		t.Fatalf("This box proposed %+v", m)
	}
	b.Lock("Locked.")
	if got := answered(t, done); got.Error == "" {
		t.Fatalf("a selection a lock cut short answered %+v", got)
	}
	b.next(t)
	ends("its selection that did not open")

	b.openBox(t, localAddress)
	lives("while it is open again", b.here.Work)
	b.End()
	ends("the service's end")
}

// A departure in flight is waited for by the service's end: the shell it
// left is still retiring its sessions (held here inside that shell's lock,
// after the hide, where its CYFR's answers are awaited), and End returns
// only once that retirement, and with it the work begun for that CYFR,
// has ended.
func TestTheEndWaitsForADepartureInFlight(t *testing.T) {
	b := newOnBox(t)
	var holding atomic.Bool
	release := make(chan struct{})
	b.Shell = func(c *shell.Config) {
		hide := c.Restart
		c.Restart = func() {
			hide()
			if holding.Load() {
				<-release
			}
		}
	}
	b.openBox(t, localAddress)
	w := b.here.Work
	holding.Store(true)
	left := make(chan struct{})
	go func() {
		b.Leave(1)
		close(left)
	}()
	if m := b.next(t); m.Type != TypeLocked {
		t.Fatalf("the departure said %+v", m)
	}
	ended := make(chan struct{})
	go func() {
		b.End()
		close(ended)
	}()
	select {
	case <-ended:
		t.Fatal("End returned while the CYFR left was still retiring its sessions")
	case <-time.After(300 * time.Millisecond): // sleep-ok: End must still be waiting after a while, which nothing else shows
	}
	close(release)
	select {
	case <-ended:
	case <-time.After(5 * time.Second):
		t.Fatal("End did not return once the departure retired")
	}
	if w.Context().Err() == nil {
		t.Fatal("End returned before the work of the CYFR left ended")
	}
	<-left
}

// Every lock on a box is one step of the service's: the time since the
// last lock ends, and main is told locked through the hide, in one hold,
// so nothing of a selection begun after it is told before its locked; a
// lock from the device's own page (Prism's Lock, at loopback /lock) is
// that same step as the idle lock: each moves the epoch, and a chooser
// request carrying the epoch before it publishes nothing.
func TestEveryLockOnABoxIsOneStep(t *testing.T) {
	b := newOnBox(t)
	marking, release := make(chan struct{}), make(chan struct{})
	var held atomic.Bool
	held.Store(true)
	b.Hide = func(tell func()) {
		b.note("hidden")
		if held.CompareAndSwap(true, false) {
			close(marking)
			<-release
		}
		tell()
	}
	locked := make(chan struct{})
	go func() {
		b.Lock("Locked.")
		close(locked)
	}()
	<-marking
	done := b.connect(t, "/bootstrap/box", map[string]string{"epoch": "1"})
	time.Sleep(200 * time.Millisecond) // sleep-ok: a press must stay unpublished while the lock is told, which nothing else shows
	b.quiet(t)
	close(release)
	<-locked
	if m := b.next(t); m.Type != TypeLocked {
		t.Fatalf("a press begun after the lock was told first: %+v", m)
	}
	if m := b.next(t); m.Type != TypeHome {
		t.Fatalf("the press then proposed %+v", m)
	}
	b.ready(localAddress)
	answered(t, done)
	b.opened(t, localAddress)

	// A CYFR elsewhere open: Prism's Lock and the idle lock alike.
	const work = "https://work.example.com"
	b.Leave(1)
	b.next(t)
	b.next(t)
	sel := b.connect(t, "/bootstrap/connect", map[string]string{"address": work})
	b.next(t)
	b.ready(work)
	answered(t, sel)
	b.opened(t, work)
	for name, lock := range map[string]func(){
		"Prism's Lock":  func() { b.get("/lock") },
		"the idle lock": func() { b.Lock("Locked after five minutes without use.") },
	} {
		before := b.post(t, "/bootstrap/state", map[string]string{}).Epoch
		lock()
		if m := b.next(t); m.Type != TypeLocked || m.Home != work {
			t.Fatalf("%s said %+v", name, m)
		}
		if after := b.post(t, "/bootstrap/state", map[string]string{}).Epoch; after != before+1 {
			t.Fatalf("%s moved the epoch from %d to %d", name, before, after)
		}
		got := b.post(t, "/bootstrap/connect", map[string]string{"address": work, "epoch": strconv.FormatUint(before, 10)})
		if got.Error != lockedSentence {
			t.Fatalf("after %s a request of the epoch before it answered %+v", name, got)
		}
	}
}

// This box is the CYFR its folder names at each reading, never the entry
// made or admitted last: its folder at A, then B, then A again, the rail
// shows A as This box and Forget, the box unlocked at a CYFR elsewhere,
// keeps A and forgets B.
// A list that cannot be read still shows This box; a folder that cannot be
// read protects every entry set up in it.
func TestThisBoxIsWhatItsFolderNamesNow(t *testing.T) {
	const moved = "http://h-xeypbemm44chehc5.localhost:4402"
	var open atomic.Bool
	unlockedAs(t, &open)
	b := newOnBox(t)
	for i, at := range []string{localAddress, moved, localAddress} {
		if i > 0 {
			b.Leave(uint64(i))
			b.next(t)
			b.next(t)
		}
		b.at.Store(at)
		b.openBox(t, at)
	}
	if rail := b.rail(t, 0).CYFRs; rail[0] != (RailCYFR{Home: localAddress, Box: true, Open: true}) {
		t.Fatalf("after A, B, A the rail shows %+v", rail)
	}
	// Unlocked at another CYFR, so that This box is none of the CYFR open.
	const work = "https://work.example.com"
	b.Leave(3)
	b.next(t)
	b.next(t)
	sel := b.connect(t, "/bootstrap/connect", map[string]string{"address": work})
	b.next(t)
	b.ready(work)
	answered(t, sel)
	b.opened(t, work)
	open.Store(true)
	b.Forget(localAddress)
	if _, ok := held(t, b.Homes, localAddress); !ok {
		t.Fatal("This box, as its folder names it now, was forgotten")
	}
	b.unread.Store(true)
	b.Forget(moved)
	if _, ok := held(t, b.Homes, moved); !ok {
		t.Fatal("an entry of a folder that cannot be read was forgotten")
	}
	b.unread.Store(false)
	b.Forget(moved)
	if rec, ok := held(t, b.Homes, moved); ok {
		t.Fatalf("an entry the folder names no more is still %+v", rec)
	}

	if err := os.WriteFile(string(b.Homes), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	got := b.rail(t, 0)
	if got.Error == "" || len(got.CYFRs) != 1 || got.CYFRs[0].Home != localAddress || !got.CYFRs[0].Box {
		t.Fatalf("a list that cannot be read shows %+v", got)
	}
}

// A lock while the device's page that asks a name waits on that CYFR's
// account service (its terms, up to 3 s) is taken at once: the page's read
// holds nothing the lock needs, and the lock ends it.
func TestALockDuringThePageThatAsksANameIsTakenAtOnce(t *testing.T) {
	b := newOnBox(t)
	b.openBox(t, localAddress)
	b.answered(t)
	drawn := codeShape.FindStringSubmatch(b.press("/passphrase", nil).Body.String())
	if drawn == nil {
		t.Fatal("no passphrase drawn")
	}
	b.press("/make", url.Values{"secret": {drawn[1]}, "again": {drawn[1]}})
	b.Leave(1)
	b.next(t)
	b.next(t)
	asked := make(chan struct{})
	var once sync.Once
	b.Client = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		once.Do(func() { close(asked) })
		<-r.Context().Done()
		return nil, r.Context().Err()
	})}
	const work = "https://work.example.com"
	done := b.connect(t, "/bootstrap/connect", map[string]string{"address": work})
	b.next(t)
	b.ready(work)
	answered(t, done)
	b.opened(t, work)
	read := make(chan struct{})
	go func() {
		b.get("/?way=" + shell.WayNew)
		close(read)
	}()
	<-asked
	b.said()
	start := time.Now()
	b.Lock("Locked.")
	if took := time.Since(start); took > 500*time.Millisecond || b.said() != "hidden, locked" {
		t.Fatalf("a lock during the page's wait took %v", took)
	}
	select {
	case <-read:
	case <-time.After(time.Second):
		t.Fatal("the page went on waiting after the lock")
	}
}

// The passphrase a setup showed is the run's: This box left and opened again
// in the same run shows the setup the same one, and a new run of the screen
// keeps nothing of it.
func TestASetupLeftAndComeBackToInOneRunKeepsItsPassphrase(t *testing.T) {
	b := newOnBox(t)
	open := func(b *onBox) string {
		t.Helper()
		b.openBox(t, localAddress)
		b.Service.mu.Lock()
		sh := b.sh
		b.Service.mu.Unlock()
		return sh.View().Passphrase
	}
	p := open(b)
	if p == "" {
		t.Fatal("the setup shows no passphrase")
	}
	b.Leave(1)
	b.next(t)
	b.next(t)
	if again := open(b); again != p {
		t.Fatalf("the setup come back to in the same run shows %q, not %q", again, p)
	}
	b.End()
	b.next(t)
	next := newOnBox(t)
	next.Homes, next.Record = b.Homes, b.Record
	if other := open(next); other == p || other == "" {
		t.Fatalf("a new run shows %q", other)
	}
}

// A box's screen left open at a CYFR reached by its link, which that CYFR
// lets in no more, as after a restore, shows this computer's request on the
// device's lock page, the same one a new press shows, once the link is
// silent; let in again, the page asks for the passphrase.
func TestAnOpenBoxShowsItsRequestOnceItsCYFRNoLongerLetsItIn(t *testing.T) {
	const phrase = "abandon ability able about above absent"
	b := newOnBox(t)
	la := linkedOn(t, b.app)
	rec, err := holder.NewSoftware([]byte(phrase))
	if err != nil {
		t.Fatal(err)
	}
	rec.Identifier, rec.Directory = identifierOf("ada"), account.DefaultDirectory
	if err := rec.Save(la.Record); err != nil {
		t.Fatal(err)
	}
	home, _ := la.openLinked(t)
	request := la.requestOf(t, home)

	la.in.Store(false)
	la.stub.CloseClientConnections() // as the restore ends every one
	la.press("/unlock", url.Values{"secret": {phrase}})
	page := ""
	for deadline := time.Now().Add(10 * time.Second); !strings.Contains(page, request); time.Sleep(10 * time.Millisecond) { // sleep-ok: the page's next reading
		if page = la.get("/").Body.String(); time.Now().After(deadline) {
			t.Fatalf("the open screen never showed its request:\n%s", page)
		}
	}
	la.in.Store(true)
	for deadline := time.Now().Add(10 * time.Second); !strings.Contains(page, `action="/unlock"`); time.Sleep(10 * time.Millisecond) { // sleep-ok: the page's next reading
		if page = la.get("/").Body.String(); time.Now().After(deadline) {
			t.Fatalf("let in again, the page does not ask for the passphrase:\n%s", page)
		}
	}
}

// The device's pages on a box's screen draw in the console's look too, at
// the sizes a finger needs, and neither style of the device's pages breaks
// an @name at its hyphen.
func TestABoxsPagesDrawInTheConsolesLook(t *testing.T) {
	b := newOnBox(t)
	b.openBox(t, localAddress)
	b.answered(t)
	w := b.get("/")
	if !strings.Contains(w.Body.String(), "<style>"+screenStyle+"</style>") ||
		!strings.Contains(w.Header().Get("Content-Security-Policy"), "style-src "+hash(screenStyle)+";") {
		t.Errorf("This box's page is not drawn in the screen's style, or its policy does not allow it by its hash:\n%s", w.Body)
	}
	for name, style := range map[string]string{"the app's": deviceStyle, "the screen's": screenStyle} {
		if !strings.HasPrefix(style, strings.TrimSuffix(tokens, "\n")+"\n") || !strings.Contains(style, "\n.handle{white-space:nowrap}") {
			t.Errorf("%s style of the device's pages does not start with the token file, or breaks an @name", name)
		}
	}
}
