// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"bufio"
	"cmp"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/disk"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/refusal"
	"github.com/cyfr/codex/internal/shell"
)

// Local is the CYFR set up in a folder on this computer as one reading of
// that folder names it, from the folder alone: what opens it uses that
// one reading, and Shell's client and Answers are bound to the CYFR it
// names (cmd readLocal).
type Local struct {
	// Shell is what that CYFR's own settings decide of the device's shell
	// there: its address, the client that reaches it, the account service
	// it names, its data directory and its setup capability.
	Shell shell.Config
	// Home is that CYFR's id, where the address does not tell it from
	// another that was set up there before it (shell.ClientRecord.Home).
	Home string
	// Answers is nil when that CYFR itself answers now, and otherwise why
	// it is not opened, in a sentence for the person. Asking starts
	// nothing.
	Answers func(context.Context) error
	// waits is whether the device's pages at that CYFR wait for it to
	// answer (shell.Server.Reachable), This box's on a box's screen
	// (Service.Box), rather than its open being refused while it does not:
	// the box's own CYFR starts as the box does.
	waits bool
	// Work is everything begun for that CYFR here. It has one holder from
	// the moment it is made until it is ended, with no gap: the one
	// holding a reading ends it on every way out, panics too, by a
	// deferred end, unless it handed the reading on (take). The service
	// takes it as it opens that CYFR, and ends it as it lets go of it,
	// when the CYFR is left or the service ends. A Local that begins
	// nothing has none.
	Work *shell.Work
}

// end ends what was begun for l, unless l was handed on.
func (l *Local) end() {
	if l != nil && l.Work != nil {
		l.Work.End()
	}
}

// take hands l on: its new holder ends it, and l's own end then ends
// nothing.
func (l *Local) take() *Local {
	taken := *l
	l.Work = nil
	return &taken
}

// Service is what the CYFR app's cyfr serves on the shell's listener.
//
// In the app the account is the app's (signin.go): with nobody signed in, or
// the one signed in locked, every page is the sign-in's; signed in, its key
// is open here for every CYFR in the app, and the chooser (/bootstrap/) shows
// until a CYFR is selected. Selecting one opens it under that key, with
// nothing asked, and answers main the address that signs its pages in there.
// On a box's screen (Box) the key is each CYFR's shell's to unlock: the
// chooser, then the device's pages at the CYFR selected.
//
// The chooser's requests are JSON POSTs from the chooser's own page: the
// exact Host and Origin, application/json, and the run token main put in
// the chooser's first address, which no other page and no other program
// was given. The address of the CYFR in the folder selected last in the
// list opens that CYFR (openLocal): the folder's own settings name
// its directory, so nothing is discovered (account.ServiceOf),
// and one that does not answer is named, never started. Any other CYFR's
// address is read as an https origin; its sign-in
// page names its directory (account.Discover). A CYFR of another account
// service than this one's (service) is refused, and nothing is sent there.
// Selecting sends main home, numbered, and waits for that number's
// home-ready; only then is the CYFR opened. An answer to
// any other number is none. Main lets go of one by leave.
type Service struct {
	// Token is the run token: main alone holds it, and adds it to the
	// chooser's own requests as their RunHeader.
	Token string
	// ReadToken is the rail's and the update card's: it reads the list of
	// CYFRs (rail.go) and what an update shows (update.go), and authorizes
	// nothing else.
	ReadToken string
	// Homes is a box's list of CYFRs, and Record its device key's record.
	Homes  shell.Homes
	Record string
	// Accounts is the app's folder of the accounts signed in here, "" on a
	// box's screen, and Directory the account service it signs in at.
	Accounts  Accounts
	Directory string
	// Passkeys is whether this system uses passkeys in the app. Wrap is the
	// wrapping key the system's key store keeps (store), nil where it keeps
	// none, and Prompt whether the system can ask the person to show they
	// are there: with both, the app's key is made under Wrap, and otherwise
	// under a PIN or a passphrase.
	Passkeys bool
	Wrap     []byte
	Prompt   bool
	// Client reaches the CYFRs and their account services.
	Client *http.Client
	// DisplayName is the name a CYFR lists this device by.
	DisplayName string
	// Tell gives main a message after every one given before it and
	// returns at once, waiting on main for nothing (Writer.Queue): it is
	// the one way to talk to main. Giving one under mu, where its order
	// against the state matters, writes nothing there.
	Tell func(Message)
	// Tunnel opens the tunnel to a CYFR reached by its link under this
	// computer's installation key there (link.OpenTunnel); nil reaches no
	// CYFR by its link (link.go).
	Tunnel func(l link.Link, key string) (Tunnel, error)
	// Discover reads a CYFR's directory; account.Discover unless a test
	// replaces it.
	Discover func(ctx context.Context, client *http.Client, home string) (account.Discovered, error)
	// Local reads the CYFR set up in a folder on this computer, asking
	// Docker nothing; nil reads none.
	Local func(project string) (Local, error)
	// Shell adapts a selected CYFR's shell configuration; nil leaves it.
	Shell func(*shell.Config)
	// Folder is CYFR's one folder on this computer (cmd's cyfrFolder),
	// where Set up and start sets CYFR up and Ways in asks.
	Folder string
	// Docker asks whether Docker answers this account on this computer;
	// nil asks nothing.
	Docker func(context.Context) DockerAnswer
	// Setup sets CYFR up in folder and starts it, saying each step it
	// begins; its error is the sentence for the person. nil sets up
	// nothing.
	Setup func(ctx context.Context, folder string, step func(string)) error
	// Ways reads how the CYFR set up in folder is reached, and previews or
	// makes the change ask names, through setup's work, which asks the
	// engine (cyfr access browser's own steps); nil reads nothing.
	Ways func(ctx context.Context, folder string, ask WaysAsk) WaysAnswer
	// Box is the absolute folder of the CYFR a box's own screen shows,
	// This box, on that screen alone; "" on a desktop. This box is no row
	// of the list: its press (/bootstrap/box) reads that folder at the
	// press and opens the CYFR it names now, adding an entry at an address
	// the list does not hold, and the rail shows the entry it last made as
	// This box, which is never forgotten. Only This box's shell makes the
	// machine's key (shell.Config.KeyElsewhere).
	Box string
	// Hide, on a box's screen, hides what the screen shows as every lock
	// begins, with a CYFR open or none, and only then tells main, through
	// tell: the lock's locked, or, at the service's end, ending, the run's
	// last message. nil (a desktop) tells at once, and nothing at the end.
	Hide func(tell func())
	// Release is this app's own.
	Release string
	// Look asks for the newest release and answers the one newer than this
	// app, "" for none, and LooksItself is whether the app looks by itself
	// (update.go looks) and not only as the person asks. Behind says
	// whether the CYFR set up in project runs an earlier release than this
	// app and can be updated to it.
	Look        func(ctx context.Context) (newest string, err error)
	LooksItself bool
	Behind      func(ctx context.Context, project string) bool
	// Offer works out a press: StepApp's to release target, or StepStack's
	// for the CYFR in project. BeginUpdate starts a plan's run, the app's
	// own cyfr, detached from this one, with record as its output, and
	// answers what waits for its end.
	Offer       func(ctx context.Context, step, target, project string) UpdatePlan
	BeginUpdate func(plan UpdatePlan, record *os.File) (wait func() error, err error)
	// UpdateRecord is where a run writes what it says, one record, made
	// anew by each. UpdateRuns says whether an update runs on this
	// computer, by the locks it holds, and with project, whether the CYFR
	// in that folder is held by its own lock.
	UpdateRecord string
	UpdateRuns   func(project string) bool

	mu sync.Mutex
	// passphrase is the passphrase a setup on this machine showed, for
	// every device's shell of this run (shell.Config.Passphrase): a setup
	// left and come back to, at any CYFR, keeps it, until a key is made
	// with it.
	passphrase *shell.Passphrase
	// who is the app's account signed in, its key open, and signing the
	// sign-in's pages while there is none, for the account signed in and
	// locked or nil for anyone (signingFor); opening is the passkey page's
	// one opening not answered yet, the last given openings, and arriving
	// the one whose answer is being read.
	who        *signedIn
	signing    http.Handler
	signer     *shell.Shell // signing's
	signingFor *holder.Record
	opening    *opening
	arriving   *opening
	openings   uint64
	// retiring counts the accounts signed out or locked whose key waits to
	// be erased (shut).
	retiring sync.WaitGroup
	// epoch counts locks. A chooser request belongs to the epoch it
	// arrived in, taken before a byte of its body is read, and publishes
	// nothing once a lock has moved it on.
	epoch uint64
	// connecting is the Connect in flight, closed as it ends, or nil, and
	// stop ends it: the chooser is one page, so a second is refused.
	connecting chan struct{}
	stop       context.CancelFunc
	// running is the Connect in flight's own context: done once its page
	// is gone or a lock or a departure cut it short.
	running context.Context
	// list is the list of the account the Connect in flight was pressed
	// under, taken as it began: all that Connect reads and writes of a
	// list is that account's, whoever is signed in by its end.
	list shell.Homes
	// attempts numbers each proposal of this run. ready receives main's
	// answer to current, the one attempt that waits for it, whether it is
	// ready for the CYFR selecting; with none waiting, ready is nil and no
	// answer changes anything.
	attempts  uint64
	current   uint64
	ready     chan struct{}
	selecting string
	sh        *shell.Shell
	pages     *shell.Server
	// here is the CYFR the device's pages serve when it is one on this
	// computer.
	here *Local
	// joining is the tunnel to the CYFR a link was given for last and that
	// has not opened, kept for the chooser's next ask; linked is the
	// tunnel of the CYFR open, when it is reached by its link, which ends
	// as the app lets go of it (link.go).
	joining, linked *through
	// committed is the CYFR the device's pages serve, as home named it:
	// every locked names it again.
	committed Message
	// began is whether a Connect began in this run: the CYFR elsewhere
	// remembered is connected by itself once, as the app starts, and
	// never again.
	began bool
	// ended is whether cyfr is ending, which main hears as its end and
	// never as a lock.
	ended bool
	// setting is the setup on this computer begun in this run, if any,
	// which no lock ends.
	setting *SetupState
	// woken is closed and replaced at each step of a setup and each lock,
	// which a chooser waiting for one wakes on.
	woken chan struct{}
	// listed counts the list's changes the rail is shown (changed), and
	// listing is what main was told last of whether that list holds any:
	// "" until main's ready is queued (Readied), and on a box's screen.
	listed  uint64
	listing string
	// over is whether ending was said (Hide): nothing is said after it.
	over bool
	// leaving is the shell a departure detached and is retiring, whose
	// lock is still a lock of this service's (lockStep), and departed is
	// closed once that retirement has ended: End waits for it.
	leaving  *shell.Shell
	departed chan struct{}
	// update is the updates' state (update.go).
	update updating
	// waysKept is Ways in's one change shown, and waysShown the number
	// dropShown last moved it on to.
	waysKept  *waysShown
	waysShown uint64
}

// NewToken is a run token: 32 random bytes, unpadded base64url.
func NewToken() string {
	b := make([]byte, 32)
	_, _ = rand.Read(b) // crypto/rand.Read never fails, by its contract.
	return base64.RawURLEncoding.EncodeToString(b)
}

// RunHeader is the header that carries the run token on the chooser's
// requests, which main adds to those of the chooser's own top document
// alone (desktop/src/app.js): the page holds the token nowhere, and a
// request that names it in its body is refused as one with an unknown
// field.
const RunHeader = "Cyfr-Run"

// ReadyURL is ready's address of the chooser, the run token in its
// fragment, which no request carries: main takes the token from it and
// opens the chooser without it.
func (s *Service) ReadyURL() string { return shell.Origin + "/bootstrap/#token=" + s.Token }

// ServeHTTP serves the chooser under /bootstrap/ and, once a CYFR is
// selected, the device's pages; before that every other address goes to
// the chooser.
// Once the service has ended (End) it serves nothing.
func (s *Service) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	ended := s.ended
	s.mu.Unlock()
	if ended {
		http.Error(w, "This CYFR app has ended.", http.StatusServiceUnavailable)
		return
	}
	s.mu.Lock()
	pages, signing := s.pages, s.signing
	s.mu.Unlock()
	if signing != nil && !strings.HasPrefix(r.URL.Path, "/rail/") && !strings.HasPrefix(r.URL.Path, "/update/") {
		signing.ServeHTTP(w, r)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/bootstrap/") {
		s.bootstrap(w, r)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/rail/") {
		s.rail(w, r)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/update/") {
		s.updatePage(w, r)
		return
	}
	// The app's CYFR opens by the chooser alone: its shell's own first page
	// is a box's.
	if pages != nil && (s.Box != "" || r.URL.Path != "/") {
		pages.ServeHTTP(w, r)
		return
	}
	if r.Host != shell.Listen {
		http.Error(w, "not this app's address", http.StatusMisdirectedRequest)
		return
	}
	http.Redirect(w, r, "/bootstrap/", http.StatusSeeOther)
}

func (s *Service) bootstrap(w http.ResponseWriter, r *http.Request) {
	// Admitted, with its epoch, in the one hold that decides whether the
	// service has ended: a request that lost the race with End answers
	// 503 and never parks.
	s.mu.Lock()
	epoch, ended := s.epoch, s.ended
	s.mu.Unlock()
	if ended {
		http.Error(w, "This CYFR app has ended.", http.StatusServiceUnavailable)
		return
	}
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Content-Security-Policy", bootstrapPolicy)
	if r.Host != shell.Listen {
		http.Error(w, "not this app's address", http.StatusMisdirectedRequest)
		return
	}
	if r.Method == http.MethodGet && r.URL.Path == "/bootstrap/" {
		h.Set("Content-Type", "text/html; charset=utf-8")
		_, _ = io.WriteString(w, bootstrapPage)
		return
	}
	route, ok := chooserRoutes[r.URL.Path]
	if !ok || r.Method != http.MethodPost {
		http.NotFound(w, r)
		return
	}
	if r.Header.Get("Origin") != shell.Origin {
		http.Error(w, "not from this app's pages", http.StatusForbidden)
		return
	}
	if r.Header.Get("Content-Type") != "application/json" {
		http.Error(w, "JSON is expected", http.StatusUnsupportedMediaType)
		return
	}
	_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(10 * time.Second))
	var req request
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10))
	dec.DisallowUnknownFields()
	if dec.Decode(&req) != nil || dec.More() {
		http.Error(w, "JSON is expected", http.StatusBadRequest)
		return
	}
	if subtle.ConstantTimeCompare([]byte(r.Header.Get(RunHeader)), []byte(s.Token)) != 1 {
		http.Error(w, "not this app's page", http.StatusForbidden)
		return
	}
	if route.carries != 0 {
		// A request that acts belongs to the time since the last lock that
		// the page was shown in, which it says: one from before a lock,
		// however late it arrives, acts in none.
		epoch = req.Epoch
	}
	req.carries = route.carries
	// A setup's step and a change of the ways in wait on Docker,
	// unbounded; every other request is bounded.
	ctx, cancel := r.Context(), context.CancelFunc(func() {})
	if r.URL.Path != "/bootstrap/setup" && r.URL.Path != "/bootstrap/change" {
		ctx, cancel = context.WithTimeout(ctx, chooserBound)
	}
	defer cancel()
	a := route.act(s, ctx, epoch, req)
	if a.ended {
		http.Error(w, "This CYFR app has ended.", http.StatusServiceUnavailable)
		return
	}
	if a.Folder != "" {
		a.Found = s.found(a.Folder)
	}
	h.Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(a)
}

// found is whether a CYFR is set up in folder already, as the app reads a
// folder (Local), asking Docker nothing.
func (s *Service) found(folder string) bool {
	if s.Local == nil {
		return false
	}
	l, err := s.Local(folder)
	if err != nil {
		return false
	}
	l.end()
	return true
}

// chooserRoutes is every request of the chooser's: what answers it, and
// what of the page's it carries where it acts, changing what the app
// holds or does. One that acts is refused, changing nothing, unless all it
// carries is still so (stale).
var chooserRoutes = map[string]struct {
	act     func(*Service, context.Context, uint64, request) answer
	carries generation
}{
	"/bootstrap/state":   {(*Service).state, 0},
	"/bootstrap/connect": {(*Service).connect, carriesEpoch},
	"/bootstrap/cancel":  {(*Service).cancel, carriesEpoch},
	"/bootstrap/docker":  {(*Service).docker, 0},
	"/bootstrap/start":   {(*Service).start, carriesEpoch | carriesRun},
	"/bootstrap/setup":   {(*Service).awaitSetup, 0},
	"/bootstrap/open":    {(*Service).openFolder, carriesEpoch | carriesRun},
	"/bootstrap/box":     {(*Service).box, carriesEpoch},
	"/bootstrap/ways":    {(*Service).waysNow, 0},
	"/bootstrap/preview": {(*Service).preview, carriesEpoch},
	"/bootstrap/change":  {(*Service).change, carriesEpoch},
}

// mainCarries is what each message of main's that answers something
// carries of what it answers, as chooserRoutes says it of a request:
// home-ready answers the proposal waiting. A lock, a leave and a shutdown
// answer nothing, and always act.
var mainCarries = map[string]generation{
	TypeHomeReady: carriesAttempt,
}

// generation names what a request or message carries of what it was
// issued under: the epoch its page was shown in, the setup it showed, or
// the proposal it answers.
type generation uint8

const (
	carriesEpoch generation = 1 << iota
	carriesRun
	carriesAttempt
)

// stale is why what req carries of what its page showed is no longer so,
// under s.mu, or nil while all of it is: the one rule every request and
// message that acts is refused by, before it changes anything. What it
// answers is what is so now, for the page to show.
func (s *Service) stale(req request) *answer {
	var run uint64
	if s.setting != nil {
		run = s.setting.Run
	}
	now := answer{Folder: s.Folder, Setup: s.settingNow()}
	switch {
	case req.carries&carriesEpoch != 0 && req.Epoch != s.epoch:
		return &answer{Error: lockedSentence}
	case req.carries&carriesRun != 0 && req.Run != run:
		// A setup begun since the page was shown: what it shows now.
		return &now
	case req.carries&carriesAttempt != 0 && (s.ready == nil || s.pages != nil || req.Attempt != s.current || req.Home != s.selecting):
		// An answer to a proposal that is not the one waiting.
		return &answer{}
	}
	return nil
}

// chooserBound bounds each chooser request but the waits on Docker
// (bootstrap).
var chooserBound = 60 * time.Second

const (
	lockedSentence = "CYFR locked. Connect again."
	busySentence   = "This app is connecting already. Wait for it to finish."
)

// begin takes the one Connect a time for req at home, or answers why not,
// changing nothing: what req carries is no longer so (stale), or with a
// CYFR open, only that CYFR's own home is taken.
// run ends at the next lock, and finish must follow.
func (s *Service) begin(ctx context.Context, req request, home string) (context.Context, *answer) {
	s.signedOutElsewhere()
	s.mu.Lock()
	defer s.mu.Unlock()
	// A Connect cut short, its page gone or a lock or a departure past it,
	// is waited for to its end, and the press that cut it short is carried
	// out then: a rail press while a CYFR connects opens what was pressed.
	// One still wanted keeps this one out.
	for s.connecting != nil && s.running.Err() != nil {
		ending := s.connecting
		s.mu.Unlock()
		select {
		case <-ending:
		case <-ctx.Done():
		}
		s.mu.Lock()
		if ctx.Err() != nil {
			return nil, &answer{Error: busySentence}
		}
	}
	if a := s.stale(req); a != nil {
		return nil, a
	}
	switch {
	case s.connecting != nil:
		return nil, &answer{Error: busySentence}
	case s.Box == "" && s.who == nil:
		return nil, &answer{Error: signedOutSentence}
	case s.pages != nil && home != s.committed.Home:
		return nil, &answer{Error: "This app is connected to a CYFR already. Quit it and open it again to connect to another."}
	}
	run, stop := context.WithCancel(ctx)
	s.connecting, s.stop, s.running, s.began, s.list = make(chan struct{}), stop, run, true, s.homesOf(s.who)
	return run, nil
}

// finish ends the Connect in flight, whatever its exit: unless it opened
// its CYFR, the service takes the next as if it never ran.
func (s *Service) finish() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.stop()
	close(s.connecting)
	s.connecting, s.stop, s.running, s.list = nil, nil, nil, ""
	if s.pages == nil {
		s.ready, s.selecting, s.current = nil, "", 0
	}
}

// request is a chooser's request, such as the address typed. Epoch is the time since a lock the page was shown in, and Run
// the setup it shows (none 0): a request that acts says what the page
// showed, and is refused where that is no longer so.
type request struct {
	Epoch   uint64 `json:"epoch,omitempty"`
	Run     uint64 `json:"run,omitempty"`
	Address string `json:"address,omitempty"`
	// Kept is a press of a CYFR this computer keeps (a row of the rail, or
	// the last one opened): it selects one that is listed and adds none.
	Kept bool `json:"kept,omitempty"`
	// Again is the chooser asking again while it shows this computer's
	// request to a CYFR reached by its link: through the tunnel kept for
	// that request alone, opening none (link.go).
	Again bool   `json:"again,omitempty"`
	Home  string `json:"cyfr,omitempty"`
	Seen  uint64 `json:"seen,omitempty"`
	// Way is the browser address a Ways in page previews, and Shown the
	// number of the preview whose change it makes (answer.Shown).
	Way   *Way   `json:"way,omitempty"`
	Shown uint64 `json:"shown,omitempty"`
	// Attempt is a main's answer's proposal (mainCarries), never a
	// chooser's.
	Attempt uint64 `json:"-"`
	// carries is what of the above its route carries (chooserRoutes).
	carries generation
}

// answer is what the chooser does next: show a sentence, show this
// computer's request to a link's CYFR, or go to the device's pages.
//
// Once a CYFR is open, Next is the device's pages, on a box's screen; in the
// app main has loaded it. Account is the account signed in to the app, as it
// is called, which a Connect at a link joins as. Retry says the Error is a CYFR's that does
// not answer now, as while it restarts. Resume, before any
// Connect of this run, is the CYFR selected last, elsewhere or a folder's,
// which the chooser presses by itself once, and Name what this computer calls
// it, or the one the chooser asks to go on to (request.Address, of a state).
// Folder is CYFR's folder on this computer, Found whether a CYFR is set
// up there already, and Docker what this computer lacks for one.
type answer struct {
	Epoch   uint64        `json:"epoch,omitempty"`
	Docker  *DockerAnswer `json:"docker,omitempty"`
	Setup   *SetupState   `json:"setup,omitempty"`
	Folder  string        `json:"folder,omitempty"`
	Found   bool          `json:"found,omitempty"`
	Home    string        `json:"cyfr,omitempty"`
	Account string        `json:"account,omitempty"`
	Next    string        `json:"next,omitempty"`
	Retry   bool          `json:"retry,omitempty"`
	Resume  string        `json:"resume,omitempty"`
	Name    string        `json:"name,omitempty"`
	// ResumeBox, on a box's screen with no CYFR selected last, is This
	// box, which the chooser presses by itself once in its place.
	ResumeBox bool `json:"resume_box,omitempty"`
	// Ways is how the CYFR in Folder is reached, and the change previewed
	// or made (Ways in); Shown is the number of a preview kept, which Make
	// this change names.
	Ways  *WaysAnswer `json:"ways,omitempty"`
	Shown uint64      `json:"shown,omitempty"`
	// Join is the request of this computer to the CYFR a link reaches,
	// shown until that CYFR lets it in (link.go).
	Join  *joinAnswer `json:"join,omitempty"`
	Error string      `json:"error,omitempty"`
	// Unread says Error is a link's own, refused as not a whole link: the
	// chooser then says where to find the link again.
	Unread bool `json:"unread,omitempty"`
	// ended is the service's end, met by a wait: answered 503.
	ended bool
}

// DockerAnswer is whether Docker answers this account on this computer,
// and, where it does not, the sentence why and what would make it: the
// commands, or the page a person installs it from. Profile is the sentence
// that this computer has not loaded the AppArmor profile CYFR needs here,
// empty where it has or needs none, its command the last of Commands. Each
// command is a whole line for a person's terminal; the app runs none.
type DockerAnswer struct {
	Ready    bool     `json:"ready,omitempty"`
	Sentence string   `json:"sentence,omitempty"`
	Commands []string `json:"commands,omitempty"`
	Page     string   `json:"page,omitempty"`
	Profile  string   `json:"profile,omitempty"`
}

// docker is the chooser's question of what this computer lacks, asked again
// at each Check again and after a setup that failed; a lock meanwhile answers locked.
func (s *Service) docker(ctx context.Context, epoch uint64, _ request) answer {
	if s.Docker == nil {
		return answer{Error: "This app cannot set CYFR up on this computer."}
	}
	d := s.Docker(ctx)
	if !s.live(epoch) {
		return answer{Error: lockedSentence}
	}
	return answer{Docker: &d}
}

// opened is the answer for the CYFR open at home.
func (s *Service) opened(home string) answer {
	return answer{Home: home, Next: "/"}
}

func (s *Service) state(_ context.Context, epoch uint64, req request) answer {
	// A chooser's first ask: no page shows a link's request any more, so
	// the tunnel kept for one closes (unjoin), however the page before it
	// went, by the rail, a reload or its loss.
	s.mu.Lock()
	j := s.joining
	s.mu.Unlock()
	if j != nil {
		s.unjoin(j.home)
	}
	a := s.shown(req.Address)
	a.Epoch = epoch
	if who := s.account(); who != nil {
		a.Account = who.called()
	}
	return a
}

// shown is what the chooser shows now, going on to the CYFR at next, if any.
func (s *Service) shown(next string) answer {
	list, err := s.homes().Load()
	if err != nil {
		return answer{Error: "This computer's list of CYFRs could not be read (" + err.Error() + ")."}
	}
	s.mu.Lock()
	open, began, home := s.pages != nil, s.began, s.committed.Home
	setting := s.settingNow()
	s.mu.Unlock()
	if open {
		return s.opened(home)
	}
	// The last selected, a folder's too, is pressed by the chooser once in
	// a run; the list's read asks no folder, network or Docker anything.
	a := answer{Folder: s.Folder, Setup: setting, Home: list.Last}
	if !began {
		a.Resume = list.Last
		a.ResumeBox = list.Last == "" && s.Box != ""
	}
	if rec, held := list.Homes[cmp.Or(next, a.Resume)]; held {
		a.Name = called(rec)
	}
	return a
}

// called is what this computer calls rec's CYFR: the name it has here, or a
// folder's that the person gave none its folder's.
func called(rec shell.ClientRecord) string {
	if rec.Name == "" {
		return filepath.Base(rec.Project)
	}
	return rec.Name
}

// homeOf reads a typed address as a CYFR's origin in its one spelling
// (account.CanonicalHome, as a folder's is read) and whether that is an
// https one, as a CYFR elsewhere must be: a bare name is taken as
// https://name.
func homeOf(address string) (string, bool) {
	a := strings.TrimRight(strings.TrimSpace(address), "/")
	if !strings.Contains(a, "://") {
		a = "https://" + a
	}
	home, ok := account.CanonicalHome(a)
	if !ok {
		return "", false
	}
	return home, strings.HasPrefix(home, "https://")
}

// invitationOf reads an invitation at a CYFR's address, typed, pasted or
// read from a code into the chooser's field (link.InvitationAt): that
// CYFR's address in its one spelling and the invitation's code, whether the
// text is an invitation at all, and a sentence where it is one but not
// whole.
func invitationOf(address string) (home, code string, isInvite bool, refusal string) {
	origin, code, shaped, whole := link.InvitationAt(address)
	if !shaped {
		return "", "", false, ""
	}
	home, ok := account.CanonicalHome(origin)
	if !whole || !ok {
		return "", "", true, "That invitation is not whole. Copy it again, whole, or ask whoever invited you to send it again."
	}
	return home, code, true, ""
}

// notHereInvitation is said of an invitation at an http address this app
// reaches by no link: such an address opens only on its CYFR's own
// computer, and the code is sent nowhere.
const notHereInvitation = "That invitation is at an address only its CYFR's own computer opens. " +
	"Ask whoever invited you for the invitation for the CYFR app."

func (s *Service) connect(ctx context.Context, epoch uint64, req request) (a answer) {
	l, isLink, refusal := linkOf(req.Address)
	if refusal != "" {
		// A link of a newer app is whole: this app is what to change.
		_, err := link.ParseLink(strings.TrimSpace(req.Address))
		return answer{Error: refusal, Unread: !errors.Is(err, link.ErrNewer)}
	}
	home, ok := homeOf(req.Address)
	// An invitation at a CYFR's address is a Connect at that address whose
	// first hello brings the code: over https, or through the link of a
	// CYFR this computer reaches by it, its address an http one on this
	// computer's own names. The code stands in no address asked of
	// anybody: discovery and every request name the address alone.
	invited, code, isInvite, refusal := invitationOf(req.Address)
	if refusal != "" {
		return answer{Error: refusal}
	}
	if isInvite {
		home, ok = invited, strings.HasPrefix(invited, "https://")
	}
	if isLink {
		home, ok = l.Public().Address(l.Port), false
	}
	run, refused := s.begin(ctx, req, home)
	if refused != nil {
		return *refused
	}
	defer s.finish()
	homes := s.pressed()
	// Taken, every answer at an address a link's tunnel is joining for goes
	// the one way, whatever failed, the list's reading included
	// (answeredFor).
	defer func() { a = s.answeredFor(s.joiningAt(home), a) }()
	if a, open := s.again(); open {
		return a
	}
	// On a box's screen a press of the address This box's folder names now
	// is a press of This box (box): the folder read anew, never a row of
	// the list, which holds none yet when This box's first opening failed
	// and the chooser offers it again.
	if req.Kept {
		if l, ok := s.named(s.Box, home); ok {
			defer l.end()
			return s.openLocal(run, epoch, s.Box, &l, shell.Typed)
		}
	}
	// A link or an address typed of the CYFR this computer's own folder
	// names now is that CYFR, opened as Open CYFR opens it: never listed as
	// one elsewhere. An entry listed so already stays so until forgotten.
	// An invitation is no way in there: that CYFR takes no code from this
	// computer's own loopback.
	if !req.Kept && !isInvite {
		if l, ok := s.named(s.Folder, home); ok {
			defer l.end()
			return s.openLocal(run, epoch, s.Folder, &l, shell.Typed)
		}
	}
	// One reading of the list decides what a press opens: a row's own,
	// which refuses one the list no longer keeps before any server is
	// asked, or, for an address typed, the list's as it is read here.
	from := shell.Typed
	var rec shell.ClientRecord
	if req.Kept {
		row, kept, a, unkept := s.row(home)
		if unkept {
			return a
		}
		from, rec = row, kept
	} else {
		list, err := homes.Load()
		if err != nil {
			return answer{Error: "This computer's list of CYFRs could not be read (" + err.Error() + ")."}
		}
		rec = list.Homes[home]
	}
	if rec.Project != "" {
		if isInvite {
			return answer{Error: notHereInvitation}
		}
		return s.folderRow(run, epoch, home, rec.Project, from)
	}
	if !isLink && rec.Link != "" {
		// A CYFR this computer reaches by its link, pressed or typed by its
		// private address: the link its entry keeps, alone, so an
		// invitation's code it keeps goes to the device's shell alone
		// (connectLink); an invitation given at that address goes so too.
		l, err := link.ParseLink(rec.Link)
		if err != nil {
			return answer{Error: "This computer cannot read the link it keeps for " + home + "."}
		}
		l.Role, l.Secret = link.Reach, ""
		if isInvite {
			l.Role, l.Secret = link.Invite, code
		}
		return s.connectLink(run, epoch, home, l, from, req.Again)
	}
	if isLink {
		return s.connectLink(run, epoch, home, l, from, req.Again)
	}
	if !ok && isInvite {
		return answer{Error: notHereInvitation}
	}
	if !ok {
		return answer{Error: "Type the CYFR's address, such as https://cyfr.example.com, or paste its link."}
	}
	return s.elsewhere(run, epoch, home, from, nil, code)
}

// elsewhere is a Connect at the CYFR elsewhere at home, reached through
// via when it is reached by its link: its account service read from its
// sign-in page, and the CYFR selected where that is this one's. code is an
// invitation's given at that address with this Connect, or "": it goes to
// the device's shell alone, whose first hello brings it, and is held
// nowhere else, so it lasts as long as that shell.
func (s *Service) elsewhere(run context.Context, epoch uint64, home string, from shell.Row, via *through, code string) answer {
	client := s.Client
	if via != nil {
		client = via.client
	}
	discover := s.Discover
	if discover == nil {
		discover = account.Discover
	}
	found, err := discover(run, client, home)
	if err != nil {
		if !s.live(epoch) {
			return answer{Error: lockedSentence}
		}
		return answer{Error: unanswered(home, err), Retry: errors.Is(err, account.ErrUnreachable)}
	}
	if a, other := s.otherService(found.Directory); other {
		return a
	}
	sel, err := s.pressed().Select(home, from)
	if err != nil {
		return answer{Error: "This computer cannot open " + home + ": " + err.Error() + "."}
	}
	return s.selectHome(run, epoch, sel, shell.Config{Address: home, Client: client, Directory: found.Directory, Detect: remoteDisks,
		KeyElsewhere: s.keyElsewhere(""), Invitation: code}, nil, via)
}

// service is the account service of every CYFR here: the app's, or on a
// box's screen the one This box's folder names.
func (s *Service) service() (string, error) {
	if s.Box == "" {
		return cmp.Or(s.Directory, account.DefaultDirectory), nil
	}
	if s.Local == nil {
		return "", errors.New("this app reads no folder")
	}
	l, err := s.Local(s.Box)
	defer l.end()
	return l.Shell.Directory, err
}

// otherService refuses a CYFR whose account service is uses where that is
// not this one's (service): one key is on one account, at one service.
func (s *Service) otherService(uses string) (answer, bool) {
	ours, err := s.service()
	switch {
	case err != nil:
		return answer{Error: fmt.Sprintf("This box cannot read the CYFR in %s (%v).", s.Box, err)}, true
	case ours != uses:
		return answer{Error: shell.Elsewhere("This device's account", ours, uses)}, true
	}
	return answer{}, false
}

// unanswered is the sentence for a CYFR at home whose sign-in page a
// Connect did not read (account.Discover): of the cases the app tells
// apart, which one it is and what to check, never the transport's words.
func unanswered(home string, err error) string {
	var name *net.DNSError
	var dial *net.OpError
	var cert *tls.CertificateVerificationError
	var refused *refusal.Error
	switch {
	// A CYFR's own refusal, a bound's among them, in its words.
	case errors.As(err, &refused):
		return refused.Message
	case !errors.Is(err, account.ErrUnreachable):
		return fmt.Sprintf("Something answers at %s, but not as a CYFR. Check the address, its port included.", home)
	// A name looked up and not found is the address's; one whose lookup
	// failed otherwise (no resolver this computer reaches) is this
	// computer's connection, the default's.
	case errors.As(err, &name) && name.IsNotFound:
		return fmt.Sprintf("No computer is named %s. Check the address for a typing mistake.", name.Name)
	case errors.As(err, &name):
	case errors.As(err, &cert):
		return fmt.Sprintf("%s answered with a certificate this computer does not trust. Check the address.", home)
	case errors.As(err, &dial) && dial.Op == "dial" && !dial.Timeout():
		return fmt.Sprintf("Nothing answers at %s. Check that CYFR is running there, and the address's port.", home)
	}
	return fmt.Sprintf("%s did not answer. Check the address and this computer's connection.", home)
}

// cancel is the person's Cancel on the chooser of this computer's request
// to the CYFR at req.Home. The tunnel a link was given for there closes at
// once, with what it holds (unjoin).
func (s *Service) cancel(_ context.Context, _ uint64, req request) answer {
	s.mu.Lock()
	stale := s.stale(req)
	s.mu.Unlock()
	if stale != nil {
		return *stale
	}
	s.unjoin(req.Home)
	return answer{}
}

// again answers a Connect at the CYFR open on a box's screen: that CYFR's
// own pages. The app leaves the CYFR open before its chooser connects.
func (s *Service) again() (answer, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.pages == nil {
		return answer{}, false
	}
	return s.opened(s.committed.Home), true
}

// row is the row a press of a CYFR this computer keeps (request.Kept) began
// from (shell.Row), or its answer when the list holds it no more: a row the
// rail showed before its Forget, pressed after, adds nothing. Connect is the
// one way to add a CYFR.
func (s *Service) row(home string) (shell.Row, shell.ClientRecord, answer, bool) {
	row, rec, err := s.pressed().Row(home)
	switch {
	case shell.IsUnkept(err):
		return row, rec, answer{Error: fmt.Sprintf("This computer no longer keeps %s. Choose a CYFR on the left, or connect to it to add it again.", home)}, true
	case err != nil:
		return row, rec, answer{Error: "This computer cannot open " + home + ": " + err.Error() + "."}, true
	}
	return row, rec, answer{}, false
}

// stillJoining is whether t is the tunnel a link was given for last, and
// not yet opened.
func (s *Service) stillJoining(t *through) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.joining == t
}

// live is whether no lock came since epoch.
func (s *Service) live(epoch uint64) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.epoch == epoch
}

// folderRow opens the CYFR of the folder project, which the press's one
// reading of the list keeps at home (connect), whatever press, retry or
// start asked: that folder alone is read, and opened only while its
// reading still names home. A folder that cannot be read, or names another
// address now, is said; nothing starts Docker, and nothing connects to
// home as a CYFR elsewhere.
func (s *Service) folderRow(run context.Context, epoch uint64, home, project string, from shell.Row) answer {
	if s.Local == nil {
		return answer{Error: "This app reads no folder on this computer, so it cannot open the CYFR in " + project + "."}
	}
	l, err := s.Local(project)
	// This holds the reading until the service takes it as it opens.
	defer l.end()
	switch {
	case err != nil:
		return answer{Error: fmt.Sprintf("The app cannot read the CYFR in %s (%v).", project, err)}
	case l.Shell.Address != home:
		return answer{Error: fmt.Sprintf("The CYFR in %s is at %s now, not %s. Connect to %s to add it.",
			project, l.Shell.Address, home, l.Shell.Address)}
	}
	return s.openLocal(run, epoch, project, &l, from)
}

// openLocal selects the CYFR l, set up in project on this computer, with
// the account service its own settings name: every open of a folder's
// CYFR, whichever press or start led to it. The service takes l as it
// opens it (selectHome), and l's holder ends it otherwise. While no one is
// set up there, the folder's reading offers its setup token, which the
// shell's first hello brings (shell.Config.SetupToken).
func (s *Service) openLocal(run context.Context, epoch uint64, project string, l *Local, from shell.Row) answer {
	home := l.Shell.Address
	if _, ok := account.ServiceOf(home, l.Shell.Directory); !ok {
		return answer{Error: fmt.Sprintf("The CYFR in %s names %s as its account service. The app takes an https address.",
			project, l.Shell.Directory)}
	}
	// This box is not asked at the press: its pages ask, apart, and wait. Its
	// account service is the one every other CYFR's is held to (service).
	l.waits = s.Box != "" && project == s.Box
	if !l.waits {
		if a, other := s.otherService(l.Shell.Directory); other {
			return a
		}
	}
	if !l.waits {
		if err := l.Answers(run); err != nil {
			if !s.live(epoch) {
				return answer{Error: lockedSentence}
			}
			return answer{Error: err.Error(), Retry: true}
		}
	}
	sel, err := s.pressed().SelectLocal(home, project, l.Home, from)
	if err != nil {
		return answer{Error: "This computer cannot open the CYFR in " + project + ": " + err.Error() + "."}
	}
	cfg := l.Shell
	cfg.KeyElsewhere = s.keyElsewhere(project)
	return s.selectHome(run, epoch, sel, cfg, l, nil)
}

// selectHome makes the device's shell at the CYFR cfg reaches, over the
// selection (shell.Selection), and tells main its home; once main answers
// home-ready for it, the app opens that CYFR under its account's key
// (shell.Shell.Open), the selection is remembered and main is told opened,
// with the address that signs the app's pages in there; on a box's screen
// the device's pages are served in its place, which unlock it. The service
// takes l, a folder's CYFR on this computer, as it publishes them, before
// main is told opened, and an ended service
// takes nothing. Each step that publishes does so under s.mu while the
// epoch it arrived in still runs, so a lock ends it unopened, and gives
// main its message there, to the queue (Tell): a lock's locked, given
// after it moved the epoch on, follows it, and nothing waits on main
// under s.mu.
//
// A CYFR reached by its link (via) is proposed with the engine's route to
// it, served from the proposal until the service lets go of that CYFR
// (linked); an outcome that opens nothing is an answer that closes via
// with its route (answeredFor).
func (s *Service) selectHome(run context.Context, epoch uint64, sel *shell.Selection, cfg shell.Config, l *Local, via *through) answer {
	home := cfg.Address
	proposal := Message{Type: TypeHome, Home: home}
	// Whether this press brought an invitation, read before its route
	// hands a link's code on.
	brought := cfg.Invitation != "" || via != nil && via.invited()
	if err := via.routed(&cfg, &proposal); err != nil {
		return answer{Error: "This app could not open its way to " + home + " (" + err.Error() + ")."}
	}
	// Every lock of this shell, the service's own or the shell's (its
	// Lock page, its channel ending), reaches the one lock step.
	var mine atomic.Pointer[shell.Shell]
	cfg.DisplayName, cfg.Record, cfg.Clients, cfg.Restart = s.DisplayName, s.Record, sel, func() { s.lockStep(mine.Load()) }
	s.mu.Lock()
	if s.passphrase == nil {
		s.passphrase = &shell.Passphrase{}
	}
	cfg.Passphrase = s.passphrase
	who := s.who
	s.mu.Unlock()
	if s.Box != "" {
		cfg.Style = screenStyle
		// The rail offers Forget only while the box is unlocked (railNow).
		cfg.Opened = func() {
			s.mu.Lock()
			s.changed()
			s.mu.Unlock()
		}
	} else {
		if who == nil {
			return answer{Error: lockedSentence} // closed since begin
		}
		cfg.Record, cfg.Held, cfg.Wrap, cfg.Style = s.Accounts.record(who.rec.Identifier), who.key, s.Wrap, deviceStyle
		// What was begun for a CYFR whose connection ended by itself ends
		// once its shell has closed it (lockStep let go of it).
		var work *shell.Work
		if l != nil {
			work = l.Work
		}
		cfg.Lost = func() {
			if work != nil {
				work.End()
			}
			via.close()
		}
	}
	if s.Shell != nil {
		s.Shell(&cfg)
	}
	sh, err := shell.New(cfg)
	if err != nil {
		return answer{Error: err.Error()}
	}
	mine.Store(sh)
	ready := make(chan struct{}, 1)
	s.mu.Lock()
	if s.epoch != epoch {
		s.mu.Unlock()
		return answer{Error: lockedSentence}
	}
	s.attempts++
	proposal.Attempt = s.attempts
	s.ready, s.selecting, s.current = ready, home, s.attempts
	s.Tell(proposal)
	s.mu.Unlock()
	select {
	case <-ready:
	case <-run.Done():
		if !s.live(epoch) {
			return answer{Error: lockedSentence}
		}
		return answer{Error: "The app did not get ready to open " + home + ". Connect again."}
	}
	opened := Message{Type: TypeOpened, Home: home, Attempt: proposal.Attempt}
	if who != nil {
		// A shell opened and not committed below is locked, which ends its
		// session at that CYFR.
		committed := false
		defer func() {
			if !committed {
				sh.Lock("")
			}
		}()
		if opened.URL, err = openAt(sh, run); err != nil {
			s.gone(sel, home)
			if a, now := s.notOpenNow(home, via, brought, err); now {
				return a
			}
			return s.notOpened(run, epoch, home, who, err)
		}
		a := s.publish(run, epoch, sel, sh, l, via, proposal, opened)
		committed = a.Next != ""
		return a
	}
	return s.publish(run, epoch, sel, sh, l, via, proposal, opened)
}

// gone tells every rail that the CYFR at home, listed as its selection sel
// began, went from the list while its shell opened nothing: a code refused
// for good takes an entry that CYFR never let in (shell.ClientStore.Unlist).
func (s *Service) gone(sel *shell.Selection, home string) {
	if rec, _ := sel.Load(); rec.Generation == 0 {
		return
	}
	list, err := s.pressed().Load()
	if _, held := list.Homes[home]; err != nil || held {
		return
	}
	s.mu.Lock()
	s.changed()
	s.mu.Unlock()
}

// notOpenNow is the answer where a CYFR reached by its link (via) refused
// the hello of a press that brought no invitation, having let this
// computer in before or not on its device list yet
// (shell.ErrNotOnDeviceList): this computer's request, under the one
// sentence where it was let in before, as that CYFR's silence is said
// (through.unanswered), but asked nothing more by itself (refusedAt): its
// page says that a press opens it once a device allows the request. A
// pause is no such refusal.
func (s *Service) notOpenNow(home string, via *through, brought bool, err error) (answer, bool) {
	var refused *refusal.Error
	if via == nil || brought || !errors.As(err, &refused) || refused.Pause() {
		return answer{}, false
	}
	if before, _ := s.admitted(home); !before && !errors.Is(err, shell.ErrNotOnDeviceList) {
		return answer{}, false
	}
	via.refuse()
	return refusedAt(home, via.key), true
}

// notOpened is the answer where the CYFR at home did not open under the
// app's account's key, for why err. A key taken off its account (standing), as
// one removed under Devices is, signs that account out.
func (s *Service) notOpened(run context.Context, epoch uint64, home string, who *signedIn, err error) answer {
	silent := errors.Is(err, shell.ErrUnavailable) || errors.Is(err, account.ErrUnreachable)
	if !silent && s.live(epoch) && errors.Is(s.standing(run, who.rec), errTakenOff) {
		s.shut(true, errTakenOff.Error())
		_ = s.Accounts.drop(who.rec.Identifier) // its return reads the log again
	}
	if !s.live(epoch) {
		return answer{Error: lockedSentence}
	}
	if silent {
		didNotOpen(home, why(err))
	}
	return answer{Home: home, Error: shell.Sentence(err), Retry: silent}
}

// didNotOpen says in the app's own output that the CYFR at home did not
// open, for reason, one of why's words: the page says only that it could
// not be reached. The CYFR is its scheme and host, and nothing else of its
// address is said.
func didNotOpen(home, reason string) {
	at := "an address that does not read"
	if u, err := url.Parse(home); err == nil {
		at = u.Scheme + "://" + u.Host
	}
	fmt.Fprintf(os.Stderr, "the CYFR at %s did not open: %s\n", at, reason)
}

// why is the kind of err, a CYFR or an account service that could not be
// reached, in one of a fixed set of words. It never holds what the error
// says, which may quote an address with a setup token, an invitation or a
// ticket in it.
func why(err error) string {
	var status refusal.Status
	var name *net.DNSError
	var certificate *tls.CertificateVerificationError
	var waited net.Error
	switch {
	case errors.As(err, &status):
		return "an answer of status " + strconv.Itoa(int(status))
	case websocket.CloseStatus(err) != -1:
		return "an answer of status " + strconv.Itoa(int(websocket.CloseStatus(err)))
	case errors.As(err, &name):
		return "the name was not found"
	case errors.As(err, &certificate):
		return "the certificate"
	// Windows' own numbers for the two (WSAECONNREFUSED, WSAECONNRESET)
	// are not syscall's.
	case errors.Is(err, syscall.ECONNREFUSED), errors.Is(err, syscall.Errno(10061)):
		return "refused"
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &waited) && waited.Timeout():
		return "timed out"
	case errors.Is(err, syscall.ECONNRESET), errors.Is(err, syscall.Errno(10054)), errors.Is(err, syscall.EPIPE),
		errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, net.ErrClosed):
		return "reset"
	}
	return "other"
}

// publish commits the selection sel and serves the pages of sh, its shell,
// and tells main opened (selectHome).
func (s *Service) publish(run context.Context, epoch uint64, sel *shell.Selection, sh *shell.Shell, l *Local, via *through, proposal, opened Message) answer {
	home := proposal.Home
	// Whether the selection is still wanted is read in the hold that
	// commits it, its request's end beside the lock's and the service's:
	// a home-ready and an end both pending commit nothing.
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.epoch != epoch || s.ended {
		return answer{Error: lockedSentence}
	}
	if run.Err() != nil {
		return answer{Error: "The app did not get ready to open " + home + ". Connect again."}
	}
	if via != nil && s.joining != via {
		// Its tunnel closed while it was proposed (unjoin).
		return answer{Error: stoppedAsking(home)}
	}
	if s.who != nil && !unlocked(sh) {
		// Its connection ended meanwhile, so no end of it is still to come.
		didNotOpen(home, "reset")
		return answer{Home: home, Error: shell.Sentence(shell.ErrUnavailable), Retry: true}
	}
	if err := sel.Commit(); err != nil {
		return answer{Error: "This computer could not remember the CYFR (" + err.Error() + ")."}
	}
	var work *shell.Work
	if l != nil {
		s.here = l.take()
		work = s.here.Work
	}
	// The tunnel given last is this CYFR's own, which the service now
	// holds open, or another's, which nothing opens now.
	stale := s.joining
	if stale == via {
		stale = nil
	}
	s.joining, s.linked = nil, via
	if stale != nil {
		go stale.close()
	}
	s.sh, s.pages = sh, &shell.Server{Shell: sh, Work: work}
	if s.who != nil {
		// Prism's Lock locks the app, not that CYFR alone.
		s.pages.Lock = s.Lock
	}
	// Its readings run under the CYFR's Work, which its end ends.
	if work != nil && s.here.waits {
		s.pages.Reachable = s.here.Answers
	}
	s.Tell(opened)
	s.committed = proposal
	s.changed()
	s.anotherCYFR()
	return s.opened(home)
}

// keyElsewhere is the sentence a shell at a CYFR other than This box's,
// the CYFR in project ("" for one elsewhere), shows where the machine has
// no key yet, on a box's screen: the key is made at This box alone. ""
// lets the shell make it, This box's and every one on a desktop.
func (s *Service) keyElsewhere(project string) string {
	if s.Box == "" || project == s.Box {
		return ""
	}
	return "This box makes its key at its own CYFR first: choose This box on the left, make the key there, then come back here and unlock with it."
}

// box opens This box (Box): the CYFR its folder names now, read at the
// press, whatever the list holds, on a first start with no entry too. An
// address the list does not hold yet is added as an entry of its own, with
// an admission and storage of its own; an entry an earlier reading made is
// left as it is, opened by nothing here, and forgotten apart.
func (s *Service) box(ctx context.Context, epoch uint64, req request) answer {
	run, refused := s.begin(ctx, req, "")
	if refused != nil {
		return *refused
	}
	defer s.finish()
	if s.Box == "" || s.Local == nil {
		return answer{Error: "This app shows no box's own CYFR."}
	}
	l, err := s.Local(s.Box)
	// This holds the reading until the service takes it as it opens.
	defer l.end()
	if err != nil {
		return answer{Error: fmt.Sprintf("This box cannot read the CYFR in %s (%v).", s.Box, err)}
	}
	return s.openLocal(run, epoch, s.Box, &l, shell.Typed)
}

// boxAt is the address This box's folder (Box) names now, read from its
// files alone (Local: no Docker, nothing started), and whether it could be
// read; "", false on a desktop. Which entry of the list is This box is
// never guessed from the list: it is what the folder names at the reading.
func (s *Service) boxAt() (string, bool) {
	if s.Box == "" || s.Local == nil {
		return "", false
	}
	l, err := s.Local(s.Box)
	defer l.end()
	if err != nil {
		return "", false
	}
	return l.Shell.Address, true
}

// named is the folder project read now, held for its opening, when it
// names home: This box's, or this computer's own folder's. Any other
// reading is ended.
func (s *Service) named(project, home string) (Local, bool) {
	if project == "" || s.Local == nil {
		return Local{}, false
	}
	l, err := s.Local(project)
	if err != nil || l.Shell.Address != home {
		l.end()
		return Local{}, false
	}
	return l, true
}

// remoteDisks is what a device of a remote CYFR reports: its own system
// disk, and its CYFR's data, which is elsewhere, as unknown.
func remoteDisks(string) disk.Report {
	r := disk.Detect("/")
	r.Data = disk.Unknown
	return r
}

// wake ends every wait for a setup's step, under s.mu.
func (s *Service) wake() {
	if s.woken != nil {
		close(s.woken)
	}
	s.woken = make(chan struct{})
}

// waitWoken is the channel the next wake closes, under s.mu.
func (s *Service) waitWoken() chan struct{} {
	if s.woken == nil {
		s.woken = make(chan struct{})
	}
	return s.woken
}

// SetupState is the setup on this computer begun in this run: its folder,
// the steps it began, and its end, Done or the Error sentence. Run numbers
// the setups of this run from 1, and Seq counts the changes of them all.
type SetupState struct {
	Run    uint64   `json:"run"`
	Folder string   `json:"folder"`
	Steps  []string `json:"steps"`
	Done   bool     `json:"done,omitempty"`
	Error  string   `json:"error,omitempty"`
	Seq    uint64   `json:"seq"`
}

// settingNow is a copy of the setup begun, or nil, under s.mu.
func (s *Service) settingNow() *SetupState {
	if s.setting == nil {
		return nil
	}
	c := *s.setting
	c.Steps = append([]string{}, c.Steps...)
	return &c
}

// start begins setting CYFR up in the folder the page shows, the person's
// press of Set up and start: one at a time, again after one failed or one
// done, and only while all the page showed is so (stale); otherwise it
// answers what is now, and a press again for a setup running does nothing. It
// runs to its end whatever the chooser or a lock does, records the folder
// as it ends (remember), and opens nothing (openFolder).
func (s *Service) start(_ context.Context, _ uint64, req request) answer {
	if s.Setup == nil {
		return answer{Error: "This app cannot set CYFR up on this computer."}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if a := s.stale(req); a != nil {
		return *a
	}
	folder := s.Folder
	if s.setting != nil && !s.setting.Done && s.setting.Error == "" {
		return answer{Folder: folder, Setup: s.settingNow()}
	}
	seq, run := uint64(1), uint64(1)
	if s.setting != nil {
		seq, run = s.setting.Seq+1, s.setting.Run+1
	}
	s.setting = &SetupState{Run: run, Folder: folder, Steps: []string{}, Seq: seq}
	s.dropShown()
	cur := s.setting
	s.wake()
	go func() {
		err := s.Setup(context.Background(), folder, func(step string) {
			s.mu.Lock()
			defer s.mu.Unlock()
			cur.Steps = append(cur.Steps, step)
			cur.Seq++
			s.wake()
		})
		// The folder set up is recorded as the setup ends, before anything
		// can start the app again: the chooser then offers it.
		if err == nil {
			err = s.remember(folder)
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if err != nil {
			cur.Error = err.Error()
		} else {
			cur.Done = true
		}
		cur.Seq++
		s.wake()
	}()
	return answer{Setup: s.settingNow()}
}

// Way is a change Ways in, the chooser's page of how the CYFR set up in
// the folder it shows is reached, asks for: a browser address, its kind
// and the options that kind takes; or, naming Link (access.LinkOn or
// access.LinkOff) and nothing else, the link for the CYFR app turned on or
// off, as cyfr access link on|off turns it.
type Way struct {
	Kind      string `json:"kind"`
	Domain    string `json:"domain,omitempty"`
	ACMEEmail string `json:"acme_email,omitempty"`
	Publish   string `json:"publish,omitempty"`
	Link      string `json:"link,omitempty"`
}

// WaysAsk is a step of Ways in asked of setup's work: look reads how CYFR
// is reached, preview shows the change to Way, and change makes the change
// a preview showed, which carries what that preview showed: its digests
// (Old, New) and its lines. Step is the route's, never the page's.
type WaysAsk struct {
	Step string `json:"-"`
	Way
	Old   string   `json:"old,omitempty"`
	New   string   `json:"new,omitempty"`
	Lines []string `json:"lines,omitempty"`
}

// The steps of Ways in.
const (
	WaysLook    = "look"
	WaysPreview = "preview"
	WaysChange  = "change"
)

// WaysAnswer is how the CYFR in a folder is reached, as the engine reads
// its .env: its browser kind, its private address, its browser address
// ("" with none), and the kinds it may take, the engine's, each with who
// reaches CYFR so and the options it takes. A preview adds the change as
// cyfr access browser prints it, line by line, and its two digests, which
// the service keeps and never gives the page; a change, the lines it ended
// on. Error is the engine's sentence for a refusal or a failure, as cyfr
// access prints it. A look, and a change made, carry the link too.
type WaysAnswer struct {
	Kind    string    `json:"kind,omitempty"`
	Private string    `json:"private,omitempty"`
	Browser string    `json:"browser,omitempty"`
	Kinds   []WayKind `json:"kinds,omitempty"`
	Link    *WaysLink `json:"link,omitempty"`
	Preview []string  `json:"preview,omitempty"`
	Old     string    `json:"old,omitempty"`
	New     string    `json:"new,omitempty"`
	Said    []string  `json:"said,omitempty"`
	Error   string    `json:"error,omitempty"`
}

// WayKind is a browser kind as Ways in offers it: who reaches CYFR so, and
// the options it takes ("domain", "acme-email", "publish").
type WayKind struct {
	Kind    string   `json:"kind"`
	Who     string   `json:"who"`
	Options []string `json:"options,omitempty"`
}

// WaysLink is the link for the CYFR app as Ways in shows it: State is the
// engine's word for it, on or off, "" where it could not be read. While it
// is on, it is the link the server holds as cyfr access link show prints
// it, the setup link while no one is set up there: Line says what to do
// with it, Text is the link and its QR code is drawn by the page from Path's
// modules on a square of side Size; or, while the server holds none, Why
// says so. The link carries the server's pre-shared key, so only this
// computer's own CYFR is ever shown it.
type WaysLink struct {
	State string `json:"state,omitempty"`
	Line  string `json:"line,omitempty"`
	Text  string `json:"text,omitempty"`
	Size  int    `json:"size,omitempty"`
	Path  string `json:"path,omitempty"`
	Why   string `json:"why,omitempty"`
}

// waysShown is the one change shown (preview) that Make this change may
// make: the change with its digests and lines, and the number of the
// preview that showed it, which the page names back.
type waysShown struct {
	shown uint64
	ask   WaysAsk
}

// dropShown moves Ways in's preview number on and drops the change kept,
// under s.mu: a preview beginning, a setup begun and a lock each do, so
// that a preview still running keeps nothing when it ends.
func (s *Service) dropShown() {
	s.waysShown++
	s.waysKept = nil
}

// waysNow is how the CYFR set up in the folder the page shows is reached.
func (s *Service) waysNow(ctx context.Context, _ uint64, _ request) answer {
	if refused := s.waysHere(); refused != nil {
		return *refused
	}
	return s.waysOf(ctx, WaysAsk{Step: WaysLook})
}

// preview is Ways in's press of Show the change: the change to the way
// the page asks for, shown and not made. It is kept as the one change
// this chooser may make, under its number, which its answer gives the
// page, only if nothing that drops the kept change came while it ran.
func (s *Service) preview(ctx context.Context, _ uint64, req request) answer {
	s.mu.Lock()
	if a := s.stale(req); a != nil {
		s.mu.Unlock()
		return *a
	}
	s.dropShown()
	mine := s.waysShown
	s.mu.Unlock()
	switch refused := s.waysHere(); {
	case refused != nil:
		return *refused
	case req.Way == nil:
		return answer{Error: "Choose a browser address first."}
	}
	ask := WaysAsk{Step: WaysPreview, Way: *req.Way}
	a := s.waysOf(ctx, ask)
	w := a.Ways
	s.mu.Lock()
	defer s.mu.Unlock()
	if w.Error == "" && w.Preview != nil && w.Old != "" && w.New != "" && s.waysShown == mine {
		ask.Old, ask.New, ask.Lines = w.Old, w.New, w.Preview
		s.waysKept = &waysShown{shown: mine, ask: ask}
		a.Shown = mine
	}
	w.Old, w.New = "", ""
	return a
}

// change is Ways in's press of Make this change: the change kept, when
// the page names its number (request.Shown), once. The page names nothing
// else of it. Once asked it runs to its end, whatever the page or a lock
// does next, as cyfr access browser's switch does: an interrupted change is
// the engine's journal's to finish.
func (s *Service) change(ctx context.Context, _ uint64, req request) answer {
	s.mu.Lock()
	a := s.stale(req)
	s.mu.Unlock()
	if a != nil {
		return *a
	}
	if refused := s.waysHere(); refused != nil {
		return *refused
	}
	s.mu.Lock()
	kept := s.waysKept
	if kept == nil || req.Shown == 0 || kept.shown != req.Shown {
		s.mu.Unlock()
		return answer{Error: "Show the change first, then make it."}
	}
	s.waysKept = nil
	s.mu.Unlock()
	ask := kept.ask
	ask.Step = WaysChange
	return s.waysOf(context.WithoutCancel(ctx), ask)
}

// waysHere is why Ways in asks nothing of CYFR's folder, or nil: on a
// box's screen, in an app that asks no work, while a setup runs there, or
// where no CYFR is set up there, as the service reads the folder (found)
// and not as the page says.
func (s *Service) waysHere() *answer {
	s.mu.Lock()
	setting := s.settingNow()
	s.mu.Unlock()
	switch {
	case s.Box != "":
		return &answer{Error: "This box's screen does not change how its CYFR is reached."}
	case s.Ways == nil:
		return &answer{Error: "This app cannot change how a CYFR on this computer is reached."}
	case setting != nil && !setting.Done && setting.Error == "":
		return &answer{Folder: s.Folder, Setup: setting, Error: "CYFR is still being set up here."}
	case !s.found(s.Folder):
		return &answer{Folder: s.Folder, Error: "CYFR is not set up in " + s.Folder + "."}
	}
	return nil
}

// waysOf asks setup's work ask of the CYFR in CYFR's folder.
func (s *Service) waysOf(ctx context.Context, ask WaysAsk) answer {
	w := s.Ways(ctx, s.Folder, ask)
	return answer{Folder: s.Folder, Ways: &w}
}

// awaitSetup answers the setup begun once it changed past the chooser's
// seen, or at once with none begun. A lock ends the wait.
func (s *Service) awaitSetup(ctx context.Context, epoch uint64, req request) answer {
	for {
		s.mu.Lock()
		if s.ended {
			s.mu.Unlock()
			return answer{ended: true}
		}
		if s.epoch != epoch {
			s.mu.Unlock()
			return answer{Error: lockedSentence}
		}
		if s.setting == nil || s.setting.Seq != req.Seen {
			a := answer{Setup: s.settingNow()}
			s.mu.Unlock()
			return a
		}
		woken := s.waitWoken()
		s.mu.Unlock()
		select {
		case <-woken:
		case <-ctx.Done():
			return answer{Error: "The app's connection stopped. Quit it and open it again."}
		}
	}
}

// remember adds the CYFR set up in folder to the list, at the address its
// reading names, as the one selected last, as opening it does
// (shell.Selection): the chooser then offers it. An app that reads no
// folder (Local nil) remembers none.
func (s *Service) remember(folder string) error {
	if s.Local == nil {
		return nil
	}
	if s.Box == "" && s.account() == nil {
		return nil // signed out meanwhile: no one's list to keep it in
	}
	l, err := s.Local(folder)
	defer l.end()
	var sel *shell.Selection
	if err == nil {
		sel, err = s.homes().SelectLocal(l.Shell.Address, folder, l.Home, shell.Typed)
	}
	if err == nil {
		err = sel.Commit()
	}
	if err != nil {
		return fmt.Errorf("CYFR is set up in %s, but this computer could not remember it (%v)", folder, err)
	}
	s.mu.Lock()
	s.changed()
	s.mu.Unlock()
	return nil
}

// openFolder opens the CYFR set up in the folder the page shows, the
// person's press of Open CYFR, or the chooser that pressed Set up and
// start, at its end: only while all the page showed is so (stale), and
// never while a setup there is still running.
func (s *Service) openFolder(ctx context.Context, epoch uint64, req request) answer {
	run, refused := s.begin(ctx, req, "")
	if refused != nil {
		return *refused
	}
	defer s.finish()
	folder := s.Folder
	s.mu.Lock()
	setting := s.settingNow()
	s.mu.Unlock()
	if setting != nil && !setting.Done && setting.Error == "" {
		return answer{Setup: setting, Error: "CYFR is still being set up here."}
	}
	if s.Local == nil {
		return answer{Error: "CYFR is not set up in " + folder + "."}
	}
	l, err := s.Local(folder)
	if err != nil {
		return answer{Error: fmt.Sprintf("The app cannot read the CYFR in %s (%v).", folder, err)}
	}
	// This holds the reading until the service takes it as it opens.
	defer l.end()
	return s.openLocal(run, epoch, folder, &l, shell.Typed)
}

// HomeReady is main's home-ready for an attempt at home: the one waiting,
// or nothing.
func (s *Service) HomeReady(home string, attempt uint64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stale(request{Home: home, Attempt: attempt, carries: mainCarries[TypeHomeReady]}) != nil {
		return
	}
	select {
	case s.ready <- struct{}{}:
	default:
	}
}

// Lock locks the device in whatever state it is and says so to main: in the
// app its account, whose key only its PIN, its passphrase or the system's
// prompt opens again, or with nobody's key open the sign-in under way (shut);
// on a box's screen its shell, which erases its key and every proof a page
// holds, open channel or not. The time since the last lock ends, so every
// chooser request begun in it, in discovery or awaiting main's home-ready,
// publishes nothing more.
func (s *Service) Lock(why string) {
	if s.Box == "" {
		s.shut(false, "")
		return
	}
	s.lock(why, false)
}

// End locks as cyfr ends, whatever ends it, and says nothing to main,
// which hears the end itself: an end is no lock of the person's, and main
// forgets a sign-in at none.
func (s *Service) End() {
	// Ended and woken in one hold: a wait checks ended in the hold it
	// parks in, so none parks past it.
	s.mu.Lock()
	s.ended = true
	s.wake()
	joining, opening, who, connecting := s.joining, s.opening, s.who, s.connecting
	s.joining, s.opening, s.arriving = nil, nil, nil
	s.mu.Unlock()
	joining.close()
	opening.end()
	s.lock("", false)
	s.retiring.Wait()
	if who != nil {
		if connecting != nil {
			<-connecting
		}
		who.key.Erase()
	}
	// A departure in flight is retiring the shell it left (Leave): the end
	// waits for that retirement, which its own bounds end (the shell's
	// lock: its sessions told within 5 s, its channel closed), and adds
	// none of its own.
	s.mu.Lock()
	departed := s.departed
	s.mu.Unlock()
	if departed != nil {
		<-departed
	}
	s.endUpdates()
}

// Leave is main's leave numbered id: the device locks and lets go of the
// CYFR open, every session of the device's there ended, and only then is
// main told left, with id.
func (s *Service) Leave(id uint64) {
	s.lock("", true)
	s.mu.Lock()
	ended := s.ended
	s.mu.Unlock()
	if !ended {
		s.Tell(Message{Type: TypeLeft, ID: id})
	}
}

// lock is Lock, which lets go of the CYFR open as well when leave says to
// (main's leave): the list stays as it is. Its one step (lockStep) is
// reached through the open shell's lock, which hides first, or at once
// where none is open.
func (s *Service) lock(why string, leave bool) {
	s.mu.Lock()
	sh, here, linked, letGo := s.sh, s.here, s.linked, leave || s.ended
	var departed chan struct{}
	if leave {
		s.letGo()
		if sh != nil {
			departed = make(chan struct{})
			s.leaving, s.departed = sh, departed
		}
	}
	s.mu.Unlock()
	if departed != nil {
		defer func() {
			s.mu.Lock()
			if s.departed == departed {
				s.leaving, s.departed = nil, nil
			}
			s.mu.Unlock()
			close(departed)
		}()
	}
	// Everything begun for the CYFR here ends as the app lets go of it,
	// once the lock's one entry has run (locked, hidden, the CYFR told),
	// and on a panic in it too: the lock holds it from here.
	if letGo {
		defer here.end()
		defer linked.close()
	}
	if sh != nil {
		// The shell's lock hides the screen (Restart, lockStep) before it
		// tells its CYFR, which every lock does.
		sh.Lock(why)
	} else {
		s.lockStep(nil)
	}
}

// letGo lets go of the CYFR open, under s.mu.
func (s *Service) letGo() {
	s.sh, s.pages, s.here, s.linked, s.committed = nil, nil, nil, nil, Message{}
	s.changed()
}

// past ends the time since the last lock, under s.mu: every chooser request
// begun in it, in discovery or awaiting main's home-ready, publishes nothing
// more, and what the chooser held for one is dropped.
func (s *Service) past() {
	s.epoch++
	if s.stop != nil {
		s.stop()
	}
	// The request a link's CYFR was asked with is the chooser's: its tunnel
	// closes, nothing of it held (unjoin).
	if j := s.joining; j != nil {
		s.joining = nil
		go j.close()
	}
	s.dropShown()
	s.anotherCYFR()
	if s.pages == nil {
		s.ready, s.selecting, s.current = nil, "", 0
	}
	s.wake()
}

// lockStep is every lock's one step in the service, reached by the
// service's own locks and by its shell's (Config.Restart): in one hold of
// s.mu the time since the last lock ends (past), and main is told locked,
// naming the CYFR committed, through the screen's hide where there is one
// (Hide), which marks what it shows first and waits on nothing; at the
// service's end, ending in its place, once, and nothing after it. Nothing of
// a later selection can be told before it. A lock of a shell the service
// holds no more, neither open nor being left, is no lock of the service's.
//
// In the app a lock of the open shell's is its connection ended: the app
// lets go of that CYFR, and the chooser main then shows opens it again, the
// account's key still open. An account signed out or locked is shut's, which
// tells main itself.
func (s *Service) lockStep(from *shell.Shell) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if from != nil && from != s.sh && from != s.leaving {
		return
	}
	if s.Box == "" && from != nil && from == s.sh {
		s.letGo()
		s.began = false
	}
	s.past()
	if s.Box != "" {
		s.changed()
	}
	m := s.committed
	m.Type = TypeLocked
	switch {
	case s.signing != nil: // signed-out said it
	case s.ended && (s.Hide == nil || s.over):
	case s.ended:
		s.over = true
		s.Hide(func() { s.Tell(Message{Type: TypeEnding}) })
	case s.Hide != nil:
		s.Hide(func() { s.Tell(m) })
	default:
		s.Tell(m)
	}
}

// Run reads main's messages from in until shutdown or the end of in,
// which end it (End); a line that is not one of main's messages ends it
// with its refusal.
func (s *Service) Run(in io.Reader) error {
	lines := bufio.NewScanner(in)
	lines.Buffer(make([]byte, 0, 4096), MaxLine+1)
	for lines.Scan() {
		m, err := ReadFromMain(lines.Bytes())
		if err != nil {
			s.End()
			return err
		}
		switch m.Type {
		case TypeHomeReady:
			s.HomeReady(m.Home, m.Attempt)
		case TypeLock:
			s.Lock("Locked.")
		case TypeLeave:
			s.Leave(m.ID)
		case TypeShutdown:
			s.End()
			return nil
		case TypeForget:
			s.Forget(m.Home)
		case TypeSignOut:
			s.SignOut()
		case TypeAccountDone:
			s.AccountDone(m.ID, m.Fragment)
		case TypeAccountFailed:
			s.AccountFailed(m.ID)
		case TypeUpdate:
			s.Yes(m.Offer)
		case TypeUpdatePressed:
			s.Press(m.Step)
		case TypeUpdateClosed:
			s.CloseCard()
		case TypeName:
			s.Name(m.Home, m.Name)
		}
	}
	s.End()
	if err := lines.Err(); err != nil {
		return errors.Join(refuse("size"), err)
	}
	return nil
}
