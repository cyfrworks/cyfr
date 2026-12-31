// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"bytes"
	"context"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/relay"
)

// relayedSpawn is a control spawn whose relay is the keeper's own: its handle, and the
// spawned command's ends of its control channel and its relay.
func relayedSpawn(t *testing.T) (sp *Spawn, control, answers *net.UnixConn) {
	t.Helper()
	c, p, _ := newPeer(t)
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Control: true})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	p.reply(t, protocol.NewSpawned(req.ID, strings.Repeat("cd", 16), 20001, 41))
	pair := func() (ours, theirs *net.UnixConn) {
		fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC|unix.SOCK_NONBLOCK, 0)
		if err != nil {
			t.Fatal(err)
		}
		ends := [2]*net.UnixConn{}
		for i, fd := range fds {
			f := os.NewFile(uintptr(fd), "socket")
			conn, err := net.FileConn(f)
			_ = f.Close()
			if err != nil {
				t.Fatal(err)
			}
			ends[i] = conn.(*net.UnixConn)
			t.Cleanup(func() { _ = conn.Close() })
		}
		return ends[0], ends[1]
	}
	controlEnd, control := pair()
	answersEnd, answers := pair()
	stdin, stdout, stderr := io.Pipe, io.Pipe, io.Pipe
	_, in := stdin()
	out, outEnd := stdout()
	log, logEnd := stderr()
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		_ = relay.Run(relay.Spec{Path: req.Attach.Path, Token: req.Attach.Token, Control: true, Relay: true}, in, out, log,
			controlEnd, answersEnd, 5*time.Second)
	}()
	t.Cleanup(func() { _, _ = outEnd.Close(), logEnd.Close(); _, _ = control.Close(), answers.Close(); <-ended })
	// The keeper's word and the relay's come each by its own way, whichever is first.
	first, second := next(t, sp).Kind, next(t, sp).Kind
	if min(first, second) != EventSpawned || max(first, second) != EventAttached {
		t.Fatalf("heard %v and %v", first, second)
	}
	return sp, control, answers
}

// An order goes between two pieces of an answer: a runner that takes nothing of a
// long one, or takes it slowly, hears an order at once, and is not cut for taking its
// time, however far past WriteBound that is; and all of the answer comes, in order.
func TestAnOrderGoesBetweenTwoPiecesOfALongAnswer(t *testing.T) {
	sp, control, answers := relayedSpawn(t)
	answer := make([]byte, 1<<20)
	for i := range answer {
		answer[i] = byte(i >> 12)
	}
	written := make(chan error, 1)
	go func() { written <- sp.Write(context.Background(), frame.StreamRelay, answer) }()
	order := func(why, line string) {
		t.Helper()
		began := time.Now()
		if err := sp.Write(context.Background(), frame.StreamControl, []byte(line)); err != nil {
			t.Fatalf("%s: the order failed: %v", why, err)
		}
		got := make([]byte, len(line))
		_ = control.SetReadDeadline(time.Now().Add(2 * time.Second))
		if _, err := io.ReadFull(control, got); err != nil || string(got) != line {
			t.Fatalf("%s: the runner heard %q %v", why, got, err)
		}
		if took := time.Since(began); took > time.Second {
			t.Fatalf("%s: the order took %v", why, took)
		}
	}
	time.Sleep(300 * time.Millisecond) // sleep-ok: the answer fills what the kernel holds
	order("a runner that takes nothing", "cancel one\n")
	select {
	case err := <-written:
		t.Fatalf("an answer nobody took was written: %v", err)
	case <-time.After(WriteBound + time.Second):
	}
	order("a runner that took nothing for longer than a write may last", "cancel two\n")
	got := make([]byte, len(answer))
	const part = 128 << 10
	for at := 0; at < len(got); at += part {
		if _, err := io.ReadFull(answers, got[at:at+part]); err != nil {
			t.Fatal(err)
		}
		if at < 4*part {
			order("a runner that takes slowly", "cancel more\n")
			time.Sleep(700 * time.Millisecond) // sleep-ok: the runner's own slowness
		}
	}
	if err := <-written; err != nil || !bytes.Equal(got, answer) || sp.Cut() {
		t.Fatalf("the answer was written %v, the same %v, cut %v", err, bytes.Equal(got, answer), sp.Cut())
	}
}

// The writer of a piece hears that the runner took it though the owner still owes its word
// for a line that came before: an owner may take a line only once it has written.
func TestThatAPieceWasTakenIsHeardWhileTheOwnerOwesItsWord(t *testing.T) {
	sp, control, answers := relayedSpawn(t)
	if _, err := control.Write([]byte("a line\n")); err != nil {
		t.Fatal(err)
	}
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "a line\n" {
		t.Fatalf("heard %+v", e)
	}
	go func() { _, _ = io.Copy(io.Discard, answers) }()
	ctx, ends := context.WithTimeout(context.Background(), 2*time.Second)
	defer ends()
	if err := sp.Write(ctx, frame.StreamRelay, []byte("a piece")); err != nil {
		t.Fatalf("a piece the runner took was answered %v", err)
	}
	if _, err := control.Write([]byte("its next\n")); err != nil {
		t.Fatal(err)
	}
	if e, silent := quiet(sp, 300*time.Millisecond); !silent {
		t.Fatalf("before the owner's word it heard %+v", e)
	}
	sp.Taken()
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "its next\n" {
		t.Fatalf("heard %+v", e)
	}
	sp.Taken()
}
