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
	"image/png"
	"io"
	"net/url"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	// opWait bounds one request, its window's making and an open's wait
	// for the load event included.
	opWait = 30 * time.Second
	// settleWait is how long a click, or a box's answer, waits for the
	// loading it may have started, and stopWait how long for that loading
	// to stop, before it answers; opWait leaves room for that answer.
	settleWait = 500 * time.Millisecond
	stopWait   = 20 * time.Second
	// maxResponse bounds a response's text.
	maxResponse = 16 << 20
)

// request is one `req` of the host's; a `page`'s put is assembled from
// the parts that follow it (page.go).
type request struct {
	ID   int64
	Win  string
	Op   string
	Args json.RawMessage
	Of   int64
	put  *put
}

// failure is a response's error: its code and a sentence a person reads,
// and the box that refused the request, if one did (box.go).
type failure struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	Box     *said  `json:"box,omitempty"`
}

func (f *failure) Error() string { return f.Message }

var (
	errNoWindow = &failure{Code: "no_window", Message: "There is no browser window for this thread; open a page first."}
	errNotHers  = &failure{Code: "no_window", Message: "Your own tab in this thread's window is closed, and another is open there. To go on in that one, read with front: true."}
	errBadRef   = &failure{Code: "bad_ref", Message: "That element is no longer on the page; read the page again."}
	errBadURL   = &failure{Code: "bad_url", Message: "Only http and https addresses open in the browser."}
)

// browser keeps one Chrome window per host window name.
type browser struct {
	c       *cdp
	mu      sync.Mutex
	windows map[string]*window
	// pages carries the windows' calls, and their ends, to the serve loop.
	pages chan pageEvent
	// person is the language and time zone it reads pages in (person.go) and
	// screen what its windows are drawn on (screen.go), both set before
	// Chrome starts.
	person person
	screen display
	// log is the driver's log.
	log io.Writer
	// making is held while Chrome makes a window of the driver's; own holds
	// those windows' targets and those Aqua took, others every other window and tab, and asks what
	// pages asked for that has not come (windows.go). shown is the thread whose
	// window was last brought to the person. taken holds, by session, the
	// window a tab of others is served as once Aqua took it as its own
	// (tabs.go).
	making sync.Mutex
	taken  map[string]*window
	own    map[string]bool
	others map[string]other
	asks   map[*ask]bool
	shown  string
	opened int
	// moved holds a token when windows opened or closed since the serve loop
	// last told the host which stand, and look one when a tab did or its
	// address changed since they were last looked at; tabs carries what was
	// seen to the serve loop, telling held from the look until it is taken
	// (tabs.go).
	moved, look chan struct{}
	tabs        chan []tabsMessage
	telling     chan struct{}
	// addresses holds each page's address as Chrome last said it. away names
	// the threads whose window goes, or went, but not on purpose, and
	// restoring those whose window is being made again, which stands for
	// nobody until it is whole.
	addresses       map[string]string
	away, restoring map[string]bool
	// presses counts Aqua's presses that run, and its windows being made.
	presses int
	// attachWait bounds the setup of a target an attachment holds, at
	// which the target is closed or left as its kind allows
	// (page.go).
	attachWait time.Duration
}

// window is one Chrome page target and its flattened session. Its name is
// set when it is made; its other fields but put and gen are set before
// ready closes and read only after.
type window struct {
	name                   string
	target, session, frame string
	ready                  chan struct{}
	err                    error
	// op runs the window's requests one at a time.
	op sync.Mutex
	// mu guards the window's put, the files its document is answered from;
	// gen, which moves on whenever its main frame commits another document
	// or it closes; next, the put a show is loading, and landed, the put of
	// a show that ended before its commit was taken (page.go); and docs,
	// which put each of its documents belongs to (docs.go).
	mu     sync.Mutex
	put    *put
	gen    int64
	next   *put
	landed *put
	docs   documents
	// unplaced says a target attached to the window was refused its person's
	// locale (person.go) and was not let run, which the window's next action
	// says.
	unplaced bool
	// boxes are the boxes the window's pages show, by session, and interrupt
	// ends the action running in it when one is shown (box.go).
	boxes     map[string]*box
	interrupt context.CancelCauseFunc
	// presses counts Aqua's presses that run in the window, acted says that
	// Aqua acted in it since the person was last shown it, and opens is a tab
	// the driver opens from it (tabs.go); the browser's mu guards them.
	presses int
	acted   bool
	opens   *opens
	// again is the address Aqua's tab is opened again at (tabs.go), "" for a
	// window that did not open again and once Aqua has seen what it shows; the
	// browser's mu guards it. While it stands Aqua presses nothing there.
	again string
}

func newWindow(name string) *window { return &window{name: name, ready: make(chan struct{})} }

func newBrowser() *browser {
	return &browser{windows: map[string]*window{}, pages: make(chan pageEvent, 64), log: os.Stderr,
		own: map[string]bool{}, taken: map[string]*window{}, asks: map[*ask]bool{}, others: map[string]other{}, moved: make(chan struct{}, 1), look: make(chan struct{}, 1),
		tabs: make(chan []tabsMessage), telling: make(chan struct{}, 1), addresses: map[string]string{}, away: map[string]bool{}, restoring: map[string]bool{},
		attachWait: opWait}
}

// windowsMessage tells the host which threads' windows stand, by name: those
// with a window of Aqua's or any other tab in their name.
type windowsMessage struct {
	T     string   `json:"t"`
	Names []string `json:"names"`
}

// move has the serve loop tell the host which windows stand, and their tabs
// be looked at.
func (b *browser) move() {
	b.changed()
	select {
	case b.moved <- struct{}{}:
	default:
	}
}

// wentAway says, once, whether the window of thread name, which is gone, went
// but not on purpose.
func (b *browser) wentAway(name string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	away := b.away[name]
	delete(b.away, name)
	return away
}

func (b *browser) stand() windowsMessage {
	b.mu.Lock()
	defer b.mu.Unlock()
	m := windowsMessage{T: "windows", Names: []string{}}
	add := func(name string) {
		if !b.restoring[name] {
			m.Names = append(m.Names, name)
		}
	}
	for name, w := range b.windows {
		if made(w) {
			add(name)
		}
	}
	for _, o := range b.others {
		add(o.name)
	}
	sort.Strings(m.Names)
	m.Names = slices.Compact(m.Names)
	return m
}

// holds says whether a window or tab stands in thread name's name; b's mu is
// held.
func (b *browser) holds(name string) bool {
	if w := b.windows[name]; w != nil && made(w) {
		return true
	}
	for _, o := range b.others {
		if o.name == name {
			return true
		}
	}
	return false
}

// onTarget sets up a target the browser's attachment reports (page.go),
// forgets a window whose target Chrome reports gone, with its put and its
// calls, and closes one whose page crashed.
func (b *browser) onTarget(method string, params json.RawMessage) {
	var event struct {
		TargetID string `json:"targetId"`
	}
	switch method {
	case "Target.attachedToTarget":
		b.attachedToBrowser(params)
		return
	case "Target.targetCreated", "Target.targetInfoChanged":
		b.addressed(params)
		return
	case "Target.targetDestroyed", "Target.detachedFromTarget", "Target.targetCrashed":
		if json.Unmarshal(params, &event) != nil {
			return
		}
	default:
		return
	}
	b.mu.Lock()
	delete(b.others, event.TargetID)
	delete(b.own, event.TargetID)
	delete(b.addresses, event.TargetID)
	for name, w := range b.windows {
		if made(w) && w.target == event.TargetID {
			delete(b.windows, name)
			b.away[name] = method == "Target.targetCrashed"
			go b.replace(w, nil)
			go b.closeOpened(w)
		}
	}
	b.mu.Unlock()
	b.move()
	if method == "Target.targetCrashed" {
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), opWait)
			defer cancel()
			_ = b.c.call(ctx, "", "Target.closeTarget", map[string]any{"targetId": event.TargetID}, nil)
		}()
	}
}

// addressed has the tabs looked at again when a page's address changed. One
// held as it opens is said with none, after the one it opens at.
func (b *browser) addressed(params json.RawMessage) {
	var event struct {
		TargetInfo struct {
			TargetID string `json:"targetId"`
			Type     string `json:"type"`
			URL      string `json:"url"`
		} `json:"targetInfo"`
	}
	if json.Unmarshal(params, &event) != nil || event.TargetInfo.Type != "page" || event.TargetInfo.URL == "" {
		return
	}
	b.mu.Lock()
	before := b.addresses[event.TargetInfo.TargetID]
	b.addresses[event.TargetInfo.TargetID] = event.TargetInfo.URL
	b.mu.Unlock()
	if before != event.TargetInfo.URL {
		b.changed()
	}
}

func made(w *window) bool {
	select {
	case <-w.ready:
		return w.err == nil
	default:
		return false
	}
}

// do runs one request once and answers its response text.
func (b *browser) do(r request) []byte {
	ctx, cancel := context.WithTimeout(context.Background(), opWait)
	defer cancel()
	result, err := b.run(ctx, r)
	return answer(result, err)
}

// answer is a response's text: `{"ok": result}`, or `{"error": failure}`.
func answer(result any, err error) []byte {
	if err == nil {
		text, mErr := json.Marshal(map[string]any{"ok": result})
		switch {
		case mErr != nil:
			err = mErr
		case len(text) > maxResponse:
			err = &failure{Code: "too_large", Message: "The answer is larger than the browser sends; read a smaller page."}
		default:
			return text
		}
	}
	text, _ := json.Marshal(map[string]any{"error": describe(err)})
	return text
}

func describe(err error) *failure {
	var refused *cdpError
	var said *failure
	switch {
	case errors.As(err, &said):
		return said
	case errors.Is(err, context.DeadlineExceeded):
		return &failure{Code: "timeout", Message: fmt.Sprintf("The browser did not finish within %d seconds.", int(opWait.Seconds()))}
	case errors.Is(err, errDetached):
		return &failure{Code: "no_window", Message: "The window was closed while the browser worked in it."}
	case errors.As(err, &refused):
		return &failure{Code: "failed", Message: "The browser could not do that: " + refused.Message + "."}
	default:
		return &failure{Code: "failed", Message: "The browser could not do that: " + err.Error() + "."}
	}
}

func badRequest(message string) error { return &failure{Code: "bad_request", Message: message} }

func (b *browser) run(ctx context.Context, r request) (any, error) {
	if r.Win == "" {
		return nil, badRequest("The request names no window.")
	}
	var args struct {
		URL  *string `json:"url"`
		Ref  *string `json:"ref"`
		Text *string `json:"text"`
		Key  *string `json:"key"`
		// Front is true for a read of the tab in front (tabs.go); a restore's
		// is a number.
		Front any `json:"front"`
	}
	if len(r.Args) > 0 && json.Unmarshal(r.Args, &args) != nil {
		return nil, badRequest("The request's arguments are not an object of its operation's.")
	}
	need := func(value *string, name string) (string, error) {
		if value == nil {
			return "", badRequest("The request names no " + name + ".")
		}
		return *value, nil
	}
	switch r.Op {
	case "open":
		address, err := need(args.URL, "url")
		if err != nil {
			return nil, err
		}
		if u, err := url.Parse(address); err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return nil, errBadURL
		}
		return b.in(ctx, r.Win, toOpen, func(ctx context.Context, w *window) (map[string]any, error) {
			if err := b.navigate(ctx, w, address); err != nil {
				return nil, err
			}
			return b.where(ctx, w)
		})
	case "read":
		if args.Front == true {
			return b.readFront(ctx, r.Win)
		}
		return b.in(ctx, r.Win, toSee, b.readOwn)
	case "click":
		ref, err := need(args.Ref, "ref")
		if err != nil {
			return nil, err
		}
		return b.in(ctx, r.Win, toPress, func(ctx context.Context, w *window) (map[string]any, error) { return b.click(ctx, w, ref) })
	case "type":
		ref, err := need(args.Ref, "ref")
		if err != nil {
			return nil, err
		}
		text, err := need(args.Text, "text")
		if err != nil {
			return nil, err
		}
		return b.in(ctx, r.Win, toPress, func(ctx context.Context, w *window) (map[string]any, error) { return b.typeText(ctx, w, ref, text) })
	case "key":
		name, err := need(args.Key, "key")
		if err != nil {
			return nil, err
		}
		key, ok := keys[name]
		if !ok {
			return nil, &failure{Code: "bad_key", Message: "The browser does not press " + strconv.Quote(name) + "."}
		}
		return b.pressIn(ctx, r.Win, key)
	case "page":
		if r.put == nil {
			return nil, errBadPut
		}
		return b.in(ctx, r.Win, toOpen, func(ctx context.Context, w *window) (map[string]any, error) { return b.show(ctx, w, r.put, "") })
	case "screenshot":
		return b.in(ctx, r.Win, toSee, b.screenshot)
	case "close":
		closed := b.closeWindow(ctx, r.Win)
		return map[string]bool{"closed": closed}, nil
	case "putaway":
		closed, err := b.putAway(ctx, r.Win)
		return map[string]bool{"closed": closed}, err
	case "restore":
		return b.restore(ctx, r)
	default:
		return nil, badRequest("The browser does not do " + strconv.Quote(r.Op) + ".")
	}
}

// deed is what an action of Aqua's does with a window: it opens a page there,
// making the window when none stands, sees what the page shows, or presses
// something on it.
type deed int

const (
	toOpen deed = iota
	toSee
	toPress
)

// openedAgain is what each answer says of a window that opened again
// (tabs.go) until Aqua has seen what it shows or opened a page there itself,
// and errUnseen what a press is refused with until then.
const openedAgain = "This thread's window had closed and has opened again at the addresses it had; what was typed into its pages is gone."

var errUnseen = &failure{Code: "unseen", Message: "Read the page before you press anything in it."}

// in runs fn, which does what does says, in window name, after the window's
// earlier requests; a box that stands in the window refuses it, and one shown
// while it runs ends it (box.go). A window this request made is closed before
// its failure is answered, unless a box is the failure: it showed no page.
func (b *browser) in(ctx context.Context, name string, does deed, fn func(context.Context, *window) (map[string]any, error)) (any, error) {
	var fresh *window
	if does == toOpen {
		fresh = newWindow(name)
	}
	w, made, err := b.window(ctx, name, fresh)
	if err != nil {
		return nil, err
	}
	w.op.Lock()
	defer w.op.Unlock()
	return b.said(w, does, func() (map[string]any, error) {
		if _, x := w.standing(); x != nil {
			return nil, x.refusal()
		}
		if does == toPress && b.unseen(w) {
			return nil, errUnseen
		}
		b.acted(w)
		out, err := b.act(ctx, w, fn)
		if err != nil && made && boxFailure(err) == nil {
			b.forget(w)
		}
		return out, err
	})
}

// said is what do, which does what does says in w, answered, with openedAgain
// first while that is to be said.
func (b *browser) said(w *window, does deed, do func() (map[string]any, error)) (any, error) {
	again := b.unseen(w)
	out, err := do()
	if !again {
		return out, err
	}
	if err != nil {
		f := *describe(err)
		f.Message += " " + openedAgain
		return nil, &f
	}
	if note, noted := out["note"]; noted {
		out["note"] = fmt.Sprint(openedAgain, " ", note)
	} else {
		out["note"] = openedAgain
	}
	if does != toPress {
		b.mu.Lock()
		w.again = ""
		b.mu.Unlock()
	}
	return out, nil
}

// unseen says whether w opened again and Aqua has not seen what it shows.
func (b *browser) unseen(w *window) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return w.again != ""
}

// acted notes that Aqua acts in w.
func (b *browser) acted(w *window) {
	b.mu.Lock()
	defer b.mu.Unlock()
	w.acted = true
}

// pressIn presses k in window name: on the box that stands there, when
// one does and k answers it, else on its page.
func (b *browser) pressIn(ctx context.Context, name string, k keyDef) (any, error) {
	w, _, err := b.window(ctx, name, nil)
	if err != nil {
		return nil, err
	}
	w.op.Lock()
	defer w.op.Unlock()
	return b.said(w, toPress, func() (map[string]any, error) {
		session, x := w.standing()
		if x != nil && k.key != "Enter" && k.key != "Escape" {
			return nil, x.refusal()
		}
		if x == nil && b.unseen(w) {
			return nil, errUnseen
		}
		b.acted(w)
		return b.act(ctx, w, func(ctx context.Context, w *window) (map[string]any, error) {
			if x != nil {
				defer b.pressing(w)()
				return map[string]any{}, b.loaded(ctx, w, func() error { return b.answerBox(ctx, session, x, k.key == "Enter") })
			}
			return b.press(ctx, w, k)
		})
	})
}

// act runs fn, one action of w's, until it ends or w shows a box, whose
// refusal is then its answer.
func (b *browser) act(ctx context.Context, w *window, fn func(context.Context, *window) (map[string]any, error)) (map[string]any, error) {
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	w.mu.Lock()
	w.interrupt = cancel
	w.mu.Unlock()
	out, err := fn(ctx, w)
	w.mu.Lock()
	defer w.mu.Unlock()
	w.interrupt = nil
	if x := boxFailure(context.Cause(ctx)); x != nil {
		out, err = nil, x
	}
	if w.unplaced {
		out, err = nil, errUnplaced
	}
	w.unplaced = false
	return out, err
}

// forget closes window w and forgets it, unless another window has taken its
// name meanwhile.
func (b *browser) forget(w *window) {
	b.mu.Lock()
	if b.windows[w.name] == w {
		delete(b.windows, w.name)
	}
	b.mu.Unlock()
	b.replace(w, nil)
	b.closeOpened(w)
	b.closeTarget(w.target)
}

// window answers window name, and whether this call made it: none stood, and
// fresh, when one is given, was made.
func (b *browser) window(ctx context.Context, name string, fresh *window) (*window, bool, error) {
	b.mu.Lock()
	w := b.windows[name]
	if w == nil {
		if fresh == nil {
			defer b.mu.Unlock()
			if b.holds(name) {
				return nil, false, errNotHers
			}
			return nil, false, errNoWindow
		}
		w = fresh
		b.windows[name] = w
		delete(b.away, name)
		b.mu.Unlock()
		w.err = b.makeWindow(ctx, w)
		if w.err != nil {
			b.mu.Lock()
			if b.windows[name] == w {
				delete(b.windows, name)
			}
			b.mu.Unlock()
		}
		close(w.ready)
		b.move()
		return w, w.err == nil, w.err
	}
	b.mu.Unlock()
	select {
	case <-w.ready:
	case <-ctx.Done():
		return nil, false, ctx.Err()
	}
	if w.err != nil {
		return nil, false, w.err
	}
	return w, false, nil
}

func (b *browser) makeWindow(ctx context.Context, w *window) error {
	var target struct {
		TargetID string `json:"targetId"`
	}
	// The window is asked for larger than the screen is at its largest: the
	// window manager has one wider than its screen fill it.
	made := b.pressing(nil)
	b.making.Lock()
	err := b.c.call(ctx, "", "Target.createTarget", map[string]any{"url": "about:blank", "newWindow": true,
		"left": 0, "top": 0, "width": largest.width + 1, "height": largest.height + 1}, &target)
	if err == nil {
		b.mu.Lock()
		b.own[target.TargetID] = true
		b.mu.Unlock()
	}
	b.making.Unlock()
	if err != nil {
		made()
		return err
	}
	// The window manager has seen the new window once the screen has found it
	// there, so none opens in front meanwhile.
	seen := b.bring(context.Background(), target.TargetID, filling)
	go func() {
		<-seen
		made()
	}()
	err = b.attach(ctx, w, target.TargetID)
	if err != nil {
		_ = b.c.call(ctx, "", "Target.closeTarget", map[string]any{"targetId": target.TargetID}, nil)
	}
	return err
}

// attach takes window w's target, with the reserved origin intercepted
// before its first navigation (page.go).
func (b *browser) attach(ctx context.Context, w *window, target string) error {
	var attached struct {
		SessionID string `json:"sessionId"`
	}
	if err := b.c.call(ctx, "", "Target.attachToTarget", map[string]any{"targetId": target, "flatten": true}, &attached); err != nil {
		return err
	}
	session := attached.SessionID
	go b.serveSession(w, session, target, sessionPage, b.watched(session, target))
	if err := b.person.placeIn(ctx, b.c, session); err != nil {
		return err
	}
	return b.serveAs(ctx, w, target, session)
}

// serveAs readies session, of target, for Aqua's actions and makes the two
// w's.
func (b *browser) serveAs(ctx context.Context, w *window, target, session string) error {
	if err := b.interceptOn(ctx, session); err != nil {
		return err
	}
	for _, method := range []string{
		"Page.setLifecycleEventsEnabled",
		// Chrome answers a press in a window another covers, or in a tab
		// another hides, after five seconds, unless the page is told it is
		// looked at.
		"Emulation.setFocusEmulationEnabled",
	} {
		if err := b.c.call(ctx, session, method, map[string]any{"enabled": true}, nil); err != nil {
			return err
		}
	}
	var tree struct {
		FrameTree struct {
			Frame struct {
				ID string `json:"id"`
			} `json:"frame"`
		} `json:"frameTree"`
	}
	if err := b.c.call(ctx, session, "Page.getFrameTree", nil, &tree); err != nil {
		return err
	}
	w.target, w.session, w.frame = target, session, tree.FrameTree.Frame.ID
	return nil
}

// closeWindow closes window name's target, the windows opened from it first
// (page.go): whether there was one.
func (b *browser) closeWindow(ctx context.Context, name string) bool {
	b.mu.Lock()
	w := b.windows[name]
	delete(b.windows, name)
	b.mu.Unlock()
	if w == nil {
		return false
	}
	b.move()
	select {
	case <-w.ready:
	case <-ctx.Done():
		return true
	}
	if w.err != nil {
		return false
	}
	b.replace(w, nil)
	b.closeOpened(w)
	_ = b.c.call(ctx, "", "Target.closeTarget", map[string]any{"targetId": w.target}, nil)
	return true
}

// navigate loads address in w's main frame and waits for its load event.
func (b *browser) navigate(ctx context.Context, w *window, address string) error {
	loads := b.c.watch(w.session, func(method string, params json.RawMessage) bool {
		var event struct {
			Name string `json:"name"`
		}
		return method == "Page.lifecycleEvent" && json.Unmarshal(params, &event) == nil && event.Name == "load"
	})
	defer b.c.unwatch(loads)
	var nav struct {
		FrameID   string `json:"frameId"`
		LoaderID  string `json:"loaderId"`
		ErrorText string `json:"errorText"`
	}
	if err := b.c.call(ctx, w.session, "Page.navigate", map[string]any{"url": address}, &nav); err != nil {
		return err
	}
	if nav.ErrorText != "" {
		return &failure{Code: "unreachable", Message: "The page could not be loaded (" + nav.ErrorText + ")."}
	}
	if nav.LoaderID == "" {
		return nil
	}
	for {
		load, err := loads.next(ctx)
		if err != nil {
			return err
		}
		var event struct {
			FrameID  string `json:"frameId"`
			LoaderID string `json:"loaderId"`
		}
		if json.Unmarshal(load.params, &event) == nil && event.FrameID == nav.FrameID && event.LoaderID == nav.LoaderID {
			return nil
		}
	}
}

// where answers the address and title of w's current page.
func (b *browser) where(ctx context.Context, w *window) (map[string]any, error) {
	var history struct {
		CurrentIndex int `json:"currentIndex"`
		Entries      []struct {
			URL   string `json:"url"`
			Title string `json:"title"`
		} `json:"entries"`
	}
	if err := b.c.call(ctx, w.session, "Page.getNavigationHistory", nil, &history); err != nil {
		return nil, err
	}
	if history.CurrentIndex < 0 || history.CurrentIndex >= len(history.Entries) {
		return map[string]any{"url": "", "title": ""}, nil
	}
	entry := history.Entries[history.CurrentIndex]
	return map[string]any{"url": entry.URL, "title": entry.Title}, nil
}

func (b *browser) read(ctx context.Context, w *window) (map[string]any, error) {
	var tree struct {
		Nodes []axNode `json:"nodes"`
	}
	if err := b.c.call(ctx, w.session, "Accessibility.getFullAXTree", nil, &tree); err != nil {
		return nil, err
	}
	at, err := b.where(ctx, w)
	if err != nil {
		return nil, err
	}
	at["text"] = axText(tree.Nodes)
	return at, nil
}

type axNode struct {
	NodeID           string   `json:"nodeId"`
	Ignored          bool     `json:"ignored"`
	Role             axValue  `json:"role"`
	Name             axValue  `json:"name"`
	Value            axValue  `json:"value"`
	ChildIDs         []string `json:"childIds"`
	ParentID         string   `json:"parentId"`
	BackendDOMNodeID int64    `json:"backendDOMNodeId"`
}

type axValue struct {
	Value json.RawMessage `json:"value"`
}

func (v axValue) String() string {
	var text string
	if json.Unmarshal(v.Value, &text) == nil {
		return text
	}
	return string(v.Value)
}

// interactive are the roles a read gives a ref, which click and type take.
var interactive = map[string]bool{
	"link": true, "button": true, "textbox": true, "searchbox": true, "combobox": true, "checkbox": true,
	"radio": true, "menuitem": true, "tab": true, "option": true, "switch": true, "slider": true,
}

// axText writes the page's accessibility tree as text, a line per node
// indented by its depth among the nodes written. An interactive node
// starts with its ref, `[N]`, N its backend DOM node id. Ignored nodes,
// inline text boxes (which repeat their text's) and nameless generic
// nodes are not written; their children take their place.
func axText(nodes []axNode) string {
	byID := make(map[string]*axNode, len(nodes))
	for i := range nodes {
		byID[nodes[i].NodeID] = &nodes[i]
	}
	type item struct {
		node  *axNode
		depth int
	}
	var stack []item
	for i := len(nodes) - 1; i >= 0; i-- {
		if byID[nodes[i].ParentID] == nil {
			stack = append(stack, item{&nodes[i], 0})
		}
	}
	var out strings.Builder
	seen := make(map[string]bool, len(nodes))
	for len(stack) > 0 {
		top := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		n := top.node
		if seen[n.NodeID] {
			continue
		}
		seen[n.NodeID] = true
		role, name := n.Role.String(), n.Name.String()
		depth := top.depth
		if !n.Ignored && role != "InlineTextBox" && !((role == "generic" || role == "none") && name == "") {
			out.WriteString(strings.Repeat("  ", depth))
			if interactive[role] && n.BackendDOMNodeID > 0 {
				fmt.Fprintf(&out, "[%d] ", n.BackendDOMNodeID)
			}
			out.WriteString(role)
			if name != "" {
				out.WriteString(" " + strconv.Quote(name))
			}
			if value := n.Value.String(); (role == "textbox" || role == "searchbox") && value != "" {
				out.WriteString(" = " + strconv.Quote(value))
			}
			out.WriteByte('\n')
			depth++
		}
		for i := len(n.ChildIDs) - 1; i >= 0; i-- {
			if child := byID[n.ChildIDs[i]]; child != nil {
				stack = append(stack, item{child, depth})
			}
		}
	}
	return out.String()
}

// node resolves a ref: a backend DOM node id of the window's page.
func node(ref string) (int64, error) {
	id, err := strconv.ParseInt(ref, 10, 64)
	if err != nil || id <= 0 {
		return 0, errBadRef
	}
	return id, nil
}

// onNode runs a DOM command on a ref's node; a node Chrome cannot find is
// a stale ref.
func (b *browser) onNode(ctx context.Context, w *window, method string, id int64, result any) error {
	err := b.c.call(ctx, w.session, method, map[string]any{"backendNodeId": id}, result)
	var refused *cdpError
	if errors.As(err, &refused) {
		return errBadRef
	}
	return err
}

func (b *browser) click(ctx context.Context, w *window, ref string) (map[string]any, error) {
	id, err := node(ref)
	if err != nil {
		return nil, err
	}
	if err := b.onNode(ctx, w, "DOM.scrollIntoViewIfNeeded", id, nil); err != nil {
		return nil, err
	}
	var quads struct {
		Quads [][]float64 `json:"quads"`
	}
	if err := b.onNode(ctx, w, "DOM.getContentQuads", id, &quads); err != nil {
		return nil, err
	}
	if len(quads.Quads) == 0 || len(quads.Quads[0]) != 8 {
		return nil, errBadRef
	}
	defer b.pressing(w)()
	q := quads.Quads[0]
	x, y := (q[0]+q[2]+q[4]+q[6])/4, (q[1]+q[3]+q[5]+q[7])/4
	err = b.loaded(ctx, w, func() error {
		for _, kind := range []string{"mouseMoved", "mousePressed", "mouseReleased"} {
			event := map[string]any{"type": kind, "x": x, "y": y}
			if kind != "mouseMoved" {
				event["button"], event["clickCount"] = "left", 1
			}
			if err := b.c.call(ctx, w.session, "Input.dispatchMouseEvent", event, nil); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return b.where(ctx, w)
}

// loaded does what may make w's page load another, and waits for that
// loading to start, for settleWait, and then to stop.
func (b *browser) loaded(ctx context.Context, w *window, do func() error) error {
	loading := b.c.watch(w.session, func(method string, params json.RawMessage) bool {
		var event struct {
			FrameID string `json:"frameId"`
		}
		return (method == "Page.frameStartedLoading" || method == "Page.frameStoppedLoading") &&
			json.Unmarshal(params, &event) == nil && event.FrameID == w.frame
	})
	defer b.c.unwatch(loading)
	if err := do(); err != nil {
		return err
	}
	settle, cancel := context.WithTimeout(ctx, settleWait)
	event, err := loading.next(settle)
	cancel()
	if err == nil && event.method == "Page.frameStartedLoading" {
		stop, cancel := context.WithTimeout(ctx, stopWait)
		for err == nil && event.method == "Page.frameStartedLoading" {
			event, err = loading.next(stop)
		}
		cancel()
	}
	if errors.Is(err, errDetached) {
		return err
	}
	return nil
}

func (b *browser) typeText(ctx context.Context, w *window, ref, text string) (map[string]any, error) {
	id, err := node(ref)
	if err != nil {
		return nil, err
	}
	if err := b.onNode(ctx, w, "DOM.focus", id, nil); err != nil {
		return nil, err
	}
	if err := b.c.call(ctx, w.session, "Input.insertText", map[string]any{"text": text}, nil); err != nil {
		return nil, err
	}
	return map[string]any{}, nil
}

// keyDef is one key Input.dispatchKeyEvent presses.
type keyDef struct {
	key, code, text string
	vk              int
}

var keys = map[string]keyDef{
	"Enter":      {"Enter", "Enter", "\r", 13},
	"Tab":        {"Tab", "Tab", "", 9},
	"Escape":     {"Escape", "Escape", "", 27},
	"Backspace":  {"Backspace", "Backspace", "", 8},
	"Delete":     {"Delete", "Delete", "", 46},
	"ArrowUp":    {"ArrowUp", "ArrowUp", "", 38},
	"ArrowDown":  {"ArrowDown", "ArrowDown", "", 40},
	"ArrowLeft":  {"ArrowLeft", "ArrowLeft", "", 37},
	"ArrowRight": {"ArrowRight", "ArrowRight", "", 39},
	"Home":       {"Home", "Home", "", 36},
	"End":        {"End", "End", "", 35},
	"PageUp":     {"PageUp", "PageUp", "", 33},
	"PageDown":   {"PageDown", "PageDown", "", 34},
	"Space":      {" ", "Space", " ", 32},
}

func (b *browser) press(ctx context.Context, w *window, k keyDef) (map[string]any, error) {
	down := map[string]any{"type": "rawKeyDown", "key": k.key, "code": k.code, "windowsVirtualKeyCode": k.vk}
	if k.text != "" {
		down["type"], down["text"] = "keyDown", k.text
	}
	defer b.pressing(w)()
	up := map[string]any{"type": "keyUp", "key": k.key, "code": k.code, "windowsVirtualKeyCode": k.vk}
	for _, event := range []map[string]any{down, up} {
		if err := b.c.call(ctx, w.session, "Input.dispatchKeyEvent", event, nil); err != nil {
			return nil, err
		}
	}
	return map[string]any{}, nil
}

// screenshot answers the page as it is drawn. Chrome draws nothing of a tab
// another hides, and answers no picture of it, unless its page is being
// cast: so it is, to a picture of one pixel nobody reads, for as long as
// this takes.
func (b *browser) screenshot(ctx context.Context, w *window) (map[string]any, error) {
	if err := b.c.call(ctx, w.session, "Page.startScreencast", map[string]any{"format": "jpeg", "quality": 1,
		"maxWidth": 1, "maxHeight": 1}, nil); err != nil {
		return nil, err
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), closeWait)
		defer cancel()
		_ = b.c.call(ctx, w.session, "Page.stopScreencast", nil, nil)
	}()
	var shot struct {
		Data string `json:"data"`
	}
	if err := b.c.call(ctx, w.session, "Page.captureScreenshot", map[string]any{"format": "png"}, &shot); err != nil {
		return nil, err
	}
	data, err := base64.StdEncoding.DecodeString(shot.Data)
	if err != nil {
		return nil, err
	}
	config, err := png.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	return map[string]any{"png": shot.Data, "width": config.Width, "height": config.Height}, nil
}
