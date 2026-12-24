// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/url"
	"slices"
	"sort"
	"strings"
	"time"
)

// A thread's tabs are what stands in its name: Aqua's own, which is the
// thread's window (browser.go), what that opened, and what the person opened
// while that thread was the one shown (windows.go). Aqua's own is the one the
// driver made for it, until Aqua takes the one in front (readFront). The host
// is told their addresses, in the order they stand, and which is in front,
// each time an address or their number changes, and keeps what it was last
// told: it is what a thread's window is made of again (restore) once it is
// gone. A window closed on purpose is told as holding none, before `windows`
// says it is gone. One put away, one whose page crashed and one that ends with
// Chrome are not: what was told of them last stands.
//
// Only an address of the web is told: a blank tab holds nothing to open
// again. One longer than maxAddress is told without its query and fragment,
// or as its site alone. A window a page opened apart, with no strip of tabs
// of its own, is no tab.
const (
	maxAddress = 4096
	// lookPause is the least time between two looks at the tabs, so a page
	// that changes its address all the time costs no more than that.
	lookPause = 250 * time.Millisecond
	// lastLook bounds the look before Chrome closes, its wait for one that
	// runs included.
	lastLook = time.Second
)

// Whose a tab is: Aqua's own, one that was opened from it, which closes with
// it, or the person's.
const (
	byAqua   = "aqua"
	byPage   = "page"
	byPerson = "person"
)

type openTab struct {
	URL string `json:"url"`
	By  string `json:"by"`
}

// tabsMessage tells the host the tabs of the window of thread Win; Front is
// the place of the one in front among them.
type tabsMessage struct {
	T     string    `json:"t"`
	Win   string    `json:"win"`
	Tabs  []openTab `json:"tabs"`
	Front int       `json:"front"`
}

func (m tabsMessage) same(as tabsMessage) bool {
	return m.Front == as.Front && slices.Equal(m.Tabs, as.Tabs)
}

// spot is where a page stands: the window of Chrome's and its place in the
// strip, and whether it is the one in front there.
type spot struct {
	window int64
	at     int
	front  bool
	url    string
}

// spots answers where every page stands. Chrome says a tab's place of the
// tab, and not which page it holds, so the two are told apart by their
// window and address: of two tabs of one address in one window either may be
// taken for the other.
func (b *browser) spots(ctx context.Context) (map[string]spot, error) {
	var targets struct {
		TargetInfos []struct {
			TargetID string `json:"targetId"`
			Type     string `json:"type"`
			URL      string `json:"url"`
			Embedder struct {
				Active bool `json:"tabActive"`
				Index  int  `json:"tabStripIndex"`
			} `json:"embedderData"`
		} `json:"targetInfos"`
	}
	if err := b.c.call(ctx, "", "Target.getTargets", map[string]any{"filter": []map[string]string{{"type": "tab"}, {"type": "page"}}},
		&targets); err != nil {
		return nil, err
	}
	pages, strip := map[string]spot{}, []spot{}
	for _, t := range targets.TargetInfos {
		window, err := b.windowOf(ctx, t.TargetID)
		var refused *cdpError
		if errors.As(err, &refused) {
			// It closed since.
			continue
		}
		if err != nil {
			return nil, err
		}
		if t.Type == "page" {
			pages[t.TargetID] = spot{window: window, url: t.URL}
		} else {
			strip = append(strip, spot{window: window, at: t.Embedder.Index, front: t.Embedder.Active, url: t.URL})
		}
	}
	// A page is given the first tab of its address, and one whose address
	// moved on between the two answers a tab nothing else took.
	for _, same := range []bool{true, false} {
		for target, p := range pages {
			if p.at > 0 {
				continue
			}
			for i, s := range strip {
				if s.window == p.window && (s.url == p.url || !same) {
					p.at, p.front = s.at+1, s.front
					pages[target] = p
					strip = slices.Delete(strip, i, i+1)
					break
				}
			}
		}
	}
	return pages, nil
}

func (b *browser) windowOf(ctx context.Context, target string) (int64, error) {
	window, _, err := page{b, target}.stands(ctx)
	return window, err
}

// placed is one tab of a thread's, where it stands.
type placed struct {
	spot
	target, by string
}

// strips answers each thread's tabs, in order, Aqua's window's first.
func (b *browser) strips(ctx context.Context) (map[string][]placed, error) {
	spots, err := b.spots(ctx)
	if err != nil {
		return nil, err
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	strips, main := map[string][]placed{}, map[string]int64{}
	add := func(name, target, by string) {
		if s, ok := spots[target]; ok {
			// Until its page has come a tab is at the address it was opened at.
			if w := b.windows[name]; s.url == "about:blank" && by == byAqua && w.again != "" {
				s.url = w.again
			} else if s.url == "" {
				s.url = b.others[target].url
			}
			strips[name] = append(strips[name], placed{spot: s, target: target, by: by})
		}
	}
	for name, w := range b.windows {
		if made(w) {
			main[name] = spots[w.target].window
			add(name, w.target, byAqua)
		}
	}
	for target, o := range b.others {
		switch {
		case o.of == nil:
			add(o.name, target, byPerson)
		case spots[target].window == main[o.name]:
			add(o.name, target, byPage)
		}
	}
	for name, strip := range strips {
		sort.Slice(strip, func(i, j int) bool {
			one, two := strip[i], strip[j]
			if one.window != two.window {
				return one.window == main[name] || two.window != main[name] && one.window < two.window
			}
			return one.at < two.at
		})
	}
	return strips, nil
}

// front answers the tab in front of thread name's window, "" when nothing
// says which is.
func (b *browser) front(ctx context.Context, name string) (string, error) {
	strips, err := b.strips(ctx)
	if err != nil {
		return "", err
	}
	strip := strips[name]
	for _, p := range strip {
		if p.front && p.window == strip[0].window {
			return p.target, nil
		}
	}
	return "", nil
}

// anotherInFront is what a read of Aqua's own tab says while another of the
// thread's is in front. Whose it is and its address reach Aqua only as it
// reads that one.
const anotherInFront = "Another tab of this thread's window is in front. To go on in that one, read with front: true."

// readOwn reads Aqua's own tab, w's.
func (b *browser) readOwn(ctx context.Context, w *window) (map[string]any, error) {
	out, err := b.read(ctx, w)
	if err != nil {
		return nil, err
	}
	if front, err := b.front(ctx, w.name); err == nil && front != "" && front != w.target {
		out["note"] = anotherInFront
	}
	return out, nil
}

// readFront reads the tab in front of thread name's window and makes it
// Aqua's own from then on: what Aqua does after goes there, and the tab that
// was its own stands on as one opened from it. One that could not be read
// stays whose it was, unless it shows a box, which Aqua then answers.
func (b *browser) readFront(ctx context.Context, name string) (any, error) {
	front, err := b.front(ctx, name)
	if err != nil {
		return nil, err
	}
	b.mu.Lock()
	o, others := b.others[front]
	stands := b.windows[name] != nil
	b.mu.Unlock()
	if !others {
		return b.in(ctx, name, toSee, b.read)
	}
	var own *window
	if stands {
		if own, _, err = b.window(ctx, name, nil); err != nil {
			return nil, err
		}
		// Nothing Aqua does runs in its own tab meanwhile, and no box stands
		// there or in what it opened.
		own.op.Lock()
		defer own.op.Unlock()
		if _, x := own.standing(); x != nil {
			return nil, x.refusal()
		}
	}
	w := o.was
	if w == nil {
		w = newWindow(name)
		close(w.ready)
		if err := b.serveAs(ctx, w, front, o.session); err != nil {
			return nil, err
		}
		b.mu.Lock()
		b.taken[o.session] = w
		b.mu.Unlock()
	}
	return b.said(w, toSee, func() (map[string]any, error) {
		out, err := b.act(ctx, w, b.read)
		if (err == nil || boxFailure(err) != nil) && b.makeOwn(w, own) {
			return out, err
		}
		if o.was == nil {
			b.untake(o.session)
		}
		if err == nil || boxFailure(err) != nil {
			err = errNoWindow
		}
		return nil, err
	})
}

// makeOwn makes w, a tab of others, the window of its thread in place of own,
// nil for none, which is then one w opened, as what own opened is: false when
// either closed meanwhile.
func (b *browser) makeOwn(w, own *window) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if _, stands := b.others[w.target]; !stands || b.windows[w.name] != own {
		return false
	}
	delete(b.others, w.target)
	b.own[w.target] = true
	b.windows[w.name] = w
	delete(b.away, w.name)
	w.acted = true
	if own != nil {
		for target, o := range b.others {
			if o.of == own {
				o.of = w
				b.others[target] = o
			}
		}
		b.opened++
		b.others[own.target] = other{of: w, name: w.name, turn: b.opened, session: own.session, was: own}
	}
	b.move()
	return true
}

// servedAs is the window session is of and its kind there: w and kind, unless
// Aqua took its tab.
func (b *browser) servedAs(session string, w *window, kind string) (*window, string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if to := b.taken[session]; to != nil {
		return to, sessionPage
	}
	return w, kind
}

func (b *browser) untake(session string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	delete(b.taken, session)
}

// kept is what the host is told of a thread's tabs.
func kept(name string, strip []placed) tabsMessage {
	m := tabsMessage{T: "tabs", Win: name, Tabs: []openTab{}}
	for _, p := range strip {
		address := shortened(p.url)
		if !kindled(address, p.by) {
			continue
		}
		if p.front && p.window == strip[0].window {
			m.Front = len(m.Tabs)
		}
		m.Tabs = append(m.Tabs, openTab{URL: address, By: p.by})
	}
	return m
}

// shortened is address, or as much of it as maxAddress holds: the page
// without its query and fragment, else its site.
func shortened(address string) string {
	if len(address) <= maxAddress {
		return address
	}
	address, _, _ = strings.Cut(address, "#")
	address, _, _ = strings.Cut(address, "?")
	if u, err := url.Parse(address); err == nil && len(address) > maxAddress {
		return u.Scheme + "://" + u.Host + "/"
	}
	return address
}

// kindled says whether address can be opened again: one of the web, and of
// the reserved origin Aqua's own alone, since no other tab is answered there.
func kindled(address, by string) bool {
	u, err := url.Parse(address)
	return err == nil && len(address) <= maxAddress && u.Host != "" &&
		(u.Scheme == "http" || u.Scheme == "https") && (by == byAqua || u.Hostname() != reservedHost)
}

// changed has the tabs looked at again.
func (b *browser) changed() {
	select {
	case b.look <- struct{}{}:
	default:
	}
}

// looks tells the host's side of the tabs each time they changed, until ctx
// ends.
func (b *browser) looks(ctx context.Context) {
	for {
		select {
		case <-b.look:
		case <-ctx.Done():
			return
		}
		within, cancel := context.WithTimeout(ctx, opWait)
		_ = b.tell(within, "")
		cancel()
		select {
		case <-time.After(lookPause):
		case <-ctx.Done():
			return
		}
	}
}

// tell hands the serve loop every window's tabs as they stand now, or those
// of the one named only, and fails when they were not taken before ctx ended.
// A window being made again as the look began, or as it ends, is passed over
// until it is whole.
func (b *browser) tell(ctx context.Context, only string) error {
	select {
	case b.telling <- struct{}{}:
		defer func() { <-b.telling }()
	case <-ctx.Done():
		return ctx.Err()
	}
	b.mu.Lock()
	partly := maps.Clone(b.restoring)
	b.mu.Unlock()
	strips, err := b.strips(ctx)
	if err != nil {
		return err
	}
	var now []tabsMessage
	b.mu.Lock()
	for name, strip := range strips {
		if (only == "" || only == name) && !b.away[name] && !partly[name] && !b.restoring[name] {
			now = append(now, kept(name, strip))
		}
	}
	b.mu.Unlock()
	select {
	case b.tabs <- now:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// putAway closes the window of thread name with every tab of the thread's,
// the person's among them, once the host was told them: whether it had any.
func (b *browser) putAway(ctx context.Context, name string) (bool, error) {
	if !slices.Contains(b.stand().Names, name) {
		return false, nil
	}
	if err := b.tell(ctx, name); err != nil {
		return false, err
	}
	b.mu.Lock()
	b.away[name] = true
	b.mu.Unlock()
	b.closeWindow(ctx, name)
	b.closeOthers(func(o other) bool { return o.name == name })
	return true, nil
}

// again is what a window is made of again: a `restore`'s args beside its
// put's.
type again struct {
	Tabs  []openTab `json:"tabs"`
	Front int       `json:"front"`
}

var (
	errBadTabs  = badRequest("A window is opened again of its tabs, each an address of the web and whose it is, and the one in front.")
	errNotAgain = &failure{Code: "not_again", Message: "This thread's window did not open again with every tab it had, so it was closed. " +
		"The tabs are kept, and it can be tried again."}
)

// restore makes the window of thread name again: Aqua's tab first, then the
// others in their order, each opened from Aqua's, which is what keeps them in
// one window of Chrome's, and brings the one that was in front to the front
// of it. It answers then, so the person sees the pages load; Aqua's next
// action waits for its own tab's. That one shows p, at its address when p has
// the file it names, when p is given. A page that does not load shows what
// Chrome shows of it, but a tab that does not open closes the window, which
// stood for nobody before it was whole. A window that stands stays as it is.
func (b *browser) restore(ctx context.Context, r request) (any, error) {
	var to again
	if json.Unmarshal(r.Args, &to) != nil || len(to.Tabs) == 0 || to.Front < 0 || to.Front >= len(to.Tabs) {
		return nil, errBadTabs
	}
	aqua := slices.IndexFunc(to.Tabs, func(t openTab) bool { return t.By == byAqua })
	for i, t := range to.Tabs {
		if !kindled(t.URL, t.By) || i != aqua && t.By != byPage && t.By != byPerson {
			return nil, errBadTabs
		}
	}
	b.mu.Lock()
	stands, restoring := b.holds(r.Win), b.restoring[r.Win]
	if !stands {
		b.restoring[r.Win] = true
	}
	b.mu.Unlock()
	if restoring {
		return nil, errNotAgain
	}
	if stands {
		return struct{}{}, nil
	}
	w := newWindow(r.Win)
	if aqua >= 0 {
		w.again = to.Tabs[aqua].URL
	}
	// Nothing runs in it before its tabs stand and its page has come.
	w.op.Lock()
	err := b.reopen(ctx, w, to, aqua)
	if err != nil {
		b.closeOthers(func(o other) bool { return o.name == w.name })
		if made(w) {
			b.forget(w)
		}
		fmt.Fprintf(b.log, "cyfr-browser: a window did not open again: %v\n", err)
		err = errNotAgain
	} else if aqua < 0 {
		// Aqua's own had been closed: this one was made to open the others from.
		b.forget(w)
	}
	b.mu.Lock()
	delete(b.restoring, w.name)
	b.mu.Unlock()
	b.move()
	if err != nil || aqua < 0 {
		w.op.Unlock()
		return struct{}{}, err
	}
	go func() {
		defer w.op.Unlock()
		ctx, cancel := context.WithTimeout(context.Background(), opWait)
		defer cancel()
		_, _ = b.act(ctx, w, func(ctx context.Context, w *window) (map[string]any, error) {
			if r.put != nil {
				return b.show(ctx, w, r.put, w.again)
			}
			return nil, b.navigate(ctx, w, w.again)
		})
	}()
	return struct{}{}, nil
}

// reopen makes w with every tab of to, aqua the place of Aqua's own.
func (b *browser) reopen(ctx context.Context, w *window, to again, aqua int) error {
	if stands, _, err := b.window(ctx, w.name, w); err != nil {
		return err
	} else if stands != w {
		return errors.New("another was made in its place")
	}
	defer b.pressing(w)()
	front := w.target
	for i, t := range to.Tabs {
		if i == aqua {
			continue
		}
		target, err := b.openFrom(ctx, w, t)
		if err != nil {
			return err
		}
		if i == to.Front {
			front = target
		}
	}
	<-b.bring(ctx, front, behind)
	return nil
}

// openFrom opens t from w's tab, beside it, with nothing of w's page known to
// it, and answers its target once it stands.
func (b *browser) openFrom(ctx context.Context, w *window, t openTab) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, closeWait)
	defer cancel()
	opened := make(chan string, 1)
	b.mu.Lock()
	w.opens = &opens{by: t.By, url: t.URL, target: opened}
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		w.opens = nil
		b.mu.Unlock()
	}()
	var address bytes.Buffer
	_ = json.NewEncoder(&address).Encode(t.URL)
	if err := b.c.call(ctx, w.session, "Runtime.evaluate", map[string]any{
		"expression": "window.open(" + address.String() + ", '_blank', 'noopener')", "userGesture": true}, nil); err != nil {
		return "", err
	}
	select {
	case target := <-opened:
		return target, nil
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

// opens is a tab the driver opens from a window of its own: whose it is, its
// address and where its target is said.
type opens struct {
	by, url string
	target  chan<- string
}
