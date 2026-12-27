// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"bytes"
	"cmp"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"maps"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/codex/internal/disk"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/setup"
)

// Listen is the shell's one listener: literal loopback, never a name, so
// no other host's resolution reaches it. Prism's Lock posts to it, and its
// Confirm on this device and its Approve of a passkey a browser asks for
// open /confirm?ref= and /passkey?ref= in a window of their own
// (tests/fixtures/device_unlock.json, exchange.shell).
const Listen = "127.0.0.1:7340"

// Origin is the shell's own pages' origin.
const Origin = "http://" + Listen

// Server serves the shell's pages to this box's screen, the CYFR app.
//
// Every request must name the listener exactly as its Host (a DNS
// rebinding names another), and every POST must come from the shell's own
// pages' Origin, or for Lock from the home's own Prism Origin, with a form
// body. A top-level navigation only opens a page: GET /confirm?ref= reads
// that confirmation from the home over the channel and draws it, and GET
// /passkey?ref= reads that passkey request the same way and draws it with
// the code this shell derives from its key, both of which authorize
// nothing. No GET changes anything by itself; one draws a page that asks
// for a change: GET /confirm?ref=&one=1, for a record the home says is this
// device's own press on a change CYFR ships (oneStep), draws a page whose
// script posts its own Confirm, which asks the system's prompt, naming the
// change, and signs nothing until that prompt is answered. Every page is
// no-store under a policy that runs no script but the fixed ones below,
// loads nothing, submits forms only here and to the home, is framed by
// nothing and sends no referrer to another origin. The shell signs
// nothing a page sends: it signs only the challenges it fetched itself,
// after the PIN or the system's prompt.
//
// Host and Origin stop only web pages: any program on this machine can
// send both. What acts as the person, a ticket and the recovery code, goes
// only to the page that typed the PIN: the answer to a POST whose PIN
// opens the key (/setup, /create, /unlock) is a page carrying the proof
// that opening issued, which keepScript keeps in sessionStorage, private
// to this origin, port included, and puts in every form's proof field.
// So does what acts with what the shell holds for that page, the held key
// and an account's recovery key, its claim, its acceptance and its name:
// /saved and /name pass through Shell.asPage, and /enroll opens a first
// connection with a held key only for the proof, each checked under the
// shell's one lock where it acts. A typed recovery code is the account's
// own authority only when it derives the recovery key the pending
// attempt's genesis was made with: /resume checks that before it sends
// anything, and only then issues the proof. A drawn confirmation's
// preview goes only to the request naming its reference (GET /confirm,
// /confirm/decide), and a drawn passkey request's code likewise (GET
// /passkey, /passkey/decide), never to a plain read: the window Prism
// opens holds no proof.
// Never a cookie: 127.0.0.1's cookies go to every port on it, so another
// local listener would collect and replay one. A setup's passphrase, the
// secret-to-be on a machine without a chip, is shown only in the answer to
// the request that drew it (/passphrase, or a setup whose chip could not
// keep the PIN): a page read later shows none, so another local program
// learns none it could unlock with.
//
// On a box's screen a request is one of two kinds, the Lock apart. A page
// that shows only what the shell knows never waits: GET /, and /confirm
// and /passkey on a locked device. Every other is an action, bounded by
// its own deadline and cut short by a lock: so is a page whose content is
// CYFR's own record (/confirm and /passkey on an unlocked one), and the
// recovery code's POST.
type Server struct {
	Shell *Shell
	// Reachable is nil once the home answers now, and otherwise why not,
	// set for a box's screen. It is part of what the shell knows, so no
	// page waits for it: each shows what the last reading of it said,
	// "starting" until one said yes, or the sentence of a refusal waiting
	// does not cure (Unbound.Lasting), and starts the next (read) under
	// Work, whose end ends it.
	Reachable func(context.Context) error
	// Work is everything the pages begin for the CYFR of a folder on this
	// computer: each request's context ends with it, and each reading
	// begins under it. ServeOn makes one from its ctx where it is nil.
	Work *Work
	// Lock is what Prism's Lock does; nil locks the Shell. The CYFR app
	// locks its account with it.
	Lock func(why string)

	lastMu sync.Mutex
	// answered is what the last finished reading said, lasting its
	// lasting refusal's sentence, silent whether the link said CYFR does
	// not answer this computer (link.ErrNotLetIn), and reading whether one
	// is in flight, the one at a time.
	answered, silent, reading bool
	lasting                   string
}

// read starts the next reading, unless one is in flight, and answers what
// the last one said. A page that makes an account has the account
// service's terms read in it first, so that a first form shows them. A
// reading of a shell with no Reachable asks CYFR itself (answers), and one
// that finds CYFR answering clears the sentence of the lock its going
// away made before the reading began (reached).
func (srv *Server) read(page Page) (answered, silent bool, lasting string) {
	srv.lastMu.Lock()
	defer srv.lastMu.Unlock()
	if srv.reading {
		return srv.answered, srv.silent, srv.lasting
	}
	// A Server with no Work (the app's for a CYFR elsewhere) has nothing
	// that ends its pages: its reading, bounded by its own deadlines,
	// begins at once.
	work := context.Background()
	if srv.Work != nil {
		work = srv.Work.Context()
	}
	mark := srv.Shell.shown.Load().unreached
	reading := func() {
		if page == PageSetup || page == PageEnroll {
			ctx, cancel := context.WithTimeout(work, termsWithin)
			srv.Shell.readTerms(ctx)
			cancel()
		}
		var err error
		if srv.Reachable != nil {
			err = srv.Reachable(work)
		} else {
			err = srv.Shell.answers(work)
		}
		if err == nil && mark != 0 {
			srv.Shell.reached(work, mark)
		}
		var unbound *Unbound
		why := ""
		if errors.As(err, &unbound) && unbound.Lasting {
			why = unbound.Sentence
		}
		srv.lastMu.Lock()
		srv.answered, srv.silent, srv.lasting, srv.reading = err == nil, errors.Is(err, link.ErrNotLetIn), why, false
		srv.lastMu.Unlock()
	}
	// After the Work ended no reading begins, and the pages show the last.
	begin := func() error { go reading(); return nil }
	if srv.Work == nil {
		srv.reading = begin() == nil
	} else if srv.Work.Start(work, begin) == nil {
		srv.reading = true
	}
	return srv.answered, srv.silent, srv.lasting
}

// termsWithin bounds one reading of the account service's terms.
const termsWithin = 3 * time.Second

// The eight scripts the pages run, each allowed by its hash alone:
// printing the recovery code, copying this computer's request, closing a
// confirmation's window once answered (at once, once it was confirmed),
// sending a confirmation's one step its own Confirm, keeping the proof: kept from the
// answer that hands it over, put in every form, then on to the ticket that
// answer carries, or the recovery page's code fetched by a POST with it;
// showing an unlock under way, its press taking no other and the last
// refusal gone; and, on the app's sign-in, "Signing you in" in place of
// the page as a form that waits is sent, the form kept in the page, hidden,
// since a form taken out of its page sends nothing, and what was typed in
// its secret fields emptied once the form has read it.
const (
	printScript   = `document.getElementById("print").addEventListener("click",()=>print())`
	copyScript    = `const c=document.getElementById("copy");c.addEventListener("click",()=>navigator.clipboard.writeText(document.getElementById("request").textContent).then(()=>{c.textContent="Copied"},()=>{c.textContent="Select the request and copy it"}))`
	closeScript   = `setTimeout(()=>window.close(),4000)`
	nowScript     = `window.close()`
	oneScript     = `document.getElementById("one").submit()`
	unlockScript  = `const u=document.getElementById("unlock");u.addEventListener("submit",()=>{for(const n of document.querySelectorAll(".notice"))n.remove();const b=u.querySelector("button");b.disabled=true;b.textContent="Unlocking\u2026"})`
	signingScript = `const t=document.getElementById("signing");if(t)for(const f of document.querySelectorAll("form[data-signing]")){f.addEventListener("submit",()=>{const m=document.querySelector("main");for(const e of m.children)e.hidden=true;m.append(t.content.cloneNode(true))});f.addEventListener("formdata",()=>{for(const i of f.querySelectorAll("input[type=password]"))i.value=""})}`
	keepScript    = `const m=document.querySelector("main").dataset,s=sessionStorage;if(m.proof)s.setItem("proof",m.proof);const p=s.getItem("proof")||"";for(const e of document.getElementsByName("proof"))e.value=p;const r=document.getElementById("reveal");if(m.to)location.replace(m.to);else if(p&&r)r.submit()`
)

// markdownScript is the account pages' reading of the terms, a copy of
// apps/cyfr/assets/account/markdown.js (desktop/test/terms.test.mjs holds
// it to that file), and drawTerms draws a page's terms with it. It is a
// copy because go:embed reads this module's files alone, and moving the
// original here would change the account pages' built bundle, which the
// account service carries byte for byte.
var (
	//go:embed markdown.js
	markdownScript string
	//go:embed terms.js
	drawTerms string

	termsScript = markdownScript + drawTerms
)

func hash(s string) string {
	sum := sha256.Sum256([]byte(s))
	return "'sha256-" + base64.StdEncoding.EncodeToString(sum[:]) + "'"
}

func (srv *Server) policy() string {
	return "default-src 'none'; script-src " + hash(printScript) + " " + hash(copyScript) + " " + hash(closeScript) + " " + hash(nowScript) + " " + hash(oneScript) + " " + hash(keepScript) + " " + hash(unlockScript) + " " + hash(signingScript) + " " + hash(termsScript) +
		"; style-src " + hash(srv.Shell.cfg.Style) + "; img-src data:; form-action 'self' " + srv.homeOrigin() +
		"; frame-ancestors 'none'; base-uri 'none'"
}

func (srv *Server) homeOrigin() string {
	u, err := url.Parse(srv.Shell.cfg.Address)
	if err != nil || u.Host == "" {
		return ""
	}
	return u.Scheme + "://" + u.Host
}

// ServeHTTP admits a request by its Host, method and Origin, then serves
// its page.
func (srv *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if srv.Work != nil {
		ctx, stop := srv.Work.Join(r.Context())
		defer stop()
		r = r.WithContext(ctx)
	}
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	// same-origin, not no-referrer: under no-referrer the engine sends the
	// pages' own form POSTs with Origin: null, which the shell refuses; under
	// same-origin no referrer reaches the home, the ticket's redirect
	// included, and the pages' POSTs keep their Origin.
	h.Set("Referrer-Policy", "same-origin")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Content-Security-Policy", srv.policy())
	if r.Host != Listen {
		http.Error(w, "not this shell's address", http.StatusMisdirectedRequest)
		return
	}
	if read, ok := reads[r.URL.Path]; ok && r.Method == http.MethodGet {
		read(srv, w, r)
		return
	}
	action, ok := actions[r.URL.Path]
	if !ok || r.Method != http.MethodPost {
		http.NotFound(w, r)
		return
	}
	origin := r.Header.Get("Origin")
	if origin != Origin && !(action.prism && origin == srv.homeOrigin() && origin != "") {
		http.Error(w, "not from this device's pages", http.StatusForbidden)
		return
	}
	if action.signIn && srv.Shell.cfg.SignIn == nil {
		http.NotFound(w, r)
		return
	}
	if mt := r.Header.Get("Content-Type"); !strings.HasPrefix(mt, "application/x-www-form-urlencoded") {
		http.Error(w, "a form is expected", http.StatusUnsupportedMediaType)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
	defer cancel()
	// An action begins here, before its form is read. An end of what runs
	// is none: beginning would wait for the action it is to cut short.
	if !action.cuts {
		var done func()
		ctx, done = srv.Shell.act(ctx)
		defer done()
	}
	form, err := readForm(http.MaxBytesReader(w, r.Body, formLimit))
	if err != nil {
		http.Error(w, "a form is expected", http.StatusBadRequest)
		return
	}
	defer form.erase()
	if !action.cuts && !srv.Shell.Begin(ctx) {
		srv.gaveUp(ctx, w, r)
		return
	}
	action.run(ctx, srv, w, r, form)
}

// reads are the GETs: each a page that shows only what the shell knows, an
// action, or the Lock.
var reads = map[string]func(srv *Server, w http.ResponseWriter, r *http.Request){
	"/": func(srv *Server, w http.ResponseWriter, r *http.Request) {
		v := srv.Shell.shownView()
		if in := srv.Shell.cfg.SignIn; in != nil && in.Underway != nil && in.Underway() && (v.Page == PageSetup || v.Page == PageEnroll) {
			srv.page(w, pageData{View: v, Signing: true})
			return
		}
		way := srv.wayOn(v, r.URL.Query().Get("way"))
		if way == "" && v.Again && v.Page == PageSetup {
			// The passkey's page ended without signing in: the page it was
			// begun on shows again.
			way = srv.wayOn(v, WaySignIn)
		}
		if srv.Reachable == nil && way == WayNew {
			// Reading the account service's configuration changes nothing:
			// it names the terms the page asks to be accepted. A screen's
			// page leaves it to its reading (read).
			ctx, cancel := context.WithTimeout(r.Context(), termsWithin)
			srv.Shell.readTerms(ctx)
			cancel()
			v = srv.Shell.shownView()
		}
		srv.page(w, pageData{View: v, Way: way, Reveal: true})
	},
	// Prism's Lock is a top-level navigation here, not a form post, since a
	// form from an https Prism to this plain-http loopback meets the engine's
	// insecure-form interstitial. Locking is the one GET that changes
	// anything: it is the safe direction, it ends only the sessions this
	// screen opened, and repeating it is a harmless success.
	"/lock": func(srv *Server, w http.ResponseWriter, r *http.Request) {
		srv.lock("Locked.")
		http.Redirect(w, r, "/", http.StatusSeeOther)
	},
	"/confirm": func(srv *Server, w http.ResponseWriter, r *http.Request) {
		if !srv.Shell.Unlocked() {
			srv.pageLocked(w, unlockToConfirm)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		ctx, done := srv.Shell.act(ctx)
		defer done()
		ref := r.URL.Query().Get("ref")
		gone := srv.Shell.Draw(ctx, ref)
		v, ok := srv.Shell.confirmView(ctx, ref)
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		// A change made or ended elsewhere leaves nothing to confirm: its
		// window says so and closes.
		answer := ""
		if gone {
			answer = "answered"
		}
		srv.page(w, pageData{View: v, Answer: answer, One: oneStep(r.URL.Query().Get("one"), v)})
	},
	"/passkey": func(srv *Server, w http.ResponseWriter, r *http.Request) {
		if !srv.Shell.Unlocked() {
			srv.pageLocked(w, unlockToApprove)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		ctx, done := srv.Shell.act(ctx)
		defer done()
		ref := r.URL.Query().Get("ref")
		srv.Shell.DrawPasskey(ctx, ref)
		v, ok := srv.Shell.passkeyView(ctx, ref)
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		srv.page(w, pageData{View: v})
	},
}

func (srv *Server) lock(why string) {
	if srv.Lock != nil {
		srv.Lock(why)
		return
	}
	srv.Shell.Lock(why)
}

// An action is one POST: whether Prism's own pages may send it, as they
// may its Lock alone, whether it is of the app's sign-in alone (SignIn),
// whether it ends what runs, as Prism's Lock and the sign-in's Back do, and
// so begins no action, which would wait for the one it is to cut short, and
// what it does.
type action struct {
	prism  bool
	signIn bool
	cuts   bool
	run    func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form)
}

var actions = map[string]action{
	"/passphrase": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.drawn(ctx, w, r, f, srv.Shell.drawPassphrase(ctx))
	}},
	// The ways in, for a person who has an @name: where the system's key
	// store keeps keys, answered with the proof their forms carry; anywhere
	// else the page that asks for a new PIN or passphrase first, whose key's
	// making issues it.
	"/ways": {signIn: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		proof := srv.Shell.waysProof(ctx)
		if stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		if proof == "" {
			http.Redirect(w, r, "/?way="+WaySignIn, http.StatusSeeOther)
			return
		}
		v, ok := srv.Shell.pageView(ctx, []byte(proof))
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		srv.page(w, pageData{View: v, Way: srv.wayOn(v, WaySignIn), Proof: proof})
	}},
	"/window": {signIn: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.Shell.window(ctx, f.get("proof"))
		srv.onward(ctx, w, r, f, "")
	}},
	// The approval's page, its QR code shown once the key is the phone's to
	// put on an account (Shell.phone).
	"/phone": {signIn: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.Shell.phone(ctx, f.get("proof"))
		v, ok := srv.Shell.pageView(ctx, nil)
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		if srv.wayOn(v, WayPhone) == "" {
			http.Redirect(w, r, "/", http.StatusSeeOther)
			return
		}
		http.Redirect(w, r, "/?way="+WayPhone, http.StatusSeeOther)
	}},
	// The recovery code typed on the sign-in page, which this request alone
	// carries: no page shows it again and no address holds it. It is erased
	// as it is read, before the account service is asked anything (Shell.code).
	"/code": {signIn: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.Shell.code(ctx, f.get("code"), f.get("proof"))
		srv.onward(ctx, w, r, f, "")
	}},
	"/return": {signIn: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		name := typedName(string(f.get("name")))
		waits := srv.Shell.returning(ctx, name, f.get("secret"))
		if waits == nil {
			srv.onward(ctx, w, r, f, "")
			return
		}
		v, ok := srv.Shell.pageView(ctx, nil)
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		v.Name, v.Kind, v.Store = name, waits.Kind, waits.ByStore()
		srv.page(w, pageData{View: v, Way: wayReturn})
	}},
	// Back ends all the pages began, as a lock does, so none of it signs
	// anybody in, gives up what they were making, and goes to the first
	// page, or to the sign-in's where the page named it: from the approval's
	// page, whose key a phone may have put on an account, a new key is made
	// there.
	"/back": {signIn: true, cuts: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.Shell.back()
		if string(f.get("way")) == WaySignIn {
			http.Redirect(w, r, "/?way="+WaySignIn, http.StatusSeeOther)
			return
		}
		http.Redirect(w, r, "/", http.StatusSeeOther)
	}},
	"/signout": {signIn: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		if leave := srv.Shell.cfg.SignIn.Leave; leave != nil {
			leave()
		}
		http.Redirect(w, r, "/", http.StatusSeeOther)
	}},
	"/setup": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		proof, drawn, named := srv.Shell.setup(ctx, string(f.get("name")), srv.accepted(f), f.get("secret"), f.get("again"))
		switch {
		case drawn != "":
			srv.drawn(ctx, w, r, f, drawn)
		case named:
			srv.named(ctx, w, r, f)
		default:
			srv.onward(ctx, w, r, f, proof)
		}
	}},
	"/make": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		proof, drawn := srv.Shell.makeKey(ctx, f.get("secret"), f.get("again"))
		if drawn != "" {
			srv.drawn(ctx, w, r, f, drawn)
			return
		}
		srv.onward(ctx, w, r, f, proof)
	}},
	"/create": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		proof, named := srv.Shell.createOpened(ctx, string(f.get("name")), srv.accepted(f), f.get("secret"))
		if named {
			srv.named(ctx, w, r, f)
			return
		}
		srv.onward(ctx, w, r, f, proof)
	}},
	"/enroll": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.Shell.enrollByPage(ctx, string(f.get("name")), enrollWait, f.get("proof"))
		srv.onward(ctx, w, r, f, "")
	}},
	"/saved": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		accepted := srv.accepted(f)
		srv.Shell.asPage(ctx, f.get("proof"), func(ctx context.Context) { srv.Shell.saved(ctx, accepted) })
		srv.onward(ctx, w, r, f, "")
	}},
	"/resume": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.onward(ctx, w, r, f, srv.Shell.resumeByPage(ctx, string(f.get("code"))))
	}},
	// The account's log is read before the key is opened: a key the log
	// no longer lists shows its code again, and
	// the PIN typed is erased unused.
	"/unlock": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.Shell.CheckListed(ctx)
		proof := ""
		if v, ok := srv.Shell.pageView(ctx, nil); ok && v.Page == PageLocked && v.Notice == "" {
			proof = srv.Shell.unlock(ctx, f.get("secret"))
		}
		srv.onward(ctx, w, r, f, proof)
	}},
	"/name": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.Shell.asPage(ctx, f.get("proof"), func(ctx context.Context) { srv.Shell.rename(ctx, string(f.get("name"))) })
		srv.onward(ctx, w, r, f, "")
	}},
	"/open": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.onward(ctx, w, r, f, "")
	}},
	// The recovery page's code, for the page holding the proof; any other
	// request is shown the page without it, and with no form that would
	// ask again.
	"/recovery": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		v, ok := srv.Shell.pageView(ctx, f.get("proof"))
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		srv.page(w, pageData{View: v})
	}},
	"/lock": {prism: true, cuts: true, run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		srv.lock("Locked.")
		http.Redirect(w, r, "/", http.StatusSeeOther)
	}},
	// A confirmation the CYFR took closes its window at once, saying
	// nothing more; one still drawn (a refused PIN or prompt) is shown
	// again, and any other end says why and closes.
	"/confirm/decide": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		confirmed := srv.Shell.Decide(ctx, string(f.get("ref")), string(f.get("card")), string(f.get("decision")) == "confirm", f.get("secret"))
		v, ok := srv.Shell.confirmView(ctx, string(f.get("ref")))
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		switch {
		case confirmed:
			srv.page(w, pageData{View: v, Answer: "confirmed", One: string(f.get("one")) == "1"})
		case v.Page == PageConfirm:
			srv.page(w, pageData{View: v})
		default:
			srv.page(w, pageData{View: v, Answer: "answered"})
		}
	}},
	// A request still drawn (a wrong PIN) is shown again; a settled one
	// closes its window; any other says what happened and stays open, so
	// the person reads why nothing was added.
	"/passkey/decide": {run: func(ctx context.Context, srv *Server, w http.ResponseWriter, r *http.Request, f form) {
		ref := string(f.get("ref"))
		settled := srv.Shell.DecidePasskey(ctx, ref, string(f.get("key")), string(f.get("decision")) == "approve", f.get("secret"))
		v, ok := srv.Shell.passkeyView(ctx, ref)
		if !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		switch {
		case v.Passkey != nil:
			srv.page(w, pageData{View: v})
		case settled:
			srv.page(w, pageData{View: v, Answer: "answered"})
		default:
			srv.page(w, pageData{View: v, Answer: "ended"})
		}
	}},
}

// enrollWait is how long one press of "I approved it" waits for the
// account's log to list this box, inside a request's minute.
var enrollWait = 45 * time.Second

// accepted is the version of the terms the page showed, when the person
// ticked their acceptance.
func (srv *Server) accepted(f form) string {
	if string(f.get("accept")) != "yes" {
		return ""
	}
	terms := srv.Shell.shown.Load().terms
	if terms == nil {
		return ""
	}
	return terms.Version
}

// drawn answers the page that takes the passphrase this request drew, the one
// answer that shows it, or the first page, when it drew none.
func (srv *Server) drawn(ctx context.Context, w http.ResponseWriter, r *http.Request, f form, passphrase string) {
	v, ok := srv.Shell.pageView(ctx, nil)
	if !ok || stale(ctx) {
		srv.gaveUp(ctx, w, r)
		return
	}
	if passphrase == "" {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	if v.Page != PageSetup {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	v.Passphrase = passphrase
	srv.asking(w, v, cmp.Or(srv.wayOn(v, string(f.get("way"))), WayNew), f)
}

// named answers the page that asks for the PIN or the passphrase of the
// person who has just given their name, or gave one that did not serve.
func (srv *Server) named(ctx context.Context, w http.ResponseWriter, r *http.Request, f form) {
	v, ok := srv.Shell.pageView(ctx, nil)
	if !ok || stale(ctx) {
		srv.gaveUp(ctx, w, r)
		return
	}
	srv.asking(w, v, WayNew, f)
}

// asking is way's page that takes a PIN or a passphrase, which is the second
// of getting a name: its forms carry the first one's on.
func (srv *Server) asking(w http.ResponseWriter, v View, way string, f form) {
	srv.page(w, pageData{View: v, Way: way, Named: way == WayNew, Accepted: srv.accepted(f) != ""})
}

// wayOn is way where the page v has a page of its own for it, "" where it has
// none: the app's sign-in for getting a name and for signing in, whose page
// asks the new PIN or passphrase first where nothing is kept under the
// system's key store, and, once that made the key, shows the ways in at the
// first page, the approval of another device at a page of its own; a
// device's setup for getting a name and for adding it to an account; and a
// device waiting to be added, for getting a name in its place.
func (srv *Server) wayOn(v View, way string) string {
	app := srv.Shell.cfg.SignIn != nil
	var has bool
	switch {
	case v.Page == PageEnroll:
		has = way == WayNew && !app || way == WayPhone && app && v.Phone
	case v.Page != PageSetup || srv.Shell.cfg.KeyElsewhere != "":
	case way == WayNew:
		has = true
	case way == WayPhone:
		has = !app && !v.Store
	case way == WaySignIn:
		has = app
	}
	if !has {
		return ""
	}
	return way
}

// onward is where a page goes after its action. Once the box is unlocked
// and set up, a request carrying the current proof goes into Prism through
// the home's ticket. An action whose PIN just opened the key (fresh, its
// proof) answers a page that hands the proof over, with the ticket when
// one was issued and the recovery code when one is shown. Anything else
// goes back to the shell's page, which says what happened.
func (srv *Server) onward(ctx context.Context, w http.ResponseWriter, r *http.Request, f form, fresh string) {
	proof := f.get("proof")
	if fresh != "" {
		proof = []byte(fresh)
	}
	v, ok := srv.Shell.pageView(ctx, proof)
	if !ok {
		srv.gaveUp(ctx, w, r)
		return
	}
	to := ""
	if v.Page == PageUnlocked {
		ticket, err := srv.Shell.Ticket(ctx, proof)
		if stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		switch {
		case err == nil && fresh == "":
			// The ticket travels in the fragment of a redirect: no request
			// carries it, and the same-origin policy keeps this page's
			// address out of the home's.
			w.Header().Set("Location", ticket)
			w.WriteHeader(http.StatusSeeOther)
			return
		case err == nil:
			to = ticket
		case errors.Is(err, errNotTaken):
			srv.gaveUp(ctx, w, r)
			return
		case errors.Is(err, errNoProof):
			srv.Shell.tell(ctx, "Only the page this device was unlocked on opens CYFR: lock it, then unlock it here.", nil)
		default:
			srv.Shell.tell(ctx, srv.Shell.sentence(err), nil)
		}
	}
	if fresh != "" {
		if v, ok = srv.Shell.pageView(ctx, proof); !ok || stale(ctx) {
			srv.gaveUp(ctx, w, r)
			return
		}
		srv.page(w, pageData{View: v, Proof: fresh, To: to})
		return
	}
	if way := srv.wayOn(v, string(f.get("way"))); way != "" && v.Notice != "" {
		// What it says is shown on the page it was said of.
		http.Redirect(w, r, "/?way="+way, http.StatusSeeOther)
		return
	}
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

// stillBusy is told of a wait for the shell that outlasted its action's
// time before that action's work began (waitedOut), and of nothing else.
const stillBusy = "This device did not get to that in time, because it was busy with what was asked before. Try again in a moment."

// gaveUp answers an action that could not go on. Only that wait is told
// here. Any other goes back to the shell's page, which says what the
// action's own failure said, and of one begun before a lock nothing.
func (srv *Server) gaveUp(ctx context.Context, w http.ResponseWriter, r *http.Request) {
	if stale(ctx) || !waitedOut(ctx) {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	v := srv.Shell.shownView()
	v.Notice = stillBusy
	srv.page(w, pageData{View: v})
}

// pageLocked is what a locked device shows where it is asked to confirm or
// approve: only what the shell knows, so it fetches nothing and never waits.
func (srv *Server) pageLocked(w http.ResponseWriter, why string) {
	v := srv.Shell.shownView()
	v.Notice = why
	srv.page(w, pageData{View: v})
}

type pageData struct {
	View
	// Style is the pages' style (Config.Style), SignIn the app's sign-in
	// (Config.SignIn), and Way which of the pages of a way in shows, "" the
	// first. Named is the page after a name was given, and Accepted whether
	// the terms were accepted with it.
	Style           template.CSS
	SignIn          *SignIn
	Way             string
	Named, Accepted bool
	Waiting         bool
	// Lasting is why the home cannot answer until the person acts, said
	// in place of "starting".
	Lasting string
	// Unwatched is why the device may not be unlocked now.
	Unwatched string
	// Unreached is a lock page waiting for CYFR to answer again, and
	// Silent one that shows this computer's request beside that.
	Unreached, Silent bool
	// Reread is when and where the window of a drawn confirmation reads it
	// again, as a refresh says it: once it waited confirmWindow, past which
	// its answer signs nothing (Shell.Decide).
	Reread string
	// Links is whether the pages may link out of CYFR: not on a box's
	// screen, which has no browser of the person's.
	Links bool
	// KeyElsewhere is Config.KeyElsewhere on the setup page of a shell
	// that may not make the key: it offers no way to make one.
	KeyElsewhere string
	Answer       string
	Warn         []string
	QR           template.HTML
	Digits       bool
	Print        template.JS
	Copy         template.JS
	Close        template.JS
	Keep         template.JS
	Unlocking    template.JS
	Fields       []Fact
	// One is a confirmation's one step: the page Prism opened for a change
	// this device's own press asked for, which the CYFR's record says is a
	// change CYFR ships, on a device whose key the system's store opens.
	// It shows nothing a person reads and sends its own Confirm, so the
	// system's prompt, naming the change, is the one step; the app keeps
	// its window hidden by its title (oneTitle).
	One       bool
	OneScript template.JS
	Now       template.JS
	// Proof is the proof this answer hands its page, To the ticket's
	// address it goes on to, and Reveal whether a recovery page without its
	// code asks for it with the proof the page keeps.
	Proof  string
	To     string
	Reveal bool
	// Signing is the app's sign-in saying it signs the person in, as the
	// passkey's page answered (SignIn.Underway).
	Signing       bool
	SigningScript template.JS
	TermsScript   template.JS
}

// Marked is whether the page is one of the ways into the app (SignIn): it
// shows the app's mark and says its notice under its heading. Every page of
// the app's sign-in can show "Signing you in" (signingScript).
func (d pageData) Marked() bool {
	return d.SignIn != nil && d.SignIn.Leave == nil && (d.Page == PageSetup || d.Page == PageEnroll)
}

// Back is where the app's sign-in page goes back to, giving up whatever the
// pages were making: the sign-in's first page from the approval's page
// (WaySignIn), "post" the first page from any other, and "" from the first
// page and while signing in.
func (d pageData) Back() string {
	switch {
	case d.SignIn == nil || d.SignIn.Leave != nil || d.Signing:
		return ""
	case d.Page == PageSetup && d.Way == "":
		return ""
	case d.Page == PageEnroll && d.Way == WayPhone:
		return WaySignIn
	}
	return "post"
}

func (srv *Server) page(w http.ResponseWriter, d pageData) {
	v := d.View
	d.Style, d.SignIn = template.CSS(srv.Shell.cfg.Style), srv.Shell.cfg.SignIn
	d.Print, d.Copy, d.Close, d.Keep, d.Unlocking = template.JS(printScript), template.JS(copyScript), template.JS(closeScript), template.JS(keepScript), template.JS(unlockScript)
	d.SigningScript, d.TermsScript = template.JS(signingScript), template.JS(termsScript)
	d.OneScript, d.Now = template.JS(oneScript), template.JS(nowScript)
	d.Digits = v.Kind == holder.KindChip || (v.Kind == "" && v.Chip && !v.Drawn)
	d.Unwatched, d.Links = srv.Shell.cfg.Unwatched(), srv.Reachable == nil
	if v.Page == PageSetup {
		d.KeyElsewhere = srv.Shell.cfg.KeyElsewhere
	}
	if srv.Reachable != nil && (v.Page == PageSetup || v.Page == PageEnroll || v.Page == PageLocked) {
		answered, _, lasting := srv.read(v.Page)
		d.Waiting = !answered && v.Page != PageEnroll
		if d.Waiting {
			d.Lasting = lasting
		}
	}
	// A lock CYFR's going away made shows no form until CYFR answers
	// again: the page asks again (refresh), and its sentence goes once a
	// reading finds CYFR answering. One reached by its link and silent may
	// have to let this computer in again, so the page shows its request.
	if v.Page == PageLocked && v.Unreached {
		_, d.Silent, _ = srv.read(v.Page)
		d.Unreached, d.Notice = true, ""
	}
	d.Warn = warnings(v.Storage)
	if srv.Shell.cfg.Warning != nil {
		if warning := srv.Shell.cfg.Warning(); warning != "" {
			d.Warn = append(d.Warn, warning)
		}
	}
	qr := v.RecoveryCode
	if v.Page == PageEnroll {
		qr = v.AddURL
	}
	if d.Silent {
		qr = v.Request
	}
	if qr != "" {
		if svg, err := setup.QRSVG(qr); err == nil {
			d.QR = template.HTML(svg)
		}
	}
	if v.Confirm != nil {
		d.Reread = fmt.Sprintf("%d;url=/confirm?ref=%s", int(confirmWindow.Seconds()), url.QueryEscape(v.Confirm.Ref))
		d.Fields = PreviewFields(v.Confirm.Preview)
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_ = pages.Execute(w, d)
}

// oneStep is whether the page for v is a confirmation's one step: asked
// for one by the address Prism opened (one=1), and so by the CYFR's stored
// record (PendingConfirm.OneStep), on a device the system's prompt
// confirms on. Anything else, a record this device cannot read among it,
// is the ordinary page, showing the stored change.
func oneStep(asked string, v View) bool {
	return asked == "1" && v.Page == PageConfirm && v.Confirm != nil && v.Confirm.OneStep && v.Store
}

// oneTitle is the title of a page the CYFR app keeps its window hidden for:
// a confirmation's one step, and its end once confirmed.
const oneTitle = "CYFR one step"

// warnings are the sentences D3 shows, one for the volumes that are not
// encrypted and one for those whose protection could not be determined;
// never a claim of encryption it did not find.
func warnings(r disk.Report) []string {
	named := map[disk.State][]string{}
	named[r.Root] = append(named[r.Root], "system disk")
	named[r.Data] = append(named[r.Data], "CYFR data volume")
	are := func(volumes []string) string {
		if len(volumes) == 1 {
			return "is"
		}
		return "are"
	}
	var out []string
	if v := named[disk.Unencrypted]; len(v) > 0 {
		out = append(out, "This device keeps data unencrypted: whoever takes it reads what is on its "+strings.Join(v, " and its ")+", which "+are(v)+" not encrypted. "+
			"Keep this device where only people you trust can reach it, or install its system again with disk encryption turned on.")
	}
	if v := named[disk.Unknown]; len(v) > 0 {
		out = append(out, "Whether this device's "+strings.Join(v, " and its ")+" "+are(v)+" encrypted could not be determined.")
	}
	return out
}

// PreviewFields is a confirmation's preview as the shell draws it under
// the change's question (PendingConfirm.Question), which names the
// change and its resource: where it was asked, then each detail as text,
// by the labels the preview carries and in their order
// (Prima.Confirmation.Preview). A detail they do not name, as in a record
// stored without labels, follows by its own name, so none goes undrawn.
func PreviewFields(preview map[string]any) []Fact {
	var fields []Fact
	athanor, _ := preview["athanor"].(string)
	home, _ := preview["home"].(string)
	switch {
	case athanor != "" && home != "":
		fields = append(fields, Fact{"In", []string{athanor + " at " + home}})
	case athanor+home != "":
		fields = append(fields, Fact{"In", []string{athanor + home}})
	}
	details, _ := preview["details"].(map[string]any)
	details = maps.Clone(details)
	labels, _ := preview["labels"].([]any)
	for _, each := range labels {
		pair, _ := each.([]any)
		if len(pair) != 2 {
			continue
		}
		name, _ := pair[0].(string)
		label, _ := pair[1].(string)
		if value, named := details[name]; named && label != "" {
			fields = append(fields, Fact{label, lines(value)})
			delete(details, name)
		}
	}
	for _, name := range slices.Sorted(maps.Keys(details)) {
		fields = append(fields, Fact{name, lines(details[name])})
	}
	return fields
}

// Fact is one fact of a change: its label, and its value a line an item, so
// an item that holds a comma never reads as two.
type Fact struct {
	Label string
	Lines []string
}

func lines(value any) []string {
	list, many := value.([]any)
	if !many {
		return []string{display(value)}
	}
	items := make([]string, len(list))
	for i, item := range list {
		items[i] = display(item)
	}
	return items
}

func display(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case nil:
		return ""
	case map[string]any:
		parts := make([]string, 0, len(x))
		for _, k := range slices.Sorted(maps.Keys(x)) {
			parts = append(parts, k+": "+display(x[k]))
		}
		return strings.Join(parts, "; ")
	case []any:
		parts := make([]string, len(x))
		for i, e := range x {
			parts[i] = display(e)
		}
		return strings.Join(parts, ", ")
	}
	raw, _ := json.Marshal(v)
	return string(raw)
}

// form is a POST body's fields as bytes, so the secret ones can be erased
// once used.
type form map[string][]byte

func (f form) get(k string) []byte { return f[k] }

func (f form) erase() {
	for _, v := range f {
		clear(v)
	}
}

// formLimit bounds a form's body.
const formLimit = 16 << 10

// readForm parses an urlencoded body into bytes, never strings, so that no
// copy of a secret this code makes outlives the request: the body is read
// into one buffer of the bound's size, which never grows, each field is
// unescaped into a buffer of its own, and the body's buffer, and every field
// read where the form is refused, is erased before it answers. What net/http
// read the body through, the connection's own buffer, it reads its next bytes
// over, and is not this code's to erase.
func readForm(r io.Reader) (form, error) {
	body := make([]byte, formLimit+1)
	defer clear(body)
	// The body ends at the reader's EOF alone: any other error, one that
	// cut it off among them (io.ErrUnexpectedEOF), refuses the form.
	n := 0
	for {
		m, err := r.Read(body[n:])
		n += m
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		if n == len(body) {
			return nil, errors.New("a form too long")
		}
	}
	f := form{}
	for pair := range bytes.SplitSeq(body[:n], []byte("&")) {
		if len(pair) == 0 {
			continue
		}
		k, v, _ := bytes.Cut(pair, []byte("="))
		key, err := unescape(k)
		if err != nil {
			f.erase()
			return nil, err
		}
		val, err := unescape(v)
		if _, dup := f[string(key)]; err == nil && dup {
			clear(val)
			err = errors.New("a field given twice")
		}
		if err != nil {
			f.erase()
			return nil, err
		}
		f[string(key)] = val
	}
	return f, nil
}

// unescape is s unescaped into a buffer of its own, which never grows and is
// erased where s is not escaped as a form's field is.
func unescape(s []byte) ([]byte, error) {
	out := make([]byte, 0, len(s))
	for i := 0; i < len(s); i++ {
		switch c := s[i]; c {
		case '+':
			out = append(out, ' ')
		case '%':
			hi, lo := -1, -1
			if i+2 < len(s) {
				hi, lo = unhex(s[i+1]), unhex(s[i+2])
			}
			if hi < 0 || lo < 0 {
				clear(out)
				return nil, errors.New("a bad escape")
			}
			out = append(out, byte(hi<<4|lo))
			i += 2
		default:
			out = append(out, c)
		}
	}
	return out, nil
}

// unhex is the value of the hexadecimal digit c, or -1.
func unhex(c byte) int {
	switch {
	case '0' <= c && c <= '9':
		return int(c - '0')
	case 'a' <= c && c <= 'f':
		return int(c - 'a' + 10)
	case 'A' <= c && c <= 'F':
		return int(c - 'A' + 10)
	}
	return -1
}

// Serve serves the pages on Listen until ctx ends.
func (srv *Server) Serve(ctx context.Context) error {
	ln, err := ListenLoopback()
	if err != nil {
		return err
	}
	return srv.ServeOn(ctx, ln)
}

// ListenLoopback takes the shell's one listener, Listen, for this process
// alone. It is what cyfr gives the commands that serve the shell.
func ListenLoopback() (net.Listener, error) { return ListenAt(Listen) }

// ListenAt takes address for this process alone: on Windows no other
// socket may bind the same address beside it (exclusiveAddress). A test
// gives those commands an address of its own with it, so that none binds
// Listen, which a CYFR app or a proof on the same machine may hold.
func ListenAt(address string) (net.Listener, error) {
	return (&net.ListenConfig{Control: exclusiveAddress}).Listen(context.Background(), "tcp4", address)
}

// ServeOn serves the pages on ln, the shell's listener, until ctx ends,
// which ends their Work (one of its own where Work is nil) before the
// listener closes.
func (srv *Server) ServeOn(ctx context.Context, ln net.Listener) error {
	if srv.Work == nil {
		srv.Work = NewWork(ctx)
	}
	hs := &http.Server{Handler: srv, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		srv.Work.End()
		sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = hs.Shutdown(sctx)
	}()
	if err := hs.Serve(ln); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
