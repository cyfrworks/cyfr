// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package keeperclient is a Go role's client of the keeper (package serve),
// the process that started it: the channel on the role's file descriptor 3,
// over which the role asks for places, assigns, spawns and readings and the
// keeper answers (package protocol), and the attach socket in the role's run
// folder, where each spawn's relay connects and carries its streams (package
// frame).
//
// # One account
//
// The keeper's account of places and spawns is the only one. The client
// keeps only what its role asked, a routing table: each request's id with
// whoever waits on it, each spawn by its request id and then its spawn id,
// each attach token until its relay presents it, and each place it asked for
// until a spawn names it or it is dropped. Nothing here lists, reconciles or
// mirrors the keeper's places or spawns: a role that loses its channel ends,
// and the keeper retires everything it held before it starts the role again
// (package serve).
//
// # Requests
//
// Every request is encoded from protocol.Request and checked by the keeper's
// own reader (protocol.ParseRequest) before it is sent, so one the keeper
// would refuse as malformed is refused here, its refusal never quoting the
// request. Place answers a place once the keeper has room for it, or the
// keeper's refusal (a *Refusal, no_memory carrying what held the pool); a
// place whose caller stops waiting before it is answered is dropped. Ask
// sends a request the keeper answers under its id (an assign, a measure, a
// pool, a report, a home or packs request) and answers the keeper's reply,
// decoded (protocol.ParseReply), or its refusal; a request whose caller
// stopped waiting before it was written is not written, and a late answer
// reaches no one. Drop frees a place no spawn named. A `give_way` the keeper
// sends of a place reaches whoever follows it: the spawn that named it, as
// an event, while that spawn lives, or else the place's own GiveWay.
//
// # A spawn
//
// Spawn writes a spawn request with an attach token of its own and answers
// the spawn's handle as soon as it is written, before the keeper answers:
// its owner then reads its events (Spawn.Next) from two sources, each in
// its own order, joined in the order they arrive: the keeper's (the spawn
// made or refused, its leader's exit, its release) and the relay's (the
// relay attached, what each read of its connection carried, the ends of
// the control channel and the relay stream). So a runner's data may come
// before the keeper's `spawned`. Two orders are the client's own. An exit
// the keeper reports while the relay's connection is open is held until
// the connection ends; where no relay has attached, the spawn's kind
// decides. A spawn with no control channel (a build) speaks only through
// its relay's streams, so its exit waits for them: it is told once a relay
// attaches and its connection ends, or, where none attached, when its
// release is told, never before data its owner has yet to be handed. A
// spawn with a control channel (a runner) has its exit told as the keeper
// reports it: its owner learns from the exit that the runner is dead and
// must give it no more work, and a release the keeper may hold would leave
// it counted alive; a late relay's lines, which only a log reads, then
// follow its exit. A stdin timeout is reported while the relay is open.
// At a connection's end its streams' ends come first, then any held exit
// and any protocol fault.
// The release comes last. A spawn refused before the keeper made anything
// of it has nothing after its refusal. One refused once made is released
// by the keeper, whose `released` follows.
//
// A relay's connection is read a frame at a time, into one as long as it is,
// and what it carried reaches the owner so, in the order the connection carried
// it: each frame of a stream's bytes as one data event, the next handed
// only once the owner has said with Taken that it took the last, and the
// ends of streams where they came. The next frame is read meanwhile and none
// behind it, except that a piece of the relay stream was taken: a write waits
// for that, and it is told as it comes. What the relay writes past
// that waits in the socket, then in the relay, and the spawn's own writes
// behind it, so nothing a spawn writes waits in this role's memory
// uncounted. What the connection carried before
// its end reaches the owner before the end, the exit and the release: the
// exit is held as above, and at the keeper's `released`, sent once the
// relay has ended, what is left on the connection is read and handed to
// the owner without its word. The relay never waits for this client's handshake of
// its connection, so it can end first: at the keeper's `released` of a
// spawn whose relay has not attached, the attach is waited for DrainBound,
// and a relay that attaches then is read to its end before the release. From the spawn's release asked, or its exit reported,
// an owner that owes its word and takes nothing for DrainBound loses what
// the connection has not read: the connection is closed, which the log
// says, so the relay can end.
//
// Every write to a relay's connection is its writer's, a goroutine of the
// connection's own that writes in order, a frame at a time under
// WriteBound, and answers each caller once its bytes are written or
// refused; one whose caller stopped waiting before it began is not
// written. A write to a control spawn's relay stream is answered once the
// spawn took it, which is waited for as long as the connection lasts, and
// every other write goes before the stream's next frame. At most MaxWaitingWrites callers' writes wait for one connection,
// held before its relay attaches or handed to its writer, and one past them
// is refused at once (ErrBusy). A write made before the relay attaches is
// written once it attaches, in order, before the zero-length frame that
// opens a control spawn's relay stream, or refused at the spawn's end. A
// write the relay does not take within its bound is this client's own cut:
// it closes the connection, and what the connection had already delivered
// reaches the owner before the close, and what was still unread in its
// socket is lost with it, as a line is when the spawn dies before writing
// it. A write that fails otherwise, on a connection its relay closed, is
// that connection's end, which its reader reads to the last byte the relay
// sent. After a failed write the writer writes nothing more on the
// connection, and answers each later write with that failure.
//
// # The channel's loss
//
// When the keeper's channel ends, or a line on it cannot be read or
// written, the client is lost (Lost): every caller waiting on a reply is
// answered ErrChannelLost, every spawn's owner hears it as its last event,
// and nothing more reaches anyone. The role ends then, which closes its
// end of the channel: the keeper retires every spawn the role held and
// starts it again alone.
//
// # A panic
//
// A panic inside a method of a Client, a Place or a Spawn ends the process,
// whoever called it and whatever it recovers: a client a panic left part
// way, its lock held or a write never answered, would hang its role, so
// none is recovered (fatal), and the keeper starts the role again.
//
// # What leaves the client
//
// No log line, error or formatted value of the client shows a spawn's
// argv or environment, an attach token, or a byte any stream carried: a
// Client and a Spawn format as their spawn id alone, and a refusal names
// the request's fault in the keeper's own words, which never quote a value.
package keeperclient

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

const (
	// ChannelFD is the descriptor the keeper hands a role its channel on.
	ChannelFD = 3
	// AttachSocket is the attach socket's name in the attach directory.
	AttachSocket = "attach.sock"
	// WriteBound bounds one frame's write to a relay's connection, from when it
	// begins.
	WriteBound = 5 * time.Second
	// DrainBound is how long an owner that owes its word may take nothing
	// once its spawn's end began before its connection is closed, how long
	// what an ended relay left is read for at its release, and how long a
	// relay that has not attached is waited for past the keeper's release.
	DrainBound = 5 * time.Second
	// MaxWaitingWrites is how many callers' writes may wait for one
	// connection: a runner's control writer, its relay's, and two more.
	MaxWaitingWrites = 4
	// ChannelWriteBound bounds one line's write to the keeper; a channel
	// that takes none for this long is lost.
	ChannelWriteBound = 30 * time.Second
	// AttachBound bounds a relay's attach frame from its connection.
	AttachBound = 10 * time.Second
)

var (
	// ErrChannelLost answers every call once the keeper's channel is lost.
	ErrChannelLost = errors.New("keeperclient: the keeper's channel is lost")
	// ErrInFlight refuses a request under an id the client already follows.
	ErrInFlight = errors.New("keeperclient: a request under that id is already followed")
	// ErrNotAsked refuses a request of a type Ask does not send.
	ErrNotAsked = errors.New("keeperclient: not a request Ask sends")
	// ErrDropped answers a place dropped while it waited for the keeper.
	ErrDropped = errors.New("keeperclient: the place was dropped while it waited")
)

// Refusal is the keeper's refusal of a request: its code, and for a place
// refused for room what held the pool.
type Refusal struct {
	Code string
	Held *protocol.Held
}

func (r *Refusal) Error() string { return "keeperclient: the keeper refused it: " + r.Code }

// Unsendable is a request the keeper would refuse as malformed, refused
// here before it is sent; Detail is the keeper's own reader's, which never
// quotes a value.
type Unsendable struct{ Detail string }

func (u *Unsendable) Error() string { return "keeperclient: the keeper would refuse it: " + u.Detail }

// Logger is where the client says what it drops or closes: a line from the
// keeper that is no reply, a give_way of a place it does not follow, a
// connection closed at its drain bound.
type Logger interface {
	Warn(format string, args ...any)
	Error(format string, args ...any)
}

// Inherited reports whether fd 3 is the channel the keeper handed this
// process: KEEPER_CHANNEL is set and not empty, and /proc/self/fd/3 links
// to exactly what it names, so a descriptor the process opened for itself
// is never taken for the channel.
func Inherited() bool {
	want := os.Getenv(protocol.ChannelEnv)
	if want == "" {
		return false
	}
	got, err := os.Readlink("/proc/self/fd/" + strconv.Itoa(ChannelFD))
	return err == nil && got == want
}

// Client is a role's one client of its keeper.
type Client struct {
	channel net.Conn
	ln      *net.UnixListener
	attach  string
	log     Logger

	// wmu serializes the lines written to the channel.
	wmu sync.Mutex

	lostOnce sync.Once
	lost     chan struct{}
	cause    error

	// mu guards the routing table below. It is never taken while a
	// spawn's lock is held by the same goroutine (Spawn.mu first, then
	// mu, is the only order).
	mu     sync.Mutex
	next   uint64
	asks   map[string]*ask
	spawns map[string]*Spawn
	tokens map[string]*Spawn
	places map[string]*Place
	named  map[string]*Spawn
}

// ask is what waits on a request's id: a caller, a place being placed or a
// spawn not yet answered.
type ask struct {
	done  chan answer
	place *Place
	spawn *Spawn
}

type answer struct {
	reply any
	err   error
}

// Open opens the client on the channel the keeper handed this process
// (Inherited) and listens for its spawns' relays in dir.
func Open(dir string, log Logger) (*Client, error) {
	if !Inherited() {
		return nil, errors.New("fd 3 is not the channel the keeper handed this process (" + protocol.ChannelEnv + ")")
	}
	f := os.NewFile(ChannelFD, "keeper-channel")
	conn, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		return nil, fmt.Errorf("the keeper's channel: %w", err)
	}
	c, err := New(conn, dir, log)
	if err != nil {
		_ = conn.Close()
	}
	return c, err
}

// New opens the client on channel, a connected stream to the keeper, and
// listens for its spawns' relays at AttachSocket in dir, a directory no
// one but its owner may enter: a socket left there by an earlier start is
// removed first.
func New(channel net.Conn, dir string, log Logger) (*Client, error) {
	ln, path, err := listen(dir)
	if err != nil {
		return nil, err
	}
	c := &Client{
		channel: channel, ln: ln, attach: path, log: log, lost: make(chan struct{}),
		asks: map[string]*ask{}, spawns: map[string]*Spawn{}, tokens: map[string]*Spawn{},
		places: map[string]*Place{}, named: map[string]*Spawn{},
	}
	go c.read()
	go c.accept()
	return c, nil
}

func listen(dir string) (*net.UnixListener, string, error) {
	info, err := os.Lstat(dir)
	if err != nil {
		return nil, "", fmt.Errorf("the attach directory: %w", err)
	}
	if !info.IsDir() {
		return nil, "", fmt.Errorf("the attach directory %s is not a directory", dir)
	}
	if info.Mode().Perm()&0o077 != 0 {
		return nil, "", fmt.Errorf("the attach directory %s may be entered by others than its owner", dir)
	}
	path := filepath.Join(dir, AttachSocket)
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, "", fmt.Errorf("the attach socket: %w", err)
	}
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, "", fmt.Errorf("the attach socket: %w", err)
	}
	return ln, path, nil
}

// String names the client by its attach socket alone.
func (c *Client) String() string { return "keeper client at " + c.attach }

// Format is String under every verb: no field of the client is shown.
func (c *Client) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, c.String()) }

// Lost closes once the keeper's channel is lost.
func (c *Client) Lost() <-chan struct{} {
	defer fatal("Client.Lost")
	return c.lost
}

// Cause is why the channel was lost, once Lost has closed.
func (c *Client) Cause() error {
	defer fatal("Client.Cause")
	select {
	case <-c.lost:
		return c.cause
	default:
		return nil
	}
}

// Close ends the client as a lost channel does, and closes the channel.
func (c *Client) Close() {
	defer fatal("Client.Close")
	c.lose(errors.New("the client was closed"))
	_ = c.channel.Close()
}

// lose ends the client once: every caller still waiting is answered
// ErrChannelLost, every spawn's owner hears it as its last event, and the
// attach listener and every relay connection close. The channel is left to
// the role's end, which closes it: the keeper learns of a role's end by
// its end alone.
func (c *Client) lose(cause error) {
	c.lostOnce.Do(func() {
		c.mu.Lock()
		c.cause = cause
		close(c.lost)
		asks := c.asks
		var spawns []*Spawn
		seen := map[*Spawn]bool{}
		for _, m := range []map[string]*Spawn{c.spawns, c.tokens, c.named} {
			for _, sp := range m {
				if !seen[sp] {
					seen[sp] = true
					spawns = append(spawns, sp)
				}
			}
		}
		for _, a := range asks {
			if a.spawn != nil && !seen[a.spawn] {
				seen[a.spawn] = true
				spawns = append(spawns, a.spawn)
			}
		}
		c.asks, c.spawns, c.tokens, c.places, c.named = map[string]*ask{}, map[string]*Spawn{}, map[string]*Spawn{}, map[string]*Place{}, map[string]*Spawn{}
		c.mu.Unlock()
		_ = c.ln.Close()
		for _, a := range asks {
			if a.done != nil {
				a.done <- answer{err: ErrChannelLost}
			}
		}
		for _, sp := range spawns {
			sp.channelLost()
		}
	})
}

// read reads the keeper's lines until the channel ends, routing each reply.
// A line longer than the protocol's bound loses the channel; a line that is
// no reply is logged and ignored; a last line without its newline is no
// line.
func (c *Client) read() {
	lr := protocol.NewLineReader(c.channel)
	for {
		line, tooLong, err := lr.Next()
		if err != nil {
			if errors.Is(err, io.EOF) {
				c.lose(errors.New("the keeper closed it"))
			} else {
				c.lose(fmt.Errorf("a read of it failed: %w", err))
			}
			return
		}
		if tooLong {
			c.lose(fmt.Errorf("the keeper sent a line longer than %d bytes", protocol.MaxLineBytes))
			return
		}
		reply, err := protocol.ParseReply(line)
		if err != nil {
			c.log.Warn("the keeper sent a line that is no reply (%v); it is ignored", err)
			continue
		}
		c.route(reply)
	}
}

// route hands a reply to whoever follows what it names; a reply naming
// nothing the client follows reaches no one.
func (c *Client) route(reply any) {
	switch r := reply.(type) {
	case protocol.Spawned:
		if sp := c.spawnAsked(r.ID); sp != nil {
			sp.spawned(r)
		}
	case protocol.ErrorReply:
		c.refused(r)
	case protocol.GiveWay:
		c.mu.Lock()
		sp, p := c.named[r.Place], c.places[r.Place]
		c.mu.Unlock()
		switch {
		case sp != nil:
			sp.push(Event{Kind: EventGiveWay})
		case p != nil:
			select {
			case p.giveWay <- struct{}{}:
			default:
			}
		default:
			c.log.Warn("the keeper asked a place this role does not follow to give way")
		}
	case protocol.HostRefused:
		if sp := c.spawnOf(r.SpawnID); sp != nil {
			sp.push(Event{Kind: EventHostRefused, SpawnID: r.SpawnID, Refused: r.RefusedHost})
		}
	case protocol.Exited:
		if sp := c.spawnOf(r.SpawnID); sp != nil {
			sp.exited(r)
		}
	case protocol.Released:
		if sp := c.spawnOf(r.SpawnID); sp != nil {
			sp.releasedByKeeper()
		}
	case protocol.Placed:
		c.answered(r.ID, r, func(a *ask) { a.place.MemoryBytes = r.MemoryBytes })
	case protocol.Assigned:
		c.answered(r.ID, r, nil)
	case protocol.Measured:
		c.answered(r.ID, r, nil)
	case protocol.PoolReply:
		c.answered(r.ID, r, nil)
	case protocol.HomeMade:
		c.answered(r.ID, r, nil)
	case protocol.HomeMeasured:
		c.answered(r.ID, r, nil)
	case protocol.HomeRetired:
		c.answered(r.ID, r, nil)
	case protocol.Homes:
		c.answered(r.ID, r, nil)
	case protocol.Reported:
		c.answered(r.ID, r, nil)
	case protocol.PacksReply:
		c.answered(r.ID, r, nil)
	case protocol.DiskReply:
		c.answered(r.ID, r, nil)
	case protocol.Identified:
		c.answered(r.ID, r, nil)
	case protocol.HomeKeyed:
		c.answered(r.ID, r, nil)
	case protocol.Vouched:
		c.answered(r.ID, r, nil)
	case protocol.Certified:
		c.answered(r.ID, r, nil)
	case protocol.Attested:
		c.answered(r.ID, r, nil)
	}
}

// answered settles the call waiting on id with reply, after placed sets
// what a place learns from it.
func (c *Client) answered(id string, reply any, placed func(*ask)) {
	c.mu.Lock()
	a := c.asks[id]
	if a == nil || a.done == nil || (placed != nil) != (a.place != nil) {
		c.mu.Unlock()
		return
	}
	delete(c.asks, id)
	if placed != nil {
		placed(a)
	}
	c.mu.Unlock()
	a.done <- answer{reply: reply}
}

// refused settles what an `error` names: the call or the place waiting on
// its id, or the spawn asked under it. One naming a spawn id alone, as a
// release or a signal of a spawn the keeper no longer holds is answered
// unknown_spawn, says that spawn is gone; any other is a refused signal or
// resize, which changes nothing the client follows.
func (c *Client) refused(r protocol.ErrorReply) {
	if r.ID == "" {
		if r.Code == protocol.CodeUnknownSpawn {
			if sp := c.spawnOf(r.SpawnID); sp != nil {
				sp.releasedByKeeper()
			}
		}
		return
	}
	c.mu.Lock()
	a := c.asks[r.ID]
	if a == nil {
		c.mu.Unlock()
		return
	}
	delete(c.asks, r.ID)
	if a.place != nil {
		delete(c.places, r.ID)
	}
	c.mu.Unlock()
	if a.spawn != nil {
		a.spawn.refused(r.Code, r.SpawnID, r.Held)
		return
	}
	a.done <- answer{err: &Refusal{Code: r.Code, Held: r.Held}}
}

func (c *Client) spawnAsked(id string) *Spawn {
	c.mu.Lock()
	defer c.mu.Unlock()
	if a := c.asks[id]; a != nil && a.spawn != nil {
		delete(c.asks, id)
		return a.spawn
	}
	return nil
}

func (c *Client) spawnOf(spawnID string) *Spawn {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.spawns[spawnID]
}

// mint is an id of the client's own no request it follows holds; c.mu is
// held.
func (c *Client) mint() string {
	for {
		c.next++
		id := "k" + strconv.FormatUint(c.next, 10)
		if c.asks[id] == nil {
			return id
		}
	}
}

// encode is req's line, written with HTML escaping off as every Go wire
// is, and refused as the keeper would refuse it: argv or environment text
// that is no UTF-8, which JSON would carry altered; a line past the
// keeper's bound (protocol.MaxLineBytes), which it refuses naming no
// request; and whatever the keeper's own reader refuses.
func encode(req protocol.Request) ([]byte, error) {
	req.V = protocol.Version
	if !textual(req) {
		return nil, &Unsendable{Detail: "argv and env must be UTF-8 text"}
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(req); err != nil {
		return nil, &Unsendable{Detail: "it cannot be encoded"}
	}
	line := buf.Bytes()
	if len(line)-1 > protocol.MaxLineBytes {
		return nil, &Unsendable{Detail: fmt.Sprintf("its line is longer than the keeper's %d bytes", protocol.MaxLineBytes)}
	}
	if _, rerr := protocol.ParseRequest(line[:len(line)-1]); rerr != nil {
		return nil, &Unsendable{Detail: rerr.Detail}
	}
	return line, nil
}

// textual is whether req's argv and environment are UTF-8 text.
func textual(req protocol.Request) bool {
	for _, arg := range req.Argv {
		if !utf8.ValidString(arg) {
			return false
		}
	}
	for name, value := range req.Env {
		if !utf8.ValidString(name) || !utf8.ValidString(value) {
			return false
		}
	}
	return true
}

// send writes one line to the keeper; a write that fails, its bound among
// the ways, loses the channel.
func (c *Client) send(line []byte) error {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	select {
	case <-c.lost:
		return ErrChannelLost
	default:
	}
	_ = c.channel.SetWriteDeadline(time.Now().Add(ChannelWriteBound))
	if _, err := c.channel.Write(line); err != nil {
		c.lose(fmt.Errorf("a write to it failed: %w", err))
		return ErrChannelLost
	}
	return nil
}

// Place is a place the client asked for: the bound its spawn will have
// once the keeper placed it, and the keeper's asks that it give way, which
// reach GiveWay until a spawn names it.
type Place struct {
	ID          string
	MemoryBytes uint64
	giveWay     chan struct{}
}

// GiveWay has a value each time the keeper asks the place's work at rest to
// give way, while no spawn has named the place; asks not yet read are one.
func (p *Place) GiveWay() <-chan struct{} {
	defer fatal("Place.GiveWay")
	return p.giveWay
}

// Place asks for req's place under req.ID, the caller's own id, and
// answers it once the keeper has placed it, or the keeper's refusal. A
// place whose caller stops waiting before it is answered is dropped. An id
// the client follows already, as a place or a request, is refused unasked
// (ErrInFlight).
func (c *Client) Place(ctx context.Context, req protocol.Request) (*Place, error) {
	defer fatal("Client.Place")
	req.Type = protocol.TypePlace
	line, err := encode(req)
	if err != nil {
		return nil, err
	}
	p := &Place{ID: req.ID, giveWay: make(chan struct{}, 1)}
	a := &ask{done: make(chan answer, 1), place: p}
	c.mu.Lock()
	select {
	case <-c.lost:
		c.mu.Unlock()
		return nil, ErrChannelLost
	default:
	}
	if c.asks[req.ID] != nil || c.places[req.ID] != nil || c.named[req.ID] != nil {
		c.mu.Unlock()
		return nil, ErrInFlight
	}
	c.asks[req.ID] = a
	c.places[req.ID] = p
	c.mu.Unlock()
	if ctx.Err() != nil {
		c.unask(req.ID, a)
		c.mu.Lock()
		delete(c.places, req.ID)
		c.mu.Unlock()
		return nil, ctx.Err()
	}
	if err := c.send(line); err != nil {
		return nil, err
	}
	select {
	case ans := <-a.done:
		if ans.err != nil {
			return nil, ans.err
		}
		return p, nil
	case <-ctx.Done():
		// Placed or not by now, the place is its caller's no more.
		c.unask(req.ID, a)
		c.Drop(req.ID)
		return nil, ctx.Err()
	}
}

// unask forgets the call a waiting on id, and answers whether it was still
// waiting.
func (c *Client) unask(id string, a *ask) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.asks[id] != a {
		return false
	}
	delete(c.asks, id)
	return true
}

// Drop frees the place id, which no spawn named: the keeper never answers
// it, and a place it no longer holds leaves it nothing to do. A place
// still waiting for the keeper's answer is answered ErrDropped, and the
// keeper's late answer to it reaches no one. A place a spawn named is the
// spawn's, freed at its release, and is not dropped.
func (c *Client) Drop(id string) {
	defer fatal("Client.Drop")
	c.mu.Lock()
	if c.named[id] != nil {
		c.mu.Unlock()
		return
	}
	delete(c.places, id)
	waiting := c.asks[id]
	if waiting != nil && waiting.place != nil {
		delete(c.asks, id)
	} else {
		waiting = nil
	}
	c.mu.Unlock()
	if waiting != nil {
		waiting.done <- answer{err: ErrDropped}
	}
	if line, err := encode(protocol.Request{Type: protocol.TypeDrop, Place: id}); err == nil {
		_ = c.send(line)
	}
}

// Rest says whether the program of the session's place id waits for its next
// work. The keeper never answers it.
func (c *Client) Rest(id string, rests bool) {
	defer fatal("Client.Rest")
	if line, err := encode(protocol.Request{Type: protocol.TypeRest, Place: id, Rests: &rests}); err == nil {
		_ = c.send(line)
	}
}

// askable are the requests Ask sends: those the keeper answers under their
// id with a reply of their own.
var askable = map[string]bool{
	protocol.TypeAssign: true, protocol.TypeMeasure: true, protocol.TypePool: true, protocol.TypeReport: true,
	protocol.TypeHomeMake: true, protocol.TypeHomeMeasure: true, protocol.TypeHomeReset: true,
	protocol.TypeHomeRetire: true, protocol.TypeHomeList: true,
	protocol.TypePacksHold: true, protocol.TypePacksPut: true, protocol.TypeDiskRemove: true,
	protocol.TypeIdentity: true, protocol.TypeHomeKey: true, protocol.TypeVouch: true, protocol.TypeCertify: true,
	protocol.TypeAttest: true,
}

// Ask sends req under an id of the client's own and answers the keeper's
// reply to it, decoded (protocol.ParseReply), or its refusal (*Refusal). A
// request whose caller has stopped waiting before it is written is not
// written, and its late answer reaches no one.
func (c *Client) Ask(ctx context.Context, req protocol.Request) (any, error) {
	defer fatal("Client.Ask")
	if !askable[req.Type] {
		return nil, ErrNotAsked
	}
	a := &ask{done: make(chan answer, 1)}
	c.mu.Lock()
	select {
	case <-c.lost:
		c.mu.Unlock()
		return nil, ErrChannelLost
	default:
	}
	req.ID = c.mint()
	line, err := encode(req)
	if err != nil {
		c.mu.Unlock()
		return nil, err
	}
	c.asks[req.ID] = a
	c.mu.Unlock()
	if ctx.Err() != nil {
		c.unask(req.ID, a)
		return nil, ctx.Err()
	}
	if err := c.send(line); err != nil {
		return nil, err
	}
	select {
	case ans := <-a.done:
		return ans.reply, ans.err
	case <-ctx.Done():
		c.unask(req.ID, a)
		return nil, ctx.Err()
	}
}

// Spawn asks for req's spawn, under an id and an attach token of the
// client's own, and answers its handle as soon as the request is written:
// its owner reads the rest from it (Spawn.Next). A spawn naming a place
// takes the place from whoever followed it: a give_way of it reaches the
// spawn from then, and the keeper frees it at the spawn's release.
func (c *Client) Spawn(req protocol.Request) (*Spawn, error) {
	defer fatal("Client.Spawn")
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return nil, err
	}
	token := hex.EncodeToString(raw[:])
	req.Type = protocol.TypeSpawn
	req.Attach = &protocol.Attach{Path: c.attach, Token: token}
	sp := newSpawn(c, token, req.Place, req.Control)
	c.mu.Lock()
	select {
	case <-c.lost:
		c.mu.Unlock()
		return nil, ErrChannelLost
	default:
	}
	req.ID = c.mint()
	line, err := encode(req)
	if err != nil {
		c.mu.Unlock()
		return nil, err
	}
	sp.id = req.ID
	c.asks[req.ID] = &ask{spawn: sp}
	c.tokens[token] = sp
	if c.named[req.Place] == nil {
		c.named[req.Place] = sp
	}
	delete(c.places, req.Place)
	c.mu.Unlock()
	if err := c.send(line); err != nil {
		return nil, err
	}
	return sp, nil
}

// forget removes sp from every route; it is called with no lock held.
func (c *Client) forget(sp *Spawn, spawnID string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if a := c.asks[sp.id]; a != nil && a.spawn == sp {
		delete(c.asks, sp.id)
	}
	if c.spawns[spawnID] == sp {
		delete(c.spawns, spawnID)
	}
	if c.tokens[sp.token] == sp {
		delete(c.tokens, sp.token)
	}
	if c.named[sp.place] == sp {
		delete(c.named, sp.place)
	}
}

// follow routes spawnID's reports to sp.
func (c *Client) follow(sp *Spawn, spawnID string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	select {
	case <-c.lost:
		return
	default:
	}
	c.spawns[spawnID] = sp
}

// accept takes each relay's connection to its handshake until the listener
// closes; a failed accept is tried again after a moment.
func (c *Client) accept() {
	for {
		conn, err := c.ln.AcceptUnix()
		if err != nil {
			select {
			case <-c.lost:
				return
			case <-time.After(100 * time.Millisecond):
			}
			continue
		}
		go c.handshake(conn)
	}
}

// handshake reads a relay's attach frame within AttachBound and gives the
// connection to the spawn whose token it presents; one presenting no token
// the client follows, or anything else, is closed.
func (c *Client) handshake(conn *net.UnixConn) {
	_ = conn.SetReadDeadline(time.Now().Add(AttachBound))
	stream, payload, err := frame.Read(conn, make([]byte, frame.MaxPayload))
	if err != nil || stream != frame.StreamAttach {
		_ = conn.Close()
		return
	}
	_ = conn.SetReadDeadline(time.Time{})
	c.mu.Lock()
	sp := c.tokens[string(payload)]
	delete(c.tokens, string(payload))
	c.mu.Unlock()
	if sp == nil || !sp.attached(conn) {
		_ = conn.Close()
	}
}
