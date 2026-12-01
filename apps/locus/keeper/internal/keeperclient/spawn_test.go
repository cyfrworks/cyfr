// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// A spawn's cases against a peer keeper and relay: the drain's clock, a
// release's grace, an exit's memory reason, the order after a fault, a
// write held for a relay that never attaches, a request the keeper would
// refuse, and what a spawn's events show.

const peerSpawnID = "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd"

func relaySend(t *testing.T, relay net.Conn, stream byte, s string) {
	t.Helper()
	f, err := frame.Append(nil, stream, []byte(s))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := relay.Write(f); err != nil {
		t.Fatalf("the relay's write of %q: %v", s, err)
	}
}

func quiet(sp *Spawn, d time.Duration) (Event, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	e, err := sp.Next(ctx)
	return e, err != nil
}

// attachedProgram is a spawn with no control channel the peer answered
// made, whose relay the test then is.
func attachedProgram(t *testing.T, c *Client, p *peer) (*Spawn, net.Conn) {
	t.Helper()
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "backends", Argv: []string{"/bin/program"}})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	p.reply(t, protocol.NewSpawned(req.ID, peerSpawnID, 20001, 41))
	if e := next(t, sp); e.Kind != EventSpawned {
		t.Fatalf("heard %+v", e)
	}
	relay, err := net.Dial("unix", req.Attach.Path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { relay.Close() })
	if err := frame.Write(relay, frame.StreamAttach, []byte(req.Attach.Token)); err != nil {
		t.Fatal(err)
	}
	if e := next(t, sp); e.Kind != EventAttached {
		t.Fatalf("heard %+v", e)
	}
	return sp, relay
}

// drainClock: an owner that took every event of an earlier read, more than
// the drain's bound ago when stale, is told a new read just before its
// spawn's end begins, and has the drain's bound to take it: a take that
// leaves nothing owed stops the clock, and the next read handed starts it
// anew (keeper.ex's Taken and hand_over).
func drainClock(t *testing.T, begin func(t *testing.T, sp *Spawn, p *peer), stale bool) {
	c, p, log := newPeer(t)
	sp, relay := attachedSpawn(t, c, p)
	if stale {
		relaySend(t, relay, frame.StreamControl, "one")
		if e := next(t, sp); e.Kind != EventData || string(e.Data) != "one" {
			t.Fatalf("heard %+v", e)
		}
		sp.Taken()
		time.Sleep(DrainBound + 300*time.Millisecond) // sleep-ok: the read taken grows older than the drain's bound
	}
	relaySend(t, relay, frame.StreamControl, "two")
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "two" {
		t.Fatalf("heard %+v", e)
	}
	begin(t, sp, p)
	if e, silent := quiet(sp, time.Second); !silent {
		t.Fatalf("one second after its end began, the owner, told %q an instant before, heard %+v; the log: %s", "two", e, log)
	}
	sp.Taken()
	relaySend(t, relay, frame.StreamControl, "three")
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "three" {
		t.Fatalf("after its word, heard %+v; the log: %s", e, log)
	}
	if strings.Contains(log.String(), "took nothing") {
		t.Fatalf("the log: %s", log)
	}
}

func exitReported(t *testing.T, _ *Spawn, p *peer) {
	zero := 0
	p.reply(t, protocol.NewExited(peerSpawnID, &zero, nil, nil))
}

func releaseAsked(t *testing.T, sp *Spawn, p *peer) {
	sp.Release(0)
	if req := p.request(t); req.Type != protocol.TypeRelease {
		t.Fatalf("the client sent %+v", req.Type)
	}
}

func TestTheDrainClockStartsAtWhatIsOwedWhenTheExitIsReported(t *testing.T) {
	drainClock(t, exitReported, false)
}

func TestTheDrainClockStartsAtWhatIsOwedWhenTheExitIsReportedLongAfterAnEarlierRead(t *testing.T) {
	drainClock(t, exitReported, true)
}

func TestTheDrainClockStartsAtWhatIsOwedWhenTheReleaseIsAsked(t *testing.T) {
	drainClock(t, releaseAsked, false)
}

func TestTheDrainClockStartsAtWhatIsOwedWhenTheReleaseIsAskedLongAfterAnEarlierRead(t *testing.T) {
	drainClock(t, releaseAsked, true)
}

// promptOwnerAtItsEnd: an owner that took everything it was told promptly,
// whose spawn had a read long before when stale, is told one more frame;
// the keeper's `exited` arrives while that frame is owed, taken 100 ms
// later; the relay's next frame, written before, still reaches the owner.
func promptOwnerAtItsEnd(t *testing.T, stale bool) {
	c, p, log := newPeer(t)
	sp, relay := attachedSpawn(t, c, p)
	relaySend(t, relay, frame.StreamControl, "first")
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "first" {
		t.Fatalf("heard %+v", e)
	}
	sp.Taken()
	if stale {
		time.Sleep(DrainBound + 500*time.Millisecond) // sleep-ok: the first read grows older than the drain's bound
	}
	relaySend(t, relay, frame.StreamControl, "second")
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "second" {
		t.Fatalf("heard %+v", e)
	}
	relaySend(t, relay, frame.StreamControl, "last")
	exitReported(t, sp, p)
	time.Sleep(100 * time.Millisecond) // sleep-ok: an owner that takes within 100 ms
	sp.Taken()
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "last" {
		t.Fatalf("the last frame was lost though the owner took within 100 ms: heard %+v; the log: %s", e, log)
	}
}

func TestAPromptOwnerKeepsTheLastFrameAfterAFreshRead(t *testing.T) { promptOwnerAtItsEnd(t, false) }
func TestAPromptOwnerKeepsTheLastFrameAfterAnOldRead(t *testing.T)  { promptOwnerAtItsEnd(t, true) }

// What one read of a relay's connection carries reaches the owner a frame
// at a time, in the order the relay wrote it, each frame of a stream's
// bytes one data event, and the next only on the owner's word for the last
// (keeper.ex's each_frame).
func TestOneReadsFramesReachTheOwnerInTheRelaysOrderEachOnItsWord(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	sent := []struct {
		stream byte
		data   string
	}{{frame.StreamStdout, "a"}, {frame.StreamStderr, "between"}, {frame.StreamStdout, "b"}}
	var wire []byte
	for _, f := range sent {
		wire, _ = frame.Append(wire, f.stream, []byte(f.data))
	}
	if _, err := relay.Write(wire); err != nil {
		t.Fatal(err)
	}
	for i, want := range sent {
		e := next(t, sp)
		if e.Kind != EventData || e.Stream != want.stream || string(e.Data) != want.data {
			t.Fatalf("frame %d: heard %+v %q, want stream %d %q", i, e, e.Data, want.stream, want.data)
		}
		if i < len(sent)-1 {
			if e, silent := quiet(sp, 300*time.Millisecond); !silent {
				t.Fatalf("before the owner's word for frame %d, heard %+v", i, e)
			}
		}
		sp.Taken()
	}
}

// A spawn's frames after its leader's exit reach its owner before the exit:
// the exit waits behind what the owner still owes its word for, and the
// connection is read on its word.
func TestASpawnsFramesAfterItsLeadersExitReachItsOwnerBeforeTheExit(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	relaySend(t, relay, frame.StreamStdout, "one")
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "one" {
		t.Fatalf("heard %+v", e)
	}
	exitReported(t, sp, p)
	relaySend(t, relay, frame.StreamStdout, "two")
	relay.Close()
	if e, silent := quiet(sp, 500*time.Millisecond); !silent {
		t.Fatalf("before the owner's word, heard %+v", e)
	}
	sp.Taken()
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "two" {
		t.Fatalf("heard %+v", e)
	}
	sp.Taken()
	if e := next(t, sp); e.Kind != EventExited || e.Exit.Code == nil || *e.Exit.Code != 0 {
		t.Fatalf("heard %+v", e)
	}
	p.reply(t, protocol.NewReleased(peerSpawnID))
	if e := next(t, sp); e.Kind != EventReleased {
		t.Fatalf("heard %+v", e)
	}
}

// From the release on, the connection is read on the owner's word until the
// relay ends, and what the relay left at once at the keeper's `released`.
func TestFromTheReleaseOnTheConnectionIsReadOnTheOwnersWordUntilTheRelayEnds(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	const frames = 16
	payload := strings.Repeat("y", frame.MaxPayload)
	sent := make(chan error, 1)
	go func() {
		var err error
		for range frames {
			if err == nil {
				err = frame.Write(relay, frame.StreamStdout, []byte(payload))
			}
		}
		sent <- err
	}()
	first := next(t, sp)
	if first.Kind != EventData {
		t.Fatalf("heard %+v", first)
	}
	sp.Release(0)
	if req := p.request(t); req.Type != protocol.TypeRelease || req.SpawnID != peerSpawnID {
		t.Fatalf("sent %+v", req)
	}
	if e, silent := quiet(sp, time.Second); !silent {
		t.Fatalf("the owner, which took nothing, was told %+v", e)
	}
	select {
	case err := <-sent:
		t.Fatalf("the relay wrote everything while its owner took nothing: %v", err)
	default:
	}
	taken := len(first.Data)
	sp.Taken()
	for done := false; !done; {
		ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		e, err := sp.Next(ctx)
		cancel()
		switch {
		case err == nil && e.Kind == EventData:
			taken += len(e.Data)
			sp.Taken()
		case err == nil:
			t.Fatalf("heard %+v", e)
		default:
			select {
			case err := <-sent:
				if err != nil {
					t.Fatal(err)
				}
				done = true
			default:
			}
		}
	}
	relay.Close()
	killed := "SIGKILL"
	p.reply(t, protocol.NewExited(peerSpawnID, nil, &killed, nil))
	p.reply(t, protocol.NewReleased(peerSpawnID))
	var told []EventKind
	for {
		e := next(t, sp)
		if e.Kind == EventData {
			taken += len(e.Data)
			continue
		}
		told = append(told, e.Kind)
		if e.Kind == EventReleased {
			break
		}
	}
	if taken != frames*frame.MaxPayload || fmt.Sprint(told) != fmt.Sprint([]EventKind{EventExited, EventReleased}) {
		t.Fatalf("the owner took %d bytes of %d, then heard %v", taken, frames*frame.MaxPayload, told)
	}
}

// A release with a grace the keeper refuses is logged and sends nothing,
// and leaves the spawn releasable (keeper.ex's release_spawn).
func TestAReleaseOfAGraceTheKeeperRefusesLeavesTheSpawnReleasable(t *testing.T) {
	c, p, log := newPeer(t)
	sp, _ := attachedSpawn(t, c, p)
	sp.Release(protocol.MaxGraceMs + 1)
	if !strings.Contains(log.String(), "was not released") {
		t.Fatalf("the log: %s", log)
	}
	sp.Release(0)
	if req := p.request(t); req.Type != protocol.TypeRelease || *req.GraceMs != 0 {
		t.Fatalf("after a release of a grace past the keeper's, sent %+v", req)
	}
}

// A release carries its grace and is written once: a second asks nothing
// more of the keeper.
func TestAReleaseCarriesItsGraceAndIsWrittenOnce(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, _ := attachedSpawn(t, c, p)
	sp.Release(1000)
	sp.Release(0)
	if req := p.request(t); req.Type != protocol.TypeRelease || req.SpawnID != peerSpawnID || *req.GraceMs != 1000 {
		t.Fatalf("sent %+v", req)
	}
	_ = p.conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if line, err := p.lines.ReadBytes('\n'); err == nil {
		t.Fatalf("a second release was sent: %s", line)
	}
}

// Signal writes the keeper's signal of the spawn.
func TestSignalAsksTheKeeperToSignalTheSpawn(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, _ := attachedSpawn(t, c, p)
	if err := sp.Signal("SIGTERM"); err != nil {
		t.Fatal(err)
	}
	if req := p.request(t); req.Type != protocol.TypeSignal || req.SpawnID != peerSpawnID || req.Sig != "SIGTERM" {
		t.Fatalf("sent %+v", req)
	}
}

// CloseRelay ends the relay stream toward the runner with a zero-length
// frame, and refuses every relay write after it (the runtime's relay calls
// it).
func TestCloseRelayEndsTheRelayStream(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedSpawn(t, c, p)
	sp.CloseRelay()
	_ = relay.SetReadDeadline(time.Now().Add(5 * time.Second))
	if stream, payload, err := frame.Read(relay, make([]byte, frame.MaxPayload)); err != nil || stream != frame.StreamRelay || len(payload) != 0 {
		t.Fatalf("the relay read %d %q %v", stream, payload, err)
	}
	if err := sp.Write(context.Background(), frame.StreamRelay, []byte("x")); !errors.Is(err, ErrRelayClosed) {
		t.Fatalf("a relay write after its close: %v", err)
	}
}

// Each exit's memory reason reaches its owner apart: a kill at the spawn's
// bound, one for a limit above it, one the counters cannot lay to either,
// and none.
func TestAnExitsMemoryReasonReachesItsOwner(t *testing.T) {
	for _, memory := range []string{protocol.MemoryCap, protocol.MemoryMachine, protocol.MemoryEither, ""} {
		c, p, _ := newPeer(t)
		sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Control: true})
		if err != nil {
			t.Fatal(err)
		}
		req := p.request(t)
		p.reply(t, protocol.NewSpawned(req.ID, peerSpawnID, 20001, 41))
		killed := "SIGKILL"
		var reason *string
		if memory != "" {
			reason = &memory
		}
		p.reply(t, protocol.NewExited(peerSpawnID, nil, &killed, reason))
		for e := next(t, sp); ; e = next(t, sp) {
			if e.Kind != EventExited {
				continue
			}
			got := ""
			if e.Exit.Memory != nil {
				got = *e.Exit.Memory
			}
			if got != memory || e.Exit.Signal == nil || *e.Exit.Signal != killed {
				t.Fatalf("the exit %q reached its owner as %+v", memory, e.Exit)
			}
			break
		}
	}
}

// A write held for a relay that never attaches is refused at the spawn's
// release.
func TestAWriteHeldForARelayThatNeverAttachesIsRefusedAtTheRelease(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Control: true})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	wrote := make(chan error, 1)
	go func() { wrote <- sp.Write(context.Background(), frame.StreamControl, []byte("held")) }()
	p.reply(t, protocol.NewSpawned(req.ID, peerSpawnID, 20001, 41))
	select {
	case err := <-wrote:
		t.Fatalf("a write held for the relay was answered %v before its end", err)
	case <-time.After(200 * time.Millisecond): // sleep-ok: the write is held for its relay, which never attaches
	}
	p.reply(t, protocol.NewReleased(peerSpawnID))
	select {
	case err := <-wrote:
		if !errors.Is(err, ErrControlClosed) {
			t.Fatalf("a held write at the release: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("a held write was not answered at the release")
	}
}

// After a relay's fault, its owner hears its streams' end, then the exit
// the keeper reported while the connection was open, then the fault.
func TestAFaultFollowsTheExitHeldForTheConnection(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedSpawn(t, c, p)
	exitReported(t, sp, p)
	if e, silent := quiet(sp, 300*time.Millisecond); !silent {
		t.Fatalf("an exit reported while the connection is open was told at once: %+v", e)
	}
	relaySend(t, relay, frame.StreamStdin, "wrong")
	if got := kinds(t, sp, 4); fmt.Sprint(got) != fmt.Sprint([]EventKind{EventControlClosed, EventRelayClosed, EventExited, EventRelayFault}) {
		t.Fatalf("heard %v", got)
	}
}

// A spawn whose argv or environment is not UTF-8 text is refused unsent, as
// Prima refuses it, never sent with its bytes replaced.
func TestASpawnWhoseTextIsNoUTF8IsRefusedUnsent(t *testing.T) {
	c, p, _ := newPeer(t)
	for _, req := range []protocol.Request{
		{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner", "a\xffb"}, Control: true},
		{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Env: map[string]string{"RUNNER_X": "v\xfe"}, Control: true},
	} {
		if _, err := c.Spawn(req); !errors.As(err, new(*Unsendable)) {
			t.Fatalf("a spawn of no UTF-8 text: %v", err)
		}
	}
	_ = p.conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if line, err := p.lines.ReadBytes('\n'); err == nil {
		t.Fatalf("sent %s", line)
	}
}

// A request whose line is past the keeper's bound, which the keeper would
// refuse naming no request, is refused unsent; a line is written with HTML
// escaping off, so markup costs it no more than its bytes.
func TestARequestPastTheLineBoundIsRefusedUnsentAndMarkupIsWrittenAsIs(t *testing.T) {
	c, p, _ := newPeer(t)
	env := map[string]string{}
	for i := range 6 {
		env["V"+string(rune('A'+i))] = strings.Repeat("\x01", protocol.MaxValueBytes)
	}
	if _, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Env: env, Control: true}); !errors.As(err, new(*Unsendable)) {
		t.Fatalf("a spawn past the line bound: %v", err)
	}
	for name := range env {
		env[name] = strings.Repeat("<", protocol.MaxValueBytes)
	}
	if _, err := c.Spawn(protocol.Request{Place: "pl-2", Pool: "runner", Argv: []string{"/bin/runner"}, Env: env, Control: true}); err != nil {
		t.Fatalf("a spawn of markup: %v", err)
	}
	_ = p.conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	lr := protocol.NewLineReader(p.conn)
	line, tooLong, err := lr.Next()
	if err != nil || tooLong || !strings.Contains(string(line), `"pl-2"`) || !strings.Contains(string(line), strings.Repeat("<", 64)) {
		t.Fatalf("the keeper read %d bytes (too long %t, %v)", len(line), tooLong, err)
	}
}

// Opus3's: a spawn whose request the keeper's reader accepts but whose line
// encoding/json writes past the keeper's bound is either refused before it
// is sent or answered; it never waits on a reply that will not come.
func TestASpawnOfMuchMarkupIsNeverLeftUnanswered(t *testing.T) {
	c, p, _ := newPeer(t)
	env := map[string]string{}
	for i := range 6 {
		env["V"+string(rune('A'+i))] = strings.Repeat("<", protocol.MaxValueBytes)
	}
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Env: env, Control: true})
	if err != nil {
		return
	}
	lr := protocol.NewLineReader(p.conn)
	_ = p.conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	line, tooLong, err := lr.Next()
	if err != nil || tooLong {
		t.Fatalf("the keeper's reader read a line too long %t: %v", tooLong, err)
	}
	req, rerr := protocol.ParseRequest(line)
	if rerr != nil {
		t.Fatal(rerr.Detail)
	}
	p.reply(t, protocol.NewSpawned(req.ID, peerSpawnID, 20001, 41))
	if e := next(t, sp); e.Kind != EventSpawned {
		t.Fatalf("heard %+v", e)
	}
}

// An event formats under every verb as its kind, spawn id, stream and
// size: a control frame's bytes, an attempt's keys among them, never.
func TestAnEventFormatsWithoutItsBytes(t *testing.T) {
	secret := "planted-0b1c2d3e4f"
	e := Event{Kind: EventData, SpawnID: peerSpawnID, Stream: frame.StreamControl, Data: []byte(`{"keys":{"call":"` + secret + `"}}`)}
	shown := fmt.Sprintf("%v %+v %#v %s %q %x", e, e, e, e, e, e)
	if strings.Contains(shown, secret) || strings.Contains(shown, fmt.Sprintf("%x", secret)) || !strings.Contains(shown, peerSpawnID) {
		t.Fatalf("an event shows %s", shown)
	}
}

// Resize writes the keeper's resize of the spawn's terminal; the keeper's
// refusal of it changes nothing the client follows, and a spawn released,
// or not yet made, is not resized.
func TestResizeAsksTheKeeperToSizeTheSpawnsTerminal(t *testing.T) {
	c, p, _ := newPeer(t)
	rows, cols := uint64(24), uint64(80)
	held, err := c.Spawn(protocol.Request{Place: "pl-0", Pool: "backends", Argv: []string{"/bin/program"}, Pty: &protocol.PtySize{Rows: &rows, Cols: &cols}})
	if err != nil {
		t.Fatal(err)
	}
	p.request(t)
	if err := held.Resize(40, 120); !errors.Is(err, ErrNotSpawned) {
		t.Fatalf("a resize before the keeper made the spawn: %v", err)
	}
	sp, _ := attachedSpawn(t, c, p)
	if err := sp.Resize(40, 120); err != nil {
		t.Fatal(err)
	}
	if req := p.request(t); req.Type != protocol.TypeResize || req.SpawnID != peerSpawnID || req.Rows == nil || *req.Rows != 40 || req.Cols == nil || *req.Cols != 120 {
		t.Fatalf("sent %+v", req)
	}
	p.reply(t, protocol.NewError("", peerSpawnID, protocol.CodeBadRequest))
	if err := sp.Signal("SIGTERM"); err != nil {
		t.Fatal(err)
	}
	if req := p.request(t); req.Type != protocol.TypeSignal || req.SpawnID != peerSpawnID {
		t.Fatalf("after a refused resize, sent %+v", req)
	}
	p.reply(t, protocol.NewReleased(peerSpawnID))
	for e := next(t, sp); e.Kind != EventReleased; e = next(t, sp) {
	}
	if err := sp.Resize(40, 120); !errors.Is(err, ErrNotSpawned) {
		t.Fatalf("a resize after the release: %v", err)
	}
}
