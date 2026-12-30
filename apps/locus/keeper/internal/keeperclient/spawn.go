// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// EventKind is what an Event says.
type EventKind int

// What a spawn's owner hears, in the order the package's doc gives: the
// keeper's events and the relay's, each in its own order, joined as they
// arrive, an exit held while the connection is open. Released, a Refused
// that carries no spawn id, or ChannelLost comes last.
const (
	// EventSpawned: the keeper made the spawn (SpawnID, UID, PID).
	EventSpawned EventKind = iota + 1
	// EventRefused: the keeper refused the spawn (Code), before it made
	// anything of it, or once made (SpawnID), which its release follows.
	EventRefused
	// EventAttached: the spawn's relay connected and presented its token.
	EventAttached
	// EventData: one frame's payload of one stream (Stream, Data), owed
	// the owner's word (Spawn.Taken) before the next frame is handed.
	EventData
	// EventControlClosed: the spawn's control channel ended.
	EventControlClosed
	// EventRelayClosed: the spawn's relay stream ended.
	EventRelayClosed
	// EventRelayFault: the relay sent what the codec refuses or its stdin
	// timed out (RelayStdinTimeout).
	EventRelayFault
	// EventExited: the spawn's leader ended (Exit).
	EventExited
	// EventGiveWay: the keeper asked the spawn's place to give way.
	EventGiveWay
	// EventHostRefused: the spawn asked for a host by name and did not reach it (Refused).
	EventHostRefused
	// EventReleased: the keeper retired the spawn; nothing of it is left.
	EventReleased
	// EventChannelLost: the keeper's channel is lost; nothing follows.
	EventChannelLost
)

// RelayStdinTimeout is the fault code for a relay that did not take stdin
// within WriteBound. The owner can retire the spawn while its pipes are open.
const RelayStdinTimeout = "stdin_timeout"

// Event is one thing a spawn's owner hears. It formats, under every verb,
// as its kind, spawn id, stream and size alone: a data event's bytes, a
// control frame's attempt keys among them, are never shown.
type Event struct {
	Kind    EventKind
	SpawnID string
	UID     int
	PID     int
	Code    string
	// Held is a spawn refused for room's account of its person's VM
	// (protocol.CodeNoMemory).
	Held   *protocol.Held
	Stream byte
	Data   []byte
	Exit   protocol.Exited
	// ExitAlreadyReported says the keeper already reported an exit when
	// stdin timed out. The held exit still follows the fault.
	ExitAlreadyReported bool
	// ExitBeforeRelease says the keeper reported this exit before this
	// client asked to release the spawn.
	ExitBeforeRelease bool
	// Refused is an EventHostRefused's.
	Refused protocol.RefusedHost
}

var kindNames = map[EventKind]string{
	EventSpawned: "spawned", EventRefused: "refused", EventAttached: "attached", EventData: "data",
	EventControlClosed: "control closed", EventRelayClosed: "relay closed", EventRelayFault: "relay fault",
	EventExited: "exited", EventGiveWay: "give way", EventHostRefused: "host refused", EventReleased: "released", EventChannelLost: "channel lost",
}

// String is the event's kind, spawn id, code, stream and size.
func (e Event) String() string {
	out := "event " + kindNames[e.Kind]
	if e.SpawnID != "" {
		out += " of spawn " + e.SpawnID
	}
	if e.Code != "" {
		out += " (" + e.Code + ")"
	}
	if e.Kind == EventData {
		out += fmt.Sprintf(", stream %d, %d bytes", e.Stream, len(e.Data))
	}
	return out
}

// Format is String under every verb.
func (e Event) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, e.String()) }

var (
	// ErrSpawnDone answers Next once a spawn's last event was read.
	ErrSpawnDone = errors.New("keeperclient: nothing more of the spawn follows")
	// ErrBusy refuses a write past the MaxWaitingWrites waiting for one
	// connection.
	ErrBusy = errors.New("keeperclient: as many writes as may wait for this connection already wait")
	// ErrStdinClosed refuses a write to a spawn's stdin that cannot reach
	// it any more.
	ErrStdinClosed = errors.New("keeperclient: the spawn's stdin is closed")
	// ErrStdinMayHaveBeenDelivered qualifies a stdin timeout in a write
	// that put at least one complete frame on the connection.
	ErrStdinMayHaveBeenDelivered = errors.New("keeperclient: a complete stdin frame may have reached the program")
	// ErrControlClosed refuses a control write to a spawn whose connection
	// is gone, or that has no control channel.
	ErrControlClosed = errors.New("keeperclient: the spawn's control channel is closed")
	// ErrRelayClosed refuses a relay write to a spawn whose relay stream is
	// not open.
	ErrRelayClosed = errors.New("keeperclient: the spawn's relay stream is closed")
	// ErrNotSpawned refuses a signal or a resize of a spawn the keeper has
	// not made, or has released.
	ErrNotSpawned = errors.New("keeperclient: the keeper holds no such spawn")
	// errNotWritten answers a write whose caller stopped waiting before its
	// writer began it.
	errNotWritten = errors.New("keeperclient: the write's caller stopped waiting before it began")
)

// Spawn is one spawn the client asked for: its owner's handle.
type Spawn struct {
	c       *Client
	id      string
	token   string
	place   string
	control bool

	// wake has a value when an event was pushed; reader has one when the
	// owner took, the drain began or the connection must end.
	wake   chan struct{}
	reader chan struct{}

	mu             sync.Mutex
	events         []Event
	done           bool // its last event is pushed
	spawnID        string
	releaseOnSpawn *int64
	releaseSent    bool
	released       bool // the keeper's `released` arrived
	conn           net.Conn
	attachedOnce   bool
	owed           int
	owingSince     time.Time
	ending         bool // its release asked or its exit reported
	drainTimer     *time.Timer
	draining       bool
	broken         bool // the connection was closed under its reader
	stdinTimedOut  bool // a stdin frame timed out on the live connection
	exit           *Event
	controlOpen    bool
	relayOpen      bool
	stdinEnded     bool // EndStdin's frame is queued: no stdin write follows it
	refusedMade    bool // the keeper refused it once made: nothing of it ran
	// lateAttach runs once DrainBound has passed since the keeper's
	// `released` of a spawn whose relay has not attached: until then the
	// release is not told, and a relay that attaches is read to its end
	// first.
	lateAttach *time.Timer
	pending    []*write
	waiting    int
	// writes are for the connection's writer, those of the relay stream apart,
	// which wait for the relay's word that the backend took the last: taken has a
	// value once it came.
	writes, relays chan *write
	taken          chan struct{}
	stop           chan struct{}
}

type write struct {
	ctx    context.Context
	stream byte
	frames [][]byte
	ends   bool       // the zero-length stdin frame, after which no stdin write is taken
	done   chan error // nil for the client's own
}

func newSpawn(c *Client, token, place string, control bool) *Spawn {
	return &Spawn{c: c, token: token, place: place, control: control, controlOpen: control,
		wake: make(chan struct{}, 1), reader: make(chan struct{}, 1)}
}

// String names the spawn by its spawn id alone.
func (s *Spawn) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.spawnID == "" {
		return "spawn (not yet made)"
	}
	return "spawn " + s.spawnID
}

// Format is String under every verb: no field of the spawn is shown.
func (s *Spawn) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, s.String()) }

// Cut is whether this client closed the spawn's live connection under its
// reader, so that what the connection had not read was lost. A connection
// its relay closed, or its reader had read to its end, was not cut.
func (s *Spawn) Cut() bool {
	defer fatal("Spawn.Cut")
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.broken
}

// SpawnID is the id the keeper gave the spawn, "" until it did.
func (s *Spawn) SpawnID() string {
	defer fatal("Spawn.SpawnID")
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.spawnID
}

// Next answers the spawn's next event, waiting for one until ctx ends; once
// its last event was read, ErrSpawnDone.
func (s *Spawn) Next(ctx context.Context) (Event, error) {
	defer fatal("Spawn.Next")
	for {
		s.mu.Lock()
		if len(s.events) > 0 {
			e := s.events[0]
			s.events[0] = Event{}
			s.events = s.events[1:]
			s.mu.Unlock()
			return e, nil
		}
		done := s.done
		s.mu.Unlock()
		if done {
			return Event{}, ErrSpawnDone
		}
		select {
		case <-s.wake:
		case <-ctx.Done():
			return Event{}, ctx.Err()
		}
	}
}

// push queues e for the owner.
func (s *Spawn) push(e Event) {
	s.mu.Lock()
	s.pushLocked(e)
	s.mu.Unlock()
}

func (s *Spawn) pushLocked(e Event) {
	if s.done {
		return
	}
	s.events = append(s.events, e)
	switch e.Kind {
	case EventReleased, EventChannelLost:
		s.done = true
	case EventRefused:
		s.done = e.SpawnID == ""
	}
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

// Taken is the owner's word that it took one data event: the next frame
// is handed then, and the one behind it read. A take restarts the drain's clock on what the owner
// still owes, and one that leaves nothing owed stops it: the next frame
// handed starts it anew.
func (s *Spawn) Taken() {
	defer fatal("Spawn.Taken")
	s.mu.Lock()
	if s.owed > 0 {
		s.owed--
		if s.owed > 0 {
			s.owingSince = time.Now()
		} else {
			s.owingSince = time.Time{}
		}
	}
	s.mu.Unlock()
	s.kickReader()
}

func (s *Spawn) kickReader() {
	select {
	case s.reader <- struct{}{}:
	default:
	}
}

// Write writes data to stream (frame.StreamStdin, StreamControl or
// StreamRelay) as frames of at most frame.MaxPayload, answered once its
// writer wrote it or the write failed, or when ctx ends. Empty data writes
// nothing: a zero-length frame would end the stream.
func (s *Spawn) Write(ctx context.Context, stream byte, data []byte) error {
	defer fatal("Spawn.Write")
	if len(data) == 0 {
		return nil
	}
	var frames [][]byte
	for len(data) > 0 {
		n := min(len(data), frame.MaxPayload)
		f, err := frame.Append(nil, stream, data[:n])
		if err != nil {
			return err
		}
		frames = append(frames, f)
		data = data[n:]
	}
	w := &write{ctx: ctx, stream: stream, frames: frames, done: make(chan error, 1)}
	if err := s.queue(w); err != nil {
		return err
	}
	select {
	case err := <-w.done:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

// EndStdin ends the spawn's standard input with a zero-length stdin frame,
// written after every write queued before it, and answered as Write is:
// once its writer wrote it or the write failed, or when ctx ends. No stdin
// write is taken after it.
func (s *Spawn) EndStdin(ctx context.Context) error {
	defer fatal("Spawn.EndStdin")
	f, _ := frame.Append(nil, frame.StreamStdin, nil)
	w := &write{ctx: ctx, stream: frame.StreamStdin, frames: [][]byte{f}, ends: true, done: make(chan error, 1)}
	if err := s.queue(w); err != nil {
		return err
	}
	select {
	case err := <-w.done:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

// CloseRelay ends the relay stream with a zero-length frame: no relay
// write is taken after it, and the relay's own end of the stream is not
// heard.
func (s *Spawn) CloseRelay() {
	defer fatal("Spawn.CloseRelay")
	f, _ := frame.Append(nil, frame.StreamRelay, nil)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conn != nil && s.relayOpen && !s.done {
		s.relayOpen = false
		s.handLocked(&write{stream: frame.StreamRelay, frames: [][]byte{f}})
	}
}

// queue holds w for the relay's attach, or hands it to the connection's
// writer, or refuses it.
func (s *Spawn) queue(w *write) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	closed := s.closedErrorLocked(w.stream)
	switch {
	case s.done || s.released || w.stream == frame.StreamStdin && s.stdinTimedOut:
		return closed
	case w.stream == frame.StreamControl && !s.control:
		return closed
	case w.stream == frame.StreamRelay && (s.conn == nil || !s.relayOpen):
		return closed
	case w.stream == frame.StreamStdin && s.stdinEnded:
		return closed
	case w.stream != frame.StreamStdin && w.stream != frame.StreamControl && w.stream != frame.StreamRelay:
		return frame.ErrUnknownStream
	case s.attachedOnce && s.conn == nil:
		return closed
	case s.waiting >= MaxWaitingWrites:
		return ErrBusy
	}
	s.waiting++
	if w.ends {
		s.stdinEnded = true
	}
	if s.conn == nil {
		s.pending = append(s.pending, w)
		return nil
	}
	s.handLocked(w)
	return nil
}

// handLocked gives w to the connection's writer; each of its channels holds
// every write that may wait at once, the client's own among them.
func (s *Spawn) handLocked(w *write) {
	to := s.writes
	if w.stream == frame.StreamRelay {
		to = s.relays
	}
	select {
	case to <- w:
	default:
		s.answerLocked(w, ErrBusy)
	}
}

func (s *Spawn) answerLocked(w *write, err error) {
	if w.done == nil {
		return
	}
	s.waiting--
	w.done <- err
}

func (s *Spawn) closedErrorLocked(stream byte) error {
	switch stream {
	case frame.StreamControl:
		return ErrControlClosed
	case frame.StreamRelay:
		return ErrRelayClosed
	default:
		if s.stdinTimedOut {
			return fmt.Errorf("%w: %w", ErrStdinClosed, os.ErrDeadlineExceeded)
		}
		return ErrStdinClosed
	}
}

// Release asks the keeper to retire the spawn after a grace of graceMs, at
// most once: a release asked before the keeper made the spawn follows its
// `spawned`, with the shortest grace asked, and one of a spawn the keeper
// is retiring already asks nothing.
func (s *Spawn) Release(graceMs int64) {
	defer fatal("Spawn.Release")
	s.mu.Lock()
	if s.done || s.released || s.releaseSent {
		s.mu.Unlock()
		return
	}
	if s.spawnID == "" {
		if s.releaseOnSpawn == nil || graceMs < *s.releaseOnSpawn {
			s.releaseOnSpawn = &graceMs
		}
		s.mu.Unlock()
		return
	}
	line := s.releaseLocked(graceMs)
	s.mu.Unlock()
	s.sendRelease(line)
}

// releaseLocked answers the release's line, and marks it sent and the
// spawn's end under way. A release the keeper would refuse, a grace past
// protocol.MaxGraceMs, is logged and leaves the spawn as it was, a later
// release still to be sent.
func (s *Spawn) releaseLocked(graceMs int64) []byte {
	line, err := encode(protocol.Request{Type: protocol.TypeRelease, SpawnID: s.spawnID, GraceMs: &graceMs})
	if err != nil {
		s.c.log.Error("a spawn was not released: a grace of %d ms is past what the keeper accepts", graceMs)
		return nil
	}
	s.releaseSent = true
	s.ending = true
	s.watchDrainLocked()
	return line
}

func (s *Spawn) sendRelease(line []byte) {
	if line != nil {
		_ = s.c.send(line)
	}
}

// Signal asks the keeper to signal the spawn's leader with sig, one of
// the signals a signal request may name (protocol.ParseRequest).
func (s *Spawn) Signal(sig string) error {
	defer fatal("Spawn.Signal")
	s.mu.Lock()
	spawnID, gone := s.spawnID, s.done || s.released
	s.mu.Unlock()
	if spawnID == "" || gone {
		return ErrNotSpawned
	}
	line, err := encode(protocol.Request{Type: protocol.TypeSignal, SpawnID: spawnID, Sig: sig})
	if err != nil {
		return err
	}
	return s.c.send(line)
}

// Resize asks the keeper to set the spawn's pseudo-terminal to rows and
// cols, bounded as a spawn's pty (protocol.ParseRequest), which the kernel
// signals to its foreground process group. Like Signal it is unanswered
// but for a refusal, which changes nothing the client follows.
func (s *Spawn) Resize(rows, cols uint64) error {
	defer fatal("Spawn.Resize")
	s.mu.Lock()
	spawnID, gone := s.spawnID, s.done || s.released
	s.mu.Unlock()
	if spawnID == "" || gone {
		return ErrNotSpawned
	}
	line, err := encode(protocol.Request{Type: protocol.TypeResize, SpawnID: spawnID, Rows: &rows, Cols: &cols})
	if err != nil {
		return err
	}
	return s.c.send(line)
}

// spawned is the keeper's `spawned`: the owner hears it, and a release
// asked before it is sent now.
func (s *Spawn) spawned(r protocol.Spawned) {
	s.c.follow(s, r.SpawnID)
	s.mu.Lock()
	s.spawnID = r.SpawnID
	s.pushLocked(Event{Kind: EventSpawned, SpawnID: r.SpawnID, UID: r.UID, PID: r.PID})
	var line []byte
	if s.releaseOnSpawn != nil && !s.releaseSent {
		line = s.releaseLocked(*s.releaseOnSpawn)
	}
	s.mu.Unlock()
	s.sendRelease(line)
}

// refused is the keeper's refusal of the spawn: one it made nothing of is
// gone, and one it made (spawnID) is the keeper's to retire, followed by
// its spawn id until its `released`, with nothing asked of it.
func (s *Spawn) refused(code, spawnID string, held *protocol.Held) {
	if spawnID == "" {
		s.c.forget(s, "")
		s.mu.Lock()
		s.refuseHeldLocked()
		s.pushLocked(Event{Kind: EventRefused, Code: code, Held: held})
		s.mu.Unlock()
		return
	}
	s.c.follow(s, spawnID)
	s.mu.Lock()
	s.spawnID = spawnID
	s.releaseSent = true
	s.ending = true
	s.refusedMade = true
	s.pushLocked(Event{Kind: EventRefused, Code: code, SpawnID: spawnID, Held: held})
	s.mu.Unlock()
}

// refuseHeldLocked refuses every write held for a relay that never
// attached.
func (s *Spawn) refuseHeldLocked() {
	for _, w := range s.pending {
		s.answerLocked(w, s.closedErrorLocked(w.stream))
	}
	s.pending = nil
}

// exited is the keeper's `exited`, held so that it follows what the relay
// carried: while the relay's connection is open, until it ends; and, of a
// spawn with no control channel, while no relay has attached, until one
// attaches and its connection ends, or until the release is told with none
// attached (releasedByKeeper, noLateAttach). The package comment says why
// the two kinds differ. Each wait ends at a bound there is: the
// connection's end, which from the exit's report an owner that takes
// nothing meets at DrainBound (watchDrainLocked) and a relay that stays
// open at DrainBound from the keeper's `released`; the late attach's
// DrainBound from that `released`; or the channel's loss.
func (s *Spawn) exited(r protocol.Exited) {
	s.mu.Lock()
	defer s.mu.Unlock()
	e := Event{Kind: EventExited, SpawnID: r.SpawnID, Exit: r, ExitBeforeRelease: !s.releaseSent}
	if s.conn != nil || !s.control && !s.attachedOnce {
		s.exit = &e
		s.ending = true
		s.watchDrainLocked()
		return
	}
	s.pushLocked(e)
}

// releasedByKeeper is the keeper's `released`, sent once the relay has
// ended: what the connection still holds is read to its end and handed to
// the owner without its word, then the streams' ends, a held exit and the
// release. A relay can end before this client's handshake of its
// connection, which the relay never waits for: a spawn whose relay has not
// attached waits DrainBound for it, its writes refused now, and a relay
// that attaches in that time is read to its end, then released; one that
// does not is released at the bound, and a later attach is refused. A
// spawn the keeper refused once made, of which nothing ran, is released at
// once.
func (s *Spawn) releasedByKeeper() {
	s.mu.Lock()
	if s.released || s.done {
		s.mu.Unlock()
		return
	}
	s.released = true
	if s.conn != nil {
		s.draining = true
		_ = s.conn.SetReadDeadline(time.Now().Add(DrainBound))
		s.mu.Unlock()
		s.kickReader()
		return
	}
	s.refuseHeldLocked()
	if !s.attachedOnce && !s.refusedMade {
		s.lateAttach = time.AfterFunc(DrainBound, s.noLateAttach)
		s.mu.Unlock()
		return
	}
	if s.exit != nil {
		s.pushLocked(*s.exit)
		s.exit = nil
	}
	s.pushLocked(Event{Kind: EventReleased, SpawnID: s.spawnID})
	spawnID := s.spawnID
	s.mu.Unlock()
	s.c.forget(s, spawnID)
}

// noLateAttach is DrainBound passed since the keeper's `released` with no
// relay attached: the release is told, and the spawn forgotten.
func (s *Spawn) noLateAttach() {
	s.mu.Lock()
	if s.lateAttach == nil || s.attachedOnce || s.done {
		s.mu.Unlock()
		return
	}
	s.lateAttach = nil
	if s.exit != nil {
		s.pushLocked(*s.exit)
		s.exit = nil
	}
	s.pushLocked(Event{Kind: EventReleased, SpawnID: s.spawnID})
	spawnID := s.spawnID
	s.mu.Unlock()
	s.c.forget(s, spawnID)
}

// channelLost is the channel's loss: the owner hears it last, every write
// waiting is refused, a wait for a late attach ends, and the connection
// closes.
func (s *Spawn) channelLost() {
	s.mu.Lock()
	s.refuseHeldLocked()
	if s.lateAttach != nil {
		s.lateAttach.Stop()
		s.lateAttach = nil
	}
	s.pushLocked(Event{Kind: EventChannelLost, SpawnID: s.spawnID})
	conn := s.conn
	s.mu.Unlock()
	if conn != nil {
		_ = conn.Close()
	}
	s.kickReader()
}

// attached gives the spawn its relay's connection, and answers false for a
// spawn that cannot take it: one already attached, released or done.
func (s *Spawn) attached(conn net.Conn) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.done || s.attachedOnce || s.released && s.lateAttach == nil {
		return false
	}
	s.attachedOnce = true
	s.conn = conn
	s.relayOpen = s.control
	if s.released {
		// A relay that ended before its handshake: what its connection
		// holds is read to its end without the owner's word, within
		// DrainBound, then the release is told (connGone). Nothing is
		// written to a relay that has ended.
		s.lateAttach.Stop()
		s.lateAttach = nil
		s.draining = true
		_ = conn.SetReadDeadline(time.Now().Add(DrainBound))
		s.pushLocked(Event{Kind: EventAttached, SpawnID: s.spawnID})
		go s.readLoop(conn)
		return true
	}
	s.writes, s.relays = make(chan *write, MaxWaitingWrites+2), make(chan *write, MaxWaitingWrites+2)
	s.taken = make(chan struct{}, 1)
	s.stop = make(chan struct{})
	s.pushLocked(Event{Kind: EventAttached, SpawnID: s.spawnID})
	go (&writer{s: s, conn: conn, writes: s.writes, relays: s.relays, taken: s.taken, stop: s.stop, free: true}).run()
	for _, w := range s.pending {
		s.handLocked(w)
	}
	s.pending = nil
	if s.control {
		// The relay sends nothing on the relay stream until the client
		// has: the zero-length frame opens it and ends nothing.
		f, _ := frame.Append(nil, frame.StreamRelay, nil)
		s.handLocked(&write{stream: frame.StreamRelay, frames: [][]byte{f}})
	}
	s.watchDrainLocked()
	go s.readLoop(conn)
	return true
}

// writer writes one connection's writes. Those of the relay stream go in the order
// they came, a frame at a time, each once the relay's word came that the backend
// took the last, however long that takes; any other write goes before the next of
// them. So the backend has one frame that it did not take, and nothing else waits
// behind that. A write whose caller stopped waiting before it begins is not written.
//
// The relay reads every frame as it comes. A stdin frame that it does not take within
// WriteBound is told before retirement, with the streams still open; any other is the
// client's own cut, which closes the connection under its reader. Any other failure is
// the connection's end, which its reader reads. After a failed write nothing more is
// written on the connection: each later write is answered at once with that failure.
type writer struct {
	s              *Spawn
	conn           net.Conn
	writes, relays <-chan *write
	taken, stop    <-chan struct{}

	// relay is the relay stream's write in progress, and free that the backend took
	// all that was sent of the stream.
	relay  *write
	free   bool
	failed error // the write that failed, which every later one is answered with
}

func (w *writer) run() {
	for {
		relays := w.relays
		if w.relay != nil {
			relays = nil
			if w.free || w.failed != nil {
				w.next()
				continue
			}
		}
		select {
		case <-w.stop:
			w.refuse()
			return
		case one := <-w.writes:
			w.whole(one)
		case one := <-relays:
			if err := w.unwritten(one); err != nil {
				w.answer(one, err, false)
			} else {
				w.relay = one
			}
		case <-w.taken:
			w.free = true
		}
	}
}

// next goes on with the relay stream's write, after another stream's that waits: its
// next frame, or its answer once all of it was taken.
func (w *writer) next() {
	select {
	case one := <-w.writes:
		w.whole(one)
		return
	default:
	}
	one := w.relay
	if w.failed == nil && len(one.frames) > 0 {
		f := one.frames[0]
		one.frames = one.frames[1:]
		w.free = len(f) == frame.HeaderSize
		w.write(one.stream, f)
		return
	}
	w.relay = nil
	w.answer(one, w.failed, false)
}

// whole writes all of a write.
func (w *writer) whole(one *write) {
	err, complete := w.unwritten(one), false
	if err == nil {
		for _, f := range one.frames {
			complete = w.write(one.stream, f) || complete
			if w.failed != nil {
				break
			}
		}
		err = w.failed
	}
	w.answer(one, err, complete)
}

// unwritten is why a write is not begun, or nil.
func (w *writer) unwritten(one *write) error {
	if w.failed == nil && one.ctx != nil && one.ctx.Err() != nil {
		return errNotWritten
	}
	return w.failed
}

// write writes one frame of stream, and answers whether all of it went.
func (w *writer) write(stream byte, f []byte) bool {
	_ = w.conn.SetWriteDeadline(time.Now().Add(WriteBound))
	n, err := w.conn.Write(f)
	if w.failed = err; errors.Is(err, os.ErrDeadlineExceeded) {
		if stream == frame.StreamStdin {
			w.s.stdinTimeout(w.conn)
		} else {
			w.s.breakConn(w.conn)
		}
	}
	return n == len(f)
}

// answer answers a write with what became of it, complete being whether a whole frame of
// it went.
func (w *writer) answer(one *write, err error, complete bool) {
	switch {
	case err == nil, errors.Is(err, errNotWritten):
	case one.stream == frame.StreamStdin:
		// The cause is kept under ErrStdinClosed: a frame the relay did not take
		// within WriteBound is os.ErrDeadlineExceeded, which a relay that ended, its
		// spawn gone, is not.
		if complete && errors.Is(err, os.ErrDeadlineExceeded) {
			err = fmt.Errorf("%w: %w: %w", ErrStdinClosed, ErrStdinMayHaveBeenDelivered, err)
		} else {
			err = fmt.Errorf("%w: %w", ErrStdinClosed, err)
		}
	default:
		err = fmt.Errorf("keeperclient: a write to the spawn's relay failed: %w", err)
	}
	w.s.mu.Lock()
	w.s.answerLocked(one, err)
	w.s.mu.Unlock()
}

// refuse refuses what is left as the connection ends.
func (w *writer) refuse() {
	w.s.mu.Lock()
	defer w.s.mu.Unlock()
	if w.relay != nil {
		w.s.answerLocked(w.relay, ErrRelayClosed)
	}
	for {
		select {
		case one := <-w.writes:
			w.s.answerLocked(one, w.s.closedErrorLocked(one.stream))
		case one := <-w.relays:
			w.s.answerLocked(one, w.s.closedErrorLocked(one.stream))
		default:
			return
		}
	}
}

// readLoop reads the connection a frame at a time and hands its owner what it carried, in
// the connection's order: the next only once the owner took the last, or, from the
// keeper's `released` or a cut, without its word until the connection ends, within
// DrainBound. It waits for that word with the next frame read, and not before it reads it:
// that a piece was taken is a write's to hear, which the owner may be waiting for as it
// owes. Its end, a fault among the ways, is the connection's, after what came before it.
func (s *Spawn) readLoop(conn net.Conn) {
	// The frame that comes: its header, and its payload once that is in, of which came
	// is there. The payload is made as long as it is and handed as it is, so a connection
	// holds one frame that comes and one that its owner has.
	var header [frame.HeaderSize]byte
	var stream byte
	var payload []byte
	begun, came := 0, 0
	for {
		into := header[begun:]
		if begun == len(header) {
			into = payload[came:]
		}
		n, end := conn.Read(into)
		fault := false
		if begun < len(header) {
			if begun += n; begun == len(header) {
				var length int
				var err error
				stream, length, err = frame.Begins(header)
				if fault = err != nil; !fault {
					payload, came = make([]byte, length), 0
				}
			}
		} else {
			came += n
		}
		whole := !fault && begun == len(header) && came == len(payload)
		if (whole && stream != frame.StreamTaken || fault || end != nil) && s.waitsForOwner() {
			s.connGone(conn, false)
			return
		}
		if fault || whole && !s.take(stream, payload) {
			s.connGone(conn, true)
			return
		}
		if whole {
			begun, payload = 0, nil
		}
		if end != nil {
			s.mu.Lock()
			draining := s.draining
			s.mu.Unlock()
			if draining && errors.Is(end, os.ErrDeadlineExceeded) {
				s.c.log.Warn("a released spawn's relay left its connection open past %v: it is closed, and what it had not read is lost", DrainBound)
			}
			s.connGone(conn, false)
			return
		}
	}
}

// waitsForOwner waits until the owner owes nothing, or its word is not waited for any
// more, and answers whether the spawn is done.
func (s *Spawn) waitsForOwner() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	for s.owed > 0 && !s.draining && !s.done && !s.broken {
		s.mu.Unlock()
		<-s.reader
		s.mu.Lock()
	}
	return s.done
}

// stdinTimeout leaves the relay open while the owner retires the spawn.
// Closing its pipes first could make a leader exit on EOF or a broken pipe.
func (s *Spawn) stdinTimeout(conn net.Conn) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conn == conn {
		s.stdinTimedOut = true
		s.pushLocked(Event{Kind: EventRelayFault, SpawnID: s.spawnID, Code: RelayStdinTimeout, ExitAlreadyReported: s.exit != nil})
	}
}

// breakConn closes conn under its reader, which then reads its end
// whatever the owner owes: what the connection delivered before is
// handed already, and what its socket held unread is lost with it. Only a
// connection still the spawn's live one is so cut (Cut): one its reader
// has ended, its end read, lost nothing. The lock is held until the close
// is done: it wakes the reader before then, which would tell the owner of
// a connection not closed yet (connGone).
func (s *Spawn) breakConn(conn net.Conn) {
	s.mu.Lock()
	if s.conn == conn {
		s.broken = true
	}
	_ = conn.Close()
	s.mu.Unlock()
	s.kickReader()
}

// take takes one whole frame of the spawn's: bytes for its owner are handed on, one event
// that is owed for, and a stream's end is told. It answers false for one that the spawn may
// not send.
func (s *Spawn) take(stream byte, payload []byte) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	switch {
	case (stream == frame.StreamStdout || stream == frame.StreamStderr) && len(payload) == 0:
	case stream == frame.StreamStdout || stream == frame.StreamStderr,
		s.control && (stream == frame.StreamControl || stream == frame.StreamRelay) && len(payload) > 0:
		s.pushLocked(Event{Kind: EventData, SpawnID: s.spawnID, Stream: stream, Data: payload})
		s.owed++
		if s.owingSince.IsZero() {
			s.owingSince = time.Now()
		}
	case s.control && stream == frame.StreamControl:
		if s.controlOpen {
			s.controlOpen = false
			s.pushLocked(Event{Kind: EventControlClosed, SpawnID: s.spawnID})
		}
	case s.control && stream == frame.StreamTaken && len(payload) == 0:
		select {
		case s.taken <- struct{}{}:
		default:
		}
	case s.control && stream == frame.StreamRelay:
		if s.relayOpen {
			s.relayOpen = false
			s.pushLocked(Event{Kind: EventRelayClosed, SpawnID: s.spawnID})
		}
	default:
		return false
	}
	return true
}

// connGone closes conn, the connection its reader has ended, and then ends
// what it held: its writer, whose waiting writes are refused; a control
// spawn's control channel and relay stream, each heard once; the exit,
// a protocol fault and, released already, the release. The connection is
// closed before the owner hears any of this, so EventReleased means
// nothing of the spawn is left.
func (s *Spawn) connGone(conn net.Conn, fault bool) {
	s.mu.Lock()
	s.conn = nil
	_ = conn.Close()
	s.owed = 0
	s.owingSince = time.Time{}
	if s.stop != nil {
		close(s.stop)
		s.stop = nil
	}
	if s.drainTimer != nil {
		s.drainTimer.Stop()
		s.drainTimer = nil
	}
	if s.controlOpen {
		s.controlOpen = false
		s.pushLocked(Event{Kind: EventControlClosed, SpawnID: s.spawnID})
	}
	if s.relayOpen {
		s.relayOpen = false
		s.pushLocked(Event{Kind: EventRelayClosed, SpawnID: s.spawnID})
	}
	if s.exit != nil {
		s.pushLocked(*s.exit)
		s.exit = nil
	}
	if fault && !s.stdinTimedOut {
		s.pushLocked(Event{Kind: EventRelayFault, SpawnID: s.spawnID})
	}
	released := s.released
	if released {
		s.pushLocked(Event{Kind: EventReleased, SpawnID: s.spawnID})
	}
	spawnID := s.spawnID
	s.mu.Unlock()
	if released {
		s.c.forget(s, spawnID)
	}
}

// watchDrainLocked checks, once the spawn's end is under way and while its
// connection is open, that its owner owing its word has taken something
// within DrainBound: one check at a time, each at the instant the owner's
// bound would pass.
func (s *Spawn) watchDrainLocked() {
	if !s.ending || s.conn == nil || s.released || s.drainTimer != nil || s.stdinTimedOut && s.exit == nil {
		return
	}
	wait := DrainBound
	if s.owed > 0 {
		wait = max(time.Until(s.owingSince.Add(DrainBound)), 0)
	}
	s.drainTimer = time.AfterFunc(wait, s.drainBound)
}

func (s *Spawn) drainBound() {
	s.mu.Lock()
	s.drainTimer = nil
	conn := s.conn
	if conn == nil || s.released || s.stdinTimedOut && s.exit == nil {
		s.mu.Unlock()
		return
	}
	if s.owed > 0 && time.Since(s.owingSince) >= DrainBound {
		s.mu.Unlock()
		s.c.log.Warn("a spawn's owner took nothing of what it was told for %v after its end began: its connection is closed and what the connection had not read is lost", DrainBound)
		s.breakConn(conn)
		return
	}
	s.watchDrainLocked()
	s.mu.Unlock()
}
