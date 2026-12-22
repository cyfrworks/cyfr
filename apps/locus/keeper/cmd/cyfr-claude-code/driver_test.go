// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"golang.org/x/sys/unix"
)

const driverMainEnv = "CYFR_DRIVER_MAIN"

// imageNode is the Node the driver starts its bridge with, before a test puts
// its stand-in there.
var imageNode = nodePath

func TestMain(m *testing.M) {
	switch {
	case os.Getenv(fakeEnv) != "":
		os.Exit(fakeClaude())
	case os.Getenv(driverMainEnv) != "":
		os.Exit(run(os.Args[1:]))
	}
	// The bridge is this binary, run as its own stand-in (fake_test.go).
	nodePath = os.Args[0]
	// A stand-in built with the race detector ends at once, not a second
	// after it returned.
	os.Setenv("GORACE", "atexit_sleep_ms=0")
	// No test sees the host's packs: a test that plants some sets its own.
	brainwire.PacksRoot = "/nonexistent/cyfr/scrolls"
	os.Exit(m.Run())
}

// lockedBuffer is the driver's standard error, read by the test.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// wireSession is one driver under test, speaking the wire over pipes with
// the stand-in bridge its bridge.
type wireSession struct {
	t      *testing.T
	in     *io.PipeWriter
	events chan map[string]any
	raw    []string
	rawMu  sync.Mutex
	done   chan int
	stderr *lockedBuffer
	home   string
}

var sockets atomic.Int64

func startDriver(t *testing.T) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	return startDriverIn(t, home)
}

func startDriverIn(t *testing.T, home string) *wireSession {
	t.Helper()
	return startDriverWith(t, home, []string{os.Args[0]})
}

// startDriverWith runs the driver with `command` its harness's.
func startDriverWith(t *testing.T, home string, command []string, set ...func(*brainwire.Conn)) *wireSession {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	s := &wireSession{t: t, in: inW, events: make(chan map[string]any, 1024), done: make(chan int, 1), stderr: &lockedBuffer{}, home: home}
	c := brainwire.NewConn(driverName, outW, s.stderr)
	for _, f := range set {
		f(c)
	}
	d := newDriver(command, c, home).(*driver)
	// Every test's driver has a socket of its own in the one namespace here.
	d.socketName = fmt.Sprintf("cyfr-claude-test-%d-%d", os.Getpid(), sockets.Add(1))
	stop := make(chan os.Signal)
	go func() {
		status := brainwire.Serve(c, d, inR, stop)
		_ = outW.Close()
		s.done <- status
	}()
	go func() {
		defer close(s.events)
		scanner := bufio.NewScanner(outR)
		scanner.Buffer(make([]byte, 64<<10), 2*brainwire.MaxLineBytes)
		for scanner.Scan() {
			line := append([]byte(nil), scanner.Bytes()...)
			s.rawMu.Lock()
			s.raw = append(s.raw, string(line))
			s.rawMu.Unlock()
			if _, _, err := brainwire.ReadLine(line, brainwire.Events); err != nil {
				t.Errorf("the driver wrote a line the wire does not read (%v): %.200s", err, line)
				continue
			}
			var e map[string]any
			_ = json.Unmarshal(line, &e)
			s.events <- e
		}
	}()
	t.Cleanup(func() { s.in.Close() })
	return s
}

func (s *wireSession) send(command map[string]any) {
	s.t.Helper()
	line, err := json.Marshal(command)
	if err != nil {
		s.t.Fatal(err)
	}
	if _, _, err := brainwire.ReadLine(line, brainwire.Commands); err != nil {
		s.t.Fatalf("a test command the wire does not read (%v): %s", err, line)
	}
	if _, err := s.in.Write(append(line, '\n')); err != nil {
		s.t.Fatal(err)
	}
}

func (s *wireSession) next() map[string]any {
	s.t.Helper()
	select {
	case e, ok := <-s.events:
		if !ok {
			s.t.Fatal("the driver ended")
		}
		return e
	case <-time.After(20 * time.Second):
		s.t.Fatal("no event in time")
	}
	return nil
}

// expect is the next event, of type t.
func (s *wireSession) expect(t string) map[string]any {
	s.t.Helper()
	e := s.next()
	if e["t"] != t {
		s.t.Fatalf("expected %s, got %v", t, e)
	}
	return e
}

// why is what the driver's ending, its last line, tells the holder.
func (s *wireSession) why() any {
	s.t.Helper()
	got := s.until("ending")
	return got[len(got)-1]["why"]
}

// until gathers events up to and including the first of type t.
func (s *wireSession) until(t string) []map[string]any {
	s.t.Helper()
	var got []map[string]any
	for {
		e := s.next()
		got = append(got, e)
		if e["t"] == t {
			return got
		}
	}
}

func (s *wireSession) end() int {
	s.t.Helper()
	_ = s.in.Close()
	return s.exit()
}

// exit is the driver's status once it has ended by itself.
func (s *wireSession) exit() int {
	s.t.Helper()
	select {
	case status := <-s.done:
		return status
	case <-time.After(20 * time.Second):
		s.t.Fatal("the driver did not end")
	}
	return -1
}

func (s *wireSession) output() string {
	s.rawMu.Lock()
	defer s.rawMu.Unlock()
	return strings.Join(s.raw, "\n")
}

// jobs are the lines the bridges of this home were written, in order.
func (s *wireSession) jobs() []map[string]any {
	s.t.Helper()
	raw, _ := os.ReadFile(filepath.Join(s.home, "jobs"))
	var jobs []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		var job map[string]any
		if json.Unmarshal([]byte(line), &job) == nil {
			jobs = append(jobs, job)
		}
	}
	return jobs
}

// startFresh reads the driver's hello and starts a new session.
func startFresh(s *wireSession, config map[string]any) string {
	s.t.Helper()
	s.expect("hello")
	return started(s, config)
}

// started starts a new session in a driver whose hello was read, and gives it
// the work its posts are of.
func started(s *wireSession, config map[string]any) string {
	s.t.Helper()
	s.send(map[string]any{"t": "start", "gen": 3, "config": config, "system": "be brief", "tools": []any{filesTool}})
	started := s.expect("started")
	if started["fresh"] != true || len(started["held"].([]any)) != 0 || !brainwire.IsUUID(started["session"].(string)) {
		s.t.Fatalf("a fresh start answers a new session holding nothing: %v", started)
	}
	work(s, "stp_given")
	return started["session"].(string)
}

func work(s *wireSession, id string) {
	s.t.Helper()
	s.send(map[string]any{"t": "work", "id": id, "work": "trn_1"})
	if e := s.expect("accepted"); e["id"] != id {
		s.t.Fatalf("the work is accepted by its id: %v", e)
	}
}

func postText(s *wireSession, id, text string) {
	s.t.Helper()
	s.send(map[string]any{"t": "post", "id": id, "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": text}}})
	if e := s.expect("accepted"); e["id"] != id {
		s.t.Fatalf("the post is accepted by its id: %v", e)
	}
}

var filesTool = map[string]any{"name": "files", "description": "Read the athanor's files", "parameters": map[string]any{"type": "object"}}

func TestHelloFirstAndAnEmptyInputEndsIt(t *testing.T) {
	s := startDriver(t)
	hello := s.expect("hello")
	if hello["v"] != float64(brainwire.Version) || hello["driver"] != "cyfr-claude-code" || len(hello["boot"].(string)) != 32 {
		t.Fatalf("hello names the version, the driver and a fresh boot: %v", hello)
	}
	if status := s.end(); status != 0 {
		t.Fatalf("an input that ends ends the driver with 0: %d", status)
	}
	other := startDriver(t)
	if other.expect("hello")["boot"] == hello["boot"] {
		t.Fatal("each driver process has a boot of its own")
	}
}

// Each result's usage is what its running total adds to the last one's, by
// model, a side request's included; a result with no total says so, one whose
// counts do not all read says which models did, and the model that did not
// read is counted from where it last stood; a total below the last began
// anew.
func TestAResultsUsageIsWhatItsTotalAddsAndUnknownStaysUnknown(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{"model": "fake-opus"})
	work(s, "stp_work")
	haiku, opus := modelCounts("fake-haiku", 1173, 40, 0, 0), modelCounts("fake-opus", 12, 3, 5, 2)
	for i, c := range []struct {
		words, accounting string
		models            any
	}{
		{"hello", "complete", []any{haiku, opus}},
		{"hello", "complete", []any{haiku, opus}},
		{"uncounted", "unavailable", nil},
		{"partial", "partial", []any{opus}},
		{"hello", "complete", []any{haiku, opus}},
		{"cleared", "complete", []any{haiku, opus}},
	} {
		if got := spentOn(s, fmt.Sprintf("stp_post_%d", i), c.words); got["accounting"] != c.accounting || !reflect.DeepEqual(got["models"], c.models) {
			t.Fatalf("%d, %s: %v", i, c.words, got)
		}
	}
}

// A resumed session's total begins with what its earlier processes counted,
// which nothing says apart: its first result is said by its own turn's counts
// and so in part, and the next by what the total adds.
func TestAResumedSessionsFirstUsageIsItsTurnsAlone(t *testing.T) {
	s := startDriver(t)
	session := startFresh(s, map[string]any{})
	s.end()
	again := startDriverIn(t, s.home)
	again.expect("hello")
	again.send(map[string]any{"t": "start", "gen": 3, "session": session, "config": map[string]any{}})
	again.expect("started")
	work(again, "stp_work")
	haiku, opus := modelCounts("fake-haiku", 1173, 40, 0, 0), modelCounts("fake-opus", 12, 3, 5, 2)
	if got := spentOn(again, "stp_1", "hello"); got["accounting"] != "partial" || !reflect.DeepEqual(got["models"], []any{opus}) {
		t.Fatalf("the first result counts its own turn's main requests, in part: %v", got)
	}
	if got := spentOn(again, "stp_2", "hello"); got["accounting"] != "complete" || !reflect.DeepEqual(got["models"], []any{haiku, opus}) {
		t.Fatalf("the next counts what the total adds: %v", got)
	}
}

func modelCounts(model string, input, output, read, write float64) any {
	return map[string]any{"model": model, "counts": map[string]any{"input_tokens": input, "output_tokens": output, "cache_read_tokens": read, "cache_write_tokens": write}}
}

func spentOn(s *wireSession, post, words string) map[string]any {
	s.t.Helper()
	postText(s, post, words)
	for _, e := range s.until("idle") {
		if e["t"] == "usage" {
			return e
		}
	}
	s.t.Fatalf("%s: a result is counted", post)
	return nil
}

func TestATurnStreamsSaysCountsAndGoesIdleNamingThePost(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{"model": "fake-opus", "effort": "high", "access": "default"})
	work(s, "stp_work")
	postText(s, "stp_post", "hello")
	got := s.until("idle")
	var text, said string
	var usage, idle map[string]any
	for _, e := range got {
		if e["gen"] != float64(3) || e["work"] != "trn_1" {
			t.Fatalf("every event of the turn names its gen and its work: %v", e)
		}
		switch e["t"] {
		case "text":
			text += e["delta"].(string)
			if e["message"] != "msg_fake_1" {
				t.Fatalf("a delta names its native message: %v", e)
			}
		case "said":
			said = e["text"].(string)
		case "usage":
			usage = e
		case "idle":
			idle = e
		}
	}
	if want := "Hello from the stand-in"; text != want || said != want {
		t.Fatalf("the reply streams and is said whole: %q %q", text, said)
	}
	if usage["result"] != "result-uuid-1" || usage["accounting"] != "complete" || len(usage["models"].([]any)) != 2 {
		t.Fatalf("usage names the native result and its models' counts: %v", usage)
	}
	if idle["stop"] != "end_turn" || fmt.Sprint(idle["answered"]) != "[stp_post]" {
		t.Fatalf("idle names the post the result answered: %v", idle)
	}
	if strings.Contains(s.output(), stderrCanary) {
		t.Fatal("nothing of the harness's standard error reaches the wire")
	}
	if status := s.end(); status != 0 {
		t.Fatalf("closing the input ends driver and harness: %d", status)
	}
	if !strings.Contains(s.stderr.String(), stderrCanary) {
		t.Fatal("the harness's standard error is the driver's (a positive control for the check above)")
	}
}

func TestAnAskIsHeldAndAnsweredThroughTheSocket(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "read")
	var ask map[string]any
	for _, e := range s.until("ask") {
		if e["t"] == "ask" {
			ask = e
		}
	}
	arguments := ask["arguments"].(map[string]any)
	if ask["name"] != "files" || ask["work"] != "trn_1" || arguments["path"] != "notes.txt" || len(arguments) != 3 {
		t.Fatalf("an ask names CYFR's tool as CYFR names it, with the call's arguments: %v", ask)
	}
	if !strings.Contains(s.output(), `"count":12345678901234567890`) {
		t.Fatal("a call's numbers are passed on as the model wrote them")
	}
	// A work asks Claude Code nothing, so it is bound while a call waits.
	work(s, "stp_again")
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "three lines", "is_error": false})
	s.expect("accepted")
	var said string
	for _, e := range s.until("idle") {
		if e["t"] == "said" {
			said = e["text"].(string)
		}
	}
	if said != "The tool said (error false): three lines" {
		t.Fatalf("the harness reads CYFR's answer as the tool's result: %q", said)
	}
	if strings.Contains(s.output(), `"t":"own"`) {
		t.Fatalf("a call of CYFR's tool is never shown as the program's own: %s", s.output())
	}
	s.send(map[string]any{"t": "answer", "id": "stp_twice", "ask": ask["ask"], "content": "again", "is_error": false})
	if e := s.expect("refused"); e["id"] != "stp_twice" {
		t.Fatalf("an ask is answered once: %v", e)
	}
}

// CYFR's server is set under a name none of the person's servers takes, and a
// call of theirs that the program runs, under a rule of the person's own, is
// shown as the program's by name, never CYFR's ask.
func TestAServerOfThePersonsOwnKeepsItsNameBesideCYFRs(t *testing.T) {
	for listed, want := range map[string]string{"mine cyfr__extra cyfr_": "cyfr-2", "cyfr cyfr-2__extra": "cyfr-3", "mine": "cyfr"} {
		t.Run(listed, func(t *testing.T) {
			t.Setenv("FAKE_SERVERS", listed)
			s := startDriver(t)
			startFresh(s, map[string]any{})
			bind := s.jobs()[1]
			if bind["op"] != "bind" || bind["name"] != want || bind["command"] != "/opt/cyfr/bin/cyfr-stub" || len(bind["args"].([]any)) != 2 || bind["args"].([]any)[0] != "--socket" {
				t.Fatalf("CYFR's server is the image's stub on the driver's socket, named %s: %v", want, bind)
			}
			postText(s, "stp_theirs", "theirs")
			var own, theirs []string
			for _, name := range strings.Fields(listed) {
				theirs = append(theirs, "mcp__"+name+"__theirs:start", "mcp__"+name+"__theirs:end")
			}
			// One event at a time: an ask held for CYFR would keep the turn
			// from its idle.
			for e := s.next(); e["t"] != "idle"; e = s.next() {
				if e["t"] == "ask" {
					t.Fatalf("a call of theirs is the program's, never CYFR's ask: %v", e)
				}
				if e["t"] == "own" {
					own = append(own, fmt.Sprintf("%v:%v", e["name"], e["phase"]))
				}
			}
			if !reflect.DeepEqual(own, theirs) {
				t.Fatalf("each call of theirs is shown by name: %v", own)
			}
		})
	}
}

// A start whose tools are not proven to be in Claude Code, from the server
// the driver set and no other, whole and read from the driver, ends before
// anything is posted.
func TestAStartWhoseToolsAreNotProvenBoundEnds(t *testing.T) {
	was := answerWait
	answerWait = 500 * time.Millisecond
	t.Cleanup(func() { answerWait = was })
	for _, bound := range []string{"failed", "another's", "twice", "more tools", "unread", "silence", "refused"} {
		t.Run(bound, func(t *testing.T) {
			t.Setenv("FAKE_BOUND", bound)
			s := startDriver(t)
			s.expect("hello")
			s.send(map[string]any{"t": "start", "gen": 3, "config": map[string]any{}, "tools": []any{filesTool}})
			if status := s.exit(); status != 1 || s.why() != "unanswered" || strings.Contains(s.output(), `"started"`) {
				t.Fatalf("the start ends unanswered: %d %s", status, s.output())
			}
		})
	}
}

// Without the person's servers listed, no name for CYFR's is known not to
// replace one of theirs, so nothing is set.
func TestAStartWhoseServersAreNotListedEndsBeforeAnythingIsSet(t *testing.T) {
	t.Setenv("FAKE_SERVERS", "none")
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 3, "config": map[string]any{}, "tools": []any{filesTool}})
	if status := s.exit(); status != 1 || s.why() != "servers_unlisted" || len(s.jobs()) != 1 {
		t.Fatalf("the start ends servers_unlisted with nothing set: %d %s %v", status, s.output(), s.jobs())
	}
	if !strings.Contains(s.stderr.String(), "Claude Code did not list its MCP servers") {
		t.Fatalf("the driver says why on its standard error: %q", s.stderr.String())
	}
}

// The calls allowed by CYFR's name are CYFR's alone, so a server that comes
// to take that name, by its own or by another's tools spelled as CYFR's, ends
// the session before a call of its is made; any other changes nothing.
func TestAServerThatComesToTakeCYFRsNameEndsTheSession(t *testing.T) {
	for server, takes := range map[string]bool{
		`{"name": "cyfr__late", "source": "user"}`: true,
		`{"name": "cyfr", "source": "user"}`:       true,
		`{"name": "late", "source": "user"}`:       false,
	} {
		t.Run(server, func(t *testing.T) {
			t.Setenv("FAKE_LATE_SERVER", server)
			s := startDriver(t)
			startFresh(s, map[string]any{})
			postText(s, "stp_late", "arrived")
			if !takes {
				s.expect("said")
				return
			}
			if e := s.expect("ending"); e["why"] != "servers_unlisted" {
				t.Fatalf("the session ends servers_unlisted: %v", e)
			}
		})
	}
}

// A start with no tools of CYFR's sets no server and opens no socket.
func TestAStartWithNoToolsSetsNoServer(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 3, "config": map[string]any{}})
	s.expect("started")
	if jobs := s.jobs(); len(jobs) != 1 {
		t.Fatalf("nothing is bound: %v", jobs)
	}
}

// A call of the program's own that its turn ended without a result for is
// done with that turn: the driver forgets it, as Aqua settles every own tool
// still running at the turn's idle, so a later turn's call under the same id
// is shown starting and ending on its own.
func TestAnOwnCallItsTurnEndedWithoutIsForgottenWithTheTurn(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	owns := func(post, words string) string {
		postText(s, post, words)
		var own []string
		for e := s.next(); e["t"] != "idle"; e = s.next() {
			if e["t"] == "own" {
				own = append(own, fmt.Sprintf("%v:%v", e["name"], e["phase"]))
			}
		}
		return fmt.Sprint(own)
	}
	if got := owns("stp_unended", "unended"); got != "[Bash:start]" {
		t.Fatalf("the call is shown started, its turn ending with no result for it: %v", got)
	}
	if got := owns("stp_again", "own"); got != "[Bash:start Bash:end]" {
		t.Fatalf("the next turn's call under the same id is shown started and ended on its own: %v", got)
	}
}

// A start the bridge does not answer within answerWait ends the driver,
// saying why on its standard error.
func TestAStartClaudeCodeDoesNotAnswerInTimeEnds(t *testing.T) {
	was := answerWait
	answerWait = 300 * time.Millisecond
	t.Cleanup(func() { answerWait = was })
	t.Setenv("FAKE_START", "silence")
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 3, "config": map[string]any{}, "system": "be brief"})
	if status := s.exit(); status != 1 || s.why() != "unanswered" || !strings.Contains(s.stderr.String(), "Claude Code did not answer its start in time") {
		t.Fatalf("the start ends unanswered, saying why on the standard error: %d %s %q", status, s.output(), s.stderr.String())
	}
}

// A call comes through the socket and its turn's first message through the
// bridge, so the call may come first: it is of the work whose post started
// the turn, the next turn's as the first's.
func TestACallThatComesBeforeItsTurnsFirstMessageNamesItsWork(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	for _, work := range []string{"trn_1", "trn_2"} {
		s.send(map[string]any{"t": "work", "id": "stp_work", "work": work})
		s.expect("accepted")
		s.send(map[string]any{"t": "post", "id": "stp_" + work, "work": work, "content": []any{map[string]any{"type": "text", "text": "called first"}}})
		s.expect("accepted")
		ask := s.expect("ask")
		if ask["work"] != work {
			t.Fatalf("the call names its turn's work, %s: %v", work, ask)
		}
		s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "three lines", "is_error": false})
		s.until("idle")
	}
}

// An answer past what Claude Code takes from one call reaches it cut, so the
// program never puts it in a file its model would then ask to read.
func TestAnAnswerPastOneCallReachesTheModelCut(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_post", "read")
	asked := s.until("ask")
	content := strings.Repeat("x", maxResultChars+1)
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": asked[len(asked)-1]["ask"], "content": content, "is_error": false})
	for _, e := range s.until("idle") {
		if e["t"] == "said" && e["text"] != "The tool said (error false): "+bounded(content) {
			t.Fatalf("the answer is cut with its note: %d", len(e["text"].(string)))
		}
	}
}

func TestAnErrorAnswerIsTheToolsError(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "read")
	var ask map[string]any
	for _, e := range s.until("ask") {
		ask = e
	}
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "not allowed", "is_error": true})
	s.expect("accepted")
	var said string
	for _, e := range s.until("idle") {
		if e["t"] == "said" {
			said = e["text"].(string)
		}
	}
	if said != "The tool said (error true): not allowed" {
		t.Fatalf("a refusal reaches the harness as the call's error: %q", said)
	}
}

func TestTheHarnessesOwnToolRunsInItsBoxShownByNameOnly(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "own")
	got := s.until("idle")
	var own []string
	for _, e := range got {
		if e["t"] == "own" {
			own = append(own, fmt.Sprintf("%v:%v", e["name"], e["phase"]))
		}
		if e["t"] == "ask" {
			t.Fatalf("the harness's own tool is not CYFR's to ask about: %v", e)
		}
	}
	if fmt.Sprint(own) != "[Bash:start Bash:end]" {
		t.Fatalf("an own tool is shown starting and ending by name: %v", own)
	}
	if !strings.Contains(s.output(), `"detail":"cat secret-of-the-folder"`) || strings.Contains(s.output(), "FOLDER-CANARY") {
		t.Fatalf("an own tool's start says what its input runs, and nothing of its result reaches the wire: %s", s.output())
	}
}

// questionOf posts `words` and answers the question the turn asks.
func questionOf(t *testing.T, s *wireSession, words string) map[string]any {
	t.Helper()
	postText(s, "stp_"+strings.ReplaceAll(words, " ", "_"), words)
	for e := s.next(); ; e = s.next() {
		switch e["t"] {
		case "question":
			return e
		case "idle", "ending":
			t.Fatalf("no question came: %v", e)
		}
	}
}

func answerJobs(s *wireSession) []map[string]any {
	var got []map[string]any
	for _, job := range s.jobs() {
		if job["op"] == "answer" {
			got = append(got, job)
		}
	}
	return got
}

// replied sends the reply and answers what the turn then said it was given.
func replied(t *testing.T, s *wireSession, q map[string]any, reply map[string]any) string {
	t.Helper()
	reply["t"], reply["id"], reply["question"] = "reply", "stp_reply", q["question"]
	s.send(reply)
	if e := s.next(); e["t"] != "accepted" || e["id"] != "stp_reply" {
		t.Fatalf("the reply is taken: %v", e)
	}
	said := ""
	for _, e := range s.until("idle") {
		if e["t"] == "said" {
			said = e["text"].(string)
		}
	}
	return strings.TrimPrefix(said, "given ")
}

// A permission is the SDK's own options for its callback, each named as its
// documentation names it, its words the program's, and nothing is answered
// until the person replies: then once, as chosen, and the turn goes on.
// Approve and remember keeps the suggestions that are the person's rule in
// their settings, and none that changes the session's mode or folders; it is
// offered only where there is one and Claude Code does not say to leave it
// out.
func TestAPermissionIsTheSDKsOwnOptionsAndWaitsForItsPerson(t *testing.T) {
	approve := map[string]any{"id": "approve", "label": "Approve", "is": "allow_once"}
	remember := map[string]any{"id": "remember", "label": "Approve and remember", "is": "allow_always"}
	reject := map[string]any{"id": "reject", "label": "Reject", "is": "reject_once"}
	rule := `[{"behavior":"allow","destination":"localSettings","rules":[{"ruleContent":"touch new.txt","toolName":"Bash"}],"type":"addRules"}]`
	for _, c := range []struct {
		words, text, choice, given string
		options                    []any
		about                      map[string]any
	}{
		{"ask permission", "Bash\nMake a file", "approve", `{"behavior":"allow"}`, []any{approve, remember, reject},
			map[string]any{"name": "Bash", "kind": "run", "detail": "touch new.txt"}},
		{"ask permission", "Bash\nMake a file", "remember", `{"behavior":"allow","updatedPermissions":` + rule + `}`, []any{approve, remember, reject}, nil},
		{"ask permission", "Bash\nMake a file", "reject", `{"behavior":"deny","message":"User declined"}`, []any{approve, remember, reject}, nil},
		{"ask outside", "Write\n/tmp/x/y.txt\nPath is outside allowed working directories", "approve", `{"behavior":"allow"}`, []any{approve, reject},
			map[string]any{"name": "Write", "kind": "edit", "detail": "/tmp/x/y.txt"}},
		{"ask suppressed", "Bash", "reject", `{"behavior":"deny","message":"User declined"}`, []any{approve, reject}, nil},
	} {
		t.Run(c.words+" "+c.choice, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			q := questionOf(t, s, c.words)
			text := strings.ReplaceAll(c.text, `\n`, "\n")
			if q["kind"] != "permission" || q["text"] != text || q["decline"] != false || q["work"] != "trn_1" || !reflect.DeepEqual(q["options"], c.options) {
				t.Fatalf("the permission is the SDK's own options and words: %v", q)
			}
			if c.about != nil && !reflect.DeepEqual(q["about"], c.about) {
				t.Fatalf("it is about the program's own tool, as own names one: %v", q["about"])
			}
			if got := answerJobs(s); len(got) != 0 {
				t.Fatalf("nothing is answered before the person replies: %v", got)
			}
			if given := replied(t, s, q, map[string]any{"outcome": "chosen", "choice": c.choice}); given != c.given {
				t.Fatalf("the person's choice reaches Claude Code as the SDK documents it:\n%s\nnot\n%s", given, c.given)
			}
			s.send(map[string]any{"t": "reply", "id": "stp_again", "question": q["question"], "outcome": "chosen", "choice": c.choice})
			if e := s.next(); e["t"] != "refused" || e["id"] != "stp_again" {
				t.Fatalf("a second reply is refused: %v", e)
			}
			if got := answerJobs(s); len(got) != 1 {
				t.Fatalf("it is answered once: %v", got)
			}
		})
	}
}

// AskUserQuestion is one form with no words above its fields, a field per
// question, its words said once as the title and its short header not
// passed on, a single pick and a multi-select each with the person's own
// words beside the options; the answers go back keyed by the question, as
// the SDK documents, and declining denies the call.
func TestClaudesQuestionsAreOneFormAndTheirAnswersGoBackKeyedByTheQuestion(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q := questionOf(t, s, "ask questions")
	options := func(labels ...string) []any {
		out := []any{}
		for _, l := range labels {
			out = append(out, map[string]any{"value": l, "label": l})
		}
		return out
	}
	want := map[string]any{"fields": []any{
		map[string]any{"name": "q1", "title": "Which colour?", "type": "enum", "required": true, "options": options("Red", "Blue"), "other": true},
		map[string]any{"name": "q2", "title": "Which sizes?", "type": "enums", "required": true, "options": options("S", "L"), "other": true},
	}}
	if q["kind"] != "form" || q["text"] != nil || q["decline"] != true || !reflect.DeepEqual(q["form"], want) {
		t.Fatalf("the questions are one form: %v", q)
	}
	given := replied(t, s, q, map[string]any{"outcome": "submitted", "form": map[string]any{"q1": "Teal, my own", "q2": []any{"S", "L"}}})
	var got struct {
		Behavior     string `json:"behavior"`
		UpdatedInput struct {
			Questions []any             `json:"questions"`
			Answers   map[string]string `json:"answers"`
		} `json:"updatedInput"`
	}
	if json.Unmarshal([]byte(given), &got) != nil || got.Behavior != "allow" || len(got.UpdatedInput.Questions) != 2 ||
		!reflect.DeepEqual(got.UpdatedInput.Answers, map[string]string{"Which colour?": "Teal, my own", "Which sizes?": "S, L"}) {
		t.Fatalf("the answers go back keyed by the question, the questions with them: %s", given)
	}
	q = questionOf(t, s, "ask questions")
	if given := replied(t, s, q, map[string]any{"outcome": "declined"}); given != `{"behavior":"deny","message":"User declined"}` {
		t.Fatalf("declining denies the call: %s", given)
	}
}

// An MCP server's form is a form, a field per property in its order, and is
// accepted with the person's values or declined, as MCP documents.
func TestAServersFormIsAFormAcceptedOrDeclined(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q := questionOf(t, s, "ask form")
	want := map[string]any{"fields": []any{
		map[string]any{"name": "name", "title": "Name", "type": "string", "required": true},
		map[string]any{"name": "key", "title": "key", "type": "string", "description": "Yours", "secret": true},
		map[string]any{"name": "count", "title": "count", "type": "integer"},
		map[string]any{"name": "ok", "title": "ok", "type": "boolean"},
		map[string]any{"name": "pick", "title": "pick", "type": "enum", "options": []any{map[string]any{"value": "a", "label": "A"}, map[string]any{"value": "b", "label": "B"}}},
		map[string]any{"name": "one", "title": "one", "type": "enum", "options": []any{map[string]any{"value": "c", "label": "C"}}},
		map[string]any{"name": "many", "title": "many", "type": "enums", "options": []any{map[string]any{"value": "x", "label": "x"}, map[string]any{"value": "y", "label": "y"}}},
	}}
	if q["kind"] != "form" || q["text"] != "Tell me about you" || q["decline"] != true || !reflect.DeepEqual(q["form"], want) {
		t.Fatalf("the server's form is a form: %v", q)
	}
	given := replied(t, s, q, map[string]any{"outcome": "submitted", "form": map[string]any{"name": "Ada", "key": "SECRET-VALUE", "count": 3, "many": []any{"x"}}})
	if given != `{"action":"accept","content":{"count":3,"key":"SECRET-VALUE","many":["x"],"name":"Ada"}}` {
		t.Fatalf("the values go back as its content: %s", given)
	}
	q = questionOf(t, s, "ask form")
	if !reflect.DeepEqual(q["form"], want) {
		t.Fatalf("its fields keep the schema's order each time: %v", q["form"])
	}
	if given := replied(t, s, q, map[string]any{"outcome": "declined"}); given != `{"action":"decline"}` {
		t.Fatalf("declining declines it: %s", given)
	}
	if strings.Contains(s.stderr.String(), "SECRET-VALUE") {
		t.Fatal("no value of a form is logged")
	}
}

// A reply that does not fit its question is refused and nothing reaches
// Claude Code: a choice not offered, a decline where there is none, a form
// that lacks a needed answer or whose answer is not of its question, a
// question not waited on.
func TestAReplyThatDoesNotFitIsRefusedAndWrittenNowhere(t *testing.T) {
	for _, c := range []struct {
		words string
		reply map[string]any
	}{
		{"ask permission", map[string]any{"outcome": "chosen", "choice": "always"}},
		{"ask permission", map[string]any{"outcome": "declined"}},
		{"ask permission", map[string]any{"outcome": "submitted", "form": map[string]any{}}},
		{"ask questions", map[string]any{"outcome": "submitted", "form": map[string]any{"q1": "Red"}}},
		{"ask questions", map[string]any{"outcome": "submitted", "form": map[string]any{"q1": "Red", "q2": "S"}}},
		{"ask questions", map[string]any{"outcome": "chosen", "choice": "declined"}},
		{"ask form", map[string]any{"outcome": "submitted", "form": map[string]any{"count": 3}}},
		{"ask form", map[string]any{"outcome": "submitted", "form": map[string]any{"name": "Ada"}, "question": "question-9"}},
	} {
		t.Run(fmt.Sprint(c.reply), func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			q := questionOf(t, s, c.words)
			reply := map[string]any{"t": "reply", "id": "stp_reply", "question": q["question"]}
			for k, v := range c.reply {
				reply[k] = v
			}
			s.send(reply)
			if e := s.next(); e["t"] != "refused" || e["why"] != nil {
				t.Fatalf("the reply is refused: %v", e)
			}
			if got := answerJobs(s); len(got) != 0 {
				t.Fatalf("nothing reaches Claude Code: %v", got)
			}
		})
	}
}

// A question Claude Code stops waiting on by itself is unasked, and a reply
// to it, or one the program no longer waited on as it came, is refused.
func TestAQuestionTheProgramSettlesItselfIsUnasked(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_settle", "ask and settle")
	q := s.expect("question")
	if e := s.expect("unasked"); e["question"] != q["question"] || e["work"] != "trn_1" || e["gen"] != q["gen"] {
		t.Fatalf("the question is unasked: %v", e)
	}
	s.until("idle")
	s.send(map[string]any{"t": "reply", "id": "stp_late", "question": q["question"], "outcome": "chosen", "choice": "approve"})
	if e := s.next(); e["t"] != "refused" {
		t.Fatalf("a reply to it is refused: %v", e)
	}
	t.Setenv("FAKE_ANSWERED", "gone")
	gone := startDriver(t)
	startFresh(gone, map[string]any{})
	q = questionOf(t, gone, "ask permission")
	gone.send(map[string]any{"t": "reply", "id": "stp_reply", "question": q["question"], "outcome": "chosen", "choice": "approve"})
	if e := gone.next(); e["t"] != "refused" || e["id"] != "stp_reply" {
		t.Fatalf("a reply the program no longer waited on is refused: %v", e)
	}
}

// What the wire cannot carry, a form by address, a schema of another type, a
// question past the wire's bound, is answered nothing: the turn is
// interrupted and the driver ends `asked`, once what it spent is said.
func TestAQuestionTheWireCannotCarryEndsTheTurnAsked(t *testing.T) {
	for _, words := range []string{"ask by address", "ask nested", "ask at length"} {
		t.Run(words, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			postText(s, "stp_post", words)
			if status := s.exit(); status != 1 {
				t.Fatalf("the driver ends with 1: %d", status)
			}
			var got []string
			for e := range s.events {
				got = append(got, e["t"].(string))
				if e["t"] == "ending" && e["why"] != "asked" {
					t.Fatalf("the holder is told asked: %v", e)
				}
			}
			if !reflect.DeepEqual(got, []string{"usage", "ending"}) {
				t.Fatalf("no question is shown, and what the turn spent is said: %v", got)
			}
			jobs := s.jobs()
			if last := jobs[len(jobs)-1]; last["op"] != "interrupt" || len(answerJobs(s)) != 0 {
				t.Fatalf("the turn is interrupted and nothing answered: %v", jobs)
			}
		})
	}
}

// Claude Code's asking before a call of CYFR's own server is settled by its
// documented allow for that server alone: the switch is on, and the bind
// carries it. That a person's other server still asks is the image proof's.
func TestCYFRsServerIsAllowedByItsNameAlone(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	if bind := s.jobs()[1]; bind["op"] != "bind" || bind["allow"] != true {
		t.Fatalf("the bind allows CYFR's server: %v", bind)
	}
}

// Approve and remember passes an allow rule for the person's own settings and
// nothing else: a suggestion to set the session's mode, add folders or deny is
// never passed, whatever its destination, and with no such rule among them
// there is no Approve and remember.
func TestRememberIsOnlyAnAllowRuleForThePersonsSettings(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q := questionOf(t, s, "ask modes")
	for _, o := range q["options"].([]any) {
		if o.(map[string]any)["is"] == "allow_always" {
			t.Fatalf("no rule, no remember: %v", q["options"])
		}
	}
}

// A form's reply holding a value that is JSON null, or a key the question did
// not ask, is refused, nothing reaches Claude Code, and the question is still
// open to a reply that fits.
func TestAReplyWithANullOrAKeyNotAskedIsRefusedAndTheQuestionStaysOpen(t *testing.T) {
	for _, c := range []struct {
		words string
		form  map[string]any
		fits  map[string]any
	}{
		{"ask form", map[string]any{"name": nil}, map[string]any{"name": "Ada"}},
		{"ask form", map[string]any{"name": "Ada", "unknown": 1}, map[string]any{"name": "Ada"}},
		{"ask questions", map[string]any{"q1": nil, "q2": nil}, map[string]any{"q1": "Red", "q2": []any{"S"}}},
		{"ask questions", map[string]any{"q1": "Red", "q2": []any{"S"}, "q3": "x"}, map[string]any{"q1": "Red", "q2": []any{"S"}}},
	} {
		t.Run(fmt.Sprint(c.form), func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			q := questionOf(t, s, c.words)
			s.send(map[string]any{"t": "reply", "id": "stp_wrong", "question": q["question"], "outcome": "submitted", "form": c.form})
			if e := s.next(); e["t"] != "refused" || e["why"] != nil {
				t.Fatalf("the reply is refused: %v", e)
			}
			if got := answerJobs(s); len(got) != 0 {
				t.Fatalf("nothing reaches Claude Code: %v", got)
			}
			replied(t, s, q, map[string]any{"outcome": "submitted", "form": c.fits})
		})
	}
}

// Each limit MCP documents for a form's field goes out on the wire beside its
// type: a number's least and most, a text's least and most length and its
// format, a multi-pick's least and most count.
func TestAFormsFieldsCarryTheLimitsTheirServerDocuments(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q := questionOf(t, s, "ask bounded")
	want := []any{
		map[string]any{"name": "count", "title": "count", "type": "integer", "minimum": 1.0, "maximum": 3.0},
		map[string]any{"name": "share", "title": "share", "type": "number", "minimum": 0.5, "maximum": 2.5},
		map[string]any{"name": "name", "title": "name", "type": "string", "min_length": 2.0, "max_length": 40.0},
		map[string]any{"name": "mail", "title": "mail", "type": "string", "format": "email"},
		map[string]any{"name": "site", "title": "site", "type": "string", "format": "uri"},
		map[string]any{"name": "day", "title": "day", "type": "string", "format": "date"},
		map[string]any{"name": "at", "title": "at", "type": "string", "format": "date-time"},
		map[string]any{"name": "sizes", "title": "sizes", "type": "enums", "min_items": 1.0, "max_items": 2.0,
			"options": []any{map[string]any{"value": "s", "label": "s"}, map[string]any{"value": "l", "label": "l"}}},
	}
	if got := q["form"].(map[string]any)["fields"]; !reflect.DeepEqual(got, want) {
		t.Fatalf("each limit is carried beside its type:\n%v\nnot\n%v", got, want)
	}
}

// A limit the wire does not carry is never dropped: a pattern, a step, an
// exclusive bound, another format, a count that is no whole number. The
// question ends the turn asked.
func TestAFieldsLimitTheWireDoesNotCarryEndsTheTurnAsked(t *testing.T) {
	for _, words := range []string{"ask patterned", "ask stepped", "ask above", "ask host", "ask half picks"} {
		t.Run(words, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			postText(s, "stp_post", words)
			got := s.until("ending")
			if got[len(got)-1]["why"] != "asked" || strings.Contains(s.output(), `"t":"question"`) {
				t.Fatalf("the question is not carried and the turn ends asked: %v", got)
			}
		})
	}
}

// A question Claude Code stops waiting on as its reply is on its way is still
// unasked, once, and the reply refused.
func TestAQuestionWithdrawnAsItsReplyComesIsUnaskedOnce(t *testing.T) {
	t.Setenv("FAKE_ANSWERED", "withdrawn first")
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q := questionOf(t, s, "ask permission")
	s.send(map[string]any{"t": "reply", "id": "stp_reply", "question": q["question"], "outcome": "chosen", "choice": "approve"})
	got := []string{}
	for _, e := range []map[string]any{s.next(), s.next()} {
		got = append(got, fmt.Sprint(e["t"], ":", e["question"], e["id"]))
	}
	if want := []string{"unasked:" + q["question"].(string) + "<nil>", "refused:<nil>stp_reply"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("the question is unasked and the reply refused: %v", got)
	}
	if strings.Count(s.output(), `"t":"unasked"`) != 1 {
		t.Fatalf("unasked once: %s", s.output())
	}
}

// A turn Claude Code says was cancelled ends as that, with no error, and one
// past its own bound on turns ends at a limit.
func TestATurnThatWasCancelledOrLimitedSaysSo(t *testing.T) {
	for words, stop := range map[string]string{"stopped": "cancelled", "too many turns": "limit"} {
		s := startDriver(t)
		startFresh(s, map[string]any{})
		postText(s, "stp_post", words)
		got := s.until("idle")
		if idle := got[len(got)-1]; idle["stop"] != stop || !reflect.DeepEqual(idle["answered"], []any{"stp_post"}) || strings.Contains(s.output(), `"t":"error"`) {
			t.Fatalf("%s: the turn stops %s: %v", words, stop, got)
		}
	}
}

func TestTheHarnessesErrorIsTypedAndSaysItsWords(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "rate")
	got := s.until("idle")
	var errorsSeen int
	for _, e := range got {
		switch e["t"] {
		case "error":
			errorsSeen++
			if e["type"] != "rate_limited" || e["message"] != errorSentence("rate_limited")+": API Error: HARNESS-WORDS" {
				t.Fatalf("an errored message is its type, the driver's kind and its own text: %v", e)
			}
		case "said", "text":
			t.Fatalf("an errored message's text is said only in its error: %v", e)
		case "idle":
			if e["stop"] != "error" {
				t.Fatalf("the turn ends in error: %v", e)
			}
		}
	}
	if errorsSeen != 1 {
		t.Fatalf("one error: %d", errorsSeen)
	}
}

// A turn that ended in an error is typed by the SDK's typed fields: its HTTP
// status before the message's own error, which types a 529 and a timeout
// `server_error`, and a stop of `refusal`. A 429 is a plan's limit used up
// once Claude Code said that limit was reached, with when it lifts, and a
// rate limit otherwise, a warning of one included. No type comes from the
// words, which follow the driver's.
func TestATurnsErrorIsTypedByWhatItsResultSays(t *testing.T) {
	for words, want := range map[string][2]string{
		"overloaded":      {"overloaded", "Claude Code reported its provider overloaded: API Error: HARNESS-WORDS"},
		"timed out":       {"timed_out", "Claude Code's request timed out: API Error: HARNESS-WORDS"},
		"refusing":        {"invalid_request", refusalSentence + ": API Error: HARNESS-WORDS"},
		"limited":         {"usage_limited", "Claude Code reported a usage limit reached; it lifts at 11:16 UTC on 24 November 2026: API Error: HARNESS-WORDS"},
		"warned":          {"rate_limited", "Claude Code reported a rate limit: API Error: HARNESS-WORDS"},
		"refused history": {"provider_error", "Claude Code reported an error of its provider: API Error: HARNESS-WORDS"},
		"failing":         {"provider_error", "Claude Code reported an error of its provider: HARNESS-WORDS"},
	} {
		t.Run(words, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			postText(s, "stp_post", words)
			var errs []string
			for e := s.next(); e["t"] != "idle"; e = s.next() {
				if e["t"] == "error" {
					errs = append(errs, fmt.Sprintf("%v: %v", e["type"], e["message"]))
				}
			}
			if fmt.Sprint(errs) != fmt.Sprintf("[%s: %s]", want[0], want[1]) {
				t.Fatalf("one error, %s: %v", want[0], errs)
			}
			// No error ends the session, nor has it removed.
			postText(s, "stp_again", "hello")
			s.until("idle")
			for _, job := range s.jobs() {
				if job["op"] == "forget" {
					t.Fatalf("a session is never dropped for an error: %v", job)
				}
			}
		})
	}
}

// A limit is the turn's that reported it, its kind and its reset with it: a
// 429 of the next turn, which reported none, is a rate limit with no reset,
// whether the limit was said in the turn before or after its end.
func TestALimitIsItsOwnTurnsAlone(t *testing.T) {
	for _, before := range []string{"limited", "limited after"} {
		t.Run(before, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			work(s, "stp_work")
			postText(s, "stp_before", before)
			s.until("idle")
			postText(s, "stp_after", "rate")
			for _, e := range s.until("idle") {
				if e["t"] == "error" && (e["type"] != "rate_limited" || e["message"] != "Claude Code reported a rate limit: API Error: HARNESS-WORDS") {
					t.Fatalf("the next turn's limit is its own: %v", e)
				}
			}
		})
	}
}

func TestALateResultNamesNoWork(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "late")
	first := s.until("idle")
	if first[len(first)-1]["work"] != "trn_1" {
		t.Fatalf("the post's turn names its work: %v", first)
	}
	late := s.until("idle")
	for _, e := range late {
		if _, ok := e["work"]; ok {
			t.Fatalf("a native turn no post started names no work: %v", e)
		}
	}
	if idle := late[len(late)-1]; len(idle["answered"].([]any)) != 0 {
		t.Fatalf("a late result answers no post: %v", idle)
	}
}

func TestTextPastOneLineIsCutToFit(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "big")
	for _, e := range s.until("idle") {
		if e["t"] == "said" {
			text := e["text"].(string)
			if !strings.HasSuffix(text, "…[CYFR cut this text to fit one line of the wire.]") || len(text) >= brainwire.MaxLineBytes {
				t.Fatalf("a message past one line is cut with a note: %d bytes", len(text))
			}
		}
	}
	for _, line := range strings.Split(s.output(), "\n") {
		if len(line) > brainwire.MaxLineBytes {
			t.Fatalf("no line is past the wire's bound: %d", len(line))
		}
	}
}

// A post written while the harness's turn runs is taken at once, and one
// result that answers it and the post before it names both: the harness's
// plural field, never its singular, which names the first alone.
func TestAResultAnsweringTwoPostsNamesBothAndAPostDuringATurnIsTakenAtOnce(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_first", "together")
	postText(s, "stp_second", "and this")
	got := s.until("idle")
	idle := got[len(got)-1]
	if !reflect.DeepEqual(idle["answered"], []any{"stp_first", "stp_second"}) || idle["stop"] != "end_turn" {
		t.Fatalf("the result answers both posts: %v", idle)
	}
}

// The wire's activity: each own tool's start and end carry one call, its
// tool use's id, two commands whose results come in reverse order each
// ending under its own; a start says its command, else the file it acts
// on, else its input, cut between characters to a detail's bound; the
// thinking emits nothing; and a subagent's lines, its reasoning, words and
// tool, emit nothing while the Task that started it starts and ends.
func TestClaudeCodesActivityIsItsCallsAndOwnWords(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "activity")
	got := s.until("idle")
	var seen []string
	details := map[string]any{}
	said := ""
	for _, e := range got {
		switch e["t"] {
		case "own":
			seen = append(seen, fmt.Sprintf("%v:%v:%v", e["call"], e["name"], e["phase"]))
			details[fmt.Sprintf("%v:%v", e["call"], e["phase"])] = e["detail"]
		case "said":
			said += e["text"].(string)
		}
	}
	want := []string{"toolu_a:Bash:start", "toolu_b:Bash:start", "toolu_edit:Edit:start", "toolu_grep:Grep:start", "toolu_b:Bash:end",
		"toolu_a:Bash:end", "toolu_edit:Edit:end", "toolu_grep:Grep:end", "toolu_task:Task:start", "toolu_task:Task:end"}
	if !reflect.DeepEqual(seen, want) {
		t.Fatalf("each own tool starts and ends under its tool use's id, the commands in the order they ended: %v", seen)
	}
	whole := `{"pattern":"` + strings.Repeat("€", 1000) + `"}`
	grep, _ := details["toolu_grep:start"].(string)
	if details["toolu_a:start"] != "echo A" || details["toolu_b:start"] != "echo B" || details["toolu_a:end"] != nil ||
		details["toolu_edit:start"] != "big.txt" || len(grep) > brainwire.MaxDetailBytes || len(grep) < brainwire.MaxDetailBytes-3 ||
		!utf8.ValidString(grep) || !strings.HasPrefix(whole, grep) {
		t.Fatalf("a start says its command, else the file it acts on, else its input cut between characters to the bound, and an end nothing: %v", details)
	}
	if said != "The member said its own words." {
		t.Fatalf("the reply holds only the member's own words: %q", said)
	}
	for _, canary := range []string{"THINK", "CHILD-THOUGHT", "CHILD-WORDS", "CHILD-RAN", "CHILD-RESULT", "OUTPUT-CANARY", "toolu_child"} {
		if strings.Contains(s.output(), canary) {
			t.Fatalf("nothing of the thinking, of the subagent's lines, nor a tool's result, reaches the wire: %s", canary)
		}
	}
}

// A message whose text is split by a call of CYFR's is said once, its
// text whole around the call.
func TestAMessagesTextAroundACallIsSaidWhole(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "around")
	var said []string
	for _, e := range s.until("idle") {
		if e["t"] == "said" {
			said = append(said, e["text"].(string))
		}
	}
	if !reflect.DeepEqual(said, []string{"before the call, after it"}) {
		t.Fatalf("the message's text is said whole: %q", said)
	}
}

// A line of the harness's that is no JSON, of a type the driver does not
// read, or an event that does not read, is passed over: the turn goes on
// and ends as any other.
func TestALineTheDriverCannotReadIsPassedOver(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "noise")
	got := s.until("idle")
	var said []string
	for _, e := range got {
		if e["t"] == "said" {
			said = append(said, e["text"].(string))
		}
	}
	if idle := got[len(got)-1]; !reflect.DeepEqual(said, []string{"still here"}) || !reflect.DeepEqual(idle["answered"], []any{"stp_post"}) {
		t.Fatalf("the turn goes on past what does not read: %q %v", said, idle)
	}
}

// A fresh session's context, the thread so far, reaches the harness in the
// post's own line, before the post's content.
func TestAPostsContextComesBeforeItsContentInOneLine(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	s.send(map[string]any{"t": "post", "id": "stp_post", "work": "trn_1",
		"context": []any{map[string]any{"type": "text", "text": "Earlier: a post."}},
		"content": []any{map[string]any{"type": "text", "text": "hello"}}})
	if e := s.expect("accepted"); e["id"] != "stp_post" {
		t.Fatalf("the post is accepted: %v", e)
	}
	s.until("idle")
	want := map[string]any{"op": "post", "uuid": brainwire.PostUUID("stp_post"), "content": []any{
		map[string]any{"type": "text", "text": "Earlier: a post."},
		map[string]any{"type": "text", "text": "hello"}}}
	if jobs := s.jobs(); !reflect.DeepEqual(jobs[len(jobs)-1], want) {
		t.Fatalf("the context and then the content, in the post's one line: %v", jobs)
	}
}

// A post is taken for the work the session was given last and no other:
// one before any work, of another, or of a work since passed is refused and
// written nowhere, and the driver goes on.
func TestAPostOfAnotherWorkIsRefused(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 3, "config": map[string]any{}})
	s.expect("started")
	post := func(work, answer string) {
		t.Helper()
		s.send(map[string]any{"t": "post", "id": "stp_" + work, "work": work, "content": []any{map[string]any{"type": "text", "text": "hello"}}})
		if e := s.next(); e["t"] != answer || e["id"] != "stp_"+work || e["why"] != nil {
			t.Fatalf("a post of %s is %s: %v", work, answer, e)
		}
	}
	bind := func(work string) {
		t.Helper()
		s.send(map[string]any{"t": "work", "id": "stp_work", "work": work})
		s.expect("accepted")
	}
	post("trn_first", "refused")
	bind("trn_first")
	post("trn_second", "refused")
	post("trn_first", "accepted")
	if got := s.until("idle"); got[len(got)-1]["work"] != "trn_first" {
		t.Fatalf("the turn is of the work given: %v", got)
	}
	bind("trn_second")
	post("trn_first", "refused")
	post("trn_second", "accepted")
	s.until("idle")
	posts := 0
	for _, job := range s.jobs() {
		if job["op"] == "post" {
			posts++
		}
	}
	if posts != 2 {
		t.Fatalf("a refused post is written nowhere: %v", s.jobs())
	}
}

func TestDeliveriesBeforeAStartAreRefused(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "reply", "id": "r0", "question": "question-1", "outcome": "declined"})
	s.expect("refused")
	s.send(map[string]any{"t": "work", "id": "w0", "work": "trn_1"})
	s.expect("refused")
	s.send(map[string]any{"t": "post", "id": "p0", "work": "trn_1", "content": []any{}})
	s.expect("refused")
	s.send(map[string]any{"t": "answer", "id": "a0", "ask": "ask-1", "content": "", "is_error": false})
	s.expect("refused")
}

// A tool past what one argument of a program carries reaches Claude Code
// whole, through the socket.
func TestAToolPastOneArgumentIsBound(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	big := map[string]any{"name": "huge", "description": strings.Repeat("d", 200<<10), "parameters": map[string]any{}}
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}, "tools": []any{big, filesTool}})
	s.expect("started")
}

func TestAResumeOfASessionTheFolderDoesNotHoldIsGoneThenAFreshStartRuns(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 1, "session": "0b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30", "config": map[string]any{}})
	s.expect("gone")
	s.send(map[string]any{"t": "start", "gen": 2, "config": map[string]any{}})
	if e := s.expect("started"); e["fresh"] != true {
		t.Fatalf("after gone, a fresh start runs in the same driver: %v", e)
	}
	s.send(map[string]any{"t": "start", "gen": 9, "config": map[string]any{}})
	if s.end() != 2 {
		t.Fatal("a second start while a harness runs breaks the protocol")
	}
}

// A resume Claude Code did not open, its absence not proven, is uncertain and
// never gone; a fresh start it did not open was refused.
func TestASessionThatDoesNotOpenIsUncertainWhenItWasToBeResumed(t *testing.T) {
	t.Setenv("FAKE_START", "unopened")
	for session, why := range map[string]string{"0b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30": "uncertain", "": "refused"} {
		s := startDriver(t)
		s.expect("hello")
		start := map[string]any{"t": "start", "gen": 1, "config": map[string]any{}}
		if session != "" {
			start["session"] = session
		}
		s.send(start)
		if status := s.exit(); status != 1 || s.why() != why || strings.Contains(s.output(), "FOLDER-CANARY") || !strings.Contains(s.stderr.String(), "FOLDER-CANARY") {
			t.Fatalf("the start ends %s, its words on the standard error alone: %d %s", why, status, s.output())
		}
	}
}

func TestAResumeNamesThePendingPostsItsTranscriptHolds(t *testing.T) {
	s := startDriver(t)
	session := startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_held", "hello")
	s.until("idle")
	s.end()

	again := startDriverIn(t, s.home)
	again.expect("hello")
	again.send(map[string]any{"t": "start", "gen": 3, "session": session, "config": map[string]any{}, "pending": []any{"stp_held", "stp_never"}})
	started := again.expect("started")
	if started["fresh"] != false || started["session"] != session || fmt.Sprint(started["held"]) != "[stp_held]" {
		t.Fatalf("a resume names the posts the transcript holds, and only those: %v", started)
	}
	// What a resumed harness writes before a post is asked of it: nothing.
	again.send(map[string]any{"t": "work", "id": "w2", "work": "trn_2"})
	if e := again.next(); e["t"] != "accepted" {
		t.Fatalf("the resumed session repeats nothing before its next work: %v", e)
	}
}

func TestTheHarnessesEndEndsTheDriver(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work")
	postText(s, "stp_post", "die now")
	select {
	case status := <-s.done:
		if status != 3 {
			t.Fatalf("the driver ends with the bridge's status: %d", status)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the driver outlived its harness")
	}
	if why := s.why(); why != "ended" {
		t.Fatalf("the holder is told ended: %v", why)
	}
}

func TestACommandTheWireDoesNotReadEndsTheDriver(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	if _, err := s.in.Write([]byte(`{"t":"start","gen":0,"config":{"bypass":true}}` + "\n")); err != nil {
		t.Fatal(err)
	}
	if status := <-s.done; status != 2 {
		t.Fatalf("an unreadable command ends the driver with 2: %d", status)
	}
	if why := s.why(); why != "broken" {
		t.Fatalf("the holder is told broken: %v", why)
	}
}

func TestModelsAreListedWithOrWithoutAStart(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	listed := s.expect("models")
	want := []any{
		map[string]any{"id": "default", "name": "Default", "efforts": []any{"low", "high"}},
		map[string]any{"id": "fake-opus", "name": "Fake Opus", "efforts": []any{"low", "medium", "high", "max"}},
		map[string]any{"id": "fake-haiku", "name": "Fake Haiku", "efforts": []any{}},
	}
	if _, flat := listed["efforts"]; flat || !reflect.DeepEqual(listed["models"], want) {
		t.Fatalf("the harness's listing, each model with the efforts it takes and no other's: %v", listed)
	}
	access := []any{map[string]any{"id": "default", "name": "Default mode"}}
	if !reflect.DeepEqual(listed["access"], access) {
		t.Fatalf("the listing's access is the one choice the driver honours: %v", listed["access"])
	}
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	s.expect("started")
	s.send(map[string]any{"t": "models", "id": "m2"})
	if again := s.expect("models"); fmt.Sprint(again["models"]) != fmt.Sprint(listed["models"]) || !reflect.DeepEqual(again["access"], access) {
		t.Fatalf("a running harness's listing is its start's: %v", again)
	}
}

// A check is ready only on a success with words in it, from the model asked
// for, run with no tool and no server and calling none; each other outcome is
// refused in the driver's words, the program's own after them for an error.
func TestACheckIsReadyOnlyOnItsModelsOwnAnswerWithNoTool(t *testing.T) {
	result := func(but object) object {
		r := checked(nil)["result"].(object)
		for name, value := range but {
			r[name] = value
		}
		return object{"result": r}
	}
	another := object{"model": "claude-fake-haiku-1", "tools": []any{}, "mcp_servers": []any{}}
	for name, c := range map[string]struct {
		outcome object
		want    string
	}{
		"its answer":              {nil, ""},
		"the model as it is run":  {object{"expected": "claude-fake-opus-1[1m]"}, ""},
		"another model":           {object{"expected": "claude-fake-haiku-1"}, "Claude Code answered CYFR's check with another model than the one asked for."},
		"written by another":      {object{"expected": "claude-fake-haiku-1", "init": another}, "Claude Code answered CYFR's check with another model than the one asked for."},
		"no words":                {result(object{"result": " \n"}), "Claude Code answered CYFR's check with nothing."},
		"no result":               {object{"result": nil}, "Claude Code ended CYFR's check without a result."},
		"a tool it could run":     {object{"init": object{"model": "claude-fake-opus-1", "tools": []any{"Bash"}}}, "Claude Code ran CYFR's check with tools it was started without, so the check does not count."},
		"a server":                {object{"init": object{"model": "claude-fake-opus-1", "mcp_servers": []any{object{"name": "mine"}}}}, "Claude Code ran CYFR's check with tools it was started without, so the check does not count."},
		"a tool it called":        {object{"called": []any{"Bash"}}, "Claude Code ran CYFR's check with tools it was started without, so the check does not count."},
		"an error in its answer":  {result(object{"is_error": true, "api_error_status": 529, "result": "PROGRAM-WORDS"}), "Claude Code reported its provider overloaded: PROGRAM-WORDS"},
		"an error of its message": {object{"error": "authentication_failed"}, errorSentence("authentication") + ": OK"},
		"an end that failed":      {result(object{"subtype": "error_max_turns", "result": "", "errors": []any{"PROGRAM-WORDS"}}), "Claude Code reported an error of its provider: PROGRAM-WORDS"},
	} {
		t.Run(name, func(t *testing.T) {
			line, _ := json.Marshal(checked(c.outcome))
			t.Setenv("FAKE_REPLY", string(line))
			s := startDriver(t)
			s.expect("hello")
			s.send(map[string]any{"t": "check", "id": "c1", "model": "fake-opus"})
			e := s.next()
			if want := (map[string]any{"t": "ready", "id": "c1"}); c.want == "" && !reflect.DeepEqual(e, want) {
				t.Fatalf("the check is ready: %v", e)
			}
			if want := (map[string]any{"t": "refused", "id": "c1", "reason": c.want}); c.want != "" && !reflect.DeepEqual(e, want) {
				t.Fatalf("the check is refused %q: %v", c.want, e)
			}
			if job := s.jobs()[0]; job["op"] != "check" || job["model"] != "fake-opus" || job["prompt"] != checkPrompt {
				t.Fatalf("the model asked for is the one the check names: %v", job)
			}
		})
	}
}

// A check is of the model it names, and of the program's default when it
// names none: the bridge answers for no other.
func TestACheckIsOfTheModelItNames(t *testing.T) {
	for _, model := range []string{"fake-opus", "fake-haiku", ""} {
		t.Run(model, func(t *testing.T) {
			t.Setenv("FAKE_CHECK_MODEL", model)
			s := startDriver(t)
			s.expect("hello")
			command := map[string]any{"t": "check", "id": "c1"}
			if model != "" {
				command["model"] = model
			}
			s.send(command)
			s.expect("ready")
		})
	}
}

// A listing, a check or a removal whose bridge asks the person, says nothing
// in time, ends or is killed has no answer, and is refused: a removal as
// uncertain once it may have been asked for, and plainly when it was not.
func TestAJobThatIsNotAnsweredIsRefused(t *testing.T) {
	wasCheck, wasAnswer := checkWait, answerWait
	checkWait, answerWait = 300*time.Millisecond, 300*time.Millisecond
	t.Cleanup(func() { checkWait, answerWait = wasCheck, wasAnswer })
	for reply, uncertain := range map[string]any{
		`{"t":"asked"}`: "uncertain", "silence": "uncertain", "end": "uncertain", "killed": "uncertain", `{"t":"left"}`: "uncertain",
		`{"t":"failed","words":"PROGRAM-WORDS"}`: nil,
	} {
		t.Run(reply, func(t *testing.T) {
			t.Setenv("FAKE_REPLY", reply)
			s := startDriver(t)
			s.expect("hello")
			for _, command := range []map[string]any{{"t": "models", "id": "j"}, {"t": "check", "id": "j"}} {
				s.send(command)
				if e := s.expect("refused"); e["id"] != "j" || e["why"] != nil {
					t.Fatalf("%s: refused plainly: %v", command["t"], e)
				}
			}
			s.send(map[string]any{"t": "forget", "id": "f", "session": "0b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"})
			if e := s.expect("refused"); e["id"] != "f" || e["why"] != uncertain {
				t.Fatalf("a removal is refused %v: %v", uncertain, e)
			}
			if status := s.end(); status != 0 {
				t.Fatalf("the driver goes on until its input ends: %d", status)
			}
		})
	}
}

// A session is forgotten by a bridge of its own, beside the one that runs,
// whose own session is not; the driver closed meanwhile ends that bridge and
// answers nothing.
func TestASessionIsForgottenBesideTheOneThatRuns(t *testing.T) {
	s := startDriver(t)
	running, other := startFresh(s, map[string]any{}), "0b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"
	s.send(map[string]any{"t": "forget", "id": "f1", "session": running})
	if e := s.expect("refused"); e["why"] != nil {
		t.Fatalf("the running session is refused plainly, to be asked again: %v", e)
	}
	s.send(map[string]any{"t": "forget", "id": "f2", "session": other})
	if e := s.expect("forgot"); e["id"] != "f2" || e["session"] != other {
		t.Fatalf("the other is forgotten: %v", e)
	}
	if jobs := s.jobs(); jobs[len(jobs)-1]["op"] != "forget" || jobs[len(jobs)-1]["session"] != other {
		t.Fatalf("the removal is of that session: %v", jobs)
	}
	postText(s, "stp_post", "hello")
	s.until("idle")
	s.end()

	t.Setenv("FAKE_REPLY", "silence")
	closed := startDriver(t)
	closed.expect("hello")
	closed.send(map[string]any{"t": "forget", "id": "stp_unanswered", "session": other})
	for len(closed.jobs()) == 0 {
		time.Sleep(5 * time.Millisecond) // sleep-ok: the condition is the stand-in's own record of the job
	}
	if status := closed.end(); status != 0 || strings.Contains(closed.output(), "stp_unanswered") {
		t.Fatalf("a closed driver answers nothing: %d %s", status, closed.output())
	}
}

// Every job names the person's own Claude Code by its absolute path, whatever
// word the row runs it by, and a command of more than that path runs nothing.
func TestTheBridgeIsGivenThePersonsOwnClaudeCodeAlone(t *testing.T) {
	home := t.TempDir()
	bin := filepath.Join(home, ".local", "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bin, "claude"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("PATH", bin+":/usr/bin:/bin")
	s := startDriverWith(t, home, []string{"claude"})
	s.expect("hello")
	for _, command := range []map[string]any{{"t": "models", "id": "j"}, {"t": "check", "id": "j"}, {"t": "forget", "id": "j", "session": "x"}, {"t": "start", "gen": 0, "config": map[string]any{}}} {
		s.send(command)
		s.next()
	}
	for _, job := range s.jobs() {
		if job["claude"] != filepath.Join(bin, "claude") {
			t.Fatalf("the bridge is given the person's own: %v", job)
		}
	}
	more := startDriverWith(t, home, []string{"claude", "--dangerously-skip-permissions"})
	more.expect("hello")
	more.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if status := more.exit(); status != 1 || more.why() != "unrunnable" || len(more.jobs()) != 4 {
		t.Fatalf("a command of more than its path runs nothing: %d %s", status, more.output())
	}
}

// Whatever ends the bridge, nothing it started is left: its group ends with
// it.
func TestABridgeKilledLeavesNoProcess(t *testing.T) {
	left := filepath.Join(t.TempDir(), "pid")
	was := nodePath
	nodePath = filepath.Join(t.TempDir(), "node")
	t.Cleanup(func() { nodePath = was })
	script := "#!/bin/sh\nsleep 60 >/dev/null 2>&1 & echo $! > " + left + "\nkill -9 $$\n"
	if err := os.WriteFile(nodePath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if status := s.exit(); status != 1 || s.why() != "ended" {
		t.Fatalf("a killed bridge ends the driver: %d %s", status, s.output())
	}
	raw, err := os.ReadFile(left)
	if err != nil {
		t.Fatal(err)
	}
	var pid int
	_, _ = fmt.Sscan(string(raw), &pid)
	// A killed child is reaped by whoever adopts it, which a container's first
	// process may never do: until then it is a zombie, which no longer runs.
	for i := 0; ; i++ {
		stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
		if err != nil || strings.Contains(string(stat), ") Z ") {
			return
		}
		if i == 200 {
			t.Fatal("what the bridge started outlives it")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a process's end, on no event of the test's
	}
}

// openPTY opens a pseudo-terminal pair: the driver's input is its other end.
func openPTY(t *testing.T) (*os.File, *os.File) {
	t.Helper()
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Skipf("no pseudo-terminal here: %v", err)
	}
	if err := unix.IoctlSetPointerInt(int(master.Fd()), unix.TIOCSPTLCK, 0); err != nil {
		t.Fatal(err)
	}
	n, err := unix.IoctlGetInt(int(master.Fd()), unix.TIOCGPTN)
	if err != nil {
		t.Fatal(err)
	}
	slave, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { master.Close(); slave.Close() })
	return master, slave
}

func TestOnATerminalTheHarnessRunsUnchanged(t *testing.T) {
	_, slave := openPTY(t)
	echo, err := exec.LookPath("echo")
	if err != nil {
		t.Skip("no echo here")
	}
	run := func(stdin *os.File) string {
		cmd := exec.Command(os.Args[0], echo, "--model", "unchanged words")
		cmd.Env = append(os.Environ(), driverMainEnv+"=1")
		cmd.Stdin = stdin
		var out bytes.Buffer
		cmd.Stdout = &out
		if err := cmd.Run(); err != nil {
			t.Fatal(err)
		}
		return out.String()
	}
	if got := run(slave); got != "--model unchanged words\n" {
		t.Fatalf("on a terminal the harness's command runs as given: %q", got)
	}
	null, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer null.Close()
	if got := run(null); !strings.HasPrefix(got, `{"t":"hello"`) {
		t.Fatalf("off a terminal it speaks the wire (a positive control): %q", got)
	}
}

// Claude Code's sign-in on a terminal is `claude auth login`.
func TestClaudesSignInIsItsOwnLoginOnTheTerminal(t *testing.T) {
	_, slave := openPTY(t)
	echo, err := exec.LookPath("echo")
	if err != nil {
		t.Skip("no echo here")
	}
	cmd := exec.Command(os.Args[0], echo, brainwire.SignInWord)
	cmd.Env = append(os.Environ(), driverMainEnv+"=1")
	cmd.Stdin = slave
	if out, err := cmd.Output(); err != nil || string(out) != "auth login\n" {
		t.Fatalf("the word runs its login: %v, %q", err, out)
	}
}

// A harness that does not start says why on the driver's standard error
// alone: its command's path may name the folder, and the refusal of a
// listing, and the start's end, carry none of it to the wire.
func TestALaunchThatFailsNamesNoFolderOnTheWire(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	s := startDriverWith(t, home, []string{filepath.Join(home, "FOLDER-CANARY", "no-such-claude")})
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("refused"); e["id"] != "m1" || e["reason"] != "Claude Code did not list its models: it did not start" {
		t.Fatalf("a listing whose harness did not start is refused in the driver's words: %v", e)
	}
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if status := s.end(); status != 1 {
		t.Fatalf("a start whose harness did not start ends the driver: %d", status)
	}
	if strings.Contains(s.output(), "FOLDER-CANARY") {
		t.Fatalf("nothing of the harness's command reaches the wire: %s", s.output())
	}
	if n := strings.Count(s.stderr.String(), "FOLDER-CANARY/no-such-"); n != 4 {
		t.Fatalf("each launch's detail, the command and the system's words on it, is on the driver's standard error (a positive control for the check above): %d in %q", n, s.stderr.String())
	}
}

// A start hands the bridge what it names and no more, a resume as a fresh
// start: the model, the effort, the instructions, the person's packs and the
// native mode of its access, or of the first listed when it names none.
func TestAStartHandsOverWhatItNames(t *testing.T) {
	for name, config := range map[string]map[string]any{
		"access absent":  {"model": "fake-opus", "effort": "high"},
		"access default": {"model": "fake-opus", "effort": "high", "access": "default"},
	} {
		t.Run(name, func(t *testing.T) {
			s := startDriver(t)
			session := startFresh(s, config)
			want := map[string]any{"op": "start", "claude": os.Args[0], "session": session, "resume": false, "model": "fake-opus", "effort": "high",
				"mode": "default", "system": "be brief", "packs": []any{}, "pending": []any{}}
			if got := s.jobs()[0]; !reflect.DeepEqual(got, want) {
				t.Fatalf("the start is\n%v\nnot\n%v", want, got)
			}
			s.end()
			again := startDriverIn(t, s.home)
			again.expect("hello")
			again.send(map[string]any{"t": "start", "gen": 3, "session": session, "config": config, "system": "be thorough", "pending": []any{"stp_p"}})
			again.expect("started")
			want["resume"], want["system"], want["pending"] = true, "be thorough", []any{brainwire.PostUUID("stp_p")}
			if jobs := again.jobs(); !reflect.DeepEqual(jobs[len(jobs)-1], want) {
				t.Fatalf("a resume carries its own instructions:\n%v\nnot\n%v", want, jobs[len(jobs)-1])
			}
		})
	}
}

// A start naming an access the driver does not list, fresh or resuming,
// ends it with 2 before it starts any harness, writing only its ending,
// `unfit`, and saying why on its standard error. The harness's command names nothing here, so
// a start of it would say it did not start, as the listed access's does.
func TestAStartNamingAnAccessTheDriverDoesNotListEndsIt(t *testing.T) {
	session := "3b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"
	for name, start := range map[string]map[string]any{
		"an empty access":        {"t": "start", "gen": 0, "config": map[string]any{"access": ""}},
		"another mode":           {"t": "start", "gen": 0, "config": map[string]any{"access": "bypassPermissions"}},
		"another driver's":       {"t": "start", "gen": 0, "config": map[string]any{"access": "full-access"}},
		"a resume of another":    {"t": "start", "gen": 0, "session": session, "config": map[string]any{"access": "plan"}},
		"a case it does not use": {"t": "start", "gen": 0, "config": map[string]any{"access": "Default"}},
	} {
		s := startDriverWith(t, t.TempDir(), []string{filepath.Join(t.TempDir(), "no-such-harness")})
		s.expect("hello")
		s.send(start)
		if status := s.end(); status != 2 {
			t.Fatalf("%s: the driver ends with 2: %d", name, status)
		}
		var after []map[string]any
		for e := range s.events {
			after = append(after, e)
		}
		if len(after) != 1 || after[0]["t"] != "ending" || after[0]["why"] != "unfit" {
			t.Fatalf("%s: the driver writes only its ending, unfit, after its hello: %v", name, after)
		}
		if got := s.stderr.String(); got != "cyfr-claude-code: the start names an access CYFR does not run Claude Code with\n" {
			t.Fatalf("%s: the driver says why, and starts nothing: %q", name, got)
		}
	}
	s := startDriverWith(t, t.TempDir(), []string{filepath.Join(t.TempDir(), "no-such-harness")})
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{"access": "default"}})
	if status := s.end(); status != 1 || !strings.Contains(s.stderr.String(), "no-such-harness") {
		t.Fatalf("the listed access starts the harness (a positive control): %d %q", status, s.stderr.String())
	}
	if s.why() != "unrunnable" {
		t.Fatalf("a harness that could not be run tells the holder unrunnable: %s", s.output())
	}
}
