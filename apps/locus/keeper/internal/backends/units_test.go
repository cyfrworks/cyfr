// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	stdlog "log"
	"math"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// The nonces are bounded by time: every nonce recorded is let go once its
// ts plus the window has passed, whatever its version, so the count falls
// to none; and a version holding MaxNonces live refuses another.
func TestTheNoncesFallAfterTheWindow(t *testing.T) {
	n := newNonces()
	const now = int64(1_789_305_250_000)
	for v := uint64(1); v <= 3; v++ {
		for i := 0; i < 100; i++ {
			inv := lb.Invoke{Owner: lb.Owner{Athanor: "ath_a", Server: "mcp_a", Generation: 1, Epoch: v},
				Nonce: "n" + strconv.Itoa(i), Ts: uint64(now)}
			if code := claim(n, inv, now); code != "" {
				t.Fatalf("nonce %d of version %d: %s", i, v, code)
			}
		}
	}
	if got := n.size(); got != 300 {
		t.Fatalf("%d nonces live, want 300", got)
	}
	last := lb.Invoke{Owner: lb.Owner{Athanor: "ath_a", Server: "mcp_a", Generation: 1, Epoch: 1}, Nonce: "n0", Ts: uint64(now)}
	if code := claim(n, last, now+lb.NonceWindowMs); code != "replay" {
		t.Fatalf("at the window's last millisecond a nonce is %q, want replay", code)
	}
	if got := n.size(); got != 300 {
		t.Fatalf("%d nonces live at the window's last millisecond, want 300", got)
	}
	if code := claim(n, last, now+lb.NonceWindowMs+1); code != "" {
		t.Fatalf("past the window a nonce is %q", code)
	}
	if got := n.size(); got != 1 {
		t.Fatalf("%d nonces live past the window, want only the one just claimed", got)
	}
	n = newNonces() // a version at its bound, on a clock not yet past its window
	full := lb.Owner{Athanor: "ath_a", Server: "mcp_b", Generation: 1, Epoch: 1}
	for i := 0; i < lb.MaxNonces; i++ {
		if code := claim(n, lb.Invoke{Owner: full, Nonce: "f" + strconv.Itoa(i), Ts: uint64(now)}, now); code != "" {
			t.Fatalf("nonce %d: %s", i, code)
		}
	}
	if code := claim(n, lb.Invoke{Owner: full, Nonce: "one more", Ts: uint64(now)}, now); code != "nonce_cache_full" {
		t.Fatalf("a version at its bound answers %q", code)
	}
}

type pausedMasker struct {
	terminalMasker
	started chan struct{}
	resume  chan struct{}
}

func (m pausedMasker) Chunk(data []byte) []byte {
	close(m.started)
	<-m.resume
	return m.terminalMasker.Chunk(data)
}

// While one home masks a terminal write, another home can buffer and read
// its own output. The first home receives its bytes only once masked.
func TestAnotherHomeCanReadWhileATerminalWriteIsBeingMasked(t *testing.T) {
	b := newBuffers(1 << 20)
	first := b.open("home_a", "ss_terminal", true, []string{"sample-value"})
	other := b.open("home_b", "ss_other", false, nil)
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	masker := pausedMasker{first.masker, make(chan struct{}), make(chan struct{})}
	first.masker = masker
	defer close(masker.resume)

	written := make(chan struct{})
	go func() {
		defer close(written)
		b.stdout(first, []byte("sample-value"))
	}()
	select {
	case <-masker.started:
	case <-ctx.Done():
		t.Fatal("terminal masking did not start")
	}
	read := make(chan reading, 1)
	go func() {
		b.stdout(other, []byte("ready\n"))
		r, _, _ := b.read(other, 0, lb.MaxSessionBytes)
		read <- r
	}()
	select {
	case r := <-read:
		if len(r.entries) != 1 || string(r.entries[0].Data) != "ready" {
			t.Fatalf("the other home received %+v", r.entries)
		}
	case <-ctx.Done():
		t.Fatal("the other home's output waited for terminal masking")
	}

	masker.resume <- struct{}{}
	select {
	case <-written:
	case <-ctx.Done():
		t.Fatal("the terminal write did not finish")
	}
	r, _, _ := b.read(first, 0, lb.MaxSessionBytes)
	if len(r.entries) != 1 || string(r.entries[0].Data) != "[REDACTED]" {
		t.Fatal("the terminal did not receive its masked output")
	}
}

// A forgotten session's output is never charged to the unread count again:
// a read, a write or an end that still holds it, as one racing its forget
// does, charges nothing.
func TestAForgottenOutputIsNeverChargedAgain(t *testing.T) {
	b := newBuffers(1 << 20)
	o := b.open("home", "ss_forgotten", false, nil)
	b.stdout(o, []byte("one line\n"))
	b.forget(o)
	b.read(o, 0, lb.MaxSessionBytes)
	b.stdout(o, []byte("another\n"))
	b.stderr(o, []byte("err"))
	b.end(o, protocol.Exited{Code: ptr(0)}, false)
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.outs) != 0 || b.total != 0 {
		t.Fatalf("the count holds %d outputs, %d bytes, after the output was forgotten", len(b.outs), b.total)
	}
}

// A clock that steps back brings no swept nonce's window back: a request is
// judged at the highest instant yet read, so the replay of a nonce let go
// at a later reading is refused.
func TestAClockSteppingBackBringsNoSweptNoncesWindowBack(t *testing.T) {
	n := newNonces()
	const ts = int64(1_789_305_250_000)
	window := func(inv lb.Invoke) func(int64) (lb.Invoke, string) {
		return func(now int64) (lb.Invoke, string) {
			if d := int64(inv.Ts) - now; d < -lb.WindowMs || d > lb.WindowMs {
				return inv, "unauthorized"
			}
			return inv, ""
		}
	}
	o := lb.Owner{Athanor: "ath_a", Server: "mcp_a", Generation: 1, Epoch: 1}
	first := lb.Invoke{Owner: o, Nonce: "n1", Ts: uint64(ts)}
	if _, _, code := n.admit(ts, window(first)); code != "" {
		t.Fatalf("the first request: %s", code)
	}
	later := lb.Invoke{Owner: o, Nonce: "n2", Ts: uint64(ts + lb.WindowMs + 1)}
	if _, _, code := n.admit(ts+lb.WindowMs+1, window(later)); code != "" {
		t.Fatalf("a later request: %s", code)
	}
	if _, _, code := n.admit(ts+lb.WindowMs, window(first)); code == "" {
		t.Fatal("the first request's replay, its clock stepped back into its window, was admitted")
	}
}

// The unread bound: past it, the session holding most drops its oldest,
// whichever session's write passed it, and the count stays within it.
func TestTheSessionHoldingMostDropsPastTheUnreadBound(t *testing.T) {
	b := newBuffers(5000)
	big := b.open("home", "ss_big", false, nil)
	small := b.open("home", "ss_small", false, nil)
	line := []byte(strings.Repeat("x", 1000) + "\n")
	for i := 0; i < 4; i++ {
		b.stdout(big, line)
	}
	b.stdout(small, line)
	b.stdout(small, line) // passes the bound: big holds most
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.total > b.bound {
		t.Fatalf("the count holds %d past its bound %d", b.total, b.bound)
	}
	if big.buf.Dropped() == 0 || small.buf.Dropped() != 0 {
		t.Fatalf("dropped: big %d, small %d; the one holding most drops", big.buf.Dropped(), small.buf.Dropped())
	}
}

// A relay that has not attached within its bound of the spawned is told as
// a relay fault NotAttached, once; one that attached never is.
func TestTheAttachBoundTellsARelayNotAttached(t *testing.T) {
	inner := &scriptSpawn{k: &scriptKeeper{}, wake: make(chan struct{}, 1),
		events: []keeperclient.Event{{Kind: keeperclient.EventSpawned, SpawnID: "sp_1"}}}
	a := &attachBound{inner: inner, wait: 20 * time.Millisecond}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if e, err := a.Next(ctx); err != nil || e.Kind != keeperclient.EventSpawned {
		t.Fatalf("first %v %v", e, err)
	}
	e, err := a.Next(ctx)
	if err != nil || e.Kind != keeperclient.EventRelayFault || e.Code != NotAttached {
		t.Fatalf("past the bound: %v %v", e, err)
	}
	attached := &scriptSpawn{k: &scriptKeeper{}, wake: make(chan struct{}, 1), events: []keeperclient.Event{
		{Kind: keeperclient.EventSpawned, SpawnID: "sp_2"}, {Kind: keeperclient.EventAttached}}}
	b := &attachBound{inner: attached, wait: 20 * time.Millisecond}
	for range 2 {
		if _, err := b.Next(ctx); err != nil {
			t.Fatal(err)
		}
	}
	quiet, stop := context.WithTimeout(ctx, 100*time.Millisecond)
	defer stop()
	if e, err := b.Next(quiet); err == nil {
		t.Fatalf("an attached relay told %v", e)
	}
}

// A panic in a handler ends the role, which net/http would otherwise
// recover and fail that request alone: run as a child of this test, a
// served service whose handler panics ends its process.
func TestAHandlersPanicEndsTheRole(t *testing.T) {
	if os.Getenv("BACKENDS_HANDLER_PANIC") == "1" {
		handlerPanicChild()
		return
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestAHandlersPanicEndsTheRole$", "-test.count=1")
	cmd.Env = append(os.Environ(), "BACKENDS_HANDLER_PANIC=1")
	out, err := cmd.CombinedOutput()
	if err == nil || !strings.Contains(string(out), "backends: the service's handler panicked") ||
		strings.Contains(string(out), "the role lived on") {
		t.Fatalf("the child ended %v:\n%s", err, out)
	}
}

// panicClock is a clock whose instant is a fault.
type panicClock struct{ SystemClock }

func (panicClock) Now() time.Time { panic("a fault under the handler") }

func handlerPanicChild() {
	svc := &Service{o: Options{Clock: panicClock{}, Boot: "bb_x"}}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	go func() { _ = listener.NewServer(svc, stdlog.New(io.Discard, "", 0)).Serve(listener.Accepting(ln)) }()
	req, _ := http.NewRequest(http.MethodPost, "http://"+ln.Addr().String()+lb.ControlRoute, strings.NewReader("{}"))
	req.Header.Set(macenvelope.AuthHeader, "v1 kind=control")
	resp, err := http.DefaultClient.Do(req)
	if err == nil {
		_ = resp.Body.Close()
	}
	time.Sleep(2 * time.Second) // sleep-ok: the process must end before this does
	os.Stdout.WriteString("the role lived on\n")
	os.Exit(0)
}

// A session whose own goroutine panics is ended alone: released with no
// grace and no crash counted, its key free for the next lifetime only at
// its release, and another owner's session goes on and answers.
func TestASessionsOwnPanicEndsItAlone(t *testing.T) {
	v := loadVectors(t)
	ids := []string{"ss_" + strings.Repeat("0", 31) + "1", "ss_" + strings.Repeat("0", 31) + "2", "ss_" + strings.Repeat("0", 31) + "3"}
	r := newRig(t, v, given{SessionIDs: ids})
	root, _ := macenvelope.DecodeRoot(v.KeyHex)
	c := &backendstest.Client{Home: vectorHome, Root: root, Base: "http://" + r.addr, G: 3, CyfrBoot: "boot_k2", Boot: r.boot, Reads: v.reads(t).word(),
		Now: func() int64 { return r.clock.Now().UnixMilli() }}
	programs := []map[string]any{{"name": "fetch", "command": "true", "env_names": []string{}, "home": "scratch"}}
	env := map[string]map[string]string{"fetch": {}}
	a, b := c.Owner("ath_a", "mcp_a", 1), c.Owner("ath_b", "mcp_b", 1)
	for _, o := range []lb.Owner{a, b} {
		if got := c.Sync(t, o, 60_000, 600_000, programs, env); got.Status != 200 {
			t.Fatalf("sync: %s", got.Raw)
		}
	}
	open := func(o lb.Owner, n int) backendstest.Answer {
		return c.Session(t, o, "open", map[string]any{"program": "fetch", "key": "k", "mode": "run", "lifetime": c.Lifetime(n), "argv": []string{}})
	}
	if got := open(a, 1); got.Body["session"] != ids[0] {
		t.Fatalf("open a: %s", got.Raw)
	}
	if got := open(b, 2); got.Body["session"] != ids[1] {
		t.Fatalf("open b: %s", got.Raw)
	}
	spawnOf := func(id string) *scriptSpawn {
		r.keeper.mu.Lock()
		defer r.keeper.mu.Unlock()
		return r.keeper.spawns[id]
	}
	sa := spawnOf(ids[0])
	sa.mu.Lock()
	sa.panics = true
	sa.mu.Unlock()
	sa.push(t, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStdout, Data: []byte("x\n")})
	r.saw(t, 0, map[string]json.RawMessage{"releases": json.RawMessage("1")})
	spawnOf(ids[1]).push(t, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStdout, Data: []byte("hello\n")})
	got := c.Session(t, b, "recv", map[string]any{"session": ids[1], "after": 0, "max_wait_ms": 0})
	if lines, _ := got.Body["lines"].([]any); len(lines) != 1 {
		t.Fatalf("the other owner's session answered %s", got.Raw)
	}
	next := make(chan backendstest.Answer, 1)
	go func() { next <- open(a, 3) }()
	select {
	case got := <-next:
		t.Fatalf("the key's next lifetime opened before the release: %s", got.Raw)
	case <-time.After(200 * time.Millisecond): // sleep-ok: every bound runs on the scripted clock; an open let through comes at once
	}
	sa.released()
	sa.push(t, keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocol.Exited{Signal: ptr("SIGKILL")}},
		keeperclient.Event{Kind: keeperclient.EventReleased})
	if got := <-next; got.Body["session"] != ids[2] || got.Body["resumed"] != false {
		t.Fatalf("the key's next lifetime: %s", got.Raw)
	}
	status := c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
	if !strings.Contains(status.Raw, `"restarts":0`) {
		t.Fatalf("a session the service ended counted a crash: %s", status.Raw)
	}
}

// A period a message carries past a time.Duration's range is held at the
// most a Duration holds, never wrapped below zero.
func TestAWirePeriodPastADurationsRangeIsHeldAtItsMost(t *testing.T) {
	most := time.Duration(math.MaxInt64/int64(time.Millisecond)) * time.Millisecond
	for _, n := range []uint64{math.MaxUint64, math.MaxInt64, maxDurationMs + 1, maxDurationMs} {
		if got := wireMs(n); got != most {
			t.Errorf("a period of %d ms is %v, not %v", n, got, most)
		}
	}
	if got := wireMs(1500); got != 1500*time.Millisecond {
		t.Errorf("a period of 1500 ms is %v", got)
	}
}

func ptr[T any](v T) *T { return &v }

var errTestStdinTimeout = fmt.Errorf("%w: %w", keeperclient.ErrStdinClosed, os.ErrDeadlineExceeded)

func TestAStdinTimeoutRefusesTheSendAndDoesNotCountACrash(t *testing.T) {
	r := newOwnerRig(t, given{})
	owner := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, owner, 600_000, program("scratch", nil))
	id := r.open(t, owner, 1, nil)
	sp := r.spawnOf(t, id)
	sp.mu.Lock()
	sp.write = func([]byte) error { return errTestStdinTimeout }
	sp.mu.Unlock()

	if got := r.c.Session(t, owner, "send", map[string]any{"session": id, "lines": []string{"input"}}); got.Code() != "unavailable" {
		t.Errorf("the send after a relay timeout answered %s", got.Raw)
	}
	sp.push(t, keeperclient.Event{Kind: keeperclient.EventRelayFault, Code: "stdin_timeout", SpawnID: sp.spawnID})
	eventually(t, "the timed-out relay's release", func() bool {
		return len(r.releasedWith(t, id)) == 1
	})
	if graces := r.releasedWith(t, id); len(graces) != 1 || graces[0] != 0 {
		t.Fatalf("the relay's release used grace %v", graces)
	}

	sp.released()
	sp.push(t,
		keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: sp.spawnID, Exit: protocol.Exited{Signal: ptr("SIGKILL"), Retired: true}},
		keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: sp.spawnID},
	)
	status := r.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
	if status.Status != 200 || !strings.Contains(status.Raw, `"restarts":0`) {
		t.Fatalf("the relay fault counted a program crash: %s", status.Raw)
	}
	got := r.c.Session(t, owner, "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0})
	if got.Status != 200 || got.Body["running"] != false || got.Body["exit_code"] != nil {
		t.Fatalf("the session's receive answered %s", got.Raw)
	}
}

func TestAStdinTimeoutKeepsAnExitCodeOfTheProgramsOwn(t *testing.T) {
	r := newOwnerRig(t, given{})
	owner := r.theOwner()
	r.sync(t, owner, 600_000, program("scratch", nil))
	id := r.open(t, owner, 1, nil)
	sp := r.spawnOf(t, id)
	sp.push(t,
		keeperclient.Event{Kind: keeperclient.EventRelayFault, Code: keeperclient.RelayStdinTimeout},
		keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: sp.spawnID, Exit: protocol.Exited{Code: ptr(7)}},
	)
	status := r.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
	if status.Status != 200 || !strings.Contains(status.Raw, `"restarts":1`) {
		t.Fatalf("the program's own exit did not count as a crash: %s", status.Raw)
	}
	got := r.c.Session(t, owner, "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0})
	if got.Status != 200 || got.Body["running"] != false || !strings.Contains(got.Raw, `"exit_code":7`) || got.Body["ended_by"] != nil {
		t.Fatalf("the reader after the program's own exit got %s", got.Raw)
	}
}

func TestAStdinTimeoutKeepsAnIndependentCrashReportedAfterTheFault(t *testing.T) {
	for _, tc := range []struct {
		name string
		line bool
		exit protocol.Exited
		want string
	}{
		{"leader exit", false, protocol.Exited{Code: ptr(7)}, "exited code=7 signal=null"},
		{"killed by another", false, protocol.Exited{Signal: ptr("SIGKILL")}, "exited code=null signal=SIGKILL"},
		{"line too long", true, protocol.Exited{Signal: ptr("SIGKILL"), Retired: true}, "line too long"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := newOwnerRig(t, given{})
			owner := r.theOwner()
			r.sync(t, owner, 600_000, program("scratch", nil))
			id := r.open(t, owner, 1, nil)
			sp := r.spawnOf(t, id)
			if tc.line {
				data := []byte(strings.Repeat("x", lb.MaxLineBytes+1))
				for offset := 0; offset < len(data); offset += frame.MaxPayload {
					sp.push(t, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStdout,
						Data: data[offset:min(len(data), offset+frame.MaxPayload)]})
				}
			}
			sp.push(t, keeperclient.Event{Kind: keeperclient.EventRelayFault, Code: keeperclient.RelayStdinTimeout})
			eventually(t, "the timed-out spawn's release", func() bool {
				return len(r.releasedWith(t, id)) == 1
			})
			sp.released()
			sp.push(t, keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: sp.spawnID, Exit: tc.exit},
				keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: sp.spawnID})

			got := r.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
			if got.Status != 200 || !strings.Contains(got.Raw, `"restarts":1`) || !strings.Contains(got.Raw, tc.want) {
				t.Fatalf("the independent crash after the relay fault was lost: %s", got.Raw)
			}
		})
	}
}

// An end that the keeper made is no crash of the program, though the service had no cause
// to end it, and the same end by anyone else is one.
func TestAnEndTheKeeperMadeIsNoCrash(t *testing.T) {
	for _, retired := range []bool{true, false} {
		r := newOwnerRig(t, given{})
		owner := r.theOwner()
		r.sync(t, owner, 600_000, program("scratch", nil))
		sp := r.spawnOf(t, r.open(t, owner, 1, nil))
		sp.push(t, keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: sp.spawnID, Exit: protocol.Exited{Signal: ptr("SIGKILL"), Retired: retired}},
			keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: sp.spawnID})
		want := `"restarts":1`
		if retired {
			want = `"restarts":0`
		}
		got := r.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
		if got.Status != 200 || !strings.Contains(got.Raw, want) {
			t.Fatalf("made by the keeper %t, the end counted %s, want %s", retired, got.Raw, want)
		}
	}
}

func TestAStdinTimeoutAfterTheFirstFrameLeavesTheSendUncertain(t *testing.T) {
	r := newOwnerRig(t, given{})
	owner := r.theOwner()
	r.sync(t, owner, 600_000, program("scratch", nil))
	id := r.open(t, owner, 1, nil)
	sp := r.spawnOf(t, id)
	var piecesMu sync.Mutex
	var pieces []string
	sp.mu.Lock()
	sp.write = func(data []byte) error {
		piecesMu.Lock()
		defer piecesMu.Unlock()
		pieces = append(pieces, string(data))
		if len(pieces) == 1 {
			return nil
		}
		return errTestStdinTimeout
	}
	sp.mu.Unlock()

	got := r.c.Session(t, owner, "send", map[string]any{"session": id, "lines": []string{"first", strings.Repeat("x", 2*frame.MaxPayload)}})
	if got.Status != http.StatusInternalServerError || got.Code() != "uncertain" {
		t.Errorf("the send after a complete first frame answered %s", got.Raw)
	}
	piecesMu.Lock()
	defer piecesMu.Unlock()
	if len(pieces) != 2 || len(pieces[0]) != frame.MaxPayload || !strings.HasPrefix(pieces[0], "first\n") {
		t.Fatal("the relay did not accept a complete line before timing out at the second frame")
	}
}

func TestAStdinTimeoutReachesReadersAfterTheSenderGoes(t *testing.T) {
	for _, terminal := range []bool{false, true} {
		send, read := "send", "recv"
		var open map[string]any
		if terminal {
			send, read = "input", "output"
			open = map[string]any{"mode": "terminal", "rows": 24, "cols": 80}
		}
		t.Run(read, func(t *testing.T) {
			r := newOwnerRig(t, given{})
			owner := r.theOwner()
			r.sync(t, owner, 600_000, program("scratch", nil))
			id := r.open(t, owner, 1, open)
			sp := r.spawnOf(t, id)
			started, timeout := make(chan struct{}), make(chan struct{})
			sp.mu.Lock()
			sp.write = func([]byte) error {
				close(started)
				select {
				case <-timeout:
					return errTestStdinTimeout
				case <-t.Context().Done():
					return t.Context().Err()
				}
			}
			sp.mu.Unlock()
			args := map[string]any{"session": id}
			if terminal {
				args["bytes"] = "aW5wdXQ="
			} else {
				args["lines"] = []string{"input"}
			}
			conn := r.said(t, send, args, 1<<20)
			select {
			case <-started:
			case <-time.After(5 * time.Second):
				t.Fatal("the sender did not begin writing stdin")
			}
			_ = conn.Close()
			close(timeout)
			sp.push(t, keeperclient.Event{Kind: keeperclient.EventRelayFault, Code: "stdin_timeout", SpawnID: sp.spawnID})
			eventually(t, "the timed-out relay's release", func() bool {
				return len(r.releasedWith(t, id)) == 1
			})
			sp.released()
			sp.push(t, keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: sp.spawnID})

			got := r.c.Session(t, owner, read, map[string]any{"session": id, "after": 0, "max_wait_ms": 0})
			if got.Status != 200 || got.Body["running"] != false || got.Body["ended_by"] != "stdin_timeout" {
				t.Fatalf("the reader after the timed-out sender got %s", got.Raw)
			}
		})
	}
}
