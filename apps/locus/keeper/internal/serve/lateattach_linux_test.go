// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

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
// the keeper's exit and, within a moment, its release, then hands it on.
// What the relay carried reaches the owner before the release.
func TestARelayAttachedAfterItsReleaseStillDeliversItsOutput(t *testing.T) {
	ck := newClientKeeper(t, false)
	stand := standInAt(t, filepath.Join(filepath.Dir(ck.homes), "client"), ck.c.role.account)
	sp := ck.spawn(t, "late-1", "echo out; echo err >&2", nil, false)
	var kinds []keeperclient.EventKind
	for len(kinds) == 0 || kinds[len(kinds)-1] != evExited {
		kinds = append(kinds, hear(t, sp).Kind)
	}
	// The keeper's released follows its exit at once: the relay has
	// ended. The client's handshake of it comes only after.
	if e, quiet := silent(sp, 2*time.Second); !quiet {
		kinds = append(kinds, e.Kind)
	}
	stand.handOn(t)
	h := untilDone(t, sp)
	kinds = append(kinds, h.kinds...)
	if string(h.data[frame.StreamStdout]) != "out\n" || string(h.data[frame.StreamStderr]) != "err\n" ||
		kinds[len(kinds)-1] != evReleased {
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
// last lines, then tells its release.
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
	if !until(runtime.RunnerExited, 30*time.Second) {
		t.Fatalf("the runner's exit was not told: %s", log)
	}
	released := until(runtime.RunnerReleased, 2*time.Second)
	stand.handOn(t)
	if !released && !until(runtime.RunnerReleased, 30*time.Second) {
		t.Fatalf("the runner's release was not told: %s", log)
	}
	if !strings.Contains(log.String(), `runner rn-late-1: "the runner could not start"`) {
		t.Fatalf("the runner's last line was not logged:\n%s", log)
	}
}
