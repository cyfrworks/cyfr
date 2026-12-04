// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"net"
	"os"
	"path/filepath"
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
// exit then waits for the guard's successor: it ends only once a guard
// greets on the control socket, and with the loss's code. Served as run
// serves.
func TestTheKeeperEndsOnceItsLostGuardsSuccessorGreets(t *testing.T) {
	rk := newRolesKeeper(t, nil)
	rk.s.cfg.Guard = deadGuard(t)
	stop := make(chan os.Signal, 1)
	served := make(chan struct{})
	code := make(chan int, 1)
	go func() {
		c := rk.s.serve(stop)
		close(rk.running)
		close(served)
		code <- rk.s.awaitGuard(c, stop)
	}()
	for _, ru := range rk.roles {
		ru.accept(t)
	}
	rk.s.guardLost(1)
	select {
	case <-served:
	case <-time.After(60 * time.Second):
		t.Fatal("the keeper's end did not finish")
	}
	// Every role's process is gone before the wait, not after it.
	for _, ru := range rk.roles {
		if procs, err := ru.r.leaf.Procs(); err != nil || len(procs) != 0 {
			t.Errorf("role %s's leaf as the keeper waits: %v, %v", ru.r.spec.Name, procs, err)
		}
	}
	waiting(t, code, time.Second, "before its guard's successor greeted")
	greeted := make(chan struct{}, 8)
	successorAt(t, rk.s.cfg.Guard, true, func() { greeted <- struct{}{} })
	select {
	case c := <-code:
		if c != ExitLost {
			t.Fatalf("the keeper ended %d, want %d", c, ExitLost)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the keeper did not end once its guard's successor greeted")
	}
	select {
	case <-greeted:
	default:
		t.Fatal("the keeper ended without its guard's successor greeting it")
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
		stop := make(chan os.Signal, 1)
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
