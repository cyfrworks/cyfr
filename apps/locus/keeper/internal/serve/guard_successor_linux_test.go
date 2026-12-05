// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/logx"
)

// deadGuard is the control socket a guard leaves as its process ends: the
// file stands and nothing listens, so a dial is refused.
func deadGuard(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "guard.sock")
	l, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: path, Net: "unixpacket"})
	if err != nil {
		t.Fatal(err)
	}
	l.SetUnlinkOnClose(false)
	l.Close()
	if _, err := os.Lstat(path); err != nil {
		t.Fatalf("the dead guard's socket: %v", err)
	}
	return path
}

// successorAt is a guard's successor on path, as the guard's start makes
// it: the earlier socket removed, a new one bound, and each connection
// greeted with a hello (greet) or closed unanswered. Each connection runs
// accepted first.
func successorAt(t *testing.T, path string, greet bool, accepted func()) {
	t.Helper()
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	l, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: path, Net: "unixpacket"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	hello, err := guard.Encode(guard.Message{Type: guard.TypeHello, Netns: "net:[4026532999]"})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			c, err := l.AcceptUnix()
			if err != nil {
				return
			}
			if accepted != nil {
				accepted()
			}
			if greet {
				_, _ = c.Write(hello)
			}
			c.Close()
		}
	}()
}

// syncBuffer is a log the keeper's goroutines write to while the test
// reads it.
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// waiting fails the test where code answers within d: the keeper must
// still be waiting for its guard's successor.
func waiting(t *testing.T, code <-chan int, d time.Duration, why string) {
	t.Helper()
	select {
	case c := <-code:
		t.Fatalf("the keeper ended %d %s", c, why)
	case <-time.After(d):
	}
}

// The guard's loss under a role's route ends every role, and the keeper's
// exit then waits for the guard's successor: run ends only once a guard
// greets on the control socket, every role's process gone by then, and
// with the loss's code.
func TestTheKeeperEndsOnceItsLostGuardsSuccessorGreets(t *testing.T) {
	rk := newRolesKeeper(t, nil)
	rk.s.cfg.Guard = deadGuard(t)
	var log syncBuffer
	rk.s.log = logx.NewWriter(io.MultiWriter(&log, testLog()), "cyfr-locus", false)
	code := make(chan int, 1)
	go func() {
		c := rk.s.run()
		close(rk.running)
		code <- c
	}()
	for _, ru := range rk.roles {
		ru.accept(t)
	}
	rk.s.guardLost(1)
	// serve's last line on the keeper's end: run has only the wait left.
	for deadline := time.Now().Add(60 * time.Second); !strings.Contains(log.String(), "every role and spawn ended"); runtime.Gosched() {
		if time.Now().After(deadline) {
			t.Fatalf("the keeper's end did not finish: %s", log.String())
		}
	}
	waiting(t, code, time.Second, "before its guard's successor greeted")
	// Every role's process is gone when the successor is first dialled.
	leftover := make(chan string, 8)
	var dialled sync.Once
	successorAt(t, rk.s.cfg.Guard, true, func() {
		dialled.Do(func() {
			for _, ru := range rk.roles {
				if procs, err := ru.r.leaf.Procs(); err != nil || len(procs) != 0 {
					leftover <- fmt.Sprintf("role %s's leaf as its guard's successor is dialled: %v, %v", ru.r.spec.Name, procs, err)
				}
			}
			close(leftover)
		})
	})
	select {
	case c := <-code:
		if c != ExitLost {
			t.Fatalf("the keeper ended %d, want %d", c, ExitLost)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the keeper did not end once its guard's successor greeted")
	}
	select {
	case why, open := <-leftover:
		if open {
			t.Fatal(why)
		}
	default:
		t.Fatal("the keeper ended without dialling its guard's successor")
	}
	// Nothing was started while it waited: no role is admitted again.
	for _, ru := range rk.roles {
		_ = ru.ln.(*net.UnixListener).SetDeadline(time.Now().Add(restartAfter * 3))
		if conn, err := ru.ln.Accept(); err == nil {
			conn.Close()
			t.Fatalf("role %s started again after the guard's loss", ru.r.spec.Name)
		}
	}
}

// A stop that serve's loop took before the guard's loss (stopping) ends the
// keeper without the wait for a successor, as one still unread does:
// Docker does not restart a container it was told to stop.
func TestAStopTakenBeforeTheGuardsLossEndsTheKeeperWithoutTheWait(t *testing.T) {
	withSuccessorTimeout(t, 10*time.Second)
	rk := newRolesKeeper(t, nil)
	rk.s.cfg.Guard = deadGuard(t)
	stop := make(chan os.Signal, 1)
	type end struct {
		code int
		at   time.Time
	}
	ended := make(chan end, 1)
	go func() {
		c := rk.s.awaitGuard(rk.s.serve(stop), stop)
		close(rk.running)
		ended <- end{c, time.Now()}
	}()
	for _, ru := range rk.roles {
		ru.accept(t)
	}
	stop <- unix.SIGTERM
	for deadline := time.Now().Add(10 * time.Second); !rk.s.stopping.Load(); runtime.Gosched() {
		if time.Now().After(deadline) {
			t.Fatal("serve did not take the stop")
		}
	}
	rk.s.guardLost(1)
	lost := time.Now()
	if !rk.s.lostGuard.Load() {
		t.Fatal("the roles had ended before the guard's loss, which then began no end")
	}
	select {
	case e := <-ended:
		if e.code != ExitLost {
			t.Fatalf("the keeper ended %d, want %d", e.code, ExitLost)
		}
		if took := e.at.Sub(lost); took > 5*time.Second {
			t.Fatalf("a stop taken before the guard's loss left the keeper waiting %v for a successor", took)
		}
	case <-time.After(60 * time.Second):
		t.Fatal("the keeper did not end")
	}
}

// lostGuardKeeper is a keeper whose end the guard's loss began, its guard
// at path, its log in log.
func lostGuardKeeper(path string, log *syncBuffer) *server {
	s := &server{cfg: Config{Guard: path}, log: logx.NewWriter(log, "cyfr-locus", false)}
	s.lostGuard.Store(true)
	return s
}

// withSuccessorTimeout bounds the wait for a guard's successor at d for
// the test.
func withSuccessorTimeout(t *testing.T, d time.Duration) {
	t.Helper()
	bound := guardSuccessorTimeout
	guardSuccessorTimeout = d
	t.Cleanup(func() { guardSuccessorTimeout = bound })
}

// A guard that does not come back holds the keeper no longer than the
// bound: past it the keeper ends with the loss's code, as it did before it
// waited. A guard that accepts and closes without its hello is not taken
// for a successor. Only the guard's loss waits.
func TestTheKeeperEndsPastTheBoundWhereNoGuardGreets(t *testing.T) {
	withSuccessorTimeout(t, time.Second)
	for name, guardAt := range map[string]func(t *testing.T) string{
		"its socket left behind": deadGuard,
		"no socket":              func(t *testing.T) string { return filepath.Join(t.TempDir(), "guard.sock") },
		"a guard that does not greet": func(t *testing.T) string {
			path := deadGuard(t)
			successorAt(t, path, false, nil)
			return path
		},
	} {
		t.Run(name, func(t *testing.T) {
			var log syncBuffer
			s := lostGuardKeeper(guardAt(t), &log)
			began := time.Now()
			code := s.awaitGuard(ExitLost, make(chan os.Signal))
			took := time.Since(began)
			if code != ExitLost {
				t.Fatalf("the keeper ended %d, want %d", code, ExitLost)
			}
			if took < guardSuccessorTimeout || took > guardSuccessorTimeout+5*time.Second {
				t.Fatalf("the keeper ended after %v, want the bound, %v", took, guardSuccessorTimeout)
			}
			if !strings.Contains(log.String(), "no guard greeted within 1s; the keeper ends") {
				t.Fatalf("the keeper's log: %s", log.String())
			}
		})
	}
	t.Run("an end the guard's loss did not begin", func(t *testing.T) {
		var log syncBuffer
		s := lostGuardKeeper(deadGuard(t), &log)
		s.lostGuard.Store(false)
		began := time.Now()
		if code := s.awaitGuard(ExitLost, make(chan os.Signal)); code != ExitLost {
			t.Fatalf("the keeper ended %d, want %d", code, ExitLost)
		}
		if took := time.Since(began); took >= guardSuccessorTimeout {
			t.Fatalf("an end the guard's loss did not begin waited %v", took)
		}
	})
}

// A stop asked of the keeper while it waits for its guard's successor ends
// it at once, with the loss's code, and so does one that came during its
// end; a hang-up is no stop.
func TestAStopEndsTheWaitForTheGuardsSuccessorAtOnce(t *testing.T) {
	t.Run("during the wait", func(t *testing.T) {
		var log syncBuffer
		s := lostGuardKeeper(deadGuard(t), &log)
		// Room for both signals: a stop never read fails by name below,
		// not by the package's timeout.
		stop := make(chan os.Signal, 2)
		code := make(chan int, 1)
		go func() { code <- s.awaitGuard(ExitLost, stop) }()
		waiting(t, code, time.Second, "before a guard greeted or a stop came")
		stop <- unix.SIGHUP
		waiting(t, code, time.Second, "on a hang-up")
		stop <- unix.SIGTERM
		select {
		case c := <-code:
			if c != ExitLost {
				t.Fatalf("the keeper ended %d, want %d", c, ExitLost)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("the stop did not end the keeper's wait at once")
		}
		if !strings.Contains(log.String(), "a stop came while the keeper waited for the guard's successor; it ends") {
			t.Fatalf("the keeper's log: %s", log.String())
		}
	})
	t.Run("during the end", func(t *testing.T) {
		var log syncBuffer
		s := lostGuardKeeper(deadGuard(t), &log)
		stop := make(chan os.Signal, 1)
		stop <- unix.SIGTERM
		began := time.Now()
		if code := s.awaitGuard(ExitLost, stop); code != ExitLost {
			t.Fatalf("the keeper ended %d, want %d", code, ExitLost)
		}
		if took := time.Since(began); took > 2*time.Second {
			t.Fatalf("a stop that came during the end let the keeper wait %v", took)
		}
	})
}
