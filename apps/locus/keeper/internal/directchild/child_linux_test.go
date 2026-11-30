// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package directchild

import (
	"bytes"
	"errors"
	"io"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/directchild/directchildtest"
)

const bounded = 10 * time.Second

// leaveGroup names, in a child's environment, the process group the test
// binary run as that child joins before it says so and waits to be ended.
const leaveGroup = "DIRECTCHILD_TEST_LEAVE_GROUP"

func TestMain(m *testing.M) {
	if g := os.Getenv(leaveGroup); g != "" {
		pgid, err := strconv.Atoi(g)
		if err != nil || pgid < 2 || syscall.Setpgid(0, pgid) != nil {
			os.Exit(2)
		}
		_, _ = os.Stdout.WriteString("moved\n")
		// Waits to be ended: a sleep, since a select of nothing would end it
		// as a deadlock.
		for {
			time.Sleep(time.Hour)
		}
	}
	os.Exit(m.Run())
}

// signals are the signals the package sent while a test ran, each with
// whether its target's leader was still unreaped as it was sent.
type signals struct {
	mu   sync.Mutex
	sent []sent
}

type sent struct {
	pid      int
	sig      syscall.Signal
	unreaped bool
}

// recording has kill record each signal, and whether the leader it names
// (by its pid, or its group's number) was still this process's to reap,
// before it sends it; the package's own kill again at the test's end.
func recording(t *testing.T) *signals {
	t.Helper()
	r := &signals{}
	real := kill
	kill = func(pid int, sig syscall.Signal) error {
		leader := pid
		if leader < 0 {
			leader = -leader
		}
		if leader < 2 {
			t.Errorf("a signal named pid %d", pid)
			return nil
		}
		// A leader not yet reaped is still waitable; one reaped is no child
		// of this process's (ECHILD), and its number may be another's.
		var info unix.Siginfo
		err := unix.Waitid(unix.P_PID, leader, &info, unix.WEXITED|unix.WNOHANG|unix.WNOWAIT, nil)
		r.mu.Lock()
		r.sent = append(r.sent, sent{pid, sig, err == nil})
		r.mu.Unlock()
		if err != nil {
			return nil
		}
		return real(pid, sig)
	}
	t.Cleanup(func() { kill = real })
	return r
}

func (r *signals) all() []sent {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]sent(nil), r.sent...)
}

// noneAfterTheReap fails the test for any signal sent to a reaped leader.
func (r *signals) noneAfterTheReap(t *testing.T) {
	t.Helper()
	for _, s := range r.all() {
		if !s.unreaped {
			t.Errorf("signal %d was sent to %d once its leader was reaped", s.sig, s.pid)
		}
	}
}

// started starts script under sh with no input and its output to null.
func started(t *testing.T, script string) *Child {
	t.Helper()
	cmd := exec.Command("/bin/sh", "-c", script)
	c, err := Start(cmd)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Kill(); <-c.Done() })
	return c
}

// ready starts script under sh, which writes a line once it is ready, and
// returns once it has: its trap is set before the test signals it.
func ready(t *testing.T, script string) *Child {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	cmd := exec.Command("/bin/sh", "-c", script)
	cmd.Stdout = w
	c, err := Start(cmd)
	w.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Kill(); <-c.Done() })
	line := make(chan error, 1)
	go func() {
		_, err := r.Read(make([]byte, 16))
		line <- err
	}()
	select {
	case err := <-line:
		if err != nil {
			t.Fatalf("the child did not say it was ready: %v", err)
		}
	case <-time.After(bounded):
		t.Fatalf("the child did not say it was ready within %v", bounded)
	}
	return c
}

func reaped(t *testing.T, c *Child) {
	t.Helper()
	select {
	case <-c.Done():
	case <-time.After(bounded):
		t.Fatalf("the child was not reaped within %v", bounded)
	}
}

// A child's group is signalled only while its leader is unreaped: the
// waiter's kill of what is left of the group comes before the reap, and a
// kill, a term or a grace asked after it sends nothing, whether the child
// ended by itself, by a kill raced against its own end, or within a grace a
// term armed.
func TestTheGroupIsSignalledOnlyWhileItsLeaderIsUnreaped(t *testing.T) {
	r := recording(t)
	for i := 0; i < 20; i++ {
		// Ends by itself.
		c := started(t, "exit 0")
		reaped(t, c)
		c.Kill()
		c.Term(time.Millisecond)

		// A kill raced against its own end.
		c = started(t, "exit 0")
		go c.Kill()
		reaped(t, c)

		// Ends by itself within a term's grace: the grace's kill was armed
		// and must find the leader reaped, or itself stopped.
		c = ready(t, "trap 'exit 0' TERM; echo ready; while :; do sleep 0.01; done")
		c.Term(30 * time.Millisecond)
		reaped(t, c)
	}
	// A grace armed above would fire by now.
	// sleep-ok: past every grace above, so a stray kill would be recorded
	time.Sleep(100 * time.Millisecond)
	r.noneAfterTheReap(t)
	if len(r.all()) == 0 {
		t.Fatal("no signal was sent at all: the recorder saw nothing")
	}
}

// What is left of the group when its leader exits is killed: a process
// the leader started in its group does not outlive it.
func TestWhatIsLeftOfTheGroupIsKilledAtItsLeadersExit(t *testing.T) {
	out, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	cmd := exec.Command("/bin/sh", "-c", "sleep 30 & echo $!; exit 0")
	cmd.Stdout = w
	c, err := Start(cmd)
	w.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Kill(); <-c.Done() })
	reaped(t, c)
	// The sleep holds the pipe's write end until it is killed.
	read := make(chan []byte, 1)
	go func() {
		got, _ := io.ReadAll(out)
		read <- got
	}()
	select {
	case got := <-read:
		if len(bytes.TrimSpace(got)) == 0 {
			t.Fatalf("the leader said no pid: %q", got)
		}
	case <-time.After(bounded):
		t.Fatalf("a process of the group outlived its leader by %v", bounded)
	}
}

// A term is followed by the kill once its grace has passed, for a child
// that ignores it; a child that ends within its grace answers its own exit.
func TestATermKillsAtItsGraceAChildThatIgnoresIt(t *testing.T) {
	recording(t)
	c := ready(t, "trap '' TERM; echo ready; while :; do sleep 0.01; done")
	start := time.Now()
	c.Term(200 * time.Millisecond)
	reaped(t, c)
	if took := time.Since(start); took < 200*time.Millisecond {
		t.Errorf("the child that ignored its term ended after %v, before its grace", took)
	}
	if e := c.Exit("a"); e.Signal == nil || *e.Signal != "SIGKILL" {
		t.Errorf("the child ended %+v, not by the grace's kill", e)
	}

	c = ready(t, "trap 'exit 7' TERM; echo ready; while :; do sleep 0.01; done")
	c.Term(10 * time.Second)
	reaped(t, c)
	if e := c.Exit("b"); e.Code == nil || *e.Code != 7 {
		t.Errorf("the child that ended within its grace answered %+v", e)
	}
}

// A kill stops a grace a term armed, and a second term replaces the first:
// neither earlier grace kills afterwards.
func TestAStoppedGraceSendsNothing(t *testing.T) {
	r := recording(t)
	c := ready(t, "trap '' TERM; echo ready; while :; do sleep 0.01; done")
	c.Term(30 * time.Millisecond)
	c.Term(10 * time.Second)
	// sleep-ok: past the first grace, which a second term stopped
	time.Sleep(150 * time.Millisecond)
	select {
	case <-c.Done():
		t.Fatal("a grace a second term replaced killed the child")
	default:
	}
	c.Kill()
	reaped(t, c)
	kills := 0
	for _, s := range r.all() {
		if s.sig == syscall.SIGKILL {
			kills++
		}
	}
	// The kill's own two (the leader, its group) and the waiter's one.
	if kills != 3 {
		t.Errorf("%d kills were sent; want the kill's two and the waiter's one: %+v", kills, r.all())
	}
	r.noneAfterTheReap(t)
}

// A grace whose timer fired as it was stopped, its callback waiting on the
// lock the stop held, finds itself stopped and sends nothing.
func TestAGraceStoppedAsItFiresSendsNothing(t *testing.T) {
	r := recording(t)
	c := ready(t, "trap '' TERM; echo ready; while :; do sleep 0.01; done")
	c.Term(10 * time.Millisecond)
	c.mu.Lock()
	// sleep-ok: the grace's timer fires meanwhile, and its callback waits on the lock held here
	time.Sleep(100 * time.Millisecond)
	// As a kill, a second term or the reap stops it, under the lock.
	c.stopGraceLocked()
	c.mu.Unlock()
	// sleep-ok: the callback runs now, if it would kill
	time.Sleep(100 * time.Millisecond)
	select {
	case <-c.Done():
		t.Fatal("a grace stopped as it fired killed the child")
	default:
	}
	for _, s := range r.all() {
		if s.sig == syscall.SIGKILL {
			t.Fatalf("a kill was sent after the grace was stopped: %+v", r.all())
		}
	}
}

// A leader that moved itself out of its group, where its group's signal
// misses it, is still ended by Kill, which signals it by its own pid.
func TestAKillEndsALeaderThatLeftItsGroup(t *testing.T) {
	out, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	// It joins a group the test makes for it.
	group := directchildtest.Group(t)
	cmd := exec.Command(os.Args[0])
	cmd.Env = []string{leaveGroup + "=" + strconv.Itoa(group)}
	cmd.Stdout = w
	c, err := Start(cmd)
	w.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Kill(); <-c.Done() })
	moved := make(chan error, 1)
	go func() {
		_, err := out.Read(make([]byte, 16))
		moved <- err
	}()
	select {
	case err := <-moved:
		if err != nil {
			t.Fatalf("the child did not say it moved: %v", err)
		}
	case <-time.After(bounded):
		t.Fatalf("the child did not say it moved within %v", bounded)
	}
	if pgid, err := syscall.Getpgid(c.Pid()); err != nil || pgid != group {
		t.Fatalf("the child's group is %d (%v); the helper's is %d", pgid, err, group)
	}
	c.Kill()
	reaped(t, c)
	if e := c.Exit("z"); e.Signal == nil || *e.Signal != "SIGKILL" {
		t.Fatalf("the child that left its group ended %+v", e)
	}
}

// An exit is its code, or the signal that ended it as the keeper names one.
func TestAnExitIsItsCodeOrItsSignal(t *testing.T) {
	c := started(t, "exit 3")
	reaped(t, c)
	if e := c.Exit("x"); e.SpawnID != "x" || e.Code == nil || *e.Code != 3 || e.Signal != nil {
		t.Errorf("an exit 3 is %+v", e)
	}
	c = started(t, "kill -SEGV $$")
	reaped(t, c)
	if e := c.Exit("y"); e.Code != nil || e.Signal == nil || *e.Signal != "SIGSEGV" {
		t.Errorf("an end by SIGSEGV is %+v", e)
	}
}

// A stream that a process outside the child's group holds open, here this
// test's own copy of its write end, is given up once its reads have waited
// PipeBound past the leader's exit, so the child's end is told.
func TestAStreamHeldOpenPastTheLeadersExitIsGivenUp(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	cmd := exec.Command("/bin/sh", "-c", "echo bye; exit 0")
	cmd.Stdout = w
	c, err := Start(cmd)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Kill(); <-c.Done() })
	s := c.Stream(r)
	var got []byte
	buf := make([]byte, 64)
	var end error
	for end == nil {
		var n int
		n, end = s.Read(buf)
		got = append(got, buf[:n]...)
	}
	reaped(t, c)
	if !errors.Is(end, ErrGivenUp) || string(got) != "bye\n" {
		t.Fatalf("the stream read %q and ended %v", got, end)
	}
	c.mu.Lock()
	since := time.Since(c.exitAt)
	c.mu.Unlock()
	if since < PipeBound || since > PipeBound+2*time.Second {
		t.Errorf("the stream was given up %v after the exit; its bound is %v", since, PipeBound)
	}
	if _, err := s.Read(buf); !errors.Is(err, ErrGivenUp) {
		t.Errorf("a stream given up read again: %v", err)
	}
}

// What the child wrote before its exit is read whatever its owner's pace: a
// reader that comes back long past PipeBound still reads all of it, and its
// end.
func TestWhatTheChildWroteIsReadWhateverItsOwnersPace(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	// 60 KiB: within the pipe's buffer, so the child exits before any of it
	// is read.
	cmd := exec.Command("/bin/sh", "-c", "head -c 61440 /dev/zero; exit 0")
	cmd.Stdout = w
	c, err := Start(cmd)
	w.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Kill(); <-c.Done() })
	s := c.Stream(r)
	reaped(t, c)
	// sleep-ok: the owner's slow pace, past the stream's bound
	time.Sleep(PipeBound + 500*time.Millisecond)
	got, err := io.ReadAll(s)
	if err != nil || len(got) != 61440 {
		t.Fatalf("a slow owner read %d bytes and %v", len(got), err)
	}
}

// A child's standard streams are files or none: a stream exec would copy
// through a pipe of its own, which a reap would wait on, is refused.
func TestAChildsStreamsAreFilesOrNone(t *testing.T) {
	cmd := exec.Command("/bin/true")
	cmd.Stdout = &bytes.Buffer{}
	if _, err := Start(cmd); err == nil {
		t.Fatal("a child whose output is a buffer was started")
	}
}

// A signal reaches the leader alone, by its pid, while it runs, and Live
// lists that pid; from the moment the waiter has heard the leader's exit,
// which is before its reap and under the same lock, Signal sends nothing
// and Live lists 0, so neither ever names a pid the reap gave back.
func TestASignalAndALiveReadReachTheLeaderOnlyWhileItRuns(t *testing.T) {
	r := recording(t)
	c := started(t, "exec sleep 600")
	if got := c.Live(); got != c.Pid() {
		t.Fatalf("a running child lists pid %d, not its leader's %d", got, c.Pid())
	}
	for _, sig := range []syscall.Signal{syscall.SIGSTOP, syscall.SIGCONT} {
		if !c.Signal(sig) {
			t.Fatalf("signal %d was not sent to a running child", sig)
		}
	}
	if got, want := r.all(), []sent{{c.Pid(), syscall.SIGSTOP, true}, {c.Pid(), syscall.SIGCONT, true}}; !slices.Equal(got, want) {
		t.Fatalf("the signals sent: %v, want %v", got, want)
	}
	c.Kill()
	reaped(t, c)
	sentBefore := len(r.all())
	if c.Signal(syscall.SIGSTOP) {
		t.Fatal("a signal was sent once the child was reaped")
	}
	if got := c.Live(); got != 0 {
		t.Fatalf("a reaped child lists pid %d", got)
	}
	if got := r.all()[sentBefore:]; len(got) != 0 {
		t.Fatalf("signals sent after the reap: %v", got)
	}
	r.noneAfterTheReap(t)
}
