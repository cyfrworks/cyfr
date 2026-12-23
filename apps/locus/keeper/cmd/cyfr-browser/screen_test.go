// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeScreen is a display whose VNC server is the test's end of each
// connection, and which notes what is brought to the front.
type fakeScreen struct {
	mu      sync.Mutex
	brought []string
	presses int
	servers chan net.Conn
}

func (f *fakeScreen) acted() {
	f.mu.Lock()
	f.presses++
	f.mu.Unlock()
}

func (f *fakeScreen) bring(front bool, activate func() error) error {
	if err := activate(); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.brought = append(f.brought, map[bool]string{true: "front", false: "raise"}[front])
	return nil
}

func (f *fakeScreen) dial() (net.Conn, error) {
	if f.servers == nil {
		return nil, errors.New("no server")
	}
	ours, theirs := net.Pipe()
	f.servers <- theirs
	return ours, nil
}

func (f *fakeScreen) done() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strings.Join(f.brought, " ")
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
	r.h.send(map[string]any{"t": "req", "id": id, "win": "thr_01", "op": "screen", "args": map[string]any{}})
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
	if got := r.screen.done(); got != "front" {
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
	r.h.send(map[string]any{"t": "req", "id": 3, "win": "thr_09", "op": "screen", "args": map[string]any{}})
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
		// The connections open in no order of their numbers here, and a lower
		// one is the older: each is ended by the host first.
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

// An action a box stops is refused at once, quoting it, as is every one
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
	read := string(must(json.Marshal(r.h.response(2))))
	if !strings.Contains(read, `"code":"dialog"`) || !strings.Contains(read, `Delete \\\"it\\\"?`) ||
		!strings.Contains(read, "Enter accepts") || !strings.Contains(read, "Escape dismisses") {
		t.Fatalf("the read the box stopped answered %s", read)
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

// A window that opens just after Aqua pressed, or opened one, is brought to
// the front when that press cannot have opened it, is raised without the keyboard when it did
// in the window the person was shown, and stays behind when it did in
// another; a tab is left where it is, and so is every window while Aqua
// does neither.
func TestWhereAWindowOpens(t *testing.T) {
	for _, c := range []struct {
		what, opener string
		pressed      []string
		shown        string
		tab          bool
		want         string
	}{
		{"nothing pressed or opened", "T1", nil, "thr_01", false, ""},
		{"a page's in the person's window, just after Aqua opened one", "T1", []string{""}, "thr_01", false, "front"},
		{"the person's, while Aqua presses elsewhere", "", []string{"thr_02"}, "thr_01", false, "front"},
		{"a page's in the person's window, while Aqua presses elsewhere", "T1", []string{"thr_02"}, "thr_01", false, "front"},
		{"Aqua's, in the window shown", "T1", []string{"thr_01"}, "thr_01", false, "raise"},
		{"Aqua's, in another window", "T2", []string{"thr_02"}, "thr_01", false, ""},
		{"a tab", "", []string{"thr_02"}, "thr_01", true, ""},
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
			r.b.mu.Lock()
			r.b.shown = r.b.windows[c.shown]
			r.b.acted = time.Time{}
			r.b.mu.Unlock()
			for _, win := range c.pressed {
				r.b.acting(r.b.windows[win])
			}
			if c.tab {
				r.f.mu.Lock()
				r.f.tabs["T1"], r.f.tabs["XC1"] = 7, 7
				r.f.mu.Unlock()
			}
			r.f.attachToBrowser("page", c.opener)
			ranWithin(t, r.f, c.what)
			deadline := time.Now().Add(300 * time.Millisecond)
			for r.screen.done() != c.want && time.Now().Before(deadline) || c.want == "" && time.Now().Before(deadline) {
				time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of what the screen was asked
			}
			if got := r.screen.done(); got != c.want {
				t.Fatalf("the screen brought %q, want %q", got, c.want)
			}
		})
	}
}
