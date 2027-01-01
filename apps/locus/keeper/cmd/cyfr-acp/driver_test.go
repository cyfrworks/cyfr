// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/drivers"
	"github.com/cyfr/locus/keeper/internal/drivertest"
	"github.com/cyfr/locus/keeper/internal/toolsock"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// driverMainEnv runs the test binary as the driver it names.
const driverMainEnv = "CYFR_DRIVER_MAIN"

func TestMain(m *testing.M) {
	if os.Getenv(fakeEnv) != "" {
		os.Exit(fakeACP())
	}
	if name := os.Getenv(driverMainEnv); name != "" {
		os.Exit(run(name, os.Args[1:]))
	}
	// Under the race detector a process sleeps a second as it exits, which
	// every stand-in started here would.
	_ = os.Setenv("GORACE", "atexit_sleep_ms=0")
	// A space holds its session's processes alone, and here those the tests
	// start.
	_ = os.Setenv("CYFR_TEST_SPACE", fmt.Sprint(os.Getpid()))
	brainwire.Marked = fmt.Sprintf("CYFR_TEST_SPACE=%d", os.Getpid())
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

var sockets atomic.Int64

// wireSession is one driver under test, speaking the wire over pipes with
// the fake program its harness.
type wireSession struct {
	t      *testing.T
	in     *io.PipeWriter
	events chan map[string]any
	raw    []string
	rawMu  sync.Mutex
	done   chan int
	over   chan struct{}
	stderr *lockedBuffer
	home   string
	d      *driver
	// work is the work last bound.
	work string
}

func startDriver(t *testing.T) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	return startDriverWith(t, antigravity, home)
}

// startDriverWith runs a driver of the profile p in `home`, bound to the
// stand-in as Main binds it to its row's program, its tool socket a name of
// its own, as each space's is its own, each of `set` applied to it before it
// serves.
func startDriverWith(t *testing.T, p *profile, home string, set ...func(*driver)) *wireSession {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	s := &wireSession{t: t, in: inW, events: make(chan map[string]any, 1024), done: make(chan int, 1), over: make(chan struct{}), stderr: &lockedBuffer{}, home: home}
	c := brainwire.NewConn(p.name, outW, s.stderr)
	s.d = newDriver(p, c.Runs(programOf(p), []string{os.Args[0]}, home), c)
	s.d.offerWait = time.Second
	s.d.socketName = filepath.Join(os.TempDir(), fmt.Sprintf("cyfr-acp-test-%d-%d", os.Getpid(), sockets.Add(1)))
	for _, f := range set {
		f(s.d)
	}
	stop := make(chan os.Signal)
	go func() {
		status := brainwire.Serve(c, s.d, inR, stop)
		_ = outW.Close()
		s.done <- status
		close(s.over)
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
	// The driver leaves its session and ends its program before the home it
	// ran in is removed.
	t.Cleanup(func() {
		s.in.Close()
		select {
		case <-s.over:
		case <-time.After(20 * time.Second):
			t.Error("the driver did not end")
		}
	})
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
			s.t.Fatalf("the driver ended: %s", s.stderr.String())
		}
		return e
	case <-time.After(20 * time.Second):
		s.t.Fatalf("no event in time\n%s", drivertest.Stands(s.output(), s.stderr.String(), s.home))
	}
	return nil
}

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

var filesTool = map[string]any{"name": "files", "description": "Read the athanor's files", "parameters": map[string]any{"type": "object"}}
var notesTool = map[string]any{"name": "notes", "description": "Keep notes", "parameters": map[string]any{"type": "object"}}

func startCommand(session string, config map[string]any, tools ...any) map[string]any {
	command := map[string]any{"t": "start", "gen": 3, "config": config, "system": "be brief", "tools": append([]any{}, tools...)}
	if session != "" {
		command["session"] = session
	}
	return command
}

// startFresh reads the driver's hello and starts a new session with CYFR's
// files tool.
func startFresh(s *wireSession, config map[string]any) string {
	s.t.Helper()
	s.expect("hello")
	s.send(startCommand("", config, filesTool))
	started := s.expect("started")
	if started["fresh"] != true || len(started["held"].([]any)) != 0 || started["account"] != nil || !brainwire.IsUUID(started["session"].(string)) {
		s.t.Fatalf("a fresh start answers a new session holding nothing, signed in: %v", started)
	}
	return started["session"].(string)
}

func resumed(s *wireSession, session string, tools ...any) map[string]any {
	s.t.Helper()
	s.expect("hello")
	s.send(startCommand(session, map[string]any{}, tools...))
	return s.next()
}

// bind binds the work a post is to be of, once.
func bind(s *wireSession, work string) {
	s.t.Helper()
	if s.work == work {
		return
	}
	s.work = work
	s.send(map[string]any{"t": "work", "id": "wrk_" + work, "work": work})
	if e := s.expect("accepted"); e["id"] != "wrk_"+work {
		s.t.Fatalf("the work is accepted by its id: %v", e)
	}
}

func postText(s *wireSession, id, turn, text string) {
	s.t.Helper()
	bind(s, turn)
	s.send(map[string]any{"t": "post", "id": id, "work": turn, "content": []any{map[string]any{"type": "text", "text": text}}})
	if e := s.expect("accepted"); e["id"] != id {
		s.t.Fatalf("the post is accepted by its id: %v", e)
	}
}

func saidOf(events []map[string]any) string {
	said := ""
	for _, e := range events {
		if e["t"] == "said" {
			said += e["text"].(string)
		}
	}
	return said
}

func ofType(events []map[string]any, t string) []map[string]any {
	var out []map[string]any
	for _, e := range events {
		if e["t"] == t {
			out = append(out, e)
		}
	}
	return out
}

// sessionGiven is what the fake says the session and the prompt were given
// (its "params" turn).
func sessionGiven(s *wireSession, id string) map[string]any {
	s.t.Helper()
	postText(s, id, "trn_p", "params")
	var given map[string]any
	if err := json.Unmarshal([]byte(saidOf(s.until("idle"))), &given); err != nil {
		s.t.Fatalf("the fake's params reply reads: %v", err)
	}
	return given
}

func TestHelloNamesTheProgramsDriverAndAnUnknownNameIsRefused(t *testing.T) {
	s := startDriver(t)
	hello := s.expect("hello")
	if hello["v"] != float64(brainwire.Version) || hello["driver"] != "cyfr-antigravity" || len(hello["boot"].(string)) != 32 {
		t.Fatalf("hello names the version, the profile's driver and a fresh boot: %v", hello)
	}
	if status := s.end(); status != 0 {
		t.Fatalf("an input that ends ends the driver with 0: %d", status)
	}
	// Off a terminal, a name no profile has ends as every end does, its
	// hello then its ending, unrunnable.
	inR, inW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	outR, outW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	stdin, stdout := os.Stdin, os.Stdout
	os.Stdin, os.Stdout = inR, outW
	status := run("cyfr-acp", []string{"agy"})
	os.Stdin, os.Stdout = stdin, stdout
	_ = outW.Close()
	_ = inW.Close()
	written, _ := io.ReadAll(outR)
	lines := strings.Split(strings.TrimSpace(string(written)), "\n")
	if status != 2 || len(lines) != 2 || lines[1] != `{"t":"ending","why":"unrunnable"}` {
		t.Fatalf("a name no profile has ends with 2, saying unrunnable: %d %q", status, lines)
	}
}

// named is the name CYFR's server took in the session, one that is in no
// source.
func named(opened map[string]any) string {
	name, _ := opened["mcpServers"].([]any)[0].(map[string]any)["name"].(string)
	if !regexp.MustCompile(`^cyfr[0-9a-f]{12}$`).MatchString(name) {
		return "no name of its own: " + name
	}
	return name
}

// A new session names CYFR's server, the stub on the socket, and its first
// prompt leads with the instructions as a text block for the assistant; a resume in a
// second process names it by the session and leads with that start's
// instructions, and the stub's listing there is that start's tools, a set
// changed since.
func TestASessionNamesTheSocketsServerAndAResumeListsTheNewSet(t *testing.T) {
	s := startDriver(t)
	session := startFresh(s, map[string]any{})
	given := sessionGiven(s, "stp_params")
	opened := given["session"].(map[string]any)
	name := named(opened)
	server := []any{map[string]any{"name": name, "command": defaultStub, "args": []any{"--socket", s.d.socketName}, "env": []any{}}}
	cwd, _ := os.Getwd()
	if !reflect.DeepEqual(opened["mcpServers"], server) || opened["cwd"] != cwd || opened["_meta"] != nil || opened["systemPrompt"] != nil {
		t.Fatalf("session/new names CYFR's server alone and the working folder, and no private member: %v", opened)
	}
	handed := func(given map[string]any) string {
		blocks := given["prompt"].(map[string]any)["prompt"].([]any)
		first := blocks[0].(map[string]any)
		if len(blocks) != 2 || first["type"] != "text" || !reflect.DeepEqual(first["annotations"], map[string]any{"audience": []any{"assistant"}}) {
			t.Fatalf("the first prompt leads with the instructions, the assistant's own text: %v", blocks)
		}
		return first["text"].(string)
	}
	if text := handed(given); !strings.HasSuffix(text, "\nbe brief") {
		t.Fatalf("the instructions are the start's: %q", text)
	}
	if blocks := sessionGiven(s, "stp_params_again")["prompt"].(map[string]any)["prompt"].([]any); len(blocks) != 1 {
		t.Fatalf("handed, they lead no later prompt of the process: %v", blocks)
	}
	postText(s, "stp_tools", "trn_1", "tools")
	if said := saidOf(s.until("idle")); said != "listed files" {
		t.Fatalf("the stub lists the start's tools: %q", said)
	}
	s.end()

	r := startDriverWith(t, antigravity, s.home)
	r.expect("hello")
	changed := startCommand(session, map[string]any{}, filesTool, notesTool)
	changed["system"] = "be thorough"
	r.send(changed)
	if e := r.next(); e["t"] != "started" || e["fresh"] != false || e["session"] != session ||
		len(e["held"].([]any)) != 0 || e["account"] != nil {
		t.Fatalf("a resume goes on with the session, holding none: %v", e)
	}
	regiven := sessionGiven(r, "stp_params_2")
	if text := handed(regiven); !strings.HasSuffix(text, "\nbe thorough") {
		t.Fatalf("a resume hands the instructions as they are now: %q", text)
	}
	again := regiven["session"].(map[string]any)
	if named(again) == name {
		t.Fatalf("a resume names CYFR's server by the session, which the new one had no id of: %s", name)
	}
	server[0].(map[string]any)["name"], server[0].(map[string]any)["args"] = named(again), []any{"--socket", r.d.socketName}
	if !reflect.DeepEqual(again["mcpServers"], server) || again["sessionId"] != session {
		t.Fatalf("session/resume names CYFR's server again: %v", again)
	}
	postText(r, "stp_tools_2", "trn_2", "tools")
	if said := saidOf(r.until("idle")); said != "listed files,notes" {
		t.Fatalf("the resumed process's stub lists the resume's changed set: %q", said)
	}
}

// A resume the program refuses is loaded, and one it will not load either is
// gone once its whole listing lacks it. A load that succeeds goes on with
// the session, its replay dropped.
func TestALoadGoesOnOrSaysTheSessionIsGone(t *testing.T) {
	t.Run("gone", func(t *testing.T) {
		s := startDriver(t)
		if e := resumed(s, "8f0e6c0a-0d7e-4b8e-9c1e-6b8b6f0a1d2e", filesTool); e["t"] != "gone" {
			t.Fatalf("a session the program lacks is gone: %v", e)
		}
		s.send(startCommand("", map[string]any{}, filesTool))
		if e := s.expect("started"); e["fresh"] != true {
			t.Fatalf("a fresh start runs after gone: %v", e)
		}
	})
	t.Run("a load goes on", func(t *testing.T) {
		s := startDriver(t)
		session := startFresh(s, map[string]any{})
		s.end()
		t.Setenv("FAKE_RESUME_OTHER", "1")
		r := startDriverWith(t, antigravity, s.home)
		if e := resumed(r, session, filesTool); e["t"] != "started" || e["fresh"] != false || e["session"] != session {
			t.Fatalf("a load goes on with the session: %v", e)
		}
		postText(r, "stp_after_load", "trn_1", "hello")
		got := r.until("idle")
		if saidOf(got) != "ok" || strings.Contains(r.output(), "REPLAYED") || len(ofType(got, "own")) != 0 {
			t.Fatalf("nothing of the load's replay reaches the wire: %v", got)
		}
	})
}

// A resume and a load that fail without saying the session is not there
// leave it to the program's own listing: read to its last page without the
// session it is gone, and anything less, the session listed, a listing
// refused, torn or without end, ends the driver uncertain. A resource not
// found is this session only where its typed data names it: the words that
// name it settle nothing, and data that names another contradicts them. A
// removal reads the same: one gone is forgotten, and any other is refused.
func TestOnlyPositiveEvidenceIsGone(t *testing.T) {
	absent := "8f0e6c0a-0d7e-4b8e-9c1e-6b8b6f0a1d2e"
	for _, c := range []struct {
		name, listing string
		there         bool
		ends          string
	}{
		{"a whole listing without it", "", false, "gone"},
		{"it is listed", "", true, "uncertain"},
		{"a listing refused", "error", false, "uncertain"},
		{"a listing torn", "torn", false, "uncertain"},
		{"a listing without end", "endless", false, "uncertain"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := startDriver(t)
			t.Setenv("FAKE_RESUME_OTHER", "1")
			t.Setenv("FAKE_LOAD_OTHER", "1")
			t.Setenv("FAKE_LISTING", c.listing)
			sessions := [][2]string{{"11111111-0d7e-4b8e-9c1e-6b8b6f0a1d2e", "/a"}, {"22222222-0d7e-4b8e-9c1e-6b8b6f0a1d2e", "/b"}}
			if c.there {
				// In another folder than the driver's.
				sessions = append(sessions, [2]string{absent, "/elsewhere"})
			}
			fakeKeep(s.home, sessions)
			s.expect("hello")
			s.send(startCommand(absent, map[string]any{}, filesTool))
			e := s.next()
			if c.ends == "gone" && e["t"] != "gone" || c.ends != "gone" && (e["t"] != "ending" || e["why"] != c.ends) {
				t.Fatalf("%s: %v, not %s", c.name, e, c.ends)
			}
			if c.ends != "gone" && s.exit() != 1 {
				t.Fatalf("%s: the driver ends with 1", c.name)
			}
			if c.there {
				return
			}
			r := startDriverWith(t, antigravity, s.home)
			r.expect("hello")
			r.send(map[string]any{"t": "forget", "id": "obx_1", "session": absent})
			if e := r.next(); (e["t"] == "forgot") != (c.ends == "gone") {
				t.Fatalf("%s: a removal reads it as a start does: %v", c.name, e)
			}
		})
	}
	for _, c := range []struct {
		name, data string
		there      bool
		ends       string
	}{
		// Listed, so that only the load's typed word can say it is gone.
		{"its typed word", `{"sessionId":"` + absent + `"}`, true, "gone"},
		{"its words alone", ``, true, "uncertain"},
		{"a file's", `{"uri":"file:///a"}`, true, "uncertain"},
		// Not listed, but another is what the program says it lacks.
		{"another's typed word", `{"sessionId":"another"}`, false, "uncertain"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := startDriver(t)
			t.Setenv("FAKE_LOAD_DATA", c.data)
			if c.there {
				t.Setenv("FAKE_LISTS", absent)
			}
			if e := resumed(s, absent, filesTool); c.ends == "gone" && e["t"] != "gone" || c.ends != "gone" && e["why"] != c.ends {
				t.Fatalf("%s: %v, not %s", c.name, e, c.ends)
			}
		})
	}
}

// A post becomes a prompt carrying its uuid in `_meta`, the turn streams
// and is said whole, its usage named by this process's boot and the
// prompt, and `idle` names the post.
func TestAPostIsAPromptWithItsUUIDAndIdleNamesIt(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	given := sessionGiven(s, "stp_post")
	meta := given["prompt"].(map[string]any)["_meta"]
	if !reflect.DeepEqual(meta, map[string]any{"cyfr": map[string]any{"post": brainwire.PostUUID("stp_post")}}) {
		t.Fatalf("the prompt carries the post's uuid: %v", meta)
	}
	postText(s, "stp_hello", "trn_1", "hello")
	got := s.until("idle")
	text := ""
	for _, e := range got {
		if e["gen"] != float64(3) || e["work"] != "trn_1" {
			t.Fatalf("every event of the turn names its gen and its work: %v", e)
		}
		if e["t"] == "text" {
			text += e["delta"].(string)
		}
	}
	if text != "ok" || saidOf(got) != "ok" {
		t.Fatalf("the reply streams and is said whole: %q %q", text, saidOf(got))
	}
	idle := got[len(got)-1]
	if idle["stop"] != "end_turn" || fmt.Sprint(idle["answered"]) != "[stp_hello]" {
		t.Fatalf("idle names the post its prompt carried: %v", idle)
	}
	for _, canary := range []string{stderrCanary, "FAKE-TIER-CANARY", s.home} {
		if strings.Contains(s.output(), canary) {
			t.Fatalf("nothing of the program's standard error, its tier or its folder reaches the wire: %s", canary)
		}
	}
	if !strings.Contains(s.stderr.String(), stderrCanary) {
		t.Fatal("the program's standard error is the driver's (a positive control for the check above)")
	}
}

// A post while a prompt runs is a second prompt, `accepted` once the
// program answered the earlier one; the turn's one idle names both posts.
func TestASteerTheProgramConfirmsIsAcceptedAndIdleNamesBoth(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_first", "trn_1", "slow")
	if e := s.expect("text"); e["delta"] != "Starting. " {
		t.Fatalf("the turn's first part streams: %v", e)
	}
	postText(s, "stp_second", "trn_1", "the steer")
	got := s.until("idle")
	if saidOf(got) != "Starting. Read the steer: the steer" || fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first stp_second]" ||
		got[len(got)-1]["stop"] != "end_turn" {
		t.Fatalf("one native turn, its idle naming both posts: %v", got)
	}
	if usages := ofType(got, "usage"); len(usages) != 1 || usages[0]["accounting"] != "partial" {
		t.Fatalf("the earlier prompt's bare answer carries no usage; the later's does: %v", usages)
	}
}

// A steer the program refuses before it reads it is a plain refusal, which
// may be written again; one it fails in any other way may have been taken,
// and is refused as uncertain. The turn's idle names only the post it took.
func TestASteerTheProgramRefusesIsRefused(t *testing.T) {
	for code, why := range map[string]any{"-32602": nil, "-32603": "uncertain"} {
		t.Setenv("FAKE_STEER_FAIL", code)
		s := startDriver(t)
		startFresh(s, map[string]any{})
		postText(s, "stp_first", "trn_1", "slow")
		s.expect("text")
		s.send(map[string]any{"t": "post", "id": "stp_second", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "the steer"}}})
		got := s.until("idle")
		refused := ofType(got, "refused")
		if len(refused) != 1 || refused[0]["id"] != "stp_second" || refused[0]["why"] != why || fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first]" ||
			strings.Contains(fmt.Sprint(refused), "HARNESS-WORDS") {
			t.Fatalf("%s: the refused steer is not among the turn's posts: %v", code, got)
		}
	}
}

// A program that offers ACP's own place for instructions is handed them
// there, appended to its own, at every start, and no prompt carries them.
func TestInstructionsGoInACPsOwnPlaceWhereOffered(t *testing.T) {
	t.Setenv("FAKE_SYSTEM_PROMPT", "1")
	s := startDriver(t)
	session := startFresh(s, map[string]any{})
	want := map[string]any{"mode": "append", "content": []any{map[string]any{"type": "text", "text": "be brief"}}}
	check := func(given map[string]any) {
		t.Helper()
		if blocks := given["prompt"].(map[string]any)["prompt"].([]any); len(blocks) != 1 || !reflect.DeepEqual(given["session"].(map[string]any)["systemPrompt"], want) {
			t.Fatalf("the session carries the instructions, and the prompt does not: %v", given)
		}
	}
	check(sessionGiven(s, "stp_1"))
	s.end()
	r := startDriverWith(t, antigravity, s.home)
	resumed(r, session, filesTool)
	check(sessionGiven(r, "stp_2"))
}

// CYFR's tools are given only from the version whose own rule keeps them
// apart from a server of the person's: before it, a start with tools ends
// outdated and nothing runs, and one with none runs.
func TestAntigravityTakesToolsFromTheVersionThatKeepsThemApart(t *testing.T) {
	t.Setenv("FAKE_VERSION", "1.5.25")
	s := startDriver(t)
	s.expect("hello")
	s.send(startCommand("", map[string]any{}, filesTool))
	if s.exit() != 1 || s.why() != "outdated" || len(fakeSessions(s.home)) != 0 {
		t.Fatalf("tools at 1.5.25 end the start outdated, before any session: %s", s.output())
	}
	s = startDriver(t)
	s.expect("hello")
	s.send(startCommand("", map[string]any{}))
	if e := s.expect("started"); e["version"] != "1.5.25" {
		t.Fatalf("a start with no tools runs: %v", e)
	}
	if servers := sessionGiven(s, "stp_1")["session"].(map[string]any)["mcpServers"].([]any); len(servers) != 0 {
		t.Fatalf("it is given no server: %v", servers)
	}
}

// A call of CYFR's tool through the socket is an ask, held until its
// answer, and the answer is the call's result.
func TestAnAskIsHeldUntilItsAnswer(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_read", "trn_1", "read it")
	var ask map[string]any
	for _, e := range s.until("ask") {
		ask = e
	}
	if ask["name"] != "files" || !brainwire.IsUUID(ask["ask"].(string)) || ask["work"] != "trn_1" || ask["gen"] != float64(3) ||
		!strings.Contains(s.output(), `"arguments":{"path":"notes.txt","count":12345678901234567890}`) {
		t.Fatalf("an ask names CYFR's tool and the call's arguments whole: %v", ask)
	}
	select {
	case e := <-s.events:
		t.Fatalf("nothing more comes while the ask is held: %v", e)
	case <-time.After(300 * time.Millisecond): // sleep-ok: a held call shows nothing until its answer
	}
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "three lines", "is_error": false})
	if e := s.expect("accepted"); e["id"] != "stp_answer" {
		t.Fatalf("the answer is accepted: %v", e)
	}
	got := s.until("idle")
	if said := saidOf(got); said != `the tool answered "three lines", error false` {
		t.Fatalf("the answer reaches the program as the call's result: %q", said)
	}
	if own := ofType(got, "own"); len(own) != 0 || strings.Contains(s.output(), `"t":"own"`) {
		t.Fatalf("CYFR's call is no own tool: %v", own)
	}
	s.send(map[string]any{"t": "answer", "id": "stp_again", "ask": ask["ask"], "content": "x", "is_error": false})
	if e := s.expect("refused"); e["id"] != "stp_again" {
		t.Fatalf("an answer naming no held ask is refused: %v", e)
	}
}

// Two drivers of one home at once, each its own socket as two spaces have,
// each program's call asked under the same JSON-RPC id: each answer
// reaches its own session alone.
func TestTwoDriversAtOnceEachAnswerTheirOwnSession(t *testing.T) {
	a := startDriver(t)
	b := startDriverWith(t, antigravity, a.home)
	startFresh(a, map[string]any{})
	startFresh(b, map[string]any{})
	postText(a, "stp_a", "trn_a", "read")
	postText(b, "stp_b", "trn_b", "read")
	lastAsk := func(s *wireSession) map[string]any {
		got := s.until("ask")
		return got[len(got)-1]
	}
	askA, askB := lastAsk(a), lastAsk(b)
	a.send(map[string]any{"t": "answer", "id": "stp_cross", "ask": askB["ask"], "content": "x", "is_error": false})
	if e := a.expect("refused"); e["id"] != "stp_cross" {
		t.Fatalf("one driver holds no ask of another's: %v", e)
	}
	b.send(map[string]any{"t": "answer", "id": "stp_answer_b", "ask": askB["ask"], "content": "for b", "is_error": false})
	b.expect("accepted")
	a.send(map[string]any{"t": "answer", "id": "stp_answer_a", "ask": askA["ask"], "content": "for a", "is_error": true})
	a.expect("accepted")
	if said := saidOf(a.until("idle")); said != `the tool answered "for a", error true` {
		t.Fatalf("the first session's call gets its own answer: %q", said)
	}
	if said := saidOf(b.until("idle")); said != `the tool answered "for b", error false` {
		t.Fatalf("the second session's call gets its own answer: %q", said)
	}
}

// A program's model is told the name of CYFR's server ahead of the session's
// words, so every process that goes on with one session gives it the same
// name, and the provider's cache holds; another session's is its own.
func TestAResumedSessionKeepsItsServersName(t *testing.T) {
	for _, p := range []*profile{antigravity, opencode} {
		t.Run(p.title, func(t *testing.T) {
			t.Setenv(fakeEnv, "1")
			if p == opencode {
				t.Setenv("FAKE_OPENCODE", "1")
			}
			names := map[string]string{}
			for range 2 {
				home := t.TempDir()
				t.Setenv("HOME", home)
				opened := func(session string) (string, string) {
					s := startDriverWith(t, p, home)
					s.expect("hello")
					s.send(startCommand(session, map[string]any{}, filesTool))
					session = s.expect("started")["session"].(string)
					name := named(sessionGiven(s, "stp_params")["session"].(map[string]any))
					s.end()
					return session, name
				}
				session, _ := opened("")
				_, first := opened(session)
				if _, second := opened(session); second != first {
					t.Fatalf("each process of a session names CYFR's server alike: %s, then %s", first, second)
				}
				names[session] = first
			}
			if of := slices.Compact(slices.Sorted(maps.Values(names))); len(of) != 2 || strings.HasPrefix(of[0]+of[1], "no name") {
				t.Fatalf("two sessions' servers have two names: %v", names)
			}
		})
	}
}

// The start's bound covers its writing: a program that reads nothing more
// holds a request larger than its input for no longer than that.
func TestAStartTheProgramDoesNotReadEnds(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_SYSTEM_PROMPT", "1")
	t.Setenv("FAKE_DEAF", "1")
	s := startDriverWith(t, antigravity, home, func(d *driver) { d.answerWait = 500 * time.Millisecond })
	s.expect("hello")
	start := startCommand("", map[string]any{})
	start["system"] = strings.Repeat("x", 128<<10)
	s.send(start)
	if status := s.exit(); status != 1 || s.why() != "unanswered" {
		t.Fatalf("the start ends unanswered: %d %s %q", status, s.output(), s.stderr.String())
	}
}

// A stub that never lists CYFR's tools fails the start, saying so on the
// driver's standard error, at the listing's bound.
func TestAStubThatNeverListsFailsTheStart(t *testing.T) {
	for _, c := range []struct {
		p    *profile
		fake string
	}{{antigravity, ""}, {opencode, "1"}} {
		t.Run(c.p.title, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv(fakeEnv, "1")
			t.Setenv("FAKE_OPENCODE", c.fake)
			t.Setenv("FAKE_NO_LIST", "1")
			s := startDriverWith(t, c.p, home, func(d *driver) { d.listWait = 300 * time.Millisecond })
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, filesTool))
			if status := s.exit(); status != 1 || strings.Contains(s.output(), `"started"`) || s.why() != "unanswered" ||
				!strings.Contains(s.stderr.String(), "CYFR's tools did not reach "+c.p.title) {
				t.Fatalf("no listing ends the driver with its words: %d %q", status, s.stderr.String())
			}
		})
	}
}

// The program's own tools are `own`, by the tool's name, or its kind where
// it has none, or an MCP call by its server and tool in a fixed form, never
// by a title, which may carry a folder's path. A call is CYFR's by the
// server it names and nothing else, so a person's server named cyfr, or by
// the name CYFR's begins with, is shown as theirs. What a call runs is its
// detail, from its input and the place it names, never from its title.
func TestOwnToolsAreOwnAndCYFRsCallsAreNot(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_own", "trn_1", "own")
	var seen []string
	details := map[string]any{}
	for _, e := range ofType(s.until("idle"), "own") {
		seen = append(seen, e["name"].(string)+":"+e["phase"].(string))
		if strings.Contains(e["name"].(string), "/home/x") {
			t.Fatalf("no name carries a title's path: %v", e)
		}
		if e["phase"] == "start" {
			details[e["call"].(string)] = e["detail"]
		}
	}
	var want []string
	for _, name := range []string{"view_file", "mcp:mine/reverse_text", "other", "mcp:cyfr/files", "mcp:cyfr0123456789ab/files", "call_mcp_tool", "other", "other"} {
		want = append(want, name+":start", name+":end")
	}
	if !reflect.DeepEqual(seen, want) || strings.Contains(s.output(), "Run m") || strings.Contains(s.output(), "File notes.md") {
		t.Fatalf("each own tool by its name, its kind or its server and tool, and CYFR's own alone not shown: %v", seen)
	}
	if details["call_read"] != "/home/x/notes.md" || details["call_other"] != nil {
		t.Fatalf("a call's start says what its input acts on, and an empty input says nothing: %v", details)
	}
}

// activityHolds reads a stand-in's `activity` turn (fake_test.go) as the wire carries it: each own call starts and
// ends once under one `call`, the twin commands ending in reverse order
// each with its own and starting with what it runs, the edit's change cut
// between characters to a detail's bound, the sub-agent's call one row,
// nothing of its child, nothing of the reasoning, and the reply `reply`,
// the member's own words.
func activityHolds(t *testing.T, s *wireSession, twins [2]string, task, reply string) {
	t.Helper()
	got := s.until("idle")
	calls := map[string][]map[string]any{}
	var ends []string
	for _, e := range ofType(got, "own") {
		call := e["call"].(string)
		calls[call] = append(calls[call], e)
		if e["phase"] == "end" {
			ends = append(ends, call)
		}
	}
	for call, events := range calls {
		if len(events) != 2 || events[0]["phase"] != "start" || events[1]["phase"] != "end" || events[0]["name"] != events[1]["name"] {
			t.Fatalf("each own call starts and ends once under its one call, %q: %v", call, events)
		}
	}
	a, b := calls[twins[0]], calls[twins[1]]
	if len(a) != 2 || len(b) != 2 || a[0]["name"] != b[0]["name"] || a[0]["detail"] != "echo A" || b[0]["detail"] != "echo B" {
		t.Fatalf("the twin commands are two calls of one name, each starting with what it runs: %v %v", a, b)
	}
	if i, j := slices.Index(ends, twins[1]), slices.Index(ends, twins[0]); i < 0 || j < 0 || i > j {
		t.Fatalf("the twins end in the order they ended, each under its own call: %v", ends)
	}
	whole := "big.txt\n+" + fakeBigText
	var change string
	for _, events := range calls {
		if d, _ := events[1]["detail"].(string); strings.HasPrefix(d, "big.txt") {
			change = d
		}
	}
	if len(change) > brainwire.MaxDetailBytes || len(change) < brainwire.MaxDetailBytes-3 || !utf8.ValidString(change) || !strings.HasPrefix(whole, change) {
		t.Fatalf("the edit's change is cut between characters to the detail's bound: %d bytes", len(change))
	}
	if len(calls[task]) != 2 || len(calls) != 4 {
		t.Fatalf("the sub-agent's call is one row, and its child's tool none: %v", calls)
	}
	for _, canary := range []string{"THINK", "CHILD-WORDS", "CHILD-THOUGHT", "CHILD-RAN", "CHILD-CHANGE", "CHILD-RESULT"} {
		if strings.Contains(s.output(), canary) {
			t.Fatalf("nothing of the reasoning nor of the sub-agent's own frames reaches the wire: %s", canary)
		}
	}
	if said := saidOf(got); said != reply {
		t.Fatalf("the reply holds only the member's own words: %q", said)
	}
}

// saidHolds holds a turn's speech: the messages it said are `want`, in
// order, and each streamed, in order, as exactly the text it is said with,
// so a pane shows what its row stores.
func saidHolds(t *testing.T, events []map[string]any, want []string) {
	t.Helper()
	var said []string
	streamed := map[string]string{}
	for _, e := range events {
		switch e["t"] {
		case "text":
			streamed[e["message"].(string)] += e["delta"].(string)
		case "said":
			id, text := e["message"].(string), e["text"].(string)
			if streamed[id] != text {
				t.Fatalf("a message streams as it is said: streamed %q, said %q", streamed[id], text)
			}
			delete(streamed, id)
			said = append(said, text)
		}
	}
	if !reflect.DeepEqual(said, want) {
		t.Fatalf("said %q, want %q", said, want)
	}
}

// Antigravity names no message: its words before its own tool and after it
// are one message, the later words a paragraph of their own.
func TestAntigravitysWordsAroundItsToolAreOneMessageWithABreak(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_around", "trn_1", "around")
	saidHolds(t, s.until("idle"), []string{"Before the tool.\n\nAfter it."})
}

// saidBeforeAsk holds a turn whose words come before a call of CYFR's and
// after it: the words before it are said before the call is asked, so the
// row they store comes before what the call stores, and the words after it
// are a later message under an id of their own, each streamed as it is
// said.
func saidBeforeAsk(t *testing.T, s *wireSession) {
	t.Helper()
	before := s.until("ask")
	saidHolds(t, before, []string{"Before the post."})
	ask := before[len(before)-1]
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "posted", "is_error": false})
	after := s.until("idle")
	saidHolds(t, after, []string{"After it."})
	first, second := ofType(before, "said")[0]["message"], ofType(after, "said")[0]["message"]
	if first == second {
		t.Fatalf("the words after the call are a message of their own: both said under %v", first)
	}
}

// Antigravity names no message: its words before a call of CYFR's are said
// before the call, and those after it are a message of their own.
func TestAntigravitysWordsBeforeACallOfCYFRsAreSaidBeforeIt(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_mid", "trn_1", "midpost")
	saidBeforeAsk(t, s)
}

// A bare line feed between two calls of CYFR's is said of nothing: no
// blank line of Aqua's lands between them, and the words keep their order.
func TestABlankBetweenCallsOfCYFRsIsNotSaid(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_blank", "trn_1", "midblank")
	answer := func(events []map[string]any) {
		ask := events[len(events)-1]
		s.send(map[string]any{"t": "answer", "id": "ans_" + ask["ask"].(string), "ask": ask["ask"], "content": "ok", "is_error": false})
	}
	first := s.until("ask")
	saidHolds(t, first, []string{"Before."})
	answer(first)
	second := s.until("ask")
	if said := ofType(second, "said"); len(said) != 0 {
		t.Fatalf("nothing is said between the calls: %v", said)
	}
	answer(second)
	last := ofType(s.until("idle"), "said")
	if len(last) != 1 || strings.TrimSpace(last[0]["text"].(string)) != "After it." {
		t.Fatalf("the words after the calls are said once, after them: %v", last)
	}
}

func TestAntigravitysActivityIsItsCallsAndOwnWords(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_act", "trn_1", "activity")
	activityHolds(t, s, [2]string{"call_twin_a", "call_twin_b"}, "call_task", "The member said its own words.")
}

// Usage: counts that read are partial, since the program's title request
// is in none; a count left out of a total it is part of is partial naming
// none, never a zero; no usage is
// unavailable; the result ids differ across two processes.
func TestUsageIsPartialOrUnavailableAndItsIDsDifferAcrossProcesses(t *testing.T) {
	s := startDriver(t)
	session := startFresh(s, map[string]any{})
	usageOf := func(s *wireSession, id, words string) map[string]any {
		postText(s, id, "trn_u", words)
		usages := ofType(s.until("idle"), "usage")
		if len(usages) != 1 {
			t.Fatalf("one usage a native turn: %v", usages)
		}
		return usages[0]
	}
	complete := usageOf(s, "stp_1", "hello")
	if complete["accounting"] != "partial" || !reflect.DeepEqual(complete["models"], []any{map[string]any{"model": "fake-neon",
		"counts": map[string]any{"input_tokens": float64(100), "output_tokens": float64(20), "cache_read_tokens": float64(30), "cache_write_tokens": float64(0)}}}) {
		t.Fatalf("the prompt's counts under the session's model, partial: %v", complete)
	}
	if missing := usageOf(s, "stp_2", "missing"); missing["accounting"] != "partial" || len(missing["models"].([]any)) != 0 {
		t.Fatalf("a missing count is partial naming no counts: %v", missing)
	}
	if none := usageOf(s, "stp_3", "nousage"); none["accounting"] != "unavailable" || none["models"] != nil {
		t.Fatalf("no usage is unavailable, never zeros: %v", none)
	}
	first := complete["result"].(string)
	s.end()
	r := startDriverWith(t, antigravity, s.home)
	resumed(r, session, filesTool)
	if again := usageOf(r, "stp_1", "hello"); again["result"] == first || !strings.HasPrefix(first, s.d.c.Boot+"-") {
		t.Fatalf("a result is named by its process's boot and prompt, never again: %v %v", first, again["result"])
	}
}

// Each stop reason maps as the wire takes it, a cancelled turn as one; a
// refusal is an error in the driver's words, and a prompt's JSON-RPC error
// is typed by its code alone, whatever its words say, and says them after
// the driver's kind.
func TestEachStopReasonAndErrorMaps(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	cases := []struct{ words, stop, kind, message string }{
		{"stop:end_turn", "end_turn", "", ""},
		{"stop:max_tokens", "limit", "", ""},
		{"stop:max_turn_requests", "limit", "", ""},
		{"stop:refusal", "error", "invalid_request", "Antigravity refused to go on with the request."},
		{"stop:cancelled", "cancelled", "", ""},
		{"stop:something_new", "error", "provider_error", "Antigravity ended its turn in a way CYFR did not ask for."},
		{"rpcerr:-32000:Authentication required", "error", "authentication",
			"Antigravity's sign-in was refused; sign it in again with Sign in on the Programs page: HARNESS-WORDS Authentication required"},
		{"rpcerr:-32603:RESOURCE_EXHAUSTED: Quota exceeded", "error", "provider_error",
			"Antigravity reported an error of its provider: HARNESS-WORDS RESOURCE_EXHAUSTED: Quota exceeded"},
		{"rpcerr:-32603:Internal error", "error", "provider_error", "Antigravity reported an error of its provider: HARNESS-WORDS Internal error"},
	}
	for i, c := range cases {
		postText(s, fmt.Sprintf("stp_%d", i), "trn_1", c.words)
		got := s.until("idle")
		errs := ofType(got, "error")
		if got[len(got)-1]["stop"] != c.stop || (c.kind == "") != (len(errs) == 0) || (c.kind != "" && (errs[0]["type"] != c.kind || errs[0]["message"] != c.message)) {
			t.Fatalf("%s: stop %s, error %q, %q: %v", c.words, c.stop, c.kind, c.message, got)
		}
	}
}

// Words that look like an error are the member's words: Antigravity ends a
// turn whose model service failed as one that answered, its report a message
// like any other, and no status is read from it.
func TestAnErrorLookingMessageIsAMessage(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "agyfail")
	got := s.until("idle")
	if len(ofType(got, "error")) != 0 || got[len(got)-1]["stop"] != "end_turn" || saidOf(got) != agyFailureText || ofType(got, "usage")[0]["accounting"] != "unavailable" {
		t.Fatalf("the words are said as they came, and the turn ends as it ended: %v", got)
	}
}

// Signed out is the one -32000 shape: the start is `started` signed out,
// the process kept, and each post and listing refused so; another
// failure, even in words naming a sign-in, is no sign-out.
func TestOnlyTheSignedOutCodeReadsSignedOut(t *testing.T) {
	t.Run("signed out", func(t *testing.T) {
		t.Setenv("FAKE_SIGNED_OUT", "1")
		s := startDriver(t)
		s.expect("hello")
		s.send(startCommand("", map[string]any{}, filesTool))
		e := s.expect("started")
		if e["account"] != "signed_out" || e["fresh"] != true || !brainwire.IsUUID(e["session"].(string)) {
			t.Fatalf("a signed-out start says so: %v", e)
		}
		s.send(map[string]any{"t": "post", "id": "stp_post", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "hello"}}})
		if e := s.expect("refused"); e["account"] != "signed_out" || e["reason"] != antigravity.signedOutSentence {
			t.Fatalf("a post is refused as signed out: %v", e)
		}
		s.send(map[string]any{"t": "models", "id": "mdl_1"})
		if e := s.expect("refused"); e["account"] != "signed_out" || e["why"] != nil {
			t.Fatalf("a listing is refused as signed out: %v", e)
		}
		s.send(map[string]any{"t": "forget", "id": "obx_1", "session": brainwire.NewUUID()})
		if e := s.expect("refused"); e["account"] != "signed_out" || e["why"] != nil {
			t.Fatalf("a removal is refused as signed out: %v", e)
		}
	})
	t.Run("another failure", func(t *testing.T) {
		t.Setenv("FAKE_NEW_FAIL", "1")
		s := startDriver(t)
		s.expect("hello")
		s.send(startCommand("", map[string]any{}, filesTool))
		if status := s.exit(); status != 1 || strings.Contains(s.output(), "signed_out") {
			t.Fatalf("another failure ends the driver and says nothing of the account: %d %s", status, s.output())
		}
	})
}

// Antigravity's removal is its own command (agyRemoval), given the session's
// full id, proved by a new server's word that there is no such session:
// the session goes and another stays, one already absent is forgotten, and
// the one that runs is not asked for. Nothing that could be a flag or the
// start of another's id is ever handed to the command.
func TestAntigravitysForgetIsItsOwnCommandProvedByItsServer(t *testing.T) {
	s := startDriver(t)
	first := startFresh(s, map[string]any{})
	s.end()
	o := startDriverWith(t, antigravity, s.home)
	second := startFresh(o, map[string]any{})
	forget := func(id, session string) map[string]any {
		o.send(map[string]any{"t": "forget", "id": id, "session": session})
		return o.next()
	}
	if e := forget("obx_1", second); e["t"] != "refused" || e["why"] != nil {
		t.Fatalf("the session running is not forgotten: %v", e)
	}
	for _, bad := range []string{"--yes", "--keep-recent=0", first[:8], "not-a-session"} {
		if e := forget("obx_2", bad); e["t"] != "refused" || e["why"] != nil || len(fakeSessions(s.home)) != 2 {
			t.Fatalf("%q reaches no command: %v", bad, e)
		}
	}
	for range 2 {
		if e := forget("obx_3", first); e["t"] != "forgot" || e["id"] != "obx_3" || e["session"] != first {
			t.Fatalf("the session is forgotten, and again once absent: %v", e)
		}
		if kept := fakeSessions(s.home); len(kept) != 1 || kept[0][0] != second {
			t.Fatalf("it alone is gone: %v", kept)
		}
	}
	o.end()
	// One neither listed nor plainly absent is not said to be forgotten.
	for env, value := range map[string]string{"FAKE_LOAD_DATA": `{"sessionId":"another"}`, "FAKE_LISTING": "error"} {
		t.Setenv(env, value)
		c := startDriverWith(t, antigravity, s.home)
		c.expect("hello")
		c.send(map[string]any{"t": "forget", "id": "obx_4", "session": first})
		if e := c.next(); e["t"] != "refused" || e["why"] != nil {
			t.Fatalf("%s: its absence is not shown: %v", env, e)
		}
		c.end()
		t.Setenv(env, "")
	}
}

// A removal that did not happen is a plain refusal once the program shows
// the session still there, one whose end is not known is uncertain, and an
// Antigravity before 1.5.19 has none.
func TestAnUnprovenForgetIsNeverForgot(t *testing.T) {
	for _, c := range []struct {
		clean, version string
		why            any
	}{{"skip", "1.5.26", nil}, {"fail", "1.5.26", nil}, {"hang", "1.5.26", "uncertain"}, {"", "1.5.18", "unsupported"}} {
		t.Run(c.clean+c.version, func(t *testing.T) {
			s := startDriver(t)
			fakeKeep(s.home, [][2]string{{"8f0e6c0a-0d7e-4b8e-9c1e-6b8b6f0a1d2e", "/work"}})
			t.Setenv("FAKE_CLEAN", c.clean)
			t.Setenv("FAKE_VERSION", c.version)
			s.end()
			f := startDriverWith(t, antigravity, s.home, func(d *driver) {
				// Only the removal that never ends waits its bound out.
				if c.clean == "hang" {
					d.answerWait = 5 * time.Second
				}
			})
			f.expect("hello")
			f.send(map[string]any{"t": "forget", "id": "obx_1", "session": "8f0e6c0a-0d7e-4b8e-9c1e-6b8b6f0a1d2e"})
			if e := f.next(); e["t"] != "refused" || e["why"] != c.why || len(fakeSessions(s.home)) != 1 {
				t.Fatalf("not forgotten: %v", e)
			}
		})
	}
}

// A driver that ends while a command runs beside its loop ends that
// command's program with it, and answers nothing.
func TestAnEndEndsACommandUnderWay(t *testing.T) {
	s := startDriver(t)
	fakeKeep(s.home, [][2]string{{"8f0e6c0a-0d7e-4b8e-9c1e-6b8b6f0a1d2e", "/work"}})
	t.Setenv("FAKE_CLEAN", "hang")
	s.expect("hello")
	s.send(map[string]any{"t": "forget", "id": "obx_1", "session": "8f0e6c0a-0d7e-4b8e-9c1e-6b8b6f0a1d2e"})
	var pid int
	for deadline := time.Now().Add(20 * time.Second); pid == 0; {
		raw, _ := os.ReadFile(filepath.Join(s.home, "cleaning"))
		if pid, _ = strconv.Atoi(string(raw)); pid != 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the removal never ran")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll for the stand-in's own mark
	}
	began := time.Now()
	if status := s.end(); status != 0 || time.Since(began) > 15*time.Second || strings.Contains(s.output(), "obx_1") {
		t.Fatalf("the driver ends at once and answers nothing: %d after %s, %s", status, time.Since(began), s.output())
	}
	if err := syscall.Kill(pid, 0); !errors.Is(err, syscall.ESRCH) {
		t.Fatalf("the command's process is gone with the driver: %v", err)
	}
}

// A Stop while a prompt runs cancels it in ACP's way before the program is
// asked to end with a TERM.
func TestAStopCancelsBeforeTheTerminate(t *testing.T) {
	t.Setenv("FAKE_HOLD", "1")
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_slow", "trn_1", "slow")
	s.expect("text")
	s.end()
	log, _ := os.ReadFile(filepath.Join(s.home, "fake-acp.log"))
	if !strings.HasSuffix(string(log), "\ncancel\nclose\nterm\n") {
		t.Fatalf("the cancel comes first, then the session's close, then the TERM: %q", log)
	}
}

// A program that never answers the cancel holds the way out no longer than
// its bound, and is not asked to close the session.
func TestAStopWaitsForACancelledTurnNoLongerThanItsBound(t *testing.T) {
	t.Setenv("FAKE_DEAF_CANCEL", "1")
	t.Setenv("FAKE_HOLD", "1")
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	s := startDriverWith(t, antigravity, home)
	startFresh(s, map[string]any{})
	postText(s, "stp_slow", "trn_1", "slow")
	s.expect("text")
	began := time.Now()
	if status := s.end(); status != 0 {
		t.Fatalf("the driver ends with 0: %d", status)
	}
	if took := time.Since(began); took >= time.Duration(lb.StopGraceMs)*time.Millisecond {
		t.Fatalf("the driver took %v to close", took)
	}
	if log, _ := os.ReadFile(filepath.Join(home, "fake-acp.log")); !strings.Contains(string(log), "\ncancel\n") ||
		strings.Contains(string(log), "\nclose\n") {
		t.Fatalf("the turn is cancelled and no session/close is asked: %q", log)
	}
}

// An initialize that offers neither a resume nor a load is refused with the
// driver's words before any session, the holder told unsupported; one of
// the two is enough to go on with a session.
func TestAnInitializeThatDoesNotQualifyIsRefused(t *testing.T) {
	first := startDriver(t)
	session := startFresh(first, map[string]any{})
	first.end()
	for _, env := range []string{"FAKE_NO_RESUME", "FAKE_NO_LOAD"} {
		t.Run(env, func(t *testing.T) {
			t.Setenv(env, "1")
			s := startDriverWith(t, antigravity, first.home)
			if e := resumed(s, session, filesTool); e["t"] != "started" || e["fresh"] != false {
				t.Fatalf("the other goes on with the session: %v", e)
			}
		})
	}
	t.Setenv("FAKE_NO_RESUME", "1")
	t.Setenv("FAKE_NO_LOAD", "1")
	s := startDriver(t)
	s.expect("hello")
	s.send(startCommand("", map[string]any{}, filesTool))
	if status := s.exit(); status != 1 || !strings.Contains(s.stderr.String(), "offers neither to resume nor to load a session") || strings.Contains(s.output(), `"started"`) || s.why() != "unsupported" {
		t.Fatalf("the start is refused with its words: %d %q", status, s.stderr.String())
	}
}

// A profile whose program cannot be run ends the driver unrunnable, though
// its first run may be the print of its configuration: what to check is its
// command, never its servers.
func TestAProgramThatCannotBeRunIsUnrunnable(t *testing.T) {
	for _, p := range []*profile{antigravity, opencode} {
		t.Run(p.title, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			missing := filepath.Join(t.TempDir(), "no-such-program")
			s := startDriverWith(t, p, home, func(d *driver) { d.harnessCommand = d.c.Runs(programOf(p), []string{missing}, home) })
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, filesTool))
			if status := s.exit(); status != 1 || strings.Contains(s.stderr.String(), "MCP servers") {
				t.Fatalf("the start ends, naming no servers: %d %q", status, s.stderr.String())
			}
			if why := s.why(); why != "unrunnable" {
				t.Fatalf("the holder is told unrunnable: %v", why)
			}
		})
	}
}

// An initialize the program answered with a result the driver cannot read
// is no refusal of the program's: the holder is told unreadable.
func TestAnInitializeThatDoesNotReadIsUnreadable(t *testing.T) {
	t.Setenv("FAKE_INIT_UNREADABLE", "1")
	s := startDriver(t)
	s.expect("hello")
	s.send(startCommand("", map[string]any{}, filesTool))
	if status := s.exit(); status != 1 || strings.Contains(s.output(), `"started"`) {
		t.Fatalf("the start ends with 1 and no started: %d %s", status, s.output())
	}
	if why := s.why(); why != "unreadable" {
		t.Fatalf("the holder is told unreadable: %v", why)
	}
}

// Updates of kinds the driver does not use, another session's text and a
// request it has no handler for change nothing on the wire; the request is
// answered method-not-found.
func TestAnUnknownUpdateIsDroppedAndAnUnknownRequestRefused(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_strange", "trn_1", "strange")
	got := s.until("idle")
	for _, e := range got {
		if e["t"] != "text" && e["t"] != "said" && e["t"] != "usage" && e["t"] != "idle" {
			t.Fatalf("nothing but the reply's events: %v", e)
		}
	}
	if saidOf(got) != "fs answered -32601" {
		t.Fatalf("the request is answered method-not-found: %q", saidOf(got))
	}
	for _, canary := range []string{"PLAN-CANARY", "NEW-KIND-CANARY", "THOUGHT-CANARY", "USER-CANARY", "OTHER-SESSION-CANARY"} {
		if strings.Contains(s.output(), canary) {
			t.Fatalf("a dropped update reached the wire: %s", canary)
		}
	}
}

// A start's model and effort are set as the session's config options, and
// its access's mode where the session's differs, each only where the option
// as it then stands lists it: a model or effort it does not list is never
// asked for, and it and an access not listed each end the driver unfit.
func TestAStartSetsItsConfigOptionsAndRefusesWhatIsNotOffered(t *testing.T) {
	t.Setenv("FAKE_MODE", "plan")
	s := startDriver(t)
	startFresh(s, map[string]any{"model": "fake-flash", "effort": "low", "access": "full-access"})
	set := sessionGiven(s, "stp_params")["set"]
	want := []any{map[string]any{"configId": "model", "value": "fake-flash"}, map[string]any{"configId": "thought_level", "value": "low"},
		map[string]any{"configId": "mode", "value": "default"}}
	if !reflect.DeepEqual(set, want) {
		t.Fatalf("the model, the effort and the access's mode are set in order: %v", set)
	}
	postText(s, "stp_1", "trn_1", "hello")
	if usages := ofType(s.until("idle"), "usage"); usages[0]["models"].([]any)[0].(map[string]any)["model"] != "fake-flash" {
		t.Fatalf("usage is counted under the model set: %v", usages)
	}
	for name, config := range map[string]map[string]any{
		"model":  {"model": "fake-none"},
		"effort": {"effort": "beyond"},
		// Offered by the first model alone.
		"dependent effort": {"model": "fake-flash", "effort": "high"},
		"access":           {"access": "read-only"},
	} {
		t.Run(name, func(t *testing.T) {
			s := startDriver(t)
			s.expect("hello")
			s.send(startCommand("", config, filesTool))
			if status := s.exit(); status == 0 || s.why() != "unfit" || strings.Contains(s.output(), `"started"`) {
				t.Fatalf("a start the program cannot honour ends the driver unfit: %d %q", status, s.stderr.String())
			}
			log, _ := os.ReadFile(filepath.Join(s.home, "fake-acp.log"))
			for _, value := range []string{"fake-none", "beyond", "high", "read-only"} {
				if strings.Contains(string(log), "="+value+"\n") {
					t.Fatalf("a choice not offered is never sent: %q", log)
				}
			}
		})
	}
}

// toolsOf are n tools whose compact {name, description, parameters}
// together take exactly total bytes, as Antigravity counts a list, each
// description filled with fill, ASCII, repeated.
func toolsOf(t *testing.T, n, total int, fill string) []any {
	t.Helper()
	tools := make([]any, 0, n)
	for i := range n {
		name := fmt.Sprintf("tool%d", i)
		size := total / n
		if i == n-1 {
			size = total - (n-1)*(total/n)
		}
		bare, err := json.Marshal(brainwire.Tool{Name: name, Parameters: json.RawMessage(`{"type":"object"}`)})
		if err != nil || size < len(bare) || size-len(bare) > brainwire.MaxToolsBytes {
			t.Fatalf("no tool %s of %d bytes: %v", name, size, err)
		}
		pad := size - len(bare)
		tools = append(tools, map[string]any{"name": name, "description": strings.Repeat(fill, pad/len(fill)+1)[:pad], "parameters": map[string]any{"type": "object"}})
	}
	return tools
}

// Antigravity drops whole tools from a list past its budget and says
// nothing, so a start whose tools sum past what is declared of it ends the
// driver with too_many_tools before the program runs, and a list at the
// budget starts. `<`, `>` and `&` count one byte each, as Antigravity
// counts them, never the six of an HTML escape.
func TestAToolListPastAntigravitysBudgetEndsTheStart(t *testing.T) {
	// A list of four is its tools, two brackets and three commas.
	budget := antigravity.tools.MaxBytes - 5
	for _, fill := range []string{"x", "<>&x"} {
		t.Run(fill, func(t *testing.T) {
			s := startDriver(t)
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, toolsOf(t, 4, budget+1, fill)...))
			if why := s.why(); why != "too_many_tools" {
				t.Fatalf("a list past the budget ends too_many_tools: %v", why)
			}
			if status := s.exit(); status != 2 || strings.Contains(s.output(), `"started"`) {
				t.Fatalf("it ends the driver with 2 before anything starts: %d %q", status, s.stderr.String())
			}

			s = startDriver(t)
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, toolsOf(t, 4, budget, fill)...))
			if started := s.expect("started"); started["fresh"] != true {
				t.Fatalf("a list at the budget starts: %v", started)
			}
		})
	}
}

// A start is `started` only once the program's own settings show every
// option asked for: one it answers with its settings as they were, or that a
// later one undid, ends the start unfit, as does an access whose mode the
// program does not offer.
func TestAStartIsStartedOnlyAsTheProgramConfirmsIt(t *testing.T) {
	for _, c := range []struct{ env, value, mode string }{
		{"FAKE_STUCK", "mode", "auto"}, {"FAKE_STUCK", "model", ""}, {"FAKE_STUCK", "thought_level", ""}, {"FAKE_NO_MODE", "1", ""},
	} {
		t.Run(c.env+" "+c.value, func(t *testing.T) {
			t.Setenv(c.env, c.value)
			t.Setenv("FAKE_MODE", c.mode)
			s := startDriver(t)
			s.expect("hello")
			s.send(startCommand("", map[string]any{"model": "fake-flash", "effort": "low", "access": "full-access"}, filesTool))
			if e := s.next(); e["t"] != "ending" || e["why"] != "unfit" {
				t.Fatalf("a setting the program did not make starts nothing: %v", e)
			}
		})
	}
	// Choosing an effort puts this program in another mode: the mode, asked
	// for after it, is what the session then has.
	t.Setenv("FAKE_UNDOES", "mode")
	s := startDriver(t)
	startFresh(s, map[string]any{"effort": "low"})
	if set := fmt.Sprint(sessionGiven(s, "stp_1")["set"]); set != "[map[configId:thought_level value:low] map[configId:mode value:default]]" {
		t.Fatalf("the mode a setting undid is asked for again: %s", set)
	}
	s.end()
	t.Setenv("FAKE_UNDOES", "")
	t.Setenv("FAKE_DRIFTS", "1")
	d := startDriver(t)
	startFresh(d, map[string]any{})
	if set := fmt.Sprint(sessionGiven(d, "stp_1")["set"]); set != "[map[configId:mode value:default]]" {
		t.Fatalf("a mode the program says it left before the start was answered is asked for again: %s", set)
	}
}

// Antigravity's models are those a session of its own offers, each with the
// thinking levels it offers once selected, all by its own option's values,
// so that a start can ask for any of them. The session made to list them is
// gone, by the program's own removal, before the listing answers, and one
// that is not is no listing.
func TestAntigravitysModelsAreItsSessionsChoices(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	want := []any{map[string]any{"id": "fake-neon", "name": "Fake-neon", "efforts": []any{"low", "medium", "high", "xhigh"}},
		map[string]any{"id": "fake-flash", "name": "Fake-flash", "efforts": []any{"low", "medium"}}}
	list := func(id string, kept int) {
		t.Helper()
		s.send(map[string]any{"t": "models", "id": id})
		listing := s.expect("models")
		if !reflect.DeepEqual(listing["models"], want) || listing["default"] != nil ||
			!reflect.DeepEqual(listing["access"], []any{map[string]any{"id": "full-access", "name": "Default"}}) {
			t.Fatalf("the listing names each model, its levels and the access by its mode: %v", listing)
		}
		if made := fakeSessions(s.home); len(made) != kept {
			t.Fatalf("the listing's session is gone: %v", made)
		}
	}
	list("mdl_1", 0)
	s.send(startCommand("", map[string]any{"model": "fake-flash", "effort": "medium"}, filesTool))
	s.expect("started")
	list("mdl_2", 1)
	postText(s, "stp_1", "trn_1", "hello")
	if usages := ofType(s.until("idle"), "usage"); usages[0]["models"].([]any)[0].(map[string]any)["model"] != "fake-flash" {
		t.Fatalf("the running session keeps its model: %v", usages)
	}
	s.end()
	t.Setenv("FAKE_CLEAN", "skip")
	k := startDriverWith(t, antigravity, s.home)
	k.expect("hello")
	k.send(map[string]any{"t": "models", "id": "mdl_3"})
	if e := k.expect("refused"); e["why"] != "uncertain" {
		t.Fatalf("a listing whose session stays says so: %v", e)
	}
	k.end()
	// The start of an id could be another session's.
	t.Setenv("FAKE_CLEAN", "")
	t.Setenv("FAKE_SHORT_ID", "00112233")
	p := startDriver(t)
	p.expect("hello")
	p.send(map[string]any{"t": "models", "id": "mdl_6"})
	if e := p.expect("refused"); e["why"] != "uncertain" || len(fakeSessions(p.home)) != 1 {
		t.Fatalf("no command is run on what is no full id, and the session may still be there: %v", e)
	}
	p.end()
	t.Setenv("FAKE_VERSION", "1.5.18")
	o := startDriver(t)
	o.expect("hello")
	o.send(map[string]any{"t": "models", "id": "mdl_4"})
	if e := o.expect("refused"); e["why"] != "unsupported" || len(fakeSessions(o.home)) != 0 {
		t.Fatalf("a version that removes no session is given none to list by: %v", e)
	}
	o.send(startCommand("", map[string]any{}))
	o.expect("started")
	o.send(map[string]any{"t": "models", "id": "mdl_5"})
	if e := o.expect("models"); !reflect.DeepEqual(e["models"].([]any)[0], want[0]) || len(fakeSessions(o.home)) != 1 {
		t.Fatalf("while one runs, its own choices are listed: %v", e)
	}
}

// A post is taken of the work bound last and no other, on every program: one
// of another work, or before any is bound, is refused and written nowhere.
func TestAPostIsOfTheWorkBound(t *testing.T) {
	for _, p := range []*profile{antigravity, opencode, grok} {
		t.Run(p.title, func(t *testing.T) {
			if p == opencode {
				t.Setenv("FAKE_OPENCODE", "1")
			}
			if p == grok {
				t.Setenv("FAKE_GROK", "1")
			}
			s := startDriver(t)
			s.end()
			s = startDriverWith(t, p, s.home)
			s.expect("hello")
			s.send(map[string]any{"t": "start", "gen": 1, "config": map[string]any{}, "tools": []any{}})
			s.expect("started")
			post := func(id, work, text string) map[string]any {
				t.Helper()
				s.send(map[string]any{"t": "post", "id": id, "work": work, "content": []any{map[string]any{"type": "text", "text": text}}})
				return s.next()
			}
			if e := post("stp_0", "trn_first", "hello"); e["t"] != "refused" || e["why"] != nil {
				t.Fatalf("a post of no work bound is refused: %v", e)
			}
			bind(s, "trn_first")
			if e := post("stp_1", "trn_second", "hello"); e["t"] != "refused" || e["why"] != nil {
				t.Fatalf("a post of another work is refused: %v", e)
			}
			if e := post("stp_2", "trn_first", "hello"); e["t"] != "accepted" {
				t.Fatalf("a post of the work bound is taken: %v", e)
			}
			got := s.until("idle")
			if last := got[len(got)-1]; last["work"] != "trn_first" || fmt.Sprint(last["answered"]) != "[stp_2]" {
				t.Fatalf("the turn is its own work's: %v", last)
			}
		})
	}
}

// Each message of a prompt's is said whole under its own messageId when
// the next begins, and the last at the prompt's answer.
func TestEachMessageIsSaidUnderItsOwnID(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_twice", "trn_1", "twice")
	var said []string
	for _, e := range ofType(s.until("idle"), "said") {
		said = append(said, e["message"].(string)+"="+e["text"].(string))
	}
	if !reflect.DeepEqual(said, []string{"m1=One.", "m2=Two."}) {
		t.Fatalf("each message is said under its id: %v", said)
	}
}

// A post during the running prompt while CYFR holds a call of its tools is
// `later` at once and writes nothing, even where the program steers: its
// confirmation could wait on the ask's answer, which the holder writes only
// after the post's. The ask's answer written next is accepted and reaches
// the program.
func TestAPostWhileAnAskIsHeldIsLater(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_read", "trn_1", "read it")
	got := s.until("ask")
	ask := got[len(got)-1]
	s.send(map[string]any{"t": "post", "id": "stp_mid", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "hello"}}})
	if e := s.expect("later"); e["id"] != "stp_mid" {
		t.Fatalf("a post while an ask is held is later: %v", e)
	}
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "three lines", "is_error": false})
	if e := s.expect("accepted"); e["id"] != "stp_answer" {
		t.Fatalf("the ask's answer is accepted next: %v", e)
	}
	got = s.until("idle")
	if said := saidOf(got); said != `the tool answered "three lines", error false` ||
		fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_read]" {
		t.Fatalf("the answer reaches the program and nothing of the later post was written: %q %v", said, got[len(got)-1])
	}
}

// askDirectly calls CYFR's tool on the driver's socket as the stub does,
// and hands back its result once answered.
func askDirectly(s *wireSession, arguments string) chan toolsock.Result {
	answered := make(chan toolsock.Result, 1)
	go func() {
		var result toolsock.Result
		if err := toolsock.Ask(s.d.socketName, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(arguments)}, &result); err != nil {
			result = toolsock.Result{Text: "ask failed: " + err.Error()}
		}
		answered <- result
	}()
	return answered
}

// A call still held when the session closes is answered an error, and its
// connection closed.
func TestAHeldCallIsAnsweredAnErrorOnClose(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	bind(s, "trn_1")
	answered := askDirectly(s, `{"path":"notes.txt"}`)
	s.expect("ask")
	s.end()
	select {
	case result := <-answered:
		if !strings.Contains(result.Text, "closed the session") || !result.IsError {
			t.Fatalf("the held call is answered an error: %v", result)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the held call was never answered")
	}
}

// A call whose arguments are no object, or whose ask would pass one line
// of the wire, is answered an error at once, and no ask is shown.
func TestACallCYFRCannotShowIsAnsweredAnErrorAtOnce(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	big, _ := json.Marshal(map[string]any{"text": strings.Repeat("x", brainwire.MaxLineBytes)})
	for arguments, words := range map[string]string{
		`[1,2]`:     "CYFR takes a call's arguments as one object.",
		string(big): "This call's arguments are past what CYFR takes in one call; make it smaller.",
	} {
		select {
		case result := <-askDirectly(s, arguments):
			if result.Text != words || !result.IsError {
				t.Fatalf("the call is answered an error in the driver's words: %v", result)
			}
		case <-time.After(20 * time.Second):
			t.Fatal("the call was held")
		}
	}
	postText(s, "stp_after", "trn_1", "hello")
	if asks := ofType(s.until("idle"), "ask"); len(asks) != 0 || strings.Contains(s.output(), `"t":"ask"`) {
		t.Fatalf("no ask is shown: %v", asks)
	}
}

// A steer written before a call of CYFR's reaches the socket, and confirmed
// only after: the ask is on the wire at once, after the words said before
// it and before the post's answer, so neither waits on the other; the
// confirmation then comes, and the ask's answer reaches the program.
func TestAnAskAfterASteerIsShownBeforeTheSteersAnswer(t *testing.T) {
	t.Setenv("FAKE_CONFIRM_LATE", "1")
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_first", "trn_1", "callsteer")
	s.expect("text")
	s.send(map[string]any{"t": "post", "id": "stp_steer", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "the steer"}}})
	if said := s.expect("said"); said["text"] != "Starting. " {
		t.Fatalf("the words before the call are said before it: %v", said)
	}
	ask := s.expect("ask")
	if e := s.expect("accepted"); e["id"] != "stp_steer" {
		t.Fatalf("the steer is confirmed after the ask: %v", e)
	}
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "for a", "is_error": false})
	s.expect("accepted")
	got := s.until("idle")
	if saidOf(got) != `Read the steer: the steer; the tool answered "for a"` || fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first stp_steer]" {
		t.Fatalf("the answer reaches the program and the turn names both posts: %v", got)
	}
}

// A steer while a call of the program's is open, before it reaches the
// socket: Antigravity answers the earlier prompt at once with the counts
// so far, which are counted, and the turn goes on with the call.
func TestASteerWhileACallIsOpenCountsTheEarlierPrompt(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_first", "trn_1", "callsteer")
	s.expect("text")
	s.send(map[string]any{"t": "post", "id": "stp_steer", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "the steer"}}})
	// The call reaches the socket and the earlier prompt is answered side by
	// side, so the ask, the steer's answer and the earlier prompt's usage come
	// in any order but the driver's: the steer's `accepted` before that
	// usage. All three are read before any is judged.
	var before []map[string]any
	for len(ofType(before, "ask")) == 0 || len(ofType(before, "accepted")) == 0 || len(ofType(before, "usage")) == 0 {
		before = append(before, s.next())
	}
	ask := ofType(before, "ask")[0]
	usages := ofType(before, "usage")
	if accepted := ofType(before, "accepted"); len(accepted) != 1 || accepted[0]["id"] != "stp_steer" || len(usages) != 1 ||
		!reflect.DeepEqual(usages[0]["models"], []any{map[string]any{"model": "fake-neon", "counts": map[string]any{
			"input_tokens": float64(98), "output_tokens": float64(9), "cache_read_tokens": float64(3), "cache_write_tokens": float64(0)}}}) {
		t.Fatalf("the steer is accepted and the earlier prompt's counts so far are counted: %v", before)
	}
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask["ask"], "content": "for a", "is_error": false})
	s.expect("accepted")
	got := s.until("idle")
	later := ofType(got, "usage")
	if len(later) != 1 || later[0]["result"] == usages[0]["result"] || fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first stp_steer]" ||
		saidOf(before) != "Starting. " || saidOf(got) != `Read the steer: the steer; the tool answered "for a"` {
		t.Fatalf("the turn goes on to the later prompt's own counts, its words before the call said before it: %v %v", before, got)
	}
}

// A session/new answer naming no session id CYFR can name is no sign-in:
// the start ends with its words.
func TestASessionWithNoIDIsNotSignedIn(t *testing.T) {
	t.Setenv("FAKE_BAD_SESSION", "1")
	s := startDriver(t)
	s.expect("hello")
	s.send(startCommand("", map[string]any{}, filesTool))
	if status := s.exit(); status != 1 || strings.Contains(s.output(), "signed_in") || !strings.Contains(s.stderr.String(), "started no session") {
		t.Fatalf("the start ends with its words: %d %q", status, s.stderr.String())
	}
}

// A listing the driver could not hand its client does not qualify the
// start: its tools did not reach the program.
func TestAListingNotHandedDoesNotStart(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_NO_LIST", "1")
	// A listing past what the socket holds, which a client that never reads
	// cannot be handed, and past Antigravity's budget: the profile is held
	// to none here, so the start reaches its listing.
	unbudgeted := *antigravity
	unbudgeted.tools = drivers.Tools{}
	s := startDriverWith(t, &unbudgeted, home, func(d *driver) { d.listWait = 300 * time.Millisecond })
	s.expect("hello")
	big := map[string]any{"name": "big", "description": strings.Repeat("d", 900_000), "parameters": map[string]any{"type": "object"}}
	s.send(startCommand("", map[string]any{}, big))
	var conn net.Conn
	for deadline := time.Now().Add(10 * time.Second); conn == nil && time.Now().Before(deadline); {
		if c, err := net.Dial("unix", s.d.socketName); err == nil {
			conn = c
		}
	}
	if conn == nil {
		t.Fatal("the socket was never bound")
	}
	defer conn.Close()
	_, _ = conn.Write([]byte(`{"op":"list"}` + "\n"))
	if status := s.exit(); status != 1 || strings.Contains(s.output(), `"started"`) {
		t.Fatalf("the start ends without its tools reaching the program: %d %q", status, s.stderr.String())
	}
}

// A call of the program's own is shown while it runs, its start at once, its
// end when it ends: its own command, and a person's server named cyfr
// through its own call_mcp_tool.
func TestAnOwnToolIsShownWhileItRuns(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_running", "trn_1", "running")
	var seen []string
	for _, e := range s.until("idle") {
		switch e["t"] {
		case "own":
			seen = append(seen, e["name"].(string)+":"+e["phase"].(string))
		case "text":
			if e["delta"] == "running. " {
				seen = append(seen, "text")
			}
		}
	}
	want := []string{"run_command:start", "mcp:cyfr/files:start", "text", "run_command:end", "mcp:cyfr/files:end"}
	if !reflect.DeepEqual(seen, want) {
		t.Fatalf("each own tool starts while it runs and ends when it ends: %v", seen)
	}
}

// inLoop runs f in the driver's own loop, as its socket's requests are run,
// and answers what f answers: a look at what the driver holds.
func inLoop[T any](s *wireSession, f func(d *driver) T) T {
	answered := make(chan T, 1)
	s.d.inbox <- func() error {
		answered <- f(s.d)
		return nil
	}
	return <-answered
}

// held is how many tool calls the driver holds.
func held(d *driver) int { return len(d.own) }

// What the driver holds of a turn's tool calls does not grow through it: a
// call is dropped when it ends, and the turn's end drops the rest.
func TestNothingOfATurnsCallsIsHeldAfterThem(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_many", "trn_1", "many")
	for e := s.next(); e["t"] != "text" || e["delta"] != "calls done. "; e = s.next() {
	}
	if n := inLoop(s, held); n != 0 {
		t.Fatalf("no ended call is held mid-turn: %d", n)
	}
	s.until("idle")
	postText(s, "stp_read", "trn_2", "read it")
	ask := s.until("ask")
	s.send(map[string]any{"t": "answer", "id": "stp_answer", "ask": ask[len(ask)-1]["ask"], "content": "x", "is_error": false})
	s.until("idle")
	if n := inLoop(s, held); n != 0 {
		t.Fatalf("nothing is held after the turn: %d", n)
	}
}

// A call still open when the session closes is shown as the program's own
// before the driver ends: each, shown running, ends.
func TestAHeldCallIsShownAtAStop(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_hang", "trn_1", "hang")
	var seen []string
	for e := s.next(); e["t"] != "text" || e["delta"] != "hanging. "; e = s.next() {
		if e["t"] == "own" {
			seen = append(seen, e["name"].(string)+":"+e["phase"].(string))
		}
	}
	_ = s.in.Close()
	for e := range s.events {
		if e["t"] == "own" {
			seen = append(seen, e["name"].(string)+":"+e["phase"].(string))
		}
	}
	s.exit()
	if want := []string{"execute:start", "other:start", "execute:end", "other:end"}; !reflect.DeepEqual(seen, want) {
		t.Fatalf("every call that ran is shown before the driver ends: %v", seen)
	}
}
