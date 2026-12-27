// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"io"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/shell"
)

// The app opens the CYFR of the folder remembered, wherever cyfr's working
// directory is and whatever its environment says, by one reading of the
// folder's own .env: its address, and its account service, an https one
// apart from it, the app's own. Its first hello brings the setup token only while
// that container's log says no one is set up, and no start is asked of the
// engine.
func TestTheAppOpensTheRememberedFoldersCYFR(t *testing.T) {
	for _, c := range []struct {
		name, log, exit string
		busy            bool
		carries         bool
	}{
		{"no one set up", "booting\n" + logNotSetUp, "0", false, true},
		{"someone set up", logNotSetUp + logSetUp, "0", false, false},
		{"set up at the boot", "booting\n", "0", false, false},
		{"a log unread", logNotSetUp, "1", false, false},
		{"another command holds the lock", logNotSetUp, "0", true, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newLocalStack(t)
			cyfr := newListening(t, http.NotFoundHandler())
			s.env(cyfr.port)
			s.runs("c0ffee", s.project, nil, cyfr.port)
			s.answer("logs.out", c.log)
			s.answer("logs.exit", c.exit)
			t.Setenv(directoryVar, "https://launcher.example")
			t.Setenv(setupTokenVar, strings.Repeat("cd", 32))
			t.Setenv("CYFR_PORT", "4999")

			home := testPrivateAt + strconv.Itoa(cyfr.port)
			cyfr.admitting, cyfr.holds = home, s.accounts
			a := newLocalApp(t, s.project, s.accounts)
			if got := a.chooser("/bootstrap/state", nil); got.Home != home || got.Next != "" || got.Error != "" {
				t.Fatalf("the chooser shows %+v", got)
			}
			if s.engine.locks != 0 || len(s.engine.calls) != 0 {
				t.Fatalf("showing the folder took the lock %d times or called docker %v", s.engine.locks, s.engine.calls)
			}
			a.opens(home, home, func() {
				if !c.busy {
					return
				}
				e, err := openEngine(s.project)
				if err != nil {
					t.Fatal(err)
				}
				unlock, err := e.Lock("access browser tailnet")
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(unlock)
			})
			admission, _ := helloOf(t, cyfr)["admission"].(map[string]any)
			if got, carried := admission["setup"]; carried != c.carries || carried && got != testToken {
				t.Fatalf("the first hello's admission is %v", admission)
			}
			if c.carries && !slices.Contains(s.log(), "logs --since "+startedAt+" c0ffee") {
				t.Fatalf("setup was not read from that container since its start: %v", s.log())
			}
			if s.engine.starts != 0 {
				t.Fatalf("the app started the CYFR %d times", s.engine.starts)
			}
		})
	}
}

// The container whose log said no one is set up is the one the token may
// be sent to. Replaced, started again or gone once that was read, at the
// same origin, the first hello is not sent: no connection is made when the
// change came before it, and none carries a request when it came while
// the connection was made.
func TestTheTokensConnectionIsTheContainerRead(t *testing.T) {
	for _, c := range []struct {
		name, words string
		change      func(s localStack, port int)
	}{
		{"replaced", "started again", func(s localStack, port int) { s.runs("dec0de", s.project, nil, port) }},
		{"started again", "started again", func(s localStack, port int) {
			s.runs("c0ffee", s.project, func(c map[string]any) { c["started"] = "2026-10-28T00:09:09Z" }, port)
		}},
		{"gone", "Docker shows no CYFR of", func(s localStack, _ int) { s.stopped() }},
	} {
		for _, when := range []string{"before the dial", "during the dial"} {
			t.Run(c.name+" "+when, func(t *testing.T) {
				s := newLocalStack(t)
				cyfr := newListening(t, http.NotFoundHandler())
				s.env(cyfr.port)
				s.runs("c0ffee", s.project, nil, cyfr.port)
				home := testPrivateAt + strconv.Itoa(cyfr.port)
				var read bool
				var conns, requests int
				standInDial(t, "", nil, func() {
					if read && when == "during the dial" {
						c.change(s, cyfr.port)
					}
				})
				a := newLocalApp(t, s.project, s.accounts)
				got := a.open(home, home, func() {
					s.afterDocker["logs"] = func() {
						read = true
						conns, requests = cyfr.reached()
						if when == "before the dial" {
							c.change(s, cyfr.port)
						}
					}
				})
				if !read {
					t.Fatal("setup was never read")
				}
				noHello(t, cyfr, "the container that was not read")
				now, asked := cyfr.reached()
				if asked != requests || when == "before the dial" && now != conns {
					t.Fatalf("it got %d connections and %d requests", now-conns, asked-requests)
				}
				if got.Next != "" || !strings.Contains(got.Error, c.words) {
					t.Fatalf("Connect answered %+v, and not why", got)
				}
			})
		}
	}
}

// The box's screen reads whether no one is set up from that container's log
// since its start, under the stack's lock, and brings the setup token on an
// added box's first hello only then: the boot's not-set-up line with no
// set-up line after it is open; a set-up line after it, a log with
// neither, one that cannot be read, or a lock another command holds is
// not.
func TestScreenSetupOpen_ReadsCyfrsLog(t *testing.T) {
	token := func(s localStack) string {
		dir, err := os.Getwd()
		if err != nil {
			t.Fatal(err)
		}
		local, err := readLocal(shell.NewWork(t.Context()), dir, "screen")
		if err != nil {
			t.Fatal(err)
		}
		got, _ := local.Shell.SetupToken(t.Context())
		return got
	}
	for _, c := range []struct {
		name, log, exit string
		want            bool
	}{
		{"no one set up", "booting\n" + logNotSetUp, "0", true},
		{"set up since the boot", logNotSetUp + logSetUp, "0", false},
		{"set up at the boot", "booting\n", "0", false},
		{"a log unread", logNotSetUp, "1", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newLocalStack(t)
			s.env(4000)
			s.runs("c0ffee", s.project, nil, 4000)
			s.answer("logs.out", c.log)
			s.answer("logs.exit", c.exit)
			if got := token(s); (got == testToken) != c.want || (got != "" && got != testToken) {
				t.Errorf("token %q, want it %v", got, c.want)
			}
		})
	}
	s := newLocalStack(t)
	s.env(4000)
	s.runs("c0ffee", s.project, nil, 4000)
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("access browser tailnet")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if token(s) != "" {
		t.Error("setup read as open under a lock another command holds")
	}
}

// What setup's work answers of a folder is one line, and has in it what there
// is to say of a server here and nothing else.
func TestALookSaysWhatThereIsOfTheFolder(t *testing.T) {
	s := newLocalStack(t)
	s.env(4000)
	s.runs("c0ffee", s.project, nil, 4000)
	// The end of its input is the work's one cancel.
	in, asks := io.Pipe()
	defer asks.Close()
	var out bytes.Buffer
	if err := runSetupWork(t.Context(), in, &out, []string{workLook, s.project}); err != nil {
		t.Fatalf("the look answered %v\n%s", err, out.String())
	}
	want := `{"type":"done","look":{"bound":{"address":"` + testPrivate + `","directory":"` + s.accounts.URL() + `","port":4000},"container":{"ID":"c0ffee","Started":"` + startedAt + `"}}}` + "\n"
	if out.String() != want {
		t.Errorf("the look answered\n%swant\n%s", out.String(), want)
	}
}
