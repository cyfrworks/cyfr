// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// A build's run through the role's own client, on a channel and a relay
// the test plays: what the run makes of what keeperclient makes of the
// wire.

const relaySpawnID = "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd"

// relayRun is one Run through a real client whose keeper and relay the
// test is.
type relayRun struct {
	t      *testing.T
	client *testLog // the client's own log
	keeper net.Conn
	lines  *bufio.Reader
	relay  net.Conn
	budget uint64
	done   chan struct{}
	built  Built
	err    error
	mu     sync.Mutex
	heard  []string
}

// startRelayRun runs plan, its deadline at deadline, until its relay has
// attached: the spawn answered made, the relay dialed with its token and,
// when readStdin, the run's stdin read to its end. Each output's path and
// each line of the build's log the run hands is heard in order, once hold
// (when not nil) returned for it.
func startRelayRun(t *testing.T, plan *Plan, deadline time.Time, readStdin bool, hold func(heard string)) *relayRun {
	t.Helper()
	return startRelayRunOn(t, nil, plan, deadline, readStdin, hold)
}

// startRelayRunOn is startRelayRun whose run asks the keeper wrap (when not
// nil) makes of the client's.
func startRelayRunOn(t *testing.T, wrap func(Keeper) Keeper, plan *Plan, deadline time.Time, readStdin bool, hold func(heard string)) *relayRun {
	t.Helper()
	c, keeper, lines, log := channelPeerLogged(t)
	r := &relayRun{t: t, client: log, keeper: keeper, lines: lines, budget: uint64(time.Until(deadline).Milliseconds()), done: make(chan struct{})}
	k := Keepers(c)
	if wrap != nil {
		k = wrap(k)
	}
	go func() {
		defer close(r.done)
		r.built, r.err = Run(context.Background(), k, plan, RunOptions{Place: "build-1", Deadline: deadline,
			BudgetMs: r.budget, Cap: testCap, Log: &testLog{}, Hand: func(line []byte) error {
				var l struct{ Type, Stage, Path, Message string }
				if err := json.Unmarshal(line, &l); err != nil {
					return err
				}
				heard := ""
				switch {
				case l.Type == "output":
					heard = "output:" + l.Path
				case l.Stage == stageOutput:
					heard = "log:" + l.Message
				default:
					return nil
				}
				if hold != nil {
					hold(heard)
				}
				r.mu.Lock()
				r.heard = append(r.heard, heard)
				r.mu.Unlock()
				return nil
			}})
	}()
	req := r.request(10 * time.Second)
	r.reply(protocol.NewSpawned(req.ID, relaySpawnID, 20001, 41))
	relay, err := net.Dial("unix", req.Attach.Path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { relay.Close() })
	if err := frame.Write(relay, frame.StreamAttach, []byte(req.Attach.Token)); err != nil {
		t.Fatal(err)
	}
	if readStdin {
		_ = relay.SetReadDeadline(time.Now().Add(10 * time.Second))
		buf := make([]byte, frame.MaxPayload)
		for {
			stream, data, err := frame.Read(relay, buf)
			if err != nil {
				t.Fatalf("the run's stdin: %v", err)
			}
			if stream == frame.StreamStdin && len(data) == 0 {
				break
			}
		}
	}
	r.relay = relay
	return r
}

// request is the client's next line on the keeper's channel, read within
// wait.
func (r *relayRun) request(wait time.Duration) protocol.Request {
	r.t.Helper()
	_ = r.keeper.SetReadDeadline(time.Now().Add(wait))
	line, err := r.lines.ReadBytes('\n')
	if err != nil {
		r.t.Fatalf("no line from the client: %v", err)
	}
	req, perr := protocol.ParseRequest(line[:len(line)-1])
	if perr != nil {
		r.t.Fatal(perr.Detail)
	}
	return *req
}

func (r *relayRun) reply(msg any) {
	r.t.Helper()
	line, err := protocol.Encode(msg)
	if err != nil {
		r.t.Fatal(err)
	}
	if _, err := r.keeper.Write(line); err != nil {
		r.t.Fatal(err)
	}
}

// ends writes wire to the relay's connection in one write and closes it:
// the build wrote it and ended.
func (r *relayRun) ends(wire []byte) {
	r.t.Helper()
	if _, err := r.relay.Write(wire); err != nil {
		r.t.Fatal(err)
	}
	r.relay.Close()
}

// exitedAndReleased is the keeper's exit, at code, and release.
func (r *relayRun) exitedAndReleased(code int) {
	r.reply(protocol.NewExited(relaySpawnID, &code, nil, nil))
	r.reply(protocol.NewReleased(relaySpawnID))
}

func (r *relayRun) answer() (Built, error) {
	r.t.Helper()
	select {
	case <-r.done:
	case <-time.After(30 * time.Second):
		r.t.Fatal("no answer")
	}
	return r.built, r.err
}

// noReplies is how many of the keeper's lines the client said were no
// reply.
func (r *relayRun) noReplies() int {
	n := 0
	for _, line := range r.client.all() {
		if strings.Contains(line, "is no reply") {
			n++
		}
	}
	return n
}

func (r *relayRun) said() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return strings.Join(r.heard, ",")
}

func framesOf(t *testing.T, frames ...[2]any) []byte {
	t.Helper()
	var wire []byte
	for _, f := range frames {
		var err error
		if wire, err = frame.Append(wire, f[0].(byte), f[1].([]byte)); err != nil {
			t.Fatal(err)
		}
	}
	return wire
}

// What one read of the build's connection carries reaches the build in the
// order the relay wrote it: an output, a line of its log, the next output
// (keeper.ex's each_frame).
func TestOneReadsFramesReachTheBuildInTheRelaysOrder(t *testing.T) {
	r := startRelayRun(t, tincturePlan(t, 10), time.Now().Add(time.Minute), true, nil)
	r.ends(framesOf(t,
		[2]any{frame.StreamStdout, tarOf(false, hdr{name: "dist/a", data: []byte("a")})},
		[2]any{frame.StreamStderr, []byte("between\n")},
		[2]any{frame.StreamStdout, tarOf(true, hdr{name: "dist/b", data: []byte("b")})}))
	r.exitedAndReleased(0)
	if built, err := r.answer(); err != nil || len(built.Outputs) != 2 {
		t.Fatalf("%+v, %v", built, err)
	}
	if got := r.said(); got != "output:a,log:between,output:b" {
		t.Fatalf("heard %s", got)
	}
}

// Stdout read past the deadline is the timeout frame by frame: the frame
// after one whose output's hand spent the rest of the budget, though the
// same read carried both, is not handed, and the build is released with no
// grace and answered timeout (keeper.ex's on_frame).
func TestAFramePastTheDeadlineIsTheTimeoutThoughOneReadCarriedIt(t *testing.T) {
	deadline := time.Now().Add(5 * time.Second)
	r := startRelayRun(t, tincturePlan(t, 10), deadline, true, func(heard string) {
		if heard == "output:a" {
			time.Sleep(time.Until(deadline) + 100*time.Millisecond) // sleep-ok: the first output's hand spends the rest of the budget
		}
	})
	r.ends(framesOf(t,
		[2]any{frame.StreamStdout, tarOf(false, hdr{name: "dist/a", data: []byte("a")})},
		[2]any{frame.StreamStdout, tarOf(true, hdr{name: "dist/b", data: []byte("b")})}))
	if req := r.request(10 * time.Second); req.Type != protocol.TypeRelease || req.GraceMs == nil || *req.GraceMs != 0 {
		t.Fatalf("the client sent %+v", req)
	}
	r.exitedAndReleased(0)
	_, err := r.answer()
	refusalIs(t, err, builderprotocol.Timeout(r.budget))
	if got := r.said(); got != "output:a" {
		t.Fatalf("heard %s", got)
	}
}

// The keeper's unknown_spawn for the build's spawn, whose relay ended,
// settles it as retired with no exit reported (keeper_vectors_test.exs:281).
func TestAnUnknownSpawnSettlesTheBuildAsRetiredWithNoExit(t *testing.T) {
	r := startRelayRun(t, tincturePlan(t, 10), time.Now().Add(time.Minute), true, nil)
	r.relay.Close()
	r.reply(protocol.NewError("", relaySpawnID, protocol.CodeUnknownSpawn))
	_, err := r.answer()
	refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (no_exit_reported)"))
}

// A keeper's lines of the wrong shape are no replies and change nothing:
// an exit with both a code and a signal, one without its memory, a release
// naming no spawn, each refused as it comes, the client saying so once;
// the right exit and release after them are still heard
// (keeper_vectors_test.exs:303).
func TestTheKeepersLinesOfTheWrongShapeAreIgnoredAndTheRightOnesHeard(t *testing.T) {
	r := startRelayRun(t, tincturePlan(t, 10), time.Now().Add(time.Minute), true, nil)
	r.relay.Close()
	one := 1
	for i, wrong := range []struct {
		reply any
		set   map[string]any
		drop  string
	}{
		{protocol.NewExited(relaySpawnID, &one, nil, nil), map[string]any{"signal": "SIGKILL"}, ""},
		{protocol.NewExited(relaySpawnID, &one, nil, nil), nil, "memory"},
		{protocol.NewReleased(relaySpawnID), nil, "spawn_id"},
	} {
		line, err := protocol.Encode(wrong.reply)
		if err != nil {
			t.Fatal(err)
		}
		var fields map[string]any
		if err := json.Unmarshal(line, &fields); err != nil {
			t.Fatal(err)
		}
		for k, v := range wrong.set {
			fields[k] = v
		}
		delete(fields, wrong.drop)
		raw, err := json.Marshal(fields)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := r.keeper.Write(append(raw, '\n')); err != nil {
			t.Fatal(err)
		}
		for until := time.Now().Add(10 * time.Second); r.noReplies() <= i; {
			if time.Now().After(until) {
				t.Fatalf("the keeper's line %d was taken as a reply; the client's log %q", i, r.client.all())
			}
			time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded wait for the client's word on the line
		}
	}
	r.exitedAndReleased(1)
	_, err := r.answer()
	refusalIs(t, err, builderprotocol.FailedStatus(1))
}

// A build that exits 0 having read none of its stdin, its relay ending
// while the run's stdin is still being written, is answered by its exit:
// its whole archive was read, and the failed write cut nothing.
func TestABuildThatExitsBeforeItsStdinIsAllWrittenIsAnsweredByItsExit(t *testing.T) {
	r := startRelayRun(t, tincturePlan(t, 8<<20), time.Now().Add(time.Minute), false, nil)
	time.Sleep(300 * time.Millisecond) // sleep-ok: the run's stdin fills the socket of a relay that reads none of it
	r.ends(framesOf(t,
		[2]any{frame.StreamStdout, tarOf(true, hdr{name: "dist/index.html", data: []byte("hi\n")})},
		[2]any{frame.StreamStdout, []byte{}},
		[2]any{frame.StreamStderr, []byte{}}))
	r.exitedAndReleased(0)
	built, err := r.answer()
	if err != nil || len(built.Outputs) != 1 || built.Outputs[0].Path != "index.html" {
		t.Fatalf("%+v, %v", built, err)
	}
}

// heldStdinFault is a keeper whose spawn's stdin write past its bound is
// told to the run only once the run has heard the keeper's release.
type heldStdinFault struct {
	Keeper
	timedOut, released chan struct{}
}

type heldStdinSpawn struct {
	Spawn
	k *heldStdinFault
}

func (k *heldStdinFault) Spawn(req protocol.Request) (Spawn, error) {
	sp, err := k.Keeper.Spawn(req)
	if err != nil {
		return nil, err
	}
	return heldStdinSpawn{sp, k}, nil
}

func (s heldStdinSpawn) Write(ctx context.Context, stream byte, data []byte) error {
	err := s.Spawn.Write(ctx, stream, data)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		close(s.k.timedOut)
		select {
		case <-s.k.released:
		case <-ctx.Done():
		}
	}
	return err
}

func (s heldStdinSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	e, err := s.Spawn.Next(ctx)
	if err == nil && e.Kind == keeperclient.EventReleased {
		close(s.k.released)
	}
	return e, err
}

// A stdin frame the relay does not take within its bound ends the build
// stdin_timeout however late the run hears it: here only after the build's
// exit 0 and its release, its whole archive read.
func TestAStdinFramePastItsBoundIsTheAnswerThoughTheExitAndReleaseCameFirst(t *testing.T) {
	k := &heldStdinFault{timedOut: make(chan struct{}), released: make(chan struct{})}
	r := startRelayRunOn(t, func(c Keeper) Keeper { k.Keeper = c; return k }, tincturePlan(t, 900<<10), time.Now().Add(time.Minute), false, nil)
	if _, err := r.relay.Write(framesOf(t, [2]any{frame.StreamStdout, tarOf(true, hdr{name: "dist/a", data: []byte("a")})})); err != nil {
		t.Fatal(err)
	}
	select {
	case <-k.timedOut:
	case <-time.After(30 * time.Second):
		t.Fatal("no stdin write passed its bound")
	}
	r.exitedAndReleased(0)
	_, err := r.answer()
	refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (stdin_timeout)"))
}

// lateRelay attaches as r's relay only once the keeper has reported the
// build exited 0, reads its stdin to its end and writes out.
func (r *relayRun) lateRelay(req protocol.Request, out []byte) *net.UnixConn {
	r.t.Helper()
	code := 0
	r.reply(protocol.NewExited(relaySpawnID, &code, nil, nil))
	relay, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: req.Attach.Path, Net: "unix"})
	if err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { relay.Close() })
	if err := frame.Write(relay, frame.StreamAttach, []byte(req.Attach.Token)); err != nil {
		r.t.Fatal(err)
	}
	_ = relay.SetReadDeadline(time.Now().Add(10 * time.Second))
	buf := make([]byte, frame.MaxPayload)
	for {
		stream, data, err := frame.Read(relay, buf)
		if err != nil {
			r.t.Fatalf("the run's stdin: %v", err)
		}
		if stream == frame.StreamStdin && len(data) == 0 {
			break
		}
	}
	if err := frame.Write(relay, frame.StreamStdout, out); err != nil {
		r.t.Fatal(err)
	}
	return relay
}

// startLateRun is a run, its deadline at deadline, whose spawn the keeper
// answered made: its spawn request.
func startLateRun(t *testing.T, deadline time.Time) (*relayRun, protocol.Request) {
	t.Helper()
	c, keeper, lines, log := channelPeerLogged(t)
	r := &relayRun{t: t, client: log, keeper: keeper, lines: lines, budget: uint64(time.Until(deadline).Milliseconds()), done: make(chan struct{})}
	go func() {
		defer close(r.done)
		r.built, r.err = Run(context.Background(), Keepers(c), tincturePlan(t, 10), RunOptions{Place: "build-1", Deadline: deadline,
			BudgetMs: r.budget, Cap: testCap, Log: &testLog{}, Hand: func([]byte) error { return nil }})
	}()
	req := r.request(10 * time.Second)
	r.reply(protocol.NewSpawned(req.ID, relaySpawnID, 20001, 41))
	return r, req
}

// A relay that attaches only after the keeper reported the build's exit,
// and is still being read at the deadline, is stopped there as any: the
// build released with no grace and answered timeout, its good archive
// though (keeper.ex's releasing wait, near 831).
func TestALateRelayStillReadAtTheDeadlineIsReleasedAndATimeout(t *testing.T) {
	r, req := startLateRun(t, time.Now().Add(2*time.Second))
	relay := r.lateRelay(req, tarOf(true, hdr{name: "dist/a", data: []byte("x")}))
	if q := r.request(10 * time.Second); q.Type != protocol.TypeRelease || q.GraceMs == nil || *q.GraceMs != 0 {
		t.Fatalf("at the deadline the client sent %+v", q)
	}
	relay.Close()
	r.reply(protocol.NewReleased(relaySpawnID))
	_, err := r.answer()
	refusalIs(t, err, builderprotocol.Timeout(r.budget))
}

// A relay that attaches only after the keeper reported the build's exit,
// and whose connection both ends have closed before the deadline, leaves
// only the keeper's retirement: no release is asked at the deadline, and
// the build is answered by its exit at the keeper's released, as
// Locus.Keeper answers it.
func TestALateRelayEndedBeforeTheDeadlineIsAnsweredByItsExitAtTheRelease(t *testing.T) {
	deadline := time.Now().Add(2 * time.Second)
	r, req := startLateRun(t, deadline)
	relay := r.lateRelay(req, tarOf(true, hdr{name: "dist/ok", data: []byte("ok")}))
	if err := relay.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if n, err := relay.Read(make([]byte, 1)); n != 0 || err == nil {
		t.Fatalf("the client's end: %d, %v", n, err)
	}
	if time.Until(deadline) <= 0 {
		t.Fatal("the connection's end came past the deadline")
	}
	_ = r.keeper.SetReadDeadline(deadline.Add(150 * time.Millisecond))
	if line, err := r.lines.ReadBytes('\n'); err == nil || len(line) != 0 {
		t.Fatalf("past the deadline, the relay ended, the client sent %q", line)
	}
	r.reply(protocol.NewReleased(relaySpawnID))
	if built, err := r.answer(); err != nil || len(built.Outputs) != 1 || built.Outputs[0].Path != "ok" {
		t.Fatalf("%+v, %v", built, err)
	}
}
