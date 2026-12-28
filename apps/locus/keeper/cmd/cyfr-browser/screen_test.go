// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"golang.org/x/sys/unix"
)

// fakeScreen is a display whose VNC server is the test's end of each
// connection, and which notes what is raised and each size it is given, in
// order, and whether windows open behind. While its window manager is held
// nothing is brought anywhere, and with a socket a connection is a real one
// to it.
type fakeScreen struct {
	chrome   *pageChrome
	mu       sync.Mutex
	brought  []string
	desks    []string
	openings int
	last     chan struct{}
	held     chan struct{}
	servers  chan net.Conn
	socket   string
}

func (f *fakeScreen) opening() func() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.openings++
	return sync.OnceFunc(func() {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.openings--
	})
}

func (f *fakeScreen) bring(ctx context.Context, how placing, t tab) <-chan error {
	f.mu.Lock()
	defer f.mu.Unlock()
	before, seen, held, done := f.last, make(chan struct{}), f.held, make(chan error, 1)
	f.last = seen
	go func() {
		defer close(seen)
		if before != nil {
			<-before
		}
		if held != nil {
			select {
			case <-held:
			case <-ctx.Done():
				done <- ctx.Err()
				return
			}
		}
		// One given up is not brought, though the window manager goes on.
		err := ctx.Err()
		if err == nil {
			err = t.activate(ctx)
		}
		if err == nil && (how == front || how == raised) {
			f.chrome.mu.Lock()
			target := f.chrome.activated[len(f.chrome.activated)-1]
			f.chrome.mu.Unlock()
			f.mu.Lock()
			f.brought = append(f.brought, words(string(how))+" "+target)
			f.mu.Unlock()
		}
		done <- err
	}()
	return done
}

func (f *fakeScreen) resize(ctx context.Context, to size) <-chan error {
	f.mu.Lock()
	defer f.mu.Unlock()
	before, seen, done := f.last, make(chan struct{}), make(chan error, 1)
	f.last = seen
	go func() {
		defer close(seen)
		if before != nil {
			<-before
		}
		if ctx.Err() == nil {
			f.mu.Lock()
			f.brought = append(f.brought, to.String())
			f.mu.Unlock()
		}
		done <- ctx.Err()
	}()
	return done
}

func (f *fakeScreen) show(ctx context.Context, thread string) <-chan error {
	f.mu.Lock()
	f.desks = append(f.desks, thread)
	f.mu.Unlock()
	done := make(chan error, 1)
	done <- context.Cause(ctx)
	return done
}

func (f *fakeScreen) dial() (net.Conn, error) {
	if f.socket != "" {
		return net.Dial("unix", f.socket)
	}
	if f.servers == nil {
		return nil, errors.New("no server")
	}
	ours, theirs := net.Pipe()
	f.servers <- theirs
	return ours, nil
}

// done answers what was raised, in order.
func (f *fakeScreen) done() string {
	var raised []string
	for _, each := range f.placed() {
		if strings.Contains(each, " ") {
			raised = append(raised, each)
		}
	}
	return strings.Join(raised, ", ")
}

// placed answers what was raised and each size the screen took, in order.
func (f *fakeScreen) placed() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.brought)
}

// holds has the window manager bring nothing until what it answers is called.
func (f *fakeScreen) holds() func() {
	f.mu.Lock()
	defer f.mu.Unlock()
	held := make(chan struct{})
	f.held = held
	return sync.OnceFunc(func() {
		f.mu.Lock()
		f.held = nil
		f.mu.Unlock()
		close(held)
	})
}

// words names what a window is brought by: one raised with the keyboard is at
// the front.
func words(how string) string { return strings.Replace(how, string(front), "Front", 1) }

// within polls ok for a few seconds.
func within(t *testing.T, ok func() bool, what string) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); !ok(); {
		if time.Now().After(deadline) {
			t.Fatalf("%s never happened", what)
		}
		time.Sleep(2 * time.Millisecond) // sleep-ok: a bounded poll
	}
}

// watched is a rig with one window and a person's connection to the screen
// as request id, and the server's end of it.
func watched(t *testing.T, id int) (*pageRig, net.Conn) {
	t.Helper()
	r := newPageRig(t)
	r.screen.servers = make(chan net.Conn, 4)
	if shown := r.h.put(1, "thr_01", testRoot, "index.html", testSite, 64); shown["ok"] == nil {
		t.Fatalf("the put answered %v", shown)
	}
	r.f.navigated()
	return r, r.watch(id)
}

func (r *pageRig) watch(id int) net.Conn {
	r.h.t.Helper()
	return r.watchAt(id, 1280, 900)
}

// watchAt is watch in a view of that size.
func (r *pageRig) watchAt(id, width, height int) net.Conn {
	r.h.t.Helper()
	r.h.send(map[string]any{"t": "req", "id": id, "win": "thr_01", "op": "screen",
		"args": map[string]any{"width": width, "height": height}})
	if got := r.h.response(id); got["ok"] == nil {
		r.h.t.Fatalf("the screen answered %v", got)
	}
	server := <-r.screen.servers
	_ = server.SetDeadline(time.Now().Add(5 * time.Second))
	return server
}

func of(typ string, id int) func(map[string]any) bool {
	return func(m map[string]any) bool { return m["t"] == typ && m["id"] == float64(id) }
}

// drawn takes the next bytes of connection id, whose number must be seq.
func (h *pageHost) drawn(id, seq int) []byte {
	h.t.Helper()
	m := h.take(of("screen", id), fmt.Sprintf("bytes %d of screen %d", seq, id))
	if m["seq"] != float64(seq) {
		h.t.Fatalf("the screen's bytes came numbered %v, not %d", m["seq"], seq)
	}
	return must(base64.StdEncoding.DecodeString(m["bytes"].(string)))
}

// The screen's bytes pass both ways, whole and in order, acknowledged each
// way; the window asked for is at the front; and a thread with no window
// has no screen.
func TestTheScreensBytesPassBothWays(t *testing.T) {
	r, server := watched(t, 2)
	defer r.close()
	if got := r.screen.done(); got != "Front T1" {
		t.Fatalf("the screen brought %q, not the window to the front", got)
	}
	go func() { _, _ = server.Write([]byte("RFB 003.008\n")) }()
	if got := r.h.drawn(2, 0); string(got) != "RFB 003.008\n" {
		t.Fatalf("the screen's first bytes came as %q", got)
	}
	r.h.send(map[string]any{"t": "screenack", "id": 2, "seq": 0})
	said := []byte{0, 1, 0x1e, 255}
	for seq := range 3 {
		r.h.send(map[string]any{"t": "screen", "id": 2, "seq": seq, "bytes": base64.StdEncoding.EncodeToString(said)})
		got := make([]byte, len(said))
		if _, err := server.Read(got); err != nil || !bytes.Equal(got, said) {
			t.Fatalf("the server read %v (%v), want %v", got, err, said)
		}
		if ack := r.h.take(of("screenack", 2), "the acknowledgement"); ack["seq"] != float64(seq) {
			t.Fatalf("message %d was acknowledged as %v", seq, ack["seq"])
		}
	}
	r.h.send(map[string]any{"t": "req", "id": 3, "win": "thr_09", "op": "screen", "args": map[string]any{"width": 1280, "height": 900}})
	if got := r.h.response(3); !strings.Contains(fmt.Sprint(got), "no_window") {
		t.Fatalf("the screen of a thread with no window answered %v", got)
	}
}

// A host that acknowledges nothing is sent as many messages as may be on
// their way and no more, and the rest once it does; a response passes
// beside them.
func TestTheScreenWaitsForTheHost(t *testing.T) {
	r, server := watched(t, 2)
	defer r.close()
	picture := bytes.Repeat([]byte("0123456789abcdef"), screenPart/16*(screenInFlight+3))
	go func() { _, _ = server.Write(picture) }()
	var got []byte
	for seq := range screenInFlight {
		piece := r.h.drawn(2, seq)
		if len(piece) > screenPart {
			t.Fatalf("a message carries %d bytes", len(piece))
		}
		got = append(got, piece...)
	}
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "screen" }, "the screen's bytes came past what may be on its way")
	r.h.send(map[string]any{"t": "req", "id": 3, "win": "thr_01", "op": "read", "args": map[string]any{}})
	if read := r.h.response(3); read["ok"] == nil {
		t.Fatalf("a read beside the waiting screen answered %v", read)
	}
	for seq := screenInFlight; len(got) < len(picture); seq++ {
		r.h.send(map[string]any{"t": "screenack", "id": 2, "seq": seq - 1})
		got = append(got, r.h.drawn(2, seq)...)
	}
	if !bytes.Equal(got, picture) {
		t.Fatal("the screen's bytes did not come whole")
	}
}

// What the server writes piece by piece goes up at most as often as a turn
// comes, and whole.
func TestTheScreenComesInTurns(t *testing.T) {
	r, server := watched(t, 2)
	defer r.close()
	const pieces = 300
	started := time.Now()
	go func() {
		for n := range pieces {
			_, _ = server.Write([]byte{byte(n)})
			time.Sleep(time.Millisecond) // sleep-ok: the pace the server writes at
		}
	}()
	var got []byte
	messages := 0
	for ; len(got) < pieces; messages++ {
		got = append(got, r.h.drawn(2, messages)...)
		r.h.send(map[string]any{"t": "screenack", "id": 2, "seq": messages})
	}
	for n, b := range got {
		if b != byte(n) {
			t.Fatalf("byte %d came as %d", n, b)
		}
	}
	if most := int(time.Since(started)/screenTurn) + 1; messages > most {
		t.Fatalf("%d messages came in the time of %d turns", messages, most)
	}
}

// A connection ends, and says so, when a newer one opens, when the host's
// bytes come out of turn or past their bound, and when the server ends it;
// the host's own end is answered nothing. The next opens as the first did.
func TestAConnectionToTheScreenEnds(t *testing.T) {
	r, server := watched(t, 2)
	defer r.close()
	gone := func(server net.Conn, what string) {
		t.Helper()
		if _, err := server.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatalf("%s: the server's end stands (%v)", what, err)
		}
	}
	second := r.watch(3)
	r.h.take(of("screenend", 2), "the end of the older connection")
	gone(server, "a newer connection")
	for id, bad := range map[int]map[string]any{
		4: {"seq": 1, "bytes": "AA=="},
		5: {"seq": 0, "bytes": base64.StdEncoding.EncodeToString(make([]byte, screenPart+1))},
		6: {"seq": 0, "bytes": "not base64"},
	} {
		// The connections open in no order of their numbers here, and each is
		// ended by the host first.
		r.h.send(map[string]any{"t": "screenend", "id": 3})
		server := r.watch(id * 10)
		bad["t"], bad["id"] = "screen", id*10
		r.h.send(bad)
		r.h.take(of("screenend", id*10), fmt.Sprintf("the end of a connection sent %v", bad["seq"]))
		gone(server, "bytes out of turn")
	}
	gone(second, "the host's own end")
	r.h.quiet(of("screenend", 3), "the host's own end was answered")
	last := r.watch(100)
	last.Close()
	r.h.take(of("screenend", 100), "the end of a connection the server ended")
}

// open shows a box on session, which holds its page.
func (f *pageChrome) box(session, kind, message string) {
	f.mu.Lock()
	f.stuck[session] = true
	f.mu.Unlock()
	f.event(session, "Page.javascriptDialogOpening", map[string]any{"url": "", "message": message, "type": kind,
		"hasBrowserHandler": true, "defaultPrompt": "given"})
}

func (r *pageRig) do(id int, op string, args map[string]any) string {
	r.h.t.Helper()
	r.h.send(map[string]any{"t": "req", "id": id, "win": "thr_01", "op": op, "args": args})
	return string(must(json.Marshal(r.h.response(id))))
}

// An action a box stops is refused at once, what the page says beside the
// refusal and never in its sentence, as is every one
// while the box stands, in the window's page or in one it opened; the key
// Enter accepts it and Escape dismisses it, and the window goes on.
func TestABoxRefusesUntilItIsAnswered(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	if shown := r.h.put(1, "thr_01", testRoot, "index.html", testSite, 64); shown["ok"] == nil {
		t.Fatalf("the put answered %v", shown)
	}
	r.f.navigated()
	popup := r.f.attachToBrowser("page", "T1")
	ranWithin(t, r.f, "the window the page opened")

	// A read is under way when the box is shown.
	r.f.mu.Lock()
	r.f.stuck["S1"] = true
	r.f.mu.Unlock()
	r.h.send(map[string]any{"t": "req", "id": 2, "win": "thr_01", "op": "read", "args": map[string]any{}})
	r.h.quiet(of("res", 2), "a read of a page that answers nothing was answered")
	r.f.box("S1", "confirm", `Delete "it"?`)
	var read struct {
		Error struct {
			Code, Message string
			Box           struct{ Kind, Words string }
		}
	}
	if err := json.Unmarshal(must(json.Marshal(r.h.response(2))), &read); err != nil {
		t.Fatal(err)
	}
	refused := read.Error
	if refused.Code != "dialog" || !strings.Contains(refused.Message, "Enter accepts") || !strings.Contains(refused.Message, "Escape dismisses") ||
		refused.Box.Kind != "confirm" || refused.Box.Words != `Delete "it"?` {
		t.Fatalf("the read the box stopped answered %+v", refused)
	}
	if strings.Contains(refused.Message, "Delete") {
		t.Fatalf("the refusal says the page's own words: %s", refused.Message)
	}
	for id, op := range []string{"read", "screenshot", "key"} {
		if got := r.do(id+3, op, map[string]any{"key": "Tab"}); !strings.Contains(got, `"code":"dialog"`) {
			t.Fatalf("a %s while the box stands answered %s", op, got)
		}
	}
	if got := r.do(6, "key", map[string]any{"key": "Enter"}); got != `{"ok":{}}` {
		t.Fatalf("the key that accepts the box answered %s", got)
	}
	if got := <-r.f.boxed; got != `S1 {"accept":true}` {
		t.Fatalf("the box was answered %s", got)
	}
	if got := r.do(7, "read", nil); !strings.Contains(got, `"ok"`) {
		t.Fatalf("a read after the box answered %s", got)
	}

	r.f.box(popup, "prompt", "Your name")
	for deadline := time.Now().Add(5 * time.Second); ; {
		if got := r.do(int(time.Now().UnixNano()/1000%1e9)+100, "read", nil); strings.Contains(got, "Your name") {
			break
		} else if time.Now().After(deadline) {
			t.Fatalf("a box of the window the page opened stopped nothing: %s", got)
		}
	}
	r.do(8, "key", map[string]any{"key": "Escape"})
	if got := <-r.f.boxed; got != popup+` {"accept":false}` {
		t.Fatalf("the box was answered %s", got)
	}
}

// A put whose page shows a box as it loads stands, in the window it made,
// though its action is refused; one a page will not be left for does not.
func TestAPutABoxStopsStands(t *testing.T) {
	for kind, stands := range map[string]bool{"alert": true, leaving: false} {
		t.Run(kind, func(t *testing.T) {
			r := newPageRig(t)
			defer r.close()
			if kind == leaving {
				if shown := r.h.put(1, "thr_01", testRoot, "index.html", testSite, 64); shown["ok"] == nil {
					t.Fatalf("the put answered %v", shown)
				}
				r.f.navigated()
			}
			r.f.fail(reservedOrigin+"/t/ath01/local/second", navFail{hangs: true, late: !stands})
			r.h.sendPut(2, "thr_01", "/t/ath01/local/second", "index.html", testSite, 64)
			r.f.navigated()
			r.f.box("S1", kind, "hello")
			if got := fmt.Sprint(r.h.response(2)); !strings.Contains(got, "dialog") {
				t.Fatalf("the put answered %s", got)
			}
			r.b.mu.Lock()
			w := r.b.windows["thr_01"]
			r.b.mu.Unlock()
			if w == nil {
				t.Fatal("the put's window was closed")
			}
			w.mu.Lock()
			p := w.put
			w.mu.Unlock()
			if got := p != nil && p.root == "/t/ath01/local/second"; got != stands {
				t.Fatalf("the put stands: %v, want %v", got, stands)
			}
		})
	}
}

// As many windows and tabs as maxOthers stand that the driver did not
// make, whoever opened them; one more is closed, behind the watched window
// when a page of another opened it, and then let go, and one opens again once
// one has gone.
func TestTheWindowsTheDriverDidNotMakeAreBounded(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	if shown := r.h.put(1, "thr_01", testRoot, "index.html", testSite, 64); shown["ok"] == nil {
		t.Fatalf("the put answered %v", shown)
	}
	r.f.navigated()
	r.shown("thr_01")
	var last string
	for i := range maxOthers {
		last = r.f.attachToBrowser("page", []string{"", "T1"}[i%2])
		ranWithin(t, r.f, "a window within the bound")
	}
	closedWithin(t, r.f, "X"+r.f.attachToBrowser("page", ""))
	select {
	case run := <-r.f.runs:
		t.Fatalf("%s ran past the bound", run)
	case <-time.After(200 * time.Millisecond):
	}
	r.shown("thr_02")
	past := make(chan struct{})
	r.f.mu.Lock()
	r.f.closes = past
	r.f.mu.Unlock()
	refused := r.f.attachToBrowser("page", "T1")
	within(t, func() bool {
		r.screen.mu.Lock()
		defer r.screen.mu.Unlock()
		return r.screen.openings == 1
	}, "the refused window to open behind")
	if run := ranWithin(t, r.f, "the refused window, let go"); run != refused {
		t.Fatalf("%s ran in place of %s", run, refused)
	}
	r.f.mu.Lock()
	order := strings.Join(r.f.order, ", ")
	r.f.mu.Unlock()
	if !strings.HasSuffix(order, "close X"+refused+", run "+refused) {
		t.Fatalf("the refused window was not closed and then let go: %s", order)
	}
	r.screen.mu.Lock()
	behind := r.screen.openings == 1
	r.screen.mu.Unlock()
	if !behind {
		t.Fatal("the refused window came to the front before it had closed")
	}
	close(past)
	within(t, func() bool {
		r.screen.mu.Lock()
		defer r.screen.mu.Unlock()
		return r.screen.openings == 0
	}, "the next window to open in front again")
	r.shown("thr_01")
	r.f.write(map[string]any{"method": "Target.targetDestroyed", "params": map[string]any{"targetId": "X" + last}})
	next := r.f.attachToBrowser("page", "")
	if run := ranWithin(t, r.f, "a window once one has gone"); run != next {
		t.Fatalf("%s ran in place of %s", run, next)
	}
}

// The host is told which threads' windows stand before the answer of the
// request that changed it, as one goes, and when it asks. The driver refuses
// none: the host counts them. A tab of the person's keeps the thread's name
// among them when Aqua's own has closed.
func TestTheHostIsToldWhichWindowsStand(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	told := func(want ...string) {
		t.Helper()
		m := r.h.take(func(m map[string]any) bool { return m["t"] == "windows" }, "the windows that stand")
		if got := fmt.Sprint(m["names"]); got != fmt.Sprint(want) {
			t.Fatalf("the host was told %s, not %v", got, want)
		}
	}
	var stand []string
	for id := 1; id <= 5; id++ {
		win := fmt.Sprintf("thr_%d", id)
		r.showIn(id, win)
		stand = append(stand, win)
		before := slices.IndexFunc(r.h.held, func(m map[string]any) bool { return m["t"] == "windows" })
		if before < 0 {
			t.Fatalf("before the put's answer came %v", r.h.held)
		}
		told(stand...)
	}
	r.shown("thr_1")
	r.f.mu.Lock()
	r.f.tabs["X_new"] = r.f.windowOf("T1")
	r.f.mu.Unlock()
	r.f.attachTargetToBrowser("X_new", "page", "")
	ranWithin(t, r.f, "the person's tab")
	r.h.send(map[string]any{"t": "which"})
	told(stand...)
	for i, win := range []string{"thr_1", "thr_2"} {
		r.h.send(map[string]any{"t": "req", "id": 10 + i, "win": win, "op": "close", "args": map[string]any{}})
		if closed := r.h.response(10 + i); fmt.Sprint(closed["ok"]) != "map[closed:true]" {
			t.Fatalf("the close answered %v", closed)
		}
	}
	told("thr_1", "thr_3", "thr_4", "thr_5")
}

// A window that opens while a press of Aqua's runs in its opener is raised
// without the keyboard when the person was shown that opener, and stays
// behind when not; one that opens meanwhile from anywhere else comes to the
// front with the keyboard. A tab is left where it is.
func TestWhereAWindowOpens(t *testing.T) {
	for _, c := range []struct {
		what, opener    string
		pressing, press string
		tab             bool
		want            string
	}{
		{"nothing pressed or opened", "T1", "", "", false, "Front XC1"},
		{"the person's, just after Aqua pressed in its opener", "T1", "", "thr_01", false, "Front XC1"},
		{"the person's, while Aqua presses elsewhere", "", "thr_02", "", false, "Front XC1"},
		{"a page's in the person's window, while Aqua presses elsewhere", "T1", "thr_02", "", false, "Front XC1"},
		{"Aqua's, in the window shown", "T1", "thr_01", "", false, "Raise XC1"},
		{"Aqua's, in another window", "T2", "thr_02", "", false, ""},
		{"a tab", "", "thr_02", "", true, ""},
	} {
		t.Run(c.what, func(t *testing.T) {
			r := newPageRig(t)
			defer r.close()
			for i, win := range []string{"thr_01", "thr_02"} {
				if shown := r.h.put(i+1, win, testRoot, "index.html", testSite, 64); shown["ok"] == nil {
					t.Fatalf("the put answered %v", shown)
				}
				r.f.navigated()
			}
			behindNow := func() int {
				r.screen.mu.Lock()
				defer r.screen.mu.Unlock()
				return r.screen.openings
			}
			within(t, func() bool { return behindNow() == 0 }, "the end of the windows' making")
			r.shown("thr_01")
			if c.tab {
				r.f.mu.Lock()
				r.f.tabs["T1"], r.f.tabs["XC1"] = 7, 7
				r.f.mu.Unlock()
			}
			if c.press != "" {
				r.h.send(map[string]any{"t": "req", "id": 8, "win": c.press, "op": "key", "args": map[string]any{"key": "Escape"}})
				if got := r.h.response(8); got["ok"] == nil {
					t.Fatalf("the key answered %v", got)
				}
			}
			if c.pressing != "" {
				// Chrome says what a press opened before it answers the press.
				r.f.mu.Lock()
				r.f.pressed = func() { r.f.attachToBrowser("page", c.opener) }
				r.f.mu.Unlock()
				r.h.send(map[string]any{"t": "req", "id": 9, "win": c.pressing, "op": "key", "args": map[string]any{"key": "Enter"}})
				if got := r.h.response(9); got["ok"] == nil {
					t.Fatalf("the key answered %v", got)
				}
			} else {
				r.f.attachToBrowser("page", c.opener)
			}
			ranWithin(t, r.f, c.what)
			deadline := time.Now().Add(300 * time.Millisecond)
			for r.screen.done() != c.want && time.Now().Before(deadline) || c.want == "" && time.Now().Before(deadline) {
				time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of what the screen was asked
			}
			if got := r.screen.done(); got != c.want {
				t.Fatalf("the screen brought %q, want %q", got, c.want)
			}
			within(t, func() bool { return behindNow() == 0 }, "the end of the opening behind")
		})
	}
}

// Windows open behind until one that Aqua's press opened, that was made for
// it, or that a page the person is not shown opens, has been seen by the
// window manager, however long that takes.
func TestAWindowOfAquasOpensBehindUntilItIsSeen(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	goes := r.screen.holds()
	if shown := r.h.put(1, "thr_01", testRoot, "index.html", testSite, 64); shown["ok"] == nil {
		t.Fatalf("the put answered %v", shown)
	}
	r.f.navigated()
	open := func() int {
		r.screen.mu.Lock()
		defer r.screen.mu.Unlock()
		return r.screen.openings
	}
	if open() == 0 {
		t.Fatal("a window opens in front before the window manager has seen Aqua's")
	}
	goes()
	within(t, func() bool { return open() == 0 }, "the end of the opening behind")
	for shown, behind := range map[string]int{"thr_01": 0, "thr_02": 1} {
		r.shown(shown)
		goes := r.screen.holds()
		r.f.attachToBrowser("page", "T1")
		ranWithin(t, r.f, "a window the page opened by itself")
		if got := open(); got != behind {
			t.Fatalf("shown %s, a window thr_01's page opens finds %d that open behind, want %d", shown, got, behind)
		}
		goes()
		within(t, func() bool { return open() == 0 }, "the end of the opening behind")
	}
}

// server is the VNC server's side of the driver's connections to a real
// socket, which read nothing until told to.
func (r *pageRig) server() net.Listener {
	r.h.t.Helper()
	path := filepath.Join(r.h.t.TempDir(), "vnc")
	l, err := net.Listen("unix", path)
	if err != nil {
		r.h.t.Fatal(err)
	}
	r.h.t.Cleanup(func() { l.Close() })
	r.screen.socket = path
	return l
}

// shown has win be the thread the person is shown.
func (r *pageRig) shown(win string) {
	r.b.mu.Lock()
	r.b.shown = win
	r.b.mu.Unlock()
}

// showIn shows a put in win as request id.
func (r *pageRig) showIn(id int, win string) {
	r.h.t.Helper()
	if shown := r.h.put(id, win, testRoot, "index.html", testSite, 64); shown["ok"] == nil {
		r.h.t.Fatalf("the put answered %v", shown)
	}
	r.f.navigated()
}

func (r *pageRig) puts(windows ...string) {
	r.h.t.Helper()
	for i, win := range windows {
		r.showIn(i+1, win)
	}
}

func (h *pageHost) asksFor(id int, win string) {
	h.t.Helper()
	h.send(map[string]any{"t": "req", "id": id, "win": win, "op": "screen", "args": map[string]any{"width": 1280, "height": 900}})
}

func (h *pageHost) types(id, seq int, text string) {
	h.t.Helper()
	h.send(map[string]any{"t": "screen", "id": id, "seq": seq, "bytes": base64.StdEncoding.EncodeToString([]byte(text))})
}

// The view of a thread ends with its last window, before anything more is
// typed there, whatever other thread's window stands; what opens then is
// nobody's, and one tab of the person's left keeps it.
func TestAViewEndsWithItsThreadsLastWindow(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	l := r.server()
	r.h.asksFor(3, "thr_01")
	if got := r.h.response(3); got["ok"] == nil {
		t.Fatalf("the screen answered %v", got)
	}
	server := must(l.Accept())
	defer server.Close()
	r.f.tabIn("T1", "Xm", "", "https://example.net/mine")
	gone := func(target string) {
		r.f.mu.Lock()
		r.f.pages = slices.DeleteFunc(r.f.pages, func(each string) bool { return each == target })
		r.f.mu.Unlock()
		r.f.write(map[string]any{"method": "Target.targetDestroyed", "params": map[string]any{"targetId": target}})
	}
	gone("T1")
	r.h.tabsOf("thr_01", "person https://example.net/mine *")
	r.h.types(3, 0, "a")
	r.h.take(of("screenack", 3), "the acknowledgement of what was typed at the person's own tab")

	gone("Xm")
	// Hold the server's end open until it takes the queued input. The host
	// hears that its thread is gone only after this connection is retired.
	_ = server.SetReadDeadline(time.Now().Add(3 * time.Second))
	if typed, err := io.ReadAll(server); err != nil || string(typed) != "a" {
		t.Fatalf("the old server read %q (%v)", typed, err)
	}
	r.h.quiet(func(m map[string]any) bool {
		return m["t"] == "screenend" || m["t"] == "windows" && fmt.Sprint(m["names"]) == "[thr_02]"
	}, "the host was told about the close while the old server still stood")
	r.h.types(3, 1, "b")
	server.Close()
	left := r.h.take(func(m map[string]any) bool { return m["t"] == "windows" || m["t"] == "screenend" }, "the windows that stand")
	for fmt.Sprint(left["names"]) != "[thr_02]" {
		if left["t"] == "screenend" {
			t.Fatal("the view ended before the host was told which windows stand")
		}
		left = r.h.take(func(m map[string]any) bool { return m["t"] == "windows" || m["t"] == "screenend" }, "the windows that stand")
	}
	r.h.take(of("screenend", 3), "the end of the view")
	r.h.quiet(of("screenack", 3), "input from the closed view was acknowledged")
	closedWithin(t, r.f, "X"+r.f.attachToBrowser("page", ""))
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "windows" }, "a window opened after its thread's was given to a thread")
	r.h.asksFor(4, "thr_01")
	if got := fmt.Sprint(r.h.response(4)); !strings.Contains(got, "no_window") {
		t.Fatalf("a view of a thread with no window answered %s", got)
	}
}

func TestPutAwayWaitsForItsViewToRetire(t *testing.T) {
	for _, name := range []string{"Chrome answers first", "retirement finishes first"} {
		t.Run(name, func(t *testing.T) {
			r := newPageRig(t)
			defer r.close()
			r.puts("thr_01", "thr_02")
			l := r.server()
			r.h.asksFor(3, "thr_01")
			if got := r.h.response(3); got["ok"] == nil {
				t.Fatalf("the screen answered %v", got)
			}
			server := must(l.Accept())
			defer server.Close()
			r.h.types(3, 0, "a")
			r.h.take(of("screenack", 3), "the acknowledgement of the viewer's input")

			chromeLater := name == "retirement finishes first"
			closed := make(chan struct{})
			release := sync.OnceFunc(func() { close(closed) })
			defer release()
			if chromeLater {
				r.f.mu.Lock()
				r.f.closes = closed
				r.f.mu.Unlock()
			}
			r.h.send(map[string]any{"t": "req", "id": 4, "win": "thr_01", "op": "putaway"})
			// Take the driver's half-close and hold the peer open until the
			// other thread answers. Retirement still awaits the peer's EOF.
			_ = server.SetReadDeadline(time.Now().Add(3 * time.Second))
			if typed, err := io.ReadAll(server); err != nil || string(typed) != "a" {
				t.Fatalf("the retiring server read %q (%v)", typed, err)
			}
			r.h.send(map[string]any{"t": "req", "id": 5, "win": "thr_01", "op": "read"})
			if got := r.h.ask(6, "thr_02", "read", nil); got["ok"] == nil {
				t.Fatalf("the other thread answered %v during retirement", got)
			}
			if !chromeLater {
				r.h.asksFor(7, "thr_02")
				if got := r.h.response(7); !strings.Contains(fmt.Sprint(got), "not_shown") {
					t.Fatalf("a new view answered %v while the peer was still open", got)
				}
			}
			disappeared := func(m map[string]any) bool {
				return m["t"] == "windows" && fmt.Sprint(m["names"]) == "[thr_02]"
			}
			ordered := func(m map[string]any) bool {
				return disappeared(m) || of("screenend", 3)(m) || of("res", 4)(m) || of("res", 5)(m)
			}
			if i := slices.IndexFunc(r.h.held, ordered); i >= 0 {
				t.Fatalf("the host heard %v while the retiring peer was still open", r.h.held[i])
			}
			if err := server.Close(); err != nil {
				t.Fatal(err)
			}
			if got := r.h.take(ordered, "the put-away window to disappear"); !disappeared(got) {
				t.Fatalf("the host heard %v before the window disappeared", got)
			}
			if got := r.h.take(ordered, "the end of the view"); !of("screenend", 3)(got) {
				t.Fatalf("the host heard %v before the view ended", got)
			}
			release()
			if got := r.h.response(4); !jsonEqual(got, `{"ok":{"closed":true}}`) {
				t.Fatalf("putting the window away answered %v", got)
			}
			if got := r.h.response(5); !strings.Contains(fmt.Sprint(got), "no_window") {
				t.Fatalf("reading the put-away window answered %v", got)
			}
		})
	}
}

// What the person opened in a thread comes up with it, under Aqua's window
// and over any other thread's, and had the keyboard before that one, so it is
// what they see and type in once that one closes.
func TestAThreadsWindowsComeUpTogether(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	r.shown("thr_01")
	r.f.attachTargetToBrowser("Xw", "page", "")
	ranWithin(t, r.f, "the person's window")
	within(t, func() bool { return r.screen.done() == "Front Xw" }, "the person's window to reach its desk")
	r.f.visits("Xw", "https://example.net/mine")
	for id, want := range map[int]string{3: "Front T2", 4: "Front Xw, Front T1"} {
		before := r.screen.done()
		r.h.asksFor(id, fmt.Sprintf("thr_0%d", 5-id))
		r.h.response(id)
		if got := strings.TrimPrefix(strings.TrimPrefix(r.screen.done(), before), ", "); got != want {
			t.Fatalf("the screen brought %q, want %q", got, want)
		}
	}
}

// What was typed on the older screen is taken by the server before another
// window comes to the front, and nothing typed there reaches it after.
func TestTheOlderScreensInputIsRetiredBeforeTheNextWindowIsRaised(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	l := r.server()
	r.h.asksFor(3, "thr_01")
	if got := r.h.response(3); got["ok"] == nil {
		t.Fatalf("the screen answered %v", got)
	}
	older := must(l.Accept())
	r.h.types(3, 0, "a")
	r.h.take(of("screenack", 3), "the acknowledgement")
	r.h.asksFor(4, "thr_02")
	r.h.take(of("screenend", 3), "the end of the older screen")
	r.h.types(3, 1, "b")
	r.h.quiet(of("res", 4), "the next window's screen opened before the older one's input was taken")
	if got := r.screen.done(); got != "Front T1" {
		t.Fatalf("the screen brought %q while the older one's input stood", got)
	}
	typed, err := io.ReadAll(older)
	if err != nil || string(typed) != "a" {
		t.Fatalf("the older screen's server read %q (%v)", typed, err)
	}
	older.Close()
	if got := r.h.response(4); got["ok"] == nil {
		t.Fatalf("the next screen answered %v", got)
	}
	if got := r.screen.done(); got != "Front T1, Front T2" {
		t.Fatalf("the screen brought %q", got)
	}
}

func TestARetiredScreenAllowsAViewAfterASlowOpening(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for range 50 {
			retired := make(chan struct{})
			close(retired)
			before := make(chan struct{})
			vs := &viewers{ctx: context.Background(), retired: retired, last: &opening{
				done: before,
				end:  func() {},
			}}
			result := make(chan error, 1)
			vs.next(&opening{waited: true}, func(ctx context.Context) { result <- context.Cause(ctx) })
			time.Sleep(2 * retireWait)
			close(before)
			if err := <-result; err != nil {
				t.Fatalf("the earlier screen was already retired: %v", err)
			}
		}
	})
}

func TestASlowScreenRetirementAllowsALaterView(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	l := r.server()
	r.h.asksFor(3, "thr_01")
	if got := r.h.response(3); got["ok"] == nil {
		t.Fatalf("the screen answered %v", got)
	}
	older := must(l.Accept())
	defer older.Close()
	r.h.asksFor(4, "thr_02")
	if got := r.h.response(4); !strings.Contains(fmt.Sprint(got), "not_shown") {
		t.Fatalf("the screen answered %v while the old server was still open", got)
	}
	r.screen.mu.Lock()
	desks := slices.Clone(r.screen.desks)
	r.screen.mu.Unlock()
	if got := r.screen.done(); got != "Front T1" || !slices.Equal(desks, []string{"thr_01"}) {
		t.Fatalf("the screen switched before retirement: windows %q, desks %v", got, desks)
	}
	older.Close()
	r.h.asksFor(5, "thr_02")
	if got := r.h.response(5); got["ok"] == nil {
		t.Fatalf("the later screen answered %v after the old server closed", got)
	}
	newer := must(l.Accept())
	newer.Close()
	if got := r.screen.done(); got != "Front T1, Front T2" {
		t.Fatalf("the screen brought %q", got)
	}
}

func TestAResetScreenConnectionConfirmsRetirement(t *testing.T) {
	path := filepath.Join(t.TempDir(), "vnc")
	l := must(net.Listen("unix", path))
	defer l.Close()
	driver := must(net.Dial("unix", path))
	defer driver.Close()
	peer := must(l.Accept())
	must(driver.Write([]byte("unread")))
	// Linux resets a Unix stream when its peer closes without reading this input.
	peer.Close()
	stopped := make(chan struct{})
	close(stopped)
	v := &viewer{conn: driver, wrote: stopped, readDone: stopped}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if !v.retire(ctx) {
		t.Fatal("the peer's reset did not confirm retirement")
	}
}

// Of screens asked for together only the newest opens, and it is the one
// whose window ends in front; each older is answered that it was ended.
func TestScreensAskedForTogetherEndWithTheNewest(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	r.screen.servers = make(chan net.Conn, 4)
	goes := r.screen.holds()
	r.h.asksFor(3, "thr_02")
	r.h.asksFor(4, "thr_01")
	if got := fmt.Sprint(r.h.response(3)); !strings.Contains(got, "ended") {
		t.Fatalf("the older screen answered %s", got)
	}
	goes()
	if got := r.h.response(4); got["ok"] == nil {
		t.Fatalf("the newer screen answered %v", got)
	}
	within(t, func() bool { return r.screen.done() != "" }, "the newest screen's window")
	if got := r.screen.done(); got != "Front T1" {
		t.Fatalf("the screen brought %q, not the newest's window alone", got)
	}
	server := <-r.screen.servers
	go func() { _, _ = server.Write([]byte("RFB 003.008\n")) }()
	r.h.drawn(4, 0)
	r.h.quiet(of("screen", 3), "the older screen was sent bytes")
}

// A screen the host ends while it opens never does: nothing is sent on it,
// and the one asked for after it stands.
func TestAScreenEndedWhileItOpensNeverDoes(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	servers := make(chan net.Conn)
	r.screen.servers = servers
	r.h.asksFor(3, "thr_01")
	// Its connection is made once the test takes the server's end.
	within(t, func() bool { return r.screen.done() == "Front T1" }, "the first screen's window")
	r.h.send(map[string]any{"t": "screenend", "id": 3})
	if got := r.do(4, "read", nil); !strings.Contains(got, `"ok"`) {
		t.Fatalf("a read answered %s", got)
	}
	first := <-servers
	go func() { _, _ = first.Write([]byte("RFB 003.008\n")) }()
	if got := fmt.Sprint(r.h.response(3)); !strings.Contains(got, "ended") {
		t.Fatalf("the ended screen answered %s", got)
	}
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "screen" || m["t"] == "screenend" }, "the ended screen was sent something")
	r.h.asksFor(5, "thr_02")
	second := <-servers
	if got := r.h.response(5); got["ok"] == nil {
		t.Fatalf("the next screen answered %v", got)
	}
	go func() { _, _ = second.Write([]byte("RFB 003.008\n")) }()
	r.h.drawn(5, 0)
}

// A screen opens once its own window is in front and not before, whatever
// holds the window manager up: until then another thread's may be there. One
// whose window never comes ends in a sentence that says it can be shown again.
func TestAScreenOpensOnceItsWindowIsInFront(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01")
	r.screen.servers = make(chan net.Conn, 1)
	goes := r.screen.holds()
	r.h.asksFor(3, "thr_01")
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "res" }, "the screen opened before its window was in front")
	if len(r.screen.servers) != 0 {
		t.Fatal("the screen was connected to before its window was in front")
	}
	goes()
	if got := r.h.response(3); got["ok"] == nil || r.screen.done() != "Front T1" {
		t.Fatalf("the screen answered %v, with %q brought", got, r.screen.done())
	}
	<-r.screen.servers

	defer r.screen.holds()()
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	conn, err := r.b.watch(ctx, "thr_01", size{1280, 900})
	if said := describe(err); conn != nil || said.Code != "not_shown" || !strings.Contains(said.Message, "shown again") {
		t.Fatalf("a window that never came was answered %v, %v", conn, said)
	}
}

// What brings a view's window to the front goes on when the view changes
// size as it opens, ends with the view, and gives way to a newer one's.
func TestAViewThatChangesSizeStillGetsItsWindow(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	r.screen.servers = make(chan net.Conn, 8)
	goes := r.screen.holds()
	r.h.asksFor(3, "thr_01")
	r.h.sees(3, 700, 500)
	r.h.sees(3, 900, 500)
	r.do(4, "read", nil) // answered after the sizes are taken
	goes()
	want := []string{"1280x900", "Front T1", "900x500"}
	within(t, func() bool { return len(r.screen.placed()) >= len(want) }, "the window and the size")
	if got := r.screen.placed(); !slices.Equal(got, want) {
		t.Fatalf("the screen did %q, want %q", got, want)
	}
	for id, ends := range map[int]func(){
		10: func() { r.h.send(map[string]any{"t": "screenend", "id": 10}) },
		20: func() { r.h.asksFor(21, "thr_02") },
	} {
		before := len(r.screen.placed())
		goes := r.screen.holds()
		r.h.asksFor(id, "thr_01")
		r.h.sees(id, 700, 500)
		ends()
		r.h.asksFor(id+2, "thr_02")
		r.do(id+3, "read", nil) // answered after all of it is taken
		goes()
		if got := r.h.response(id + 2); got["ok"] == nil {
			t.Fatalf("the newer screen answered %v", got)
		}
		if got := r.screen.placed()[before:]; !slices.Contains(got, "Front T2") || slices.Contains(got, "Front T1") {
			t.Fatalf("the screen did %q, want the newer view's window alone", got)
		}
	}
}

// The host has at most as many messages on their way as may be, the one
// being written among them.
func TestAMessageBeingWrittenCounts(t *testing.T) {
	r, server := watched(t, 2)
	defer r.close()
	r.h.types(2, 0, "01")
	if _, err := server.Read(make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	for seq := 1; seq < screenInFlight; seq++ {
		r.h.types(2, seq, "01")
	}
	r.h.quiet(of("screenend", 2), "the screen ended within its bound")
	r.h.types(2, screenInFlight, "01")
	r.h.take(of("screenend", 2), "the end of a screen sent past its bound")
}

// Aqua's keys are the ones it is offered and nothing else: none holds a
// modifier, so it cannot paste what the person copied, and a chord is
// refused before anything is pressed.
func TestAquasKeysHoldNoModifier(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01")
	pressed := 0
	r.f.mu.Lock()
	r.f.pressed = func() { pressed++ }
	r.f.mu.Unlock()
	for i, key := range []string{"Ctrl+V", "Control+v", "Meta+v", "Shift+Insert", "Insert", "Paste", "v", "ctrl+Enter"} {
		if got := r.do(10+i, "key", map[string]any{"key": key}); !strings.Contains(got, `"code":"bad_key"`) {
			t.Fatalf("the key %s answered %s", key, got)
		}
	}
	if pressed != 0 {
		t.Fatalf("%d keys were pressed", pressed)
	}
}

// manager stands in for the window manager of a screen with no display behind
// it: it reads the driver's notes as the real one does, each after slow, and
// does what they say with windows of its own. While held it does none.
type manager struct {
	s    *screen
	slow time.Duration
	mu   sync.Mutex
	held bool
	// told counts the times it was told something.
	told int
	// windows are how far from the left each stands, by its number; moved is
	// each that was moved, and did what was done with one, in order.
	windows map[string]int
	// says is where Chrome last said each stands.
	says  map[string]int
	moved []string
	did   []string
}

func managed(t *testing.T) *manager {
	m := &manager{s: &screen{dir: t.TempDir(), ended: make(chan struct{}), numbers: map[int64]string{}},
		windows: map[string]int{}, says: map[string]int{}}
	if err := unix.Mkfifo(m.s.pipe(), 0o600); err != nil {
		t.Fatal(err)
	}
	told, err := os.OpenFile(m.s.pipe(), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { told.Close() })
	go func() {
		for lines := bufio.NewScanner(told); lines.Scan(); {
			time.Sleep(m.slow) // sleep-ok: how slow the window manager is
			m.reads()
		}
	}()
	return m
}

func (m *manager) reads() {
	m.with(func() { m.told++ })
	for held := true; held; {
		time.Sleep(time.Millisecond) // sleep-ok: a poll while the test holds it
		m.with(func() { held = m.held })
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	taken := filepath.Join(m.s.dir, "taken")
	if os.Rename(filepath.Join(m.s.dir, "note"), taken) != nil {
		return
	}
	note, _ := os.ReadFile(taken)
	for line := range strings.Lines(string(note)) {
		words := strings.Fields(line)
		switch {
		case words[0] == "All" && strings.Contains(line, "standing"):
			var said strings.Builder
			for number, left := range m.windows {
				fmt.Fprintln(&said, number, left)
			}
			_ = os.WriteFile(filepath.Join(m.s.dir, "standing"), []byte(said.String()), 0o600)
		case words[0] == "WindowId" && words[2] == "Move":
			by, _ := strconv.Atoi(strings.Trim(words[3], "wp"))
			m.windows[words[1]] += by
			m.moved = append(m.moved, words[1])
		case words[0] == "WindowId":
			m.did = append(m.did, strings.Join(words[2:], " ")+" of "+words[1])
		case words[0] == "GotoDesk":
			m.did = append(m.did, strings.Join(words, " "))
		case words[0] == "PipeRead":
			_ = os.Remove(taken)
		}
	}
}

// FVWM can return focus only to another window on the closing one's desk.
func TestTheScreensWindowsArePlacedOnTheirThreadsDesks(t *testing.T) {
	m := managed(t)
	tabs := []shownTab{
		{m: m, window: 1, number: "0x1", thread: "thr_mine"},
		{m: m, window: 2, number: "0x2", thread: "thr_next"},
		{m: m, window: 3, number: "0x3", thread: "thr_mine"},
	}
	ctx := context.Background()
	for _, tab := range tabs {
		m.with(func() { m.windows[tab.number] = 0 })
		if err := <-m.s.bring(ctx, behind, tab); err != nil {
			t.Fatal(err)
		}
	}
	if err := <-m.s.show(ctx, "thr_mine"); err != nil {
		t.Fatal(err)
	}
	if err := <-m.s.bring(ctx, front, tabs[2]); err != nil {
		t.Fatal(err)
	}
	m.with(func() {
		want := []string{
			"MoveToDesk 0 1 of 0x1", "Nop of 0x1",
			"MoveToDesk 0 2 of 0x2", "Nop of 0x2",
			"MoveToDesk 0 1 of 0x3", "Nop of 0x3",
			"GotoDesk 0 1",
			"MoveToDesk 0 1 of 0x3", "Raise of 0x3", "FlipFocus NoWarp of 0x3",
		}
		if !slices.Equal(m.did, want) {
			t.Fatalf("the window manager was told %q, want %q", m.did, want)
		}
	})
}

func TestDialogsFollowTheirManagedParents(t *testing.T) {
	desks := map[uint64]int{1: 2, 2: 0, 3: 0, 4: 0, 5: 0, 6: 0, 7: 0, 8: 0}
	dialogs := map[uint64]nativeDialog{
		2: {parent: 1, hidden: true},
		3: {parent: 2},
		4: {parent: 6},
		5: {parent: 99, hidden: true},
		6: {parent: 4},
		8: {parent: 7, hidden: true},
	}
	want := []string{
		"WindowId 0x2 Stick off",
		"WindowId 0x2 MoveToDesk 0 2",
		"WindowId 0x2 Iconify off",
		"WindowId 0x1 ThisWindow (Focused) WindowId 0x2 FlipFocus NoWarp",
		"WindowId 0x3 MoveToDesk 0 2",
		"WindowId 0x2 ThisWindow (Focused) WindowId 0x3 FlipFocus NoWarp",
	}
	if got := followParents(desks, dialogs); !slices.Equal(got, want) {
		t.Fatalf("the placement was %q, want %q", got, want)
	}
}

// with runs do while the window manager does nothing.
func (m *manager) with(do func()) {
	m.mu.Lock()
	defer m.mu.Unlock()
	do()
}

// hears waits until the window manager was told something times more.
func (m *manager) hears(t *testing.T, times int) {
	t.Helper()
	var before int
	m.with(func() { before = m.told })
	within(t, func() (more bool) { m.with(func() { more = m.told >= before+times }); return }, "the window manager to be told")
}

// shownTab is a tab of the window that Chrome numbers window and the display
// number.
type shownTab struct {
	m       *manager
	window  int64
	number  string
	refused error
	thread  string
}

func (s shownTab) threadName() string { return s.thread }

func (s shownTab) activate(context.Context) error { return s.refused }

// stands is a question late, as Chrome hears of a move after it is made.
func (s shownTab) stands(context.Context) (window int64, left int, err error) {
	s.m.with(func() {
		said, ok := s.m.says[s.number]
		if s.m.says[s.number] = s.m.windows[s.number]; !ok {
			said = s.m.windows[s.number]
		}
		left = said
	})
	return s.window, left, nil
}

// What is brought is the window asked for and no other, however slow the
// window manager is and whatever opens meanwhile: one whose number is not
// known is found among those that are not, each of which is back where it
// was, and one that is known is not moved.
func TestTheWindowBroughtIsTheOneAskedFor(t *testing.T) {
	m := managed(t)
	m.slow = 20 * time.Millisecond
	brought := func(how placing, tab shownTab, want string) {
		t.Helper()
		if err := <-m.s.bring(context.Background(), how, tab); err != nil {
			t.Fatal(err)
		}
		m.with(func() {
			if got := m.did[len(m.did)-1]; got != strings.Join(strings.Fields(want), " ") {
				t.Fatalf("the window manager was told %q, want %q", got, want)
			}
		})
	}
	person, aqua := shownTab{m: m, window: 1, number: "0xa"}, shownTab{m: m, window: 2, number: "0xb"}
	m.with(func() { m.windows["0xa"] = 0 })
	brought(filling, person, string(filling)+" of 0xa")
	m.with(func() { m.windows["0xb"] = 0; m.moved = nil })
	brought(filling, aqua, string(filling)+" of 0xb")
	brought(front, person, "FlipFocus NoWarp of 0xa")
	// Three nobody named yet, two of them at the same place.
	m.with(func() {
		if !slices.Equal(m.moved, []string{"0xb", "0xb"}) {
			t.Fatalf("%v were moved to find one window", m.moved)
		}
		m.windows["0xc"], m.windows["0xd"], m.windows["0xe"] = 480, 480, 479
	})
	for i, number := range []string{"0xd", "0xe", "0xc"} {
		brought(raised, shownTab{m: m, window: int64(3 + i), number: number}, "Raise of "+number)
	}
	// Two whose first move would end at one place.
	m.with(func() { m.windows["0xc0"], m.windows["0xc1"] = 480, 481 })
	for i, number := range []string{"0xc0", "0xc1"} {
		brought(raised, shownTab{m: m, window: int64(6 + i), number: number}, "Raise of "+number)
	}
	// One that is still opening: Chrome has it and the display does not.
	late := m.s.bring(context.Background(), front, shownTab{m: m, window: 9, number: "0xf"})
	m.hears(t, 3)
	m.with(func() { m.windows["0xf"] = 0 })
	if err := <-late; err != nil {
		t.Fatal(err)
	}
	brought(front, person, "FlipFocus NoWarp of 0xa")
	m.with(func() {
		if want := map[string]int{"0xa": 0, "0xb": 0, "0xc": 480, "0xd": 480, "0xe": 479, "0xc0": 480, "0xc1": 481, "0xf": 0}; !maps.Equal(m.windows, want) {
			t.Fatalf("the windows stand at %v, want %v", m.windows, want)
		}
		if got := m.did[len(m.did)-4 : len(m.did)-2]; !slices.Equal(got, []string{"Raise of 0xf", "FlipFocus NoWarp of 0xf"}) {
			t.Fatalf("the window that opened late was told %q", got)
		}
	})
}

// The window manager is waited for, one window after another; one given up on
// is not brought once it goes on, and one that Chrome does not show is not
// waited for.
func TestTheWindowManagerIsWaitedFor(t *testing.T) {
	m := managed(t)
	m.with(func() {
		m.held = true
		m.windows = map[string]int{"0x1": 0, "0x2": 0, "0x3": 0}
	})
	first := m.s.bring(context.Background(), front, shownTab{m: m, window: 1, number: "0x1"})
	gone, give := context.WithCancel(context.Background())
	second := m.s.bring(gone, front, shownTab{m: m, window: 2, number: "0x2"})
	third := m.s.bring(context.Background(), raised, shownTab{m: m, window: 3, number: "0x3"})
	refused := errors.New("no such window")
	fourth := m.s.bring(context.Background(), front, shownTab{m: m, refused: refused})
	give()
	m.with(func() { m.held = false })
	if err := <-first; err != nil {
		t.Fatal(err)
	}
	if err := <-second; !errors.Is(err, context.Canceled) {
		t.Fatalf("the window given up on ended with %v", err)
	}
	if err := <-third; err != nil {
		t.Fatal(err)
	}
	if err := <-fourth; !errors.Is(err, refused) {
		t.Fatalf("a window Chrome does not show ended with %v", err)
	}
	m.with(func() {
		if want := []string{"Raise of 0x1", "FlipFocus NoWarp of 0x1", "Raise of 0x3"}; !slices.Equal(m.did, want) {
			t.Fatalf("the window manager did %q, want %q", m.did, want)
		}
	})
}

// A window that is not found is looked for no longer than a moment, and what
// waits behind it is brought.
func TestAWindowThatIsNotFoundHoldsNothingUp(t *testing.T) {
	m := managed(t)
	m.with(func() { m.windows["0x1"] = 0 })
	lost := m.s.bring(context.Background(), front, shownTab{m: m, window: 9, number: "none"})
	next := m.s.bring(context.Background(), front, shownTab{m: m, window: 1, number: "0x1"})
	for _, each := range []struct {
		done <-chan error
		want bool
	}{{lost, true}, {next, false}} {
		select {
		case err := <-each.done:
			if (err != nil) != each.want {
				t.Fatalf("a window was brought with %v", err)
			}
		case <-time.After(findWait + 4*moveWait):
			t.Fatal("a window is looked for without end")
		}
	}
	m.with(func() {
		if want := []string{"Raise of 0x1", "FlipFocus NoWarp of 0x1"}; !slices.Equal(m.did, want) || m.windows["0x1"] != 0 {
			t.Fatalf("the window manager did %q, want %q, and the window stands at %d", m.did, want, m.windows["0x1"])
		}
	})
}

// What the window manager began before it was given up is waited for, since it
// does all of it.
func TestWhatTheWindowManagerBeganIsWaitedFor(t *testing.T) {
	m := managed(t)
	m.with(func() { m.held = true })
	ctx, give := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- m.s.tell(ctx, "WindowId 0x1 Raise") }()
	m.hears(t, 1)
	taken := filepath.Join(m.s.dir, "taken")
	if err := os.Rename(filepath.Join(m.s.dir, "note"), taken); err != nil {
		t.Fatal(err)
	}
	give()
	select {
	case err := <-done:
		t.Fatalf("it ended with %v before it was done", err)
	case <-time.After(100 * time.Millisecond):
	}
	if err := os.Remove(taken); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatalf("what was done ended with %v", err)
	}
}

// Windows open behind until the last that asked for it is done.
func TestWindowsOpenBehindUntilTheLastIsDone(t *testing.T) {
	s := managed(t).s
	stands := func() bool { _, err := os.Stat(filepath.Join(s.dir, "opening")); return err == nil }
	one, two := s.opening(), s.opening()
	one()
	one()
	if !stands() {
		t.Fatal("windows open in front while one still asks for behind")
	}
	two()
	if stands() {
		t.Fatal("windows open behind with nothing asking")
	}
}

// The screen is as large as the view it is shown in, within its bounds, and
// of its shape where they hold it.
func TestTheScreenIsAsLargeAsItsView(t *testing.T) {
	for _, c := range []struct{ view, want size }{
		{size{620, 522}, size{620, 522}},
		{size{1280, 900}, size{1280, 900}},
		{size{500, 400}, size{500, 400}},
		// Narrower or lower than the least: shown smaller, whole.
		{size{366, 650}, size{500, 888}},
		{size{250, 200}, size{500, 400}},
		{size{800, 320}, size{1000, 400}},
		// Larger than the most: shown larger.
		{size{2560, 1600}, size{1280, 800}},
		{size{1400, 1800}, size{700, 900}},
		// Of a shape the bounds do not hold.
		{size{366, 1400}, size{500, 900}},
		{size{3000, 100}, size{1280, 400}},
		{size{1, 1}, size{500, 500}},
	} {
		if got := screenFor(c.view); got != c.want {
			t.Errorf("a view of %v has a screen of %v, want %v", c.view, got, c.want)
		}
	}
}

// The screen takes a view's size before its window comes to the front and
// its connection opens, and another view's in its turn, after the older one
// ended; once nobody has seen it for a moment it goes back to its own. A
// request that says no size opens nothing.
func TestTheScreenFollowsItsView(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.screen.servers = make(chan net.Conn, 4)
	r.puts("thr_01")
	r.h.send(map[string]any{"t": "req", "id": 1000, "win": "thr_01", "op": "screen", "args": map[string]any{"width": 500}})
	if got := r.h.response(1000); !strings.Contains(fmt.Sprint(got), "bad_request") {
		t.Fatalf("a screen of no size answered %v", got)
	}
	r.watchAt(1001, 366, 650)
	r.watchAt(1002, 900, 500)
	r.h.take(of("screenend", 1001), "the end of the older view's connection")
	time.Sleep(restWait * 3 / 2) // sleep-ok: the time after which a screen nobody sees would have gone back
	want := []string{"500x888", "Front T1", "900x500", "Front T1"}
	if got := r.screen.placed(); !slices.Equal(got, want) {
		t.Fatalf("the screen did %q, want %q", got, want)
	}
	// A view that ends and opens again within the moment finds it as it was.
	r.h.send(map[string]any{"t": "screenend", "id": 1002})
	time.Sleep(restWait / 4) // sleep-ok: a part of the moment
	r.watchAt(1003, 700, 500)
	r.h.send(map[string]any{"t": "screenend", "id": 1003})
	want = append(want, "700x500", "Front T1", "1280x900")
	within(t, func() bool { return len(r.screen.placed()) >= len(want) }, "the screen's going back to its own size")
	if got := r.screen.placed(); !slices.Equal(got, want) {
		t.Fatalf("the screen did %q, want %q", got, want)
	}
}

// turns holds what the screen does until what it answers is called.
func (f *fakeScreen) turns() func() {
	f.mu.Lock()
	defer f.mu.Unlock()
	held, before := make(chan struct{}), f.last
	f.last = held
	return sync.OnceFunc(func() {
		if before != nil {
			<-before
		}
		close(held)
	})
}

func (h *pageHost) sees(id, width, height int) {
	h.t.Helper()
	h.send(map[string]any{"t": "screensize", "id": id, "width": width, "height": height})
}

// A view that changes size has the screen take that and nothing else: its
// connection goes on, and nothing is raised or given the keyboard. Of sizes
// that wait the last alone is taken, as is one said while the connection
// opens, and none once it has ended.
func TestAViewThatChangesSizeKeepsItsConnection(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.screen.servers = make(chan net.Conn, 4)
	r.puts("thr_01")
	want := []string{"900x500", "Front T1"}
	does := func(what string, more ...string) {
		t.Helper()
		want = append(want, more...)
		within(t, func() bool { return len(r.screen.placed()) >= len(want) }, what)
		if got := r.screen.placed(); !slices.Equal(got, want) {
			t.Fatalf("%s: the screen did %q, want %q", what, got, want)
		}
	}
	server := r.watchAt(1001, 900, 500)
	turn := r.screen.turns()
	for n := range 80 {
		r.h.sees(1001, 621+n, 500)
	}
	r.do(8, "read", nil) // answered after the sizes are taken
	turn()
	does("the last size", "700x500")
	if _, err := server.Write([]byte("on")); err != nil {
		t.Fatal(err)
	}
	if got := string(r.h.drawn(1001, 0)); got != "on" {
		t.Fatalf("the connection that stood gave %q", got)
	}

	turn = r.screen.turns()
	r.h.sees(1001, 640, 480)
	r.h.send(map[string]any{"t": "screenend", "id": 1001})
	r.h.sees(1001, 650, 490)
	r.h.asksFor(1002, "thr_01")
	r.h.sees(1002, 800, 600)
	r.do(9, "read", nil) // answered after all of it is taken
	turn()
	if got := r.h.response(1002); got["ok"] == nil {
		t.Fatalf("the screen answered %v", got)
	}
	does("the next view's own sizes", "1280x900", "Front T1", "800x600")
}

func TestAServerThatMissesItsFirstEndIsAskedAgain(t *testing.T) {
	cmd := exec.Command("/bin/sh", "-c", "trap 'trap - TERM' TERM; echo up; while :; do sleep 0.01; done")
	up, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	server, err := start(cmd)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := up.Read(make([]byte, 3)); err != nil {
		t.Fatal(err)
	}
	began := time.Now()
	(&screen{server: server, dir: t.TempDir()}).close()
	if took := time.Since(began); took >= closeWait {
		t.Fatalf("the screen took %v to close, until its server was killed", took)
	}
}
