// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package desktop is the cyfr side of the CYFR app: the private messages
// between the app's main process and the cyfr program it starts
// (tests/fixtures/desktop-process.json), and the service that program runs,
// the chooser pages and the device's pages on literal loopback.
package desktop

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/signal"
	"slices"
	"strconv"
	"sync"
	"syscall"

	"github.com/cyfr/codex/internal/account"
)

// Version is the one version of the messages: every message carries it,
// and a message without it or with another is refused.
const Version = 2

// MaxLine bounds one message line in either direction.
const MaxLine = 64 << 10

// The messages cyfr sends the app's main process.
const (
	// Ready names the first page: the chooser, its run token in the
	// fragment; and, for the CYFR app, the rail's page and Update CYFR's,
	// the read token in each fragment, which reads the list of CYFRs and
	// the update's offer and changes nothing.
	TypeReady = "ready"
	// Home names the CYFR selected, the account service approved for it and
	// how to reach it, as a numbered attempt; main answers the attempt it
	// holds current, home-ready, with its number.
	TypeHome = "home"
	// Opened says cyfr committed the CYFR home proposed, naming it and its
	// attempt: main holds it as selected from then on, and until then
	// takes cyfr's next proposal.
	TypeOpened = "opened"
	// Locked says the device locked, naming the CYFR cyfr holds committed,
	// if any, as home names one: main's lock waits for it, and main keeps
	// to that CYFR, or none, from then on.
	TypeLocked = "locked"
	// Ending says the box's screen shell is ending: its last lock says it
	// in place of locked, and the shell says nothing after it. main closes
	// its windows at once and ends, opening nothing more for it.
	TypeEnding = "ending"
	// Left answers main's leave of the same id once cyfr let go of the
	// CYFR committed, every session of the device's there ended: it is the
	// one answer that ends a departure, and a locked is none.
	TypeLeft = "left"
	// Erase asks main to clear, idempotently, what it keeps for home: its
	// content storage, or with account the ceremony's storage of that
	// account service at it. main answers erased with the same id.
	TypeErase = "erase"
)

// The messages the app's main process sends cyfr.
const (
	TypeHomeReady = "home-ready"
	TypeLock      = "lock"
	// Leave locks and lets go of the CYFR committed, numbered by main as
	// one departure of the run: main sends it once it cleared what it kept
	// of that CYFR, and cyfr answers left with its id, after the locked
	// its lock says, which then names none.
	TypeLeave    = "leave"
	TypeShutdown = "shutdown"
	// Forget is the person's confirmed Forget of the CYFR at home on this
	// computer, which main sends only once it left that CYFR: cyfr marks it
	// being forgotten and asks main to erase each of its stores (erase).
	TypeForget = "forget"
	// Erased answers erase of the same id: ok once that store is empty.
	TypeErased = "erased"
	// Update is the person's yes on Update CYFR to the offer it showed,
	// by its number: main sends it from that window's own page alone, and
	// cyfr starts only the offer it holds under that number, once.
	TypeUpdate = "update"
	// UpdateClosed says the Update CYFR window closed: the offer it showed
	// is dropped.
	TypeUpdateClosed = "update-closed"
	// Name is the account the person confirmed with at the passkey prompt
	// of a ceremony for the CYFR at home, by its handle: cyfr keeps it in
	// that CYFR's entry of the list (shell.Homes.Name).
	TypeName = "name"
)

// fields is each message's fields beyond version and type, those that may
// be absent marked optional.
var fields = map[string]struct{ required, optional []string }{
	TypeReady:        {required: []string{"url"}, optional: []string{"rail", "update"}},
	TypeHome:         {required: []string{"home", "account", "attempt"}, optional: []string{"setup", "invite", "proxy"}},
	TypeOpened:       {required: []string{"home", "attempt"}},
	TypeLocked:       {optional: []string{"home", "account"}},
	TypeEnding:       {},
	TypeLeft:         {required: []string{"id"}},
	TypeErase:        {required: []string{"id", "home"}, optional: []string{"account"}},
	TypeHomeReady:    {required: []string{"home", "attempt"}},
	TypeLock:         {},
	TypeLeave:        {required: []string{"id"}},
	TypeShutdown:     {},
	TypeForget:       {required: []string{"home"}},
	TypeErased:       {required: []string{"id", "ok"}},
	TypeUpdate:       {required: []string{"offer"}},
	TypeUpdateClosed: {},
	TypeName:         {required: []string{"home", "name"}},
}

var fromMain = []string{TypeHomeReady, TypeLock, TypeLeave, TypeShutdown, TypeForget, TypeErased, TypeUpdate, TypeUpdateClosed, TypeName}

// Message is one message in either direction. Attempt is a proposal's
// number, from 1, and ID a departure's (leave and left), from 1.
type Message struct {
	Type    string
	URL     string
	Home    string
	Account string
	Attempt uint64
	ID      uint64
	// Rail and Update are ready's addresses of the rail's page and of
	// Update CYFR's; OK is erased's answer and Offer update's number.
	Rail   string
	Update string
	OK     bool
	Offer  uint64
	// Setup is the setup token of a CYFR on this computer that no one is
	// set up at yet: on the passkey road main opens its setup page with
	// it, in the address's fragment alone, where the first person is made.
	Setup string
	// Invite is the invitation code of a link that carries one
	// (link.Invite): on the passkey road main opens the CYFR's invitation
	// page with it, in the address's fragment alone.
	Invite string
	// Proxy is the engine's route to a CYFR reached by its link,
	// socks5://127.0.0.1:<port> (link.ServeSOCKS): main gives that CYFR's
	// sessions this proxy alone, its own loopback bypass taken away.
	Proxy string
	// Name is name's account, by its handle (account.IsHandle).
	Name string
}

// maxWhole is the largest whole number both sides read exactly, a
// JavaScript number's.
const maxWhole = 1<<53 - 1

// Refusal is why a line is not a message this side reads.
type Refusal struct{ Reason string }

func (r *Refusal) Error() string { return "not a message from the app: " + r.Reason }

// ErrRefused matches every *Refusal.
var ErrRefused = errors.New("not a message from the app")

func (r *Refusal) Is(target error) bool { return target == ErrRefused }

func refuse(reason string) error { return &Refusal{Reason: reason} }

// ReadFromMain reads one line main sent: a JSON object of exactly its
// type's fields, of this Version, of a type main sends.
func ReadFromMain(line []byte) (Message, error) {
	if len(line) > MaxLine {
		return Message{}, refuse("size")
	}
	var m map[string]json.RawMessage
	dec := json.NewDecoder(bytes.NewReader(line))
	if dec.Decode(&m) != nil || m == nil || dec.Decode(new(json.RawMessage)) != io.EOF {
		return Message{}, refuse("shape")
	}
	v, ok := m["version"]
	if !ok {
		return Message{}, refuse("version")
	}
	if string(v) != strconv.Itoa(Version) {
		return Message{}, refuse("version")
	}
	var typ string
	if json.Unmarshal(m["type"], &typ) != nil || !slices.Contains(fromMain, typ) {
		return Message{}, refuse("type")
	}
	want := fields[typ]
	if len(m) != 2+len(want.required) {
		return Message{}, refuse("fields")
	}
	msg := Message{Type: typ}
	for _, f := range want.required {
		raw, ok := m[f]
		if !ok {
			return Message{}, refuse("fields")
		}
		if f == "attempt" || f == "id" || f == "offer" {
			n := &msg.Attempt
			switch f {
			case "id":
				n = &msg.ID
			case "offer":
				n = &msg.Offer
			}
			if string(raw) == "null" || json.Unmarshal(raw, n) != nil || *n == 0 || *n > maxWhole {
				return Message{}, refuse("fields")
			}
			continue
		}
		if f == "ok" {
			if string(raw) != "true" && string(raw) != "false" {
				return Message{}, refuse("fields")
			}
			msg.OK = string(raw) == "true"
			continue
		}
		var s string
		if json.Unmarshal(raw, &s) != nil || s == "" {
			return Message{}, refuse("fields")
		}
		// The CYFR a forget or a name names is an origin in its one
		// spelling, and a name's account a handle.
		if f == "home" && (typ == TypeForget || typ == TypeName) && !account.IsHome(s) ||
			f == "name" && !account.IsHandle(s) {
			return Message{}, refuse("fields")
		}
		switch f {
		case "home":
			msg.Home = s
		case "name":
			msg.Name = s
		}
	}
	return msg, nil
}

// object is m as its line carries it.
func (m Message) object() (map[string]any, error) {
	want, ok := fields[m.Type]
	if !ok || slices.Contains(fromMain, m.Type) {
		return nil, fmt.Errorf("cyfr does not send %q", m.Type)
	}
	values := map[string]string{"url": m.URL, "rail": m.Rail, "update": m.Update, "home": m.Home, "account": m.Account,
		"setup": m.Setup, "invite": m.Invite, "proxy": m.Proxy}
	o := map[string]any{"version": Version, "type": m.Type}
	for _, f := range want.required {
		if f == "attempt" || f == "id" {
			n := m.Attempt
			if f == "id" {
				n = m.ID
			}
			if n == 0 {
				return nil, fmt.Errorf("%s needs %s", m.Type, f)
			}
			o[f] = n
			continue
		}
		if values[f] == "" {
			return nil, fmt.Errorf("%s needs %s", m.Type, f)
		}
		o[f] = values[f]
	}
	for _, f := range want.optional {
		if values[f] != "" {
			o[f] = values[f]
		}
	}
	return o, nil
}

// Writer sends cyfr's messages to main, one line each, whole, in the
// order they were given, by one writer of its own: Queue gives it a line
// and returns at once, so nothing that tells main waits on main reading
// its pipe. Once a write fails (main has gone, or its pipe ended), every
// later line is dropped and gone is called, once: what made the writer
// ends, as the app it talks to has.
type Writer struct {
	w    io.Writer
	gone func()

	mu     sync.Mutex
	queue  [][]byte
	failed bool
	wake   chan struct{}
}

// NewWriter writes to w, main's end of the private pipe, calling gone (nil
// calls nothing) at the first write that fails. A write to a pipe main
// closed is an error then, not the end of this process: SIGPIPE is
// ignored, so a lock goes on to end its sessions at the CYFR when main
// has gone.
func NewWriter(w io.Writer, gone func()) *Writer {
	signal.Ignore(syscall.SIGPIPE)
	wr := &Writer{w: w, gone: gone, wake: make(chan struct{}, 1)}
	go wr.write()
	return wr
}

// Queue gives m to be written after every line given before it and
// returns at once; it refuses what is not one of cyfr's messages.
func (w *Writer) Queue(m Message) error {
	line, err := encode(m)
	if err != nil {
		return err
	}
	w.mu.Lock()
	w.queue = append(w.queue, line)
	w.mu.Unlock()
	select {
	case w.wake <- struct{}{}:
	default:
	}
	return nil
}

// write writes what was given, in order, for as long as the process runs.
func (w *Writer) write() {
	for range w.wake {
		w.mu.Lock()
		lines := w.queue
		w.queue = nil
		w.mu.Unlock()
		for _, line := range lines {
			if !w.failed {
				_, err := w.w.Write(append(line, '\n'))
				if w.failed = err != nil; w.failed && w.gone != nil {
					w.gone()
				}
			}
		}
	}
}

// encode is m as one line, refused where it is not one of cyfr's messages.
func encode(m Message) ([]byte, error) {
	o, err := m.object()
	if err != nil {
		return nil, err
	}
	return json.Marshal(o)
}
