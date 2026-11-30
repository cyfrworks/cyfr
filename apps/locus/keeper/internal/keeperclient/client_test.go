// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// The cases here are those no real keeper or relay can produce: a relay
// whose connection ends inside a frame, a keeper whose channel ends inside
// a line, a relay that sends on a stream it may not, and the attach
// directory's own checks. Everything a real keeper and relay do is held
// against the keeper's own server (package serve's
// keeperclient_linux_test.go).

// lines is a Logger that keeps every line.
type lines struct {
	mu  sync.Mutex
	all []string
}

func (l *lines) Warn(format string, args ...any)  { l.add("warning: " + fmt.Sprintf(format, args...)) }
func (l *lines) Error(format string, args ...any) { l.add("error: " + fmt.Sprintf(format, args...)) }
func (l *lines) add(s string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.all = append(l.all, s)
}

func (l *lines) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.all, "\n")
}

// peer is the keeper's end of a client's channel, which the test speaks.
type peer struct {
	conn  net.Conn
	lines *bufio.Reader
}

func newPeer(t *testing.T) (*Client, *peer, *lines) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	conn := func(fd int) net.Conn {
		f := os.NewFile(uintptr(fd), "channel")
		defer f.Close()
		c, err := net.FileConn(f)
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	keeper, channel := conn(fds[0]), conn(fds[1])
	dir := privateDir(t)
	log := &lines{}
	c, err := New(channel, dir, log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close(); keeper.Close() })
	return c, &peer{conn: keeper, lines: bufio.NewReader(keeper)}, log
}

func privateDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "kc-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	return dir
}

// request reads the client's next request.
func (p *peer) request(t *testing.T) protocol.Request {
	t.Helper()
	_ = p.conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	line, err := p.lines.ReadBytes('\n')
	if err != nil {
		t.Fatalf("the client's request: %v", err)
	}
	req, rerr := protocol.ParseRequest(line[:len(line)-1])
	if rerr != nil {
		t.Fatalf("the client sent %s: %s", line, rerr.Detail)
	}
	return *req
}

func (p *peer) reply(t *testing.T, reply any) {
	t.Helper()
	line, err := protocol.Encode(reply)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := p.conn.Write(line); err != nil {
		t.Fatal(err)
	}
}

// attachedSpawn is a control spawn the peer answered made, whose relay the
// test then is: its handle, its relay's connection, after the spawn's
// Spawned and Attached and the relay stream's opening frame.
func attachedSpawn(t *testing.T, c *Client, p *peer) (*Spawn, net.Conn) {
	t.Helper()
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Control: true})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	p.reply(t, protocol.NewSpawned(req.ID, strings.Repeat("cd", 16), 20001, 41))
	if e := next(t, sp); e.Kind != EventSpawned {
		t.Fatalf("heard %+v", e)
	}
	relay, err := net.Dial("unix", req.Attach.Path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { relay.Close() })
	if err := frame.Write(relay, frame.StreamAttach, []byte(req.Attach.Token)); err != nil {
		t.Fatal(err)
	}
	if e := next(t, sp); e.Kind != EventAttached {
		t.Fatalf("heard %+v", e)
	}
	_ = relay.SetReadDeadline(time.Now().Add(10 * time.Second))
	if stream, payload, err := frame.Read(relay, make([]byte, frame.MaxPayload)); err != nil || stream != frame.StreamRelay || len(payload) != 0 {
		t.Fatalf("the relay stream's opening frame: %d %q %v", stream, payload, err)
	}
	return sp, relay
}

func next(t *testing.T, sp *Spawn) Event {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	e, err := sp.Next(ctx)
	if err != nil {
		t.Fatalf("the spawn's next event: %v", err)
	}
	return e
}

func kinds(t *testing.T, sp *Spawn, n int) []EventKind {
	t.Helper()
	var got []EventKind
	for range n {
		e := next(t, sp)
		got = append(got, e.Kind)
		if e.Kind == EventData {
			sp.Taken()
		}
	}
	return got
}

// A relay whose connection ends inside a frame has its connection gone:
// the bytes of the frame not yet whole reach no one, and the owner hears
// its control channel and relay stream end, as at any connection's end.
func TestARelayEndingInsideAFrameIsItsConnectionsEnd(t *testing.T) {
	c, p, log := newPeer(t)
	sp, relay := attachedSpawn(t, c, p)
	whole, _ := frame.Append(nil, frame.StreamControl, []byte("whole"))
	partial, _ := frame.Append(nil, frame.StreamControl, []byte("partial-planted"))
	if _, err := relay.Write(append(whole, partial[:len(partial)-3]...)); err != nil {
		t.Fatal(err)
	}
	relay.Close()
	e := next(t, sp)
	if e.Kind != EventData || e.Stream != frame.StreamControl || string(e.Data) != "whole" {
		t.Fatalf("heard %+v", e)
	}
	sp.Taken()
	if got := kinds(t, sp, 2); got[0] != EventControlClosed || got[1] != EventRelayClosed {
		t.Fatalf("heard %v", got)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	if e, err := sp.Next(ctx); err == nil {
		t.Fatalf("heard %+v after the connection's end", e)
	}
	if strings.Contains(log.String(), "planted") {
		t.Fatalf("the log shows the partial frame: %s", log)
	}
}

// A relay that sends on a stream a relay never sends on has its
// connection closed: the owner hears what came before, the streams' end,
// then the fault.
func TestARelaySendingOnStdinIsAtFault(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedSpawn(t, c, p)
	before, _ := frame.Append(nil, frame.StreamControl, []byte("before"))
	wrong, _ := frame.Append(nil, frame.StreamStdin, []byte("wrong"))
	if _, err := relay.Write(append(before, wrong...)); err != nil {
		t.Fatal(err)
	}
	e := next(t, sp)
	if e.Kind != EventData || string(e.Data) != "before" {
		t.Fatalf("heard %+v", e)
	}
	sp.Taken()
	got := kinds(t, sp, 3)
	if want := []EventKind{EventControlClosed, EventRelayClosed, EventRelayFault}; fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("heard %v, want %v", got, want)
	}
}

// A last line the keeper sends without its newline is no line: the
// channel ends with it, and every caller hears the channel lost, never the
// reply the partial line would have been.
func TestAKeepersLastLineWithoutItsNewlineIsNoReply(t *testing.T) {
	c, p, _ := newPeer(t)
	answered := make(chan error, 1)
	go func() {
		_, err := c.Place(context.Background(), protocol.Request{ID: "pl-1", Kind: protocol.KindWarm})
		answered <- err
	}()
	req := p.request(t)
	line, _ := protocol.Encode(protocol.NewPlaced(req.ID, 1<<20))
	if _, err := p.conn.Write(line[:len(line)-1]); err != nil {
		t.Fatal(err)
	}
	p.conn.Close()
	select {
	case err := <-answered:
		if !errors.Is(err, ErrChannelLost) {
			t.Fatalf("the place was answered %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the place was not answered")
	}
	select {
	case <-c.Lost():
	default:
		t.Fatal("the client is not lost")
	}
}

// A line the keeper sends that is no reply is logged and ignored, the
// channel kept; one longer than the protocol's bound loses the channel.
func TestTheKeepersLinesThatAreNoReplies(t *testing.T) {
	c, p, log := newPeer(t)
	if _, err := p.conn.Write([]byte(`{"v":10,"type":"unheard","secret":"planted-value"}` + "\n")); err != nil {
		t.Fatal(err)
	}
	answered := make(chan error, 1)
	go func() {
		_, err := c.Ask(context.Background(), protocol.Request{Type: protocol.TypePool, Pool: "runner"})
		answered <- err
	}()
	req := p.request(t)
	p.reply(t, protocol.NewPoolReply(req.ID, "runner", 4, 3, 0))
	if err := <-answered; err != nil {
		t.Fatalf("the pool after a line that is no reply: %v", err)
	}
	if !strings.Contains(log.String(), "no reply") || strings.Contains(log.String(), "planted") {
		t.Fatalf("the log: %s", log)
	}
	if _, err := p.conn.Write([]byte(strings.Repeat("x", protocol.MaxLineBytes+1) + "\n")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-c.Lost():
	case <-time.After(10 * time.Second):
		t.Fatal("a line past the bound kept the channel")
	}
	if !strings.Contains(c.Cause().Error(), "longer than") {
		t.Fatalf("the channel was lost for %v", c.Cause())
	}
}

// The attach directory is one no one but its owner may enter, and a
// socket left in it by an earlier start is removed.
func TestTheAttachDirectoryIsPrivate(t *testing.T) {
	open := privateDir(t)
	if err := os.Chmod(open, 0o750); err != nil {
		t.Fatal(err)
	}
	if _, _, err := listen(open); err == nil || !strings.Contains(err.Error(), "may be entered by others") {
		t.Fatalf("a directory others may enter: %v", err)
	}
	dir := privateDir(t)
	stale, err := net.Listen("unix", filepath.Join(dir, AttachSocket))
	if err != nil {
		t.Fatal(err)
	}
	stale.(*net.UnixListener).SetUnlinkOnClose(false)
	stale.Close()
	ln, _, err := listen(dir)
	if err != nil {
		t.Fatalf("a stale socket: %v", err)
	}
	ln.Close()
}

// A client and a spawn format as their attach socket and spawn id alone:
// no token, argv or environment value.
func TestASpawnFormatsAsItsIDAlone(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Env: map[string]string{"PLANT": "planted-value"}, Control: true})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	shown := fmt.Sprintf("%v %+v %#v %s %v %+v %#v", sp, sp, sp, sp, c, c, c)
	for _, secret := range []string{req.Attach.Token, "planted-value", "/bin/runner"} {
		if strings.Contains(shown, secret) {
			t.Fatalf("formatted, the spawn and client show %q: %s", secret, shown)
		}
	}
	data, _ := json.Marshal(sp)
	if strings.Contains(string(data), req.Attach.Token) {
		t.Fatalf("encoded, the spawn shows its token: %s", data)
	}
}
