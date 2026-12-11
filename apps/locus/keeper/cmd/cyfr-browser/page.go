// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"path"
	"strconv"
	"strings"
	"time"
)

// A page the driver shows is a put (C15): files the host hands over, which
// the driver answers the page's requests for the reserved origin from,
// with no server and no network, and calls the page makes there, which it
// passes up to the host. Every window has Chrome's request interception
// (the Fetch domain) on for the reserved origin before its first
// navigation, and so has every frame of another process inside it, as each
// attaches; a dedicated worker's requests are paused on the session of the
// frame that made it, and a service worker's, or any other target's that
// attaches to a window, are failed. Chrome itself never resolves the
// reserved name (quiet, main.go), so a request that no interception
// pauses, such as a socket's or a shared worker's, fails inside Chrome and
// reaches no network.
//
// A put stands from the commit of its entry in the window's main frame
// until that frame commits a document that is not one of its files,
// whoever navigated it, or the window closes; its files and the calls its
// documents made end together then (replace). A navigation between its
// own files keeps it. A request for a file is answered from the put of the
// document that made it, however Chrome orders it beside that document's
// commit (docs.go).
const (
	reservedHost   = "cyfr.invalid"
	reservedOrigin = "https://" + reservedHost
	// The put's bound, its parts' size and a call's body: the vectors' put
	// and call.
	maxPutBytes = 32 << 20
	maxPutFiles = 1024
	partBytes   = 1 << 20
	maxCallBody = 64 << 10
)

var fetchPatterns = map[string]any{"patterns": []map[string]string{{"urlPattern": reservedOrigin + "/*"}}}

// callOps are the paths a page's call is posted to, and the op each names.
var callOps = map[string]string{"/_f/v1/invoke": "invoke", "/_f/v1/action": "action"}

// put is the files of one page, laid out under root: the entry at root and
// root/, each file at root/path; id is its `page` request's, which every
// call its documents make names. failed, guarded by its window's mu, marks
// a put whose show failed: it serves nothing and never stands.
type put struct {
	id          int64
	root, entry string
	files       map[string]putFile
	failed      bool
}

type putFile struct {
	typ  string
	data []byte
}

// lookup answers the file a request's decoded path names, or nil.
func (p *put) lookup(at string) *putFile {
	var name string
	switch {
	case at == p.root || at == p.root+"/":
		name = p.entry
	case strings.HasPrefix(at, p.root+"/"):
		name = at[len(p.root)+1:]
	default:
		return nil
	}
	if f, ok := p.files[name]; ok {
		return &f
	}
	return nil
}

// manifest is a put's `page` args, before its bytes arrive.
type manifest struct {
	Root  *string `json:"root"`
	Entry *string `json:"entry"`
	Files []struct {
		Path *string `json:"path"`
		Type *string `json:"type"`
		Size *int64  `json:"size"`
	} `json:"files"`
}

var errBadPut = badRequest("A page names its root, its entry among its files, and each file's path, type and size.")

// readManifest checks a put's args and answers the total of its sizes.
func readManifest(args json.RawMessage) (*manifest, int64, error) {
	var m manifest
	if len(args) == 0 || json.Unmarshal(args, &m) != nil || m.Root == nil || m.Entry == nil || len(m.Files) == 0 {
		return nil, 0, errBadPut
	}
	root := *m.Root
	if !strings.HasPrefix(root, "/") || root == "/" || path.Clean(root) != root {
		return nil, 0, errBadPut
	}
	if len(m.Files) > maxPutFiles {
		return nil, 0, &failure{"too_large", "The page holds more than the " + strconv.Itoa(maxPutFiles) + " files the browser takes."}
	}
	seen := make(map[string]bool, len(m.Files))
	var total int64
	for _, f := range m.Files {
		if f.Path == nil || f.Type == nil || f.Size == nil || *f.Size < 0 {
			return nil, 0, errBadPut
		}
		p := *f.Path
		if p == "" || strings.HasPrefix(p, "/") || path.Clean(p) != p || p == ".." || strings.HasPrefix(p, "../") || seen[p] {
			return nil, 0, errBadPut
		}
		seen[p] = true
		if total += *f.Size; total > maxPutBytes {
			return nil, 0, &failure{"too_large", "The page is larger than the " + strconv.Itoa(maxPutBytes>>20) + " MiB the browser takes."}
		}
	}
	if !seen[*m.Entry] {
		return nil, 0, errBadPut
	}
	return &m, total, nil
}

// assembly is a put whose parts are arriving.
type assembly struct {
	r     request
	m     *manifest
	total int64
	data  []byte
	next  int64
	at    time.Time
}

// puts gathers the puts' parts on the serve loop's goroutine and hands
// each put whose last part arrived whole to run.
type puts struct {
	s    *slot
	run  func(request)
	byID map[int64]*assembly
}

func newPuts(s *slot, run func(request)) *puts {
	return &puts{s: s, run: run, byID: map[int64]*assembly{}}
}

// start takes a `page` request: refused at once when its manifest is, run
// at once when it awaits no part, else held for its parts.
func (ps *puts) start(r request) error {
	m, total, err := readManifest(r.Args)
	if err == nil && (r.Of < 0 || r.Of < (total+partBytes-1)/partBytes) {
		err = badRequest("The page's parts cannot hold its files.")
	}
	if err != nil {
		return ps.s.ready(r.ID, answer(nil, err))
	}
	a := &assembly{r: r, m: m, total: total, data: make([]byte, 0, total), at: ps.s.now()}
	if r.Of == 0 {
		return ps.done(a)
	}
	ps.byID[r.ID] = a
	return nil
}

// part takes part seq of put id; a part of a put not held is passed over.
func (ps *puts) part(id, seq int64, data []byte, bad bool) error {
	a := ps.byID[id]
	if a == nil {
		return nil
	}
	if bad || seq != a.next || len(data) > partBytes || int64(len(a.data)+len(data)) > a.total {
		delete(ps.byID, id)
		return ps.s.ready(id, answer(nil, badRequest("The page's parts did not arrive in order, each within its bound and its files' sizes.")))
	}
	a.data = append(a.data, data...)
	a.next++
	a.at = ps.s.now()
	if a.next < a.r.Of {
		return nil
	}
	delete(ps.byID, id)
	return ps.done(a)
}

// done runs a put whose parts have all arrived, once its sizes add up.
func (ps *puts) done(a *assembly) error {
	if int64(len(a.data)) != a.total {
		return ps.s.ready(a.r.ID, answer(nil, badRequest("The page's parts do not add up to its files' sizes.")))
	}
	p := &put{id: a.r.ID, root: *a.m.Root, entry: *a.m.Entry, files: make(map[string]putFile, len(a.m.Files))}
	at := int64(0)
	for _, f := range a.m.Files {
		p.files[*f.Path] = putFile{typ: *f.Type, data: a.data[at : at+*f.Size : at+*f.Size]}
		at += *f.Size
	}
	a.r.put = p
	ps.run(a.r)
	return nil
}

// expire refuses every put whose next part has not come within keep, and
// keeps nothing of it.
func (ps *puts) expire() error {
	for id, a := range ps.byID {
		if ps.s.now().Sub(a.at) >= ps.s.keep {
			delete(ps.byID, id)
			if err := ps.s.ready(id, answer(nil, &failure{"timeout", "The page's parts stopped arriving."})); err != nil {
				return err
			}
		}
	}
	return nil
}

// show loads p's entry in w. Until the show ends, p answers only the
// main frame's navigations to its files and w keeps the put it had
// (serving); a commit of p's own entry makes p w's put (committed). A
// show that fails leaves w as it was, and p serves nothing after: one
// that failed after its entry committed ends p there, and one whose
// commit comes late finds p failed. Every return passes through the one
// deferred end, so no way of failing after p was staged misses it.
func (b *browser) show(ctx context.Context, w *window, p *put) (shown any, err error) {
	w.mu.Lock()
	w.next = p
	w.mu.Unlock()
	defer func() {
		w.mu.Lock()
		w.next = nil
		if err != nil {
			p.failed = true
		}
		stands := w.put == p
		// The show ends on its entry's load, which Chrome reports beside
		// the commit, not after it: a put whose commit is not taken yet
		// still lands.
		if err == nil && !stands {
			w.landed = p
		}
		w.mu.Unlock()
		if err != nil && stands {
			b.replace(w, nil)
		}
		w.mu.Lock()
		w.prune()
		done := w.settle()
		w.mu.Unlock()
		b.answerAll(w, done)
	}()
	entry := url.URL{Scheme: "https", Host: reservedHost, Path: p.root}
	if err = b.navigate(ctx, w, entry.String()); err != nil {
		return nil, err
	}
	return b.where(ctx, w)
}

// committed takes the document w's main frame committed under loader: the
// put whose file answered its navigation stands, and none other.
func (b *browser) committed(w *window, loader string) {
	w.mu.Lock()
	w.docs.init()
	w.docs.current[w.frame] = loader
	p := w.docs.puts[loader]
	w.mu.Unlock()
	b.replace(w, p)
}

// replace makes p, or no put, w's files, and gives up every call w holds:
// the window's main frame shows another document, or the window has
// closed. Every end of a window's put and of its calls passes through
// here; a failed put is never made w's, and the documents of a put that
// is neither w's nor being shown are forgotten.
func (b *browser) replace(w *window, p *put) {
	w.mu.Lock()
	if p != nil && p.failed {
		p = nil
	}
	w.gen++
	w.put = p
	w.landed = nil
	w.prune()
	done := w.settle()
	w.mu.Unlock()
	b.pages <- pageEvent{win: w}
	b.answerAll(w, done)
}

// current answers w's put and its generation, which a replace moves on.
func (w *window) current() (*put, int64) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.put, w.gen
}

// serving answers the put the main frame's GET navigation to path is
// answered from: the put being shown when that holds the file, else w's
// put. It is recorded by the navigation's network id as that put's
// document: Chrome commits the document under a loader of that id.
func (w *window) serving(network, path string) *put {
	w.mu.Lock()
	defer w.mu.Unlock()
	pt := w.put
	if w.next != nil && w.next.lookup(path) != nil {
		pt = w.next
	}
	if pt != nil && pt.failed {
		return nil
	}
	if pt != nil && network != "" && pt.lookup(path) != nil {
		w.docs.init()
		w.docs.puts[network] = pt
	}
	return pt
}

// answerFile answers a request for a file from p: the file, 404 when p
// does not hold it, nothing with no put.
func (b *browser) answerFile(r waiter, p *put) {
	if p == nil {
		b.failPaused(r.session, r.request)
		return
	}
	f := p.lookup(r.path)
	if f == nil {
		b.answerPaused(r.session, r.request, 404, nil, nil)
		return
	}
	body := f.data
	if r.head {
		body = nil
	}
	b.answerPaused(r.session, r.request, 200, map[string]string{"Content-Type": f.typ, "Cache-Control": "no-store"}, body)
}

// Kinds of the sessions a window's requests are paused on: its page's, or
// a frame's of another process inside it, which are answered from its put,
// or a target's of another kind, which is answered nothing.
const (
	sessionPage    = "page"
	sessionFrame   = "frame"
	sessionForeign = "foreign"
)

func intercepted(method string, params json.RawMessage) bool {
	switch method {
	case "Fetch.requestPaused", "Target.attachedToTarget", "Target.detachedFromTarget", "Page.frameNavigated",
		"Page.frameAttached", "Page.frameDetached":
		return true
	case "Network.requestWillBeSent":
		_, ok := requestReport(params)
		return ok
	}
	return false
}

// sentRequest is what Network.requestWillBeSent says of a request.
type sentRequest struct {
	RequestID string `json:"requestId"`
	LoaderID  string `json:"loaderId"`
	Type      string `json:"type"`
	Request   struct {
		URL    string `json:"url"`
		Method string `json:"method"`
	} `json:"request"`
}

// requestReport reads a report of a request that may be paused as a
// file's or a call's (docs.go): a GET or HEAD of the reserved origin, or a
// POST to a call's path, that is no navigation.
func requestReport(params json.RawMessage) (sentRequest, bool) {
	var r sentRequest
	if json.Unmarshal(params, &r) != nil || r.RequestID == "" || r.Type == "Document" ||
		!strings.HasPrefix(r.Request.URL, reservedOrigin+"/") {
		return r, false
	}
	switch r.Request.Method {
	case "GET", "HEAD":
		return r, true
	case "POST":
		u, err := url.Parse(r.Request.URL)
		return r, err == nil && callOf(u) != ""
	}
	return r, false
}

// callOf is the op a POST to u calls, or "" for a path that is no call's.
func callOf(u *url.URL) string { return callOps[u.Path] }

// interceptOn turns on what a session of a window's frames needs before
// it loads anything: its frame events, its network's request ids, which
// a call is admitted by, the interception, and an attachment to every
// target it starts, each held until it is set up.
func (b *browser) interceptOn(ctx context.Context, session string) error {
	for _, step := range []struct {
		method string
		params any
	}{
		{"Page.enable", nil},
		{"Network.enable", map[string]any{"maxTotalBufferSize": 0, "maxResourceBufferSize": 0}},
		{"Fetch.enable", fetchPatterns},
		{"Target.setAutoAttach", map[string]any{"autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true}},
	} {
		if err := b.c.call(ctx, session, step.method, step.params, nil); err != nil {
			return err
		}
	}
	return nil
}

// serveSession answers what is paused on session, one of window w's, in
// the order Chrome reports it beside its frames' navigations, until the
// session ends; then it gives up the session's calls and ends the
// sessions it attached.
func (b *browser) serveSession(w *window, session, kind string, events *watch) {
	children := map[string]bool{}
	defer func() {
		b.c.unwatch(events)
		for child := range children {
			b.c.detach(child)
		}
		b.sessionEnded(w, session)
		b.pages <- pageEvent{session: session}
	}()
	for {
		ev, err := events.next(context.Background())
		if err != nil {
			return
		}
		switch ev.method {
		case "Fetch.requestPaused":
			b.paused(w, session, kind, ev.params)
		case "Network.requestWillBeSent":
			if r, ok := requestReport(ev.params); ok {
				b.reported(w, r.RequestID, r.LoaderID)
			}
		case "Page.frameAttached":
			var attached struct {
				FrameID       string `json:"frameId"`
				ParentFrameID string `json:"parentFrameId"`
			}
			if json.Unmarshal(ev.params, &attached) == nil && attached.FrameID != "" {
				b.frameAttached(w, attached.FrameID, attached.ParentFrameID)
			}
		case "Target.attachedToTarget":
			var attached struct {
				SessionID  string `json:"sessionId"`
				TargetInfo struct {
					TargetID string `json:"targetId"`
					Type     string `json:"type"`
				} `json:"targetInfo"`
			}
			if json.Unmarshal(ev.params, &attached) == nil && attached.SessionID != "" {
				children[attached.SessionID] = true
				go b.attachChild(w, attached.SessionID, attached.TargetInfo.Type, attached.TargetInfo.TargetID)
			}
		case "Target.detachedFromTarget":
			var detached struct {
				SessionID string `json:"sessionId"`
			}
			if json.Unmarshal(ev.params, &detached) == nil {
				delete(children, detached.SessionID)
			}
		case "Page.frameNavigated":
			var navigated struct {
				Frame struct {
					ID       string `json:"id"`
					ParentID string `json:"parentId"`
					LoaderID string `json:"loaderId"`
				} `json:"frame"`
			}
			if json.Unmarshal(ev.params, &navigated) == nil {
				if navigated.Frame.ParentID == "" && kind == sessionPage {
					b.committed(w, navigated.Frame.LoaderID)
				} else {
					b.frameCommitted(w, navigated.Frame.ID, navigated.Frame.LoaderID)
					b.pages <- pageEvent{session: session, frame: navigated.Frame.ID}
				}
			}
		case "Page.frameDetached":
			var detached struct {
				FrameID string `json:"frameId"`
			}
			if json.Unmarshal(ev.params, &detached) == nil {
				b.frameGone(w, detached.FrameID)
				b.pages <- pageEvent{session: session, frame: detached.FrameID}
			}
		}
	}
}

// attachChild sets up a target that attached to one of w's sessions,
// held until it runs and named as every target is (agent.go): a frame of
// another process is intercepted as the
// window's frames are; a dedicated worker needs nothing, since its
// requests are paused on its frame's session; every other target's
// requests for the reserved origin are failed. Its session is served from
// before the first step, so whatever a step that took pauses is answered
// though a later step fail; what no step pauses fails inside Chrome.
func (b *browser) attachChild(w *window, session, kind, target string) {
	ctx, cancel := context.WithTimeout(context.Background(), b.attachWait)
	defer cancel()
	// A service worker answers its network's commands only once it runs,
	// so it is named after it is let run, and one that cannot be named
	// then, as one that has ended cannot, runs as the shell names it: the
	// one limit. Every other target is named before it runs, and one
	// Chrome refuses to name, or does not name within the bound, is not let
	// run: a window it opened is closed, and the window's next action says
	// so. A window it opened whose run is refused is closed too.
	if kind != "service_worker" {
		if err := b.name(ctx, session, kind); err != nil {
			b.refused(w, kind, target)
			return
		}
	}
	switch kind {
	case "worker":
	case "iframe":
		go b.serveSession(w, session, sessionFrame, b.c.watch(session, intercepted))
		_ = b.interceptOn(ctx, session)
	default:
		go b.serveSession(w, session, sessionForeign, b.c.watch(session, intercepted))
		_ = b.c.call(ctx, session, "Fetch.enable", fetchPatterns, nil)
	}
	if err := b.c.call(ctx, session, "Runtime.runIfWaitingForDebugger", nil, nil); err != nil && kind == "page" {
		b.closeTarget(target)
		return
	}
	if kind == "service_worker" {
		if err := b.name(ctx, session, kind); err != nil {
			fmt.Fprintf(b.log, "cyfr-browser: a service worker of window %s was not named once it ran: %v\n", w.name, err)
		}
	}
}

// browserTargets are what the browser's own attachment holds at their
// start: a window a page opens, which Chrome attaches to no session of its
// opener's, and a shared worker, which belongs to no page. It holds every
// window, the driver's own among them, so each is let run (attachedToBrowser).
var browserTargets = map[string]any{"autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true,
	"filter": []map[string]any{{"type": "page"}, {"type": "shared_worker"}}}

// attachedToBrowser sets up a target the browser's attachment holds, within
// the attachment's bound; none stays held. A window a page opened belongs
// to its opener's window, or to the window the window that opened it
// belongs to, and is set up as another of that window's targets
// (attachChild): named before it runs, its reserved origin's requests
// failed, and closed when Chrome refuses to name or run it. One whose
// opener is no window of the driver's, or is gone, is closed. A shared
// worker is named and let run, and closed when Chrome refuses either,
// which the driver's log says: its pages read the worker's error and go
// on. A window with no opener is the driver's own, named on its own
// session (browser.go): it is let run, and closed when Chrome refuses.
func (b *browser) attachedToBrowser(params json.RawMessage) {
	var attached struct {
		SessionID  string `json:"sessionId"`
		Waiting    bool   `json:"waitingForDebugger"`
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
	var opener *window
	if info.Type == "page" && info.OpenerID != "" {
		b.mu.Lock()
		if opener = b.opened[info.OpenerID]; opener == nil {
			for _, w := range b.windows {
				if made(w) && w.target == info.OpenerID {
					opener = w
				}
			}
		}
		if opener != nil {
			b.opened[info.TargetID] = opener
		}
		b.mu.Unlock()
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), b.attachWait)
		defer cancel()
		run := func() {
			if err := b.c.call(ctx, session, "Runtime.runIfWaitingForDebugger", nil, nil); err != nil {
				fmt.Fprintf(b.log, "cyfr-browser: a %s was not let run, so it was closed: %v\n", info.Type, err)
				b.closeTarget(info.TargetID)
			}
		}
		switch {
		case info.Type == "page" && info.OpenerID != "" && opener == nil:
			b.closeTarget(info.TargetID)
		case opener != nil:
			b.attachChild(opener, session, "page", info.TargetID)
		case info.Type == "shared_worker":
			if err := b.name(ctx, session, info.Type); err != nil {
				fmt.Fprintf(b.log, "cyfr-browser: a shared worker was not named, so it was closed: %v\n", err)
				b.closeTarget(info.TargetID)
				return
			}
			run()
		case attached.Waiting:
			run()
		}
	}()
}

// errUnnamed answers the action of a window one of whose targets Chrome
// refused to name as the browser it is.
var errUnnamed = &failure{"unnamed", "The browser could not name a frame, worker or window of this page as the browser it is, so it did not let it run."}

// refused marks w unnamed for a target Chrome refused to name, and closes
// it when it is a window, which can be closed apart from its opener.
func (b *browser) refused(w *window, kind, target string) {
	w.mu.Lock()
	w.unnamed = true
	w.mu.Unlock()
	if kind == "page" {
		b.closeTarget(target)
	}
}

// closeTarget closes target, by a bound of its own, so a close that follows
// a lapsed one is still sent, and forgets it as a window a page opened.
func (b *browser) closeTarget(target string) {
	b.mu.Lock()
	delete(b.opened, target)
	b.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), closeWait)
	defer cancel()
	_ = b.c.call(ctx, "", "Target.closeTarget", map[string]any{"targetId": target}, nil)
}

// closeOpened closes every window opened from window w, and from those,
// and forgets them.
func (b *browser) closeOpened(w *window) {
	b.mu.Lock()
	var targets []string
	for target, opener := range b.opened {
		if opener == w {
			targets = append(targets, target)
		}
	}
	b.mu.Unlock()
	for _, target := range targets {
		b.closeTarget(target)
	}
}

type pausedRequest struct {
	RequestID string `json:"requestId"`
	Request   struct {
		URL             string            `json:"url"`
		Method          string            `json:"method"`
		Headers         map[string]string `json:"headers"`
		PostData        string            `json:"postData"`
		HasPostData     bool              `json:"hasPostData"`
		PostDataEntries []struct {
			Bytes *string `json:"bytes"`
		} `json:"postDataEntries"`
	} `json:"request"`
	FrameID      string `json:"frameId"`
	NetworkID    string `json:"networkId"`
	ResourceType string `json:"resourceType"`
}

// callTypes are the requests a call can be: what a document's script
// fetches. Chrome names such a request's frame as the frame of the
// document that made it, where a navigation's, a form's among them, is the
// frame it loads into.
var callTypes = map[string]bool{"Fetch": true, "XHR": true}

// paused answers one request for the reserved origin: the main frame's
// navigation from the put shown or the window's, a GET or HEAD from the
// put of the document that made it (docs.go), a call to the host when it
// is admitted, anything else as nothing is there. A window with no put,
// and a session that is not one of its frames', is answered nothing.
func (b *browser) paused(w *window, session, kind string, params json.RawMessage) {
	var p pausedRequest
	if json.Unmarshal(params, &p) != nil || p.RequestID == "" {
		return
	}
	u, err := url.Parse(p.Request.URL)
	if kind == sessionForeign || err != nil || u.Scheme+"://"+u.Host != reservedOrigin {
		go b.failPaused(session, p.RequestID)
		return
	}
	navigation := kind == sessionPage && p.ResourceType == "Document" && p.Request.Method == "GET" && p.FrameID == w.frame
	switch op := callOf(u); {
	case navigation:
		go b.answerFile(waiter{session: session, request: p.RequestID, path: u.Path}, w.serving(p.NetworkID, u.Path))
	case p.Request.Method == "GET" || p.Request.Method == "HEAD":
		b.hold(w, waiter{session: session, request: p.RequestID, path: u.Path, head: p.Request.Method == "HEAD",
			navigation: p.ResourceType == "Document", network: p.NetworkID, frame: p.FrameID})
	case p.Request.Method == "POST" && op != "" && callTypes[p.ResourceType]:
		if length, err := strconv.ParseInt(header(p.Request.Headers, "Content-Length"), 10, 64); err == nil && length > maxCallBody {
			go b.answerPaused(session, p.RequestID, 413, nil, nil)
			return
		}
		b.hold(w, waiter{session: session, request: p.RequestID, path: u.Path, network: p.NetworkID, frame: p.FrameID,
			call: &callArgs{op: op, paused: p}})
	default:
		if pt, _ := w.current(); pt == nil {
			go b.failPaused(session, p.RequestID)
		} else {
			go b.answerPaused(session, p.RequestID, 404, nil, nil)
		}
	}
}

// postBody is a paused POST's body, from the bytes the pause carries, else
// its text, else from Chrome; false when Chrome gives none.
func (b *browser) postBody(session string, p pausedRequest) ([]byte, bool) {
	var body []byte
	for _, entry := range p.Request.PostDataEntries {
		part, err := base64.StdEncoding.DecodeString(deref(entry.Bytes))
		if entry.Bytes == nil || err != nil {
			body = nil
			break
		}
		body = append(body, part...)
	}
	switch {
	case body != nil:
		return body, true
	case p.Request.PostData != "":
		return []byte(p.Request.PostData), true
	case !p.Request.HasPostData:
		return nil, true
	}
	ctx, cancel := context.WithTimeout(context.Background(), opWait)
	defer cancel()
	var data struct {
		PostData      string `json:"postData"`
		Base64Encoded bool   `json:"base64Encoded"`
	}
	if b.c.call(ctx, session, "Network.getRequestPostData", map[string]any{"requestId": p.NetworkID}, &data) != nil {
		return nil, false
	}
	if !data.Base64Encoded {
		return []byte(data.PostData), true
	}
	decoded, err := base64.StdEncoding.DecodeString(data.PostData)
	return decoded, err == nil
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

// answerPaused fulfils a paused request; one Chrome refuses, as it does a
// status it does not take, is failed, so none is left paused.
func (b *browser) answerPaused(session, request string, status int, headers map[string]string, body []byte) {
	ctx, cancel := context.WithTimeout(context.Background(), opWait)
	defer cancel()
	list := make([]map[string]string, 0, len(headers))
	for name, value := range headers {
		list = append(list, map[string]string{"name": name, "value": value})
	}
	params := map[string]any{"requestId": request, "responseCode": status, "responseHeaders": list,
		"body": base64.StdEncoding.EncodeToString(body)}
	if err := b.c.call(ctx, session, "Fetch.fulfillRequest", params, nil); err != nil && ctx.Err() == nil {
		_ = b.c.call(ctx, session, "Fetch.failRequest", map[string]any{"requestId": request, "errorReason": "Failed"}, nil)
	}
}

// failPaused answers a paused request nothing.
func (b *browser) failPaused(session, request string) {
	ctx, cancel := context.WithTimeout(context.Background(), opWait)
	defer cancel()
	_ = b.c.call(ctx, session, "Fetch.failRequest", map[string]any{"requestId": request, "errorReason": "BlockedByClient"}, nil)
}

// pageEvent goes from the windows to the serve loop: a call to pass up,
// or the end of the calls it names, every call of win, or of session, or
// of session's frame.
type pageEvent struct {
	call           *heldCall
	win            *window
	session, frame string
}

// heldCall is a page's call, its request paused until the host answers;
// put is the id of the put it was admitted by, the one its document
// belongs to, and loader that document, in frame, which the window showed
// at generation gen. handed closes once what was last handed to the
// document, an event of the call's run or its answer, has been handed;
// it is touched only on the serve loop's goroutine.
type heldCall struct {
	win                     *window
	gen, put                int64
	session, request, frame string
	loader                  string
	op                      string
	body                    []byte
	handed                  chan struct{}
}

type callMessage struct {
	T    string `json:"t"`
	ID   int64  `json:"id"`
	Win  string `json:"win"`
	Put  int64  `json:"put"`
	Op   string `json:"op"`
	Body string `json:"body"`
}

type callendMessage struct {
	T  string `json:"t"`
	ID int64  `json:"id"`
}

// calls holds the calls passed up, on the serve loop's goroutine, by the
// driver's own numbers.
type calls struct {
	b    *browser
	s    *slot
	next int64
	held map[int64]*heldCall
}

func newCalls(b *browser, s *slot) *calls {
	return &calls{b: b, s: s, held: map[int64]*heldCall{}}
}

// take passes a call up, naming its put, its body's bytes in base64, or
// gives up the calls an end names. A call whose window has shown another
// page since it was admitted is given up at once: that window's end has
// gone by.
func (cl *calls) take(e pageEvent) error {
	if c := e.call; c != nil {
		if _, gen := c.win.current(); gen != c.gen {
			go cl.b.failPaused(c.session, c.request)
			return nil
		}
		cl.next++
		cl.held[cl.next] = c
		body := base64.StdEncoding.EncodeToString(c.body)
		c.body = nil
		return cl.s.write(callMessage{T: "call", ID: cl.next, Win: c.win.name, Put: c.put, Op: c.op, Body: body})
	}
	for id, c := range cl.held {
		if (e.win != nil && c.win == e.win) || (e.session != "" && c.session == e.session && (e.frame == "" || c.frame == e.frame)) {
			delete(cl.held, id)
			go cl.b.failPaused(c.session, c.request)
			if err := cl.s.write(callendMessage{T: "callend", ID: id}); err != nil {
				return err
			}
		}
	}
	return nil
}

// answer fulfils call id with the host's answer, once every event the
// host sent before it has been handed to the call's document; an answer
// for a call no longer held is passed over.
func (cl *calls) answer(id int64, status int, body string) {
	c := cl.held[id]
	if c == nil {
		return
	}
	delete(cl.held, id)
	c.then(func() {
		cl.b.answerPaused(c.session, c.request, status, map[string]string{"Content-Type": "application/json"}, []byte(body))
	})
}

// The DOM event a page's document hears an event of its call's run as,
// dispatched on its window from an isolated world of the driver's own in
// that document's frame: the world shares the document's DOM, so the
// page's listeners hear the event, and none of its scripts' objects, so
// nothing the page defined stands in for the dispatch itself.
const (
	pageEventType = "cyfr:event"
	eventWorld    = "cyfr-events"
	dispatchEvent = `function(type, detail) { window.dispatchEvent(new CustomEvent(type, {detail: detail})) }`
)

// event hands one event of call id's run to the document that made the
// call, under the page's token ev, once whatever was handed to it before
// has been; an event of a call no longer held, answered or given up, is
// passed over.
func (cl *calls) event(id int64, ev string, event json.RawMessage) {
	c := cl.held[id]
	if c == nil {
		return
	}
	detail, err := json.Marshal(struct {
		Ev    string          `json:"ev"`
		Event json.RawMessage `json:"event"`
	}{ev, event})
	if err != nil {
		return
	}
	c.then(func() { cl.b.dispatch(c, string(detail)) })
}

// then runs f once what was handed to c's document before it has been: so
// the events of its run arrive in the order the host sent them, and every
// one before the answer that follows it.
func (c *heldCall) then(f func()) {
	before, handed := c.handed, make(chan struct{})
	c.handed = handed
	go func() {
		if before != nil {
			<-before
		}
		f()
		close(handed)
	}()
}

// dispatch dispatches detail as the page's event on the window of the
// document that made call c, and on no other: while c's window still shows
// the page it showed at the call's admission (its generation) and c's frame
// still shows that document (its loader); a frame that has gone, or shows
// another document, is handed nothing.
func (b *browser) dispatch(c *heldCall, detail string) {
	w := c.win
	w.mu.Lock()
	stands := w.gen == c.gen && c.loader != "" && w.docs.current[c.frame] == c.loader
	w.mu.Unlock()
	if !stands {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), opWait)
	defer cancel()
	var world struct {
		ExecutionContextID int64 `json:"executionContextId"`
	}
	if b.c.call(ctx, c.session, "Page.createIsolatedWorld", map[string]any{"frameId": c.frame, "worldName": eventWorld}, &world) != nil {
		return
	}
	_ = b.c.call(ctx, c.session, "Runtime.callFunctionOn", map[string]any{"functionDeclaration": dispatchEvent,
		"executionContextId": world.ExecutionContextID, "arguments": []map[string]any{{"value": pageEventType}, {"value": detail}}}, nil)
}
