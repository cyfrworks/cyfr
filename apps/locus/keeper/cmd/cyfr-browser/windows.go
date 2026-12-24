// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sort"
	"strings"
)

// A window or tab the driver did not make, whether a page opened it or the
// person did, is held at its start, told its person's language, answered
// nothing for the reserved origin, and let run; at most maxOthers stand of
// one thread's, and one more is closed as it opens. One a page opened or
// asked for belongs where that page does, and with a thread's window it
// closes; any other is the person's, and the thread's they are shown, while
// that has a window.
const maxOthers = 12

// other is such a window or tab: the thread's window it belongs to, nil
// for the person's, the thread's name, its turn among them as they opened,
// the address the driver opened it at, "" for one it did not open, its
// session, and the window it was as long as it was Aqua's own tab, nil for one
// that never was (tabs.go).
type other struct {
	of      *window
	name    string
	turn    int
	url     string
	session string
	was     *window
}

// ask is an address a page asked for in a tab or window of its own.
type ask struct{ page, url string }

// watched watches session, of the page target or of a frame in it, for what
// serveSession answers, and notes each tab or window asked for there. Chrome
// names no opener of one a press with a key held asks for, but says the ask
// first, and this is done as it says it. What comes of an ask attaches before
// the session answers a command given after it, and the ask stands no longer:
// one that Chrome blocked takes no later window.
func (b *browser) watched(session, target string) *watch {
	return b.c.watch(session, func(method string, params json.RawMessage) bool {
		var to struct{ URL, Disposition string }
		if method != "Page.frameRequestedNavigation" || json.Unmarshal(params, &to) != nil || !strings.HasPrefix(to.Disposition, "new") {
			return intercepted(method, params)
		}
		a := &ask{target, to.URL}
		b.mu.Lock()
		b.asks[a] = true
		b.mu.Unlock()
		go func() {
			_ = b.c.call(context.Background(), session, "Runtime.evaluate", map[string]any{"expression": "0"}, nil)
			b.mu.Lock()
			delete(b.asks, a)
			b.mu.Unlock()
		}()
		return false
	})
}

// asker takes the ask target came of and answers the page that asked, "" for
// none. The address it opens at is forgotten, so that target's coming there is
// a change of it.
func (b *browser) asker(target string) string {
	b.mu.Lock()
	defer b.mu.Unlock()
	address := b.addresses[target]
	delete(b.addresses, target)
	for a := range b.asks {
		if a.url == address {
			delete(b.asks, a)
			return a.page
		}
	}
	return ""
}

// browserTargets are what the browser's own attachment holds at their
// start: a window or tab, which Chrome attaches to no session of its
// opener's, and a shared worker, which belongs to no page. It holds the
// driver's own windows among them, so each is let run (attachedToBrowser).
var browserTargets = map[string]any{"autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true,
	"filter": []map[string]any{{"type": "page"}, {"type": "shared_worker"}}}

// attachedToBrowser sets up a target the browser's attachment holds, within
// the attachment's bound; none stays held. The driver's own window is let
// run, since it is set up on its own session (browser.go). A shared worker
// is told the locale and let run, and closed when Chrome refuses either,
// which the driver's log says: its pages read the worker's error and go on.
func (b *browser) attachedToBrowser(params json.RawMessage) {
	var attached struct {
		SessionID  string `json:"sessionId"`
		TargetInfo struct {
			TargetID string `json:"targetId"`
			Type     string `json:"type"`
			OpenerID string `json:"openerId"`
		} `json:"targetInfo"`
	}
	if json.Unmarshal(params, &attached) != nil || attached.SessionID == "" {
		return
	}
	session, info := attached.SessionID, attached.TargetInfo
	if info.Type == "page" && info.OpenerID == "" {
		info.OpenerID = b.asker(info.TargetID)
	}
	if info.Type == "page" && info.OpenerID != "" {
		// Its opener is looked up here, in the order Chrome reports windows'
		// starts and ends.
		o, opens, stands := b.openedFrom(info.OpenerID)
		place := b.place(o)
		o.session = session
		if !stands || !b.takeOther(info.TargetID, o) {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), b.attachWait)
				defer cancel()
				closed := b.c.send(ctx, "", "Target.closeTarget", map[string]any{"targetId": info.TargetID})
				// Held as it closes, it would hold its opener's page too.
				b.c.send(ctx, session, "Runtime.runIfWaitingForDebugger", nil)
				_ = closed(ctx, nil)
				place(info.TargetID)
			}()
			return
		}
		if opens != nil {
			opens.target <- info.TargetID
		}
		go b.setUpOther(o.of, session, info.TargetID, place)
		return
	}
	b.mu.Lock()
	persons := other{name: b.shown, session: session}
	b.mu.Unlock()
	place := b.place(persons)
	go func() {
		if info.Type == "page" {
			// Chrome names the window it made once it has made it.
			b.making.Lock()
			b.mu.Lock()
			own := b.own[info.TargetID]
			b.mu.Unlock()
			b.making.Unlock()
			if !own {
				if !b.takeOther(info.TargetID, persons) {
					b.closeTarget(info.TargetID)
					return
				}
				b.setUpOther(nil, session, info.TargetID, place)
				return
			}
		}
		ctx, cancel := context.WithTimeout(context.Background(), b.attachWait)
		defer cancel()
		if info.Type != "page" {
			if err := b.person.placeIn(ctx, b.c, session); err != nil {
				fmt.Fprintf(b.log, "cyfr-browser: a %s was not told its person's locale, so it was closed: %v\n", info.Type, err)
				b.closeTarget(info.TargetID)
				return
			}
		}
		if err := b.c.call(ctx, session, "Runtime.runIfWaitingForDebugger", nil, nil); err != nil {
			fmt.Fprintf(b.log, "cyfr-browser: a %s was not let run, so it was closed: %v\n", info.Type, err)
			b.closeTarget(info.TargetID)
		}
	}()
}

// openedFrom answers whose what opener opens is, whether opener still
// stands, and, for a tab the driver opens from its own window (tabs.go),
// that.
func (b *browser) openedFrom(opener string) (other, *opens, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if o, ok := b.others[opener]; ok {
		return other{of: o.of, name: o.name}, nil, true
	}
	for name, w := range b.windows {
		if made(w) && w.target == opener {
			opens := w.opens
			w.opens = nil
			o := other{of: w, name: name}
			if opens != nil {
				if o.url = opens.url; opens.by == byPerson {
					o.of = nil
				}
			}
			return o, opens, true
		}
	}
	return other{}, nil, false
}

// takeOther counts target among the windows the driver did not make, as o
// says; false for a thread that has no window, and when as many of its stand
// as may.
func (b *browser) takeOther(target string, o other) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	stand := 0
	for _, each := range b.others {
		if each.name == o.name {
			stand++
		}
	}
	if !b.holds(o.name) || stand >= maxOthers {
		return false
	}
	b.opened++
	o.turn = b.opened
	b.others[target] = o
	delete(b.away, o.name)
	b.move()
	return true
}

// setUpOther sets up a window or tab of w's, or of the person's for nil,
// as another target of its window's, and brings it to where it belongs.
func (b *browser) setUpOther(w *window, session, target string, place func(string)) {
	of := w
	if of == nil {
		of = &window{}
	}
	b.attachChild(of, session, "page", target, "")
	place(target)
}

// place says, as the window o opens, where it belongs, and answers what
// brings it there. The window manager gives a new window the front and the
// keyboard, as any does, but while a press of Aqua's runs, or a window of its
// own is being made, every window opens behind. One of a thread the person is
// not shown stays there. One that opens from the window Aqua is pressing in is
// Aqua's: it is raised, and never takes the keyboard. Any other is the
// person's and takes both.
func (b *browser) place(o other) func(target string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	how, done := front, func() {}
	switch {
	case o.name != b.shown:
		how, done = behind, b.screen.opening()
	case b.presses == 0:
		return func(string) {}
	case o.of != nil && o.of.presses > 0:
		how, done = raised, b.screen.opening()
	}
	return func(target string) {
		defer done()
		ctx, cancel := context.WithTimeout(context.Background(), b.attachWait)
		defer cancel()
		// A tab is where Chrome put it.
		if b.alone(ctx, target) {
			<-b.bring(ctx, target, how)
		}
	}
}

// pressing notes that Aqua presses in w, or for nil that a window of its own
// is being made, until what it answers is called.
func (b *browser) pressing(w *window) func() {
	done := b.screen.opening()
	count := func(by int) {
		b.mu.Lock()
		b.presses += by
		if w != nil {
			w.presses += by
		}
		b.mu.Unlock()
	}
	count(1)
	return func() {
		count(-1)
		done()
	}
}

// alone says whether target is in a window of Chrome's that holds no other
// tab.
func (b *browser) alone(ctx context.Context, target string) bool {
	own, err := b.windowOf(ctx, target)
	if err != nil {
		return false
	}
	b.mu.Lock()
	var rest []string
	for each := range b.own {
		rest = append(rest, each)
	}
	for each := range b.others {
		rest = append(rest, each)
	}
	b.mu.Unlock()
	for _, each := range rest {
		if in, err := b.windowOf(ctx, each); each != target && err == nil && in == own {
			return false
		}
	}
	return true
}

// bring brings the window or tab target to where it belongs on the screen.
func (b *browser) bring(ctx context.Context, target string, how placing) <-chan error {
	return b.screen.bring(ctx, how, page{b, target})
}

// page is a window or tab as the screen brings it.
type page struct {
	b      *browser
	target string
}

func (p page) activate(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, opWait)
	defer cancel()
	return p.b.c.call(ctx, "", "Target.activateTarget", map[string]any{"targetId": p.target}, nil)
}

func (p page) stands(ctx context.Context) (int64, int, error) {
	ctx, cancel := context.WithTimeout(ctx, opWait)
	defer cancel()
	var held struct {
		WindowID int64 `json:"windowId"`
		Bounds   struct {
			Left int `json:"left"`
		} `json:"bounds"`
	}
	err := p.b.c.call(ctx, "", "Browser.getWindowForTarget", map[string]any{"targetId": p.target}, &held)
	return held.WindowID, held.Bounds.Left, err
}

// watch gives the screen the size a view of that size asks for (screenFor)
// and brings window name to the front, over the others the person opened in
// that thread, which come up with it, and under those opened from it, as they
// opened, and connects to the screen. The tab in front there is Aqua's when
// Aqua acted in it since the person last saw it, and else the one that was. It
// waits for no action of the window's, so a person sees a page that is still
// loading, and connects only once all of them are where they belong: until
// then another thread's may be what the screen shows.
func (b *browser) watch(ctx context.Context, name string, view size) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, opWait)
	defer cancel()
	if err := b.showOnly(ctx, name, view); errors.Is(err, context.DeadlineExceeded) {
		return nil, errNotShown
	} else if err != nil {
		return nil, err
	}
	return b.screen.dial()
}

var errNotShown = &failure{Code: "not_shown", Message: "This thread's window did not come to the front of the screen in time. It can be shown again."}

func (b *browser) showOnly(ctx context.Context, name string, view size) error {
	b.mu.Lock()
	making := b.windows[name] != nil
	b.mu.Unlock()
	var w *window
	if making {
		var err error
		if w, _, err = b.window(ctx, name, nil); err != nil {
			return err
		}
	}
	facing, under, err := b.facing(ctx, name, w)
	if err != nil {
		return err
	}
	b.mu.Lock()
	b.shown = name
	if w != nil {
		w.acted = false
	}
	var over []string
	for target, o := range b.others {
		if w != nil && o.of == w && target != facing {
			over = append(over, target)
		}
	}
	sort.Slice(over, func(i, j int) bool { return b.others[over[i]].turn < b.others[over[j]].turn })
	b.mu.Unlock()
	brought := []<-chan error{b.screen.resize(ctx, screenFor(view)), nil}
	for _, target := range under {
		brought = append(brought, b.bring(ctx, target, front))
	}
	brought[1] = b.bring(ctx, facing, front)
	for _, target := range over {
		if b.alone(ctx, target) {
			brought = append(brought, b.bring(ctx, target, front))
		}
	}
	for i, done := range brought {
		select {
		case err := <-done:
			// The rest may have closed meanwhile.
			if i < 2 && err != nil {
				return err
			}
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return ctx.Err()
}

// facing answers the tab of thread name's that is brought to the person: w's
// own, w being Aqua's window for the thread, if Aqua acted there since, or
// nothing says which is in front; else the one in front. under is the tab in
// front of each other window the person opened in that thread.
func (b *browser) facing(ctx context.Context, name string, w *window) (facing string, under []string, err error) {
	if w != nil {
		facing = w.target
	}
	b.mu.Lock()
	acted := w != nil && w.acted
	b.mu.Unlock()
	strips, err := b.strips(ctx)
	if err != nil && w == nil {
		return "", nil, err
	}
	strip := strips[name]
	for _, p := range strip {
		switch {
		case !p.front:
		case p.window != strip[0].window:
			under = append(under, p.target)
		case !acted:
			facing = p.target
		}
	}
	if facing == "" {
		return "", nil, errNoWindow
	}
	return facing, under, nil
}

// closeTarget closes target, by a bound of its own, so a close that follows
// a lapsed one is still sent, and forgets it.
func (b *browser) closeTarget(target string) {
	b.mu.Lock()
	delete(b.others, target)
	b.mu.Unlock()
	b.move()
	ctx, cancel := context.WithTimeout(context.Background(), closeWait)
	defer cancel()
	_ = b.c.call(ctx, "", "Target.closeTarget", map[string]any{"targetId": target}, nil)
}

// closeOpened closes every window opened from window w, and from those.
func (b *browser) closeOpened(w *window) {
	b.closeOthers(func(o other) bool { return o.of == w })
}

// closeOthers closes the windows and tabs the driver did not make that want
// names, and forgets them.
func (b *browser) closeOthers(want func(other) bool) {
	b.mu.Lock()
	var targets []string
	for target, o := range b.others {
		if want(o) {
			targets = append(targets, target)
		}
	}
	b.mu.Unlock()
	for _, target := range targets {
		b.closeTarget(target)
	}
}
