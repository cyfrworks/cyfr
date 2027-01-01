// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"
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
