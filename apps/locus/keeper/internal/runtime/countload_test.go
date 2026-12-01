// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The count under load: the service at its listener, its
// starts signed and posted over HTTP, real runners under the direct
// launcher, and as many runs at once as the service is ever asked for, each
// holding fetches an upstream answers after a second. The upstream holds a
// case's first fetches until the service holds the case's figure of them
// at once (fetchGate), so each case proves that many are held whatever the
// spread of its first starts. From that release each case runs for
// loadWindow and holds that no run is lost (every start is answered ok, and
// every run closes clean with the answer it was given, no runner reported)
// and that every loop completes a run at least every loadGap (a question
// loop, whose run waits questionHeld by design, every questionHeld and
// loadGap).

const (
	// loadWindow is how long each case keeps its loops starting runs, from
	// its fetches' release.
	loadWindow = 90 * time.Second
	// loadGap is the longest a loop may go without a run completing: from
	// the release (or its start, if later) to its first completion, and
	// between two.
	loadGap = 5 * time.Second
	// gateBound is the longest a case waits, from its start, for the
	// service to hold its figure of fetches at once: past the time the
	// cases take to reach it (under 2 s here, under the race detector at
	// one processor too), and under the 30 s a runner waits for a fetch's
	// answer, so a fetch held at the gate is never lost to that wait.
	gateBound = 20 * time.Second
	// upstreamThinks is how long the upstream holds each fetch.
	upstreamThinks = time.Second
	// pageBytes is the size of the page the upstream answers.
	pageBytes = 1024
	// questionHeld is how long the host holds each question_wait, the
	// longest a runner asks CYFR to hold one (question.rs).
	questionHeld = 20 * time.Second
	// runBound is the longest a start or a run is waited for before it is
	// called lost: past every gap the cases allow.
	runBound = 45 * time.Second
)

// loadRig is a service sized for one case's runs, over real runners, its
// host telling each run's close to the loop waiting for it.
type loadRig struct {
	*serviceRig
	count *count.Count
	// fetch is the call document of a fetch of the upstream: the probe's
	// test:probe/api@0.1.0#in-turn with one fetch, its body read whole.
	fetch string

	mu sync.Mutex
	// closes is where each attempt's complete goes, by attempt.
	closes map[string]chan map[string]any
	// parents are the runs whose children the host admits, by attempt.
	parents map[string]runtimetest.Attempt
	// peak is the most the count held at once.
	peak atomic.Int64
	// gate holds the case's first fetches until its figure is held at once.
	gate *fetchGate
	// The cases' reagents: the probe, which fetches once or calls its
	// children, and the question probe.
	probe, questionProbe []byte
}

// fetchGate holds every fetch that reaches the upstream until figure of
// them are held at once, or gateBound has passed.
type fetchGate struct {
	figure int64
	opened chan struct{}

	mu      sync.Mutex
	held    int64 // fetches the upstream holds now
	most    int64 // the most it held at once before the gate opened
	open    bool
	reached bool // the gate opened because figure were held
	at      time.Time
}

func newFetchGate(figure int64) *fetchGate {
	return &fetchGate{figure: figure, opened: make(chan struct{})}
}

// arrive counts a fetch in, opening the gate if it makes the figure, and
// answers whether the gate was shut when it came.
func (g *fetchGate) arrive() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.held++
	shut := !g.open
	if shut {
		g.most = max(g.most, g.held)
		if g.held >= g.figure {
			g.openLocked(true)
		}
	}
	return shut
}

func (g *fetchGate) leave() {
	g.mu.Lock()
	g.held--
	g.mu.Unlock()
}

// release opens the gate, reached saying whether by its figure.
func (g *fetchGate) release(reached bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.openLocked(reached)
}

func (g *fetchGate) openLocked(reached bool) {
	if !g.open {
		g.open, g.reached, g.at = true, reached, time.Now()
		close(g.opened)
	}
}

// startLoad starts a service whose pool holds runners, and the warm
// floor's beside them, with a loopback upstream that holds its first
// fetches until figure are held at once and then answers each fetch after
// upstreamThinks.
func startLoad(t *testing.T, runners int, figure int64) *loadRig {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	lr := &loadRig{gate: newFetchGate(figure)}
	upstream := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		// A fetch that finds the gate shut is answered as it opens; one after,
		// once the upstream has thought.
		wait := lr.gate.opened
		if !lr.gate.arrive() {
			thought := make(chan struct{})
			time.AfterFunc(upstreamThinks, func() { close(thought) })
			wait = thought
		}
		defer lr.gate.leave()
		select {
		case <-wait:
		case <-req.Context().Done():
			return
		}
		_, _ = w.Write([]byte(page))
	}), ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = upstream.Serve(ln) }()
	t.Cleanup(func() { _ = upstream.Close() })

	var answering *count.Count
	r := startService(t, realRunners, func(o *ServiceOptions) {
		// The floor is counted beside the loops' runners, or each refill of it
		// has a kept runner give way and most runs start on a fresh runner
		// that compiles its reagent anew.
		o.Keeper.(*poolKeeper).uids = runners + admission.FloorRunners
		answering = o.Count
	})
	lr.serviceRig, lr.count = r, answering
	lr.fetch = fmt.Sprintf(`{"function":"test:probe/api@0.1.0#in-turn","args":{"ops":[{"fetch":{"method":"get","url":"http://api.test:%d/page",`+
		`"headers":[],"body":"","fill":0,"end":true}}]}}`, ln.Addr().(*net.TCPAddr).Port)
	lr.closes, lr.parents = map[string]chan map[string]any{}, map[string]runtimetest.Attempt{}
	lr.probe = component(t, "probe/probe.wasm")
	lr.questionProbe = component(t, "question_probe/question_probe.wasm")
	r.host.Pins(map[string]string{"api.test": "127.0.0.1"}, time.Hour)
	r.host.Script("complete", func(args map[string]any, call runtimetest.Call) runtimetest.Answer {
		attempt, _ := call.Fields["attempt"].(string)
		lr.mu.Lock()
		c := lr.closes[attempt]
		lr.mu.Unlock()
		if c != nil {
			select {
			case c <- args: // never blocks the host: one close is all a loop waits for
			default:
			}
		}
		outcome, _ := args["outcome"].(map[string]any)
		return runtimetest.Ok(outcome["output"])
	})
	r.host.Script("admit_child", func(args map[string]any, call runtimetest.Call) runtimetest.Answer {
		attempt, _ := call.Fields["attempt"].(string)
		lr.mu.Lock()
		parent, ok := lr.parents[attempt]
		lr.mu.Unlock()
		// The child's input is its call document: the function and args
		// its parent called it with.
		input, _ := wirejson.Write(map[string]any{"function": args["function"], "args": args["args"]})
		if !ok || input == nil {
			return runtimetest.Refuse("guest_error", map[string]any{"type": "dispatch_error", "message": "no parent of the case's"})
		}
		child := r.host.Attempt(runtimetest.AttemptOptions{Parent: &parent, Component: lr.probe,
			Input: input, Egress: openEgress})
		return runtimetest.Admitted(offTest{t}, parent, child)
	})
	return lr
}

// fetching is an attempt of athanor's that holds one fetch of the upstream
// and answers the upstream's page.
func (lr *loadRig) fetching(athanor string) runtimetest.Attempt {
	return lr.attempt(lr.probe, func(o *runtimetest.AttemptOptions) {
		o.Input, o.Egress, o.AthanorID = []byte(lr.fetch), openEgress, athanor
	})
}

// parent is an attempt of athanor's: a reagent that calls children
// children together, each a run holding one fetch of the upstream, and
// waits for them all: the shape that lost runs while a held fetch could
// take the room host-call answers wait for.
func (lr *loadRig) parent(athanor string, children int) runtimetest.Attempt {
	// Read as the wire reads it, so the fetch's integers stay integers
	// wirejson writes (encoding/json would make them floats it refuses).
	fetch, err := wirejson.Object([]byte(lr.fetch))
	if err != nil {
		lr.t.Fatal(err)
	}
	args, err := wirejson.Write(fetch["args"])
	if err != nil {
		lr.t.Fatal(err)
	}
	child := map[string]any{"child": map[string]any{"reference": "r:local.fetch:0.1.0", "function": fetch["function"], "args": string(args)}}
	ops := make([]any, children)
	for i := range ops {
		ops[i] = child
	}
	input, err := wirejson.Write(map[string]any{"function": "test:probe/api@0.1.0#together", "args": map[string]any{"ops": ops}})
	if err != nil {
		lr.t.Fatal(err)
	}
	a := lr.attempt(lr.probe, func(o *runtimetest.AttemptOptions) {
		o.AthanorID, o.Input = athanor, input
	})
	lr.mu.Lock()
	lr.parents[a.Assignment.Attempt] = a
	lr.mu.Unlock()
	return a
}

// question is an attempt of athanor's that asks its person once and is
// answered after the host holds its wait questionHeld.
func (lr *loadRig) question(athanor string) runtimetest.Attempt {
	return lr.attempt(lr.questionProbe, func(o *runtimetest.AttemptOptions) {
		o.AthanorID = athanor
		o.Input = []byte(`{"function":"api#run","args":{"statements":["DROP TABLE users"]}}`)
	})
}

// holdQuestions has the host leave every question open at its ask, and
// hold each question_wait questionHeld before it answers allowed.
func (lr *loadRig) holdQuestions() {
	lr.host.Answer("question_ask", runtimetest.Ok(map[string]any{"pending": true}))
	lr.host.Answer("question_wait", runtimetest.After(questionHeld, runtimetest.Ok(map[string]any{"answer": "allowed"})))
}

// startQuiet posts a's start, signed, from any goroutine, and answers why
// it was not answered ok, "" when it was.
func (lr *loadRig) startQuiet(a runtimetest.Attempt) string {
	body, err := wirejson.Write(workerwire.RequestBody("start", lr.startArgs(a)))
	if err != nil {
		return err.Error()
	}
	req, err := http.NewRequest(http.MethodPost, lr.url+workerwire.WorkerRoute("start"), bytes.NewReader(body))
	if err != nil {
		return err.Error()
	}
	req.Header.Set(workerwire.AuthHeader, lr.sign(body))
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: runBound}
	resp, err := client.Do(req)
	if err != nil {
		return err.Error()
	}
	defer resp.Body.Close()
	answer, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if resp.StatusCode != 200 || string(answer) != `{"v":4,"ok":true}` {
		return fmt.Sprintf("answered %d %s", resp.StatusCode, answer)
	}
	return ""
}

// loop is one loop's account: its runs completed and the longest it went
// without one.
type loop struct {
	name    string
	runs    int
	largest time.Duration
	lost    string
}

// window is a case's run time: from its release to its stop, both set
// before ready closes.
type window struct {
	ready      chan struct{}
	from, stop time.Time
}

// run keeps starting runs mint makes, one at a time, each as the last
// completes, until w's stop; a run that is not started, does not close
// within runBound, or whose close check refuses is lost, and ends the loop.
func (lr *loadRig) run(l *loop, w *window, mint func() runtimetest.Attempt, check func(map[string]any) string) {
	started := time.Now()
	var last time.Time
	for {
		a := mint()
		closed := make(chan map[string]any, 1)
		lr.mu.Lock()
		lr.closes[a.Assignment.Attempt] = closed
		lr.mu.Unlock()
		if why := lr.startQuiet(a); why != "" {
			l.lost = "its start " + why
			return
		}
		var args map[string]any
		select {
		case args = <-closed:
		case <-time.After(runBound):
			l.lost = fmt.Sprintf("its run %s did not close within %v", a.Assignment.ExecutionID, runBound)
			return
		}
		lr.mu.Lock()
		delete(lr.closes, a.Assignment.Attempt)
		lr.mu.Unlock()
		if why := check(args); why != "" {
			l.lost = "its run " + a.Assignment.ExecutionID + " " + why
			return
		}
		now := time.Now()
		<-w.ready
		if last.IsZero() {
			last = started
			if w.from.After(last) {
				last = w.from
			}
		}
		l.runs++
		l.largest = max(l.largest, now.Sub(last))
		last = now
		if !now.Before(w.stop) {
			return
		}
		time.Sleep(250 * time.Millisecond) // sleep-ok: a loop's pause between a close and its next start, as a person's next run comes
	}
}

// closedClean refuses a close that is not a clean one answering want.
func closedClean(want func(output any) bool) func(map[string]any) string {
	return func(args map[string]any) string {
		outcome, _ := args["outcome"].(map[string]any)
		if outcome == nil || !want(outcome["output"]) {
			closed := fmt.Sprint(outcome)
			if len(closed) > 400 {
				closed = closed[:400] + "…"
			}
			return "closed " + closed
		}
		return ""
	}
}

// page is what the upstream answers each fetch.
var page = strings.Repeat("x", pageBytes)

// pageAnswered is a fetch run's output: the probe's one fetch answered
// 200 with the upstream's page whole.
func pageAnswered(output any) bool {
	o, _ := output.(map[string]any)
	results, _ := o["results"].([]any)
	if len(results) != 1 {
		return false
	}
	r, _ := results[0].(map[string]any)
	ok, _ := r["ok"].(map[string]any)
	fetched, _ := ok["fetched"].(map[string]any)
	body, _ := fetched["body"].(string)
	got, err := base64.StdEncoding.DecodeString(body)
	return fetched != nil && fmt.Sprint(fetched["status"]) == "200" && err == nil && string(got) == page
}

// calledAll is a parent's output whose every child answered with the
// upstream's page.
func calledAll(children int) func(any) bool {
	return func(output any) bool {
		o, _ := output.(map[string]any)
		results, _ := o["results"].([]any)
		if len(results) != children {
			return false
		}
		for _, r := range results {
			r, _ := r.(map[string]any)
			ok, _ := r["ok"].(map[string]any)
			text, _ := ok["text"].(string)
			var child any
			if json.Unmarshal([]byte(text), &child) != nil || !pageAnswered(child) {
				return false
			}
		}
		return true
	}
}

// allowed is the question probe's output when its ask was allowed.
func allowed(output any) bool {
	return strings.Contains(fmt.Sprint(output), "allowed")
}

// watch samples what the count holds until stop, keeping the peak.
func (lr *loadRig) watch(stop <-chan struct{}) {
	for {
		lr.peak.Store(max(lr.peak.Load(), lr.count.Held()))
		select {
		case <-stop:
			return
		case <-time.After(50 * time.Millisecond):
		}
	}
}

// load runs every group of loops at once, for loadWindow from the gate's
// release, and fails the test for a gate its figure did not open within
// gateBound, a run lost, a loop past its gap, a run reported or failed, a
// call the host refused, or a count not given back.
func (lr *loadRig) load(groups ...group) {
	lr.t.Helper()
	w := &window{ready: make(chan struct{})}
	begun := time.Now()
	bound := time.AfterFunc(gateBound, func() { lr.gate.release(false) })
	defer bound.Stop()
	sampled := make(chan struct{})
	go lr.watch(sampled)
	var wg sync.WaitGroup
	var loops [][]*loop
	for _, g := range groups {
		var ls []*loop
		for i := range g.loops {
			l := &loop{name: fmt.Sprintf("%s %d", g.name, i)}
			ls = append(ls, l)
			athanor := fmt.Sprintf("ath_%s_%d", strings.ReplaceAll(g.name, " ", "_"), i)
			wg.Add(1)
			go func() {
				defer wg.Done()
				lr.run(l, w, func() runtimetest.Attempt { return g.mint(athanor) }, g.check)
			}()
		}
		loops = append(loops, ls)
	}
	<-lr.gate.opened
	lr.gate.mu.Lock()
	reached, most := lr.gate.reached, lr.gate.most
	w.from = lr.gate.at
	lr.gate.mu.Unlock()
	w.stop = w.from
	if reached {
		w.stop = w.from.Add(loadWindow)
	} else {
		lr.t.Errorf("the service held %d fetches at once at most within %v, short of the case's %d", most, gateBound, lr.gate.figure)
	}
	close(w.ready)
	wg.Wait()
	close(sampled)
	for gi, g := range groups {
		runs := 0
		var largest time.Duration
		for _, l := range loops[gi] {
			runs += l.runs
			largest = max(largest, l.largest)
			if l.lost != "" {
				lr.t.Errorf("%s lost a run: %s", l.name, l.lost)
			} else if l.largest > g.gap {
				lr.t.Errorf("%s went %v without a run completing, past %v", l.name, l.largest, g.gap)
			}
		}
		lr.t.Logf("%s: %d loops, %d runs (%.1f a second), the largest gap %v", g.name, g.loops, runs,
			float64(runs)/loadWindow.Seconds(), largest)
	}
	lr.t.Logf("the count held %d bytes at most; the gate opened %v after the case began, %d fetches held at once",
		lr.peak.Load(), w.from.Sub(begun).Round(time.Millisecond), most)
	if fails := lr.host.Requests("fail"); len(fails) > 0 {
		lr.t.Errorf("%d runs failed, the first %v", len(fails), fails[0].Args)
	}
	for _, req := range lr.host.Requests("") {
		if req.Refused != "" {
			lr.t.Errorf("the host refused a %s: %s", req.Op, req.Refused)
			break
		}
	}
	lr.awaitReports()
	if reports := lr.reports(); len(reports) > 0 {
		lr.t.Errorf("%d runners were reported, the first %v", len(reports), reports[0])
	}
	lr.waitUntil("the count given back", func() bool { return lr.count.Held() == 0 })
}

// offTest is a test as code off its goroutine may fail it: a fatal failure
// is told as an error and that code goes on, since FailNow ends only the
// test's own goroutine.
type offTest struct{ testing.TB }

func (o offTest) Fatal(args ...any)                 { o.TB.Helper(); o.TB.Error(args...) }
func (o offTest) Fatalf(format string, args ...any) { o.TB.Helper(); o.TB.Errorf(format, args...) }

// group is a case's loops of one kind: how many, what each run is, what
// its close must answer, and the longest a loop may go without one.
type group struct {
	name  string
	loops int
	mint  func(athanor string) runtimetest.Attempt
	check func(map[string]any) string
	gap   time.Duration
}

func fetchLoops(lr *loadRig) group {
	return group{name: "fetch", loops: 48, mint: lr.fetching, check: closedClean(pageAnswered), gap: loadGap}
}

// 48 loops, each its own athanor, each run holding one fetch the upstream
// answers after a second: none is lost, and each loop completes a run at
// least every 5 s.
func TestTheCountUnderLoadKeepsFortyEightRunnersEachHoldingAFetch(t *testing.T) {
	lr := startLoad(t, 48, 48)
	lr.load(fetchLoops(lr))
}

// Four loops of a reagent calling eight children together, each child
// holding one fetch the upstream answers after a second, 32 fetches held
// at once: none is lost, and each loop completes a parent at least every
// 5 s.
func TestTheCountUnderLoadKeepsFourParentsOfEightFetchingChildren(t *testing.T) {
	lr := startLoad(t, 4, 32)
	lr.load(group{name: "children", loops: 4, mint: func(athanor string) runtimetest.Attempt { return lr.parent(athanor, 8) },
		check: closedClean(calledAll(8)), gap: loadGap})
}

// The 48 fetching loops beside 16 question runs whose question_wait the
// host holds 20 s each: no run of either is lost, each fetching loop still
// completes a run at least every 5 s, and each question loop one at least
// every 25 s, its wait's 20 s and the same 5 s.
func TestTheCountUnderLoadKeepsFetchesBesideSixteenHeldQuestions(t *testing.T) {
	lr := startLoad(t, 48+16, 48)
	lr.holdQuestions()
	lr.load(fetchLoops(lr), group{name: "question", loops: 16, mint: lr.question, check: closedClean(allowed),
		gap: questionHeld + loadGap})
}
