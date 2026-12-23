// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeScreen is a display whose VNC server is the test's end of each
// connection, and which notes what is raised and each size it is given, in
// order, and whether windows open behind. While a menu stands nothing is brought anywhere, and with a socket
// a connection is a real one to it.
type fakeScreen struct {
	chrome   *pageChrome
	mu       sync.Mutex
	brought  []string
	openings int
	last     chan struct{}
	menu     chan struct{}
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

func (f *fakeScreen) bring(ctx context.Context, how placing, activate func() error) <-chan error {
	f.mu.Lock()
	defer f.mu.Unlock()
	before, seen, menu, done := f.last, make(chan struct{}), f.menu, make(chan error, 1)
	f.last = seen
	go func() {
		defer close(seen)
		if before != nil {
			<-before
		}
		if menu != nil {
			select {
			case <-menu:
			case <-ctx.Done():
				done <- ctx.Err()
				return
			}
		}
		err := activate()
		if err == nil && how != behind {
			f.chrome.mu.Lock()
			target := f.chrome.activated[len(f.chrome.activated)-1]
			f.chrome.mu.Unlock()
			f.mu.Lock()
			f.brought = append(f.brought, string(how)+" "+target)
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

// opensMenu has a menu stand on the screen until what it answers is called.
func (f *fakeScreen) opensMenu() func() {
	f.mu.Lock()
	defer f.mu.Unlock()
	menu := make(chan struct{})
	f.menu = menu
	return sync.OnceFunc(func() {
		f.mu.Lock()
		f.menu = nil
		f.mu.Unlock()
		close(menu)
	})
}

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
// make, whoever opened them; one more is closed and never runs, and one
// opens again once one has gone.
func TestTheWindowsTheDriverDidNotMakeAreBounded(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	if shown := r.h.put(1, "thr_01", testRoot, "index.html", testSite, 64); shown["ok"] == nil {
		t.Fatalf("the put answered %v", shown)
	}
	r.f.navigated()
	var last string
	for i := range maxOthers {
		last = r.f.attachToBrowser("page", []string{"", "T1"}[i%2])
		ranWithin(t, r.f, "a window within the bound")
	}
	for _, opener := range []string{"", "T1"} {
		closedWithin(t, r.f, "X"+r.f.attachToBrowser("page", opener))
	}
	select {
	case run := <-r.f.runs:
		t.Fatalf("%s ran past the bound", run)
	case <-time.After(200 * time.Millisecond):
	}
	r.f.write(map[string]any{"method": "Target.targetDestroyed", "params": map[string]any{"targetId": "X" + last}})
	next := r.f.attachToBrowser("page", "")
	if run := ranWithin(t, r.f, "a window once one has gone"); run != next {
		t.Fatalf("%s ran in place of %s", run, next)
	}
}

// The host is told which threads' windows stand, and how many beside them,
// before the answer of the request that changed it, as one goes, and when it
// asks; a thread's window past the bound is refused and nothing is made.
func TestTheHostIsToldWhichWindowsStand(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	told := func(names string, others int) {
		t.Helper()
		m := r.h.take(func(m map[string]any) bool { return m["t"] == "windows" }, "the windows that stand")
		if got, want := fmt.Sprint(m["names"], " ", m["others"]), fmt.Sprint(names, " ", others); got != want {
			t.Fatalf("the host was told %s, not %s", got, want)
		}
	}
	open := func(id int, win string) map[string]any {
		t.Helper()
		r.h.sendPut(id, win, testRoot, "index.html", testSite, 64)
		return r.h.response(id)
	}
	stand := "["
	for id := 1; id <= maxWindows; id++ {
		win := fmt.Sprintf("thr_%d", id)
		if shown := open(id, win); shown["ok"] == nil {
			t.Fatalf("the put answered %v", shown)
		}
		r.f.navigated()
		if stand != "[" {
			stand += " "
		}
		stand += win
		if len(r.h.held) != 1 {
			t.Fatalf("before the put's answer came %v", r.h.held)
		}
		told(stand+"]", 0)
	}
	r.f.attachToBrowser("page", "")
	told(stand+"]", 1)
	refused := open(9, "thr_9")
	if e, _ := refused["error"].(map[string]any); e["code"] != "too_many_windows" {
		t.Fatalf("a window past the bound answered %v", refused)
	}
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "windows" }, "a refused window moved something")
	r.h.send(map[string]any{"t": "which"})
	told(stand+"]", 1)
	r.h.send(map[string]any{"t": "req", "id": 10, "win": "thr_1", "op": "close", "args": map[string]any{}})
	told("[thr_2 thr_3 thr_4]", 1)
	if shown := open(11, "thr_9"); shown["ok"] == nil {
		t.Fatalf("a window in a closed one's place answered %v", shown)
	}
	told("[thr_2 thr_3 thr_4 thr_9]", 1)
}

// A window that opens while a press of Aqua's runs in its opener is raised
// without the keyboard when the person was shown that opener, and stays
// behind when not; one that opens meanwhile from anywhere else comes to the
// front with the keyboard; a tab is left where it is. Whatever opens while
// Aqua presses nowhere, just after a press too, is the window manager's, which
// gives it both.
func TestWhereAWindowOpens(t *testing.T) {
	for _, c := range []struct {
		what, opener    string
		pressing, press string
		tab             bool
		want            string
	}{
		{"nothing pressed or opened", "T1", "", "", false, ""},
		{"the person's, just after Aqua pressed in its opener", "T1", "", "thr_01", false, ""},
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
			r.b.mu.Lock()
			r.b.shown = r.b.windows["thr_01"]
			r.b.mu.Unlock()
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

// Windows open behind until one that Aqua's press opened, or that was made
// for it, has been seen by the window manager, however long a menu keeps it.
func TestAWindowOfAquasOpensBehindUntilItIsSeen(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	closes := r.screen.opensMenu()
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
	closes()
	within(t, func() bool { return open() == 0 }, "the end of the opening behind")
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

func (r *pageRig) puts(windows ...string) {
	r.h.t.Helper()
	for i, win := range windows {
		if shown := r.h.put(i+1, win, testRoot, "index.html", testSite, 64); shown["ok"] == nil {
			r.h.t.Fatalf("the put answered %v", shown)
		}
		r.f.navigated()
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

// Of screens asked for together only the newest opens, and it is the one
// whose window ends in front; each older is answered that it was ended.
func TestScreensAskedForTogetherEndWithTheNewest(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01", "thr_02")
	r.screen.servers = make(chan net.Conn, 4)
	closes := r.screen.opensMenu()
	r.h.asksFor(3, "thr_02")
	r.h.asksFor(4, "thr_01")
	if got := fmt.Sprint(r.h.response(3)); !strings.Contains(got, "ended") {
		t.Fatalf("the older screen answered %s", got)
	}
	closes()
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

// While a menu stands open the window manager moves no window: the screen
// opens all the same, within its own moment, and its window comes to the
// front once the menu is closed.
func TestAScreenOpensWhileAMenuStands(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.puts("thr_01")
	r.screen.servers = make(chan net.Conn, 1)
	closes := r.screen.opensMenu()
	r.watch(3)
	if got := r.screen.done(); got != "" {
		t.Fatalf("the screen brought %q while a menu stood", got)
	}
	closes()
	within(t, func() bool { return r.screen.done() == "Front T1" }, "the window's coming to the front")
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

// noted is a screen with no display behind it, whose notes the test takes as
// the window manager does.
func noted(t *testing.T) (*screen, func() string) {
	s := &screen{dir: t.TempDir(), ended: make(chan struct{})}
	return s, func() string {
		note := filepath.Join(s.dir, "bring")
		said, err := os.ReadFile(note)
		if err != nil {
			return ""
		}
		_ = os.Remove(note)
		return strings.TrimSpace(string(said))
	}
}

// The window manager is asked again until it does as it is told, one window
// after another, each told its own; one given up on is asked for no more,
// and one that cannot be activated is not waited for.
func TestTheWindowManagerIsAskedUntilItActs(t *testing.T) {
	s, take := noted(t)
	asked := make(chan string, 8)
	ask := func(name string) func() error {
		return func() error { asked <- name; return nil }
	}
	first := s.bring(context.Background(), front, ask("one"))
	gone, give := context.WithCancel(context.Background())
	second := s.bring(gone, front, ask("two"))
	third := s.bring(context.Background(), raised, ask("three"))
	fourth := s.bring(context.Background(), front, func() error { return errors.New("no such window") })
	// The first asking is lost, as one is while a menu stands.
	for range 2 {
		if got := <-asked; got != "one" {
			t.Fatalf("%s asked while one's was not taken", got)
		}
	}
	give()
	if got := take(); got != "Front" {
		t.Fatalf("the first window was told %q", got)
	}
	if err := <-first; err != nil {
		t.Fatal(err)
	}
	if err := <-second; !errors.Is(err, context.Canceled) {
		t.Fatalf("the window given up on ended with %v", err)
	}
	if got := <-asked; got != "three" {
		t.Fatalf("%s asked third", got)
	}
	if got := take(); got != "Raise" {
		t.Fatalf("the third window was told %q", got)
	}
	if err := <-third; err != nil {
		t.Fatal(err)
	}
	if err := <-fourth; err == nil || take() != "" {
		t.Fatalf("a window that is gone ended with %v, its note left", err)
	}
}

// Windows open behind until the last that asked for it is done.
func TestWindowsOpenBehindUntilTheLastIsDone(t *testing.T) {
	s, _ := noted(t)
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
	r.h.send(map[string]any{"t": "which"})
	r.h.take(func(m map[string]any) bool { return m["t"] == "windows" }, "the word after the sizes")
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
	turn()
	if got := r.h.response(1002); got["ok"] == nil {
		t.Fatalf("the screen answered %v", got)
	}
	does("the next view's own sizes", "1280x900", "Front T1", "800x600")
}
