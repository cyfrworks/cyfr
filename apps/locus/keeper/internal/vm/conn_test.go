// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package vm

import (
	"bytes"
	"errors"
	"io"
	"net"
	"testing"
	"time"
)

// pipe is the host's end of a connection and the guest's.
func pipe(t *testing.T) (host, guest net.Conn) {
	t.Helper()
	host, guest = net.Pipe()
	t.Cleanup(func() { _ = host.Close(); _ = guest.Close() })
	return host, guest
}

// What a connection carries goes on over the next one from the byte it was at,
// each side's bytes counted from that one's making; a deadline of the next's own
// making is not the connection's.
func TestAConnectionGoesOnOverTheNext(t *testing.T) {
	host, guest := pipe(t)
	c := NewConn(host)
	read := make(chan []byte, 1)
	go func() {
		b := make([]byte, 6)
		_, _ = io.ReadFull(c, b)
		read <- b
	}()
	if _, err := guest.Write([]byte("abc")); err != nil {
		t.Fatal(err)
	}
	go func() { _, _ = c.Write([]byte("hello")) }()
	if b := make([]byte, 5); func() bool { _, err := io.ReadFull(guest, b); return err != nil || string(b) != "hello" }() {
		t.Fatalf("the guest read %q", b)
	}
	if err := c.Hold(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	// Its reader counts what it read after the guest's write of it ended.
	carried(t, c, 3, 5)
	c.Stand()
	_ = guest.Close()
	next, nextGuest := pipe(t)
	_ = next.SetDeadline(time.Now().Add(50 * time.Millisecond))
	if !c.Again(next) {
		t.Fatal("it does not take the next")
	}
	if in, out := c.Carried(); in != 0 || out != 0 {
		t.Fatalf("over the next it carried %d in and %d out already", in, out)
	}
	c.GoOn()
	time.Sleep(100 * time.Millisecond) // sleep-ok: past the next's own deadline
	go func() { _, _ = nextGuest.Write([]byte("def")) }()
	select {
	case got := <-read:
		if string(got) != "abcdef" {
			t.Fatalf("it read %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("it reads nothing of the next")
	}
	_ = nextGuest.Close()
	if _, err := c.Read(make([]byte, 1)); err == nil {
		t.Fatal("going on, the next one's end is not its own")
	}
}

// carried waits until c says it read in bytes and wrote out.
func carried(t *testing.T, c *Conn, in, out uint64) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(time.Millisecond) {
		i, o := c.Carried()
		if i == in && o == out {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("it carried %d in and %d out, want %d and %d", i, o, in, out)
		}
	}
}

// A held connection is written nothing: a write waits as its owner says, and one
// that is only offered is refused, the connection standing.
func TestAHeldConnectionIsWrittenNothing(t *testing.T) {
	host, guest := pipe(t)
	c := NewConn(host)
	asked, goes := make(chan struct{}, 4), make(chan bool)
	c.Waits = func() bool { asked <- struct{}{}; return <-goes }
	heard := make(chan []byte, 4)
	go func() {
		for {
			b := make([]byte, 16)
			n, err := guest.Read(b)
			if err != nil {
				return
			}
			heard <- b[:n]
		}
	}()
	if err := c.Hold(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if err := c.Offer([]byte("offered")); !errors.Is(err, ErrHeld) {
		t.Fatalf("held, it was offered to: %v", err)
	}
	if len(asked) != 0 {
		t.Fatal("what is only offered is work")
	}
	done := make(chan error, 1)
	write := func(s string) { _, err := c.Write([]byte(s)); done <- err }
	go write("refused")
	<-asked
	goes <- false
	if err := <-done; !errors.Is(err, ErrHeld) {
		t.Fatalf("not to be let go, the write answered %v", err)
	}
	go write("work")
	<-asked
	c.GoOn()
	goes <- true
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if err := c.Offer([]byte("more")); err != nil {
		t.Fatal(err)
	}
	if got := append(<-heard, <-heard...); !bytes.Equal(got, []byte("workmore")) {
		t.Fatalf("the guest heard %q", got)
	}
}

// A guest that takes nothing holds a hold up no longer than its bound; and a
// connection closed while it stands ends its reader and takes no other.
func TestAHoldAndAStandEnd(t *testing.T) {
	host, _ := pipe(t)
	c := NewConn(host)
	go func() { _, _ = c.Write([]byte("untaken")) }()
	for began := time.Now(); ; time.Sleep(time.Millisecond) {
		c.mu.Lock()
		writing := c.writing
		c.mu.Unlock()
		if writing {
			break
		}
		if time.Since(began) > 5*time.Second {
			t.Fatal("no write is under way")
		}
	}
	if err := c.Hold(time.Now().Add(50 * time.Millisecond)); err == nil {
		t.Fatal("held, with a write under way")
	}
	host2, guest2 := pipe(t)
	c = NewConn(host2)
	c.Stand()
	ended := make(chan error, 1)
	go func() { _, err := c.Read(make([]byte, 1)); ended <- err }()
	_ = guest2.Close()
	select {
	case err := <-ended:
		t.Fatalf("standing, its reader ended: %v", err)
	case <-time.After(50 * time.Millisecond): // nothing tells that it does not end
	}
	_ = c.Close()
	select {
	case err := <-ended:
		if err == nil {
			t.Fatal("closed, it read something")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("closed, its reader goes on")
	}
	next, _ := pipe(t)
	if c.Again(next) || !c.Closed() {
		t.Fatal("closed, it takes another")
	}
}

// A line that waits for a machine at rest holds up no other: what wakes the
// machine sends its own lines first, over the same connection, before the one
// that waits is told that it may go.
func TestALineThatWaitsForAMachineHoldsUpNoOther(t *testing.T) {
	host, guest := pipe(t)
	c := &Control{conn: NewConn(host)}
	c.conn.Within = 5 * time.Second
	waits, awake := make(chan struct{}), make(chan struct{})
	c.conn.Waits = func() bool { close(waits); <-awake; return true }
	if err := c.conn.Hold(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	signal := make(chan error, 1)
	go func() { signal <- c.Send("signal") }()
	<-waits
	heard := make(chan string, 2)
	go func() {
		b := make([]byte, 64)
		for {
			n, err := guest.Read(b)
			if err != nil {
				return
			}
			heard <- string(b[:n])
		}
	}()
	c.conn.GoOn()
	release := make(chan error, 1)
	go func() { release <- c.Send("release") }()
	select {
	case err := <-release:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("what wakes the machine waits for the line that waits for the machine")
	}
	close(awake)
	if err := <-signal; err != nil {
		t.Fatal(err)
	}
	if first, then := <-heard, <-heard; first != "\"release\"\n" || then != "\"signal\"\n" {
		t.Fatalf("the guest heard %q, then %q", first, then)
	}
}
