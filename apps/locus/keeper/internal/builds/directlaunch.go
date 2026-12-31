// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package builds

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/directchild"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// DirectLauncher is the test build's keeper of builds, for a machine
// without the keeper: it isolates and bounds nothing. Each build is a plain
// child of this process, as this process's own user, in a process group of
// its own, with a home of its own under its root (0700, its TMPDIR inside
// it), removed at its release. It sees HOME, TMPDIR, USER, LOGNAME and PATH,
// as the keeper gives them, and its spawn's environment, and nothing else of
// this process's. Its standard input is a pipe its writes feed and EndStdin
// closes, and its standard output and error are read a read at a time, each
// owed its owner's word before the next. It places every build at once, with
// no memory bound, and it knows the homes by a Locus folder, as the keeper does.
//
// It is compiled only with the directlaunch build tag: the shipped binary
// has none of it.
type DirectLauncher struct {
	root  string
	homes locushomes.Folder
	// start starts one build: startDirect, but in a test that holds a start
	// at its registration.
	start func(id, root string, argv []string, env map[string]string, forget func(*directSpawn)) (*directSpawn, error)

	mu    sync.Mutex
	seq   int
	live  map[*directSpawn]bool
	ended bool
	// starting counts the starts in flight: each is added under mu while the
	// launcher has not ended, and done when its Spawn answers.
	starting sync.WaitGroup
}

// NewDirectLauncher runs builds, their own homes under root, for the homes that
// have their files in homes.
func NewDirectLauncher(root string, homes locushomes.Folder) *DirectLauncher {
	return &DirectLauncher{root: root, homes: homes, start: startDirect, live: map[*directSpawn]bool{}}
}

// Close ends every build still running, killed now even when a release's
// grace was running, as the role ends, and returns once each has been
// reaped, what was left of its group killed by its waiter, and its home
// removed, and once every start in flight has answered, its build refused
// and reaped and its home removed as well: nothing of a build's group
// writes under the role's TMPDIR after it, for the role exits on its
// return. It waits for no build's owner: the home goes here, as its waiter
// removes it at the release. The wait has no timer of its own, and needs
// none: the kill goes to the build's own pid too, which no change of group
// escapes. A build stuck in the kernel, which no kill ends, is the one case
// left.
func (d *DirectLauncher) Close() {
	d.mu.Lock()
	d.ended = true
	live := make([]*directSpawn, 0, len(d.live))
	for s := range d.live {
		live = append(live, s)
	}
	d.mu.Unlock()
	for _, s := range live {
		s.child.Kill()
	}
	for _, s := range live {
		<-s.child.Done()
		os.RemoveAll(s.home)
	}
	d.starting.Wait()
}

// Place places every build at once, with no memory bound.
func (d *DirectLauncher) Place(ctx context.Context, _ protocol.Request) (Placed, error) {
	if err := ctx.Err(); err != nil {
		return Placed{}, err
	}
	return Placed{}, nil
}

// Drop has nothing to free: no place is held.
func (d *DirectLauncher) Drop(string) {}

// Ask answers what a home is known by and certifies the role's key, and nothing
// else: the direct launcher
// keeps no counters, so the pool route's report is refused unavailable, as a
// keeper that does not answer.
func (d *DirectLauncher) Ask(ctx context.Context, req protocol.Request) (any, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if req.Type != protocol.TypeHomeKey && req.Type != protocol.TypeCertify {
		return nil, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
	}
	id, err := d.homes.Identity()
	if err != nil {
		return nil, err
	}
	reply, err := protocol.HomesReply(d.homes, id, "builds", &req)
	if refused, isRefusal := reply.(protocol.ErrorReply); isRefusal {
		return nil, &keeperclient.Refusal{Code: refused.Code}
	}
	return reply, err
}

// Spawn starts req's build and answers its handle; one whose launcher has
// closed is refused: before it starts, or while it started, when its build
// is ended and reaped and its home removed before the refusal, which Close
// waits for.
func (d *DirectLauncher) Spawn(req protocol.Request) (Spawn, error) {
	if len(req.Argv) == 0 {
		return nil, errors.New("builds: a spawn names no program")
	}
	d.mu.Lock()
	if d.ended {
		d.mu.Unlock()
		return nil, errors.New("builds: the direct launcher has ended")
	}
	d.starting.Add(1)
	defer d.starting.Done()
	d.seq++
	id := "direct-" + strconv.Itoa(d.seq)
	d.mu.Unlock()
	s, err := d.start(id, d.root, req.Argv, req.Env, d.forget)
	if err != nil {
		return nil, err
	}
	d.mu.Lock()
	if d.ended {
		d.mu.Unlock()
		s.child.Kill()
		<-s.child.Done()
		os.RemoveAll(s.home)
		return nil, errors.New("builds: the direct launcher has ended")
	}
	d.live[s] = true
	d.mu.Unlock()
	return s, nil
}

func (d *DirectLauncher) forget(s *directSpawn) {
	d.mu.Lock()
	delete(d.live, s)
	d.mu.Unlock()
}

// directSpawn is one build the direct launcher started. Its events come in
// the keeper client's order: spawned, attached, the streams' data, the
// exit, the release last.
type directSpawn struct {
	id     string
	child  *directchild.Child
	home   string
	stdin  *os.File
	forget func(*directSpawn)

	mu       sync.Mutex
	cond     *sync.Cond
	events   []keeperclient.Event
	done     bool
	owed     int
	ended    bool // EndStdin closed stdin
	exited   bool
	released bool
}

func startDirect(id, root string, argv []string, env map[string]string, forget func(*directSpawn)) (*directSpawn, error) {
	home, err := os.MkdirTemp(root, "locus-build-")
	if err != nil {
		return nil, err
	}
	if err := os.Mkdir(filepath.Join(home, "tmp"), 0o700); err != nil {
		os.RemoveAll(home)
		return nil, err
	}
	stdinChild, stdin, err := os.Pipe()
	if err != nil {
		os.RemoveAll(home)
		return nil, err
	}
	stdout, stdoutChild, err := os.Pipe()
	if err != nil {
		closeAll(stdinChild, stdin)
		os.RemoveAll(home)
		return nil, err
	}
	stderr, stderrChild, err := os.Pipe()
	if err != nil {
		closeAll(stdinChild, stdin, stdout, stdoutChild)
		os.RemoveAll(home)
		return nil, err
	}
	user := os.Getenv("USER")
	if user == "" {
		user = "build"
	}
	path := os.Getenv("PATH")
	if path == "" {
		path = "/usr/local/bin:/usr/bin:/bin"
	}
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Env = []string{"HOME=" + home, "TMPDIR=" + filepath.Join(home, "tmp"), "USER=" + user, "LOGNAME=" + user, "PATH=" + path}
	for k, v := range env {
		cmd.Env = append(cmd.Env, k+"="+v)
	}
	cmd.Dir = home
	cmd.Stdin, cmd.Stdout, cmd.Stderr = stdinChild, stdoutChild, stderrChild
	child, err := directchild.Start(cmd)
	closeAll(stdinChild, stdoutChild, stderrChild)
	if err != nil {
		closeAll(stdin, stdout, stderr)
		os.RemoveAll(home)
		return nil, err
	}
	s := &directSpawn{id: id, child: child, home: home, stdin: stdin, forget: forget}
	s.cond = sync.NewCond(&s.mu)
	s.push(keeperclient.Event{Kind: keeperclient.EventSpawned, SpawnID: id, PID: child.Pid()})
	s.push(keeperclient.Event{Kind: keeperclient.EventAttached, SpawnID: id})
	var readers sync.WaitGroup
	readers.Add(2)
	go s.read(&readers, stdout, child.Stream(stdout), frame.StreamStdout)
	go s.read(&readers, stderr, child.Stream(stderr), frame.StreamStderr)
	go s.wait(&readers)
	return s, nil
}

func closeAll(files ...*os.File) {
	for _, f := range files {
		f.Close()
	}
}

// read hands what r, f read under the build's end, carries as data events
// of stream, one read at a time, each read again only once its owner took
// every event it owes, and closes f at its end.
func (s *directSpawn) read(readers *sync.WaitGroup, f *os.File, r io.Reader, stream byte) {
	defer readers.Done()
	defer f.Close()
	buf := make([]byte, frame.MaxPayload)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			s.mu.Lock()
			s.owed++
			s.pushLocked(keeperclient.Event{Kind: keeperclient.EventData, SpawnID: s.id, Stream: stream,
				Data: append([]byte(nil), buf[:n]...)})
			for s.owed > 0 && !s.done {
				s.cond.Wait()
			}
			s.mu.Unlock()
		}
		if err != nil {
			return
		}
	}
}

// wait hears the build's end: once it is reaped, what was left of its group
// killed, its exit is told after its streams have been read to their ends
// or given up (directchild.PipeBound), and the release follows, its home
// removed, as the keeper retires a leader that exited without a request.
func (s *directSpawn) wait(readers *sync.WaitGroup) {
	<-s.child.Done()
	readers.Wait()
	s.stdin.Close()
	exit := s.child.Exit(s.id)
	os.RemoveAll(s.home)
	s.mu.Lock()
	s.exited = true
	s.pushLocked(keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: s.id, Exit: exit})
	s.released = true
	s.pushLocked(keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: s.id})
	s.done = true
	s.cond.Broadcast()
	s.mu.Unlock()
	s.forget(s)
}

func (s *directSpawn) push(e keeperclient.Event) {
	s.mu.Lock()
	s.pushLocked(e)
	s.mu.Unlock()
}

func (s *directSpawn) pushLocked(e keeperclient.Event) {
	if s.done {
		return
	}
	s.events = append(s.events, e)
	s.cond.Broadcast()
}

func (s *directSpawn) String() string { return "direct spawn " + s.id }

// Format is String under every verb.
func (s *directSpawn) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, s.String()) }

func (s *directSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	stop := context.AfterFunc(ctx, func() {
		s.mu.Lock()
		s.cond.Broadcast()
		s.mu.Unlock()
	})
	defer stop()
	for len(s.events) == 0 {
		if s.done {
			return keeperclient.Event{}, keeperclient.ErrSpawnDone
		}
		if err := ctx.Err(); err != nil {
			return keeperclient.Event{}, err
		}
		s.cond.Wait()
	}
	e := s.events[0]
	s.events[0] = keeperclient.Event{}
	s.events = s.events[1:]
	return e, nil
}

func (s *directSpawn) Taken() {
	s.mu.Lock()
	if s.owed > 0 {
		s.owed--
	}
	s.cond.Broadcast()
	s.mu.Unlock()
}

// Write writes data to the build's standard input within
// keeperclient.WriteBound, its failure's cause kept under
// keeperclient.ErrStdinClosed, as the keeper's client keeps it.
func (s *directSpawn) Write(ctx context.Context, stream byte, data []byte) error {
	if stream != frame.StreamStdin {
		return frame.ErrUnknownStream
	}
	s.mu.Lock()
	gone := s.ended || s.exited
	s.mu.Unlock()
	if gone {
		return keeperclient.ErrStdinClosed
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	deadline := time.Now().Add(keeperclient.WriteBound)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	_ = s.stdin.SetWriteDeadline(deadline)
	if _, err := s.stdin.Write(data); err != nil {
		return fmt.Errorf("%w: %w", keeperclient.ErrStdinClosed, err)
	}
	return nil
}

// EndStdin closes the build's standard input.
func (s *directSpawn) EndStdin(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended {
		return keeperclient.ErrStdinClosed
	}
	s.ended = true
	return s.stdin.Close()
}

// Release ends the build: a term signal to its group, then the kill once
// graceMs pass, or the kill at once; its release is told once it has
// exited. Nothing is signalled once the build is reaped (directchild).
func (s *directSpawn) Release(graceMs int64) {
	if graceMs <= 0 {
		s.child.Kill()
		return
	}
	s.child.Term(time.Duration(graceMs) * time.Millisecond)
}

// Cut is false: no connection is closed under a direct build's reader.
func (s *directSpawn) Cut() bool { return false }
