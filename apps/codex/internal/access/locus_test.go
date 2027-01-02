// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/repotest"
)

const (
	locusName    = "home-locus-1"
	aRefusal     = `[cyfr-locus] error: refusing to start: the container runs under the AppArmor label "docker-default (enforce)". Name the other.`
	refusalSaid  = `the container runs under the AppArmor label "docker-default (enforce)". Name the other`
	locusHealthy = `{"Status":"running","StartedAt":"now","Health":{"Status":"healthy"}}`
	locusBegins  = `{"Status":"running","StartedAt":"now","Health":{"Status":"starting"}}`
	locusRefuses = `{"Status":"restarting","ExitCode":78,"StartedAt":"now","FinishedAt":"then","Health":{"Status":"starting"}}`
	locusFaults  = `{"Status":"restarting","ExitCode":2,"StartedAt":"now","FinishedAt":"then","Health":{"Status":"starting"}}`
)

// A failed start's reason is the one of a service that ended in it, by that
// service's own log of that start: never what one that runs on says, nor what
// ended before.
func TestAFailedStartsReasonIsOfAPartThatEnded(t *testing.T) {
	const teller = "home-teller-1"
	const guard = "home-locus-guard-1"
	failed := map[string]string{teller: "78\n", cyfrName: "78\n", guard: "1\n", locusName: "1\n"}
	const warns = "cyfrd: a proxy brought a request, and none is trusted\n"
	for name, c := range map[string]struct {
		// ended are the containers that ended, each how long after the start
		// began, and logged what each container has logged of that start.
		ended        map[string]time.Duration
		logged       map[string]string
		service, why string
		// stands is the exit code of one that Docker has not started again, as it
		// does at once, and died what Docker has of each end since the start began.
		stands map[string]int
		died   map[string]string
	}{
		"nothing ended":                              {nil, map[string]string{cyfrName: warns}, "", "", nil, failed},
		"one runs on beside it":                      {map[string]time.Duration{guard: time.Second}, map[string]string{cyfrName: warns, guard: "[cyfr-guard] error: no tun device\n"}, "locus-guard", "no tun device", nil, failed},
		"it says nothing":                            {map[string]time.Duration{teller: time.Second}, map[string]string{cyfrName: warns, teller: "killed\n"}, "", "", nil, failed},
		"it ended before the start":                  {map[string]time.Duration{cyfrName: -time.Second}, map[string]string{cyfrName: "cyfrd: the home is held by another\n"}, "", "", nil, failed},
		"its last":                                   {map[string]time.Duration{cyfrName: time.Second}, map[string]string{cyfrName: warns + "cyfrd: the home is held by another\na line of no program's\n"}, CyfrService, "the home is held by another", nil, failed},
		"what ended the other":                       {map[string]time.Duration{cyfrName: time.Second, teller: time.Second}, map[string]string{cyfrName: "cyfrd: no teller answers\n", teller: "cyfr-teller: the keyring is older than its floor\n"}, "teller", "the keyring is older than its floor", nil, failed},
		"Locus's keeper":                             {map[string]time.Duration{locusName: time.Second}, map[string]string{locusName: aRefusal + "\n"}, "locus", refusalSaid + ".", nil, failed},
		"a role of Locus's":                          {map[string]time.Duration{locusName: time.Second}, map[string]string{locusName: "[Locus] FATAL: no port\n"}, "locus", "no port", nil, failed},
		"one ended well, and another did not":        {map[string]time.Duration{cyfrName: time.Second, guard: time.Second}, map[string]string{cyfrName: warns, guard: "[cyfr-guard] error: no tun device\n"}, "locus-guard", "no tun device", map[string]int{cyfrName: 0, guard: 2}, map[string]string{cyfrName: "0\n", guard: "2\n"}},
		"one ended well, and the other says nothing": {map[string]time.Duration{cyfrName: time.Second, guard: time.Second}, map[string]string{cyfrName: warns}, "", "", map[string]int{guard: 2}, map[string]string{cyfrName: "0\n", guard: "2\n"}},
		"it was stopped as it began again":           {map[string]time.Duration{cyfrName: time.Second}, map[string]string{cyfrName: "cyfrd: the home is held by another\n"}, CyfrService, "the home is held by another", map[string]int{cyfrName: 0}, map[string]string{cyfrName: "78\n0\n"}},
		"it is not known how it ended":               {map[string]time.Duration{cyfrName: time.Second}, map[string]string{cyfrName: warns}, "", "", nil, nil},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			began := h.clock.Now()
			h.start()
			h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
				of := call.Args[len(call.Args)-1]
				after, ended := c.ended[of]
				at := began.Add(after).UTC().Format(time.RFC3339Nano)
				switch call.Args[0] {
				case "inspect":
					if status, stopped := c.stands[of]; stopped {
						return &fakeAnswer{Stdout: fmt.Sprintf(`{"Status":"exited","ExitCode":%d,"StartedAt":"before","FinishedAt":"%s"}`, status, at)}
					}
					// Docker has started it again, as it does at once.
					st := `{"Status":"running","StartedAt":"later","FinishedAt":"0001-01-01T00:00:00Z"}`
					if ended {
						st = `{"Status":"running","StartedAt":"later","FinishedAt":"` + at + `"}`
					}
					return &fakeAnswer{Stdout: st}
				case "events":
					i := slices.IndexFunc(call.Args, func(arg string) bool { return strings.HasPrefix(arg, "container=") })
					if slices.Index(call.Args, began.UTC().Format(time.RFC3339Nano)) != 2 || !slices.Contains(call.Args, "--until") {
						t.Errorf("what happened is asked by %q, and not of this start", call.Args)
					}
					return &fakeAnswer{Stdout: c.died[strings.TrimPrefix(call.Args[i], "container=")]}
				case "logs":
					want := []string{"logs", "--since", began.UTC().Format(time.RFC3339Nano), "--until", at, "--tail", "20", of}
					if !ended || !slices.Equal(call.Args, want) {
						t.Errorf("the log is read by %q, want %q of one that ended", call.Args, want)
					}
					return &fakeAnswer{Stderr: c.logged[of]}
				}
				return nil
			}
			if service, why := h.e.EndedSaying(bg); service != c.service || why != c.why {
				t.Errorf("it is %q, %q, want %q, %q", service, why, c.service, c.why)
			}
		})
	}
}

// What a home that is open says of its Locus is never what cyfrd ended with,
// whichever way it says so.
func TestWhatCyfrdSaysOfItsLocusIsNoFault(t *testing.T) {
	lines := regexp.MustCompile(`eprintln!\(\s*"(cyfrd: [^"]*)"`).FindAllSubmatch(repotest.File(t, "crates/cyfrd/src/locus.rs"), -1)
	if len(lines) == 0 {
		t.Fatal("crates/cyfrd/src/locus.rs says nothing of a home's Locus")
	}
	for _, line := range lines {
		if why, fault := cyfrdFault(string(line[1])); fault {
			t.Errorf("%q is read as the fault %q", line[1], why)
		}
	}
}

// A wait for Locus ends as soon as it is up or refuses, and goes on through
// anything else for its limit; what it answers says how Locus stood and the
// fault it last logged.
func TestAWaitForLocusEndsWhereItIsUpOrRefuses(t *testing.T) {
	refused := "The part that runs them, locus, refuses to start: " + refusalSaid
	for name, c := range map[string]struct {
		// looks are how its container stands look after look, the last from
		// then on; logged is its log.
		looks  []string
		logged string
		limit  time.Duration
		says   string
		waits  time.Duration
	}{
		"up":                           {[]string{locusHealthy}, "", LocusDeadline, "", 0},
		"with no health check":         {[]string{`{"Status":"running"}`}, "", LocusDeadline, "", 0},
		"soon up":                      {[]string{locusBegins, locusBegins, locusHealthy}, "", LocusDeadline, "", 2 * time.Second},
		"up after it failed":           {[]string{locusFaults, locusBegins, locusHealthy}, "", LocusDeadline, "", 2 * time.Second},
		"refuses":                      {[]string{locusBegins, locusRefuses}, "[cyfr-locus] info: a line\n" + aRefusal + "\n", LocusDeadline, refused, time.Second},
		"refuses and does not say why": {[]string{locusRefuses}, "", LocusDeadline, "The part that runs them, locus, refuses to start, and `docker logs " + locusName + "` shows why", 0},
		"seen as it refuses":           {[]string{locusBegins}, aRefusal + "\n", 0, refused, 0},
		"stopped":                      {[]string{`{"Status":"exited","ExitCode":137,"StartedAt":"now"}`}, "", LocusDeadline, "The part that runs them, locus, ended with status 137, and `docker logs " + locusName + "` shows what it did", 0},
		"never up":                     {[]string{locusBegins}, "[Locus] FATAL: no port.\n", LocusDeadline, "The part that runs them, locus, is still starting, and last said: no port", LocusDeadline},
		"does not answer":              {[]string{`{"Status":"running","StartedAt":"now","Health":{"Status":"unhealthy"}}`}, "", LocusDeadline, "A part of locus, which runs them, does not answer, and `docker logs " + locusName + "` shows what it did", LocusDeadline},
		"one look":                     {[]string{locusBegins}, "", 0, "The part that runs them, locus, is still starting, and `docker logs " + locusName + "` shows what it did", 0},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			h.start()
			look := 0
			h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
				switch {
				case call.Args[len(call.Args)-1] != locusName:
				case call.Args[0] == "inspect":
					look++
					return &fakeAnswer{Stdout: c.looks[min(look, len(c.looks))-1]}
				case call.Args[0] == "logs":
					if since := slices.Index(call.Args, "--since"); since < 0 || call.Args[since+1] != "now" {
						t.Errorf("the log is read by %q, not from its last start", call.Args)
					}
					return &fakeAnswer{Stderr: c.logged}
				}
				return nil
			}
			began, told := h.clock.Now(), 0
			down, err := h.e.AwaitLocus(bg, c.limit, func() { told++ })
			if err != nil {
				t.Fatal(err)
			}
			says := ""
			if down != nil {
				says = down.Why()
			}
			if says != c.says || (down != nil && down.Refused) != strings.Contains(c.says, "refuses") {
				t.Errorf("it answered %+v\nsays %q\nwant %q", down, says, c.says)
			}
			// Nothing can run only where Locus itself does not.
			leaves := "CYFR is running, but no reagents, programs or builds can run in it yet"
			if strings.Contains(c.says, "still starting") || strings.Contains(c.says, "A part of") {
				leaves = "CYFR is running, but not all reagents, programs and builds can run in it yet"
			}
			if down != nil && down.Leaves() != leaves {
				t.Errorf("it leaves %q, want %q", down.Leaves(), leaves)
			}
			if waited := h.clock.Now().Sub(began); waited != c.waits {
				t.Errorf("it waited %v, want %v", waited, c.waits)
			}
			if want := map[bool]int{true: 1}[c.waits > locusQuiet]; told != want {
				t.Errorf("the wait was said %d times, want %d", told, want)
			}
		})
	}
	t.Run("a stack that has none", func(t *testing.T) {
		h := newHome(t)
		if down, err := h.e.AwaitLocus(bg, LocusDeadline, nil); down != nil || err != nil {
			t.Errorf("it answered %+v, %v", down, err)
		}
	})
}

// An end of the wait, whenever it comes, and a Docker that does not answer are
// errors, and nothing that is said of Locus.
func TestAWaitForLocusThatIsCutShortTellsNothingOfIt(t *testing.T) {
	for _, at := range []string{"before", "ps", "inspect", "logs"} {
		t.Run("ended at "+at, func(t *testing.T) {
			h := newHome(t)
			h.start()
			ctx, end := context.WithCancel(bg)
			defer end()
			if at == "before" {
				end()
			}
			h.fake.hook = func(ctx context.Context, call *fakeCall) *fakeAnswer {
				if call.Args[0] == at {
					end()
				}
				// As docker ends that is killed with its context.
				if ctx.Err() != nil {
					return &fakeAnswer{Stderr: "context canceled", Code: 143}
				}
				if call.Args[0] == "inspect" && call.Args[len(call.Args)-1] == locusName {
					return &fakeAnswer{Stdout: locusRefuses}
				}
				return nil
			}
			if down, err := h.e.AwaitLocus(ctx, LocusDeadline, nil); down != nil || !errors.Is(err, context.Canceled) {
				t.Errorf("it answered %+v, %v", down, err)
			}
		})
	}
	t.Run("a Docker that does not answer", func(t *testing.T) {
		h := newHome(t)
		h.start()
		h.fake.hook = func(context.Context, *fakeCall) *fakeAnswer { return &fakeAnswer{Code: 1} }
		if down, err := h.e.AwaitLocus(bg, 0, nil); down != nil || err == nil {
			t.Errorf("it answered %+v, %v", down, err)
		}
	})
}

// A start makes a Locus that Docker keeps starting again afresh, before compose
// starts the stack: what refused it may be mended since, and compose would leave
// it to Docker's pause. One that runs is left.
func TestAStartMakesALocusThatKeepsEndingAfresh(t *testing.T) {
	for state, removed := range map[string]bool{"restarting": true, "running": false} {
		h := newHome(t)
		h.start()
		h.fake.st.Containers[locusName].State = state
		began := len(h.fake.calls())
		h.start()
		var calls []string
		for _, call := range h.fake.calls()[began:] {
			calls = append(calls, call.String())
		}
		rm := slices.Index(calls, "rm -f "+locusName)
		up := slices.IndexFunc(calls, func(c string) bool { return strings.Contains(c, " up -d ") })
		if (rm >= 0) != removed || up < rm {
			t.Errorf("%s: removed at %d, compose up at %d:\n%s", state, rm, up, strings.Join(calls, "\n"))
		}
	}
}
