// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"testing"
	"time"
)

// markSpace has the looks see the tests' own processes alone, and soon.
func markSpace() {
	_ = os.Setenv("CYFR_TEST_SPACE", fmt.Sprint(os.Getpid()))
	Marked = fmt.Sprintf("CYFR_TEST_SPACE=%d", os.Getpid())
	lookEvery = 20 * time.Millisecond
}

// runs starts a process of the space's.
func runs(t *testing.T) *exec.Cmd {
	t.Helper()
	cmd := exec.Command("/bin/sleep", "60")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	return cmd
}

// Command counts the commands the driver was handed.
func (d *streaming) Command(string, map[string]json.RawMessage) error {
	d.handed.Add(1)
	return nil
}

// command writes one command and waits until the driver has it.
func (s *streamed) command(line string) {
	s.t.Helper()
	before := s.d.handed.Load()
	if _, err := io.WriteString(s.in, line+"\n"); err != nil {
		s.t.Fatal(err)
	}
	for end := time.Now().Add(10 * time.Second); s.d.handed.Load() == before; {
		if time.Now().After(end) {
			s.t.Fatalf("the driver was not handed %s", line)
		}
		time.Sleep(time.Millisecond) // sleep-ok: a bounded condition's poll
	}
}

// looks waits until the driver's loop has looked `n` times more.
func (s *streamed) looks(n int) {
	s.t.Helper()
	var last <-chan time.Time
	for n > 0 {
		look := make(chan (<-chan time.Time), 1)
		s.run(func() error { look <- s.c.rest.look; return nil })
		if next := <-look; next != last {
			last = next
			n--
		}
	}
}

// What the program runs before it begins anything for its first work is its
// own, a server that starts late among it; what it starts after that and
// leaves running once it waits ends it.
func TestAWaitingProgramThatLeftSomethingRunningEnds(t *testing.T) {
	runs(t)
	s := serveStreaming(t)
	s.command(`{"t":"work","id":"w1","work":"t1"}`)
	runs(t)
	s.looks(3)
	s.run(func() error { return s.c.Emit(own("call_1")) })
	s.expect("own")
	s.command(`{"t":"rest"}`)
	s.looks(4)
	s.command(`{"t":"work","id":"w2","work":"t2"}`)
	left := runs(t)
	s.run(func() error { return s.c.Emit(own("call_2")) })
	s.expect("own")
	s.command(`{"t":"rest"}`)
	if e := s.expect("ending"); e["why"] != "restless" {
		t.Fatalf("process %d was left running: %v", left.Process.Pid, e)
	}
}

// A process that comes and goes while the program waits is nobody's work.
func TestAWaitingProgramsPassingProcessIsNothing(t *testing.T) {
	lookEvery = time.Hour
	t.Cleanup(func() { lookEvery = 20 * time.Millisecond })
	s := serveStreaming(t)
	s.command(`{"t":"work","id":"w1","work":"t1"}`)
	s.run(func() error { return s.c.Emit(own("call_1")) })
	s.expect("own")
	passing := runs(t)
	s.command(`{"t":"rest"}`)
	s.run(func() error { return nil })
	_ = passing.Process.Kill()
	_ = passing.Wait()
	s.command(`{"t":"work","id":"w2","work":"t2"}`)
	s.run(func() error { return s.c.Emit(own("call_2")) })
	s.expect("own")
}

// Nothing a waiting program does reaches the wire but the driver's end.
func TestAWaitingProgramsEventsAreNeverWritten(t *testing.T) {
	for name, does := range map[string]func(*Conn) error{
		"its text": func(c *Conn) error { return c.Stream(text("m"), "by itself") },
		"its words": func(c *Conn) error {
			return c.EmitText(NewEvent("said").Set("gen", 1).Set("message", "m"), "text", "by itself")
		},
		"its tool": func(c *Conn) error { return c.Emit(own("call_1")) },
		"its work": func(c *Conn) error { return c.Stirs("works") },
	} {
		s := serveStreaming(t)
		s.command(`{"t":"work","id":"w1","work":"t1"}`)
		s.run(func() error { return s.c.Stirs("nothing, since it does not wait") })
		s.command(`{"t":"rest"}`)
		s.run(func() error { return does(s.c) })
		if e := s.expect("ending"); e["why"] != "restless" {
			t.Fatalf("%s: %v", name, e)
		}
	}
}

// A rest of a program given no work breaks the wire.
func TestARestFollowsAWork(t *testing.T) {
	s := serveStreaming(t)
	if _, err := io.WriteString(s.in, `{"t":"rest"}`+"\n"); err != nil {
		t.Fatal(err)
	}
	if e := s.expect("ending"); e["why"] != "broken" {
		t.Fatalf("a rest before any work: %v", e)
	}
}
