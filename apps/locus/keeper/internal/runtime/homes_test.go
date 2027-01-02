// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// guest is another home that a rig's service knows, and its stream.
type guest struct {
	r      *serviceRig
	host   *runtimetest.Host
	key    runtimetest.ServiceKey
	stream *stream.Stream
}

// joins is a home the service knows from now on, which dials it.
func (r *serviceRig) joins(host *runtimetest.Host) *guest {
	r.t.Helper()
	host.Known(r.folder)
	_, s := r.dials(host)
	return &guest{r: r, host: host, key: host.Key(testService), stream: s}
}

func (g *guest) attempt(reagent []byte) runtimetest.Attempt {
	return g.host.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: reagent})
}

func (g *guest) ask(callback string, args map[string]any) (int, string) {
	g.r.t.Helper()
	body, err := wirejson.Write(workerwire.RequestBody(callback, args))
	if err != nil {
		g.r.t.Fatal(err)
	}
	return askOver(g.r.t, g.stream, callback, body)
}

// refusedAs is why a hello of host's is not taken.
func (r *serviceRig) refusedAs(host *runtimetest.Host) locusstream.Unwelcome {
	r.t.Helper()
	_, _, err := host.Dial(r.address, r.loci, host.Key(testService))
	var refused stream.Refused
	if !errors.As(err, &refused) {
		r.t.Fatalf("the hello came to %v", err)
	}
	return refused.Why
}

// Several homes run at once, each over its own stream, and nothing of one
// reaches another: every call comes to the home whose run it is, each hears
// its own attempts alone, and each is reported its own runners' ends.
func TestSeveralHomesRunAtOnceAndNothingOfOneReachesAnother(t *testing.T) {
	r := startService(t, realRunners)
	homes := []*guest{{r: r, host: r.host, key: r.key, stream: r.stream}}
	for range 2 {
		homes = append(homes, r.joins(runtimetest.Start(t)))
	}
	echo, spin := reagent(t, "echo.wasm"), reagent(t, "spin.wasm")
	var runs sync.WaitGroup
	for _, g := range homes {
		runs.Go(func() {
			spins := g.attempt(spin)
			if status, answer := g.ask("start", map[string]any{"assignment": spins.Assignment.Token, "input": string(spins.Input),
				"sealed_keys": runtimetest.SealedKeys(t, g.key, spins)}); status != 200 || answer != okAnswer {
				t.Errorf("the start was answered %d %s", status, answer)
				return
			}
			// One after another, each once the runner of the one before it is
			// free again: the test's keeper has DirectRunners in all.
			for range 3 {
				a := g.attempt(echo)
				if status, answer := g.ask("start", map[string]any{"assignment": a.Assignment.Token, "input": string(a.Input),
					"sealed_keys": runtimetest.SealedKeys(t, g.key, a)}); status != 200 || answer != okAnswer {
					t.Errorf("the start was answered %d %s", status, answer)
					return
				}
				g.r.waitUntil("the runner of "+g.host.Home+" free again", func() bool {
					_, status := g.ask("status", map[string]any{})
					return strings.Contains(status, `"runners":{"busy":1,`) && strings.Contains(status, `"tainted":0`)
				})
			}
			_, status := g.ask("status", map[string]any{})
			for _, other := range homes {
				if other != g && strings.Contains(status, other.host.Home) {
					t.Errorf("%s hears of %s: %s", g.host.Home, other.host.Home, status)
				}
			}
			if !strings.Contains(status, spins.Assignment.Attempt) {
				t.Errorf("%s does not hear of its own run: %s", g.host.Home, status)
			}
			if status, answer := g.ask("kill", map[string]any{"execution_id": spins.Assignment.ExecutionID}); status != 200 || answer != okAnswer {
				t.Errorf("the kill was answered %d %s", status, answer)
			}
		})
	}
	runs.Wait()
	for _, g := range homes {
		r.waitUntil("every run of "+g.host.Home, func() bool {
			return len(g.host.Requests("complete")) == 3 && len(g.host.Requests("runner_exited")) == 1
		})
		for _, req := range g.host.Requests("") {
			if req.Refused != "" {
				t.Errorf("%s was asked a %s of another's: %s", g.host.Home, req.Op, req.Refused)
			}
			if attempt, named := req.Fields["attempt"].(string); named && !strings.HasPrefix(attempt, g.host.Home+"/") {
				t.Errorf("%s was asked by %s", g.host.Home, attempt)
			}
		}
	}
}

// What a home cannot do to another, whatever it says: its own hello and key
// are all that says whose it is.
func TestAHomeReachesNothingOfAnothers(t *testing.T) {
	r := startService(t)
	victim := r.host
	echo := reagent(t, "echo.wasm")
	runs := r.attempt(echo)
	h := r.running(runs)
	forger := r.joins(runtimetest.Start(t))
	theirs := runs.Assignment

	// A hello of the victim's name under the forger's key.
	masked := victim.Again()
	masked.Secret = forger.host.Secret
	if why := r.refusedAs(masked); why != locusstream.BadMAC {
		t.Errorf("a hello under another home's key was refused %q", why)
	}
	// What the victim runs is nothing the forger can end or hear of.
	for why, id := range map[string]string{"its run": theirs.ExecutionID, "its attempt": theirs.Attempt, "its athanor": theirs.AthanorID,
		"its run without its home": strings.TrimPrefix(theirs.ExecutionID, victim.Home+"/")} {
		if status, answer := forger.ask("kill", map[string]any{"execution_id": id}); status != 200 || answer != notFoundAnswer {
			t.Errorf("a kill of the other's by %s was answered %d %s", why, status, answer)
		}
	}
	if _, status := forger.ask("status", map[string]any{}); strings.Contains(status, victim.Home) || !strings.Contains(status, `"busy":0`) {
		t.Errorf("the forger hears %s", status)
	}
	// No start is taken that names the victim, or that the victim gave out,
	// however it is sealed.
	args := func(token string, a runtimetest.Attempt, key runtimetest.ServiceKey) map[string]any {
		return map[string]any{"assignment": token, "input": string(a.Input), "sealed_keys": runtimetest.SealedKeys(t, key, a)}
	}
	given := r.attempt(echo)
	starts := map[string]map[string]any{
		"the victim's own start":               args(given.Assignment.Token, given, r.key),
		"the victim's start sealed by another": args(given.Assignment.Token, given, forger.key),
		"a run that is under way":              args(theirs.Token, runs, forger.key),
	}
	for name, bend := range map[string]func(map[string]any){
		"athanor_id":        func(p map[string]any) { p["athanor_id"] = victim.ID("ath_test") },
		"execution_id":      func(p map[string]any) { p["execution_id"] = theirs.ExecutionID },
		"attempt":           func(p map[string]any) { p["attempt"] = theirs.Attempt },
		"root_execution_id": func(p map[string]any) { p["root_execution_id"] = theirs.ExecutionID },
		"member":            func(p map[string]any) { p["member"] = victim.Member },
		"generation":        func(p map[string]any) { p["generation"] = wirejson.Number("2") },
	} {
		a := forger.attempt(echo)
		starts["a start that names the victim's "+name] = args(rewritten(t, &a, bend), a, forger.key)
	}
	for why, args := range starts {
		if status, answer := forger.ask("start", args); status != 200 || answer != malformedAnswer {
			t.Errorf("%s was answered %d %s", why, status, answer)
		}
	}
	// A runner of the forger's that says it holds the victim's run is not
	// believed: the victim's kill still reaches its own.
	mine := forger.attempt(echo)
	if status, answer := forger.ask("start", args(mine.Assignment.Token, mine, forger.key)); status != 200 || answer != okAnswer {
		t.Fatalf("the forger's own start was answered %d %s", status, answer)
	}
	liar := r.runnerOf(mine.Assignment.ExecutionID)
	r.frame(liar, runnerwire.Child{ExecutionID: theirs.ExecutionID, Attempt: theirs.Attempt})
	r.waitUntil("the lie heard", func() bool { return r.log.has("named a child of another home") })
	if status, answer := r.kill(theirs.ExecutionID); status != 200 || answer != okAnswer {
		t.Errorf("the victim's own kill was answered %d %s", status, answer)
	}
	r.waitUntil("the victim's runner released", func() bool { return slices.Contains(r.keeper.released(), h.ID()+" 2000") })
	// The forger's runner lists the victim's attempt as it exits: its report
	// goes to its own home and does not name it.
	r.frame(liar, runnerwire.Exit{Runner: liar.ID(), Open: []string{mine.Assignment.Attempt, theirs.Attempt}})
	r.waitUntil("the forger's report", func() bool { return len(forger.host.Requests("runner_exited")) == 1 })
	equal(t, "the forger's report", attemptsOf(forger.host.Requests("runner_exited")[0].Args), []string{mine.Assignment.Attempt})
	for _, req := range victim.Requests("") {
		if attempt, named := req.Fields["attempt"].(string); named && !strings.HasPrefix(attempt, victim.Home+"/") {
			t.Errorf("the victim was asked by %s", attempt)
		}
	}
}

// rewritten is a's assignment with bend laid over it, and a's keys naming
// what it then names.
func rewritten(t *testing.T, a *runtimetest.Attempt, bend func(map[string]any)) string {
	t.Helper()
	payload, _, _ := strings.Cut(a.Assignment.Token, ".")
	raw, ok := macenvelope.DecodeURL(payload)
	if !ok {
		t.Fatal("the token does not read")
	}
	o, err := wirejson.Object(raw)
	if err != nil {
		t.Fatal(err)
	}
	bend(o)
	token := runtimetest.Token(t, o)
	read, err := assignment.Read(token)
	if err != nil {
		t.Fatal(err)
	}
	a.Keys.Attempt = macenvelope.Message{"athanor_id": read.AthanorID, "execution_id": read.ExecutionID, "attempt": read.Attempt,
		"fence": read.Fence, "generation": read.Generation, "service": read.Service}
	return token
}

// A home whose stream breaks and that is back in time carries on: its
// welcome names what it runs here, its runner was never ended, and a call
// the runner made meanwhile is answered over the new stream.
func TestAHomeThatIsBackInTimeCarriesOn(t *testing.T) {
	r := startService(t, realRunners)
	hold := make(chan struct{})
	r.host.Script("complete", func(args map[string]any, _ runtimetest.Call) runtimetest.Answer { return runtimetest.Ok(nil) })
	var first atomic.Bool
	r.host.Script("fetch_artifact", func(args map[string]any, c runtimetest.Call) runtimetest.Answer {
		if first.CompareAndSwap(false, true) {
			close(hold)
			return runtimetest.Hold(make(chan struct{}), runtimetest.Ok(nil))
		}
		return r.host.Default("fetch_artifact", args)
	})
	a := r.attempt(reagent(t, "echo.wasm"))
	r.started(a)
	<-hold
	before := r.opening(r.host)
	r.host.Drop()
	r.waitUntil("the stream over", func() bool { before.mu.Lock(); defer before.mu.Unlock(); return before.live == nil })
	if before.Ended() {
		t.Fatal("the opening ended with its stream")
	}
	welcome, _ := r.dials(r.host)
	equal(t, "what the welcome names", welcome.Attempts, []string{a.Assignment.Attempt})
	if r.opening(r.host) != before {
		t.Fatal("the same opening is another once it is back")
	}
	r.waitUntil("the run done", func() bool { return len(r.host.Requests("complete")) == 1 })
	if got := r.keeper.released(); len(got) != 0 {
		t.Fatalf("a runner was ended: %v", got)
	}
	if n := len(r.host.Requests("attach")); n != 1 {
		t.Fatalf("the run attached %d times", n)
	}
}

// testClock is a clock a test sets, that goes on by itself too.
type testClock struct{ ahead atomic.Int64 }

func (c *testClock) now() time.Duration       { return homekeys.SinceStart() + time.Duration(c.ahead.Load()) }
func (c *testClock) goes(d time.Duration)     { c.ahead.Add(int64(d)) }
func (c *testClock) shapes(o *ServiceOptions) { o.homes = func(h *Homes) { h.keys.Clock = c.now } }

// asking has the keeper asked after each home so often, by the clock of a
// machine and not c, which times what it says.
func (c *testClock) asking(every time.Duration) func(*ServiceOptions) {
	return func(o *ServiceOptions) {
		o.homes = func(h *Homes) { h.keys.Clock, h.keys.Every, h.keys.Again = c.now, every, every }
	}
}
func askedOften(o *ServiceOptions) { o.homes = func(h *Homes) { h.keys.Every = 20 * time.Millisecond } }
func releasesWithoutGrace(log []string) []string {
	var out []string
	for _, line := range log {
		if strings.HasSuffix(line, " 0") {
			out = append(out, line)
		}
	}
	return out
}

// A home that is not taken dials again and again, and a stranger may name any
// home: the log is told each reason once for each, until it is met no more or
// the home is taken, and of no more homes than maxUntaken.
func TestAHelloThatIsRefusedAgainAndAgainIsSaidOnce(t *testing.T) {
	var clock testClock
	r := startService(t, clock.shapes)
	home := runtimetest.Start(t)
	said := func(home string) int { return r.log.count("the hello of " + home) }
	is := func(when string, want int) {
		t.Helper()
		if n := said(home.Home); n != want {
			t.Fatalf("%s, its refusal was said %d times; want %d: %v", when, n, want, r.log.all())
		}
	}
	for range 3 {
		if why := r.refusedAs(home); why != locusstream.UnknownHome {
			t.Fatalf("a home without a file was refused %q", why)
		}
	}
	is("after three hellos", 1)
	// Another reason is said too, and neither again as they take turns.
	home.Known(r.folder)
	masked := home.Again()
	masked.Secret = r.host.Secret
	for range 2 {
		if why := r.refusedAs(masked); why != locusstream.BadMAC {
			t.Fatalf("a hello under another key was refused %q", why)
		}
		home.Forgotten(r.folder)
		r.refusedAs(home)
		home.Known(r.folder)
	}
	is("for two reasons in turn", 2)
	// Once it was here, it is news again.
	_, s := r.dials(home)
	s.Close()
	r.refusedAs(masked)
	is("after it was taken", 3)
	// Names past the bound are not said, but once that there are more.
	for range maxUntaken + 5 {
		stranger := runtimetest.Start(t)
		r.refusedAs(stranger)
	}
	if named, more := said(""), r.log.count("hellos are refused of more homes"); named != 3+maxUntaken-1 || more != 1 {
		t.Fatalf("%d refusals were said, and %d times that there are more", named, more)
	}
	// One that was not met for long is forgotten.
	clock.goes(untakenKept)
	r.refusedAs(masked)
	is("long after", 4)
}

// A home that was not heard for endsAfter has nothing here from then on,
// a machine's sleep among that time: its runners end with no grace, at work
// or at rest, and it begins anew when it is back.
func TestAHomeThatIsSilentForTooLongHasNothingHere(t *testing.T) {
	var clock testClock
	// The keeper is asked after both homes often enough to keep up with the
	// test's clock: what ends the one is its silence alone.
	r := startService(t, clock.asking(20*time.Millisecond))
	echo := reagent(t, "echo.wasm")
	resting := r.attempt(echo)
	idle := r.running(resting)
	r.frame(idle, runnerwire.Complete{ExecutionID: resting.Assignment.ExecutionID, Clean: true})
	r.waitUntil("a runner at rest", func() bool { return r.stateOf(idle) == "idle" })
	busy := r.attempt(echo, func(o *runtimetest.AttemptOptions) { o.AthanorID = "ath_other" })
	h := r.running(busy)
	bystander := r.joins(runtimetest.Start(t))
	theirs := bystander.attempt(echo)
	if status, answer := bystander.ask("start", map[string]any{"assignment": theirs.Assignment.Token, "input": string(theirs.Input),
		"sealed_keys": runtimetest.SealedKeys(t, bystander.key, theirs)}); status != 200 || answer != okAnswer {
		t.Fatalf("the start was answered %d %s", status, answer)
	}
	before := r.opening(r.host)
	r.host.Drop()
	clock.goes(endsAfter - 2*time.Second)
	time.Sleep(50 * time.Millisecond) // sleep-ok: nothing ends while the home may still be back
	if before.Ended() || len(r.keeper.released()) != 0 {
		t.Fatalf("its runs ended before their time: %v", r.keeper.released())
	}
	// The other home goes on being heard, and being known.
	if status, _ := bystander.ask("status", map[string]any{}); status != 200 {
		t.Fatal("the other home is not heard")
	}
	r.askedAfter(bystander.host)
	clock.goes(3 * time.Second)
	r.waitUntil("both runners gone", func() bool { return r.stateOf(idle) == "" && r.stateOf(h) == "" })
	equal(t, "the releases", sorted(r.keeper.released()), sorted([]string{idle.ID() + " 0", h.ID() + " 0"}))
	if len(r.reports()) != 0 {
		t.Fatalf("a report was made to nobody: %v", r.reports())
	}
	welcome, s := r.dials(r.host)
	r.stream = s
	if len(welcome.Attempts) != 0 || r.opening(r.host) == before {
		t.Fatalf("the home is back with %v", welcome.Attempts)
	}
	// Its run is started again as if it had never been here.
	r.started(busy)
	if status, answer := bystander.ask("kill", map[string]any{"execution_id": theirs.Assignment.ExecutionID}); status != 200 || answer != okAnswer {
		t.Fatalf("the other home's run is gone too: %d %s", status, answer)
	}
}

// A home that is heard again only after it was silent for too long, as one
// whose machine slept, has nothing here any more than one that never came
// back.
func TestAHomeHeardTooLateBeginsAnew(t *testing.T) {
	var clock testClock
	r := startService(t, clock.shapes)
	a := r.attempt(reagent(t, "echo.wasm"))
	h := r.running(a)
	before := r.opening(r.host)
	clock.goes(endsAfter + time.Second)
	// The stream is still there: whatever comes first over it, or the look
	// at its silence, ends the opening.
	r.waitUntil("its runner gone", func() bool { return r.stateOf(h) == "" })
	if !before.Ended() {
		t.Fatal("the opening goes on")
	}
	<-r.stream.Over()
	if welcome, _ := r.dials(r.host); len(welcome.Attempts) != 0 {
		t.Fatalf("the home is back with %v", welcome.Attempts)
	}
}

// A later opening of a home is welcomed once everything of the one before it
// has ended, with no grace; no earlier opening comes back after it, and none
// of the same generation is there beside it.
func TestALaterOpeningTakesOverOnceNothingOfTheOneBeforeIsLeft(t *testing.T) {
	r := startService(t)
	a := r.attempt(reagent(t, "echo.wasm"))
	h := r.running(a)
	r.keeper.set(func(k *poolKeeper) { k.unheld[h.ID()] = true })
	next := r.host.Again()
	// While the runner is still ending, the later opening is not welcomed,
	// and the earlier one is already refused.
	began := time.Now()
	if _, _, err := next.Dial(r.address, r.loci, next.Key(testService)); err == nil {
		t.Fatal("a later opening was welcomed beside what the one before ran")
	} else if errors.As(err, new(stream.Refused)) {
		t.Fatalf("a later opening was refused: %v", err)
	}
	if took := time.Since(began); took > stream.GreetedWithin+2*time.Second {
		t.Fatalf("it was left waiting for %v", took)
	}
	<-r.stream.Over()
	if why := r.refusedAs(r.host); why != locusstream.StaleGeneration {
		t.Fatalf("an earlier opening was refused %q", why)
	}
	r.keeper.retire(h.ID())
	welcome, s := r.dials(next)
	equal(t, "the releases", r.keeper.released(), []string{h.ID() + " 0"})
	if len(welcome.Attempts) != 0 || r.stateOf(h) != "" {
		t.Fatalf("the later opening found %v, and the runner %q", welcome.Attempts, r.stateOf(h))
	}
	if why := r.refusedAs(r.host); why != locusstream.StaleGeneration {
		t.Fatalf("an earlier opening was refused %q", why)
	}
	twin := runtimetest.Start(t)
	twin.Home, twin.Secret, twin.Generation = next.Home, next.Secret, next.Generation
	if why := r.refusedAs(twin); why != locusstream.MemberMismatch {
		t.Fatalf("another opening of its generation was refused %q", why)
	}
	// What the earlier one gave out runs for nobody.
	r.stream = s
	if status, answer := r.start(a); status != 200 || answer != malformedAnswer {
		t.Fatalf("a start of the earlier opening's was answered %d %s", status, answer)
	}
	if len(r.reports()) != 0 || len(next.Requests("runner_exited")) != 0 {
		t.Fatal("a runner's end was reported to an opening that did not start it")
	}
}

// A home whose file is taken away while it is here has nothing here a moment
// later, and is known no more; one whose file is another's key is no longer
// whom it was. Whoever has the home's id next begins anew, whatever
// generation it is in.
func TestAHomeWhoseFileIsTakenAwayHasNothingHere(t *testing.T) {
	r := startServiceFor(t, func() *runtimetest.Host { h := runtimetest.Start(t); h.Generation = 7; return h }(), askedOften)
	bystander := r.joins(runtimetest.Start(t))
	h := r.running(r.attempt(reagent(t, "echo.wasm")))
	r.host.Forgotten(r.folder)
	select {
	case <-r.stream.Over():
	case <-time.After(bounded):
		t.Fatal("the stream of a home that is known no more goes on")
	}
	r.waitUntil("its runner gone", func() bool { return r.stateOf(h) == "" })
	equal(t, "the releases", r.keeper.released(), []string{h.ID() + " 0"})
	if why := r.refusedAs(r.host); why != locusstream.UnknownHome {
		t.Fatalf("a home without a file was refused %q", why)
	}
	again := runtimetest.Start(t)
	again.Home = r.host.Home
	again.Known(r.folder)
	if why := r.refusedAs(r.host); why != locusstream.BadMAC {
		t.Fatalf("a home by the key it had was refused %q", why)
	}
	_, s := r.dials(again)
	// Its key is changed under it.
	other := runtimetest.Start(t)
	other.Home = again.Home
	other.Known(r.folder)
	select {
	case <-s.Over():
	case <-time.After(bounded):
		t.Fatal("the stream of a home by another key goes on")
	}
	r.dials(other)
	if status, _ := bystander.ask("status", map[string]any{}); status != 200 {
		t.Fatal("the other home's stream is over too")
	}
}

// A home whose file says another secret is another, whatever generation it is in:
// one restored from before is taken though the last opening here was a later one,
// and is over or still here. By the same secret an earlier one is refused.
func TestAHomeByAnotherSecretBeginsAnewInAnyGeneration(t *testing.T) {
	for _, over := range []bool{true, false} {
		t.Run(fmt.Sprintf("its last opening over %v", over), func(t *testing.T) {
			var clock testClock
			r := startServiceFor(t, func() *runtimetest.Host { h := runtimetest.Start(t); h.Generation = 7; return h }(), clock.shapes)
			if over {
				r.stream.Close()
				clock.goes(endsAfter)
				r.waitUntil("its opening over", func() bool { return r.opening(r.host).Ended() })
			}
			earlier := r.host.Again()
			earlier.Generation = 3
			if why := r.refusedAs(earlier); why != locusstream.StaleGeneration {
				t.Fatalf("an earlier opening of the same home was refused %q", why)
			}
			restored := r.restored(r.host, 3)
			_, s := r.dials(restored)
			if status, _ := askOver(t, s, "status", []byte(`{"v":6,"op":"status","args":{}}`)); status != 200 {
				t.Fatalf("the restored home was answered %d", status)
			}
			if why := r.refusedAs(r.host); why != locusstream.BadMAC {
				t.Fatalf("the home by the secret it had was refused %q", why)
			}
		})
	}
}

// restored is a home that has host's id, a secret of its own and an earlier
// opening, and is the one known here from now on.
func (r *serviceRig) restored(host *runtimetest.Host, generation uint64) *runtimetest.Host {
	r.t.Helper()
	it := runtimetest.Start(r.t)
	it.Home, it.Generation = host.Home, generation
	it.Known(r.folder)
	return it
}

// A home that comes back with another secret while what ran under the one before
// is still ending is not welcomed in time, and no earlier opening of its own comes
// in for that.
func TestAHomeByAnotherSecretIsHeldToItsLastOpeningThoughItCameTooSoon(t *testing.T) {
	r := startServiceFor(t, func() *runtimetest.Host { h := runtimetest.Start(t); h.Generation = 7; return h }())
	h := r.running(r.attempt(reagent(t, "echo.wasm")))
	r.keeper.set(func(k *poolKeeper) { k.unheld[h.ID()] = true })
	restored := r.restored(r.host, 5)
	if _, _, err := restored.Dial(r.address, r.loci, restored.Key(testService)); err == nil || errors.As(err, new(stream.Refused)) {
		t.Fatalf("beside what ran under the secret before, its hello came to %v", err)
	}
	earlier := runtimetest.Start(t)
	earlier.Home, earlier.Secret, earlier.Generation = restored.Home, restored.Secret, 3
	if why := r.refusedAs(earlier); why != locusstream.StaleGeneration {
		t.Fatalf("an earlier opening of the restored home was refused %q", why)
	}
	r.keeper.retire(h.ID())
	r.dials(restored)
}

// A home whose secret is replaced while its hello waits for what was there before
// is not welcomed by the secret it had.
func TestAHomeWhoseSecretIsReplacedAsItWaitsIsNotWelcomed(t *testing.T) {
	r := startServiceFor(t, func() *runtimetest.Host { h := runtimetest.Start(t); h.Generation = 7; return h }())
	h := r.running(r.attempt(reagent(t, "echo.wasm")))
	r.keeper.set(func(k *poolKeeper) { k.unheld[h.ID()] = true })
	superseded := r.restored(r.host, 5)
	came := make(chan error, 1)
	go func() {
		_, _, err := superseded.Dial(r.address, r.loci, superseded.Key(testService))
		came <- err
	}()
	<-r.stream.Over() // its hello was taken, and waits
	last := r.restored(r.host, 2)
	r.keeper.retire(h.ID())
	var refused stream.Refused
	if err := <-came; !errors.As(err, &refused) || refused.Why != locusstream.BadMAC {
		t.Fatalf("the hello by the secret it had came to %v", err)
	}
	r.dials(last)
}

// A home whose file is there and not as it should be has nothing here, and is still
// who it was once the file is mended: no earlier opening of its comes in, whether it
// was here meanwhile or waited to be. Only one whose file was gone begins anew.
func TestAHomeWhoseFileWasSpoiledIsHeldToItsLastOpening(t *testing.T) {
	seven := func(t *testing.T) *runtimetest.Host { h := runtimetest.Start(t); h.Generation = 7; return h }
	spoils := func(t *testing.T, r *serviceRig) {
		t.Helper()
		if err := os.Chmod(filepath.Join(string(r.folder), "homes", r.host.Home+".json"), 0o444); err != nil {
			t.Fatal(err)
		}
	}
	earlier := func(r *serviceRig, of *runtimetest.Host) *runtimetest.Host {
		it := of.Again()
		it.Generation = of.Generation - 1
		return it
	}
	t.Run("here", func(t *testing.T) {
		r := startServiceFor(t, seven(t), askedOften)
		h := r.running(r.attempt(reagent(t, "echo.wasm")))
		spoils(t, r)
		<-r.stream.Over()
		r.waitUntil("its runner gone", func() bool { return r.stateOf(h) == "" })
		if why := r.refusedAs(r.host); why != locusstream.UnknownHome {
			t.Fatalf("a home whose file is spoiled was refused %q", why)
		}
		r.host.Known(r.folder)
		if why := r.refusedAs(earlier(r, r.host)); why != locusstream.StaleGeneration {
			t.Fatalf("an earlier opening of the same home was refused %q", why)
		}
		_, s := r.dials(r.host)
		r.host.Forgotten(r.folder)
		<-s.Over()
		r.host.Known(r.folder)
		r.dials(earlier(r, r.host))
	})
	t.Run("waiting", func(t *testing.T) {
		r := startServiceFor(t, seven(t))
		h := r.running(r.attempt(reagent(t, "echo.wasm")))
		r.keeper.set(func(k *poolKeeper) { k.unheld[h.ID()] = true })
		restored := r.restored(r.host, 5)
		came := make(chan error, 1)
		go func() {
			_, _, err := restored.Dial(r.address, r.loci, restored.Key(testService))
			came <- err
		}()
		<-r.stream.Over() // its hello was taken, and waits
		spoils(t, r)
		r.keeper.retire(h.ID())
		var refused stream.Refused
		if err := <-came; !errors.As(err, &refused) || refused.Why != locusstream.UnknownHome {
			t.Fatalf("the hello came to %v", err)
		}
		restored.Known(r.folder)
		if why := r.refusedAs(earlier(r, restored)); why != locusstream.StaleGeneration {
			t.Fatalf("an earlier opening of the restored home was refused %q", why)
		}
		r.dials(restored)
	})
}

// A home that had nothing here is welcomed though the keeper takes most of a hello's
// time to say what it is known by: it is asked once.
func TestAFirstHelloHasTimeForASlowKeeper(t *testing.T) {
	r := startServiceAlone(t, runtimetest.Start(t))
	r.keeper.set(func(k *poolKeeper) { k.late = map[string]time.Duration{protocol.TypeHomeKey: 3 * time.Second} })
	r.dials(r.host)
}

// silent are the kinds of question the keeper does not answer from now on, by
// how long their asker is left to wait for that.
func (r *serviceRig) silent(kinds map[string]time.Duration) {
	r.keeper.mu.Lock()
	defer r.keeper.mu.Unlock()
	r.keeper.silent = kinds
}

// asks is how many questions of the kind the keeper was asked.
func (r *serviceRig) asks(kind string) int {
	r.keeper.mu.Lock()
	defer r.keeper.mu.Unlock()
	n := 0
	for _, q := range r.keeper.asked {
		if q.Type == kind {
			n++
		}
	}
	return n
}

// askedAfter waits until the keeper has said, of a question asked from now on,
// what home is known by: questions of one home are asked one after another, so
// the second from now is one, and the third is asked once that was answered.
func (r *serviceRig) askedAfter(home *runtimetest.Host) {
	r.t.Helper()
	asks := func() (n int) {
		r.keeper.mu.Lock()
		defer r.keeper.mu.Unlock()
		for _, q := range r.keeper.asked {
			if q.Type == protocol.TypeHomeKey && q.HomeID == home.Home {
				n++
			}
		}
		return n
	}
	before := asks()
	r.waitUntil("the keeper asked after "+home.Home, func() bool { return asks() >= before+3 })
}

// What the keeper last said of a home is good for so long and no longer: a
// home it cannot be asked after has nothing here by then, though it goes on
// being heard, and one it says again is known for as long once more.
func TestAHomeNobodyCanSayIsKnownIsHereForSoLongAndNoLonger(t *testing.T) {
	var clock testClock
	r := startServiceFor(t, func() *runtimetest.Host { h := runtimetest.Start(t); h.Generation = 7; return h }(), clock.asking(20*time.Millisecond))
	h := r.running(r.attempt(reagent(t, "echo.wasm")))
	// goes is so much later, the home heard all along.
	goes := func(d time.Duration) {
		t.Helper()
		for range 2 {
			clock.goes(d / 2)
			if status, _ := r.call("status", map[string]any{}); status != 200 {
				t.Fatalf("the home is answered %d", status)
			}
		}
	}
	again := func() {
		t.Helper()
		n := r.asks(protocol.TypeHomeKey)
		r.waitUntil("the keeper asked after the home", func() bool { return r.asks(protocol.TypeHomeKey) > n+2 })
	}
	for range 3 {
		r.silent(map[string]time.Duration{protocol.TypeHomeKey: time.Millisecond})
		again()
		goes(10 * time.Second)
		again()
		r.silent(nil)
		again()
	}
	before := r.opening(r.host)
	if before.Ended() || len(r.keeper.released()) != 0 {
		t.Fatalf("a home the keeper says is known was let go of; the log: %v", r.log.all())
	}
	r.silent(map[string]time.Duration{protocol.TypeHomeKey: time.Millisecond})
	again()
	goes(10 * time.Second)
	clock.goes(endsAfter - 10*time.Second)
	select {
	case <-r.stream.Over():
	case <-time.After(bounded):
		t.Fatal("a home nobody can say is known goes on")
	}
	r.waitUntil("its runner gone", func() bool { return r.stateOf(h) == "" })
	equal(t, "the releases", r.keeper.released(), []string{h.ID() + " 0"})
	r.silent(nil)
	// It is the home it was, whose last opening nobody forgot.
	earlier := r.host.Again()
	earlier.Generation = r.host.Generation - 1
	if why := r.refusedAs(earlier); why != locusstream.StaleGeneration {
		t.Fatalf("an earlier opening of the same home was refused %q", why)
	}
	if welcome, _ := r.dials(r.host); len(welcome.Attempts) != 0 {
		t.Fatalf("the home is back with %v", welcome.Attempts)
	}
}

// wedges has every question of the kind that the keeper is asked from now on
// hold its asker, whatever that one's context says, until the test ends or what
// it answers is called: one that waits still is answered then.
func (r *serviceRig) wedges(kind string) (frees func()) {
	wedge := make(chan struct{})
	r.keeper.mu.Lock()
	r.keeper.wedged = map[string]chan struct{}{kind: wedge}
	r.keeper.mu.Unlock()
	frees = sync.OnceFunc(func() {
		r.keeper.mu.Lock()
		r.keeper.wedged = nil
		r.keeper.mu.Unlock()
		close(wedge)
	})
	r.t.Cleanup(frees)
	return frees
}

// A keeper that holds whoever asks it, as one that does not read its channel
// does for as long as a write to it may take, holds no home here past what it
// last said of it: the opening ends in its time, with one question out.
func TestAHomeIsLetGoOfInTimeThoughTheKeeperHoldsWhoeverAsks(t *testing.T) {
	var clock testClock
	r := startService(t, clock.asking(20*time.Millisecond))
	heard := func(ahead time.Duration) {
		t.Helper()
		clock.goes(ahead)
		if status, _ := r.call("status", map[string]any{}); status != 200 {
			t.Fatalf("the home is answered %d", status)
		}
	}
	frees := r.wedges(protocol.TypeHomeKey)
	out := func() (now, most int) {
		r.keeper.mu.Lock()
		defer r.keeper.mu.Unlock()
		return r.keeper.waiting, r.keeper.waited
	}
	r.waitUntil("the keeper to hold a question", func() bool { now, _ := out(); return now == 1 })
	// It goes on being heard, and is here until its time is over.
	heard(7 * time.Second)
	heard(7 * time.Second)
	if r.opening(r.host).Ended() {
		t.Fatalf("the home is let go of before its time; the log: %v", r.log.all())
	}
	clock.goes(time.Second)
	began := time.Now()
	select {
	case <-r.stream.Over():
	case <-time.After(5 * time.Second):
		t.Fatal("the home goes on for as long as the keeper holds whoever asks it")
	}
	if took := time.Since(began); took > 2*looksEvery {
		t.Errorf("it was let go of %v after its time", took)
	}
	if _, most := out(); most != 1 {
		t.Errorf("%d questions were out at once", most)
	}
	frees()
	if welcome, _ := r.dials(r.host); len(welcome.Attempts) != 0 {
		t.Errorf("the home is back with %v", welcome.Attempts)
	}
}

// What the keeper says of a home once the time of what it last said is over
// comes too late: the opening ends, and is not given that time anew.
func TestAWordThatComesTooLateGivesAHomeNoMoreTime(t *testing.T) {
	var clock testClock
	r := startService(t, clock.asking(time.Second))
	frees := r.wedges(protocol.TypeHomeKey)
	// It is asked half its time after the home was last known, and answers past
	// all of it; the home is heard in between.
	clock.goes(7 * time.Second)
	r.waitUntil("the keeper to hold a question", func() bool {
		r.keeper.mu.Lock()
		defer r.keeper.mu.Unlock()
		return r.keeper.waiting == 1
	})
	if status, _ := r.call("status", map[string]any{}); status != 200 {
		t.Fatalf("the home is answered %d", status)
	}
	clock.goes(endsAfter - 7*time.Second)
	frees()
	select {
	case <-r.stream.Over():
	case <-time.After(2 * looksEvery):
		t.Fatalf("the home goes on by a word that came too late; the log: %v", r.log.all())
	}
	if !r.log.has("nobody could say for too long") {
		t.Errorf("it ended for another reason: %v", r.log.all())
	}
}

// A question the keeper holds has its place until the keeper lets go of it, and
// not only for as long as anybody waits: however often a home asks again, and
// whichever of its openings does, no more than reportsAtOnce are ever out.
func TestAReportTheKeeperHoldsKeepsItsPlace(t *testing.T) {
	r := startService(t)
	r.wedges(protocol.TypeReport)
	for range 3 {
		o := r.opening(r.host)
		// Each round has as many as may be out, and lets all of them go; what
		// they were asked with ends as the wait for a report does.
		for range 2 * reportsAtOnce {
			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
			reported := make(chan bool, 1)
			go func() { _, ok := r.svc.report(ctx, o, 0); reported <- ok }()
			select {
			case ok := <-reported:
				if ok {
					t.Error("a report nobody gave")
				}
			case <-time.After(bounded):
				t.Fatal("whoever let go of a report waits for it still")
			}
			cancel()
		}
		r.host = r.host.Again()
		if r.dials(r.host); r.opening(r.host) == o {
			t.Fatal("the next opening is the one before")
		}
	}
	r.keeper.mu.Lock()
	defer r.keeper.mu.Unlock()
	if r.keeper.waited != reportsAtOnce {
		t.Errorf("%d reports were out at once, of %d", r.keeper.waited, reportsAtOnce)
	}
}

// A home that asks and lets go, however fast, has the keeper at work for it no
// more than reportsAtOnce at a time, and is answered once it stops.
func TestAHomeThatAsksAndLetsGoKeepsTheKeeperNoBusier(t *testing.T) {
	r := startService(t)
	r.silent(map[string]time.Duration{protocol.TypeReport: time.Minute})
	for range 200 {
		ctx, cancel := context.WithCancel(t.Context())
		go func() { time.Sleep(time.Millisecond); cancel() }()
		_, _ = r.stream.Ask(ctx, "pool", "", []byte(`{"v":2,"after":0}`))
	}
	r.keeper.mu.Lock()
	waited := r.keeper.waited
	r.keeper.mu.Unlock()
	if waited == 0 || waited > reportsAtOnce {
		t.Errorf("the keeper was asked %d at once", waited)
	}
	if status, _ := r.call("status", map[string]any{}); status != 200 {
		t.Errorf("the home is answered %d", status)
	}
	r.opening(r.host).close()
}

// Homes that start, break off, come back and are opened anew all at once, for
// as long as it takes to meet in every order: each is always welcomed in the
// end, with what its own opening runs and nothing else, and nothing is left
// of any opening that ended.
func TestHomesComeAndGoAtOnce(t *testing.T) {
	r := startService(t)
	echo := reagent(t, "echo.wasm")
	var all sync.WaitGroup
	for n := range 4 {
		all.Go(func() {
			host := runtimetest.Start(t)
			host.Known(r.folder)
			key := host.Key(testService)
			rng := rand.New(rand.NewPCG(uint64(n), 5))
			dials := func() (locusstream.Welcome, *stream.Stream) {
				for until := time.Now().Add(bounded); ; {
					welcome, s, err := host.Dial(r.address, r.loci, key)
					if err == nil {
						return welcome, s
					}
					if time.Now().After(until) {
						t.Errorf("a home is not welcomed: %v", err)
						return welcome, nil
					}
				}
			}
			_, s := dials()
			var runs []string
			for range 12 {
				if s == nil {
					return
				}
				switch rng.IntN(3) {
				case 0:
					a := host.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: echo})
					body, err := wirejson.Write(workerwire.RequestBody("start", map[string]any{"assignment": a.Assignment.Token,
						"input": string(a.Input), "sealed_keys": runtimetest.SealedKeys(t, key, a)}))
					if err != nil {
						t.Error(err)
						return
					}
					reply, err := s.Ask(context.Background(), "start", "", body)
					if err != nil {
						t.Errorf("a start: %v", err)
						return
					}
					if reply.Status == 200 {
						runs = append(runs, a.Assignment.Attempt)
					}
				case 1:
					host.Drop()
				case 2:
					host, runs = host.Again(), nil
				}
				var welcome locusstream.Welcome
				welcome, s = dials()
				if !slices.Equal(sorted(welcome.Attempts), sorted(runs)) {
					t.Errorf("a home is welcomed with %v; it runs %v", welcome.Attempts, runs)
				}
			}
			host.Again().Close()
			host = host.Again()
			if welcome, _ := dials(); len(welcome.Attempts) != 0 {
				t.Errorf("the last opening is welcomed with %v", welcome.Attempts)
			}
		})
	}
	all.Wait()
	for _, p := range r.svc.pool.Runners() {
		if p.State == "busy" || p.State == "idle" {
			t.Errorf("runner %s is still %s for %s", p.ID, p.State, p.Athanor)
		}
	}
}

// A question whose handler fails is one nobody can say of, and nothing else
// ends with it: what it asked for before it failed stands, and the next
// question over the same stream is answered.
func TestAHandlersPanicFailsItsOwnQuestionAlone(t *testing.T) {
	var fail atomic.Value
	fail.Store("")
	r := startService(t, func(o *ServiceOptions) {
		o.homes = func(h *Homes) {
			serve := h.serve
			h.serve = func(o *Opening, a *stream.Asked) {
				switch fail.Swap("") {
				case "before":
					panic("planted-value")
				case "after":
					serve(o, a)
					var none []int
					_ = none[len(a.Op)]
				}
				serve(o, a)
			}
		}
	})
	ask := func(callback string, args map[string]any) error {
		body, err := wirejson.Write(workerwire.RequestBody(callback, args))
		if err != nil {
			t.Fatal(err)
		}
		reply, err := r.stream.Ask(inTime(t), callback, "", body)
		if err != nil {
			return err
		}
		_, err = io.ReadAll(reply.Body)
		return err
	}
	fail.Store("before")
	if err := ask("status", map[string]any{}); !errors.Is(err, stream.ErrLost) {
		t.Fatalf("a question whose handler failed: %v", err)
	}
	a := r.attempt(reagent(t, "echo.wasm"))
	fail.Store("after")
	if err := ask("start", r.startArgs(a)); err != nil {
		t.Fatalf("a question answered before its handler failed: %v", err)
	}
	equal(t, "what the service holds", r.attempts(), []string{a.Assignment.Attempt})
	r.waitUntil("both said", func() bool { return r.log.count("nobody can say what became of it") == 2 })
	if r.log.has("planted-value") {
		t.Fatalf("the log shows what the handler held: %v", r.log.all())
	}
}

func inTime(t *testing.T) context.Context {
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	t.Cleanup(cancel)
	return ctx
}

// strangerTo is a TLS connection to the service of nobody's yet.
func (r *serviceRig) strangerTo() *tls.Conn {
	r.t.Helper()
	conn, err := stream.Connect(context.Background(), r.address, r.loci)
	if err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { _ = conn.Close() })
	return conn
}

// closedWithin is whether conn is closed by the service, with nothing said.
func closedWithin(conn net.Conn, d time.Duration) bool {
	_ = conn.SetReadDeadline(time.Now().Add(d))
	n, err := conn.Read(make([]byte, 1))
	var timeout net.Error
	return n == 0 && err != nil && !(errors.As(err, &timeout) && timeout.Timeout())
}

// Whoever is no home is told no more than why its hello is not taken, and is
// hung up on; what is no hello is not answered at all.
func TestAStrangerIsHungUpOn(t *testing.T) {
	r := startService(t)
	says := func(c locusstream.Control) []byte {
		b, err := locusstream.Frame{Says: &c}.Write()
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	hello := locusstream.Hello{V: locusstream.Version, Home: r.host.Home, Activation: "a", Generation: 9, MAC: "m"}
	for why, first := range map[string][]byte{
		"no frame":            []byte("GET / HTTP/1.1\r\n\r\n"),
		"no hello":            says(locusstream.Control{Ping: true}),
		"a question at first": says(locusstream.Control{Welcome: &locusstream.Welcome{}}),
	} {
		conn := r.strangerTo()
		_, _ = conn.Write(first)
		if !closedWithin(conn, 2*time.Second) {
			t.Errorf("%s was answered, or is still there", why)
		}
	}
	for why, c := range map[string]struct {
		bend func(*locusstream.Hello)
		want locusstream.Unwelcome
	}{
		"another version": {func(h *locusstream.Hello) { h.V = 4 }, locusstream.UnknownVersion},
		"no such home":    {func(h *locusstream.Hello) { h.Home = "aaaaaaaaaaaaaaaa" }, locusstream.UnknownHome},
		"no proof":        {func(*locusstream.Hello) {}, locusstream.BadMAC},
	} {
		said := hello
		c.bend(&said)
		conn := r.strangerTo()
		_, _ = conn.Write(says(locusstream.Control{Hello: &said}))
		f, err := stream.ReadFrame(conn)
		if err != nil || f.Says == nil || f.Says.Refused != c.want || !closedWithin(conn, 2*time.Second) {
			t.Errorf("%s was answered %v, %v", why, f, err)
		}
	}
	// A hello that is refused takes nothing from the home that is here.
	if status, _ := r.call("status", map[string]any{}); status != 200 {
		t.Fatal("the home's stream is over")
	}
}

// A home of another release names this protocol at another version as TLS begins,
// and is refused there. The log is told once, and of nobody who speaks something else.
func TestTheLogIsToldOfAHomeOfAnotherRelease(t *testing.T) {
	r := startService(t)
	dials := func(protocols ...string) {
		conn, err := net.Dial("tcp", r.address)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if tls.Client(conn, &tls.Config{NextProtos: protocols, InsecureSkipVerify: true}).Handshake() == nil && !slices.Contains(protocols, locusstream.ALPN) {
			t.Fatalf("whoever speaks %q is let in", protocols)
		}
	}
	told := func() (n int) {
		for _, line := range r.log.all() {
			if strings.Contains(line, "of another release was refused") {
				n++
			}
		}
		return n
	}
	dials("h2", "http/1.1")
	dials("cyfr-locus/6", locusstream.ALPN)
	if told() != 0 {
		t.Fatalf("the log was told %q", r.log.all())
	}
	for range 3 {
		dials("cyfr-locus/6")
	}
	if told() != 1 || !r.log.has(`it speaks "cyfr-locus/6" and this Locus `+locusstream.ALPN) {
		t.Fatalf("the log was told %q", r.log.all())
	}
}

// strangers are how many connections have a place whose hello was not taken yet,
// and how many of them something was heard of.
func (r *serviceRig) strangers() (all, spoke int) {
	r.homes.mu.Lock()
	defer r.homes.mu.Unlock()
	for _, it := range r.homes.strangers {
		if it.is.Load() == heard {
			spoke++
		}
	}
	return len(r.homes.strangers), spoke
}

// connects is n connections from an address, one after another, each of which
// says says and nothing more.
func (r *serviceRig) connects(n int, from, says string) (made []net.Conn) {
	r.t.Helper()
	d := net.Dialer{LocalAddr: &net.TCPAddr{IP: net.ParseIP(from)}}
	for range n {
		c, err := d.Dial("tcp4", r.address)
		if err != nil {
			r.t.Fatal(err)
		}
		r.t.Cleanup(func() { _ = c.Close() })
		if _, err := io.WriteString(c, says); err != nil {
			r.t.Fatal(err)
		}
		made = append(made, c)
	}
	return made
}

// Strangers are few at once, and each has a moment. Those that say nothing keep no
// home out that shares their address: one more takes the place of the one that has
// been silent longest.
func TestStrangersThatSayNothingKeepNoHomeOut(t *testing.T) {
	r := startServiceAlone(t, runtimetest.Start(t))
	strangers := func() int { all, _ := r.strangers(); return all }
	raw := r.connects(1, "127.0.0.1", "")
	r.waitUntil("the first taken", func() bool { return strangers() == 1 })
	raw = append(raw, r.connects(maxOfOneHost-1, "127.0.0.1", "")...)
	r.waitUntil("all taken", func() bool { return strangers() == maxOfOneHost })
	r.welcome, r.stream = r.dials(r.host)
	if !closedWithin(raw[0], 2*time.Second) {
		t.Fatal("the one silent longest kept its place")
	}
	raw = append(raw, r.connects(3*maxOfOneHost, "127.0.0.1", "")...)
	r.waitUntil("the last of them taken", func() bool { return closedWithin(raw[3*maxOfOneHost-1], 2*time.Second) })
	if n := strangers(); n > maxOfOneHost {
		t.Fatalf("%d strangers of one address are here", n)
	}
	r.dials(r.host)
	if status, _ := r.joins(runtimetest.Start(t)).ask("status", map[string]any{}); status != 200 {
		t.Fatal("another home did not come in")
	}
	began := time.Now()
	for _, c := range raw {
		if !closedWithin(c, stream.GreetedWithin+5*time.Second) {
			t.Fatalf("a connection that says nothing is still there after %v", time.Since(began))
		}
	}
	r.waitUntil("nobody left", func() bool { return strangers() == 0 })
}

// slowly dials for host over a line that passes the first byte of what it says and
// holds the rest until goes is closed, and answers what came of it.
func (r *serviceRig) slowly(host *runtimetest.Host, goes <-chan struct{}) <-chan error {
	r.t.Helper()
	line, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { _ = line.Close() })
	go func() {
		near, err := line.Accept()
		if err != nil {
			return
		}
		defer near.Close()
		far, err := net.Dial("tcp4", r.address)
		if err != nil {
			return
		}
		defer far.Close()
		if _, err := io.CopyN(far, near, 1); err != nil {
			return
		}
		<-goes
		go func() { _, _ = io.Copy(far, near); _ = far.Close() }()
		_, _ = io.Copy(near, far)
	}()
	welcomed := make(chan error, 1)
	go func() {
		_, _, err := host.Dial(line.Addr().String(), r.loci, host.Key(testService))
		welcomed <- err
	}()
	return welcomed
}

// A home that is slow to say who it is keeps its place beside any number of
// connections of its address that say nothing, whichever came first.
func TestASlowHomeKeepsItsPlaceBesideSilentOnes(t *testing.T) {
	for _, first := range []int{0, maxOfOneHost - 1} {
		t.Run(fmt.Sprintf("%d before it", first), func(t *testing.T) {
			r := startServiceAlone(t, runtimetest.Start(t))
			r.connects(first, "127.0.0.1", "")
			r.waitUntil("those before it taken", func() bool { all, _ := r.strangers(); return all == first })
			goes := make(chan struct{})
			welcomed := r.slowly(r.host, goes)
			r.waitUntil("the home heard", func() bool { all, heard := r.strangers(); return all == first+1 && heard == 1 })
			later := r.connects(2*maxOfOneHost, "127.0.0.1", "")
			if !closedWithin(later[0], 2*time.Second) {
				t.Fatal("a silent one kept its place as the last came")
			}
			close(goes)
			if err := <-welcomed; err != nil {
				t.Fatalf("the home was put out: %v", err)
			}
		})
	}
}

// A connection that is heard just as it is chosen to give its place up keeps it, and
// the next silent one gives its own.
func TestAStrangerHeardAsItIsChosenKeepsItsPlace(t *testing.T) {
	r := startServiceAlone(t, runtimetest.Start(t))
	first := r.connects(1, "127.0.0.1", "")[0]
	r.waitUntil("the first taken", func() bool { all, _ := r.strangers(); return all == 1 })
	var chosen []*stranger
	r.homes.mu.Lock()
	r.homes.chosen = func(it *stranger) {
		if chosen = append(chosen, it); len(chosen) > 1 {
			return
		}
		if _, err := io.WriteString(first, "\x16"); err != nil {
			t.Error(err)
		}
		for deadline := time.Now().Add(bounded); it.is.Load() == silent && time.Now().Before(deadline); {
			time.Sleep(time.Millisecond) // sleep-ok: a bounded condition's poll
		}
	}
	r.homes.mu.Unlock()
	others := r.connects(maxOfOneHost, "127.0.0.1", "")
	if !closedWithin(others[0], 2*time.Second) {
		t.Fatal("the next silent one kept its place")
	}
	if all, spoke := r.strangers(); all != maxOfOneHost || spoke != 1 || len(chosen) != 2 || chosen[0] == chosen[1] {
		t.Fatalf("%d strangers are here, %d of them heard, and %d were chosen", all, spoke, len(chosen))
	}
	if closedWithin(first, 100*time.Millisecond) {
		t.Fatal("the one that was heard was put out")
	}
}

// What was put out while it was silent is heard no more, whatever had come of it.
func TestWhatIsPutOutIsNotHeard(t *testing.T) {
	near, far := net.Pipe()
	defer far.Close()
	it := &stranger{Conn: near}
	go func() { _, _ = io.WriteString(far, "\x16") }()
	it.is.Store(putOut)
	if n, err := it.Read(make([]byte, 1)); n != 0 || !errors.Is(err, net.ErrClosed) || it.is.Load() != putOut {
		t.Fatalf("it read %d bytes, %v", n, err)
	}
}

// Where every place there is is taken, a silent connection of any address makes
// room for a home of another, though the address with the most has no silent one;
// only where nobody is silent is one more closed as it comes.
func TestAHomeComesInWhileAnyStrangerIsSilent(t *testing.T) {
	r := startServiceAlone(t, runtimetest.Start(t))
	const said = "\x16"
	r.connects(maxOfOneHost, "127.0.0.2", said)
	silent := r.connects(2, "127.0.0.3", "")
	for n := range 4 {
		r.connects([]int{12, 12, 12, 10}[n], fmt.Sprintf("127.0.0.%d", 4+n), said)
	}
	r.waitUntil("every place taken", func() bool {
		all, heard := r.strangers()
		return all == maxStrangers && heard == maxStrangers-len(silent)
	})
	if _, _, err := r.host.Dial(r.address, r.loci, r.key); err != nil {
		t.Fatalf("the home did not come in: %v", err)
	}
	if !closedWithin(silent[0], 2*time.Second) {
		t.Fatal("the one silent longest kept its place")
	}
	r.connects(1, "127.0.0.8", said)
	r.waitUntil("every place taken again", func() bool { all, _ := r.strangers(); return all == maxStrangers })
	r.connects(1, "127.0.0.9", said)
	if !closedWithin(silent[1], 2*time.Second) {
		t.Fatal("the last silent one kept its place")
	}
	r.waitUntil("nobody silent", func() bool { all, heard := r.strangers(); return all == maxStrangers && heard == all })
	if !closedWithin(r.connects(1, "127.0.0.10", "")[0], 2*time.Second) {
		t.Fatal("one more has a place though nobody is silent")
	}
}

// A Locus whose keeper cannot say who it is serves no homes.
func TestALocusThatDoesNotKnowItselfServesNoHomes(t *testing.T) {
	r := startServiceAlone(t, runtimetest.Start(t))
	k := newPoolKeeper(t)
	k.inner.homes = locushomes.Folder(fmt.Sprintf("%s/none/there", t.TempDir()))
	if _, err := NewHomes(context.Background(), r.svc, k, r.log); err == nil {
		t.Fatal("it serves homes")
	}
}
