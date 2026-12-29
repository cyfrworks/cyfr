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
	if in, out := c.Carried(); in != 3 || out != 5 {
		t.Fatalf("it carried %d in and %d out", in, out)
	}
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
