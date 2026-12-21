// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package desktop is the cyfr side of the CYFR app: the private messages
// between the app's main process and the cyfr program it starts
// (tests/fixtures/desktop-process.json), and the service that program runs,
// the chooser pages and the device's pages on literal loopback.
package desktop

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/signal"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"unicode"
	"unicode/utf8"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
)

// Version is the one version of the messages: every message carries it,
// and a message without it or with another is refused.
const Version = 2

// MaxLine bounds one message line in either direction.
const MaxLine = 64 << 10

// The messages cyfr sends the app's main process.
const (
	// Ready names the first page: the chooser, its run token in the
	// fragment; the update card's page, and, with an account signed in and on
	// a box's screen, the rail's, the read token in each fragment, which reads
	// the list of CYFRs and what an update shows and changes nothing.
	TypeReady = "ready"
	// SignedIn says the CYFR app's account signed in and its key open: main
	// shows the rail, at its address, and the chooser.
	TypeSignedIn = "signed-in"
	// SignedOut says no account's key is open, nobody signed in or the one
	// signed in locked: main closes all it shows, the rail and the passkey's
	// page too, and shows the sign-in.
	TypeSignedOut = "signed-out"
	// Listed and Unlisted say the list of CYFRs of the account signed in
	// holds one or more, or none, as it comes and goes: main shows the rail
	// as the list at the window's left beside one, and as a foot under the
	// page beside none. Each is told after ready, in the hold that changes
	// the list (Service.tellList), so in its place among the other
	// messages, and never once cyfr ends.
	TypeListed   = "listed"
	TypeUnlisted = "unlisted"
	// NotSignedIn says an opening of the passkey's page came to nothing,
	// which the sign-in's page now says: main shows that page again where it
	// stands, keeping what its page holds, the proof its forms carry among
	// it. It is no sign-out: the sign-in's pages are the same.
	TypeNotSignedIn = "not-signed-in"
	// Account asks main to show the account service's passkey page at url in
	// the app's window, numbered id: one opening, which main answers once, by
	// account-done or account-failed of that id.
	TypeAccount = "account"
	// Home names the CYFR selected and how to reach it, as a numbered
	// attempt; main answers the attempt it holds current, home-ready, with
	// its number.
	TypeHome = "home"
	// Opened says cyfr committed the CYFR home proposed, naming it and its
	// attempt: main holds it as selected from then on, and until then
	// takes cyfr's next proposal. In the CYFR app its url signs the app's
	// pages in there, once, and main loads it: no page is ever given it. A
	// box's screen goes on to the device's pages itself.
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
	// UpdateShown says an update has something to say beside its control,
	// and UpdateHidden that it has nothing more: main shows the card's page,
	// or closes it.
	TypeUpdateShown  = "update-shown"
	TypeUpdateHidden = "update-hidden"
)

// The messages the app's main process sends cyfr.
const (
	// Store is main's first message to the CYFR app's cyfr, which says
	// ready only once it has it: key is the wrapping key the system's key
	// store keeps for this person (Electron's safeStorage), absent where the
	// app uses none.
	TypeStore     = "store"
	TypeHomeReady = "home-ready"
	TypeLock      = "lock"
	// Leave locks and lets go of the CYFR committed, numbered by main as
	// one departure of the run: main sends it once it cleared what it kept
	// of that CYFR, and cyfr answers left with its id, after the locked
	// its lock says, which then names none.
	TypeLeave    = "leave"
	TypeShutdown = "shutdown"
	// Forget is the person's confirmed Forget of the CYFR at home on this
	// computer, which main sends only once it left that CYFR.
	TypeForget = "forget"
	// Name is what the person calls the CYFR at home on this computer.
	TypeName = "name"
	// SignOut is the person's Sign out.
	TypeSignOut = "sign-out"
	// AccountDone is the fragment the passkey page ended at (tests/
	// fixtures/app_sign_in.json, dones and nones), and AccountFailed that
	// main did not show its page or lost it, each of the opening id.
	TypeAccountDone   = "account-done"
	TypeAccountFailed = "account-failed"
	// UpdatePressed is the person's press on the update's control, on the
	// card's Try again or on Check for updates, step the one it named
	// (StepApp, StepStack, StepCheck).
	TypeUpdatePressed = "update-pressed"
	// Update is the person's yes to the question the card shows, by its
	// number: main sends it from the card's own page alone, and cyfr starts
	// only what the question it shows under that number asked, once.
	TypeUpdate = "update"
	// UpdateClosed says the person closed the card, or its line has stood
	// its while.
	TypeUpdateClosed = "update-closed"
)

// fields is each message's fields beyond version and type, those that may
// be absent marked optional.
var fields = map[string]struct{ required, optional []string }{
	TypeReady:         {required: []string{"url"}, optional: []string{"rail", "update"}},
	TypeSignedIn:      {required: []string{"rail"}},
	TypeSignedOut:     {},
	TypeListed:        {},
	TypeUnlisted:      {},
	TypeNotSignedIn:   {},
	TypeAccount:       {required: []string{"id", "url"}},
	TypeHome:          {required: []string{"home", "attempt"}, optional: []string{"proxy"}},
	TypeOpened:        {required: []string{"home", "attempt"}, optional: []string{"url"}},
	TypeLocked:        {optional: []string{"home"}},
	TypeEnding:        {},
	TypeLeft:          {required: []string{"id"}},
	TypeStore:         {optional: []string{"key"}},
	TypeHomeReady:     {required: []string{"home", "attempt"}},
	TypeLock:          {},
	TypeLeave:         {required: []string{"id"}},
	TypeShutdown:      {},
	TypeForget:        {required: []string{"home"}},
	TypeName:          {required: []string{"home", "name"}},
	TypeSignOut:       {},
	TypeAccountDone:   {required: []string{"id", "fragment"}},
	TypeAccountFailed: {required: []string{"id"}},
	TypeUpdateShown:   {},
	TypeUpdateHidden:  {},
	TypeUpdatePressed: {required: []string{"step"}},
	TypeUpdate:        {required: []string{"offer"}},
	TypeUpdateClosed:  {},
}

var fromMain = []string{TypeStore, TypeHomeReady, TypeLock, TypeLeave, TypeShutdown, TypeForget, TypeName, TypeSignOut,
	TypeAccountDone, TypeAccountFailed, TypeUpdatePressed, TypeUpdate, TypeUpdateClosed}

// Message is one message in either direction. Attempt is a proposal's
// number, from 1, and ID a departure's (leave and left) or an opening's of
// the passkey page (account and its answers), from 1.
type Message struct {
	Type    string
	URL     string
	Home    string
	Attempt uint64
	ID      uint64
	// Rail and Update are the addresses of the rail's page and of the update
	// card's, Step update-pressed's step, and Offer update's number.
	Rail   string
	Update string
	Step   string
	Offer  uint64
	// Proxy is the engine's route to a CYFR reached by its link,
	// socks5://127.0.0.1:<port> (link.ServeSOCKS): main gives that CYFR's
	// session this proxy alone, its own loopback bypass taken away.
	Proxy string
	// Name is name's, the person's own name for a CYFR (isName).
	Name string
	// Key is store's wrapping key, and Fragment account-done's.
	Key      []byte
	Fragment string
}

// maxName bounds the person's own name for a CYFR, in characters.
const maxName = 40

// isName is whether v may name a CYFR: 1 to maxName characters on one
// line, with no space at either end.
func isName(v string) bool {
	return v != "" && utf8.ValidString(v) && utf8.RuneCountInString(v) <= maxName && strings.TrimSpace(v) == v &&
		!strings.ContainsFunc(v, unicode.IsControl)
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
	given := 2 + len(want.required)
	for _, f := range want.optional {
		if _, ok := m[f]; ok {
			given++
		}
	}
	if len(m) != given {
		return Message{}, refuse("fields")
	}
	msg := Message{Type: typ}
	for _, f := range slices.Concat(want.required, want.optional) {
		raw, ok := m[f]
		switch {
		case !ok && slices.Contains(want.optional, f):
			continue
		case !ok:
			return Message{}, refuse("fields")
		}
		if n := msg.whole(f); n != nil {
			if string(raw) == "null" || json.Unmarshal(raw, n) != nil || *n == 0 || *n > maxWhole {
				return Message{}, refuse("fields")
			}
			continue
		}
		var s string
		if json.Unmarshal(raw, &s) != nil || s == "" {
			return Message{}, refuse("fields")
		}
		valid := true
		switch f {
		case "home":
			// The CYFR a forget or a name names is an origin in its one
			// spelling.
			msg.Home, valid = s, typ == TypeHomeReady || account.IsHome(s)
		case "name":
			msg.Name, valid = s, isName(s)
		case "key":
			msg.Key, valid = account.UnB64(s, holder.WrapSize, holder.WrapSize)
		case "fragment":
			msg.Fragment = s
		case "step":
			msg.Step, valid = s, s == StepApp || s == StepStack || s == StepCheck
		}
		if !valid {
			return Message{}, refuse("fields")
		}
	}
	return msg, nil
}

// ReadStore reads main's first message to the app's cyfr from in, which must
// be store, and answers its key, nil for none.
func ReadStore(in *bufio.Reader) ([]byte, error) {
	line, err := in.ReadSlice('\n')
	if err != nil {
		return nil, errors.Join(refuse("store"), err)
	}
	m, err := ReadFromMain(line)
	clear(line)
	if err == nil && m.Type != TypeStore {
		err = refuse("type")
	}
	return m.Key, err
}

// whole is where m holds its field f, when f is a number.
func (m *Message) whole(f string) *uint64 {
	switch f {
	case "attempt":
		return &m.Attempt
	case "id":
		return &m.ID
	case "offer":
		return &m.Offer
	}
	return nil
}

// object is m as its line carries it.
func (m Message) object() (map[string]any, error) {
	want, ok := fields[m.Type]
	if !ok || slices.Contains(fromMain, m.Type) {
		return nil, fmt.Errorf("cyfr does not send %q", m.Type)
	}
	values := map[string]string{"url": m.URL, "rail": m.Rail, "update": m.Update, "home": m.Home, "proxy": m.Proxy}
	o := map[string]any{"version": Version, "type": m.Type}
	for _, f := range want.required {
		if n := m.whole(f); n != nil {
			if *n == 0 {
				return nil, fmt.Errorf("%s needs %s", m.Type, f)
			}
			o[f] = *n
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
