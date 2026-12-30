// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// page serves text at a TCP address to whoever connects, and readPage
// prints what one serves; door is a brain driver's tool socket, which lists
// one tool of the given name, and knock prints the names it lists.
func page(address, text string) int {
	ln, err := net.Listen("tcp", address)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	for {
		conn, err := ln.Accept()
		if err != nil {
			return 1
		}
		_, _ = io.WriteString(conn, text)
		conn.Close()
	}
}

func readPage(address string) int {
	conn, err := net.DialTimeout("tcp", address, 2*time.Second)
	if err != nil {
		fmt.Println("unreachable")
		return 1
	}
	text, _ := io.ReadAll(conn)
	fmt.Println(string(text))
	return 0
}

func door(tool string) int {
	ln, err := toolsock.Listen(toolsock.Name)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	for {
		conn, err := toolsock.Accept(ln)
		if err != nil {
			return 1
		}
		if _, err := toolsock.ReadRequest(conn); err != nil {
			_ = conn.Close()
			continue
		}
		_ = toolsock.WriteAnswer(conn, toolsock.Listing{Tools: []brainwire.Tool{{Name: tool}}})
	}
}

func knock() int {
	var got toolsock.Listing
	if err := toolsock.Ask(toolsock.Name, toolsock.Request{Op: "list"}, &got); err != nil {
		fmt.Println("shut")
		return 1
	}
	for _, tool := range got.Tools {
		fmt.Println(tool.Name)
	}
	return 0
}

// dig makes a folder in a folder from dir on, a file in each, until the
// machine refuses the program a longer path, and prints how long it came.
func dig(dir string) int {
	long := len(dir)
	err := os.Chdir(dir)
	for _, name := range []string{strings.Repeat("d", 200), "d"} {
		for err == nil && long < 16<<10 {
			if err = os.Mkdir(name, 0o700); err == nil {
				err = os.Chdir(name)
			}
			if err == nil {
				long += 1 + len(name)
				err = os.WriteFile("f", nil, 0o600)
			}
		}
		if !errors.Is(err, unix.ENAMETOOLONG) {
			break
		}
		err = nil
	}
	fmt.Println(long)
	return 0
}

// wait becomes argv once there is no file at path.
func wait(path string, argv []string) int {
	for {
		if _, err := os.Stat(path); err != nil {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	fmt.Fprintln(os.Stderr, unix.Exec(argv[0], argv[1:], os.Environ()))
	return 1
}

// holdHelpers has every helper that works on a person's disk wait, once it
// runs, until goOn: a removal of as many files as a test wants. A keeper that
// waits for one half a minute fails the test.
func (k *keeper) holdHelpers(t *testing.T) (goOn func()) {
	t.Helper()
	hold := filepath.Join(filepath.Dir(k.helper), "hold")
	if err := os.WriteFile(hold, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	k.s.homeHelper = []string{k.helper, "wait", hold, k.s.self, "cyfr-locus", "home"}
	over := time.AfterFunc(30*time.Second, func() {
		t.Error("the keeper waits for a helper that is not done")
		_ = os.Remove(hold)
	})
	goOn = func() { over.Stop(); _ = os.Remove(hold) }
	t.Cleanup(goOn)
	return goOn
}

// heldHelper waits until one helper of uid waits, another than not.
func heldHelper(t *testing.T, uid, not int) (pid int) {
	t.Helper()
	eventually(t, fmt.Sprintf("one helper of uid %d's to wait", uid), func() bool {
		got := running(t, uid, "\x00wait\x00")
		if len(got) > 1 {
			t.Fatalf("%d helpers work on uid %d's disk at once", len(got), uid)
		}
		if len(got) == 1 {
			pid = got[0]
		}
		return len(got) == 1 && pid != not
	})
	return pid
}

// people is a kept keeper with two people, each with a disk: one with two
// programs' homes, the other with one.
type people struct {
	*keeper
	one, two, other string
	held            []map[string]any
	log             *syncBuffer
}

const (
	oneUID   = testKeptFirst
	otherUID = testKeptFirst + 1
)

func twoPeople(t *testing.T) *people {
	t.Helper()
	k := keptKeeper(t)
	boundAt(t, 256<<20)
	k.share("ath_one", "vlt_one", "vlt_two")
	log := &syncBuffer{}
	k.s.log = logx.NewWriter(io.MultiWriter(os.Stderr, log), "cyfr-locus", false)
	p := &people{keeper: k, log: log, one: k.keptPath("vlt_one"), two: k.keptPath("vlt_two"), other: k.keptPath("vlt_other")}
	for i, h := range []struct {
		path string
		uid  int
	}{{p.one, oneUID}, {p.two, oneUID}, {p.other, otherUID}} {
		if made := k.homeRequest(t, protocol.TypeHomeMake, "m"+strconv.Itoa(i), h.path, h.uid); made["type"] != protocol.TypeHomeMade {
			t.Fatalf("home_make %s: %v", h.path, made)
		}
	}
	return p
}

// losses counts how often the keeper's log says that the process that holds
// a network ended before the sessions in it.
func (p *people) losses() int {
	return strings.Count(p.log.String(), "the process that holds its sessions' network ended")
}

// answer reads the keeper's channel until the line match takes, keeping the
// others for the next ask. A keeper that sends nothing for a minute never says
// it.
func (p *people) answer(t *testing.T, what string, match func(map[string]any) bool) map[string]any {
	t.Helper()
	for i, m := range p.held {
		if match(m) {
			p.held = append(p.held[:i], p.held[i+1:]...)
			return m
		}
	}
	for {
		said := make(chan []byte, 1)
		go func() {
			line, _, _ := p.channel.Next()
			said <- bytes.Clone(line)
		}()
		var m map[string]any
		select {
		case line := <-said:
			if err := json.Unmarshal(line, &m); err != nil {
				t.Fatalf("waiting for the keeper to say %s it sent %q: %v", what, line, err)
			}
		case <-time.After(time.Minute):
			t.Fatalf("the keeper never said %s", what)
		}
		if match(m) {
			return m
		}
		p.held = append(p.held, m)
	}
}

// placed places what req names, and handleSpawn then asks for it.
func (p *people) placed(t *testing.T, req *protocol.Request) {
	t.Helper()
	p.ask(t, req)
	p.given(t, req)
}

// ask asks for the place req names, and given waits until it has room.
func (p *people) ask(t *testing.T, req *protocol.Request) {
	t.Helper()
	p.s.handle(p.c, parsed(t, `{"v":18,"type":"place","id":"`+req.Place+`","kind":"`+p.kind()+`","athanor":"`+p.athanorOf(req.Home)+`"}`))
}

func (p *people) given(t *testing.T, req *protocol.Request) {
	t.Helper()
	m := p.answer(t, "that "+req.Place+" is placed", func(m map[string]any) bool { return m["id"] == req.Place })
	if m["type"] != protocol.TypePlaced {
		t.Fatalf("place %s answered %v", req.Place, m)
	}
}

func (p *people) handleSpawn(t *testing.T, req *protocol.Request) {
	t.Helper()
	p.placed(t, req)
	p.s.handleSpawn(p.c, req)
}

// talk is one open session: a shell that runs what it is told.
type talk struct {
	p     *people
	id    string
	rc    *relayConn
	asked int
	read  int
}

// request is the spawn of a session in the home at path.
func (p *people) request(t *testing.T, id, path string, hosts ...string) *protocol.Request {
	t.Helper()
	message := map[string]any{
		"v": protocol.Version, "type": protocol.TypeSpawn, "id": id, "place": id, "pool": "runner",
		"argv": []string{"/bin/sh"}, "env": map[string]string{}, "shared": true,
		"attach":    map[string]string{"path": p.attach, "token": testToken},
		"home_mode": protocol.HomeKept, "home": filepath.Base(path),
	}
	if len(hosts) > 0 {
		message["hosts"] = hosts
	}
	line, err := json.Marshal(message)
	if err != nil {
		t.Fatal(err)
	}
	return parsed(t, string(line))
}

// open starts a session in the home at path.
func (p *people) open(t *testing.T, id, path string, hosts ...string) *talk {
	t.Helper()
	p.handleSpawn(t, p.request(t, id, path, hosts...))
	return p.opened(t, id)
}

// opened is the session of the spawn asked for as id.
func (p *people) opened(t *testing.T, id string) *talk {
	t.Helper()
	m := p.answer(t, "that "+id+" was spawned", func(m map[string]any) bool { return m["id"] == id && m["type"] != protocol.TypePlaced })
	if m["type"] != protocol.TypeSpawned {
		t.Fatalf("the session %s answered %v", id, m)
	}
	return &talk{p: p, id: m["spawn_id"].(string), rc: p.accept(t)}
}

// do runs a command in the session and answers what it wrote.
func (c *talk) do(t *testing.T, format string, args ...any) string {
	t.Helper()
	c.asked++
	mark := "@@" + strconv.Itoa(c.asked) + "\n"
	c.rc.send(t, frame.StreamStdin, []byte(fmt.Sprintf(format, args...)+"\nprintf '"+strings.TrimSpace(mark)+"\\n'\n"))
	var out string
	c.rc.readUntil(t, func() bool {
		said := string(c.rc.got[frame.StreamStdout])[c.read:]
		before, _, ok := strings.Cut(said, mark)
		if ok {
			out, c.read = before, c.read+len(before)+len(mark)
		}
		return ok
	})
	if c.rc.eof {
		t.Fatalf("the session ended at %q, having written %q to its stderr", fmt.Sprintf(format, args...), c.rc.got[frame.StreamStderr])
	}
	return strings.TrimSpace(out)
}

// serve has the session serve text on a port of 127.0.0.1.
func (c *talk) serve(t *testing.T, port int, text string) {
	t.Helper()
	c.do(t, "%[1]s page 127.0.0.1:%[2]d %[3]s </dev/null >/dev/null 2>&1 &\nuntil %[1]s read 127.0.0.1:%[2]d; do sleep 0.02; done", c.p.helper, port, text)
}

func (c *talk) reads(t *testing.T, port int) string {
	t.Helper()
	return c.do(t, "%s read 127.0.0.1:%d", c.p.helper, port)
}

func (c *talk) file(t *testing.T, path string) string {
	t.Helper()
	return c.do(t, "cat %s 2>/dev/null || echo absent", path)
}

// end releases the session and waits until the keeper has.
func (c *talk) end(t *testing.T) {
	t.Helper()
	c.p.release(t, c.id)
	c.ended(t)
}

// ended waits until the keeper released the session, taking what its
// relay still carries.
func (c *talk) ended(t *testing.T) map[string]any {
	t.Helper()
	c.rc.readUntil(t, func() bool { return false })
	exit := c.p.answer(t, c.id+"'s exit", func(m map[string]any) bool { return m["type"] == protocol.TypeExited && m["spawn_id"] == c.id })
	c.p.answer(t, c.id+"'s release", func(m map[string]any) bool { return m["type"] == protocol.TypeReleased && m["spawn_id"] == c.id })
	return exit
}

// holders are the processes that hold a network of the person's of uid.
func holders(t *testing.T, uid int) []int {
	t.Helper()
	return running(t, uid, "cyfr-locus\x00stage\x00hold\x00")
}

// running are the processes of uid whose command line has words in it.
func running(t *testing.T, uid int, words string) []int {
	t.Helper()
	var out []int
	for _, comm := range []string{"exe", "cyfr-locus-test"} {
		for _, pid := range pidsOf(t, uid, comm) {
			cmdline, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(pid), "cmdline"))
			if err == nil && strings.Contains(string(cmdline), words) {
				out = append(out, pid)
			}
		}
	}
	return out
}

func (p *people) holder(t *testing.T, uid int) int {
	t.Helper()
	got := holders(t, uid)
	if len(got) != 1 {
		t.Fatalf("uid %d's networks are held by %v, want one process", uid, got)
	}
	return got[0]
}

// folders are those of temporary files on the disk of the home at path.
func folders(t *testing.T, path string) []string {
	t.Helper()
	var out []string
	entries, err := os.ReadDir(filepath.Join(filepath.Dir(filepath.Dir(path)), home.SharedDir))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	for _, e := range entries {
		out = append(out, "folder "+e.Name())
	}
	return out
}

// left is what stands of what people's sessions share but for their
// temporary files: the processes that hold their networks, the routes the
// guard still has and the groups in the role's work.
func (p *people) left(t *testing.T) []string {
	t.Helper()
	var out []string
	for _, uid := range []int{oneUID, otherUID} {
		for _, pid := range holders(t, uid) {
			out = append(out, "holder "+strconv.Itoa(pid))
		}
	}
	p.guard.mu.Lock()
	for id := range p.guard.routes {
		out = append(out, "route "+id)
	}
	p.guard.mu.Unlock()
	groups, err := os.ReadDir(p.c.role.groups.Dir())
	if err != nil {
		t.Fatal(err)
	}
	for _, g := range groups {
		if g.IsDir() && g.Name() != filepath.Base(p.c.role.groups.Machines().Dir()) {
			out = append(out, "group "+g.Name())
		}
	}
	return out
}

// nothingLeft is that, with nobody's session open, and waits for their
// temporary files to go, which no session's end does.
func (p *people) nothingLeft(t *testing.T) {
	t.Helper()
	if left := p.left(t); len(left) > 0 {
		t.Fatalf("with nobody's session open there is still %q", left)
	}
	eventually(t, "people's temporary files to go", func() bool { return len(folders(t, p.one))+len(folders(t, p.other)) == 0 })
}

// starter runs what it is given on a thread of its own that starts processes
// as the keeper's do: without new privileges, and alive as long as the test,
// since the end of the thread that started a process ends it.
func starter(t *testing.T) func(func()) {
	t.Helper()
	work, over := make(chan func()), make(chan struct{})
	go func() {
		defer close(over)
		runtime.LockOSThread()
		_ = unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)
		for f := range work {
			f()
		}
	}()
	t.Cleanup(func() { close(work); <-over })
	return func(f func()) { work <- f }
}

// Two sessions of one person are on one computer: the page one serves
// the other reads at the same address, and the file one leaves in /tmp or
// /var/tmp the other finds. Another person has neither, nor the port in use.
// Each still lists its own processes alone, and their numbers are far apart,
// so what each names by process number in the one /tmp does not meet.
func TestTwoSessionsOfOnePersonShareAPageAndATemporaryFile(t *testing.T) {
	p := twoPeople(t)
	a, b, other := p.open(t, "a", p.one), p.open(t, "b", p.two), p.open(t, "o", p.other)

	a.serve(t, 8123, "hers")
	a.do(t, "echo note > /tmp/note; echo long > /var/tmp/note")
	if got := b.reads(t, 8123); got != "hers" {
		t.Errorf("her other session reads her page as %q", got)
	}
	if got := b.file(t, "/tmp/note") + b.file(t, "/var/tmp/note"); got != "notelong" {
		t.Errorf("her other session reads her temporary files as %q", got)
	}
	// The threads of a session's first process take numbers too, so two that
	// started from one place would meet now and then only.
	one, _ := strconv.Atoi(a.do(t, "echo $$"))
	two, _ := strconv.Atoi(b.do(t, "echo $$"))
	if one == 0 || two < one+400 {
		t.Errorf("the two sessions' shells are numbered %d and %d", one, two)
	}
	if got := b.do(t, "cat /proc/[0-9]*/cmdline | tr '\\0' ' '"); strings.Contains(got, "page") {
		t.Errorf("her other session lists the first's processes: %q", got)
	}
	for _, dir := range []string{"/tmp", "/var/tmp"} {
		if got := b.do(t, "grep ' %s ' /proc/self/mountinfo", dir); !strings.Contains(got, "nosuid") || !strings.Contains(got, "nodev") {
			t.Errorf("%s is mounted %q, without nosuid or nodev", dir, got)
		}
	}

	if got := other.reads(t, 8123) + other.file(t, "/tmp/note") + other.file(t, "/var/tmp/note"); got != "unreachableabsentabsent" {
		t.Errorf("another person has of it %q", got)
	}
	other.serve(t, 8123, "theirs")
	if got := b.reads(t, 8123); got != "hers" {
		t.Errorf("once another person serves on the same port, her page reads %q", got)
	}
	for _, c := range []*talk{a, b, other} {
		c.end(t)
	}
	p.nothingLeft(t)
}

// The door to CYFR's tools opens for its own session alone: another of
// the same person, on the same network, finds none there and can have its
// own, and each reaches the one of its own session.
func TestASessionsDoorToItsToolsIsShutToThePersonsOthers(t *testing.T) {
	p := twoPeople(t)
	a, b := p.open(t, "a", p.one), p.open(t, "b", p.two)
	open := "%[1]s door %[2]s </dev/null >/dev/null 2>&1 &\nuntil %[1]s knock; do sleep 0.02; done"
	if got := a.do(t, open, p.helper, "first"); !strings.HasSuffix(got, "first") {
		t.Fatalf("a session's own door: %q", got)
	}
	if got := b.do(t, "%s knock", p.helper); got != "shut" {
		t.Errorf("another session of the person's found a door open: %q", got)
	}
	if got := b.do(t, open, p.helper, "second"); !strings.HasSuffix(got, "second") {
		t.Errorf("the other's own door: %q", got)
	}
	if got := a.do(t, "%s knock", p.helper); got != "first" {
		t.Errorf("the first's door once the other has one: %q", got)
	}
}

// A program with named hosts keeps a network and temporary files of its own,
// held to those hosts: it reaches nothing of the person's others, nor they
// of it.
func TestAProgramWithNamedHostsSharesNothing(t *testing.T) {
	before := lookupHost
	t.Cleanup(func() { lookupHost = before })
	lookupHost = func(context.Context, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("192.0.2.10")}, nil
	}
	p := twoPeople(t)
	a, named := p.open(t, "a", p.one), p.open(t, "n", p.two, "api.example.com")
	a.serve(t, 8123, "open")
	a.do(t, "echo note > /tmp/note")
	if got := named.reads(t, 8123) + named.file(t, "/tmp/note"); got != "unreachableabsent" {
		t.Errorf("a program with named hosts has of the others %q", got)
	}
	named.serve(t, 8124, "named")
	if got := a.reads(t, 8124); got != "unreachable" {
		t.Errorf("another session reads the page of a program with named hosts: %q", got)
	}
	var reaches []string
	for _, c := range p.guard.taken() {
		if c.op == guard.TypeAdmit {
			reaches = append(reaches, c.reach+fmt.Sprint(c.hosts))
		}
	}
	if got := strings.Join(reaches, " "); got != "island[] hosts[{api.example.com [192.0.2.10]}]" {
		t.Errorf("the guard was asked for %q", got)
	}
	named.end(t)
	a.end(t)
	p.nothingLeft(t)
}

// What a person's sessions share lasts from the first one's start to
// the last one's end, whoever began it: the first's end leaves the others
// the network and every temporary file, its own among them, and the last's
// leaves nothing, so the next begins with an empty /tmp.
func TestWhatIsSharedLastsUntilTheLastSessionEnds(t *testing.T) {
	p := twoPeople(t)
	a, b := p.open(t, "a", p.one), p.open(t, "b", p.two)
	a.do(t, "echo first > /tmp/first; mkdir -p /tmp/deep/er; chmod 0 /tmp/deep")
	b.serve(t, 8123, "second")
	a.end(t)
	if got := b.file(t, "/tmp/first") + b.reads(t, 8123); got != "firstsecond" {
		t.Errorf("after the first session's end the other has %q", got)
	}
	c := p.open(t, "c", p.one)
	if got := c.file(t, "/tmp/first") + c.reads(t, 8123); got != "firstsecond" {
		t.Errorf("one that joins the other has %q", got)
	}
	b.end(t)
	if got := c.file(t, "/tmp/first"); got != "first" {
		t.Errorf("after the second's end the one left reads %q", got)
	}
	c.end(t)
	p.nothingLeft(t)
	d := p.open(t, "d", p.one)
	if got := d.file(t, "/tmp/first") + d.do(t, "ls -d /tmp/deep 2>/dev/null || echo absent"); got != "absentabsent" {
		t.Errorf("the next session begins with %q", got)
	}
	d.end(t)
	p.nothingLeft(t)
	if got := p.losses(); got != 0 {
		t.Errorf("the log calls the ordinary end of what is shared a loss %d times:\n%s", got, p.log)
	}
}

// A session whose program waits shares as one at work does. Where the pool is
// full its place goes to the person's own next start: the session still open
// keeps the network and the files, and the one that starts is among them.
// The last to end may be one that waits, and it leaves nothing.
func TestASessionThatWaitsSharesUntilItGivesItsPlace(t *testing.T) {
	p := twoPeople(t)
	p.s.ledger = admission.New(2*(admission.Allowance(admission.Session)+admission.RelayBytes), false)
	waits := func(place string) {
		t.Helper()
		p.s.handle(p.c, parsed(t, `{"v":18,"type":"rest","place":"`+place+`","rests":true}`))
	}
	a, b := p.open(t, "a", p.one), p.open(t, "b", p.two)
	a.serve(t, 8123, "waiting")
	a.do(t, "echo note > /tmp/note")
	waits("a")
	if got := b.reads(t, 8123) + b.file(t, "/tmp/note"); got != "waitingnote" {
		t.Errorf("of a session that waits the other has %q", got)
	}

	// The two hold their starts' room again from now, however long that took.
	p.s.mu.Lock()
	for _, place := range []string{"a", "b"} {
		p.s.ledger.Spawned(p.c.places[place].entry, now())
	}
	p.s.mu.Unlock()
	next := p.request(t, "c", p.one)
	p.ask(t, next)
	if m := p.answer(t, "who gives way", func(m map[string]any) bool { return m["type"] == "give_way" || m["id"] == "c" }); m["place"] != "a" {
		t.Fatalf("a start with no room beside one that waits: the role was sent %v", m)
	}
	b.serve(t, 8124, "working")
	a.end(t)
	p.given(t, next)
	p.s.handleSpawn(p.c, next)
	c := p.opened(t, "c")
	if got := c.reads(t, 8124) + c.file(t, "/tmp/note") + c.reads(t, 8123); got != "workingnoteunreachable" {
		t.Errorf("the start in its place has of the others %q", got)
	}
	b.end(t)
	waits("c")
	c.end(t)
	p.nothingLeft(t)
}

// The process that holds the network ends by itself: every session in
// it goes on with all it shared, and the next to start shares another, with
// the ones after it.
func TestSessionsGoOnWithoutTheHolderOfTheirNetwork(t *testing.T) {
	p := twoPeople(t)
	a, b := p.open(t, "a", p.one), p.open(t, "b", p.two)
	a.serve(t, 8123, "old")
	a.do(t, "echo old > /tmp/note")
	if err := unix.Kill(p.holder(t, oneUID), unix.SIGKILL); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); len(holders(t, oneUID)) > 0 && time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
	}
	// The keeper has taken its end once it starts no more in that network.
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		p.s.mu.Lock()
		gone := p.s.shared[oneUID] == nil
		p.s.mu.Unlock()
		if gone {
			break
		}
	}
	if got := b.reads(t, 8123) + b.file(t, "/tmp/note"); got != "oldold" {
		t.Errorf("without its holder the two share %q", got)
	}
	c := p.open(t, "c", p.one)
	c.serve(t, 8123, "new")
	d := p.open(t, "d", p.two)
	if got := d.reads(t, 8123) + d.file(t, "/tmp/note"); got != "newabsent" {
		t.Errorf("the ones that started after it share %q", got)
	}
	if got := b.reads(t, 8123); got != "old" {
		t.Errorf("the ones before it read %q", got)
	}
	for _, talk := range []*talk{a, b, c, d} {
		talk.end(t)
	}
	p.nothingLeft(t)
	if got := p.losses(); got != 1 {
		t.Errorf("the log says the holder's end %d times:\n%s", got, p.log)
	}
}

// A holder that does not answer holds up its own person's next start alone:
// another person's session starts, and what is open is worked with,
// while it is stopped; once it goes on, the start it held up is made.
func TestASlowHolderHoldsUpItsOwnPersonAlone(t *testing.T) {
	p := twoPeople(t)
	a := p.open(t, "a", p.one)
	holder := p.holder(t, oneUID)
	if err := unix.Kill(holder, unix.SIGSTOP); err != nil {
		t.Fatal(err)
	}
	req := p.request(t, "b", p.two)
	p.placed(t, req)
	started := make(chan struct{})
	starter(t)(func() { p.s.handleSpawn(p.c, req); close(started) })
	time.Sleep(200 * time.Millisecond) // sleep-ok: the start has reached the stopped holder; one that has not only makes the test weaker
	began := time.Now()
	other := p.open(t, "o", p.other)
	if got := a.do(t, "echo on") + other.do(t, "echo on"); got != "onon" {
		t.Errorf("the open sessions answer %q", got)
	}
	if took := time.Since(began); took > stageTimeout/2 {
		t.Errorf("another person's start took %v while one holder was stopped", took)
	}
	select {
	case <-started:
		t.Error("the start asked of the stopped holder ended before it went on")
	default:
	}
	if err := unix.Kill(holder, unix.SIGCONT); err != nil {
		t.Fatal(err)
	}
	b := p.opened(t, "b")
	for _, c := range []*talk{a, b, other} {
		c.end(t)
	}
	p.nothingLeft(t)
}

// A holder that never answers is given up within the start's bound: that
// start is refused, what is open goes on, and the next start is made, in
// another network.
func TestAStuckHolderIsGivenUp(t *testing.T) {
	before := stageTimeout
	stageTimeout = time.Second
	t.Cleanup(func() { stageTimeout = before })
	p := twoPeople(t)
	a := p.open(t, "a", p.one)
	a.do(t, "echo old > /tmp/note")
	if err := unix.Kill(p.holder(t, oneUID), unix.SIGSTOP); err != nil {
		t.Fatal(err)
	}
	p.handleSpawn(t, p.request(t, "b", p.two))
	refused := p.answer(t, "b's refusal", func(m map[string]any) bool { return m["id"] == "b" && m["type"] == protocol.TypeError })
	p.answer(t, "b's release", func(m map[string]any) bool {
		return m["type"] == protocol.TypeReleased && m["spawn_id"] == refused["spawn_id"]
	})
	if got := a.file(t, "/tmp/note"); got != "old" {
		t.Errorf("the open session reads its file as %q", got)
	}
	c := p.open(t, "c", p.two)
	if got := c.file(t, "/tmp/note"); got != "absent" {
		t.Errorf("the next one, in another network, reads %q", got)
	}
	a.end(t)
	c.end(t)
	p.nothingLeft(t)
}

// The end of the guard's connection ends every session routed over it,
// one just starting among them, and the next start has a network of the new
// connection's.
func TestTheGuardsLossEndsWhatIsSharedAndTheNextStartMakesAnother(t *testing.T) {
	p := twoPeople(t)
	a, b := p.open(t, "a", p.one), p.open(t, "b", p.two)
	holder := p.holder(t, oneUID)
	if err := unix.Kill(holder, unix.SIGSTOP); err != nil {
		t.Fatal(err)
	}
	req := p.request(t, "c", p.one)
	p.placed(t, req)
	starter(t)(func() { p.s.handleSpawn(p.c, req) })
	time.Sleep(200 * time.Millisecond) // sleep-ok: the start has reached the stopped holder; one that has not is refused as well
	p.s.guardLost(1)
	p.guard.mu.Lock()
	p.guard.conn = 2
	p.guard.mu.Unlock()
	next := p.open(t, "d", p.two)
	if err := unix.Kill(holder, unix.SIGCONT); err != nil {
		t.Fatal(err)
	}
	for _, c := range []*talk{a, b} {
		if exit := c.ended(t); exit["signal"] != "SIGKILL" {
			t.Errorf("a session routed over the lost connection exited %v", exit)
		}
	}
	if m := p.answer(t, "c's refusal", func(m map[string]any) bool { return m["id"] == "c" && m["type"] == protocol.TypeError }); m["code"] != protocol.CodeGuardUnavailable {
		t.Errorf("a start in the lost network answered %v", m)
	}
	next.serve(t, 8123, "next")
	if got := next.reads(t, 8123); got != "next" {
		t.Errorf("the next session reads %q", got)
	}
	next.end(t)
	p.waitLeft(t)
}

// waitLeft waits until nothing shared is left: a start refused is retired
// on its own goroutine.
func (p *people) waitLeft(t *testing.T) {
	t.Helper()
	// The lost connection's routes are the guard's own to withdraw.
	p.guard.mu.Lock()
	for id, r := range p.guard.routes {
		r.stop()
		delete(p.guard.routes, id)
	}
	p.guard.mu.Unlock()
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		left := p.left(t)
		if len(left) == 0 {
			p.nothingLeft(t)
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("with nobody's session open there is still %q", left)
		}
	}
}

// A network the guard refuses refuses the start it was made for and leaves
// nothing, and a start that waited for it has another made.
func TestANetworkThatIsNotMadeLeavesNothing(t *testing.T) {
	p := twoPeople(t)
	asked, goOn := make(chan struct{}), make(chan struct{})
	p.guard.refuse, p.guard.before = true, func(string) { close(asked); <-goOn }
	a, b := p.request(t, "a", p.one), p.request(t, "b", p.two)
	p.placed(t, a)
	starter(t)(func() { p.s.handleSpawn(p.c, a) })
	<-asked
	p.guard.mu.Lock()
	p.guard.refuse, p.guard.before = false, nil
	p.guard.mu.Unlock()
	p.placed(t, b)
	starter(t)(func() { p.s.handleSpawn(p.c, b) })
	time.Sleep(200 * time.Millisecond) // sleep-ok: b waits for a's network; one that comes later only makes the test weaker
	close(goOn)
	refused := p.answer(t, "a's refusal", func(m map[string]any) bool { return m["id"] == "a" && m["type"] == protocol.TypeError })
	p.answer(t, "a's release", func(m map[string]any) bool {
		return m["type"] == protocol.TypeReleased && m["spawn_id"] == refused["spawn_id"]
	})
	p.opened(t, "b").end(t)
	p.nothingLeft(t)
}

// A session that starts while the last one's network is being removed
// has one of its own at once, whole, and keeps it.
func TestAStartDuringTheRemovalOfWhatWasSharedHasItsOwn(t *testing.T) {
	p := twoPeople(t)
	// The person's other work, which shares nothing, keeps their uid live, so
	// no start waits for its retirement.
	alone := p.request(t, "alone", p.two)
	alone.Shared = false
	p.handleSpawn(t, alone)
	other := p.opened(t, "alone")
	a := p.open(t, "a", p.one)
	a.do(t, "echo old > /tmp/note")

	removing, goOn := make(chan struct{}), make(chan struct{})
	p.guard.mu.Lock()
	p.guard.beforeClear = func(string) { close(removing); <-goOn }
	p.guard.mu.Unlock()
	p.release(t, a.id)
	a.rc.readUntil(t, func() bool { return false })
	<-removing
	b := p.open(t, "b", p.one)
	if got := b.file(t, "/tmp/note"); got != "absent" {
		t.Errorf("the new session reads the old one's file as %q", got)
	}
	b.do(t, "echo new > /tmp/note")
	b.serve(t, 8123, "new")
	p.guard.mu.Lock()
	p.guard.beforeClear = nil
	p.guard.mu.Unlock()
	close(goOn)
	a.ended(t)
	if got := b.file(t, "/tmp/note") + b.reads(t, 8123); got != "newnew" {
		t.Errorf("once the old one's is removed the new session has %q", got)
	}
	b.end(t)
	other.end(t)
	p.nothingLeft(t)
}

// Sessions that start at the moment another ends all work, each writing
// and reading a file and a page of its own, whether the one that ends is the
// last or not, and the last leaves nothing.
func TestSessionsThatStartAndEndAtTheSameMoment(t *testing.T) {
	p := twoPeople(t)
	alone := p.request(t, "alone", p.two)
	alone.Shared = false
	p.handleSpawn(t, alone)
	other := p.opened(t, "alone")
	// Every relay is read to its end as it comes.
	go func() {
		for {
			conn, err := p.ln.Accept()
			if err != nil {
				return
			}
			go func() { _, _ = io.Copy(io.Discard, conn); conn.Close() }()
		}
	}()
	starts := []func(func()){starter(t), starter(t)}
	begin := func(lanes, lane, round int) {
		id := fmt.Sprintf("r%d-%d-%d", lanes, lane, round)
		port := 9000 + 200*lanes + 100*lane + round
		req := p.request(t, id, []string{p.one, p.two}[lane])
		req.Argv = []string{"/bin/sh", "-c", fmt.Sprintf(`echo %[1]s > /tmp/%[1]s && test "$(cat /tmp/%[1]s)" = %[1]s || exit 3
%[2]s page 127.0.0.1:%[3]d %[1]s </dev/null >/dev/null 2>&1 &
for i in $(seq 200); do test "$(%[2]s read 127.0.0.1:%[3]d)" = %[1]s && exit 0; done; exit 4`, id, p.helper, port)}
		p.placed(t, req)
		starts[lane](func() { p.s.handleSpawn(p.c, req) })
	}
	// In one lane each starts as the last of them ends; in two, mostly while
	// another goes on.
	const rounds = 8
	for lanes := 1; lanes <= len(starts); lanes++ {
		lane, round := map[string]int{}, make([]int, lanes)
		for l := range lanes {
			begin(lanes, l, 0)
		}
		for done := 0; done < lanes*rounds; {
			m := p.answer(t, "anything", func(map[string]any) bool { return true })
			id, _ := m["spawn_id"].(string)
			switch m["type"] {
			case protocol.TypeSpawned:
				var l, r int
				if _, err := fmt.Sscanf(m["id"].(string), fmt.Sprintf("r%d-%%d-%%d", lanes), &l, &r); err != nil {
					t.Fatal(err)
				}
				lane[id] = l
			case protocol.TypeExited:
				if m["code"] != float64(0) {
					t.Fatalf("a session of lane %d of %d ended with %v", lane[id], lanes, m)
				}
				l := lane[id]
				if round[l]++; round[l] < rounds {
					begin(lanes, l, round[l])
				}
			case protocol.TypeReleased:
				done++
			default:
				t.Fatalf("the keeper answered %v", m)
			}
		}
	}
	p.release(t, other.id)
	other.ended(t)
	p.nothingLeft(t)
}

// What holds the person's network is in the pool's work, charged to the
// person's sessions, to one of them at a time.
func TestTheHolderOfANetworkIsChargedToItsPerson(t *testing.T) {
	p := twoPeople(t)
	a, b := p.open(t, "a", p.one), p.open(t, "b", p.two)
	group, err := os.ReadFile(fmt.Sprintf("/proc/%d/cgroup", p.holder(t, oneUID)))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(string(group), "0::"+p.c.role.groups.Path()+"/") {
		t.Fatalf("the holder is in %q, not in the work of its role, %q", group, p.c.role.groups.Path())
	}
	p.s.mu.Lock()
	holder, groups := p.s.shared[oneUID].group, map[string]*cgroup.Group{"a": p.s.spawns[a.id].group, "b": p.s.spawns[b.id].group}
	p.s.mu.Unlock()
	// charged waits until the place is charged its own group's use and,
	// where it bears the holder, the holder's, within what one reading may
	// lag another.
	charged := func(place string, bears bool) {
		t.Helper()
		var got, own, held float64
		for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
			got = p.measuredAtLeast(t, place, 1)["bytes"].(float64)
			use, err := groups[place].Used()
			if err != nil {
				t.Fatal(err)
			}
			if of, err := holder.Used(); err != nil {
				t.Fatal(err)
			} else {
				own, held = float64(use.Bytes), float64(of.Bytes)
			}
			want := own
			if bears {
				want += held
			}
			if math.Abs(got-want) < held/2 && held > 1<<20 {
				return
			}
		}
		t.Errorf("%s is charged %.0f bytes, its own %.0f, the holder's %.0f, bears it %t", place, got, own, held, bears)
	}
	charged("a", true)
	charged("b", false)
	a.end(t)
	charged("b", true)
	b.end(t)
	p.nothingLeft(t)
}

// Nobody waits for a person's temporary files to go. While they are still
// being removed their last session is over, another person's starts and ends,
// and their own next one begins with an empty /tmp. Its end ends the removal
// under way with every process of theirs, and another goes on with it, one at
// a time.
func TestNobodyWaitsForTemporaryFilesToGo(t *testing.T) {
	p := twoPeople(t)
	a := p.open(t, "a", p.one)
	a.do(t, "echo old > /tmp/note")
	goOn := p.holdHelpers(t)
	a.end(t)
	first := heldHelper(t, oneUID, 0)
	b := p.open(t, "b", p.other)
	b.do(t, "echo other > /tmp/note")
	b.end(t)
	c := p.open(t, "c", p.one)
	if got := c.file(t, "/tmp/note"); got != "absent" {
		t.Errorf("the next session reads the last one's file as %q", got)
	}
	c.do(t, "echo new > /tmp/note")
	c.end(t)
	heldHelper(t, oneUID, first)
	heldHelper(t, otherUID, 0)
	if left := append(p.left(t), folders(t, p.one)...); len(left) != 2 {
		t.Errorf("while the removal waits there is %q, want the person's two folders", left)
	}
	goOn()
	p.nothingLeft(t)
}

// A role that ends has its sessions' temporary files removed after it: it
// starts again without waiting for them, and the other role's session runs on.
func TestARolesEndDoesNotWaitForTemporaryFilesToGo(t *testing.T) {
	rk := newRolesKeeper(t, nil)
	rk.routed("beta")
	if err := rk.s.loadDisks(); err != nil {
		t.Fatal(err)
	}
	rk.start(t)
	alpha, beta := rk.roles["alpha"], rk.roles["beta"]
	alphaSpawn, _, _ := alpha.spawn(t, "a1")
	for _, step := range []struct{ request, want string }{
		{`{"v":18,"type":"home_make","id":"m","athanor":"ath_one","home":"vlt_one"}`, protocol.TypeHomeMade},
		{`{"v":18,"type":"place","id":"b1","kind":"program","athanor":"ath_one"}`, protocol.TypePlaced},
		{`{"v":18,"type":"spawn","id":"b1","place":"b1","pool":"pbeta","argv":["/bin/sh","-c","exec sleep 600"],"env":{},"shared":true,"home_mode":"kept","home":"vlt_one","attach":{"path":"` +
			filepath.Join(beta.r.runDir, "attach.sock") + `","token":"` + testToken + `"}}`, protocol.TypeSpawned},
	} {
		if got := beta.ask(t, step.request); got["type"] != step.want {
			t.Fatalf("%s answered %v", step.request, got)
		}
	}
	at := rk.s.cfg.Kept.HomePath("ath_one", "vlt_one")
	if got := folders(t, at); len(got) != 1 {
		t.Fatalf("an open session has %q", got)
	}
	goOn := rk.holdHelpers(t)
	rk.s.mu.Lock()
	first, leader := beta.r.client, rk.s.spawns[alphaSpawn].leader
	rk.s.mu.Unlock()
	rk.s.signalChild(first.proc, unix.SIGKILL)
	beta.accept(t)
	heldHelper(t, oneUID, 0)
	if got := beta.ask(t, `{"v":18,"type":"place","id":"b1","kind":"program","athanor":"ath_one"}`); got["type"] != protocol.TypePlaced {
		t.Errorf("the role that started again asks for a place and is answered %v", got)
	}
	if leader.reaped() {
		t.Error("the other role's session ended")
	}
	goOn()
	eventually(t, "the temporary files to go", func() bool { return len(folders(t, at)) == 0 })
}

// A folder as deep as a program can make one goes: with a person's
// temporary files, and from /work with their disk.
func TestADeepFolderGoes(t *testing.T) {
	p := twoPeople(t)
	a := p.open(t, "a", p.one)
	for _, dir := range []string{"/tmp", "/work"} {
		if long, err := strconv.Atoi(a.do(t, "%s dig %s", p.helper, dir)); err != nil || long < 8000 {
			t.Fatalf("the longest path made in %s has %d bytes, %v", dir, long, err)
		} else {
			t.Logf("the longest path made in %s has %d bytes", dir, long)
		}
	}
	a.end(t)
	p.nothingLeft(t)
	p.s.handle(p.c, parsed(t, `{"v":18,"type":"disk_remove","id":"d","athanor":"ath_one"}`))
	if got := p.answer(t, "that the disk is removed", func(m map[string]any) bool { return m["id"] == "d" }); got["state"] != protocol.DiskRemoved {
		t.Errorf("the disk's removal answered %v", got)
	}
	if _, err := os.Lstat(filepath.Dir(filepath.Dir(p.one))); !os.IsNotExist(err) {
		t.Errorf("the removed disk: %v", err)
	}
}

// The temporary files a keeper that was killed left are removed from the next
// one's start on, whatever their modes, and nothing else on a disk is: the
// sessions that start meanwhile, their person's among them, wait for none of
// it and keep their own.
func TestAKeepersStartRemovesTheTemporaryFilesAKilledOneLeft(t *testing.T) {
	p := twoPeople(t)
	disk := filepath.Dir(filepath.Dir(p.one))
	folder := p.s.cfg.Kept.SharedOf("ath_one", strings.Repeat("ab", 16))
	if err := home.AsFileIDs(oneUID, oneUID, func() error {
		if err := home.MakeShared(folder); err != nil {
			return err
		}
		shut := filepath.Join(folder, "tmp", "shut")
		if err := os.MkdirAll(filepath.Join(shut, "in"), 0o700); err != nil {
			return err
		}
		return os.Chmod(shut, 0)
	}); err != nil {
		t.Fatal(err)
	}
	goOn := p.holdHelpers(t)
	p.s.giveWall()
	heldHelper(t, oneUID, 0)
	a, b := p.open(t, "a", p.one), p.open(t, "b", p.other)
	a.do(t, "echo own > /tmp/note")
	goOn()
	eventually(t, "the temporary files to go", func() bool { _, err := os.Lstat(folder); return os.IsNotExist(err) })
	if got := a.file(t, "/tmp/note"); got != "own" {
		t.Errorf("once an earlier keeper's files are gone a session reads its own as %q", got)
	}
	for _, kept := range []string{p.one, p.two, p.other, filepath.Join(disk, home.WorkDir)} {
		if info, err := os.Lstat(kept); err != nil || info.Mode() != fs.ModeDir|0o700 {
			t.Errorf("%s: %v", kept, err)
		}
	}
	a.end(t)
	b.end(t)
	p.nothingLeft(t)
}
