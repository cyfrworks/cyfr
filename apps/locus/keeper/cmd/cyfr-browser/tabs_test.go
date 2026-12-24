// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/base64"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
)

// tabsOf waits until the host is told win's tabs as want says them: each its
// address and whose it is, the one in front marked by a star.
func (h *pageHost) tabsOf(win string, want ...string) {
	h.t.Helper()
	var last []string
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		m := h.take(func(m map[string]any) bool { return m["t"] == "tabs" && m["win"] == win }, fmt.Sprintf("the tabs %v of %s, last told %v", want, win, last))
		if last = told(m); slices.Equal(last, want) {
			return
		}
	}
	h.t.Fatalf("the host was told %s holds %v, not %v", win, last, want)
}

func told(m map[string]any) []string {
	var all []string
	for i, each := range m["tabs"].([]any) {
		t := each.(map[string]any)
		one := fmt.Sprint(t["by"], " ", t["url"])
		if m["front"] == float64(i) {
			one += " *"
		}
		all = append(all, one)
	}
	return all
}

func (h *pageHost) ask(id int, win, op string, args map[string]any) map[string]any {
	h.t.Helper()
	h.send(map[string]any{"t": "req", "id": id, "win": win, "op": op, "args": args})
	return h.response(id)
}

func (h *pageHost) opens(id int, win, address string) {
	h.t.Helper()
	if got := h.ask(id, win, "open", map[string]any{"url": address}); got["ok"] == nil {
		h.t.Fatalf("the open answered %v", got)
	}
}

// tabIn has a tab open in the window of the target beside, from opener, at
// address.
func (f *pageChrome) tabIn(beside, target, opener, address string) {
	f.t.Helper()
	f.mu.Lock()
	f.tabs[target] = f.windowOf(beside)
	f.mu.Unlock()
	f.attachTargetToBrowser(target, "page", opener)
	ranWithin(f.t, f, "the tab "+target)
	f.visits(target, address)
}

// asks has the page of session ask for address as a press with a key held
// does, and Chrome make target of it, if any, before the page answers again.
func (f *pageChrome) asks(session, address, target string) {
	f.t.Helper()
	answer := make(chan struct{})
	f.mu.Lock()
	f.settles = answer
	f.mu.Unlock()
	f.event(session, "Page.frameRequestedNavigation", map[string]any{"frameId": "F", "url": address, "disposition": "newWindow"})
	if target != "" {
		f.opensAt(target, address)
	}
	<-answer
}

// opensAt has target open at address with no opener named, as Chrome says it.
func (f *pageChrome) opensAt(target, address string) {
	f.t.Helper()
	info := func(url string) map[string]any {
		return map[string]any{"targetInfo": map[string]any{"targetId": target, "type": "page", "url": url}}
	}
	f.write(map[string]any{"method": "Target.targetCreated", "params": info(address)})
	f.write(map[string]any{"method": "Target.targetInfoChanged", "params": info("")})
	f.attachTargetToBrowser(target, "page", "")
	ranWithin(f.t, f, "the window "+target)
	f.visits(target, address)
}

// A window a page asked for is of that page's thread, whoever is watched, and
// so is one asked for in a frame of another process there or in a tab it
// opened. An ask Chrome blocked takes no window that comes later: that is the
// person's, as one nothing asked for is.
func TestAWindowIsOfThePageThatAskedForIt(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.opens(1, "thr_01", "https://example.com/a")
	r.h.opens(2, "thr_02", "https://example.com/b")
	r.shown("thr_01")
	whose := func(target string) string {
		r.b.mu.Lock()
		defer r.b.mu.Unlock()
		o := r.b.others[target]
		return fmt.Sprint(o.name, " ", o.of != nil)
	}
	is := func(target, want string) {
		t.Helper()
		if got := whose(target); got != want {
			t.Fatalf("%s is of %s, not %s", target, got, want)
		}
	}
	r.f.asks("S2", "https://example.com/?page", "Xpage")
	is("Xpage", "thr_02 true")
	frame := r.f.attach("S2", "iframe")
	ranWithin(t, r.f, "a frame of another process")
	r.f.asks(frame, "https://example.com/?frame", "Xframe")
	is("Xframe", "thr_02 true")
	tab := r.f.attachToBrowser("page", "T2")
	ranWithin(t, r.f, "a tab the page opened")
	r.f.asks(tab, "https://example.com/?tab", "Xtab")
	is("Xtab", "thr_02 true")
	inner := r.f.attach(tab, "iframe")
	ranWithin(t, r.f, "a frame in that tab")
	r.f.asks(inner, "https://example.com/?inner", "Xinner")
	is("Xinner", "thr_02 true")

	r.f.asks("S2", "https://example.com/?blocked", "")
	within(t, func() bool {
		r.b.mu.Lock()
		defer r.b.mu.Unlock()
		return len(r.b.asks) == 0
	}, "the blocked ask to be forgotten")
	r.f.opensAt("Xlater", "https://example.com/?blocked")
	is("Xlater", "thr_01 false")
	r.f.opensAt("Xnew", "chrome://newtab/")
	is("Xnew", "thr_01 false")
}

// The host is told a thread's tabs as they change: their addresses, in
// order, whose each is and which is in front, the person's own among them.
// A blank tab and a window a page opened apart are none, and another
// thread's tabs are told as that one's.
func TestTheHostIsToldAWindowsTabs(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.opens(1, "thr_01", "https://example.com/?q=a&n=2")
	r.h.tabsOf("thr_01", "aqua https://example.com/?q=a&n=2 *")
	r.f.tabIn("T1", "Xp", "T1", "https://example.org/a")
	r.h.tabsOf("thr_01", "aqua https://example.com/?q=a&n=2", "page https://example.org/a *")
	r.shown("thr_01")
	r.f.tabIn("T1", "Xm", "", "about:blank")
	r.f.visits("Xm", "https://example.net/mine")
	r.h.tabsOf("thr_01", "aqua https://example.com/?q=a&n=2", "page https://example.org/a", "person https://example.net/mine *")

	r.h.opens(2, "thr_02", "https://example.com/other")
	r.h.tabsOf("thr_02", "aqua https://example.com/other *")
	r.f.tabIn("Xapart", "Xapart", "T1", "https://example.org/popup")
	r.f.visits("T1", "https://example.com/next")
	r.h.tabsOf("thr_01", "aqua https://example.com/next", "page https://example.org/a", "person https://example.net/mine *")

	// An address that changes with nothing opened or closed is told too.
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "tabs" }, "tabs that did not change were told again")
	time.Sleep(2 * lookPause) // sleep-ok: past the least time between two looks, after which none is due
	r.f.visits("Xm", "https://example.net/moved")
	r.h.tabsOf("thr_01", "aqua https://example.com/next", "page https://example.org/a", "person https://example.net/moved *")
}

// An address too long to be kept is told without its query and fragment,
// and as its site alone when that is too long as well.
func TestALongAddressIsToldShorter(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	long := strings.Repeat("x", maxAddress)
	r.h.opens(1, "thr_01", "https://example.com/a?n=1")
	r.h.tabsOf("thr_01", "aqua https://example.com/a?n=1 *")
	r.f.visits("T1", "https://example.com/a?q="+long)
	r.h.tabsOf("thr_01", "aqua https://example.com/a *")
	r.f.visits("T1", "https://example.com:8443/"+long+"#at")
	r.h.tabsOf("thr_01", "aqua https://example.com:8443/ *")
}

// A window put away is told whole and then closed with every tab in its
// thread's name, another thread's left alone; one closed on purpose is told
// as holding none.
func TestAWindowPutAwayIsToldBeforeItGoes(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.opens(1, "thr_01", "https://example.com/")
	r.h.opens(2, "thr_02", "https://example.com/other")
	r.shown("thr_01")
	r.f.tabIn("T1", "Xm", "", "https://example.net/mine")
	r.h.tabsOf("thr_02", "aqua https://example.com/other *")
	r.f.mu.Lock()
	r.f.shows[r.f.windowOf("T1")] = "T1"
	r.f.mu.Unlock()
	if got := r.h.ask(3, "thr_01", "putaway", nil); fmt.Sprint(got["ok"]) != "map[closed:true]" {
		t.Fatalf("putting the window away answered %v", got)
	}
	// Chrome says nothing of a tab brought to the front, so that is told by
	// the last look alone; and nothing is told of the window after it.
	var last map[string]any
	for _, m := range r.h.held {
		if m["win"] == "thr_01" && m["t"] == "tabs" {
			last = m
		}
	}
	if want := []string{"aqua https://example.com/ *", "person https://example.net/mine"}; !slices.Equal(told(last), want) {
		t.Fatalf("the window put away was last told as %v, want %v", told(last), want)
	}
	r.f.mu.Lock()
	left := slices.Clone(r.f.pages)
	r.f.mu.Unlock()
	if !slices.Equal(left, []string{"T2"}) {
		t.Fatalf("after one thread's window was put away stand %v", left)
	}
	if got := r.h.ask(4, "thr_01", "putaway", nil); fmt.Sprint(got["ok"]) != "map[closed:false]" {
		t.Fatalf("putting away a window that is gone answered %v", got)
	}
	r.h.ask(5, "thr_02", "close", nil)
	r.h.tabsOf("thr_02")
}

// While another tab is in front of its window a read says so, and nothing of
// that tab. Aqua goes on from it in a tab of its own: at its address, with the
// answer, the boxes and the notices of any open, while that tab stands on.
func TestAquaOpensTheAddressInFront(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.opens(1, "thr_01", "https://example.com/")
	r.h.opens(2, "thr_02", "https://example.com/other")
	r.shown("thr_01")
	reads := func(id int, win string) string {
		t.Helper()
		return fmt.Sprint(r.h.ask(id, win, "read", nil))
	}
	if got := reads(3, "thr_01"); strings.Contains(got, "note") {
		t.Fatalf("a read of the one tab answered %s", got)
	}
	r.f.tabIn("T1", "Xm", "", "https://example.net/?secret")
	if got := reads(4, "thr_01"); !strings.Contains(got, "url:https://example.com/]") || !strings.Contains(got, anotherInFront) || strings.Contains(got, "example.net") {
		t.Fatalf("a read behind another tab answered %s", got)
	}
	r.f.box("S1", "confirm", "Leave?")
	r.b.mu.Lock()
	own := r.b.windows["thr_01"]
	r.b.mu.Unlock()
	within(t, func() bool { _, x := own.standing(); return x != nil }, "the box to stand")
	if got := fmt.Sprint(r.h.ask(5, "thr_01", "front", nil)); !strings.Contains(got, "dialog") {
		t.Fatalf("going on behind a box answered %s", got)
	}
	r.h.ask(6, "thr_01", "key", map[string]any{"key": "Escape"})
	<-r.f.boxed
	if got := fmt.Sprint(r.h.ask(7, "thr_01", "front", nil)["ok"]); got != "map[title:Put url:https://example.net/?secret]" {
		t.Fatalf("going on from the tab in front answered %s", got)
	}
	r.h.opens(8, "thr_01", "https://example.net/on")
	r.h.tabsOf("thr_01", "aqua https://example.net/on", "person https://example.net/?secret *")

	// The tab moved into another thread's window: it is in front of that one's.
	r.f.mu.Lock()
	r.f.tabs["Xm"] = r.f.windowOf("T2")
	r.f.shows[r.f.windowOf("T1")], r.f.shows[r.f.windowOf("T2")] = "T1", "Xm"
	r.f.mu.Unlock()
	if got := reads(9, "thr_01"); strings.Contains(got, "note") {
		t.Fatalf("a read of the window the tab left answered %s", got)
	}
	if got := fmt.Sprint(r.h.ask(10, "thr_02", "front", nil)); !strings.Contains(got, "url:https://example.net/?secret") {
		t.Fatalf("going on in the window the tab came to answered %s", got)
	}
}

// Where Aqua has no tab there is none in front, and a tab that shows no page
// of the web is not gone on from.
func TestAquaGoesOnFromAPageOfTheWebAlone(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.opens(1, "thr_01", "https://example.com/")
	r.shown("thr_01")
	r.f.tabIn("T1", "Xm", "", "chrome://newtab/")
	for id, address := range map[int]string{2: "chrome://newtab/", 3: "about:blank", 4: "file:///etc/passwd", 5: "https://example.net/" + strings.Repeat("x", maxAddress)} {
		r.f.visits("Xm", address)
		if got := fmt.Sprint(r.h.ask(id, "thr_01", "front", nil)); !strings.Contains(got, errNoFront.Message) {
			t.Fatalf("going on from %.40s answered %s", address, got)
		}
	}
	r.f.visits("Xm", "https://example.net/mine")
	r.h.ask(6, "thr_01", "close", nil)
	if got := fmt.Sprint(r.h.ask(7, "thr_01", "front", nil)); !strings.Contains(got, errNoWindow.Message) {
		t.Fatalf("going on where Aqua has no tab answered %s", got)
	}
	r.h.tabsOf("thr_01", "person https://example.net/mine *")
}

// Aqua goes on from the tab that is in front once its window's earlier action
// is over, and in the window that stands: one closed meanwhile is not made
// again.
func TestAquaGoesOnFromWhatIsInFrontAsItsTurnComes(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.opens(1, "thr_01", "https://example.com/")
	r.shown("thr_01")
	r.f.tabIn("T1", "Xm", "", "https://example.net/old")
	waits := func(id int) {
		t.Helper()
		r.h.quiet(func(m map[string]any) bool { return m["t"] == "res" && m["id"] == float64(id) }, "going on did not wait")
	}

	comes := make(chan struct{})
	r.f.fail("https://example.com/next", navFail{until: comes})
	r.h.send(map[string]any{"t": "req", "id": 2, "win": "thr_01", "op": "open", "args": map[string]any{"url": "https://example.com/next"}})
	r.b.mu.Lock()
	own := r.b.windows["thr_01"]
	r.b.mu.Unlock()
	within(t, func() bool {
		free := own.op.TryLock()
		if free {
			own.op.Unlock()
		}
		return !free
	}, "the open to run")
	r.h.send(map[string]any{"t": "req", "id": 3, "win": "thr_01", "op": "front"})
	waits(3)
	r.f.visits("Xm", "https://example.net/new")
	close(comes)
	r.h.response(2)
	if got := fmt.Sprint(r.h.response(3)["ok"]); got != "map[title:Put url:https://example.net/new]" {
		t.Fatalf("going on after an open answered %s", got)
	}

	stalls := make(chan struct{})
	r.f.mu.Lock()
	r.f.stalls = stalls
	r.f.mu.Unlock()
	r.h.send(map[string]any{"t": "req", "id": 4, "win": "thr_01", "op": "front"})
	waits(4)
	r.h.ask(5, "thr_01", "close", nil)
	close(stalls)
	if got := r.h.response(4); got["ok"] != nil {
		t.Fatalf("going on in a window closed meanwhile answered %s", got)
	}
	r.h.tabsOf("thr_01", "person https://example.net/new *")
}

// Aqua goes on from a tab of a window made again before that tab's page has
// come, and hears that the window opened again whichever it does first.
func TestAquaGoesOnFromAWindowMadeAgain(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.ask(1, "thr_01", "restore", restoring(2))
	r.f.visits("O2", "")
	got := fmt.Sprint(r.h.ask(2, "thr_01", "front", nil))
	if !strings.Contains(got, "url:https://example.net/mine") || !strings.Contains(got, openedAgain) {
		t.Fatalf("going on in a window made again answered %s", got)
	}
	r.h.ask(3, "thr_02", "restore", restoring(1))
	got = fmt.Sprint(r.h.ask(4, "thr_02", "read", nil))
	if !strings.Contains(got, openedAgain+" "+anotherInFront) {
		t.Fatalf("the first read of a window made again answered %s", got)
	}

	// Aqua's own in front, its page not come yet.
	comes := make(chan struct{})
	r.f.fail("https://example.com/", navFail{until: comes})
	r.h.ask(5, "thr_03", "restore", restoring(0))
	r.h.send(map[string]any{"t": "req", "id": 6, "win": "thr_03", "op": "front"})
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "res" && m["id"] == float64(6) }, "going on did not wait for the page")
	close(comes)
	if got := fmt.Sprint(r.h.response(6)); !strings.Contains(got, "url:https://example.com/") || !strings.Contains(got, openedAgain) {
		t.Fatalf("going on before its page had come answered %s", got)
	}
}

// A window whose page crashed is not told as closed on purpose, so what was
// told of it last stands.
func TestACrashedWindowIsNoCloseOnPurpose(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.h.opens(1, "thr_01", "https://example.com/")
	r.h.tabsOf("thr_01", "aqua https://example.com/ *")
	r.f.write(map[string]any{"method": "Target.targetCrashed", "params": map[string]any{"targetId": "T1"}})
	r.h.take(func(m map[string]any) bool { return m["t"] == "windows" && len(m["names"].([]any)) == 0 }, "the crashed window's end")
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "tabs" }, "a crashed window was told as holding other tabs")
}

// The host's end has the tabs told a last time, and the driver ends.
func TestTheHostsEndTellsTheTabsALastTime(t *testing.T) {
	r := newPageRig(t)
	r.h.opens(1, "thr_01", "https://example.com/")
	r.shown("thr_01")
	r.f.tabIn("T1", "Xm", "", "https://example.net/mine")
	r.h.tabsOf("thr_01", "aqua https://example.com/", "person https://example.net/mine *")
	r.f.mu.Lock()
	r.f.shows[r.f.windowOf("T1")] = "T1"
	r.f.mu.Unlock()
	r.h.send(map[string]any{"t": "end"})
	r.h.tabsOf("thr_01", "aqua https://example.com/ *", "person https://example.net/mine")
	select {
	case err := <-r.served:
		if err != nil {
			t.Fatalf("the driver ended with %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the driver goes on after the host's end")
	}
}

// The last look is over within its time though an earlier one waits for
// Chrome still, which has its own time to close after it.
func TestTheLastLookWaitsForNoEarlierOne(t *testing.T) {
	r := newPageRig(t)
	r.h.opens(1, "thr_01", "https://example.com/")
	r.h.tabsOf("thr_01", "aqua https://example.com/ *")
	stalls := make(chan struct{})
	defer close(stalls)
	r.f.mu.Lock()
	r.f.stalls = stalls
	r.f.mu.Unlock()
	r.h.send(map[string]any{"t": "which"})
	within(t, func() bool { return len(r.b.telling) == 1 }, "the look before the last")
	began := time.Now()
	r.h.send(map[string]any{"t": "end"})
	select {
	case <-r.served:
	case <-time.After(5 * time.Second):
		t.Fatal("the driver goes on after the host's end")
	}
	if took := time.Since(began); took > lastLook+500*time.Millisecond {
		t.Fatalf("the driver ended %v after it was told to", took)
	}
}

// restoring is a restore of three tabs of thr_01's, front in front.
func restoring(front int) map[string]any {
	return map[string]any{"front": front, "tabs": []map[string]any{
		{"url": "https://example.com/", "by": "aqua"},
		{"url": "https://example.org/a", "by": "page"},
		{"url": "https://example.net/mine", "by": "person"},
	}}
}

// A window is made again of its tabs: in one window, in their order, the one
// that was in front in front, each whose it was; it answers before they have
// loaded, and Aqua's next action waits until its own has. The person who is
// shown it then sees the tab that was in front, and Aqua's once Aqua acted
// there.
func TestAWindowIsMadeAgainOfItsTabs(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.screen.servers = nil
	if got := r.h.ask(1, "thr_01", "restore", restoring(2)); got["ok"] == nil {
		t.Fatalf("the restore answered %v", got)
	}
	// What the host is told of it first is the whole of it: were it to go
	// half made, its thread would keep what it had.
	whole := []string{"aqua https://example.com/", "page https://example.org/a", "person https://example.net/mine *"}
	first := told(r.h.take(func(m map[string]any) bool { return m["t"] == "tabs" && m["win"] == "thr_01" }, "the tabs of thr_01"))
	if !slices.Equal(first, whole) {
		t.Fatalf("the host was first told %v", first)
	}
	r.f.mu.Lock()
	windows := map[int]bool{}
	for _, target := range r.f.pages {
		windows[r.f.windowOf(target)] = true
	}
	r.f.mu.Unlock()
	if len(windows) != 1 {
		t.Fatalf("the tabs stand in %d windows", len(windows))
	}
	raised := func(id int, want string) {
		t.Helper()
		r.h.asksFor(id, "thr_01")
		r.h.response(id)
		if got := r.screen.done(); !strings.HasSuffix(got, "Front "+want) {
			t.Fatalf("the person was shown %q, not %s", got, want)
		}
	}
	raised(2, "O2")
	if got := r.h.ask(3, "thr_01", "read", nil); got["ok"] == nil {
		t.Fatalf("a read of the window made again answered %v", got)
	}
	raised(4, "T1")
	raised(5, "T1")
	r.shown("thr_01")

	// Aqua's close takes what was opened from its tab and leaves the person's.
	r.h.ask(6, "thr_01", "close", nil)
	r.h.tabsOf("thr_01", "person https://example.net/mine *")
}

// A window one of whose tabs does not open again is closed with those that
// did, said by a sentence, and never told of; it can be asked for again.
func TestAWindowThatDoesNotOpenAgainWholeIsClosed(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.f.mu.Lock()
	r.f.opens = func(address string) bool { return address == "https://example.net/mine" }
	r.f.mu.Unlock()
	r.h.send(map[string]any{"t": "req", "id": 1, "win": "thr_01", "op": "restore", "args": restoring(2)})
	time.Sleep(closeWait) // sleep-ok: the tab that never opens is waited for as long
	got := fmt.Sprint(r.h.response(1))
	if !strings.Contains(got, "it can be tried again") {
		t.Fatalf("the restore answered %s", got)
	}
	for _, m := range r.h.held {
		if m["t"] == "windows" || m["t"] == "tabs" {
			t.Fatalf("the host was told %v of a window that did not open again", m)
		}
	}
	r.f.mu.Lock()
	left := slices.Clone(r.f.pages)
	r.f.opens = nil
	r.f.mu.Unlock()
	if len(left) != 0 {
		t.Fatalf("after the restore failed stand %v", left)
	}
	if got := r.h.ask(2, "thr_01", "restore", restoring(2)); got["ok"] == nil {
		t.Fatalf("the restore tried again answered %v", got)
	}
	r.h.tabsOf("thr_01", "aqua https://example.com/", "page https://example.org/a", "person https://example.net/mine *")
}

// Aqua's page that does not come is kept at its address with the others.
func TestAPageThatIsLongInComingAgainIsKept(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	r.f.fail("https://example.com/", navFail{hangs: true})
	if got := r.h.ask(1, "thr_01", "restore", restoring(2)); got["ok"] == nil {
		t.Fatalf("the restore answered %v", got)
	}
	r.h.tabsOf("thr_01", "aqua https://example.com/", "page https://example.org/a", "person https://example.net/mine *")
}

// Until Aqua has seen a window that opened again, by a read or a picture, or
// opened a page there itself, it presses nothing in it but the key that
// answers a box, and each answer says that the window opened again.
func TestAquaPressesNothingItHasNotSeenAgain(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	id := 0
	does := func(op string, args map[string]any) (string, bool) {
		t.Helper()
		id++
		got := fmt.Sprint(r.h.ask(id, "thr_01", op, args))
		return got, strings.Contains(got, "had closed and has opened again")
	}
	refused := func(op string, args map[string]any) {
		t.Helper()
		if got, noted := does(op, args); !strings.Contains(got, "Read the page before you press anything") || !noted {
			t.Fatalf("the %s was answered %s", op, got)
		}
	}
	answered := func(op string, args map[string]any, notes bool) {
		t.Helper()
		if got, noted := does(op, args); !strings.HasPrefix(got, "map[ok:") || noted != notes {
			t.Fatalf("the %s was answered %s", op, got)
		}
	}
	enter, one := map[string]any{"key": "Enter"}, map[string]any{"ref": "1", "text": "hi"}
	again := func() {
		t.Helper()
		does("putaway", nil)
		if got, _ := does("restore", restoring(0)); !strings.HasPrefix(got, "map[ok:") {
			t.Fatalf("the restore was answered %s", got)
		}
	}
	again()
	refused("click", one)
	refused("type", one)
	refused("key", enter)
	r.f.box("S1", "confirm", "Leave?")
	within(t, func() bool { return boxStands(r.b, "thr_01") }, "the box")
	if got, noted := does("read", nil); !strings.Contains(got, "dialog") || !noted {
		t.Fatalf("a read of a page that shows a box was answered %s", got)
	}
	answered("key", enter, true)
	<-r.f.boxed
	refused("key", enter)
	answered("read", nil, true)
	answered("key", enter, false)
	again()
	refused("key", enter)
	answered("open", map[string]any{"url": "https://example.com/"}, true)
	answered("key", enter, false)
}

func boxStands(b *browser, win string) bool {
	b.mu.Lock()
	w := b.windows[win]
	b.mu.Unlock()
	_, x := w.standing()
	return x != nil
}

// Tabs that hold none of Aqua's are made again without one, and a restore of
// a window that stands changes nothing; one of tabs that read as none is
// refused and makes nothing.
func TestARestoreOfTabsWithNoneOfAquas(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	persons := map[string]any{"front": 0, "tabs": []map[string]any{{"url": "https://example.net/mine", "by": "person"}}}
	if got := r.h.ask(1, "thr_01", "restore", persons); got["ok"] == nil {
		t.Fatalf("the restore answered %v", got)
	}
	r.h.tabsOf("thr_01", "person https://example.net/mine *")
	if got := fmt.Sprint(r.h.ask(2, "thr_01", "read", nil)); !strings.Contains(got, "no_window") {
		t.Fatalf("a read where Aqua has no tab answered %s", got)
	}
	if got := r.h.ask(3, "thr_01", "restore", restoring(0)); got["ok"] == nil {
		t.Fatalf("the restore of a standing window answered %v", got)
	}
	r.h.quiet(func(m map[string]any) bool { return m["t"] == "tabs" && len(m["tabs"].([]any)) > 1 }, "a standing window was made again")
	for id, bad := range []map[string]any{
		{"front": 0, "tabs": []any{}},
		{"front": 1, "tabs": []map[string]any{{"url": "https://example.net/", "by": "person"}}},
		{"front": 0, "tabs": []map[string]any{{"url": "file:///etc/passwd", "by": "person"}}},
		{"front": 0, "tabs": []map[string]any{{"url": reservedOrigin + testRoot, "by": "page"}}},
		{"front": 0, "tabs": []map[string]any{{"url": "https://example.net/", "by": "aqua"}, {"url": "https://example.net/", "by": "aqua"}}},
	} {
		if got := fmt.Sprint(r.h.ask(10+id, "thr_02", "restore", bad)); !strings.Contains(got, "bad_request") {
			t.Fatalf("a restore of %v answered %s", bad, got)
		}
	}
}

// A window of Aqua's made again with its put shows that put, at the page of
// it that was open; with none it says that the page is not loaded.
func TestARestoreWithAPutShowsIt(t *testing.T) {
	r := newPageRig(t)
	defer r.close()
	site := append([]siteFile{{"two.html", "text/html", "<title>Two</title>"}}, testSite...)
	at := func(page string) []map[string]any {
		return []map[string]any{{"url": reservedOrigin + testRoot + page, "by": "aqua"}}
	}
	var body string
	files := []map[string]any{}
	for _, f := range site {
		files = append(files, map[string]any{"path": f.path, "type": f.typ, "size": len(f.body)})
		body += f.body
	}
	for id, c := range []struct{ page, want string }{{"/two.html?n=1", site[0].body}, {"/gone.html", testSite[0].body}} {
		win := fmt.Sprintf("thr_%d", id)
		r.h.send(map[string]any{"t": "req", "id": id + 1, "win": win, "op": "restore", "of": 1,
			"args": map[string]any{"tabs": at(c.page), "front": 0, "root": testRoot, "entry": "index.html", "files": files}})
		r.h.send(map[string]any{"t": "part", "id": id + 1, "seq": 0, "part": base64.StdEncoding.EncodeToString([]byte(body))})
		if got := r.h.response(id + 1); got["ok"] == nil {
			t.Fatalf("the restore answered %v", got)
		}
		if a := r.f.navigated(); a.status != 200 || string(a.body) != c.want {
			t.Fatalf("the window made again at %s was answered %d %q", c.page, a.status, a.body)
		}
	}
	if got := r.h.ask(9, "thr_9", "restore", map[string]any{"tabs": at(""), "front": 0}); got["ok"] == nil {
		t.Fatalf("the restore answered %v", got)
	}
	if a := r.f.navigated(); a.status != 200 || !strings.Contains(string(a.body), "shows again when Aqua shows it again") {
		t.Fatalf("the window made again with no put was answered %d %q", a.status, a.body)
	}
}
