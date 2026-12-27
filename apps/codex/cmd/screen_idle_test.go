//go:build linux

// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/idle"
	"github.com/cyfr/codex/internal/idle/idletest"
	"github.com/cyfr/codex/internal/shell"
)

// screenCompositor is the compositor of this test's screen, which its
// subprocesses find as the screen's shell does.
func screenCompositor(t *testing.T, o idletest.Options) *idletest.Compositor {
	t.Helper()
	c := idletest.Start(t, o)
	t.Setenv("WAYLAND_DISPLAY", c.Socket)
	return c
}

// screenPrograms puts stand-ins of the screen's programs first on PATH.
func screenPrograms(t *testing.T, scripts map[string]string) {
	t.Helper()
	bin := t.TempDir()
	for name, script := range scripts {
		if err := os.WriteFile(filepath.Join(bin, name), []byte("#!/bin/sh\n"+script+"\n"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", bin+":/usr/bin:/bin")
	// The folder's readings are setup's work's, and reach this docker too.
	workSeesDocker(t, t.TempDir())
}

// swayidleSays begins a stand-in swayidle: said speaks as swayidle 1.9
// does with -d (its time, its source line, what it says).
const swayidleSays = `said() { echo "2026-11-22 06:48:52 - [Line 219] $*" >&2; }
`

// swayidleHears is a swayidle that subscribed to sleep and answers.
// sleep-ok: the stand-in runs on until its watch stops it.
const swayidleHears = swayidleSays + `trap 'said "Got SIGUSR1"' USR1
said "Got sleep lock: 12"
while :; do /bin/sleep 0.1; done`

// swayidleNeverAnswers is a swayidle that says it holds its sleep lock
// and never comes to answer, as one stopped before its event loop.
// sleep-ok: the stand-in runs on until its watch stops it.
const swayidleNeverAnswers = swayidleSays + `trap '' USR1
said "Got sleep lock: 12"
while :; do /bin/sleep 0.1; done`

// swayidleGoesOnAsking is a swayidle that takes its sleep lock again and
// again and never answers. The watches ask it anew at each, and its time to
// answer begins anew with that, so it neither works nor is ever the one lost:
// whatever else ends is what the watches lose.
// sleep-ok: the stand-in runs on until its watch stops it.
const swayidleGoesOnAsking = swayidleSays + `trap '' USR1
while :; do said "Got sleep lock: 12"; /bin/sleep 0.1; done`

// swayidleAnswersThen is a swayidle that subscribed, answered once, and
// then does as the rest of the script says, answering no more.
// sleep-ok: the stand-in waits for its question.
const swayidleAnswersThen = swayidleSays + `answered=
trap 'said "Got SIGUSR1"; answered=1' USR1
said "Got sleep lock: 12"
while [ -z "$answered" ]; do /bin/sleep 0.05; done
trap '' USR1
`

// swayidleHearsNothing is swayidle where it cannot subscribe: it says so,
// answers, and runs on all the same.
// sleep-ok: the stand-in runs on until its watch stops it.
const swayidleHearsNothing = swayidleSays + `trap 'said "Got SIGUSR1"' USR1
said "Failed to open D-Bus connection: No such file or directory"
said "Failed to add D-Bus signal match : sleep: Invalid argument"
said "Enable idle timeouts"
while :; do /bin/sleep 0.1; done`

// quietScreen is the screen's programs, each running, with swayidle
// hearing sleep.
func quietScreen() map[string]string {
	return map[string]string{
		"pkill": "exit 0",
		// No screen's test asks this machine's Docker.
		"docker":        "exit 1",
		"wvkbd-mobintl": "exec /bin/sleep 600", // sleep-ok: a stand-in child that runs until the shell ends it
		"swayidle":      swayidleHears,
	}
}

func lockedWith(t *testing.T, locks <-chan string, want string) {
	t.Helper()
	select {
	case why := <-locks:
		if why != want {
			t.Fatalf("locked saying %q, want %q", why, want)
		}
	case <-time.After(10 * time.Second):
		t.Fatalf("the screen did not lock (%q)", want)
	}
}

// watched is screen watches kept as the screen's shell keeps them, with
// each change of Unwatched and each lock heard.
type watched struct {
	*screenWatches
	changes chan string
	locks   chan string
	// openAtLock is whether the last lock found the gate open.
	openAtLock atomic.Bool
}

func startWatches(t *testing.T, after time.Duration) *watched {
	t.Helper()
	return startWatchesBy(t, after, screenClocks)
}

func startWatchesBy(t *testing.T, after time.Duration, clocks func() (boot, monotonic time.Duration, err error)) *watched {
	t.Helper()
	w := &watched{changes: make(chan string, 32), locks: make(chan string, 32)}
	w.screenWatches = newScreenWatches(after, func(why string) { w.changes <- why })
	w.clocks = clocks
	w.lock = func(why string) {
		if why == "" && w.Unwatched() == "" {
			t.Error("a loss locked before it was published, so an unlock could follow that lock")
		}
		w.openAtLock.Store(w.Unwatched() == "")
		w.locks <- why
	}
	ctx, cancel := context.WithCancel(t.Context())
	kept := make(chan struct{})
	go func() {
		defer close(kept)
		w.keep(ctx)
	}()
	t.Cleanup(func() {
		cancel()
		<-kept
	})
	return w
}

func (w *watched) becomes(t *testing.T, want string) {
	t.Helper()
	select {
	case why := <-w.changes:
		if why != want {
			t.Fatalf("the screen became %q, want %q", why, want)
		}
	case <-time.After(idle.CheckEvery + 3*idle.AnswerWithin):
		t.Fatalf("the screen never became %q", want)
	}
}

// A page that holds the compositor awake, as one playing a video a tap
// started does, does not hold the screen's lock off.
func TestScreenWatch_LocksWhateverHoldsTheScreenAwake(t *testing.T) {
	screenCompositor(t, idletest.Options{Inhibited: true})
	screenPrograms(t, quietScreen())
	w := startWatches(t, 20*time.Millisecond)
	lockedWith(t, w.locks, idleLocked)
}

// A suspend locks, through the one command swayidle was given and no
// configuration can replace, and the screen may be unlocked again only
// once swayidle holds the next sleep's lock and has answered again.
func TestScreenWatch_ASuspendLocks(t *testing.T) {
	screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	// swayidle's order at a sleep (main.c prepare_for_sleep): the command,
	// the lock's release, and the next lock at the waking.
	// sleep-ok: the stand-in's sleep, then it runs on until its watch stops it.
	programs["swayidle"] = swayidleSays + `[ "$1 $2 $3 $4 $5" = "-d -w -C /dev/null before-sleep" ] && [ "$#" = 6 ] || exit 64
answered=
trap 'said "Got SIGUSR1"; answered=1' USR1
said "Got sleep lock: 12"
while [ -z "$answered" ]; do /bin/sleep 0.05; done
sh -c "$6"
said "Releasing inhibitor lock 12"
/bin/sleep 0.5
said "Got sleep lock: 13"
while :; do /bin/sleep 0.1; done`
	screenPrograms(t, programs)
	w := startWatches(t, time.Hour)
	w.becomes(t, "")
	lockedWith(t, w.locks, suspendLocked)
	w.becomes(t, sleepUnwatched)
	w.becomes(t, "")
}

// swayidle running with no subscription to sleep is no watch: the screen
// is never unlockable with it, and locks.
func TestScreenWatch_RunningWithNoSubscriptionPermitsNoUnlock(t *testing.T) {
	screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	programs["swayidle"] = swayidleHearsNothing
	screenPrograms(t, programs)
	w := startWatches(t, time.Hour)
	w.becomes(t, sleepUnwatched)
	lockedWith(t, w.locks, "")
	select {
	case <-w.Settled():
	default:
		t.Fatal("the failure did not settle the screen's first page")
	}
}

// A try that fails as the last one did locks nothing: the screen is
// locked and says why already, and every lock hides it (shell.Shell.Lock),
// so a box that cannot be watched would be hidden again each second.
// Across three tries a watch that cannot start, and a keyboard that ends
// each time it starts, lock once.
func TestScreenWatch_ATryThatFailsAsTheLastLocksNothing(t *testing.T) {
	for name, c := range map[string]struct {
		swayidle, keyboard, want string
	}{
		"swayidle exiting":     {"exit 42", "", sleepUnwatched},
		"a keyboard that ends": {swayidleGoesOnAsking, "exit 3", keyboardGone},
	} {
		t.Run(name, func(t *testing.T) {
			screenCompositor(t, idletest.Options{})
			programs := quietScreen()
			programs["swayidle"] = c.swayidle
			if c.keyboard != "" {
				programs["wvkbd-mobintl"] = c.keyboard
			}
			screenPrograms(t, programs)
			w := startWatches(t, time.Hour)
			w.becomes(t, c.want)
			lockedWith(t, w.locks, "")
			time.Sleep(3*watchesAgain + 500*time.Millisecond) // sleep-ok: three of the shell's own waits before it tries again
			if n := len(w.locks); n != 0 {
				t.Fatalf("three more tries that failed alike locked %d more times", n)
			}
		})
	}
}

// A watch that stops showing that it works is lost, which locks: a
// compositor that stops answering, and a swayidle that runs on saying
// nothing.
func TestScreenWatch_AWatchNoLongerKnownToWorkLocks(t *testing.T) {
	t.Run("the compositor stops answering", func(t *testing.T) {
		c := screenCompositor(t, idletest.Options{})
		screenPrograms(t, quietScreen())
		w := startWatches(t, time.Hour)
		w.becomes(t, "")
		c.Freeze()
		w.becomes(t, idleUnwatched)
		lockedWith(t, w.locks, "")
	})
	t.Run("swayidle stops answering", func(t *testing.T) {
		screenCompositor(t, idletest.Options{})
		programs := quietScreen()
		// sleep-ok: the stand-in runs on, answering nothing, until stopped.
		programs["swayidle"] = swayidleAnswersThen + `while :; do /bin/sleep 0.1; done`
		screenPrograms(t, programs)
		w := startWatches(t, time.Hour)
		w.becomes(t, "")
		w.becomes(t, sleepUnwatched)
		lockedWith(t, w.locks, "")
	})
}

// The lock got is no answer: a swayidle that says it holds one and never
// answers permits no unlock, at the start, at the waking, or where it took
// another without saying that it let the last go.
func TestScreenWatch_ALockGotPermitsNoUnlockUntilAnAnswer(t *testing.T) {
	t.Run("at the start", func(t *testing.T) {
		screenCompositor(t, idletest.Options{})
		programs := quietScreen()
		programs["swayidle"] = swayidleNeverAnswers
		screenPrograms(t, programs)
		w := startWatches(t, time.Hour)
		w.becomes(t, sleepUnwatched) // its first change, so it was never ""
		lockedWith(t, w.locks, "")
	})
	for name, again := range map[string]string{
		"at the waking": `said "Releasing inhibitor lock 12"
said "Got sleep lock: 13"`,
		"another taken, none let go": `said "Got sleep lock: 13"`,
	} {
		t.Run(name, func(t *testing.T) {
			screenCompositor(t, idletest.Options{})
			programs := quietScreen()
			// The first swayidle does as the case says; the watches' next
			// one marks its start and says nothing until stopped.
			// sleep-ok: the stand-ins run on, answering nothing, until stopped.
			starts := filepath.Join(t.TempDir(), "starts")
			programs["swayidle"] = "if [ -e '" + starts + "' ]; then echo again >> '" + starts + "'; exec /bin/sleep 600; fi\n" +
				"echo first > '" + starts + "'\n" + swayidleAnswersThen + again + "\nwhile :; do /bin/sleep 0.1; done"
			screenPrograms(t, programs)
			w := startWatches(t, time.Hour)
			w.becomes(t, "")
			w.becomes(t, sleepUnwatched)
			lockedWith(t, w.locks, suspendLocked)
			// The question's deadline finds the screen locked for it and
			// saying so already: it locks, and so hides, nothing more. The
			// watches, lost at that deadline, start again a while after it
			// (watchesAgain): once the next swayidle has begun, all the
			// deadline did is in, and that swayidle says nothing to follow.
			for deadline := time.Now().Add(idle.AnswerWithin + watchesTick + watchesAgain + 5*time.Second); ; {
				if raw, _ := os.ReadFile(starts); strings.Contains(string(raw), "again") {
					break
				}
				if time.Now().After(deadline) {
					t.Fatal("the watches never started again after the question's deadline")
				}
				time.Sleep(20 * time.Millisecond) // sleep-ok: polls an observable condition
			}
			select {
			case why := <-w.changes:
				t.Fatalf("it became %q on a lock got and no answer", why)
			case why := <-w.locks:
				t.Fatalf("the deadline locked again (%q), the screen locked for it already", why)
			default:
			}
		})
	}
}

// A sleep nothing reported, as with logind gone while the bus and swayidle
// stay up, locks on the first tick after waking, the gate closed first,
// and the watches start again: one the monotonic clock stood still in, and
// one it ran on through, as suspend to idle may leave it, seen by the
// boot clock alone. Time awake, which both counted, is no sleep.
func TestScreenWatch_ASleepSwayidleDidNotReportLocksOnTheFirstTickAfterWaking(t *testing.T) {
	for name, sleep := range map[string]struct{ boot, monotonic time.Duration }{
		"the monotonic clock stood still": {time.Second, 0},
		"both clocks ran on":              {time.Hour, time.Hour},
	} {
		t.Run(name, func(t *testing.T) {
			screenCompositor(t, idletest.Options{})
			screenPrograms(t, quietScreen())
			var boot, monotonic atomic.Int64
			reads := make(chan int64, 256)
			w := startWatchesBy(t, time.Hour, func() (time.Duration, time.Duration, error) {
				// In screenClocks' order, so time both count between is no sleep.
				b, m := boot.Load(), monotonic.Load()
				select {
				case reads <- b:
				default:
				}
				return time.Duration(b), time.Duration(m), nil
			})
			advance := func(b, m time.Duration) {
				monotonic.Add(int64(m))
				to := boot.Add(int64(b))
				for {
					select {
					case read := <-reads:
						if read == to {
							return
						}
					case <-time.After(10 * time.Second):
						t.Fatal("the watch read no clock")
					}
				}
			}
			w.becomes(t, "")

			// Awake, up to the latest a tick may come.
			advance(idle.AnswerWithin, idle.AnswerWithin)
			advance(watchesTick, watchesTick) // the tick before this one has been acted on
			select {
			case why := <-w.locks:
				t.Fatalf("time awake locked the screen (%q)", why)
			default:
			}

			advance(sleep.boot, sleep.monotonic)
			// That reading was the first tick after the waking.
			select {
			case why := <-w.locks:
				if why != suspendLocked {
					t.Fatalf("locked saying %q, want %q", why, suspendLocked)
				}
			case <-time.After(watchesTick):
				t.Fatal("the first tick after the waking did not lock")
			}
			if w.openAtLock.Load() {
				t.Fatal("the sleep locked with the gate still open")
			}
			w.becomes(t, sleepUnwatched)
			w.becomes(t, "")
		})
	}
}

// screenWatchAfter is set where tests/desktop-proof/screen/idle.sh runs
// TestScreenWatchHelper under a real compositor.
const screenWatchAfter = "CYFR_SCREEN_WATCH_AFTER"

// TestScreenWatchHelper is the screen's watches as a process of their own,
// counting a time short enough to wait for, for that proof to read: each
// lock, and each time the screen became watched or unwatched.
func TestScreenWatchHelper(t *testing.T) {
	if os.Getenv(screenWatchAfter) == "" {
		t.Skip("run by tests/desktop-proof/screen/idle.sh")
	}
	after, err := time.ParseDuration(os.Getenv(screenWatchAfter))
	if err != nil {
		t.Fatal(err)
	}
	w := newScreenWatches(after, func(why string) {
		if why == "" {
			fmt.Println("watching")
		} else {
			fmt.Println("unwatched: " + why)
		}
	})
	w.lock = func(why string) { fmt.Println("locked: " + why) }
	w.keep(t.Context())
}

// runningScreen is the screen's shell running until the test ends, its
// page read as the screen's own browser reads it.
type runningScreen struct {
	t     *testing.T
	ended chan error
	done  chan struct{}
	// app is the CYFR app's main process, the shell's browser.
	app *appSide
	// address is where this test's own listener serves the pages.
	address func() string
	// offered is whether a page read meanwhile offered the screen's use.
	offered bool
	// readyURL is the chooser's address ready named, and ready the whole
	// message.
	readyURL string
	ready    map[string]any
}

// watchedPage is what a watched screen shows in these tests, whose CYFR
// answers nothing.
const watchedPage = "CYFR is starting"

func startScreen(t *testing.T) *runningScreen {
	t.Helper()
	if err := os.MkdirAll(screenDir, 0o700); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	listen, address := ownListener()
	app, in, out := newAppSide(t)
	s := &runningScreen{t: t, ended: make(chan error, 1), done: make(chan struct{}), address: address, app: app}
	go func() {
		defer close(s.done)
		s.ended <- runScreenShell(ctx, listen, in, out)
	}()
	t.Cleanup(func() {
		// A connection the client opened and never sent on is no idle
		// one to the shell's Shutdown until it is five seconds old: the
		// client lets its connections go first.
		http.DefaultClient.CloseIdleConnections()
		cancel()
		<-s.done
	})
	ready := app.until("ready")
	s.readyURL, _ = ready["url"].(string)
	s.ready = ready
	s.openBox(ready)
	return s
}

// openBox opens This box as main and its chooser do after ready: the
// chooser's press of This box, its run token main's header, again until a
// lock no longer cuts it, each proposal answered home-ready, until opened.
func (s *runningScreen) openBox(ready map[string]any) map[string]any {
	s.t.Helper()
	_, token, _ := strings.Cut(ready["url"].(string), "#token=")
	chooser := func(path string, body string) (string, uint64) {
		req, err := http.NewRequest(http.MethodPost, "http://"+s.address()+path, strings.NewReader(body))
		if err != nil {
			s.t.Fatal(err)
		}
		req.Host = shell.Listen
		req.Header.Set("Origin", shell.Origin)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set(desktop.RunHeader, token)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			return "", 0
		}
		defer resp.Body.Close()
		var a struct {
			Next  string `json:"next"`
			Epoch uint64 `json:"epoch"`
		}
		_ = json.NewDecoder(resp.Body).Decode(&a)
		return a.Next, a.Epoch
	}
	for deadline := time.Now().Add(15 * time.Second); time.Now().Before(deadline); {
		_, epoch := chooser("/bootstrap/state", "{}")
		pressed := make(chan string, 1)
		go func() { next, _ := chooser("/bootstrap/box", fmt.Sprintf(`{"epoch":%d}`, epoch)); pressed <- next }()
		var home map[string]any
		for waiting := pressed; ; {
			select {
			case m := <-s.app.said:
				switch {
				case m["type"] == "home":
					home = m
					s.app.send(fmt.Sprintf(`{"version":2,"type":"home-ready","home":%q,"attempt":%v}`, m["home"], m["attempt"]))
				case m["type"] == "opened" && home != nil && m["home"] == home["home"]:
					if waiting != nil {
						<-waiting
					}
					return home
				}
				continue
			case next := <-waiting:
				if next == "/" {
					// Opened: its message is on its way.
					waiting = nil
					continue
				}
			case <-time.After(10 * time.Second):
				s.t.Fatal("This box's press answered nothing")
			}
			break
		}
	}
	s.t.Fatal("This box never opened")
	return nil
}

// ask sends what the screen's own browser sends to the shell's one
// address, to this test's listener in its place.
func (s *runningScreen) ask(method, path string, form url.Values) (*http.Response, error) {
	req, err := http.NewRequest(method, "http://"+s.address()+path, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	req.Host = shell.Listen
	if form != nil {
		req.Header.Set("Origin", shell.Origin)
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	return http.DefaultClient.Do(req)
}

// shows waits for the shell's own page to show want, the shell running.
func (s *runningScreen) shows(want string) string {
	s.t.Helper()
	page := ""
	// sleep-ok: polls the shell's page, which changes as the watches do.
	for deadline := time.Now().Add(idle.CheckEvery + 4*idle.AnswerWithin); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
		select {
		case err := <-s.ended:
			s.t.Fatalf("the shell ended where it must stay locked and say why: %v", err)
		default:
		}
		resp, err := s.ask(http.MethodGet, "/", nil)
		if err != nil {
			continue
		}
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		page = html.UnescapeString(string(raw))
		s.offered = s.offered || strings.Contains(page, watchedPage)
		if strings.Contains(page, want) {
			return page
		}
	}
	s.t.Fatalf("the screen's page never showed %q:\n%s", want, page)
	return ""
}

// staysLockedSaying is the shell running on, locked, with why on its own
// page and no way there to unlock, a forged unlock included.
func (s *runningScreen) staysLockedSaying(why string) {
	s.t.Helper()
	page := s.shows(why)
	if strings.Contains(page, `action="/unlock"`) || strings.Contains(page, `action="/setup"`) || !strings.Contains(page, `http-equiv="refresh"`) {
		s.t.Fatalf("a screen that cannot watch offers a way to unlock, or keeps its page:\n%s", page)
	}
	resp, err := s.ask(http.MethodPost, "/unlock", url.Values{"secret": {"135790"}})
	if err != nil {
		s.t.Fatal(err)
	}
	resp.Body.Close()
	s.shows(why)
}

// The screen's shell counts its five minutes from input alone, and when it
// can count them no longer it stays, locked, and says so.
func TestScreenShell_CountsFiveMinutesOfInputAloneAndStaysLockedWithoutThem(t *testing.T) {
	screenProject(t)
	compositor := screenCompositor(t, idletest.Options{})
	screenPrograms(t, quietScreen())
	s := startScreen(t)
	select {
	case asked := <-compositor.Asked:
		if !asked.InputOnly || asked.After != 5*time.Minute {
			t.Fatalf("the screen asked for %+v, want five minutes of input alone", asked)
		}
	case err := <-s.ended:
		t.Fatalf("the shell ended before it asked: %v", err)
	case <-time.After(10 * time.Second):
		t.Fatal("the screen never asked the compositor to count input alone")
	}
	s.shows(watchedPage)
	compositor.Stop()
	s.staysLockedSaying(idleUnwatched)
}

// A screen that cannot start its watches stays locked, for as long as that
// lasts, with one sentence saying why on its own page.
func TestScreenShell_AWatchThatCannotStartShowsWhy(t *testing.T) {
	for name, c := range map[string]struct {
		compositor idletest.Options
		swayidle   string
		want       string
	}{
		"a compositor that cannot count input alone": {idletest.Options{Version: 1}, swayidleHears, idleUnwatched},
		"swayidle running with no subscription":      {idletest.Options{}, swayidleHearsNothing, sleepUnwatched},
		"swayidle with a lock and no answer":         {idletest.Options{}, swayidleNeverAnswers, sleepUnwatched},
		"swayidle exiting":                           {idletest.Options{}, "exit 42", sleepUnwatched},
		"no swayidle":                                {idletest.Options{}, "", sleepUnwatched},
		"no keyboard":                                {idletest.Options{}, swayidleHears, keyboardGone},
		"a keyboard that ends":                       {idletest.Options{}, swayidleGoesOnAsking, keyboardGone},
	} {
		t.Run(name, func(t *testing.T) {
			screenProject(t)
			screenCompositor(t, c.compositor)
			programs := quietScreen()
			programs["swayidle"] = c.swayidle
			if c.swayidle == "" {
				delete(programs, "swayidle")
			}
			switch name {
			case "no keyboard":
				delete(programs, "wvkbd-mobintl")
			case "a keyboard that ends":
				programs["wvkbd-mobintl"] = "exit 3"
			}
			screenPrograms(t, programs)
			if c.swayidle == "" || name == "no keyboard" {
				// The stand-ins name their programs whole: this PATH holds
				// them and no swayidle of the machine's.
				bin, _, _ := strings.Cut(os.Getenv("PATH"), ":")
				t.Setenv("PATH", bin)
			}
			s := startScreen(t)
			s.staysLockedSaying(c.want)
			// Through a second try, as through the first.
			time.Sleep(watchesAgain + 200*time.Millisecond) // sleep-ok: the shell's own wait before it tries again
			s.staysLockedSaying(c.want)
			if s.offered {
				t.Fatal("a screen that could not start its watches offered its use meanwhile")
			}
		})
	}
}

// A watch that starts working again gives the screen back its page.
// The box's screen is ready with the rail's address and the update card's,
// as the app on a desktop is.
func TestScreenShell_IsReadyWithTheRailAndUpdateCYFR(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	screenPrograms(t, quietScreen())
	s := startScreen(t)
	rail, _ := s.ready["rail"].(string)
	update, _ := s.ready["update"].(string)
	if !strings.HasPrefix(rail, shell.Origin+"/rail/#read=") || !strings.HasPrefix(update, shell.Origin+"/update/#read=") {
		t.Fatalf("the screen was ready with %v", s.ready)
	}
}

func TestScreenShell_WatchesThatWorkAgainShowThePage(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	mended := filepath.Join(t.TempDir(), "mended")
	programs["swayidle"] = "[ -e " + mended + " ] || exit 1\n" + swayidleHears
	screenPrograms(t, programs)
	s := startScreen(t)
	s.staysLockedSaying(sleepUnwatched)
	if err := os.WriteFile(mended, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	s.shows(watchedPage)
}

// A keyboard that ends locks the screen, whose page says so, and is
// started again, after which the screen offers its use again.
func TestScreenShell_AKeyboardThatEndsLocksAndStartsAgain(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	once := filepath.Join(t.TempDir(), "once")
	// sleep-ok: the second keyboard runs until the shell ends it
	programs["wvkbd-mobintl"] = "[ -e " + once + " ] && exec /bin/sleep 600\n: >" + once + "\n/bin/sleep 1.5\nexit 3"
	screenPrograms(t, programs)
	s := startScreen(t)
	s.shows(watchedPage)
	s.staysLockedSaying(keyboardGone)
	s.shows(watchedPage)
}

// A watch lost and found again leaves the keyboard as it ran: it is
// started once, and again only when it ends itself.
func TestScreenShell_AWatchLostLeavesTheKeyboardRunning(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	seen := t.TempDir()
	mended, started := filepath.Join(seen, "mended"), filepath.Join(seen, "started")
	programs["swayidle"] = "[ -e " + mended + " ] || exit 1\n" + swayidleHears
	// sleep-ok: a stand-in child that runs until the shell ends it
	programs["wvkbd-mobintl"] = "echo $$ >>" + started + "\nexec /bin/sleep 600"
	screenPrograms(t, programs)
	s := startScreen(t)
	s.staysLockedSaying(sleepUnwatched)
	// sleep-ok: two more tries of the watches, each a loss
	time.Sleep(2*watchesAgain + 200*time.Millisecond)
	if err := os.WriteFile(mended, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	s.shows(watchedPage)
	if raw, _ := os.ReadFile(started); strings.Count(string(raw), "\n") != 1 {
		t.Fatalf("the keyboard was started %d times", strings.Count(string(raw), "\n"))
	}
}

// A keyboard killed after a watch was lost and found again locks the
// screen all the same, whose page says so, and is started again.
func TestScreenShell_AKeyboardKilledAfterAWatchLostLocks(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	seen := t.TempDir()
	mended, started := filepath.Join(seen, "mended"), filepath.Join(seen, "started")
	programs["swayidle"] = "[ -e " + mended + " ] || exit 1\n" + swayidleHears
	// sleep-ok: a stand-in child that runs until the shell ends it
	programs["wvkbd-mobintl"] = "echo $$ >>" + started + "\nexec /bin/sleep 600"
	screenPrograms(t, programs)
	s := startScreen(t)
	s.staysLockedSaying(sleepUnwatched)
	if err := os.WriteFile(mended, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	s.shows(watchedPage)
	raw, _ := os.ReadFile(started)
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil {
		t.Fatalf("the keyboard's pid %q", raw)
	}
	if err := syscall.Kill(pid, syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	s.staysLockedSaying(keyboardGone)
	s.shows(watchedPage)
}

// A keyboard that ends while the screen cannot be watched, between two
// tries of its watches, is a loss all the same: the screen says so, and
// the keyboard is started again.
func TestScreenShell_AKeyboardEndedBetweenWatchesIsALoss(t *testing.T) {
	said, err := os.Create(filepath.Join(t.TempDir(), "stderr"))
	if err != nil {
		t.Fatal(err)
	}
	stderr := os.Stderr
	os.Stderr = said
	t.Cleanup(func() {
		os.Stderr = stderr
		said.Close()
	})
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	started := filepath.Join(t.TempDir(), "started")
	programs["swayidle"] = "exit 1"
	// sleep-ok: a stand-in child that runs until the shell ends it
	programs["wvkbd-mobintl"] = "echo $$ >>" + started + "\nexec /bin/sleep 600"
	screenPrograms(t, programs)
	s := startScreen(t)
	s.staysLockedSaying(sleepUnwatched)
	raw, _ := os.ReadFile(started)
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil {
		t.Fatalf("the keyboard's pid %q", raw)
	}
	if err := syscall.Kill(pid, syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); ; {
		told, _ := os.ReadFile(said.Name())
		again, _ := os.ReadFile(started)
		if strings.Contains(string(told), keyboardGone+" (the on-screen keyboard ended)") && strings.Count(string(again), "\n") == 2 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the keyboard's end was not a loss, or it was not started again:\n%s", told)
		}
		time.Sleep(50 * time.Millisecond) // sleep-ok: polls the shell's own account of its watches
	}
}

// TestScreenShellHelper runs the screen's shell as a process of its own
// for TestScreenShell_AKilledShellLeavesNoChildBehind.
func TestScreenShellHelper(t *testing.T) {
	if os.Getenv("CYFR_SCREEN_SHELL_HELPER") == "" {
		t.Skip("run by TestScreenShell_AKilledShellLeavesNoChildBehind")
	}
	listen, _ := ownListener()
	_ = runScreenShell(context.Background(), listen, os.Stdin, os.Stdout)
}

// A shell killed outright leaves no keyboard or suspend watch behind:
// each ends with it.
func TestScreenShell_AKilledShellLeavesNoChildBehind(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	if err := os.MkdirAll(screenDir, 0o700); err != nil {
		t.Fatal(err)
	}
	bin, pids := t.TempDir(), t.TempDir()
	children := []string{"wvkbd-mobintl", "swayidle"}
	for _, name := range children {
		script := "echo $$ >" + filepath.Join(pids, name) + "\nexec /bin/sleep 60\n"
		if name == "swayidle" {
			script = "echo $$ >" + filepath.Join(pids, name) + "\n" + swayidleHears + "\n"
		}
		if err := os.WriteFile(filepath.Join(bin, name), []byte("#!/bin/sh\n"+script), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(bin, "pkill"), []byte("#!/bin/sh\nexit 1\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	shell := exec.Command(os.Args[0], "-test.run=^TestScreenShellHelper$")
	shell.Env = append(os.Environ(), "CYFR_SCREEN_SHELL_HELPER=1", "PATH="+bin+":/usr/bin:/bin")
	// main's pipe stays open, as main does, until the shell is killed.
	main, err := shell.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer main.Close()
	if err := shell.Start(); err != nil {
		t.Fatal(err)
	}
	var running []int
	for deadline := time.Now().Add(10 * time.Second); len(running) < len(children); {
		if time.Now().After(deadline) {
			_ = shell.Process.Kill()
			t.Fatalf("the shell started %d of its children", len(running))
		}
		running = running[:0]
		for _, name := range children {
			if raw, err := os.ReadFile(filepath.Join(pids, name)); err == nil {
				if pid, err := strconv.Atoi(strings.TrimSpace(string(raw))); err == nil {
					running = append(running, pid)
				}
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	_ = shell.Process.Signal(syscall.SIGKILL)
	_ = shell.Wait()
	deadline := time.Now().Add(3 * time.Second)
	for _, pid := range running {
		for syscall.Kill(pid, 0) == nil {
			if time.Now().After(deadline) {
				_ = syscall.Kill(pid, syscall.SIGKILL)
				t.Fatalf("child %d outlived the killed shell", pid)
			}
			time.Sleep(20 * time.Millisecond)
		}
	}
}

// A folder that names another CYFR than the one This box opened says so
// on its page, sending it nothing, and This box pressed again after the
// departure opens the address it names now.
func TestScreenShell_AChangedFolderIsOpenedAfreshByThisBox(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	screenPrograms(t, quietScreen())
	s := startScreen(t)
	if err := os.WriteFile(".env", []byte("CYFR_BROWSER=none\nCYFR_PORT=4322\n"+testLinkLine), 0o600); err != nil {
		t.Fatal(err)
	}
	s.shows("changed after it was opened here")
	s.app.send(`{"version":2,"type":"leave","id":1}`)
	s.app.until("left")
	if home := s.openBox(map[string]any{"url": s.readyURL}); home["home"] != testPrivateAt+"4322" {
		t.Fatalf("This box pressed again opened %v", home["home"])
	}
}

// The screen shell with the app as its browser: once the keyboard and the
// watches are up it says ready with the chooser's address and the rail's,
// as desktop-serve does; This box's press proposes the CYFR in its folder,
// with no setup token, and main's home-ready is answered opened; a lock
// says locked, naming that CYFR, and proposes nothing more; the end of
// main's pipe ends the shell, whose last lock says ending.
func TestScreenShell_TheAppIsItsBrowser(t *testing.T) {
	screenProject(t)
	compositor := screenCompositor(t, idletest.Options{})
	screenPrograms(t, quietScreen())
	app, in, out := newAppSide(t)
	listen, address := ownListener()
	ended := make(chan error, 1)
	go func() { ended <- runScreenShell(context.Background(), listen, in, out) }()

	ready := app.next("ready")
	if url, _ := ready["url"].(string); !strings.HasPrefix(url, shell.Origin+"/bootstrap/#token=") {
		t.Fatalf("ready named %v", ready["url"])
	}
	if rail, _ := ready["rail"].(string); !strings.HasPrefix(rail, shell.Origin+"/rail/#read=") {
		t.Fatalf("ready named the rail %v", ready["rail"])
	}
	s := &runningScreen{t: t, app: app, address: address}
	home := s.openBox(ready)
	if home["home"] != testPrivateAt+"4321" || home["account"] == "" || home["attempt"] != float64(1) || home["setup"] != nil {
		t.Fatalf("home was %v", home)
	}
	// The idle watch lost: what is on the screen gives way to the page
	// that says why, and nothing is proposed again.
	compositor.Stop()
	if locked := app.next("locked"); locked["home"] != home["home"] {
		t.Fatalf("locked named %v", locked)
	}
	app.reply.Close()
	select {
	case err := <-ended:
		if err != nil {
			t.Fatalf("the end of main's pipe ended the shell with %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the end of main's pipe did not end the shell")
	}
	app.next("ending")
}

// A screen whose listener another program holds ends saying so, and
// writes nothing of the list it shares with the CYFR app.
func TestScreenShell_WritesTheSharedListOnlyHoldingItsListener(t *testing.T) {
	screenProject(t)
	screenPrograms(t, quietScreen())
	listen, _ := ownListener()
	held, err := listen()
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	app, in, out := newAppSide(t)
	_ = app
	err = runScreenShell(t.Context(), listen, in, out)
	if err == nil || !strings.Contains(err.Error(), "another program holds") {
		t.Fatalf("the screen without its listener ended with %v", err)
	}
	if _, err := os.Stat(filepath.Join(os.Getenv("HOME"), ".cyfr", "device", "homes.json")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a screen without its listener wrote the list (%v)", err)
	}
}

// The screen's own end (SIGTERM, SIGINT or SIGHUP, its context's end) is
// its last lock too: it hides, says ending and returns.
func TestScreenShell_ItsOwnEndSaysEnding(t *testing.T) {
	screenProject(t)
	screenCompositor(t, idletest.Options{})
	screenPrograms(t, quietScreen())
	app, in, out := newAppSide(t)
	listen, address := ownListener()
	ctx, cancel := context.WithCancel(context.Background())
	ended := make(chan error, 1)
	go func() { ended <- runScreenShell(ctx, listen, in, out) }()
	s := &runningScreen{t: t, app: app, address: address}
	s.openBox(app.next("ready"))
	cancel()
	app.until("ending")
	select {
	case <-ended:
	case <-time.After(10 * time.Second):
		t.Fatal("the screen's own end did not end it")
	}
}
