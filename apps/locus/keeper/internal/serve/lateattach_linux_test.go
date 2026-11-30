// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime"
)

// standIn is a test's stand-in at a client's attach socket: the one relay
// that connects is accepted and what it writes is held, whole, until handOn
// gives it to the client's own socket, moved aside, so the client's
// handshake of it runs only when the test says.
type standIn struct {
	moved string
	got   chan []byte
}

func standInAt(t *testing.T, dir string, acct Account) *standIn {
	t.Helper()
	path := filepath.Join(dir, keeperclient.AttachSocket)
	moved := filepath.Join(dir, "client-own.sock")
	if err := os.Rename(path, moved); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	if err := os.Chown(path, acct.UID, acct.GID); err != nil {
		t.Fatal(err)
	}
	s := &standIn{moved: moved, got: make(chan []byte, 1)}
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		b, _ := io.ReadAll(conn)
		conn.Close()
		s.got <- b
	}()
	return s
}

// forgotten waits until the keeper holds no spawn: it sends a retired
// spawn's released as it forgets it.
func (ck *clientKeeper) forgotten(t *testing.T) {
	t.Helper()
	for until := time.Now().Add(30 * time.Second); ; {
		ck.s.mu.Lock()
		n := len(ck.s.spawns)
		ck.s.mu.Unlock()
		if n == 0 {
			return
		}
		if time.Now().After(until) {
			t.Fatal("the keeper still holds a spawn")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the keeper's spawns
	}
}

// handOn waits for the relay to have ended, its whole connection held, and
// gives what it carried to the client's own socket.
func (s *standIn) handOn(t *testing.T) {
	t.Helper()
	var b []byte
	select {
	case b = <-s.got:
	case <-time.After(30 * time.Second):
		t.Fatal("no relay connected")
	}
	conn, err := net.Dial("unix", s.moved)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, err := conn.Write(b); err != nil {
		t.Fatal(err)
	}
}

// A spawn so short that its relay has ended, and the keeper has reported
// it released, before the client's handshake of the relay's connection:
// the test holds the connection at a stand-in until the owner has heard
// the keeper has forgotten the spawn, its exit and release sent, then hands
// it on. Nothing but the spawn's making is told before the handshake: what
// the relay carried reaches the owner first, then the exit and the
// release. The one window the test rests on is the 500 ms it
// gives the keeper's released to reach the client's reader once sent: a
// line slower than that would let it pass without the client's wait.
func TestARelayAttachedAfterItsReleaseStillDeliversItsOutput(t *testing.T) {
	ck := newClientKeeper(t, false)
	stand := standInAt(t, filepath.Join(filepath.Dir(ck.homes), "client"), ck.c.role.account)
	sp := ck.spawn(t, "late-1", "echo out; echo err >&2", nil, false)
	kinds := []keeperclient.EventKind{hear(t, sp).Kind}
	// The keeper's exit and released follow once the relay has ended and
	// the spawn is retired. The client's handshake of it comes only after.
	ck.forgotten(t)
	if e, quiet := silent(sp, 500*time.Millisecond); !quiet {
		kinds = append(kinds, e.Kind)
	}
	stand.handOn(t)
	h := untilDone(t, sp)
	kinds = append(kinds, h.kinds...)
	if string(h.data[frame.StreamStdout]) != "out\n" || string(h.data[frame.StreamStderr]) != "err\n" ||
		!slices.Equal(kinds, []keeperclient.EventKind{evSpawned, evAttached, evData, evExited, evReleased}) {
		t.Fatalf("heard %v, stdout %q, stderr %q", kinds, h.data[frame.StreamStdout], h.data[frame.StreamStderr])
	}
}

// handleLog is a runtime Logger that keeps its lines.
type handleLog struct {
	mu    sync.Mutex
	lines []string
}

func (l *handleLog) add(f string, a ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, fmt.Sprintf(f, a...))
}
func (l *handleLog) Info(f string, a ...any)  { l.add(f, a...) }
func (l *handleLog) Warn(f string, a ...any)  { l.add(f, a...) }
func (l *handleLog) Error(f string, a ...any) { l.add(f, a...) }
func (l *handleLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.lines, "\n")
}

// A runner that dies at boot faster than the role's handshake of its
// relay, as the previous test's spawn does: the runtime's handle logs its
// last lines, then tells its exit and its release; neither is told before
// the handshake. It rests on the same 500 ms window.
func TestARunnerThatDiesBeforeItsHandshakeHasItsLastLinesLogged(t *testing.T) {
	ck := newClientKeeper(t, false)
	stand := standInAt(t, filepath.Join(filepath.Dir(ck.homes), "client"), ck.c.role.account)
	events := make(chan runtime.HandleEvent, 32)
	log := &handleLog{}
	runtime.StartHandle(runtime.HandleOptions{ID: "rn-late-1", ServiceID: "svc-1", Boot: "boot-1",
		Keeper: runtime.Keepers(ck.client), Command: []string{"/bin/sh", "-c", "echo the runner could not start >&2; exit 3"},
		Owner: func(e runtime.HandleEvent) { events <- e }, Events: func(runnerwire.Event) {}, Log: log,
		WatchdogGrace: time.Second})
	until := func(kind runtime.HandleEventKind, d time.Duration) bool {
		deadline := time.After(d)
		for {
			select {
			case e := <-events:
				if e.Kind == kind {
					return true
				}
			case <-deadline:
				return false
			}
		}
	}
	ck.forgotten(t)
	if until(runtime.RunnerExited, 500*time.Millisecond) {
		t.Fatalf("the runner's exit was told before its relay's handshake: %s", log)
	}
	stand.handOn(t)
	if !until(runtime.RunnerExited, 30*time.Second) || !until(runtime.RunnerReleased, 30*time.Second) {
		t.Fatalf("the runner's exit and release were not told: %s", log)
	}
	if !strings.Contains(log.String(), `runner rn-late-1: "the runner could not start"`) {
		t.Fatalf("the runner's last line was not logged:\n%s", log)
	}
}

// String is every line the runtime logged.
func (l *runtimeLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.lines, "\n")
}

// A runner whose relay cannot dial the client's attach socket, on the
// runtime's own pool: it exits at once, its control channel's end read, and
// the keeper retires it. The client tells its exit and its release
// together, a drain bound after the keeper's release, having waited for an
// attach that never comes: until then the pool holds it untainted, and its
// retirement bound (runtime's retireBound, 10 s from the taint) starts only
// then, so the pool never says it unretired.
func TestARunnerWhoseRelayCannotDialIsReleasedWithinThePoolsRetirementBound(t *testing.T) {
	ck := runtimeKeeper(t, admission.FloorBytes)
	dir := filepath.Join(filepath.Dir(ck.homes), "client")
	path := filepath.Join(dir, keeperclient.AttachSocket)
	aside := filepath.Join(dir, "client-own.sock")
	if err := os.Rename(path, aside); err != nil {
		t.Fatal(err)
	}
	moved := true
	restore := func() {
		if moved {
			moved = false
			if err := os.Rename(aside, path); err != nil {
				t.Fatal(err)
			}
		}
	}
	t.Cleanup(restore)
	p, _, log := runtimePool(t, ck, `cat <&3 >/dev/null; exit 3`)
	spawns := func() int {
		ck.s.mu.Lock()
		defer ck.s.mu.Unlock()
		return len(ck.s.spawns)
	}
	poll := func(what string, done func() bool) time.Time {
		for until := time.Now().Add(60 * time.Second); !done(); {
			if time.Now().After(until) {
				t.Fatalf("%s: the pool counted %v; the log: %s", what, p.Status().Runners, log)
			}
			time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the keeper's spawns and the pool's counts
		}
		return time.Now()
	}
	// The floor's runner: its relay finds no socket, so its control channel
	// ends unread and it exits; the keeper retires it and sends its exit and
	// release. Its refill, made as the pool hears its end, finds the socket
	// again.
	poll("the runner's spawn", func() bool { return spawns() == 1 })
	at := poll("the keeper's release of it", func() bool { return spawns() == 0 })
	restore()
	time.Sleep(time.Until(at.Add(time.Second))) // sleep-ok: well inside the client's wait for an attach
	if n := p.Status().Runners["tainted"]; n != 0 {
		t.Fatalf("a second after the keeper's release, the pool counted %d runner tainted: its exit was told before its release", n)
	}
	// The pool refills once it hears the runner's end, its exit with its
	// release: the refill's spawn marks when it heard.
	gone := poll("its exit and release, and the refill", func() bool { return spawns() == 1 })
	if took := gone.Sub(at); took < keeperclient.DrainBound-250*time.Millisecond || took > keeperclient.DrainBound+3*time.Second {
		t.Fatalf("its end told %v after the keeper's release; the log: %s", took, log)
	}
	time.Sleep(time.Until(gone.Add(11 * time.Second))) // sleep-ok: past the pool's retirement bound from the taint
	if strings.Contains(log.String(), "within the retirement bound") {
		t.Fatalf("the pool said a runner unretired: %s", log)
	}
}
