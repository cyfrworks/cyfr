// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// A build's run on a scripted keeper: each of its ends (Locus.Keeper's
// run/3 cases of keeper_test.exs and keeper_vectors_test.exs), on the
// bubble's clock, so a deadline, the attach's bound and the release's log
// pass at once.

// testLog is a Logger that keeps its lines.
type testLog struct {
	mu    sync.Mutex
	lines []string
}

func (l *testLog) add(level, format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, level+" "+fmt.Sprintf(format, args...))
}
func (l *testLog) Info(f string, a ...any)  { l.add("info", f, a...) }
func (l *testLog) Warn(f string, a ...any)  { l.add("warn", f, a...) }
func (l *testLog) Error(f string, a ...any) { l.add("error", f, a...) }
func (l *testLog) all() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]string(nil), l.lines...)
}

// scripted is a keeper the test plays: it records what it is asked, and
// its one spawn's events are the test's.
type scripted struct {
	mu       sync.Mutex
	placed   Placed
	placeErr error
	places   []protocol.Request
	drops    []string
	spawns   []protocol.Request
	spawnErr error
	sp       *scriptedSpawn
}

func (k *scripted) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	k.mu.Lock()
	k.places = append(k.places, req)
	placed, err := k.placed, k.placeErr
	k.mu.Unlock()
	if err == errWaitForever {
		<-ctx.Done()
		return Placed{}, ctx.Err()
	}
	return placed, err
}

var errWaitForever = errors.New("scripted: never answered")

func (k *scripted) Spawn(req protocol.Request) (Spawn, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.spawns = append(k.spawns, req)
	if k.spawnErr != nil {
		return nil, k.spawnErr
	}
	return k.sp, nil
}

func (k *scripted) Drop(id string) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.drops = append(k.drops, id)
}

// scriptedSpawn is a spawn whose events the test pushes.
type scriptedSpawn struct {
	events   chan keeperclient.Event
	mu       sync.Mutex
	taken    int
	released []int64
	stdin    bytes.Buffer
	frames   int
	ended    bool
	writeErr error // what a stdin write answers, once set
	cut      bool  // the client closed its connection under its reader
}

func newScriptedSpawn() *scriptedSpawn {
	return &scriptedSpawn{events: make(chan keeperclient.Event, 64)}
}

func (s *scriptedSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	select {
	case e, ok := <-s.events:
		if !ok {
			return keeperclient.Event{}, keeperclient.ErrSpawnDone
		}
		return e, nil
	case <-ctx.Done():
		return keeperclient.Event{}, ctx.Err()
	}
}

func (s *scriptedSpawn) Taken() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.taken++
}

func (s *scriptedSpawn) Write(ctx context.Context, stream byte, data []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if stream != frame.StreamStdin || len(data) > frame.MaxPayload || s.ended {
		return fmt.Errorf("scripted: a write of %d bytes to stream %d", len(data), stream)
	}
	if s.writeErr != nil {
		return s.writeErr
	}
	s.stdin.Write(data)
	s.frames++
	return nil
}

func (s *scriptedSpawn) EndStdin(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.ended = true
	return nil
}

func (s *scriptedSpawn) Release(graceMs int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.released = append(s.released, graceMs)
}

func (s *scriptedSpawn) Cut() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.cut
}

func (s *scriptedSpawn) state() (taken int, released []int64, ended bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.taken, append([]int64(nil), s.released...), s.ended
}

// harness is one Run on a scripted keeper, in a synctest bubble.
type harness struct {
	t      *testing.T
	k      *scripted
	sp     *scriptedSpawn
	log    *testLog
	cancel context.CancelFunc
	mu     sync.Mutex
	lines  []string
	hand   func(line []byte) error
	done   chan struct{}
	built  Built
	err    error
}

const testCap = 2

// startRun starts plan's run, setup (when not nil) first setting what the
// test's keeper and client do.
func startRun(t *testing.T, plan *Plan, deadline time.Duration, setup func(h *harness)) *harness {
	t.Helper()
	h := &harness{t: t, sp: newScriptedSpawn(), log: &testLog{}, done: make(chan struct{})}
	h.k = &scripted{sp: h.sp}
	if setup != nil {
		setup(h)
	}
	ctx, cancel := context.WithCancel(context.Background())
	h.cancel = cancel
	opts := RunOptions{Place: "build-0011223344556677", MemoryBytes: 1 << 30, Deadline: time.Now().Add(deadline),
		BudgetMs: uint64(deadline.Milliseconds()), Cap: testCap, Log: h.log,
		Hand: func(line []byte) error {
			if h.hand != nil {
				if err := h.hand(line); err != nil {
					return err
				}
			}
			h.mu.Lock()
			h.lines = append(h.lines, string(line))
			h.mu.Unlock()
			return nil
		}}
	go func() {
		defer close(h.done)
		h.built, h.err = Run(ctx, h.k, plan, opts)
	}()
	t.Cleanup(cancel)
	return h
}

func (h *harness) push(events ...keeperclient.Event) {
	for _, e := range events {
		h.sp.events <- e
	}
}

func (h *harness) running() bool {
	synctest.Wait()
	select {
	case <-h.done:
		return false
	default:
		return true
	}
}

// answer waits for Run's answer.
func (h *harness) answer() (Built, error) {
	h.t.Helper()
	<-h.done
	return h.built, h.err
}

func (h *harness) said() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	var out []string
	for _, line := range h.lines {
		if strings.Contains(line, `"type":"progress"`) {
			out = append(out, line)
		}
	}
	return out
}

func progressLine(t *testing.T, stage, message string) string {
	t.Helper()
	line, err := builderprotocol.EncodeProgress(stage, message)
	if err != nil {
		t.Fatal(err.Sentence())
	}
	return string(line)
}

func spawned() keeperclient.Event {
	return keeperclient.Event{Kind: keeperclient.EventSpawned, SpawnID: "sp-1"}
}
func attached() keeperclient.Event {
	return keeperclient.Event{Kind: keeperclient.EventAttached, SpawnID: "sp-1"}
}
func stdout(b []byte) keeperclient.Event {
	return keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStdout, Data: b}
}
func stderr(s string) keeperclient.Event {
	return keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStderr, Data: []byte(s)}
}
func exitedWith(code int) keeperclient.Event {
	return keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocol.NewExited("sp-1", &code, nil, nil)}
}
func killedBy(signal string, memory *string) keeperclient.Event {
	return keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocol.NewExited("sp-1", nil, &signal, memory)}
}
func released() keeperclient.Event {
	return keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: "sp-1"}
}

func refusalIs(t *testing.T, err error, want builderprotocol.Refusal) {
	t.Helper()
	if got := refusalOf(t, err); got != refusalLine(t, want) {
		t.Fatalf("answered %s, want %s", got, refusalLine(t, want))
	}
}

func unanswered(err error, failed bool) bool {
	var u *Unanswered
	return errors.As(err, &u) && u.Failed == failed
}

// tincturePlan is a tincture's plan whose source archive is n bytes or
// more.
func tincturePlan(t *testing.T, n int) *Plan {
	t.Helper()
	archive, err := pack(map[string][]byte{"package.json": []byte("{}"), "big": bytes.Repeat([]byte("s"), n)})
	if err != nil {
		t.Fatal(err)
	}
	return &Plan{language: "javascript", targetType: "tincture", archive: archive,
		argv:     []string{"/bin/sh", "-c", tinctureScript, "locus-build", noticesScript, noticesFile},
		env:      map[string]string{"RUSTUP_HOME": "/r"},
		announce: "Building tincture (npm ci && npm run build)..."}
}

// A run delivers its archive on stdin a frame at a time, then ends it, and
// answers its stdout as outputs, its log by line, the last unended line at
// the end, and its exit (keeper_test.exs:170, keeper_vectors_test.exs:175).
// Its spawn is the pool's, in its place, with its plan's argv and
// environment and no bound.
func TestARunDeliversStdinAndAnswersItsOutputsLogAndExit(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		plan := tincturePlan(t, 200_000)
		h := startRun(t, plan, time.Minute, nil)
		archive := tarOf(true, hdr{name: "dist/index.html", data: []byte("hi\n")})
		h.push(spawned(), attached(), stderr("hello\npart"), stdout(archive), exitedWith(0), released())
		built, err := h.answer()
		if err != nil {
			t.Fatal(err)
		}
		want := []builderprotocol.Output{{Path: "index.html", Size: 3, Digest: digestOf("hi\n")}}
		if built.Language != "javascript" || built.TargetType != "tincture" || !slicesEqual(built.Outputs, want) {
			t.Fatalf("built %+v", built)
		}
		taken, releases, ended := h.sp.state()
		if !bytes.Equal(h.sp.stdin.Bytes(), plan.archive) || !ended || h.sp.frames != (len(plan.archive)+frame.MaxPayload-1)/frame.MaxPayload {
			t.Fatalf("stdin %d of %d bytes in %d frames, ended %v", h.sp.stdin.Len(), len(plan.archive), h.sp.frames, ended)
		}
		if taken != 2 || len(releases) != 0 {
			t.Fatalf("taken %d, releases %v", taken, releases)
		}
		said := []string{progressLine(t, "preparing", "Preparing source files..."),
			progressLine(t, "compiling", "Building tincture (npm ci && npm run build)..."),
			progressLine(t, "output", "hello"), progressLine(t, "output", "part")}
		if got := h.said(); strings.Join(got, "\n") != strings.Join(said, "\n") {
			t.Fatalf("said %q", got)
		}
		if len(h.lines) != 5 || !strings.Contains(h.lines[3], `"type":"output"`) {
			t.Fatalf("lines %q", h.lines)
		}
		req := h.k.spawns[0]
		if req.Pool != Pool || req.Place != "build-0011223344556677" || !slicesEqual(req.Argv, plan.argv) ||
			len(req.Env) != 1 || req.Env["RUSTUP_HOME"] != "/r" || req.Rlimits != nil || req.Control || req.HomeMode != "" {
			t.Fatalf("spawn %+v", req)
		}
		if len(h.k.drops) != 0 {
			t.Fatalf("a place a spawn named was dropped: %v", h.k.drops)
		}
	})
}

func slicesEqual[T comparable](a, b []T) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// The next read is taken only once the last one's lines were: a reader
// that does not read holds the build where it is (keeper_test.exs:290).
func TestTheNextReadIsTakenOnlyOnceTheLastOnesLinesWere(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		hold := make(chan struct{})
		var holding bool
		h := startRun(t, tincturePlan(t, 10), time.Minute, func(h *harness) {
			h.hand = func(line []byte) error {
				if strings.Contains(string(line), "slow") && !holding {
					holding = true
					<-hold
				}
				return nil
			}
		})
		h.push(spawned(), attached(), stderr("slow\n"), stderr("next\n"))
		synctest.Wait()
		if taken, _, _ := h.sp.state(); taken != 0 {
			t.Fatalf("taken %d while the first read's line waits for its client", taken)
		}
		close(hold)
		synctest.Wait()
		if taken, _, _ := h.sp.state(); taken != 2 {
			t.Fatalf("taken %d once the client took the lines", taken)
		}
		h.push(exitedWith(1), released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.FailedStatus(1))
	})
}

// A client gone ends the build: its release with no grace, what its relay
// still carries taken and dropped, and the answer, nothing, only at the
// keeper's released (keeper_test.exs:223).
func TestAClientGoneReleasesWithNoGraceAndAnswersAtReleased(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), attached())
		synctest.Wait()
		h.cancel()
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		lines := len(h.lines)
		h.push(stderr("after\n"), stdout([]byte("x")))
		if !h.running() {
			t.Fatal("answered before the keeper's released")
		}
		h.push(exitedWith(0), released())
		if _, err := h.answer(); !unanswered(err, false) {
			t.Fatalf("answered %v", err)
		}
		if taken, releases, _ := h.sp.state(); taken != 2 || len(releases) != 1 || len(h.lines) != lines {
			t.Fatalf("taken %d, releases %v, lines after the cancel %d", taken, releases, len(h.lines)-lines)
		}
	})
}

// A line its client does not take is the client gone (builder_service's
// hand): the build ends as a cancel ends it.
func TestALineNotTakenEndsTheBuildAsTheClientGone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, func(h *harness) {
			h.hand = func(line []byte) error {
				if strings.Contains(string(line), "refuse") {
					return errors.New("the socket is gone")
				}
				return nil
			}
		})
		h.push(spawned(), attached(), stderr("refuse\n"))
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		h.push(released())
		if _, err := h.answer(); !unanswered(err, false) {
			t.Fatalf("answered %v", err)
		}
	})
}

// The deadline, while the build runs or before its relay attaches,
// releases it with no grace; it answers timeout naming its budget, at the
// keeper's released (keeper_test.exs:256, :333).
func TestTheDeadlineReleasesWithNoGraceAndAnswersTimeout(t *testing.T) {
	for _, relayAttached := range []bool{true, false} {
		t.Run(fmt.Sprint("attached ", relayAttached), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				h := startRun(t, tincturePlan(t, 10), 1500*time.Millisecond, nil)
				h.push(spawned())
				if relayAttached {
					h.push(attached())
				}
				time.Sleep(1499 * time.Millisecond)
				if _, releases, _ := h.sp.state(); len(releases) != 0 {
					t.Fatal("released before the deadline")
				}
				time.Sleep(2 * time.Millisecond)
				synctest.Wait()
				if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
					t.Fatalf("releases %v", releases)
				}
				h.push(killedBy("SIGKILL", nil), released())
				_, err := h.answer()
				refusalIs(t, err, builderprotocol.Timeout(1500))
			})
		})
	}
}

// Once the exit is heard, the relay's connection has ended: no deadline
// ends the wait for the keeper's released, and the exit decides.
func TestNoDeadlineEndsTheWaitForReleasedOnceTheExitIsHeard(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Second, nil)
		h.push(spawned(), attached(), exitedWith(3))
		time.Sleep(10 * time.Second)
		if !h.running() {
			t.Fatal("answered before released")
		}
		if _, releases, _ := h.sp.state(); len(releases) != 0 {
			t.Fatalf("an exited build released: %v", releases)
		}
		h.push(released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.FailedStatus(3))
	})
}

// A relay that attaches only after the exit is still read, and its reader
// stops at the deadline as one read before the exit: the build released
// with no grace at once and answered timeout at its release, its good
// archive though (keeper.ex's releasing wait, near 831).
func TestARelayAttachedAfterTheExitAndOpenAtTheDeadlineIsReleasedAndATimeout(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Second, nil)
		h.push(spawned(), exitedWith(0), attached(), stdout(tarOf(true, hdr{name: "dist/a", data: []byte("x")})))
		time.Sleep(time.Second) // sleep-ok: the bubble's clock reaches the deadline, the relay still open
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("at the deadline, releases %v", releases)
		}
		h.push(released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Timeout(1000))
	})
}

// A relay that does not attach within 25 s of the spawn is released with
// no grace, answered unavailable at the keeper's released (keeper.ex's
// attach bound, which no Elixir test held).
func TestARelayThatDoesNotAttachIsReleasedUnavailable(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Hour, nil)
		h.push(spawned())
		time.Sleep(attachWait - time.Millisecond)
		if _, releases, _ := h.sp.state(); len(releases) != 0 {
			t.Fatal("released before the attach's bound")
		}
		time.Sleep(2 * time.Millisecond)
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		h.push(released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (attach_timeout)"))
	})
}

// Stdout past its bound releases the build with no grace; once it is gone
// the line says so, and it is failed by SIGKILL (keeper_test.exs:266,
// builder.ex:589-595).
func TestStdoutPastItsBoundReleasesAndIsFailedBySIGKILL(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), attached(), stdout(make([]byte, maxOutputArchiveBytes+1)))
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		h.push(killedBy("SIGKILL", nil), released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.FailedSignal("SIGKILL"))
		said := h.said()
		if want := progressLine(t, "compiling", "the build's output passed 71303168 bytes and was refused"); said[len(said)-1] != want {
			t.Fatalf("said %q", said)
		}
	})
}

// An output refused as it arrives ends the build there, says why once it
// is gone, and is failed with status 0 (builder.ex:597-600).
func TestAnOutputRefusedAsItArrivesIsSaidAndFailedWithStatusZero(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), attached(), stdout(tarOf(true, hdr{name: "dist/../../x", data: []byte("x")})))
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		h.push(exitedWith(0), released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.FailedStatus(0))
		said := h.said()
		if said[len(said)-1] != progressLine(t, "compiling", "the build's output names an unsafe path") {
			t.Fatalf("said %q", said)
		}
	})
}

// A build that exits 0 having written no whole archive, or no output, is
// refused as its outputs are, after the exit.
func TestAnArchiveCutShortIsRefusedOnceTheBuildExits(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), attached(), stdout(tarOf(false, hdr{name: "dist/a", data: []byte("x")})), exitedWith(0), released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.FailedStatus(0))
		said := h.said()
		if said[len(said)-1] != progressLine(t, "compiling", "the build's output archive is unreadable") {
			t.Fatalf("said %q", said)
		}
	})
}

// An exit that is not 0 is failed with its status or its signal.
func TestAnExitThatIsNotZeroIsFailed(t *testing.T) {
	for _, c := range []struct {
		exit keeperclient.Event
		want builderprotocol.Refusal
	}{
		{exitedWith(7), builderprotocol.FailedStatus(7)},
		{killedBy("SIGSEGV", nil), builderprotocol.FailedSignal("SIGSEGV")},
	} {
		synctest.Test(t, func(t *testing.T) {
			h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
			h.push(spawned(), attached(), c.exit, released())
			_, err := h.answer()
			refusalIs(t, err, c.want)
		})
	}
}

// The kernel's word on a build's memory comes first, whatever the run was
// doing when it heard: at its bound the place's, above it machine or
// either (keeper_test.exs:191, keeper_vectors_test.exs:228).
func TestTheMemoryWordComesFirst(t *testing.T) {
	cause := func(s string) *string { return &s }
	for _, c := range []struct {
		memory *string
		stop   bool
		want   builderprotocol.Refusal
	}{
		{cause(protocol.MemoryCap), false, builderprotocol.MemoryAt(1 << 30)},
		{cause(protocol.MemoryCap), true, builderprotocol.MemoryAt(1 << 30)},
		{cause(protocol.MemoryMachine), false, builderprotocol.MemoryBy("machine")},
		{cause(protocol.MemoryEither), false, builderprotocol.MemoryBy("either")},
	} {
		synctest.Test(t, func(t *testing.T) {
			h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
			h.push(spawned(), attached())
			if c.stop {
				h.push(stdout(make([]byte, maxOutputArchiveBytes+1)))
			}
			h.push(killedBy("SIGKILL", c.memory), released())
			_, err := h.answer()
			refusalIs(t, err, c.want)
		})
	}
}

// A spawn the keeper refuses before making it is answered at once, nothing
// asked of it: capacity naming the slots' cap, a bound it cannot enforce
// as unavailable naming the option, any other refusal by its code
// (keeper_test.exs:149, :210, :493).
func TestASpawnRefusedUnmadeIsAnsweredAtOnce(t *testing.T) {
	for _, c := range []struct {
		code string
		want builderprotocol.Refusal
	}{
		{protocol.CodeCapacity, builderprotocol.Capacity(testCap)},
		{protocol.CodeMemoryUnavailable, builderprotocol.Unavailable(memoryUnavailable)},
		{protocol.CodeBadRequest, builderprotocol.Unavailable("cyfr-locus could not run the build (bad_request)")},
	} {
		synctest.Test(t, func(t *testing.T) {
			h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
			h.push(keeperclient.Event{Kind: keeperclient.EventRefused, Code: c.code})
			_, err := h.answer()
			refusalIs(t, err, c.want)
			if _, releases, _ := h.sp.state(); len(releases) != 0 {
				t.Fatalf("a refused spawn was released: %v", releases)
			}
		})
	}
}

// A spawn refused once made is answered only at its released, and no
// release is asked of it (keeper_test.exs:498).
func TestASpawnRefusedOnceMadeIsAnsweredAtItsReleased(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(keeperclient.Event{Kind: keeperclient.EventRefused, Code: "exec_failed", SpawnID: "sp-1"})
		time.Sleep(time.Second)
		if !h.running() {
			t.Fatal("answered before released")
		}
		h.push(released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (exec_failed)"))
		if _, releases, _ := h.sp.state(); len(releases) != 0 {
			t.Fatalf("a release was asked: %v", releases)
		}
	})
}

// The keeper's refusal of a spawn it made, heard as the build settles past
// its deadline, is the build's answer, not the timeout (keeper.ex's
// on_keeper, near 692).
func TestARefusalHeardAsTheBuildSettlesIsItsAnswer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Second, nil)
		time.Sleep(2 * time.Second) // sleep-ok: the bubble's clock passes the deadline before the keeper's reply
		synctest.Wait()
		h.push(keeperclient.Event{Kind: keeperclient.EventRefused, Code: "exec_failed", SpawnID: "sp-1"}, released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (exec_failed)"))
	})
}

// A relay that breaks the codec ends the build: released with no grace,
// unavailable (keeper_vectors_test.exs:331).
func TestARelayFaultReleasesAndIsUnavailable(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), attached(), keeperclient.Event{Kind: keeperclient.EventRelayFault})
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		h.push(released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (relay_protocol)"))
	})
}

// The keeper's channel lost mid-run, or as a build stopped at its deadline
// settles, answers unavailable in the word Locus.Keeper tells a waiting run
// (keeper_test.exs:513, keeper.ex's channel_closed).
func TestTheChannelsLossIsUnavailable(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), attached(), keeperclient.Event{Kind: keeperclient.EventChannelLost})
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (channel_lost)"))
	})
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Second, nil)
		h.push(spawned(), attached())
		time.Sleep(2 * time.Second) // sleep-ok: the bubble's clock passes the deadline, the build settling
		synctest.Wait()
		h.push(keeperclient.Event{Kind: keeperclient.EventChannelLost})
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (channel_lost)"))
	})
}

// A release with no exit reported is unavailable (keeper_vectors_test.exs:281).
func TestAReleaseWithNoExitIsUnavailable(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), attached(), released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (no_exit_reported)"))
	})
}

// A stdin frame the relay does not take within its write bound ends the
// build unavailable; one refused because the relay ended, its build
// having exited without reading all of it, leaves the exit to decide.
func TestAStdinFrameNotTakenWithinItsBoundEndsTheBuild(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, func(h *harness) {
			h.sp.writeErr = fmt.Errorf("%w: %w", keeperclient.ErrStdinClosed, os.ErrDeadlineExceeded)
		})
		h.push(spawned(), attached())
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		h.push(released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (stdin_timeout)"))
	})
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, func(h *harness) {
			h.sp.writeErr = fmt.Errorf("%w: %w", keeperclient.ErrStdinClosed, errors.New("broken pipe"))
		})
		h.push(spawned(), attached())
		synctest.Wait()
		if _, releases, _ := h.sp.state(); len(releases) != 0 {
			t.Fatalf("a relay that ended was released: %v", releases)
		}
		h.push(exitedWith(2), released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.FailedStatus(2))
	})
}

// A release not reported within 60 s is logged once and still waited for
// (keeper.ex:857-867).
func TestAReleaseNotReportedIsLoggedOnceAndStillWaitedFor(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Second, nil)
		h.push(spawned(), attached())
		time.Sleep(5 * time.Minute)
		if !h.running() {
			t.Fatal("answered before released")
		}
		logged := 0
		for _, line := range h.log.all() {
			if strings.Contains(line, "not reported released") {
				logged++
			}
		}
		if logged != 1 {
			t.Fatalf("logged %d times: %q", logged, h.log.all())
		}
		h.push(released())
		_, err := h.answer()
		refusalIs(t, err, builderprotocol.Timeout(1000))
	})
}

// A fault of the run's own ends that build alone: its spawn released with
// no grace and waited for, nothing answered, one line logged of the
// fault's class and nothing it carried (builder_service.ex:533-542).
func TestARunsOwnFaultReleasesItAndAnswersNothing(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, func(h *harness) {
			h.hand = func(line []byte) error {
				if strings.Contains(string(line), "boom") {
					panic("a fault carrying secret-bytes")
				}
				return nil
			}
		})
		h.push(spawned(), attached(), stderr("boom\n"))
		synctest.Wait()
		if _, releases, _ := h.sp.state(); !slicesEqual(releases, []int64{0}) {
			t.Fatalf("releases %v", releases)
		}
		h.push(released())
		if _, err := h.answer(); !unanswered(err, true) {
			t.Fatalf("answered %v", err)
		}
		for _, line := range h.log.all() {
			if strings.Contains(line, "secret") {
				t.Fatalf("the log carries the fault's value: %q", line)
			}
		}
	})
}

// A fault of the run's own before its spawn, in the hand of its first
// line, drops its place once, asks no spawn and answers nothing, one line
// logged of the fault's class.
func TestARunsOwnFaultBeforeItsSpawnDropsItsPlaceAndAnswersNothing(t *testing.T) {
	k := &scripted{sp: newScriptedSpawn()}
	log := &testLog{}
	var err error
	var escaped any
	func() {
		defer func() { escaped = recover() }()
		_, err = Run(context.Background(), k, tincturePlan(t, 10), RunOptions{Place: "build-1", Deadline: time.Now().Add(time.Minute),
			Hand: func([]byte) error { panic("a fault carrying secret-bytes") }, Log: log})
	}()
	if escaped != nil || !unanswered(err, true) || !slicesEqual(k.drops, []string{"build-1"}) || len(k.spawns) != 0 {
		t.Fatalf("escaped %v, answered %v, drops %v, spawns %v", escaped != nil, err, k.drops, k.spawns)
	}
	if lines := log.all(); len(lines) != 1 || !strings.HasPrefix(lines[0], "error a build's run failed: ") || strings.Contains(lines[0], "secret") {
		t.Fatalf("the log: %q", lines)
	}
}

// A client gone before the spawn was asked drops the place and asks
// nothing.
func TestAClientGoneBeforeTheSpawnDropsThePlace(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, func(h *harness) {
			h.hand = func([]byte) error { return errors.New("gone") }
		})
		if _, err := h.answer(); !unanswered(err, false) {
			t.Fatalf("answered %v", err)
		}
		if len(h.k.spawns) != 0 || !slicesEqual(h.k.drops, []string{"build-0011223344556677"}) {
			t.Fatalf("spawns %v, drops %v", h.k.spawns, h.k.drops)
		}
	})
}

// A spawn the client cannot send drops the place, unavailable.
func TestASpawnThatCannotBeSentDropsThePlace(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		k := &scripted{spawnErr: &keeperclient.Unsendable{Detail: "x"}}
		_, err := Run(context.Background(), k, tincturePlan(t, 10), RunOptions{Place: "build-1", Deadline: time.Now().Add(time.Minute),
			Hand: func([]byte) error { return nil }, Log: &testLog{}})
		refusalIs(t, err, builderprotocol.Unavailable("cyfr-locus could not run the build (unencodable_command)"))
		if !slicesEqual(k.drops, []string{"build-1"}) {
			t.Fatalf("drops %v", k.drops)
		}
	})
}

// A build's place is a build's, for its athanor, under an id of its own;
// the keeper's no_memory carries its held as it came, any other refusal or
// the wait's end is unavailable, and a client gone answers nothing
// (builder.ex:259-279).
func TestABuildsPlace(t *testing.T) {
	held := protocol.Held{Need: 5, Free: 1}
	for _, c := range []struct {
		err  error
		want string
	}{
		{nil, ""},
		{&keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: &held}, refusalLine(t, builderprotocol.NoMemory(held))},
		{&keeperclient.Refusal{Code: protocol.CodeBadRequest}, refusalLine(t, builderprotocol.Unavailable("cyfr-locus could not hold the build (refused)"))},
		{keeperclient.ErrChannelLost, refusalLine(t, builderprotocol.Unavailable("cyfr-locus could not hold the build (launcher_unavailable)"))},
		{errWaitForever, refusalLine(t, builderprotocol.Unavailable("cyfr-locus could not hold the build (launcher_unavailable)"))},
	} {
		synctest.Test(t, func(t *testing.T) {
			k := &scripted{placed: Placed{MemoryBytes: 7}, placeErr: c.err}
			id, placed, err := Place(context.Background(), k, "ath_one", &testLog{})
			req := k.places[0]
			if req.Kind != protocol.KindBuild || req.Athanor != "ath_one" || req.ID != id && err == nil ||
				!strings.HasPrefix(req.ID, "build-") || len(req.ID) != len("build-")+16 {
				t.Fatalf("asked %+v", req)
			}
			if c.want == "" {
				if err != nil || placed.MemoryBytes != 7 {
					t.Fatalf("%v, %+v", err, placed)
				}
				return
			}
			if got := refusalOf(t, err); got != c.want {
				t.Fatalf("%s, want %s", got, c.want)
			}
		})
	}
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		k := &scripted{placeErr: errWaitForever}
		go func() { time.Sleep(time.Second); cancel() }()
		if _, _, err := Place(ctx, k, "ath_one", &testLog{}); !unanswered(err, false) {
			t.Fatalf("a client gone: %v", err)
		}
	})
}

// Two ends that both leave an archive cut short: a build that wrote a
// short archive and exited 0 is failed, its output refused; a client that
// cut the build's connection under its reader, taking nothing for its drain
// bound once the build ended, is no fault of the build's: unavailable. A
// build that exited 7 is failed with its status, its connection cut or not:
// the exit is its own end.
func TestAShortArchiveIsFailedAndAConnectionCutByItsClientIsUnavailable(t *testing.T) {
	for _, c := range []struct {
		cut  bool
		code int
		want builderprotocol.Refusal
	}{
		{false, 0, builderprotocol.FailedStatus(0)},
		{true, 0, builderprotocol.Unavailable("cyfr-locus could not run the build (output_unread)")},
		{true, 7, builderprotocol.FailedStatus(7)},
	} {
		synctest.Test(t, func(t *testing.T) {
			h := startRun(t, tincturePlan(t, 10), time.Minute, func(h *harness) { h.sp.cut = c.cut })
			h.push(spawned(), attached(), stdout(tarOf(false, hdr{name: "dist/a", data: []byte("x")})), exitedWith(c.code), released())
			_, err := h.answer()
			refusalIs(t, err, c.want)
		})
	}
}

// What a relay that attached only after the keeper's exit carries is still
// read, and answered at its released. (Stdout read past the deadline is
// the timeout, whenever it comes, as Locus.Keeper checks each frame.)
func TestWhatArrivesAfterTheExitIsStillRead(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := startRun(t, tincturePlan(t, 10), time.Minute, nil)
		h.push(spawned(), exitedWith(0))
		time.Sleep(3 * time.Second)
		h.push(attached(), stdout(tarOf(true, hdr{name: "dist/a", data: []byte("x")})), released())
		built, err := h.answer()
		if err != nil || len(built.Outputs) != 1 || built.Outputs[0].Path != "a" {
			t.Fatalf("%+v, %v", built, err)
		}
		if _, releases, _ := h.sp.state(); len(releases) != 0 {
			t.Fatalf("released: %v", releases)
		}
	})
}
