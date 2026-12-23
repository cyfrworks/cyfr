// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"sort"
	"time"
)

// A window or tab the driver did not make, whether a page opened it or the
// person did, is held at its start, told its person's language, answered
// nothing for the reserved origin, and let run; at most maxOthers stand,
// and one more is closed as it opens. One opened from a thread's window
// belongs to that window and closes with it; any other is the person's.
const maxOthers = 12

// other is such a window or tab: the thread's window it belongs to, nil
// for the person's, and its turn among them as they opened.
type other struct {
	of   *window
	turn int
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
	if info.Type == "page" && info.OpenerID != "" {
		// Its opener is looked up here, in the order Chrome reports windows'
		// starts and ends.
		w, stands := b.openedFrom(info.OpenerID)
		if !stands || !b.takeOther(info.TargetID, w) {
			go b.closeTarget(info.TargetID)
			return
		}
		go b.setUpOther(w, session, info.TargetID, b.place(w))
		return
	}
	place := b.place(nil)
	go func() {
		if info.Type == "page" {
			// Chrome names the window it made once it has made it.
			b.making.Lock()
			b.mu.Lock()
			own := b.own[info.TargetID]
			b.mu.Unlock()
			b.making.Unlock()
			if !own {
				if !b.takeOther(info.TargetID, nil) {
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

// openedFrom answers the window what opener opens belongs to, nil for the
// person's, and whether opener still stands.
func (b *browser) openedFrom(opener string) (*window, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if o, ok := b.others[opener]; ok {
		return o.of, true
	}
	for _, w := range b.windows {
		if made(w) && w.target == opener {
			return w, true
		}
	}
	return nil, false
}

// takeOther counts target among the windows the driver did not make, as
// w's; false when as many stand as may.
func (b *browser) takeOther(target string, w *window) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.others) >= maxOthers {
		return false
	}
	b.opened++
	b.others[target] = other{of: w, turn: b.opened}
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
	b.attachChild(of, session, "page", target)
	place(target)
}

// place says, as a window of w's opens, or one of the person's for nil,
// where it belongs, and answers what brings it there. The window manager
// gives a new window the front and the keyboard, as any does, but while a
// press of Aqua's runs, or a window of its own is being made, every window
// opens behind. One that opens from the window Aqua is pressing in is
// Aqua's: it is raised if the person was last shown that window, and never
// takes the keyboard. Any other is the person's and takes both.
func (b *browser) place(w *window) func(target string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	how, done := front, func() {}
	switch {
	case b.presses == 0:
		return func(string) {}
	case w != nil && w.presses > 0:
		how, done = behind, b.screen.opening()
		if b.shown == w {
			how = raised
		}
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
	in := func(target string) int64 {
		window, _, err := page{b, target}.stands(ctx)
		if err != nil {
			return 0
		}
		return window
	}
	own := in(target)
	if own == 0 {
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
		if each != target && in(each) == own {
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
// and brings window name to the front, with the windows opened from it
// over it as they opened, and connects to the screen. It waits for no
// action of the window's, so a person sees a page that is still loading, and
// a moment only for the window manager, which moves no window while a menu or
// a list stands open: the person sees that one and closes it, and the window
// comes to the front then, unless ctx has ended.
func (b *browser) watch(ctx context.Context, name string, view size) (net.Conn, error) {
	within, cancel := context.WithTimeout(ctx, opWait)
	defer cancel()
	w, _, err := b.window(within, name, false)
	if err != nil {
		return nil, err
	}
	b.mu.Lock()
	b.shown = w
	var over []string
	for target, o := range b.others {
		if o.of == w {
			over = append(over, target)
		}
	}
	sort.Slice(over, func(i, j int) bool { return b.others[over[i]].turn < b.others[over[j]].turn })
	b.mu.Unlock()
	brought := []<-chan error{b.screen.resize(ctx, screenFor(view)), b.bring(ctx, w.target, front)}
	for _, target := range over {
		if b.alone(within, target) {
			brought = append(brought, b.bring(ctx, target, front))
		}
	}
	moment := time.After(bringWait)
	for i, done := range brought {
		select {
		case err := <-done:
			if i < 2 && err != nil {
				return nil, err
			}
			continue
		case <-moment:
		case <-within.Done():
			return nil, context.Cause(within)
		}
		break
	}
	return b.screen.dial()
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
