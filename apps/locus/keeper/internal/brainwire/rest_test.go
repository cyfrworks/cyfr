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
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// markSpace has the looks see the tests' own processes alone, and soon.
func markSpace() {
	_ = os.Setenv("CYFR_TEST_SPACE", fmt.Sprint(os.Getpid()))
	Marked = fmt.Sprintf("CYFR_TEST_SPACE=%d", os.Getpid())
	lookEvery = 20 * time.Millisecond
}

// leaves runs a command that lets go of another and ends, and answers that
// one's id.
func leaves(t *testing.T) int {
	t.Helper()
	out, err := exec.Command("/bin/sh", "-c", "sleep 60 >/dev/null 2>&1 & echo $!").Output()
	if err != nil {
		t.Fatal(err)
	}
	id, err := strconv.Atoi(strings.TrimSpace(string(out)))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Kill(id, syscall.SIGKILL) })
	return id
}

// Command counts the commands the driver was handed.
func (d *streaming) Command(string, map[string]json.RawMessage) error {
	d.handed.Add(1)
	return nil
}

// The stand-in's program begins something with a line of `turn…`, says a
// line of `says…` in it, and ends its turn with one of `ends…`, which names
// the posts it answered.
func (d *streaming) Process() *Process { return d.program }

func (d *streaming) Begins(line []byte) bool { return strings.HasPrefix(string(line), "turn") }

func (d *streaming) Line(line []byte) error {
	what, words, _ := strings.Cut(string(line), " ")
	switch what {
	case "turn":
		d.busy = true
	case "counts":
		return d.c.Emit(NewEvent("usage").Set("result", "r").Set("accounting", "unavailable"))
	case "ends":
		d.busy = false
		return d.c.Emit(NewEvent("idle").Set("answered", strings.Fields(words)).Set("stop", "end_turn"))
	}
	return d.c.EmitText(NewEvent("said").Set("message", "m"), "text", string(line))
}

func (d *streaming) Quiet() bool { return !d.busy }

func (d *streaming) Over() error {
	return d.c.Emit(NewEvent("idle").Set("answered", []string{}).Set("stop", "end_turn"))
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

// serveProgram is a wire whose program runs, started with nothing of its
// own said, and says the lines written to what it answers.
func serveProgram(t *testing.T) (*streamed, chan<- []byte) {
	t.Helper()
	s := serveStreaming(t)
	p := &Process{Lines: make(chan []byte), Done: make(chan struct{})}
	s.command(`{"t":"start","gen":3,"config":{"access":"default"}}`)
	s.run(func() error {
		s.d.program = p
		return s.c.Emit(NewEvent("started").Set("session", "s").Set("fresh", true).Set("held", []string{}))
	})
	s.expect("started")
	return s, p.Lines
}

func (s *streamed) says(program chan<- []byte, line string) {
	s.t.Helper()
	select {
	case program <- []byte(line):
	case <-time.After(10 * time.Second):
		s.t.Fatalf("the driver does not read %q", line)
	}
}

func (s *streamed) on() []any { return s.expect("background")["on"].([]any) }

// answered is a work given and answered.
func (s *streamed) answered(program chan<- []byte, work string) {
	s.t.Helper()
	s.command(`{"t":"work","id":"w` + work + `","work":"` + work + `"}`)
	s.command(`{"t":"post","id":"p` + work + `","work":"` + work + `","content":[{"type":"text","text":"hi"}]}`)
	s.says(program, "turn")
	if e := s.expect("said"); e["work"] != work || e["gen"] != 3.0 {
		s.t.Fatalf("what it says is of the work it has: %v", e)
	}
	s.says(program, "ends p"+work)
}

// What the program begins by itself once it answered is held whole and told
// once; the next work takes it, as if it had just come, and what follows it
// is read after it.
func TestWhatAProgramBeginsByItselfWaitsForAWork(t *testing.T) {
	s, program := serveProgram(t)
	s.answered(program, "t1")
	s.expect("idle")
	s.says(program, "counts")
	if _, named := s.expect("usage")["work"]; named {
		t.Fatal("a count that comes between two works is of neither")
	}
	s.says(program, "turn by itself")
	s.expect("woke")
	s.run(func() error { return s.c.Begun(func() error { return s.c.Emit(own("call_1")) }) })
	select {
	case program <- []byte("read too soon"):
		t.Fatal("a line is read while one before it is held")
	case <-time.After(50 * time.Millisecond): // sleep-ok: a bounded look for a read that must not come
	}
	s.command(`{"t":"work","id":"w2","work":"t2"}`)
	if e := s.expect("said"); e["text"] != "turn by itself" || e["work"] != "t2" {
		t.Fatalf("the next work takes what was held: %v", e)
	}
	if e := s.expect("own"); e["work"] != "t2" {
		t.Fatalf("each thing held is done once, in its order: %v", e)
	}
	s.says(program, "says more")
	s.expect("said")
	s.says(program, "ends ")
	if e := s.expect("idle"); e["work"] != "t2" || len(e["answered"].([]any)) != 0 {
		t.Fatalf("a turn of its own answered no post: %v", e)
	}
	s.says(program, "turn again")
	s.expect("woke")
}

// A person's message that comes as the program had just begun by itself is
// answered in the same work: only the idle that names it ends that.
func TestAPostGivenWithWhatWasHeldIsTheSameWorks(t *testing.T) {
	s, program := serveProgram(t)
	s.answered(program, "t1")
	s.expect("idle")
	s.says(program, "turn by itself")
	s.expect("woke")
	s.command(`{"t":"work","id":"w2","work":"t2"}`)
	s.expect("said")
	s.command(`{"t":"post","id":"p2","work":"t2","content":[{"type":"text","text":"hi"}]}`)
	s.says(program, "ends ")
	s.expect("idle")
	s.says(program, "turn for the post")
	if e := s.expect("said"); e["work"] != "t2" {
		t.Fatalf("the work goes on until its post is answered: %v", e)
	}
	s.says(program, "ends p2")
	s.expect("idle")
	s.says(program, "turn by itself")
	s.expect("woke")
}

// What runs on is told before the idle and as it changes: what the program
// names, a process it names among that, and each command it let go of. What
// had been let go of before its first work is its own, and so is every child
// it has, however late it starts.
func TestWhatAProgramLeftRunningIsTold(t *testing.T) {
	own := leaves(t)
	s, program := serveProgram(t)
	s.answered(program, "t1")
	s.expect("idle")
	child := exec.Command("/bin/sleep", "60")
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = child.Process.Kill(); _ = child.Wait() })

	s.command(`{"t":"work","id":"w2","work":"t2"}`)
	left := leaves(t)
	s.run(func() error {
		_ = s.c.Behind("server", Left{Words: "serve", PID: child.Process.Pid})
		return s.c.Behind("tasks", Left{Words: "watch the build\nevery minute"})
	})
	s.says(program, "ends ")
	if on := fmt.Sprint(s.on()); on != "[serve sleep 60 watch the build]" {
		t.Fatalf("what runs on, and nothing of its own (%d): %s", own, on)
	}
	s.expect("idle")
	_ = child.Process.Kill()
	_ = child.Wait()
	if on := fmt.Sprint(s.on()); on != "[sleep 60 watch the build]" {
		t.Fatalf("a process it named ended: %s", on)
	}
	s.run(func() error {
		if keys := len(s.c.rest.left); keys != 1 {
			t.Errorf("what ended leaves nothing of itself: %d", keys)
		}
		return nil
	})
	_ = syscall.Kill(left, syscall.SIGKILL)
	if on := fmt.Sprint(s.on()); on != "[watch the build]" {
		t.Fatalf("a command it let go of ended: %s", on)
	}
	s.run(func() error { return s.c.Behind("tasks") })
	if on := s.on(); len(on) != 0 {
		t.Fatalf("nothing runs any more: %v", on)
	}
}

// A number the system gives to another process is not the one it was.
func TestAProcessIsItsNumberAndItsStart(t *testing.T) {
	_, p, ok := statOf(os.Getpid())
	if !ok || !p.runs() {
		t.Fatalf("this process runs: %v", p)
	}
	p.started += "0"
	if p.runs() {
		t.Fatal("another process of its number is another")
	}
}

// A work nobody posted in, whose program tells no end of it, is over once
// nothing of it was under way for a while.
func TestAWorkOfTheProgramsOwnIsOverOnceItIsQuiet(t *testing.T) {
	QuietWait = 50 * time.Millisecond
	t.Cleanup(func() { QuietWait = 30 * time.Second })
	s, program := serveProgram(t)
	s.answered(program, "t1")
	s.expect("idle")
	s.says(program, "turn by itself")
	s.expect("woke")
	s.command(`{"t":"work","id":"w2","work":"t2"}`)
	s.expect("said")
	select {
	case e := <-s.lines:
		t.Fatalf("nothing ends a work while its turn is under way: %v", e)
	case <-time.After(4 * QuietWait): // sleep-ok: a bounded look for an end that must not come
	}
	s.run(func() error { s.d.busy = false; return nil })
	if e := s.expect("idle"); e["work"] != "t2" {
		t.Fatalf("the quiet work is over: %v", e)
	}
}
