// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// Every exit path of a build at its service (plan 17.2), and the Elixir
// service's cases by name (builder_service_test.exs, by line).

// typeOf is a line's type.
func typeOf(t *testing.T, line string) string {
	t.Helper()
	var l struct {
		Type string `json:"type"`
	}
	if err := json.Unmarshal([]byte(line), &l); err != nil {
		t.Fatalf("a line that is no JSON: %q", line)
	}
	return l.Type
}

// outputOf is a reagent's output archive, its WASM of n bytes named after
// the template's crate.
func outputOf(t *testing.T, n int) []byte {
	t.Helper()
	archive, err := pack(map[string][]byte{crateName(Template) + ".wasm": make([]byte, n), "Cargo.lock": []byte("# lock\n")})
	if err != nil {
		t.Fatal(err)
	}
	return archive
}

// feedOutput hands the spawn data a frame's payload an event, on a goroutine of
// its own, then the events after, and closes the channel it answers once
// all were taken.
func feedOutput(sp keptSpawn, data []byte, after ...keeperclient.Event) <-chan struct{} {
	done := make(chan struct{})
	go func() {
		defer close(done)
		for len(data) > 0 {
			n := min(len(data), frame.MaxPayload)
			sp.events <- stdout(data[:n])
			data = data[n:]
		}
		for _, e := range after {
			sp.events <- e
		}
	}()
	return done
}

// timeoutBudget is the budget a timeout line names, -1 for a line that is
// no timeout.
func timeoutBudget(t *testing.T, line string) int {
	t.Helper()
	var l struct {
		Class  string `json:"class"`
		Reason struct {
			BudgetMs int `json:"budget_ms"`
		} `json:"reason"`
	}
	if err := json.Unmarshal([]byte(line), &l); err != nil || l.Class != "timeout" {
		return -1
	}
	return l.Reason.BudgetMs
}

// A build that runs streams its progress, then its files, then its result,
// in order, a person reading the lines as they come; its stream ends then,
// its slot back (builder_service_test.exs:502).
func TestABuildThatRunsStreamsItsLinesInOrderThenItsResult(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Minute)
	if c.resp.Header.Get("Content-Type") != contentType || !c.resp.Close {
		t.Errorf("the stream's head %v", c.resp.Header)
	}
	sp.events <- attached()
	sp.events <- stderr("Compiling a crate\n")
	feedOutput(sp, outputOf(t, 3*frame.MaxPayload), exitedWith(0), released())
	lines := c.rest()
	outputs := 0
	for i, l := range lines {
		switch k := typeOf(t, l); {
		case k == "output":
			outputs++
		case k == "result" && i != len(lines)-1, k == "refusal":
			t.Fatalf("line %d of %d is a %s: %q", i, len(lines), k, lines)
		}
	}
	if outputs < 4 || lines[0] != progressText(t, "output", "Compiling a crate") || typeOf(t, lines[len(lines)-1]) != "result" {
		t.Fatalf("the stream's lines %q", lines)
	}
	r.slotsHeld(0)
}

// A build that exits non-zero is failed with its status, its log among its
// progress lines, and gives back what it held (builder_service_test.exs:535,
// :646).
func TestABuildThatExitsNonZeroIsFailedWithItsStatus(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Minute)
	sp.events <- attached()
	sp.events <- stderr("error[E0425]: cannot find value\n")
	sp.events <- exitedWith(101)
	sp.events <- released()
	lines := c.rest()
	if len(lines) < 2 || lines[len(lines)-1] != refusalBytes(t, builderprotocol.FailedStatus(101)) ||
		lines[len(lines)-2] != progressText(t, "output", "error[E0425]: cannot find value") {
		t.Fatalf("answered %q", lines)
	}
	r.slotsHeld(0)
	if held := r.s.o.Count.Held(); held != 0 {
		t.Fatalf("the count holds %d once the build is gone", held)
	}
}

// A build that fails after its outputs' chunks were streamed is failed
// with its status, its last line, and gives back what it held
// (builder_service_test.exs:646).
func TestABuildThatFailsAfterItsOutputsChunksGivesBackWhatItHeld(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Minute)
	sp.events <- attached()
	fed := feedOutput(sp, outputOf(t, 2*frame.MaxPayload), exitedWith(2), released())
	lines := c.rest()
	<-fed
	outputs := 0
	for _, l := range lines[:len(lines)-1] {
		if typeOf(t, l) == "output" {
			outputs++
		}
	}
	if outputs == 0 || lines[len(lines)-1] != refusalBytes(t, builderprotocol.FailedStatus(2)) {
		t.Fatalf("answered %q", lines)
	}
	r.slotsHeld(0)
	if held := r.s.o.Count.Held(); held != 0 {
		t.Fatalf("the count holds %d once the build is gone", held)
	}
}

// A build whose output names more files than the wire carries is refused,
// never cut to fit: a reagent's WASM, its lock and more WIT files than the
// rest of the wire's count (builder_service_test.exs:569).
func TestABuildThatLeavesMoreFilesThanTheWireCarriesIsRefused(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Minute)
	files := map[string][]byte{crateName(Template) + ".wasm": {0}, "Cargo.lock": {0}}
	for i := range builderprotocol.MaxOutputFiles {
		files[fmt.Sprintf("%s/w%d.wit", builderprotocol.ReagentWit, i)] = []byte{1}
	}
	archive, err := pack(files)
	if err != nil {
		t.Fatal(err)
	}
	sp.events <- attached()
	feedOutput(sp, archive, exitedWith(0), released())
	lines := c.rest()
	said := progressText(t, "compiling", "the build produced more than "+strconv.Itoa(builderprotocol.MaxOutputFiles)+" files")
	if len(lines) < 2 || lines[len(lines)-1] != refusalBytes(t, builderprotocol.FailedStatus(0)) || lines[len(lines)-2] != said {
		t.Fatalf("answered %q", lines)
	}
}

// At the cap a build is refused capacity naming it, at once and never
// queued, its place dropped and nothing spawned for it; one athanor may
// hold every slot (builder_service_test.exs:463, :475).
func TestAtTheCapABuildIsRefusedCapacityAndNothingIsQueued(t *testing.T) {
	r := startService(t, nil, nil)
	for range 2 {
		_, sp := r.running("ath_a", time.Minute)
		sp.events <- attached()
	}
	c := r.build(rustBody("ath_b", time.Minute))
	b, _ := io.ReadAll(c.resp.Body)
	if c.resp.StatusCode != 429 || string(b) != refusalBytes(t, builderprotocol.Capacity(2))+"\n" {
		t.Fatalf("the third build was answered %d %s", c.resp.StatusCode, b)
	}
	places, drops := r.k.dropped(t, 1)
	if len(places) != 3 || len(drops) != 1 || drops[0] != places[2].ID {
		t.Fatalf("placed %v, dropped %v", places, drops)
	}
	if r.s.slots.taken() != 2 {
		t.Fatalf("%d slots held once the third build was refused", r.s.slots.taken())
	}
	select {
	case sp := <-r.k.spawns:
		t.Fatalf("the refused build was spawned: %+v", sp.req)
	default:
	}
}

// A build past its deadline is released with no grace at its deadline and
// answered timeout naming its budget, at the keeper's released and not
// before (builder_service_test.exs:578).
func TestABuildPastItsDeadlineIsReleasedAndAnsweredTimeoutAtReleased(t *testing.T) {
	r := startService(t, nil, nil)
	deadline := time.Now().Add(2 * time.Second)
	c, sp := r.running("ath_a", 2*time.Second)
	sp.events <- attached()
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	if past := time.Since(deadline); past < -100*time.Millisecond || past > 2*time.Second {
		t.Errorf("released %v from its deadline", past)
	}
	if got := sp.releasedWith(); got[0] != 0 || r.s.slots.taken() != 1 {
		t.Fatalf("released with %v, %d slots held", got, r.s.slots.taken())
	}
	sp.events <- released()
	lines := c.rest()
	if budget := timeoutBudget(t, lines[len(lines)-1]); budget < 1000 || budget > 2000 {
		t.Fatalf("answered %s", lines[len(lines)-1])
	}
	r.slotsHeld(0)
}

// The terminal line of a build past its deadline, its release reported
// more than 5 s after it, is read by a client that reads: its write is
// bounded from the write, never by an instant already past, as Elixir's
// send timeout is set as each line is written (plan 17.2).
func TestATimeoutReportedReleasedLongPastTheDeadlineIsRead(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Second)
	sp.events <- attached()
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	time.Sleep(terminalBound + time.Second) // sleep-ok: the keeper reports released past the terminal line's bound
	sp.events <- released()
	lines := c.rest()
	if len(lines) == 0 || typeOf(t, lines[len(lines)-1]) != "refusal" || !strings.Contains(lines[len(lines)-1], `"timeout"`) {
		t.Fatalf("answered %q", lines)
	}
}

// A build stopped at its deadline whose log ended mid-line hands that line
// after the deadline, then its timeout, and a client that reads reads both.
func TestALogThatEndsMidLineAtTheDeadlineIsReadThenTheTimeout(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Second)
	sp.events <- attached()
	sp.events <- stderr("Compiling half a line")
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	sp.events <- released()
	lines := c.rest()
	if len(lines) != 2 || lines[0] != progressText(t, "output", "Compiling half a line") || !strings.Contains(lines[1], `"timeout"`) {
		t.Fatalf("answered %q", lines)
	}
}

// A build that waited for room ends at the deadline its request set, its
// wait spent from its budget: timeout naming its budget as its terminal
// line, answered within 2 s of its deadline, nothing spawned, its place
// dropped and its slot back (builder_service_test.exs:698).
func TestABuildThatWaitedForRoomEndsAtItsDeadline(t *testing.T) {
	r := startService(t, nil, nil)
	full, _ := r.s.o.Count.Ask(context.Background(), int64(answeringBytes()))
	defer full.Return()
	deadline := time.Now().Add(2 * time.Second)
	c := r.build(rustBody("ath_a", 2*time.Second))
	if c.resp.StatusCode != http.StatusOK {
		t.Fatalf("answered %d", c.resp.StatusCode)
	}
	lines := c.rest()
	if past := time.Since(deadline); past > 2*time.Second {
		t.Errorf("answered %v past its deadline", past)
	}
	if len(lines) != 1 || timeoutBudget(t, lines[0]) < 1000 || timeoutBudget(t, lines[0]) > 2000 {
		t.Fatalf("answered %q", lines)
	}
	places, drops := r.k.asked()
	if len(places) != 1 || len(drops) != 1 || drops[0] != places[0].ID || len(r.k.spawns) != 0 {
		t.Fatalf("placed %v, dropped %v, %d spawned", places, drops, len(r.k.spawns))
	}
	r.slotsHeld(0)
}

// A build's deadline is fixed as its request arrives, so the time its body
// takes to come is spent from its budget (builder_service.ex's budget, and
// RunOptions.Deadline): a request whose deadline is 4 s ahead and whose
// body takes 3 s to arrive, waiting for room the count never gives, is
// answered timeout about 4 s after it arrived, never 7.
func TestABuildsDeadlineIsFixedAsItsRequestArrives(t *testing.T) {
	r := startService(t, nil, nil)
	full, _ := r.s.o.Count.Ask(context.Background(), int64(answeringBytes()))
	defer full.Return()
	body := rustBody("ath_a", 4*time.Second)
	cn := dial(t, r.addr)
	arrived := time.Now()
	cn.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s",
		builderprotocol.BuildRoute, macenvelope.AuthHeader, r.header(body, "n_arrives"), len(body), body[:len(body)/2])))
	time.Sleep(3 * time.Second) // sleep-ok: a client whose body takes 3 s to arrive
	cn.send(body[len(body)/2:])
	_ = cn.c.SetReadDeadline(time.Now().Add(bounded))
	resp, err := http.ReadResponse(cn.br, nil)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("answered %v, %v", resp, err)
	}
	c := &client{t: t, c: cn.c, resp: resp, lines: bufio.NewReader(resp.Body)}
	lines := c.rest()
	if took := time.Since(arrived); took > 5500*time.Millisecond {
		t.Errorf("the timeout came %v after the request arrived; its deadline was 4 s after", took)
	}
	if len(lines) != 1 || timeoutBudget(t, lines[0]) < 3000 || timeoutBudget(t, lines[0]) > 4000 {
		t.Fatalf("answered %q", lines)
	}
}

// A build whose deadline passed before its room is answered timeout as
// its terminal line without asking the count, nothing spawned, its slot
// back (plan 17.2, builder_service.ex's room).
func TestABuildWhoseDeadlinePassedBeforeRoomIsAnsweredTimeoutNothingSpawned(t *testing.T) {
	r := startService(t, nil, nil)
	r.k.place = func(ctx context.Context, _ protocol.Request) (Placed, error) {
		time.Sleep(1500 * time.Millisecond) // sleep-ok: the keeper's room comes past the build's deadline
		return Placed{}, nil
	}
	// A tincture's toolchain is checked with no probe, which a deadline
	// already past would answer before the stream.
	withNode(t)
	c := r.build(buildBody("ath_a", "javascript", "tincture", time.Second, "package.json", "{}", "package-lock.json", "{}"))
	if c.resp.StatusCode != http.StatusOK {
		t.Fatalf("answered %d", c.resp.StatusCode)
	}
	lines := c.rest()
	if len(lines) != 1 || !strings.Contains(lines[0], `"timeout"`) || len(r.k.spawns) != 0 {
		t.Fatalf("answered %q, %d spawned", lines, len(r.k.spawns))
	}
	r.slotsHeld(0)
}

// A build whose rustc probe ends past its deadline, whether the probe
// outlived the deadline or started past it, is answered 504 timeout naming
// its budget before any stream, its place dropped, no slot taken and
// nothing spawned (stated difference S3: Elixir answers 200, then timeout
// at its room).
func TestABuildWhoseProbeEndsPastItsDeadlineIsAnswered504TimeoutItsPlaceDropped(t *testing.T) {
	for _, c := range []struct {
		why   string
		setup func(*testing.T, *serviceRig)
	}{
		{"a probe that outlives the deadline", func(t *testing.T, _ *serviceRig) {
			stubs(t, "exec /bin/sleep 30\n", "cargo", "rustc")
		}},
		{"a probe that starts past the deadline", func(_ *testing.T, r *serviceRig) {
			r.k.place = func(context.Context, protocol.Request) (Placed, error) {
				time.Sleep(1500 * time.Millisecond) // sleep-ok: the keeper's place comes past the build's deadline
				return Placed{}, nil
			}
		}},
	} {
		t.Run(c.why, func(t *testing.T) {
			r := startService(t, nil, nil)
			c.setup(t, r)
			cl := r.build(rustBody("ath_a", time.Second))
			b, _ := io.ReadAll(cl.resp.Body)
			if budget := timeoutBudget(t, strings.TrimSuffix(string(b), "\n")); cl.resp.StatusCode != http.StatusGatewayTimeout ||
				budget < 500 || budget > 1000 {
				t.Fatalf("answered %d %s", cl.resp.StatusCode, b)
			}
			places, drops := r.k.dropped(t, 1)
			if len(places) != 1 || len(drops) != 1 || drops[0] != places[0].ID || r.s.slots.taken() != 0 || len(r.k.spawns) != 0 {
				t.Fatalf("placed %v, dropped %v, %d slots, %d spawned", places, drops, r.s.slots.taken(), len(r.k.spawns))
			}
		})
	}
}

// A client gone during its build's rustc probe ends the probe: its place
// is dropped at once, nothing answered, no slot taken and nothing spawned
// (plan 17.2).
func TestAClientGoneDuringTheProbeDropsItsPlaceAtOnce(t *testing.T) {
	r := startService(t, nil, nil)
	started := filepath.Join(t.TempDir(), "started")
	stubs(t, ": > '"+started+"'\nexec /bin/sleep 30\n", "cargo", "rustc")
	body := rustBody("ath_a", time.Minute)
	cn := dial(t, r.addr)
	cn.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s",
		builderprotocol.BuildRoute, macenvelope.AuthHeader, r.header(body, "n_probe_gone"), len(body), body)))
	waitFor(t, "the probe", func() bool { _, err := os.Stat(started); return err == nil })
	left := time.Now()
	_ = cn.c.Close()
	r.k.dropped(t, 1)
	if took := time.Since(left); took > 2*time.Second {
		t.Errorf("the place was dropped %v after the client left", took)
	}
	if r.s.slots.taken() != 0 || len(r.k.spawns) != 0 {
		t.Fatalf("%d slots, %d spawned", r.s.slots.taken(), len(r.k.spawns))
	}
}

// A build whose client left and that the keeper has not released within
// 15 s is logged so once, from the owner's own timer, and holds its slot
// until the keeper says it is released (builder_service_test.exs:997).
func TestABuildWhoseClientLeftIsLoggedAt15sAndHoldsItsSlotUntilReleased(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Minute)
	sp.events <- attached()
	_ = c.c.Close()
	const line = "error a cancelled build has not ended within 15000 ms; its slot is held until cyfr-locus releases it"
	logged := func() int { return strings.Count(strings.Join(r.log.all(), "\n"), line) }
	waitFor(t, "the line at 15 s", func() bool { return logged() == 1 })
	if r.s.slots.taken() != 1 {
		t.Fatal("the slot went back before released")
	}
	sp.events <- released()
	r.slotsHeld(0)
	if held, n := r.s.o.Count.Held(), logged(); held != 0 || n != 1 {
		t.Fatalf("the count holds %d; the line logged %d times", held, n)
	}
}

// answeringBytes is the builds role's count's bound.
func answeringBytes() uint64 { return 8_388_608 }

// A build waiting for room whose client leaves ends at once: its place
// dropped, nothing spawned, its slot back (builder_service_test.exs:718).
func TestABuildWaitingForRoomWhoseClientLeavesEndsAtOnce(t *testing.T) {
	r := startService(t, nil, nil)
	full, _ := r.s.o.Count.Ask(context.Background(), int64(answeringBytes()))
	defer full.Return()
	c := r.build(rustBody("ath_a", time.Minute))
	if c.resp.StatusCode != http.StatusOK {
		t.Fatalf("answered %d", c.resp.StatusCode)
	}
	r.slotsHeld(1)
	_ = c.c.Close()
	r.slotsHeld(0)
	if _, drops := r.k.asked(); len(drops) != 1 || len(r.k.spawns) != 0 {
		t.Fatalf("dropped %v, %d spawned", drops, len(r.k.spawns))
	}
}

// A reader that stops reading holds its build where it is: while it reads
// nothing, the build takes from its relay no more than the sockets between
// it and its reader hold; at its deadline the write fails, the build is
// released with no grace, and its count and slot go back at released
// (builder_service_test.exs:624, :663).
func TestAReaderThatStopsReadingEndsTheBuildAtItsDeadline(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", 3*time.Second)
	if tc, ok := c.c.(*net.TCPConn); ok {
		_ = tc.SetReadBuffer(4096)
	}
	sp.events <- attached()
	fed := feedOutput(sp, outputOf(t, 48<<20))
	time.Sleep(1500 * time.Millisecond) // sleep-ok: what the build takes from its relay while its reader reads nothing
	if taken, _, _ := sp.state(); taken*frame.MaxPayload > 16<<20 {
		t.Errorf("a reader that read nothing had %d bytes of output taken from the relay", taken*frame.MaxPayload)
	}
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	if got := sp.releasedWith(); got[0] != 0 || r.s.slots.taken() != 1 {
		t.Fatalf("released with %v, %d slots held", got, r.s.slots.taken())
	}
	<-fed
	sp.events <- released()
	r.slotsHeld(0)
	if held := r.s.o.Count.Held(); held != 0 {
		t.Fatalf("the count holds %d once the build is gone", held)
	}
}

// Each of the keeper's ends of a build is its terminal line, after its last
// words, and its slot goes back; the keeper is asked no drop of a place a
// spawn named, refused or not (builder_service_test.exs:817, :924, :931,
// :944, :957, :975, :983).
func TestEachOfTheKeepersEndsIsTheBuildsTerminalLine(t *testing.T) {
	cap, machine, either := protocol.MemoryCap, protocol.MemoryMachine, protocol.MemoryEither
	words := stderr("the command's last words\n")
	for _, c := range []struct {
		why    string
		events []keeperclient.Event
		want   builderprotocol.Refusal
	}{
		{"ended at its memory bound", []keeperclient.Event{attached(), words, killedBy("SIGKILL", &cap), released()}, builderprotocol.MemoryAt(1 << 30)},
		{"ended for the machine's memory", []keeperclient.Event{attached(), words, killedBy("SIGKILL", &machine), released()}, builderprotocol.MemoryBy(machine)},
		{"ended for memory at a limit the kernel cannot name", []keeperclient.Event{attached(), words, killedBy("SIGKILL", &either), released()}, builderprotocol.MemoryBy(either)},
		{"killed for any other reason", []keeperclient.Event{attached(), words, killedBy("SIGTERM", nil), released()}, builderprotocol.FailedSignal("SIGTERM")},
		{"a bound the keeper cannot enforce", []keeperclient.Event{{Kind: keeperclient.EventRefused, Code: protocol.CodeMemoryUnavailable}}, builderprotocol.Unavailable(memoryUnavailable)},
		{"no uid free", []keeperclient.Event{{Kind: keeperclient.EventRefused, Code: protocol.CodeCapacity}}, builderprotocol.Capacity(2)},
		{"cyfr-locus lost mid-build", []keeperclient.Event{attached(), words, {Kind: keeperclient.EventChannelLost}}, builderprotocol.Unavailable("cyfr-locus could not run the build (channel_lost)")},
	} {
		t.Run(c.why, func(t *testing.T) {
			r := startService(t, nil, nil)
			cl, sp := r.running("ath_a", time.Minute)
			for _, e := range c.events {
				sp.events <- e
			}
			lines := cl.rest()
			if len(lines) == 0 || lines[len(lines)-1] != refusalBytes(t, c.want) {
				t.Fatalf("answered %q", lines)
			}
			if c.events[0].Kind == keeperclient.EventAttached &&
				(len(lines) < 2 || lines[len(lines)-2] != progressText(t, "output", "the command's last words")) {
				t.Fatalf("answered %q, its last words not before its end", lines)
			}
			r.slotsHeld(0)
			if held := r.s.o.Count.Held(); held != 0 {
				t.Fatalf("the count holds %d once the build is gone", held)
			}
			if _, drops := r.k.asked(); len(drops) != 0 {
				t.Fatalf("the keeper was asked to drop %v", drops)
			}
		})
	}
}

// A build's place is made for its athanor, of any id the other Locus wires
// take, before it is prepared, named by its spawn, in the build pool; one
// that prepares to no build is dropped (builder_service_test.exs:834, :427,
// :434).
func TestABuildsPlaceIsMadeForItsAthanorBeforeItIsPreparedAndNamedByItsSpawn(t *testing.T) {
	r := startService(t, nil, nil)
	_, sp := r.running("family@example", time.Minute)
	places, _ := r.k.asked()
	if len(places) != 1 || places[0].Athanor != "family@example" || places[0].Kind != protocol.KindBuild ||
		sp.req.Place != places[0].ID || sp.req.Pool != Pool {
		t.Fatalf("placed %+v, spawned %+v", places, sp.req)
	}
	for _, c := range []struct {
		why  string
		body []byte
		want builderprotocol.Refusal
	}{
		{"sources that make no build", buildBody("ath_b", "rust", "reagent", time.Minute, "lib.rs", "x"),
			builderprotocol.Malformed("a rust build needs src/lib.rs among its sources")},
		{"a toolchain this machine lacks", buildBody("ath_b", "javascript", "tincture", time.Minute, "package.json", "{}", "package-lock.json", "{}"),
			builderprotocol.Unavailable("the javascript toolchain is not installed in this image")},
	} {
		cl := r.build(c.body)
		b, _ := io.ReadAll(cl.resp.Body)
		if cl.resp.StatusCode != c.want.Status() || string(b) != refusalBytes(t, c.want)+"\n" {
			t.Errorf("%s: answered %d %s", c.why, cl.resp.StatusCode, b)
		}
	}
	places, drops := r.k.dropped(t, 2)
	if len(places) != 3 || len(drops) != 2 || drops[0] != places[1].ID || drops[1] != places[2].ID {
		t.Fatalf("placed %v, dropped %v", places, drops)
	}
	if len(r.k.spawns) != 0 {
		t.Fatalf("%d spawned for builds that make none", len(r.k.spawns))
	}
}

// A place the keeper answers past 5 s runs; one it refuses for room says
// what holds it as the keeper said it for that build's place, each to its
// own athanor; and the next runs once there is room
// (builder_service_test.exs:861).
func TestAPlaceRefusedForRoomSaysWhatHoldsItAndTheNextRuns(t *testing.T) {
	r := startService(t, nil, nil)
	const mib = 1 << 20
	held := map[string]protocol.Held{
		"ath_one": {Need: 800 * mib, Free: 64 * mib, Mine: []protocol.Holding{{Kind: "program", Bytes: 384 * mib}}, Others: 512 * mib},
		"ath_two": {Need: 800 * mib, Free: 64 * mib, Mine: []protocol.Holding{}, Others: 896 * mib},
	}
	r.k.place = func(_ context.Context, req protocol.Request) (Placed, error) {
		h := held[req.Athanor]
		return Placed{}, &keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: &h}
	}
	for _, athanor := range []string{"ath_one", "ath_two"} {
		c := r.build(rustBody(athanor, time.Minute))
		b, _ := io.ReadAll(c.resp.Body)
		if c.resp.StatusCode != 423 || string(b) != refusalBytes(t, builderprotocol.NoMemory(held[athanor]))+"\n" {
			t.Fatalf("%s answered %d %s", athanor, c.resp.StatusCode, b)
		}
	}
	r.k.mu.Lock()
	r.k.place = func(ctx context.Context, _ protocol.Request) (Placed, error) {
		select {
		case <-time.After(5*time.Second + 200*time.Millisecond): // the keeper's room came past 5 s
			return Placed{}, nil
		case <-ctx.Done():
			return Placed{}, ctx.Err()
		}
	}
	r.k.mu.Unlock()
	_, sp := r.running("ath_a", time.Minute)
	sp.events <- attached()
	sp.events <- exitedWith(0)
	sp.events <- released()
}

// panickingWriter fails its handler on its third write, the stream open.
type panickingWriter struct {
	http.ResponseWriter
	writes *atomic.Int32
}

func (p panickingWriter) Write(b []byte) (int, error) {
	if p.writes.Add(1) == 3 {
		panic("a handler failed as it wrote")
	}
	return p.ResponseWriter.Write(b)
}

func (p panickingWriter) Unwrap() http.ResponseWriter { return p.ResponseWriter }

// A handler's panic mid-stream is its build's client gone: the build is
// released with no grace, its slot held until released and given back
// then, and the next build is answered (builder_service_test.exs:1030).
func TestAHandlersPanicMidStreamHoldsItsSlotUntilReleased(t *testing.T) {
	var writes atomic.Int32
	r := startService(t, nil, func(h http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			h.ServeHTTP(panickingWriter{w, &writes}, req)
		})
	})
	c := r.build(rustBody("ath_a", time.Minute))
	sp := r.k.spawned(t)
	sp.events <- attached()
	sp.events <- stderr("one\ntwo\nthree\n")
	_, _ = io.ReadAll(c.resp.Body)
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	if r.s.slots.taken() != 1 {
		t.Fatal("the slot went back before released")
	}
	sp.events <- released()
	r.slotsHeld(0)
	writes.Store(-100)
	_, next := r.running("ath_b", time.Minute)
	next.events <- attached()
}

// A build past its deadline whose client left frees its only slot at the
// keeper's released, and the next build is not refused: the deadline's
// release first, then the client leaves, then the timeout line is written
// to no one (builder_service_test.exs:1060).
func TestABuildPastItsDeadlineWhoseClientLeftFreesItsOnlySlotAtReleased(t *testing.T) {
	r := startService(t, func(o *ServiceOptions) { o.Cap = 1 }, nil)
	deadline := time.Now().Add(1500 * time.Millisecond)
	c, sp := r.running("ath_a", 1500*time.Millisecond)
	sp.events <- attached()
	waitFor(t, "the deadline's release", func() bool { return len(sp.releasedWith()) > 0 })
	if time.Now().Before(deadline.Add(-100 * time.Millisecond)) {
		t.Fatal("released before the deadline: not the deadline's")
	}
	_ = c.c.Close()
	time.Sleep(time.Second) // sleep-ok: past the deadline, the client gone, the keeper not yet saying released
	if r.s.slots.taken() != 1 {
		t.Fatal("the only slot went back before released")
	}
	sp.events <- released()
	r.slotsHeld(0)
	_, next := r.running("ath_a", time.Minute)
	next.events <- attached()
}

// panickyKeeper's place fails its owner for athanor ath_p; and a spawn of
// athanor ath_r fails its run as the run takes its first data.
type panickyKeeper struct{ *buildKeeper }

func (k panickyKeeper) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	if req.Athanor == "ath_p" {
		panic("a keeper that fails its caller")
	}
	return k.buildKeeper.Place(ctx, req)
}

func (k panickyKeeper) Spawn(req protocol.Request) (Spawn, error) {
	sp, _ := k.buildKeeper.Spawn(req)
	places, _ := k.asked()
	for _, p := range places {
		if p.ID == req.Place && p.Athanor == "ath_r" {
			return takenPanics{sp.(*scriptedSpawn)}, nil
		}
	}
	return sp, nil
}

// takenPanics is a spawn whose run fails as it takes the spawn's data.
type takenPanics struct{ *scriptedSpawn }

func (takenPanics) Taken() { panic("a spawn that fails its run") }

// A build made to fail in its owner ends alone: one failed before its
// spawn closes its connection unanswered, holding nothing; one failed in
// its run is released, holds its slot until released, and its stream ends
// with no terminal line; a second athanor's build completes meanwhile
// (builder_service_test.exs:1025, plan 17.5).
func TestABuildMadeToFailInItsOwnerEndsAloneWhileAnotherCompletes(t *testing.T) {
	r := startService(t, func(o *ServiceOptions) { o.Cap = 3 }, nil)
	r.s.o.Keeper = panickyKeeper{r.k}
	other, osp := r.running("ath_o", time.Minute)
	osp.events <- attached()

	body := rustBody("ath_p", time.Minute)
	if _, err := r.attempt(body, r.header(body, "n_owner_fails")); err == nil {
		t.Fatal("a build whose owner failed before its stream was answered")
	}
	if !strings.Contains(strings.Join(r.log.all(), "\n"), "a build's owner failed: string") {
		t.Errorf("the owner's failure was not logged: %q", r.log.all())
	}

	failed, fsp := r.running("ath_r", time.Minute)
	fsp.events <- attached()
	fsp.events <- stderr("a line\n")
	waitFor(t, "the failed run's release", func() bool { return len(fsp.releasedWith()) > 0 })
	if r.s.slots.taken() != 2 {
		t.Fatalf("%d slots held while the failed build is not released", r.s.slots.taken())
	}
	fsp.events <- released()
	for _, l := range failed.rest() {
		if k := typeOf(t, l); k != "progress" {
			t.Errorf("the failed build answered a %s line: %s", k, l)
		}
	}

	fed := feedOutput(osp, outputOf(t, 10), exitedWith(0), released())
	lines := other.rest()
	<-fed
	if len(lines) == 0 || typeOf(t, lines[len(lines)-1]) != "result" {
		t.Fatalf("the other athanor's build answered %q", lines)
	}
	r.slotsHeld(0)
}
