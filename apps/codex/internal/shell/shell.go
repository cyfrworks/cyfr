// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package shell is a device of a person's account: the pages that make its
// key, make the account or add the key to one, unlock it with the person's
// PIN (or passphrase) and lock it again, confirm a sensitive change
// freshly and add a passkey a browser asks for to the account, served on
// literal loopback to a box's screen or the CYFR app. Through the device
// channel the device proves the person to a CYFR.
//
// The CYFR app's account is the app's, not a CYFR's: one Shell signs in to
// it (SignIn), the app holds its key open, and the Shell at each CYFR
// borrows that key (Config.Held), so nothing is typed there.
//
// The PIN opens the device's key (internal/holder) in this package alone
// and goes nowhere else:
// a CYFR receives only signatures, never a PIN, a passphrase or anything
// derived from one. One key serves every CYFR; each CYFR admits it once,
// by its hello, and from then the device connects under the certificate
// that CYFR issued. An unlock opens the channel, asks the CYFR to reserve
// a session (session.unlock), signs that reservation and hands the
// browser the CYFR's one-time ticket in a fragment; the shell pre-signs
// the lock of exactly that session and keeps it in memory. A lock, from
// the visible Lock, five minutes without local input, a suspend, the
// browser's exit or the shell's own, submits those proofs, closes the
// channel (which ends every session it holds at the CYFR), erases the key
// and starts the browser again on the lock page. It waits for no work in
// flight: it ends that work's generation first (generation). A shell that dies without
// locking leaves sessions that expire within 60 seconds at the CYFR, as
// nothing renews them.
package shell

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/disk"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/presence"
	"github.com/cyfr/codex/internal/refusal"
)

// Config is one device's shell at one CYFR.
type Config struct {
	// Address is the CYFR's origin, as its certificates name it.
	Address string
	// Client reaches the CYFR, the directory and the registry.
	Client *http.Client
	// Record is the device key's record; an account being made is kept
	// beside it until it is done.
	Record string
	// Clients keeps the client this device is at this CYFR.
	Clients ClientStore
	// Directory is the directory an account is made at and a name is
	// looked up through: cyfr.run unless CYFR_DIRECTORY_URL names another.
	Directory string
	// DataDir is the CYFR's actual data directory, whose volume the
	// detection reads.
	DataDir string
	// SetupToken answers the setup token a first hello brings, or "", so
	// it never travels in an argument, and the transport that hello goes
	// by, bound to what the token was read of (nil, Client's own). A
	// device whose .env holds the token whether or not anyone is set up (a
	// box's screen, the CYFR app at a CYFR on its own computer) answers it
	// from one reading, only while that reading says no one is set up and
	// names this shell's Address.
	// Its first hello then brings it whether the device made its account
	// here or was added to one, since the installation's first person
	// binds it whoever they are; otherwise it brings none, and the CYFR's
	// door decides. Unset, a first hello brings none.
	SetupToken func(context.Context) (token string, through http.RoundTripper)
	// Invitation is the code of the invitation's link this device was
	// given at the CYFR, or "": a first hello that brings no setup token
	// brings it, and a device admitted there already says a hello under it
	// before connecting (a chat's invitation), the CYFR letting the
	// person in, or into the chat, by it. It is dropped with the setup
	// token once a hello is admitted, or once the hello it came in is
	// refused for good, and spent then from the entry that keeps it
	// (Clients, ClientRecord.Link).
	Invitation string
	// Ask asks a CYFR reached by its link to let this computer in, as
	// Connect does (link.Tunnel.Ask): link.ErrNotLetIn is its silence. nil
	// for any other CYFR.
	Ask func(context.Context) error
	// Style is the pages' style; "" is the box's screen's.
	Style string
	// Wrap is the key this system's key store keeps for the person, which
	// opens a key encrypted under it (holder.Record.ByStore), nil for a
	// system that keeps none. ByStore makes a key here so, with no PIN,
	// where the system can also ask whether they are there.
	Wrap    []byte
	ByStore bool
	// Prove asks the person, by the system's own prompt, to show they are
	// there, before a key Wrap opens is opened again; presence.Prove unless
	// a test replaces it.
	Prove func(ctx context.Context, reason string) error
	// Held, in the CYFR app, is its account's key, which the app holds open
	// for its every CYFR: Open connects with it, and no lock of this shell
	// erases it.
	Held *holder.Key
	// Lost, in the CYFR app, is told once a channel that ended under this
	// shell has been closed.
	Lost func()
	// SignIn makes this the app's sign-in, at no CYFR; nil for any other.
	SignIn *SignIn
	// Passphrase holds the passphrase a software setup showed for every
	// shell of one run of the program (the CYFR app's or a box's screen),
	// so a setup left and come back to keeps the one it showed; nil holds
	// it for this shell alone.
	Passphrase *Passphrase
	// Restart hides what is on the screen and shows a fresh lock page, as
	// every lock begins: it returns at once, waiting on nothing.
	Restart func()
	// Opened is told each time the channel opens, the device unlocked
	// (Unlocked is then true), the shell held: it returns at once, waiting
	// on nothing. nil tells nothing.
	Opened func()
	// Unwatched is set for a device that locks itself (a box's screen): why
	// it may not be unlocked now, or "" while what would lock it is known
	// to work. While it says why, nothing unlocks and the pages show that.
	Unwatched func() string
	// Warning, read as each page is drawn, is one sentence the device's
	// pages show among their warnings, or "": something its own program
	// knows may keep it from working as it should (cmd's screen: the app's
	// release beside the CYFR's). Nil is none.
	Warning func() string
	// KeyElsewhere, where it is not "", is the sentence a device with no
	// key shows where this shell may not make the key, and the refusal of
	// every try to make one here: a box's screen makes its one key at its
	// own CYFR alone, so no one at the box makes it at another CYFR first.
	// "" makes it here.
	KeyElsewhere string
	// DisplayName is the name the CYFR lists this device by.
	DisplayName string
	// Detect reads the disks; disk.Detect unless a test replaces it.
	Detect func(dataDir string) disk.Report
	// Now is the clock; time.Now unless a test replaces it.
	Now func() time.Time
	// Chip is whether this machine offers a chip to hold its key;
	// holder.ChipPresent unless a test replaces it, so no test reaches the
	// machine's own TPM.
	Chip func() bool
}

// writeJSON replaces path in one step: a private temporary file in the
// same directory, renamed over it.
func writeJSON(path string, v any) error {
	raw, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(raw)
	if err = errors.Join(err, tmp.Sync(), tmp.Close()); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

// createJSON writes path only where nothing is: a private temporary file in
// the same directory, linked at path, which fails (fs.ErrExist) when path
// exists, so the first writer wins whole.
func createJSON(path string, v any) error {
	raw, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(raw)
	if err = errors.Join(err, tmp.Sync(), tmp.Close()); err != nil {
		return err
	}
	return os.Link(tmp.Name(), path)
}

// PendingConfirm is a confirmation the shell drew: the CYFR's record, as
// fetched over the channel, and when it was drawn.
type PendingConfirm struct {
	Ref       string
	Operation string
	Preview   map[string]any
	Asker     map[string]any
	Words     *Words
	// OneStep is the CYFR's word, from its stored record alone, that this
	// device's own press asked for a change CYFR ships: its proof's system
	// prompt is the one step, and no window is shown where the device has
	// one (confirmation.pending's one_step).
	OneStep bool
	drawn   time.Time
}

// Words are what a person reads of a change waiting for their
// confirmation, as its operation declares them (Prima.Operation) and the
// CYFR's record carries them: a title that starts a question, one
// sentence, and the label of each detail its preview names.
type Words struct {
	Title    string            `json:"title"`
	Sentence string            `json:"sentence"`
	Labels   map[string]string `json:"labels"`
}

// Question is the change as its page asks it: its words' title, or its
// operation's name where it declares none, then the resource its
// preview names when it names one, and a question mark.
func (p *PendingConfirm) Question() string {
	title := p.Operation
	if p.Words != nil && p.Words.Title != "" {
		title = p.Words.Title
	}
	if r, ok := p.Preview["resource"].(string); ok && r != "" {
		return title + " " + r + "?"
	}
	return title + "?"
}

// Reason is the change as the system's own prompt names it, which reads
// "CYFR is trying to …": its words' question, its first letter in lower
// case ("add the program antigravity"), or for an operation that declares
// no words, its name quoted after "confirm".
func (p *PendingConfirm) Reason() string {
	q := strings.TrimSuffix(p.Question(), "?")
	if p.Words == nil || p.Words.Title == "" {
		return "confirm “" + q + "”"
	}
	r, n := utf8.DecodeRuneInString(q)
	return string(unicode.ToLower(r)) + q[n:]
}

// Asked is who asked for the change, in the words Prism's card says it
// (PrismWeb.SystemLayer's asked_by), from the name the CYFR's record gives
// the client that asked: "" where it names none this device can say.
func (p *PendingConfirm) Asked() string {
	kind, _ := p.Asker["kind"].(string)
	name, _ := p.Asker["name"].(string)
	switch {
	case kind == "key" && name != "":
		return "the API key " + name
	case kind == "key":
		return "an API key"
	case kind == "client":
		return "a paired device"
	case kind == "frame" && name != "":
		return "the tincture " + name
	case kind == "frame":
		return "a tincture"
	case kind == "session" && name == "unlock":
		return "the CYFR app"
	case kind == "session" && name == "passkey":
		return "a browser signed in with a passkey"
	case kind == "session" && name == "device":
		return "a browser signed in with a device of your account"
	case kind == "session":
		return "a signed-in browser"
	case kind == "unbound" && name != "":
		return "a request at " + name
	}
	return ""
}

// PendingPasskey is a passkey a browser asks to add to the account, as the
// shell drew it from the CYFR: its ref, the key read as the log reads one,
// the short code derived here from its kid, the digest of the whole key
// (every field its add_key holds) that the page's form carries back, and
// when it was drawn.
type PendingPasskey struct {
	Ref    string
	Key    account.Key
	Code   string
	Digest string
	drawn  time.Time
}

// keyDigest is the digest a passkey page binds its approval to: SHA-256 of
// the JCS bytes of the key's whole map, unpadded base64url.
func keyDigest(k account.Key) string {
	raw, err := account.JCS(k.Map())
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(raw)
	return account.B64(sum[:])
}

// making is an account being made from this device: the attempt, the
// recovery key (in memory alone), the recovery code shown until it is said
// saved, and whether its name was taken meanwhile.
type making struct {
	attempt account.Attempt
	key     ed25519.PrivateKey
	code    string
	saved   bool
	taken   bool
}

// Shell is the device's state: its key record, its client at this CYFR,
// at most one key open and its channel, the lock proofs of the sessions it
// holds, an account being made, and what the next page says.
//
// One action at a time holds mu, through whatever it asks of Docker, the
// CYFR and the account service. So neither of what never waits for one
// takes it as an action does: a page that shows only what the shell knows
// is drawn from shown, what that was as mu was last released, and a lock
// ends the generation every action in flight began in (generation) before
// it takes mu.
type Shell struct {
	cfg Config

	mu    shellLock
	shown atomic.Pointer[shownState]
	// open is whether the channel stands, read without mu: it ends as the
	// lock that closes it does.
	open atomic.Bool

	genMu sync.Mutex
	gen   *generation

	rec  *holder.Record
	here ClientRecord
	// key is the open key: unlocked while ch stands, or held from a setup
	// until its first connection; bound is the account a key held for the
	// app's sign-in may be on, since a way in offered it there (offer).
	key     *holder.Key
	bound   string
	ch      *Channel
	locks   []map[string]any
	renewal *time.Timer
	notice  string
	// typed is the name given last to get one, to sign in by or to approve
	// this device on, drawn into its field again where that page is shown
	// after a refusal.
	typed string
	// unreached marks a lock CYFR's going away made, or an unlock that met
	// its silence over the link, while its sentence is the notice: a
	// reading that finds CYFR answering again clears both, only for the
	// one it was begun after (reached). Each takes the next mark, from
	// losses.
	unreached, losses uint64
	making            *making
	// unfinished is an account being made that a run before this one
	// saved.
	unfinished *account.Attempt
	// terms is the policy a new account accepts, once the directory named
	// one; configured is whether the directory's configuration was read;
	// text is the terms last read at a policy's URL.
	terms      *account.Policy
	configured bool
	text       *termsText
	confirm    *PendingConfirm
	passkey    *PendingPasskey
	// proof is what the page that typed the PIN holds: 32 random bytes,
	// drawn when a typed PIN opens the key (issueProof) and replaced by the
	// next one or a lock. The ticket and the recovery code go only to a
	// request that carries it (holds).
	proof []byte
	// again is the app's sign-in page shown again, as the passkey's page
	// ended without signing anyone in (Ended), until another try or Back;
	// unused is that page's ending with no passkey used.
	again, unused bool
}

// shownState is what a page read draws without mu: the view as a plain
// read is shown it, so no secret, and what was read of the account
// service's configuration.
type shownState struct {
	view       View
	terms      *account.Policy
	configured bool
	text       *termsText
	unreached  uint64
}

// termsText is the text of the terms policy's URL served.
type termsText struct {
	policy account.Policy
	terms  account.Terms
}

// A generation is the time between two locks. An action belongs to the one
// it began in, and changes nothing once that one ended: not the state, the
// notice, the view, the channel, a ticket or a session. It is compared
// under mu, as the action takes the shell and again after each wait before
// what the wait changes (current). What ended the action's own context,
// the person, its deadline or the lock, decides nothing there.
//
// A lock ends the generation before it takes the shell, and the next
// begins once the last lock waiting has locked, so an action begun
// meanwhile begins in one that ended.
type generation struct {
	ended context.Context
	end   context.CancelFunc
	// locks is under Shell.genMu: the locks that ended it and have not
	// locked yet.
	locks int
}

func newGeneration() *generation {
	g := &generation{}
	g.ended, g.end = context.WithCancel(context.Background())
	return g
}

func (g *generation) live() bool { return g.ended.Err() == nil }

// underway is one action: the generation it began in, and what was seen of
// its waits for the shell. took is that it took the shell for its work,
// which clearing the last notice is not (Begin): from then on its deadline
// is its work's failure, told as that, and a free shell is still its to
// say so. outwaited is that its time ran out as it waited for a shell
// another held: it takes nothing more, and is told of that wait where it
// never took the shell (waitedOut).
type underway struct {
	g               *generation
	took, outwaited bool
}

type underwayKey struct{}

func underwayOf(ctx context.Context) *underway {
	a, _ := ctx.Value(underwayKey{}).(*underway)
	return a
}

func generationOf(ctx context.Context) *generation {
	if a := underwayOf(ctx); a != nil {
		return a.g
	}
	return nil
}

// waitedOut is whether ctx's action's time ran out waiting for the shell,
// its work not begun: the one failure told as a busy device.
func waitedOut(ctx context.Context) bool {
	a := underwayOf(ctx)
	return a != nil && a.outwaited && !a.took
}

// stale is whether ctx's action began before a lock.
func stale(ctx context.Context) bool {
	g := generationOf(ctx)
	return g != nil && !g.live()
}

// shellLock is the shell's one lock. An action's wait for it ends on that
// action's own context and on the end of its generation (lockFor); a lock
// alone waits for nothing but it (Lock). It publishes what the shell knows
// each time it is released.
type shellLock struct {
	held chan struct{}
	// by is the generation of the action holding it, nil for a lock.
	by        *generation
	releasing func()
	// waiting is called as an action finds it held, for a test to see.
	waiting func()
}

func (l *shellLock) Lock() { l.held <- struct{}{} }

// errWaitedOut is a wait for the held shell that the action's deadline
// ended: no other failure says that this device was busy.
var errWaitedOut = errors.New("waited for this device past the action's time")

// lockFor takes the shell in g. It waits only where the shell is held,
// and late is an action that took it before: with its time over, that one
// still takes a free shell, which is no wait.
func (l *shellLock) lockFor(ctx context.Context, g *generation, late bool) error {
	select {
	case l.held <- struct{}{}:
	default:
		if err := ctx.Err(); err != nil {
			return err
		}
		l.waiting()
		select {
		case l.held <- struct{}{}:
		case <-ctx.Done():
			return waitEnded(ctx)
		case <-g.ended.Done():
			return errLocked
		}
		if ctx.Err() != nil {
			<-l.held
			return waitEnded(ctx)
		}
	}
	if !g.live() {
		<-l.held
		return errLocked
	}
	if err := ctx.Err(); err != nil && !late {
		<-l.held
		return err
	}
	l.by = g
	return nil
}

// waitEnded is the failure of a wait that ctx's end ended.
func waitEnded(ctx context.Context) error {
	if err := ctx.Err(); !errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	return errWaitedOut
}

func (l *shellLock) Unlock() {
	l.releasing()
	l.by = nil
	<-l.held
}

// A test stands in for these, to end a generation as either runs.
var (
	loadRecord = holder.Load
	openKey    = (*holder.Record).Open
)

// New is a shell over cfg's key record, locked.
func New(cfg Config) (*Shell, error) {
	if cfg.Detect == nil {
		cfg.Detect = disk.Detect
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	// No request follows a redirect: the setup token, every proof and
	// every signed write are for the service they were made for, and a
	// redirect elsewhere is refused as that service's answer.
	client := http.Client{}
	if cfg.Client != nil {
		client = *cfg.Client
	}
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	cfg.Client = &client
	if cfg.DisplayName == "" {
		cfg.DisplayName = "CYFR screen"
	}
	if len(cfg.DisplayName) > 64 {
		cfg.DisplayName = strings.ToValidUTF8(cfg.DisplayName[:64], "")
	}
	if cfg.Chip == nil {
		cfg.Chip = holder.ChipPresent
	}
	if cfg.Style == "" {
		cfg.Style = style
	}
	if cfg.Prove == nil {
		cfg.Prove = presence.Prove
	}
	if cfg.Restart == nil {
		cfg.Restart = func() {}
	}
	if cfg.Opened == nil {
		cfg.Opened = func() {}
	}
	if cfg.Passphrase == nil {
		cfg.Passphrase = &Passphrase{}
	}
	if cfg.Unwatched == nil {
		cfg.Unwatched = func() string { return "" }
	}
	if cfg.SetupToken == nil {
		cfg.SetupToken = func(context.Context) (string, http.RoundTripper) { return "", nil }
	}
	if cfg.Directory == "" {
		cfg.Directory = account.DefaultDirectory
	}
	if cfg.Clients == nil && cfg.SignIn == nil {
		entry, err := Homes(filepath.Join(filepath.Dir(cfg.Record), "homes.json")).Entry(cfg.Address)
		if err != nil {
			return nil, fmt.Errorf("this device's list of CYFRs cannot be read (%v)", err)
		}
		cfg.Clients = entry
	}
	s := &Shell{cfg: cfg, gen: newGeneration()}
	s.mu.held, s.mu.releasing, s.mu.waiting = make(chan struct{}, 1), s.publish, func() {}
	rec, err := holder.Load(cfg.Record)
	switch {
	case err == nil:
		s.rec = rec
	case !errors.Is(err, fs.ErrNotExist):
		return nil, fmt.Errorf("this device's key record %s cannot be read (%v)", cfg.Record, err)
	}
	if cfg.Clients != nil {
		if s.here, err = cfg.Clients.Load(); err != nil {
			return nil, fmt.Errorf("this device's standing at %s cannot be read (%v)", cfg.Address, err)
		}
	}
	if s.unfinished, err = s.readAttempt(); err != nil {
		return nil, fmt.Errorf("the account this device was making cannot be read (%v)", err)
	}
	if in := cfg.SignIn; in != nil && in.Leave == nil && s.rec != nil && s.rec.Identifier == "" && s.unfinished == nil {
		// A key made for a sign-in that pages before these began, a run
		// before this one or pages a lock ended, and that no account was
		// begun for: what held it open is gone, so the sign-in begins
		// again with a new one.
		if err := os.Remove(cfg.Record); err != nil {
			return nil, fmt.Errorf("this device's key record %s cannot be given up (%v)", cfg.Record, err)
		}
		s.rec, s.notice = nil, "Your sign-in was not finished, so it begins again."
	}
	s.publish()
	return s, nil
}

// readAttempt is the account being made that is kept beside the key, or
// nil for none.
func (s *Shell) readAttempt() (*account.Attempt, error) {
	var a account.Attempt
	raw, err := os.ReadFile(s.attemptPath())
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return nil, nil
	case err != nil:
		return nil, err
	case json.Unmarshal(raw, &a) != nil || a.Identifier == "":
		return nil, errors.New("it is not an account being made")
	}
	return &a, nil
}

// refresh reads the key record and the account being made again before a
// first-use action, so a shell acts on what this machine keeps now:
// another first use (a restarted screen) may have
// made the key, listed it in an account or begun an account since this
// shell read them. A key it did not make is the one it uses from here,
// and what it held for another key (a key held open, an account it was
// making) is dropped. A shell whose channel stands acts on its own key.
func (s *Shell) refresh() {
	if s.ch != nil {
		return
	}
	rec, err := loadRecord(s.cfg.Record)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return
	}
	if !s.current() {
		return
	}
	if rec == nil || s.rec == nil || !bytes.Equal(rec.PublicKey, s.rec.PublicKey) {
		if s.key != nil {
			s.key.Erase()
			s.key, s.bound = nil, ""
		}
		if s.making != nil {
			clear(s.making.key)
			s.making = nil
		}
	}
	s.rec = rec
	if s.making == nil {
		if a, err := s.readAttempt(); err == nil {
			s.unfinished = a
		}
	}
}

// keyElsewhere refuses making the key in a shell that may not
// (Config.KeyElsewhere), saying where it is made, before anything is asked
// of the chip, the account service or the PIN. The caller holds the shell.
func (s *Shell) keyElsewhere() bool {
	if s.cfg.KeyElsewhere == "" {
		return false
	}
	s.say("%s", s.cfg.KeyElsewhere)
	return true
}

// madeElsewhere says this shell uses the key another first use made.
func (s *Shell) madeElsewhere() {
	s.say("Another screen on this machine made its key first, and this one uses that key: unlock it with that one's PIN or passphrase.")
}

func (s *Shell) attemptPath() string {
	return filepath.Join(filepath.Dir(s.cfg.Record), "attempt.json")
}

// errOtherAttempt is an account another first use on this machine began
// making with the same key first.
var errOtherAttempt = errors.New("another account is being made with this key")

// saveAttempt keeps the account being made: its first save only where no
// attempt is kept, so two first uses never make two accounts for one key,
// and every later save over its own.
func (s *Shell) saveAttempt(a account.Attempt) error {
	if !s.current() {
		return errLocked
	}
	if s.unfinished == nil || s.unfinished.Identifier != a.Identifier {
		err := createJSON(s.attemptPath(), a)
		if errors.Is(err, fs.ErrExist) {
			if held, _ := s.readAttempt(); held == nil || held.Identifier != a.Identifier {
				return errOtherAttempt
			}
			err = writeJSON(s.attemptPath(), a)
		}
		if err != nil {
			return err
		}
		s.unfinished = &a
		return nil
	}
	if err := writeJSON(s.attemptPath(), a); err != nil {
		return err
	}
	s.unfinished = &a
	return nil
}

// issued is what this CYFR's certificate says of this device's client.
type issued struct {
	Audience   string `json:"audience"`
	Kid        string `json:"kid"`
	Identifier string `json:"identifier"`
	Athanor    string `json:"athanor"`
	ClientID   string `json:"client_id"`
	NotBefore  int64  `json:"not_before"`
	ExpiresAt  int64  `json:"expires_at"`
}

func readIssued(cert json.RawMessage) issued {
	var i issued
	_ = json.Unmarshal(cert, &i)
	return i
}

// certified is whether the certificate held here is for this CYFR's
// address, this key and this account: one issued under the address CYFR
// had before a change of address, or for a key this machine no longer
// keeps, is not used, and the device says hello again.
func (s *Shell) certified() bool {
	i := readIssued(s.here.Certificate)
	return len(s.here.Certificate) > 0 && i.Audience == s.cfg.Address &&
		i.Kid == account.Kid(s.rec.PublicKey) && i.Identifier == s.rec.Identifier &&
		i.ClientID == s.here.ClientID
}

func (s *Shell) binding() Binding {
	return Binding{Home: s.cfg.Address, Athanor: readIssued(s.here.Certificate).Athanor,
		ClientID: s.here.ClientID, DeviceKey: s.rec.PublicKey}
}

func (s *Shell) report() []string {
	return s.cfg.Detect(s.cfg.DataDir).Capabilities()
}

// Page names what the device shows now.
type Page string

const (
	// PageSetup is a device with no key.
	PageSetup Page = "setup"
	// PageEnroll is a key no account lists yet: its code, the address
	// that adds it, and the name of the account to add it to.
	PageEnroll Page = "enroll"
	// PageRecovery is an account being made, its recovery code shown
	// until it is said saved; nothing was sent yet.
	PageRecovery Page = "recovery"
	// PageAccount is an account whose submission waits: a try again.
	PageAccount Page = "account"
	// PageName is an account whose name someone took meanwhile.
	PageName Page = "name"
	// PageResume is an account an earlier run began making: its recovery
	// code, typed, finishes it.
	PageResume   Page = "resume"
	PageLocked   Page = "locked"
	PageUnlocked Page = "unlocked"
	PageConfirm  Page = "confirm"
	PagePasskey  Page = "passkey"
)

// View is what a page draws.
type View struct {
	Page Page
	Kind holder.Kind
	// Store is whether the system's key store opens this device's key, or
	// would the one its setup makes, so that nothing is typed for it.
	Store   bool
	Chip    bool
	Notice  string
	Storage disk.Report
	// Passphrase is the passphrase a setup without a chip takes, and
	// Drawn whether one is drawn. A page shows it only in the answer to
	// the request that drew it (pageView).
	Passphrase string
	Drawn      bool
	// RecoveryCode is the code shown on PageRecovery, and Name the name of
	// the account being made, or on PageSetup and PageEnroll the name the
	// form typed last.
	RecoveryCode string
	Name         string
	// Terms is the address of the policy a new account accepts, once the
	// directory named one, TermsTitle and TermsText its text once read
	// there, and Accept whether the account being made waits for them to
	// be accepted (again).
	Terms      string
	TermsTitle string
	TermsText  string
	Accept     bool
	Confirm    *PendingConfirm
	Passkey    *PendingPasskey
	// Code is the key's short code while no account lists it, AddURL the
	// account page that adds it (a QR code's text), and Key its public
	// half, which that page's address carries.
	Code   string
	AddURL string
	Key    string
	// Unreached is a lock page whose lock CYFR's going away made, or whose
	// unlock met its silence over the link, until CYFR answers again.
	Unreached bool
	// Request is this computer's request to a CYFR reached by its link,
	// with the code and check beside it, on a lock page.
	Request, RequestCode, RequestCheck string
	// Service is the account service's origin: the add page is at it,
	// which the device that approves must show beside the code, and so
	// are the pages that remove a key whose PIN or passphrase is lost.
	Service string
	// Again is the app's sign-in page shown in place of the first, as the
	// passkey's page ended without signing in or a way in gave its key up,
	// and Unused that the passkey's page ended with no passkey used
	// (Shell.Ended). Phone is the key held for it shown to the approval's
	// page (Shell.phone).
	Again, Unused, Phone bool
}

// View is the page the device shows now, and the notice of the last
// action or lock, which stays until the next action. A setup without a
// chip draws its passphrase at the first View; the pages read pageView,
// which draws nothing.
func (s *Shell) View() View {
	_, give, ok := s.take(context.Background())
	if !ok {
		return s.shownView()
	}
	defer give()
	if s.rec == nil && !s.cfg.Chip() && s.cfg.KeyElsewhere == "" {
		s.newPassphrase()
	}
	return s.view()
}

// pageView is View as the pages draw it for a request carrying proof: the
// recovery code only when proof is the current one, compared under the
// same lock that reads the code. It is false where the action could not
// take the shell.
func (s *Shell) pageView(ctx context.Context, proof []byte) (View, bool) {
	_, give, ok := s.take(ctx)
	if !ok {
		return View{}, false
	}
	defer give()
	v := s.view()
	if !s.holds(proof) {
		v.RecoveryCode = ""
	}
	v.Passphrase, v.Confirm, v.Passkey = "", nil, nil
	return v, true
}

// shownView is pageView for a plain read, waiting for no action in
// flight: what the shell knew as it was last released.
func (s *Shell) shownView() View {
	return s.onThisMachine(s.shown.Load().view)
}

// publish keeps what a plain read is shown. The caller holds the shell.
func (s *Shell) publish() {
	v := s.known()
	v.RecoveryCode, v.Passphrase, v.Confirm, v.Passkey = "", "", nil, nil
	s.shown.Store(&shownState{view: v, terms: s.terms, configured: s.configured, text: s.text, unreached: s.unreached})
}

// confirmView is pageView for the request that names ref: a drawn
// confirmation's preview goes only to a request naming its reference, the
// one the CYFR handed the page that asked, never to a plain read.
func (s *Shell) confirmView(ctx context.Context, ref string) (View, bool) {
	_, give, ok := s.take(ctx)
	if !ok {
		return View{}, false
	}
	defer give()
	v := s.view()
	v.RecoveryCode, v.Passphrase, v.Confirm, v.Passkey = "", "", nil, nil
	if s.confirm != nil && ref != "" && s.confirm.Ref == ref {
		v.Confirm = s.confirm
	}
	return v, true
}

// passkeyView is pageView for the request that names ref: a drawn
// passkey request and its code go only to a request naming its reference,
// the one Prism opened the window with, never to a plain read.
func (s *Shell) passkeyView(ctx context.Context, ref string) (View, bool) {
	_, give, ok := s.take(ctx)
	if !ok {
		return View{}, false
	}
	defer give()
	v := s.view()
	v.RecoveryCode, v.Passphrase, v.Confirm, v.Passkey = "", "", nil, nil
	if s.passkey != nil && ref != "" && s.passkey.Ref == ref {
		v.Page, v.Passkey = PagePasskey, s.passkey
	}
	return v, true
}

// drawPassphrase draws a new passphrase for a page's setup on a machine
// without a usable chip, replacing the one drawn before, and answers it
// for that request's answer alone; "" where the setup takes a PIN, or
// there is no setup.
func (s *Shell) drawPassphrase(ctx context.Context) string {
	_, give, ok := s.take(ctx)
	if !ok {
		return ""
	}
	defer give()
	s.refresh()
	if s.rec != nil || s.cfg.ByStore || (s.cfg.Chip() && s.passphrase() == "") || s.keyElsewhere() {
		return ""
	}
	if !s.current() {
		return ""
	}
	s.cfg.Passphrase.set("")
	return s.newPassphrase()
}

// issueProof draws a fresh proof, replacing any earlier one, and answers
// it as the page keeps it. The caller holds the shell.
func (s *Shell) issueProof() string {
	clear(s.proof)
	s.proof = make([]byte, 32)
	_, _ = rand.Read(s.proof) // crypto/rand.Read never fails, by its contract.
	return base64.RawURLEncoding.EncodeToString(s.proof)
}

// holds is whether proof, as a page sends it, is the current proof,
// compared in constant time. The caller holds the shell.
func (s *Shell) holds(proof []byte) bool {
	if len(s.proof) == 0 {
		return false
	}
	got := make([]byte, base64.RawURLEncoding.DecodedLen(len(proof)))
	n, err := base64.RawURLEncoding.Decode(got, proof)
	return err == nil && subtle.ConstantTimeCompare(got[:n], s.proof) == 1
}

func (s *Shell) view() View { return s.onThisMachine(s.known()) }

// onThisMachine adds to v what is read of this machine as a page is drawn.
// A CYFR elsewhere (no DataDir) keeps no data volume here, so its page
// shows none; the capability the CYFR is told still reads it unknown.
func (s *Shell) onThisMachine(v View) View {
	v.Storage, v.Chip = s.cfg.Detect(s.cfg.DataDir), s.cfg.Chip()
	if s.cfg.DataDir == "" {
		v.Storage.Data = ""
	}
	return v
}

// known is the page the shell's state gives. The caller holds the shell.
func (s *Shell) known() View {
	v := View{Notice: s.notice, Again: s.again, Unused: s.unused, Phone: s.key != nil && s.bound == toPhone}
	if s.terms != nil {
		v.Terms = s.terms.URL
		if s.text != nil && s.text.policy == *s.terms {
			v.TermsTitle, v.TermsText = s.text.terms.Title, s.text.terms.Markdown
		}
	}
	v.Store = s.cfg.ByStore
	if s.rec != nil {
		v.Kind, v.Store = s.rec.Kind, s.rec.ByStore()
	}
	if s.rec != nil && s.cfg.SignIn != nil {
		v.Name = s.rec.Handle
	}
	switch m := s.making; {
	case s.rec == nil:
		v.Page, v.Name = PageSetup, s.typed
		v.Passphrase = s.passphrase()
		v.Drawn = v.Passphrase != ""
	case m != nil && !m.saved:
		v.Page, v.RecoveryCode, v.Name = PageRecovery, m.code, m.attempt.Name
	case m != nil && m.taken:
		v.Page, v.Name = PageName, m.attempt.Name
	case m != nil:
		v.Page, v.Name = PageAccount, m.attempt.Name
		v.Accept = s.terms != nil && m.attempt.Accepted == ""
	case s.rec.Identifier == "" && s.unfinished != nil:
		v.Page, v.Name = PageResume, s.unfinished.Name
	case s.rec.Identifier == "":
		kid := account.Kid(s.rec.PublicKey)
		v.Page, v.Code, v.Key, v.Name = PageEnroll, account.ShortCode(kid), account.B64(s.rec.PublicKey), s.typed
		v.Service = account.Directory{URL: s.cfg.Directory}.Origin()
		v.AddURL = v.Service + "/account/add#key=" + v.Key +
			"&alg=ed25519&kind=device&code=" + v.Code
	case s.ch == nil:
		v.Page, v.Service, v.Unreached = PageLocked, account.Directory{URL: s.cfg.Directory}.Origin(), s.unreached != 0
		if k, err := link.ParseInstallKey(s.here.InstallKey); err == nil {
			p := link.InstallPublic(k)
			v.Request = link.Request(p)
			v.RequestCode, v.RequestCheck = link.Code(p)
		}
	case s.confirm != nil:
		v.Page, v.Confirm = PageConfirm, s.confirm
	case s.passkey != nil:
		v.Page, v.Passkey = PagePasskey, s.passkey
	default:
		v.Page = PageUnlocked
	}
	return v
}

// newPassphrase is the passphrase a software setup takes, drawn when none
// is and kept in memory until the setup takes it (Config.Passphrase).
func (s *Shell) newPassphrase() string {
	if p := s.passphrase(); p != "" {
		return p
	}
	p, err := holder.GeneratePassphrase()
	if err != nil {
		return ""
	}
	s.cfg.Passphrase.set(p)
	return p
}

// passphrase is the passphrase the setup showed, or "".
func (s *Shell) passphrase() string { return s.cfg.Passphrase.get() }

// Passphrase is the passphrase a software setup showed, in memory alone,
// held from its drawing until a setup makes the key with it or another is
// drawn in its place, and with it the program's run: a lock leaves it,
// since no key is made of it yet, and the setup page shows it no more.
// Its zero value holds none.
type Passphrase struct {
	mu sync.Mutex
	p  string
}

func (h *Passphrase) get() string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.p
}

func (h *Passphrase) set(p string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.p = p
}

// Begin clears the last notice as an action starts, and is whether it
// could: not one begun before a lock, and not one whose wait for the shell
// ran out.
func (s *Shell) Begin(ctx context.Context) bool {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return false
	}
	defer give()
	s.notice, s.unreached = "", 0
	underwayOf(ctx).took = false // its work has not begun
	return true
}

// say sets the sentence the next page shows, for an action whose
// generation is current.
func (s *Shell) say(format string, args ...any) {
	if s.current() {
		s.notice = fmt.Sprintf(format, args...)
	}
}

// tell is say for what a page's answer found once its action was done, where
// still, with one given, answers true: it is asked once no page's action runs
// and before another can.
func (s *Shell) tell(ctx context.Context, sentence string, still func() bool) {
	_, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if still == nil || still() {
		s.say("%s", sentence)
	}
}

// sentence is what the person reads for a failure, naming this device as
// the shell's Config does.
func (s *Shell) sentence(err error) string { return sentence(err) }

// Unbound is a Config.Client's refusal to connect where what it is bound
// to no longer holds: nothing was sent, and the person reads Sentence.
// Moved is the CYFR now named at another address or account service than
// this shell's, which a shell made afresh would follow. Lasting is a cause
// waiting does not cure, which the person has to act on.
type Unbound struct {
	Sentence string
	Moved    bool
	Lasting  bool
}

func (u *Unbound) Error() string { return u.Sentence }

// Sentence is what the person reads for err, a failure of this package's.
func Sentence(err error) string { return sentence(err) }

// sentence is what the person reads for a failure of this screen.
func sentence(err error) string {
	var locked unwatchedError
	if errors.As(err, &locked) {
		return string(locked)
	}
	var elsewhere elsewhereError
	if errors.As(err, &elsewhere) {
		return string(elsewhere)
	}
	var intent *IntentError
	var dir *account.DirectoryRefusal
	var refused *refusal.Error
	var unbound *Unbound
	var refusing *RefusingError
	switch {
	case errors.As(err, &unbound):
		return unbound.Sentence
	case errors.As(err, &refusing):
		unit := "seconds"
		if refusing.Seconds == 1 {
			unit = "second"
		}
		return fmt.Sprintf("CYFR is refusing attempts for the moment. Try again in %d %s.", refusing.Seconds, unit)
	case errors.As(err, &refused):
		return refused.Message
	case errors.Is(err, presence.ErrNotProved):
		return "This computer did not get your confirmation, so nothing was done. Try again."
	case errors.Is(err, errUnanswered):
		return "Nobody answered this computer's prompt, so nothing was done. Try again."
	case errors.Is(err, presence.ErrUnavailable):
		return fmt.Sprintf("This computer could not ask for your confirmation (%v). Check that its login password, Touch ID or Windows Hello is set up, then try again.", err)
	case errors.Is(err, holder.ErrWrongSecret), errors.Is(err, holder.ErrSecretShape):
		return "That is not this device's PIN or passphrase. Nothing was sent anywhere."
	case errors.Is(err, holder.ErrLockedOut):
		return "Too many wrong PINs: this device's chip takes one more try every ten minutes."
	case errors.Is(err, ErrRevoked):
		// The CYFR ended this device's standing while it was connected; a
		// hello under a certificate it ended says hello afresh (connect).
		return RevokedSentence
	case errors.Is(err, ErrUnavailable):
		return "CYFR could not be reached. Check that it is running, then try again."
	case errors.Is(err, errTicketUnread):
		return "CYFR answered this unlock in a way this device does not read, so its browser session cannot open. Unlock again."
	case errors.Is(err, ErrRefused), errors.Is(err, ErrRefusedChallenge):
		return "CYFR did not accept this device's proof. Nothing was signed for anything else."
	case errors.Is(err, ErrRenew):
		return "This device's certificate expired, and with it its session: unlock it again to renew it."
	case errors.Is(err, account.ErrUnreachable):
		return "Your account could not be reached just now. Try again; nothing is lost."
	case errors.As(err, &dir) && dir.Code == "gone":
		return "That account was closed."
	case errors.As(err, &dir) && dir.Code == "not_found":
		return "No one has that @name yet."
	case errors.As(err, &intent):
		return intent.Error() + "."
	}
	return err.Error()
}

// checkSecret checks the secret given twice before anything is made: the
// same both times, six digits for the chip, or the passphrase the page
// showed where there is no chip. It answers whether the chip holds it.
func (s *Shell) checkSecret(secret, again []byte) (bool, error) {
	if s.cfg.ByStore {
		return false, nil // the system's key store keeps it: nothing is typed
	}
	if string(secret) != string(again) {
		s.say("The two entries differ. Enter the same one twice.")
		return false, errors.New("differ")
	}
	if s.cfg.Chip() && s.passphrase() == "" {
		if err := holder.CheckPIN(secret); err != nil {
			s.say("A PIN is six digits.")
			return false, err
		}
		return true, nil
	}
	if err := holder.CheckPassphrase(secret); err != nil {
		s.say("Without a chip, this device needs the six-word passphrase shown, not a short PIN.")
		return false, err
	}
	if string(secret) != s.passphrase() {
		s.say("That is not the passphrase shown last. Enter it exactly as shown.")
		return false, errors.New("not the shown passphrase")
	}
	return false, nil
}

// Make makes this device's key under the PIN, or under the passphrase
// when the machine has no usable chip, given twice, and writes it before
// anything is shown or sent, so its code, a retry and a lost answer all
// name the same key.
func (s *Shell) Make(secret, again []byte) { s.makeKey(context.Background(), secret, again) }

// makeKey is Make, answering the passphrase it drew when the chip could
// not keep the PIN, or "". In the app the key stays open for the approval to
// sign in with (enrollByPage), and proof is what it issues, or "": the
// person typed its PIN or passphrase a moment ago.
func (s *Shell) makeKey(ctx context.Context, secret, again []byte) (proof, drawn string) {
	defer erase(secret, again)
	_, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	defer s.drawnSince(s.passphrase(), &drawn)
	s.refresh()
	if s.rec != nil {
		s.madeElsewhere()
		return
	}
	if s.keyElsewhere() {
		return
	}
	rec, err := s.newRecord(secret, again)
	if err != nil || s.cfg.SignIn == nil {
		return
	}
	key, err := s.openRecord(rec, secret)
	if err != nil {
		return // the approval leaves it locked, for its PIN or passphrase
	}
	if !s.current() {
		key.Erase()
		return
	}
	s.key, s.bound, proof = key, "", s.issueProof()
	return
}

// drawnSince sets *drawn to the passphrase drawn since it was before,
// when one was: a chip that cannot keep the PIN draws one mid-request.
// The caller holds the shell.
func (s *Shell) drawnSince(before string, drawn *string) {
	if p := s.passphrase(); p != before {
		*drawn = p
	}
}

// drawRecord draws this device's key, kept under the system's key store, or
// the PIN or passphrase given twice, and writes it nowhere.
func (s *Shell) drawRecord(secret, again []byte) (*holder.Record, error) {
	chip, err := s.checkSecret(secret, again)
	if err != nil {
		return nil, err
	}
	var rec *holder.Record
	switch {
	case s.cfg.ByStore:
		rec, err = holder.NewWrapped(s.cfg.Wrap)
	case chip:
		rec, err = holder.NewChip(secret)
	default:
		rec, err = holder.NewSoftware(secret)
	}
	if !s.current() {
		return nil, errLocked
	}
	if chip && errors.Is(err, holder.ErrNoChip) {
		s.newPassphrase()
		s.say("This machine's chip cannot keep your PIN safely (%v). Use the passphrase below instead.", err)
		return nil, err
	}
	if err != nil {
		s.say("This device could not make its key: %v.", err)
		return nil, err
	}
	return rec, nil
}

// newRecord is drawRecord, its record written where none is.
func (s *Shell) newRecord(secret, again []byte) (*holder.Record, error) {
	rec, err := s.drawRecord(secret, again)
	if err != nil {
		return nil, err
	}
	err = rec.Create(s.cfg.Record)
	if errors.Is(err, holder.ErrKeyExists) {
		s.refresh()
		s.madeElsewhere()
		return nil, err
	}
	if err != nil {
		s.say("This device could not save its key (%v). Nothing was sent anywhere.", err)
		return nil, err
	}
	s.cfg.Passphrase.set("")
	s.rec = rec
	return rec, nil
}

// openRecord opens rec with the PIN or passphrase in secret, or with the
// system's key store's key.
func (s *Shell) openRecord(rec *holder.Record, secret []byte) (*holder.Key, error) {
	if rec.ByStore() {
		secret = s.cfg.Wrap
	}
	return openKey(rec, secret)
}

// fresh opens rec's key again for one act of the person's, never the key
// held open: with the PIN or passphrase in secret, or, where the system's key
// store opens it, once the system's prompt found them there, saying reason.
// Why it did not open is said, but to a window closed at the prompt: the next
// one to open would show it.
func (s *Shell) fresh(ctx context.Context, rec *holder.Record, secret []byte, reason string) (key *holder.Key, err error) {
	if rec.ByStore() {
		err = s.cfg.Prove(ctx, reason)
	}
	switch {
	case errors.Is(err, context.Canceled):
		return nil, err
	case errors.Is(err, context.DeadlineExceeded):
		err = errUnanswered
	case err == nil && !s.current():
		err = errLocked
	case err == nil:
		key, err = s.openRecord(rec, secret)
	}
	if err != nil {
		s.say("%s", s.sentence(err))
	}
	return key, err
}

// errUnanswered is the system's prompt left standing until the time of the
// action that asked it was over.
var errUnanswered = errors.New("nobody answered the system's prompt")

// Setup makes this device's key and an account whose first key it is,
// named name, its policy accepted when the directory names one: the key is
// written and held open, and the account's recovery code is shown, before
// anything is sent (Saved sends it). The held key opens this device's
// first connection once the account is made.
func (s *Shell) Setup(ctx context.Context, name, accepted string, secret, again []byte) {
	s.setup(ctx, name, accepted, secret, again)
}

// setup is Setup, answering the proof the opened key issues, or "" when
// the key was not opened, and the passphrase it drew when the chip could
// not keep the PIN, or "". named is that the PIN or passphrase is asked next:
// none was given yet, with a name nobody has, or one that did not serve.
func (s *Shell) setup(ctx context.Context, name, accepted string, secret, again []byte) (proof, drawn string, named bool) {
	defer erase(secret, again)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	name = typedName(name)
	s.typed = name
	defer s.drawnSince(s.passphrase(), &drawn)
	s.refresh()
	if s.rec != nil {
		s.madeElsewhere()
		return
	}
	if s.keyElsewhere() {
		return
	}
	if len(secret) == 0 && !s.cfg.ByStore {
		_, named = s.checkNew(ctx, name, accepted)
		return
	}
	// The PIN or passphrase is checked before the account service is
	// asked anything, so a refused one is said even with it out of reach.
	if _, err := s.checkSecret(secret, again); err != nil {
		return "", "", true
	}
	c, ok := s.checkNew(ctx, name, accepted)
	if !ok {
		return
	}
	rec, err := s.newRecord(secret, again)
	if err != nil {
		return
	}
	key, err := s.openRecord(rec, secret)
	if err != nil {
		s.say("%s", s.sentence(err))
		return
	}
	if !s.current() {
		key.Erase()
		return
	}
	s.key = key
	proof = s.issueProof()
	s.begin(c, name, accepted)
	return
}

// Create makes an account whose first key is this device's, as Setup does,
// for a key made before.
func (s *Shell) Create(ctx context.Context, name, accepted string) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.refresh()
	if s.creatable() {
		s.create(ctx, name, accepted)
	}
}

// createOpened is Create for a page, whose form carries the PIN: the PIN
// opens the key first, which issues the proof the recovery code is shown
// to, and the key is erased again. It answers that proof, or "" when the
// key was not opened, and then nothing is made; named is setup's.
func (s *Shell) createOpened(ctx context.Context, name, accepted string, secret []byte) (proof string, named bool) {
	defer erase(secret)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return "", false
	}
	defer give()
	name = typedName(name)
	s.typed = name
	s.refresh()
	if !s.creatable() {
		return "", false
	}
	if len(secret) == 0 && !s.rec.ByStore() {
		_, named = s.checkNew(ctx, name, accepted)
		return "", named
	}
	key, err := s.openRecord(s.rec, secret)
	erase(secret) // before any network; the deferred one is every other exit's
	if err != nil {
		s.say("%s", s.sentence(err))
		return "", true
	}
	key.Erase()
	if !s.current() {
		return "", false
	}
	proof = s.issueProof()
	s.create(ctx, name, accepted)
	return proof, false
}

// creatable is whether a key made before waits for an account of its own.
func (s *Shell) creatable() bool {
	return s.rec != nil && s.rec.Identifier == "" && s.making == nil && s.unfinished == nil
}

func (s *Shell) create(ctx context.Context, name, accepted string) {
	if c, ok := s.checkNew(ctx, name, accepted); ok {
		s.begin(c, name, accepted)
	}
}

// Terms is the policy a new account accepts at this device's directory, or
// nil where its registry asks for none.
func (s *Shell) Terms(ctx context.Context) (*account.Policy, error) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return nil, errNotTaken
	}
	defer give()
	c, err := s.config(ctx)
	return c.Policy, err
}

func (s *Shell) config(ctx context.Context) (account.Config, error) {
	c, err := s.directoryConfig(ctx)
	if err == nil && s.current() {
		s.terms, s.configured = c.Policy, true
	}
	return c, err
}

func (s *Shell) directoryConfig(ctx context.Context) (account.Config, error) {
	return account.Directory{URL: s.cfg.Directory, Client: s.cfg.Client}.Config(ctx)
}

// answers is nil when CYFR answers an HTTP request at its address now
// with anything but a server's failure, which a proxy in front of a CYFR
// that is starting answers, and otherwise why not: for one reached by its
// link that does not answer, what the link says (Config.Ask).
func (s *Shell) answers(parent context.Context) error {
	ctx, cancel := context.WithTimeout(parent, 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.cfg.Address+"/", nil)
	if err != nil {
		return err
	}
	resp, err := s.cfg.Client.Do(req)
	if err != nil {
		if s.cfg.Ask != nil {
			if silent := s.cfg.Ask(parent); silent != nil {
				return silent
			}
		}
		return err
	}
	resp.Body.Close()
	if resp.StatusCode >= 500 {
		return fmt.Errorf("CYFR answered HTTP %d", resp.StatusCode)
	}
	return nil
}

// reached clears the lock page's sentence that CYFR could not be reached,
// once a reading begun after that lock (mark) found CYFR answering.
func (s *Shell) reached(parent context.Context, mark uint64) {
	ctx, done := s.act(parent)
	defer done()
	_, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if s.unreached == mark {
		s.notice, s.unreached = "", 0
	}
}

// readTerms reads the directory's configuration once, and the text of
// the terms it names until a read of it succeeds for that policy, so a
// page that makes an account shows the terms it accepts before it is
// submitted. It holds the shell only to keep what it read, in the
// generation it began reading in.
func (s *Shell) readTerms(parent context.Context) {
	shown := s.shown.Load()
	if shown.configured && (shown.terms == nil || shown.text != nil && shown.text.policy == *shown.terms) {
		return
	}
	ctx, done := s.act(parent)
	defer done()
	policy := shown.terms
	if !shown.configured {
		c, err := s.directoryConfig(ctx)
		if err != nil {
			return
		}
		policy = c.Policy
	}
	var text *termsText
	if policy != nil {
		if t, err := account.ReadTerms(ctx, s.cfg.Client, *policy); err == nil {
			text = &termsText{policy: *policy, terms: t}
		}
	}
	_, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if !s.configured {
		s.terms, s.configured = policy, true
	}
	if text != nil && s.terms != nil && *s.terms == text.policy {
		s.text = text
	}
}

// typedName is an @name as a person typed it, the @ the page shows before the
// field typed again or not.
func typedName(name string) string { return strings.TrimPrefix(strings.TrimSpace(name), "@") }

const nameShape = "Use lowercase letters, digits and single hyphens, 39 at most."

// checkNew reads the directory's configuration and checks a new account's
// name and acceptance before anything is made.
func (s *Shell) checkNew(ctx context.Context, name, accepted string) (account.Config, bool) {
	// Terms the shell knows already are checked before the account service
	// is asked, so their refusal is said even with it out of reach.
	if s.configured && s.terms != nil && accepted != s.terms.Version {
		s.say("To get your @name, accept the terms.")
		return account.Config{}, false
	}
	c, err := s.config(ctx)
	switch {
	case errors.Is(err, account.ErrUnreachable):
		s.say("The account service could not be reached at %s from this computer. Check its connection, then try again. Nothing was made.",
			account.Directory{URL: s.cfg.Directory}.Origin())
		return c, false
	case err != nil:
		s.say("The account service could not be reached (%v). Nothing was made; try again.", err)
		return c, false
	}
	if c.Policy != nil && accepted != c.Policy.Version {
		s.say("To get your @name, accept the terms.")
		return c, false
	}
	switch err := account.CheckName(ctx, account.Registry{Origin: c.Registry, Client: s.cfg.Client}, name); {
	case err == nil:
		return c, true
	case errors.Is(err, account.ErrNameTaken):
		s.say("Someone has @%s already. Choose another.", name)
	case !account.IsHandle(name):
		s.say(nameShape)
	default:
		s.say("@%s could not be checked (%s). Nothing was made; try again.", name, s.sentence(err))
	}
	return c, false
}

// begin draws the recovery secret and composes the account with this
// device's key its first key, and shows the recovery code.
func (s *Shell) begin(c account.Config, name, accepted string) {
	a, secret, key, err := account.Begin(c, name, accepted, s.rec.PublicKey, s.cfg.Now().UnixMilli())
	if err != nil {
		s.say("Your account could not be composed: %v.", err)
		return
	}
	code, err := account.EncodeRecoveryCode(a.Identifier, secret)
	clear(secret)
	if err != nil {
		s.say("Your account could not be composed: %v.", err)
		return
	}
	if !s.current() {
		return
	}
	s.making = &making{attempt: a, key: key, code: code}
	if s.cfg.SignIn != nil {
		// Closed at the recovery code, the app opens on PageResume, whose
		// Sign in another way gives it up (startOver). A box has no such way
		// out, so it keeps nothing until the code is saved. saved keeps it
		// again, and says where it could not.
		_ = s.saveAttempt(a)
	}
}

// asPage runs act for a page's request only when it carries the current
// proof, compared under the shell's one lock, which act then runs under:
// every page action that acts with what the shell holds for the page that
// typed the PIN (the held key, an account's recovery key, its claim, its
// acceptance, its name) passes through here. Without the proof nothing is
// done, and the page says so.
func (s *Shell) asPage(ctx context.Context, proof []byte, act func(context.Context)) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if !s.holds(proof) {
		s.say("Only the page this device's PIN or passphrase was typed on can do that. Nothing was sent.")
		return
	}
	act(ctx)
}

// saved says the recovery code is saved and submits the account (register,
// append, then the name), or submits it again after an answer that did
// not come; accepted is the policy version accepted again when the
// registry asked for a newer one. Done, the key's record names the account,
// and a key held from a setup opens this device's first connection. The
// page reaches it under the lock, through asPage.
func (s *Shell) saved(ctx context.Context, accepted string) {
	s.refresh()
	if !s.current() {
		return
	}
	m := s.making
	if m == nil || m.taken || s.listedElsewhere(m) {
		return
	}
	if !m.saved {
		err := s.saveAttempt(m.attempt)
		if errors.Is(err, errOtherAttempt) {
			clear(m.key)
			s.making = nil
			s.refresh()
			s.say("Another screen on this machine began an account with this key first: finish it with its recovery code. Nothing was sent for the one shown here.")
			return
		}
		if err != nil {
			s.say("This device could not keep the account it is making (%v). Nothing was sent.", err)
			return
		}
		m.saved, m.code = true, ""
	}
	if accepted != "" && accepted != m.attempt.Accepted {
		m.attempt.Accepted, m.attempt.AcceptDone = accepted, false
	}
	s.submit(ctx)
}

// Resume finishes an account an earlier run began making, with its
// recovery code, which re-derives the recovery key.
func (s *Shell) Resume(ctx context.Context, code string) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.resume(ctx, code)
}

// resumeByPage is Resume for a page: the recovery code typed is the
// account's own authority, so a code that re-derives the account's key
// issues the proof, which the account's later steps (a name, the terms)
// take. It answers that proof, or "".
func (s *Shell) resumeByPage(ctx context.Context, code string) string {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return ""
	}
	defer give()
	if !s.resume(ctx, code) || !s.current() {
		return ""
	}
	return s.issueProof()
}

// resume answers whether code re-derived the account's recovery key.
func (s *Shell) resume(ctx context.Context, code string) bool {
	s.refresh()
	if s.unfinished == nil || s.making != nil || s.rec == nil || s.rec.Identifier != "" {
		return false
	}
	identifier, secret, err := account.DecodeRecoveryCode(code)
	switch {
	case errors.Is(err, account.ErrTypo):
		s.say("That recovery code has a typo. Check it and type it again.")
		return false
	case err != nil:
		s.say("That is not a recovery code.")
		return false
	case identifier != s.unfinished.Identifier:
		clear(secret)
		s.say("That is another account's recovery code.")
		return false
	}
	key := account.RecoveryKey(secret)
	clear(secret)
	// The code is the account's authority only when its key is the
	// recovery key the attempt's genesis was made with: a code's checksum
	// anyone can compute, and its identifier is no secret. Checked before
	// anything is sent, and before the proof is issued.
	if !madeWith(s.unfinished.Genesis, s.unfinished.Identifier, key) {
		clear(key)
		s.say("That recovery code is not this account's.")
		return false
	}
	if !s.current() {
		return false
	}
	s.making = &making{attempt: *s.unfinished, key: key, saved: true}
	s.submit(ctx)
	return true
}

// madeWith is whether genesis, signed and naming identifier, lists key's
// public half among its recovery keys.
func madeWith(genesis map[string]any, identifier string, key ed25519.PrivateKey) bool {
	state, err := account.Walk([]any{genesis})
	if err != nil || state.Identifier != identifier {
		return false
	}
	pub := key.Public().(ed25519.PublicKey)
	for _, listed := range state.Recovery {
		if bytes.Equal(listed, pub) {
			return true
		}
	}
	return false
}

// Rename takes another name for the account being made, whose name
// someone took meanwhile or the registry keeps reserved.
func (s *Shell) Rename(ctx context.Context, name string) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.rename(ctx, name)
}

func (s *Shell) rename(ctx context.Context, name string) {
	s.refresh()
	if !s.current() {
		return
	}
	m := s.making
	if m == nil || !m.taken || s.listedElsewhere(m) {
		return
	}
	name = typedName(name)
	if !account.IsHandle(name) {
		s.say(nameShape)
		return
	}
	m.attempt.Name, m.taken = name, false
	s.submit(ctx)
}

// listedElsewhere is whether the key is listed in another account than
// the one m makes, which another first use finished meanwhile: m is
// dropped, and nothing more of it is sent.
func (s *Shell) listedElsewhere(m *making) bool {
	if s.rec == nil || s.rec.Identifier == "" || s.rec.Identifier == m.attempt.Identifier {
		return false
	}
	clear(m.key)
	s.making = nil
	s.say("This machine's key is on an account already, made or added by another screen here: unlock it with its PIN or passphrase.")
	return true
}

func (s *Shell) submit(ctx context.Context) {
	m := s.making
	now := func() int64 { return s.cfg.Now().UnixMilli() }
	a := m.attempt // Submit changes it as it goes
	err := account.Submit(ctx, &a, m.key, now, s.cfg.Client, s.saveAttempt)
	if !s.current() {
		return
	}
	m.attempt = a
	switch {
	case errors.Is(err, account.ErrNameTaken):
		m.taken = true
		s.say("Someone has @%s already. Choose another.", m.attempt.Name)
		return
	case errors.Is(err, account.ErrNameReserved):
		m.taken = true
		s.say("@%s is reserved. Choose another.", m.attempt.Name)
		return
	case errors.Is(err, account.ErrPolicyChanged):
		m.attempt.Accepted = ""
		// The account page that asks for them shows their text: a page
		// read reads it for the setup's pages alone (readTerms).
		if c, err := s.config(ctx); err == nil && c.Policy != nil {
			if t, err := account.ReadTerms(ctx, s.cfg.Client, *c.Policy); err == nil && s.current() {
				s.text = &termsText{policy: *c.Policy, terms: t}
			}
		}
		s.say("The terms changed. Accept them to finish.")
		return
	case err != nil:
		s.say("%s", s.sentence(err))
		return
	}
	s.rec.Identifier, s.rec.Directory, s.rec.Handle = m.attempt.Identifier, m.attempt.Directory, m.attempt.Name
	if err := s.rec.Save(s.cfg.Record); err != nil {
		s.say("This device could not save its account (%v). Try again.", err)
		return
	}
	clear(m.key)
	s.making, s.unfinished = nil, nil
	_ = os.Remove(s.attemptPath())
	s.firstConnection(ctx)
}

// firstConnection opens the key held since a setup, once its account
// lists it, or leaves the device locked for its PIN.
func (s *Shell) firstConnection(ctx context.Context) {
	if s.key == nil && s.rec.ByStore() {
		key, err := s.openRecord(s.rec, nil)
		if err != nil {
			s.say("%s", s.sentence(err))
			return
		}
		s.key = key
	}
	if s.key == nil {
		return
	}
	if err := s.connect(ctx, s.key); err != nil && s.current() {
		s.key.Erase()
		s.key = nil
		s.say("%s", s.sentence(err))
	}
}

// pollEvery is how often an enrollment reads the account's log.
var pollEvery = 2 * time.Second

// enrollByPage adds this device to the account named name, once a device
// of the person's approves it: the name is resolved at the registry the
// directory names, and that account's log is read every pollEvery, for at
// most wait, until it lists this key. Reading the account's public log and
// keeping which account lists this key needs no authority; opening the
// first connection with a key held since a setup does, so only a request
// carrying the current proof, compared under this lock, opens it, and any
// other leaves the device locked for its PIN.
func (s *Shell) enrollByPage(ctx context.Context, name string, wait time.Duration, proof []byte) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.enroll(ctx, name, wait, s.holds(proof))
}

// enroll is enrollByPage's, under the lock; useHeld is whether the first
// connection may open with a key held since a setup.
func (s *Shell) enroll(ctx context.Context, name string, wait time.Duration, useHeld bool) {
	s.refresh()
	if s.rec == nil || s.rec.Identifier != "" || s.making != nil || s.unfinished != nil {
		return
	}
	name = typedName(name)
	s.typed = name
	if !account.IsHandle(name) {
		s.say(nameShape)
		return
	}
	c, err := s.config(ctx)
	if err != nil {
		s.say("The account service could not be reached (%v). Try again.", err)
		return
	}
	found, err := account.Registry{Origin: c.Registry, Client: s.cfg.Client}.Handle(ctx, name)
	var ref *account.Refusal
	switch {
	case errors.As(err, &ref) && ref.Reason == "handle_not_found":
		s.say("No one has @%s yet.", name)
		return
	case err != nil:
		s.say("@%s could not be looked up (%s).", name, s.sentence(err))
		return
	case found.Directory != s.cfg.Directory:
		// The account service this CYFR uses is the one approved for it;
		// another the registry names is never contacted.
		s.say("%s Add this device to an account at %s.", s.elsewhere("@"+name+"'s account", found.Directory), s.cfg.Directory)
		return
	}
	d := account.Directory{URL: found.Directory, Client: s.cfg.Client}
	kid := account.Kid(s.rec.PublicKey)
	waiting, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	for {
		state, err := d.Read(waiting, found.Identifier)
		if err == nil {
			if _, listed := state.Key(kid); listed {
				break
			}
		}
		var dir *account.DirectoryRefusal
		if errors.As(err, &dir) && dir.Code == "gone" {
			s.say("%s", s.sentence(err))
			return
		}
		select {
		case <-waiting.Done():
			s.say("This device is not on @%s's account yet. Approve it on another device of yours, then try again.", name)
			return
		case <-time.After(pollEvery):
		}
	}
	pub := s.rec.PublicKey
	s.refresh()
	if !s.current() {
		return
	}
	switch {
	case s.rec == nil || !bytes.Equal(s.rec.PublicKey, pub):
		return
	case s.rec.Identifier == found.Identifier:
		if useHeld {
			s.firstConnection(ctx)
		}
		return
	case s.rec.Identifier != "":
		s.say("This machine's key is on another account already, added by another screen here.")
		return
	}
	s.rec.Identifier, s.rec.Directory, s.rec.Handle = found.Identifier, found.Directory, found.Handle
	if err := s.rec.Save(s.cfg.Record); err != nil {
		s.say("This device could not save its account (%v). Try again.", err)
		return
	}
	if useHeld {
		s.firstConnection(ctx)
	}
}

// CheckListed reads the log of the account the key's record names, before
// an unlock asks for the PIN, as Enroll reads it. A log that no longer
// lists the key (removed from the account, or replaced along with every
// other key by a recovery) makes the record name no account and drops
// the certificate held here, which that removal retired at this CYFR: the device shows its code again and waits to be approved as a
// first enrollment does, with the same key, and says hello once listed.
// A log that cannot be read, or an account that is gone, changes nothing:
// the unlock goes on and the CYFR decides. The app's sign-in reads nothing
// here: its account's key is the app's to check (desktop.Service).
func (s *Shell) CheckListed(ctx context.Context) {
	if s.cfg.SignIn != nil {
		return
	}
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.refresh()
	if s.rec == nil || s.rec.Identifier == "" || s.ch != nil || s.making != nil {
		return
	}
	directory := s.rec.Directory
	if directory == "" {
		directory = s.cfg.Directory
	}
	state, err := account.Directory{URL: directory, Client: s.cfg.Client}.Read(ctx, s.rec.Identifier)
	if err != nil {
		return
	}
	if _, listed := state.Key(account.Kid(s.rec.PublicKey)); listed {
		return
	}
	if !s.current() {
		return
	}
	unlisted := *s.rec
	unlisted.Identifier, unlisted.Directory, unlisted.Handle = "", "", ""
	if err := unlisted.Save(s.cfg.Record); err != nil {
		s.say("Your account no longer lists this device's key, and this device could not keep that (%v). Try again.", err)
		return
	}
	s.rec = &unlisted
	if len(s.here.Certificate) > 0 {
		s.forget()
	}
	s.say("Your account no longer lists this device's key. Add the same key to your account again to go on.")
}

// Unlock opens the key with the PIN (or passphrase) and opens the channel.
// A wrong PIN is said and never retried.
func (s *Shell) Unlock(ctx context.Context, secret []byte) { s.unlock(ctx, secret) }

// unlock is Unlock, answering the proof the opened key issues, or "" when
// the key was not opened.
func (s *Shell) unlock(ctx context.Context, secret []byte) string {
	defer erase(secret)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return ""
	}
	defer give()
	s.refresh()
	if s.rec == nil || s.rec.Identifier == "" || s.ch != nil || !s.current() {
		return ""
	}
	if s.key != nil {
		s.key.Erase()
		s.key = nil
	}
	key, err := s.fresh(ctx, s.rec, secret, "unlock your account")
	erase(secret) // before any network; the deferred one is every other exit's
	if err != nil {
		return ""
	}
	if !s.current() {
		key.Erase()
		return ""
	}
	proof := s.issueProof()
	if err := s.connect(ctx, key); err != nil {
		key.Erase()
		// Silent over the link, CYFR may not let this computer in any more:
		// the lock page asks it from here (answers).
		silent := errors.Is(err, ErrUnavailable) && s.cfg.Ask != nil && errors.Is(s.cfg.Ask(ctx), link.ErrNotLetIn)
		s.say("%s", s.sentence(err))
		if silent && s.current() {
			s.losses++
			s.unreached = s.losses
		}
	}
	return proof
}

// Elsewhere is the sentence for whose account, at the account service at,
// which is not uses, the one a CYFR uses: nothing is sent there. Every road
// that meets such an account says it in these words.
func Elsewhere(whose, at, uses string) string {
	return fmt.Sprintf("%s is at the account service %s, not at %s, which this CYFR uses, so nothing was sent there.",
		whose, at, uses)
}

func (s *Shell) elsewhere(whose, at string) string { return Elsewhere(whose, at, s.cfg.Directory) }

// elsewhereError refuses a connection to a CYFR whose account service is
// not the one this machine's key's account is at: the key serves that one
// account at every CYFR, and is never moved to another.
type elsewhereError string

func (e elsewhereError) Error() string { return string(e) }

// connect opens the channel under key and holds both: the device is
// unlocked from here until a lock, at a CYFR whose account service is the
// one the key's account is at. A device this CYFR has not certified
// says hello first, dropping a certificate it holds that it will not
// present. So does one whose certificate this CYFR does not take any more,
// its standing ended (ErrRevoked) or its client unknown here (ErrUnknown),
// as a restore leaves it: the certificate is dropped and the same unlock
// says one hello, and the CYFR's door decides. A client unknown here is
// dropped with its certificate, so this device is a new one there, which
// may bring an invitation. A certified device given an invitation's code
// there, to a chat of that CYFR's, says hello under it first, which
// redeems it and answers a new certificate for the same client; a code
// refused for good is dropped and the device connects with the
// certificate it holds. A client of that CYFR's without a certificate
// whose code is refused says hello once more without it, so a code that
// cannot be used now never keeps a CYFR shut for someone who is in; where
// that is refused too, what came of the code is the answer. A refused
// proof drops nothing.
//
// At no CYFR (SignIn) there is nothing to connect to: the app takes the key.
func (s *Shell) connect(ctx context.Context, key *holder.Key) error {
	if err := s.watched(); err != nil {
		return err
	}
	if s.cfg.SignIn != nil {
		if err := s.cfg.SignIn.Opened(ctx, s.rec, key); err != nil {
			return err
		}
		s.key = nil
		return nil
	}
	if s.rec.Directory != "" && s.rec.Directory != s.cfg.Directory {
		return elsewhereError(s.elsewhere("This device's account", s.rec.Directory))
	}
	if !s.current() {
		return errLocked
	}
	began := s.mu.by
	renewed := func(cert json.RawMessage) { s.renewed(began, cert) }
	d := Dialer{Address: s.cfg.Address, Client: s.cfg.Client}
	var ch *Channel
	var err error
	certified := s.certified()
	var told *refusal.Error
	if certified && s.cfg.Invitation != "" {
		ch, err = d.Hello(ctx, s.hello(map[string]any{"invitation": s.cfg.Invitation}), key, s.admitted, s.report, renewed)
		// Whatever comes of the code, this device's own CYFR opens with the
		// certificate it holds, and the person is told what came of it: a
		// code refused for good is dropped, one paused kept for later.
		if errors.As(err, &told) {
			if !told.Pause() {
				s.dropInvitation()
			}
			ch, err = d.Open(ctx, Device{Binding: s.binding(), Certificate: s.here.Certificate}, key, s.report, renewed)
			// A certificate this CYFR no longer takes says hello afresh, the
			// door deciding, as one brought without a code does.
			certified = !errors.Is(err, ErrRevoked) && !errors.Is(err, ErrUnknown)
		}
	} else if certified {
		ch, err = d.Open(ctx, Device{Binding: s.binding(), Certificate: s.here.Certificate}, key, s.report, renewed)
		certified = !errors.Is(err, ErrRevoked) && !errors.Is(err, ErrUnknown)
	}
	if !certified {
		if !s.current() {
			return errLocked
		}
		if errors.Is(err, ErrUnknown) {
			s.here.ClientID = ""
		}
		if len(s.here.Certificate) > 0 {
			s.forget()
		}
		admission, through := s.admission(ctx)
		if through != nil {
			// Client as it is, following no redirect, over that transport.
			bound := *s.cfg.Client
			bound.Transport = through
			d.Client = &bound
		}
		ch, err = d.Hello(ctx, s.hello(admission), key, s.admitted, s.report, renewed)
		var refused *refusal.Error
		switch {
		case !errors.As(err, &refused):
		case admission["invitation"] != nil:
			// A code that cannot be used keeps nobody outside who is in:
			// whatever comes of it, the hello is said once more without it,
			// the door deciding, and the person is told what came of the
			// code. One refused for good is dropped, never sent again; one
			// paused is kept for later, as the setup token is: set aside,
			// so the admission spends nothing.
			told = refused
			if !refused.Pause() {
				s.dropInvitation()
			}
			kept := s.cfg.Invitation
			s.cfg.Invitation = ""
			ch, err = d.Hello(ctx, s.hello(nil), key, s.admitted, s.report, renewed)
			s.cfg.Invitation = kept
			if err != nil {
				// Nothing opened: what came of the code is the answer. The
				// door's own stands only for a hello that brought none. A
				// CYFR that refused the code for good and never let this
				// device in is taken off the list the code put it on.
				err = refused
				if !refused.Pause() {
					_ = s.cfg.Clients.Unlist(s.current)
				}
			}
		case admission["setup"] != nil && !refused.Pause() && s.here.Link != "":
			// A setup link's token, pasted at a CYFR that may be set up
			// already. Its refusal carries no class of its own to drop the
			// token by, so the person is told the way in that brings none.
			err = &refusal.Error{Class: refused.Class, Message: refused.Message + " " + SetUpAlready}
		case admission == nil && s.here.ClientID == "" && s.here.Link != "" && refused.Class == "forbidden":
			// A first hello that brought nothing, refused by the door of a
			// CYFR this computer reaches by its link and was never let in
			// at (ErrNotOnDeviceList). At one reached by its address the
			// door's sentence stands alone.
			err = fmt.Errorf("%w (%w)", ErrNotOnDeviceList, refused)
		}
	}
	// The handshake's last write can be out as a lock ends the generation.
	// What began before that lock opens nothing.
	if !s.current() {
		if ch != nil {
			ch.drop()
		}
		return errLocked
	}
	if errors.Is(err, ErrRevoked) {
		s.forget()
	}
	if err != nil {
		return err
	}
	if told != nil {
		s.say("%s", told.Message)
	}
	s.key, s.ch = key, ch
	s.open.Store(true)
	s.cfg.Opened()
	s.scheduleRenewal(began)
	go s.watch(ch, began)
	return nil
}

// hello is this device's hello, bringing admission.
func (s *Shell) hello(admission map[string]any) Hello {
	return Hello{Key: s.rec.PublicKey, Identifier: s.rec.Identifier, HolderKind: string(s.rec.Kind),
		DisplayName: s.cfg.DisplayName, Admission: admission}
}

// dropInvitation drops the invitation's code the shell holds, and from
// the CYFR's entry, never to be sent again.
func (s *Shell) dropInvitation() {
	code := s.cfg.Invitation
	s.cfg.Invitation = ""
	_ = s.keep(func(c *ClientRecord) bool { return c.spend(code) })
}

// keep writes change to this CYFR's entry while this shell's generation
// runs, decided in the write's hold: what a lock or a sign-out ended
// writes nothing.
func (s *Shell) keep(change func(*ClientRecord) bool) error {
	return s.cfg.Clients.Update(func(c *ClientRecord) bool { return s.current() && change(c) })
}

// RevokedSentence is what a device is told when the CYFR ends its standing
// while it is connected (ErrRevoked): one of the app's sentences for a CYFR
// that does not open for you now, here one that answered.
const RevokedSentence = "CYFR does not open for you now: you are no longer in it, this device was " +
	"taken off it, or it was restored from a backup. Whoever runs it can tell you which, and " +
	"invite you again."

// ErrNotOnDeviceList is the door's refusal of a device's first hello that
// brought no setup token and no invitation, at a CYFR this computer
// reaches by its link and was never let in at, while that link lets it
// through (an invitation open, or the switch on): whoever it is, a person
// there on a new computer or a stranger, this computer's way in is its
// request, allowed under Devices, or an invitation, as where that link
// lets it through nowhere. It wraps the CYFR's refusal, whose words it says.
var ErrNotOnDeviceList = errors.New("this computer is not on that CYFR's device list")

// SetUpAlready follows the refusal of a first hello that brought a setup
// link's token, at a CYFR reached by that link: its entry in the app's
// list opens with the link alone (desktop's connect).
const SetUpAlready = "If this CYFR is set up already, press it in the list: it opens without the setup link."

// admission is the capability a first hello brings and the transport it
// goes by: once this CYFR admitted this device, the invitation's code it
// was given there alone (a chat's), or none, the door deciding; else the
// setup token, where SetupToken answers one, else the invitation's code,
// where Invitation holds one; never both.
func (s *Shell) admission(ctx context.Context) (map[string]any, http.RoundTripper) {
	if s.here.ClientID != "" {
		// A client of this CYFR's whose certificate is gone brings the
		// chat's code it was given, and nothing else.
		if s.cfg.Invitation != "" {
			return map[string]any{"invitation": s.cfg.Invitation}, nil
		}
		return nil, nil
	}
	if t, through := s.cfg.SetupToken(ctx); t != "" {
		return map[string]any{"setup": t}, through
	}
	if s.cfg.Invitation != "" {
		return map[string]any{"invitation": s.cfg.Invitation}, nil
	}
	return nil, nil
}

// admitted keeps the client and certificate a hello was answered before
// the connection goes on.
func (s *Shell) admitted(a Admitted) error {
	if !s.current() {
		return errLocked
	}
	s.here.ClientID, s.here.Certificate = a.ClientID, a.Certificate
	// Admitted, this device brings no capability again (admission): a
	// setup token or an invitation's code handed to it is dropped now,
	// nothing holding a copy. A hello refused keeps the token, since this
	// CYFR then still has no first person, and the next unlock's hello
	// brings it, until one is admitted or the shell ends; the code only
	// after a pause (connect).
	s.cfg.SetupToken = func(context.Context) (string, http.RoundTripper) { return "", nil }
	code := s.cfg.Invitation
	s.cfg.Invitation = ""
	return s.keep(func(c *ClientRecord) bool {
		c.ClientID, c.Certificate = a.ClientID, a.Certificate
		c.spend(code)
		return true
	})
}

// forget drops the certificate of a standing that ended here, keeping the
// client id this shell holds, where it holds one, so the next hello brings
// no capability.
func (s *Shell) forget() {
	s.here.Certificate = nil
	id := s.here.ClientID
	_ = s.cfg.Clients.Update(func(c *ClientRecord) bool { c.ClientID, c.Certificate = id, nil; return true })
}

// renewed persists a certificate the CYFR issued to a channel of g. It
// arrives on the channel's own goroutine, or during a connect whose caller
// holds the shell, so it takes the shell on a goroutine of its own, while
// g is current, and answers a channel closed as that goroutine ends. A
// device that dies, or locks, before it is written still holds the old
// certificate, which locates the client for the next renewal.
func (s *Shell) renewed(g *generation, cert json.RawMessage) <-chan struct{} {
	done := make(chan struct{})
	go func() {
		defer close(done)
		if s.mu.lockFor(g.ended, g, false) != nil {
			return
		}
		defer s.mu.Unlock()
		s.here.Certificate = cert
		_ = s.cfg.Clients.Update(func(c *ClientRecord) bool { c.Certificate = cert; return true })
	}()
	return done
}

// scheduleRenewal renews the certificate over the channel of g at half its
// life.
func (s *Shell) scheduleRenewal(g *generation) {
	i := readIssued(s.here.Certificate)
	if i.ExpiresAt <= i.NotBefore {
		return
	}
	at := time.UnixMilli(i.NotBefore + (i.ExpiresAt-i.NotBefore)/2)
	wait := max(at.Sub(s.cfg.Now()), time.Second)
	ch := s.ch
	s.renewal = time.AfterFunc(wait, func() {
		// Not g's: a write cancelled would close the channel under the
		// lock's proofs (Channel.Call). The lock's close ends it.
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		_ = ch.Renew(ctx)
		if s.mu.lockFor(g.ended, g, false) != nil {
			return
		}
		defer s.mu.Unlock()
		if s.ch == ch {
			s.scheduleRenewal(g)
		}
	})
}

// watch locks the device when its channel ends under it: an ended
// standing or a CYFR gone away ends the unlock, with the reason on the
// lock page.
func (s *Shell) watch(ch *Channel, g *generation) {
	<-ch.Done()
	if s.ended(ch, g) && s.cfg.Lost != nil {
		s.cfg.Lost()
	}
}

// ended is watch's lock, and is whether it was this channel's end that
// locked.
func (s *Shell) ended(ch *Channel, g *generation) bool {
	// A lock that ended g locks, and is why, also where what it cut short
	// is what ended the channel.
	locked, first := s.end(g)
	if !first {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	defer locked()
	if s.ch != ch {
		return false
	}
	err := ch.Err()
	s.lock(s.sentence(err), errors.Is(err, ErrUnavailable))
	// The changed record is written once the screen is hidden (lock).
	if errors.Is(err, ErrRevoked) {
		s.forget()
	}
	return true
}

// errNoProof is a request for a ticket without the current proof.
var errNoProof = errors.New("not the page that unlocked")

// Ticket reserves one session at the CYFR (reserve) for a request carrying
// the current proof, checked under the same lock, and answers where the
// browser goes: the CYFR's completion page with the ticket in its
// fragment, which no request carries.
func (s *Shell) Ticket(ctx context.Context, proof []byte) (string, error) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return "", errNotTaken
	}
	defer give()
	if !s.holds(proof) {
		return "", errNoProof
	}
	return s.ticket(ctx)
}

// ticket is a reserved session's address. The caller holds the shell.
func (s *Shell) ticket(ctx context.Context) (string, error) {
	ticket, err := s.reserve(ctx)
	if err != nil {
		return "", err
	}
	return strings.TrimRight(s.cfg.Address, "/") + "/auth/device/complete#" + ticket, nil
}

// reserve asks the CYFR for one session (session.unlock), signs that
// reservation, pre-signs the lock of exactly that session and keeps it,
// and answers the CYFR's one-time ticket for it. The caller holds the
// shell.
func (s *Shell) reserve(ctx context.Context) (string, error) {
	if s.ch == nil {
		return "", errors.New("locked")
	}
	if err := s.watched(); err != nil {
		return "", err
	}
	raw, err := s.ch.Call(ctx, "session.unlock", nil)
	if err != nil {
		return "", err
	}
	var asked ops.SessionUnlockAnswer
	if err := json.Unmarshal(raw, &asked); err != nil {
		return "", ErrRefused
	}
	// The challenge is the device proof protocol's own JSON, which
	// Challenge reads and checks; nothing is signed without it.
	challenge, _ := asked.Challenge.Get()
	c, err := Challenge(challenge, "unlock", s.binding())
	if err != nil {
		return "", err
	}
	session := c["session_id"].(string)
	proof, err := Prove(c, s.key)
	if err != nil {
		return "", err
	}
	lock, err := LockProof(s.binding(), session, s.key)
	if err != nil {
		return "", err
	}
	if !s.current() {
		return "", errLocked
	}
	// The lock is kept before the reservation is spent: a lock from here
	// on retires it, redeemed or not.
	s.locks = append(s.locks, lock)
	raw, err = s.ch.Call(ctx, "session.unlock", map[string]any{"proof": proof})
	if err != nil {
		return "", err
	}
	// CYFR issued a ticket: one this device cannot read, or one for
	// another session, is not a refusal of its proof. The lock kept above
	// still retires the session reserved.
	var got ops.SessionUnlockAnswer
	if err := json.Unmarshal(raw, &got); err != nil {
		return "", errTicketUnread
	}
	ticket, hasTicket := got.Ticket.Get()
	id, hasSession := got.SessionId.Get()
	_, hasExpiry := got.ExpiresAt.Get()
	if !hasTicket || !hasSession || !hasExpiry || ticket == "" || id != session {
		return "", errTicketUnread
	}
	if !s.current() {
		return "", errLocked
	}
	return ticket, nil
}

// errTicketUnread is an unlock CYFR issued a ticket for that this device
// cannot read as the ticket for the session it reserved. It names no
// ticket.
var errTicketUnread = errors.New("CYFR answered this unlock in a way this device does not read, so its browser session cannot open: unlock again")

// Lock locks the device, why saying what the lock page tells the person.
// It ends the generation before it takes the shell, so it waits for no
// action, and once it returns none begun before it changes or opens
// anything. What takes no context is finished first: a key made or opened
// under a passphrase (Argon2id, two of them in a setup) or by the chip.
// Every lock is one of this and watch's, and both are lock, which hides
// the screen every time (Config.Restart).
func (s *Shell) Lock(why string) {
	locked, _ := s.end(nil)
	s.mu.Lock()
	defer s.mu.Unlock()
	defer locked()
	s.lock(why, false)
}

// errLocked is an action's end by a lock, and why a lock's own close ended
// the channel.
var errLocked = errors.New("locked")

// errNotTaken is an action that could not take the shell, whatever ended
// it: no sentence says it (Server.gaveUp).
var errNotTaken = errors.New("this device was not taken for the action")

// end ends the current generation for a lock, which calls locked once it
// has locked and before it gives the shell up. With only, it ends that one
// alone, and is false where a lock ended it first.
func (s *Shell) end(only *generation) (locked func(), ok bool) {
	s.genMu.Lock()
	defer s.genMu.Unlock()
	g := s.gen
	if only != nil && (g != only || !g.live()) {
		return nil, false
	}
	g.locks++
	g.end()
	return func() {
		s.genMu.Lock()
		defer s.genMu.Unlock()
		if g.locks--; g.locks == 0 {
			s.gen = newGeneration()
		}
	}, true
}

// act begins an action in the current generation, until done: its context
// ends with parent's and with that generation.
func (s *Shell) act(parent context.Context) (ctx context.Context, done func()) {
	s.genMu.Lock()
	g := s.gen
	s.genMu.Unlock()
	ctx, stop := context.WithCancelCause(context.WithValue(parent, underwayKey{}, &underway{g: g}))
	unhook := context.AfterFunc(g.ended, func() { stop(errLocked) })
	if !g.live() {
		stop(errLocked)
	}
	return ctx, func() {
		unhook()
		stop(nil)
	}
}

// take takes the shell for ctx's action, or for one begun now where ctx
// has none, until give. It is false once that action's generation ended,
// once a wait of it for the shell ran out, and once its context ended,
// but where it took the shell before and finds it free (underway).
func (s *Shell) take(ctx context.Context) (held context.Context, give func(), ok bool) {
	done := func() {}
	if underwayOf(ctx) == nil {
		ctx, done = s.act(ctx)
	}
	a := underwayOf(ctx)
	if a.outwaited {
		done()
		return ctx, nil, false
	}
	if err := s.mu.lockFor(ctx, a.g, a.took); err != nil {
		a.outwaited = errors.Is(err, errWaitedOut)
		done()
		return ctx, nil, false
	}
	a.took = true
	return ctx, func() {
		s.mu.Unlock()
		done()
	}, true
}

// current is whether the action holding the shell may still change it: its
// generation has not ended. The caller holds the shell; holding it by no
// action, it may not.
func (s *Shell) current() bool { return s.mu.by != nil && s.mu.by.live() }

// lock is every lock's one entry, and its first two acts are, in order:
// locked, in memory alone (the shell says locked, and a page drawn from
// here is the lock page), and the hide (Restart), which replaces whatever
// the screen shows with a fresh lock page, every time: an open channel's
// pages, a setup's passphrase, an account's recovery code, a page a typed
// secret handed a proof to, a page that must now say why the screen
// cannot be unlocked (Config.Unwatched), and the lock page itself, whose
// form may hold what a person typed. Only then does anything else happen:
// each held session's lock proof is submitted, the channel closed and the
// key and every secret the shell held erased, an account's recovery key
// among them, in that order (a setup's passphrase is the run's, and stays:
// Config.Passphrase); a revoked channel's record is written after
// (watch). What is on the screen is what a person at it can see and use,
// so it goes first; a session without its channel lasts a minute at most,
// and is ended a moment later anyway. Restart returns at once, waiting on
// no peer, so the hide waits for nothing and nothing waits on it; the
// CYFR is told within 5 s.
func (s *Shell) lock(why string, unreached bool) {
	// What the shell showed leaves it here, so the page published next is
	// the lock page; the account being made keeps its key until the
	// erasing below.
	ch, making := s.ch, s.making
	s.ch, s.making, s.confirm, s.passkey = nil, nil, nil, nil
	s.open.Store(false)
	if ch != nil && why != "" {
		s.notice, s.unreached = why, 0
		if unreached {
			s.losses++
			s.unreached = s.losses
		}
	}
	s.publish()
	s.cfg.Restart()
	if s.renewal != nil {
		s.renewal.Stop()
		s.renewal = nil
	}
	if ch != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		for _, proof := range s.locks {
			_, _ = ch.Call(ctx, "session.lock", map[string]any{"proof": proof})
		}
		cancel()
		ch.Close()
	}
	if s.key != nil && s.key != s.cfg.Held {
		s.key.Erase()
	}
	if making != nil {
		clear(making.key)
	}
	clear(s.proof)
	s.key, s.bound, s.locks, s.confirm, s.passkey, s.proof = nil, "", nil, nil, nil, nil
}

// Unlocked is whether the channel stands: false from the moment a lock
// takes the shell to close it, before the screen is hidden. It waits for
// nothing.
func (s *Shell) Unlocked() bool { return s.open.Load() }

// unwatchedError refuses an unlock, saying what the page says.
type unwatchedError string

func (e unwatchedError) Error() string { return string(e) }

// watched refuses while the device is not known to lock itself. A lock
// follows each such loss (Config.Unwatched), so a caller that saw none
// lost is ended by it.
func (s *Shell) watched() error {
	if why := s.cfg.Unwatched(); why != "" {
		return unwatchedError(why)
	}
	return nil
}

// What a locked device says where it is asked to confirm or approve.
const (
	unlockToConfirm = "Unlock this device first, then confirm the change again from the page that asked."
	unlockToApprove = "Unlock this device first, then approve the passkey again in Settings, under Devices."
)

// confirmWindow is how long a drawn confirmation or passkey request may
// wait for the PIN.
const confirmWindow = 60 * time.Second

// Draw fetches the confirmation ref names from the CYFR over the channel
// (confirmation.pending), its preview, and shows it on this device's own
// page. Nothing a browser sent is drawn but the ref. It answers whether
// the CYFR holds no such confirmation: one made or ended already.
func (s *Shell) Draw(ctx context.Context, ref string) (gone bool) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return false
	}
	defer give()
	if s.ch == nil {
		s.say(unlockToConfirm)
		return false
	}
	p, err := s.pending(ctx, ref)
	if err != nil {
		// A confirmation read again and not readable now is no longer
		// shown: only what was read this time may be signed.
		if (errors.Is(err, errNoConfirmation) || errors.Is(err, errUnreadableConfirmation)) &&
			s.current() && s.confirm != nil && s.confirm.Ref == ref {
			s.confirm = nil
		}
		s.say("%s", s.sentence(err))
		return errors.Is(err, errNoConfirmation)
	}
	if !s.current() {
		return false
	}
	// A confirmation drawn anew opens on its own: what the one before it
	// ended with is not said of it. The one already drawn keeps what was
	// said of it, a refused PIN among it, when its window reads it again.
	if s.confirm == nil || s.confirm.Ref != p.Ref {
		s.notice = ""
	}
	s.confirm = p
	return false
}

// errNoConfirmation is a confirmation.pending answer that holds no record
// by the name asked: none, several, or another's.
var errNoConfirmation = errors.New("That change was made or ended already, so there is nothing to confirm.")

// errUnreadableConfirmation is a confirmation.pending answer this device
// cannot read: a confirmation waits, and nothing of it is drawn or signed.
var errUnreadableConfirmation = errors.New("CYFR holds a confirmation by that name that this device cannot read. Nothing is shown, and nothing is signed.")

// pending reads ref's record from the CYFR: what this device draws
// before it signs.
func (s *Shell) pending(ctx context.Context, ref string) (*PendingConfirm, error) {
	raw, err := s.ch.Call(ctx, "confirmation.pending", map[string]any{"request": ref})
	if err != nil {
		return nil, err
	}
	var got ops.ConfirmationPendingAnswer
	if err := json.Unmarshal(raw, &got); err != nil {
		return nil, errUnreadableConfirmation
	}
	if len(got.Confirmations) != 1 || got.Confirmations[0].Ref != ref {
		return nil, errNoConfirmation
	}
	r := got.Confirmations[0]
	preview, err := values(r.Preview)
	if err != nil {
		return nil, errUnreadableConfirmation
	}
	asker, err := values(r.Asker)
	if err != nil {
		return nil, errUnreadableConfirmation
	}
	var words *Words
	if r.Words != nil {
		words = &Words{Title: r.Words.Title, Sentence: r.Words.Sentence, Labels: r.Words.Labels}
	}
	return &PendingConfirm{Ref: ref, Operation: r.Operation, Preview: preview, Asker: asker,
		Words: words, OneStep: saysOneStep(r.OneStep), drawn: s.cfg.Now()}, nil
}

// saysOneStep is the CYFR's one_step, false where it says nothing of it: a
// CYFR that marks no record so is the ordinary path.
func saysOneStep(field ops.Field[bool]) bool {
	one, _ := field.Get()
	return one
}

// values reads each JSON value of an object the CYFR stored as given; a
// value this device cannot read (a number past float64) reads nothing.
func values(object map[string]json.RawMessage) (map[string]any, error) {
	read := make(map[string]any, len(object))
	for key, raw := range object {
		var value any
		if err := json.Unmarshal(raw, &value); err != nil {
			return nil, err
		}
		read[key] = value
	}
	return read, nil
}

// answer confirms the record ref by key (Prima.SignIn): the CYFR's
// confirm request for it, asked on this device's channel
// (confirmation.request), held to this CYFR and the confirm purpose, its
// digest signed by key, and the answer {challenge, kid, sig} presented
// (confirmation.confirm).
func (s *Shell) answer(ctx context.Context, ref string, key Signer) error {
	raw, err := s.ch.Call(ctx, "confirmation.request", map[string]any{"ref": ref})
	if err != nil {
		return err
	}
	// The request is Prima.SignIn's own JSON, which ReadRequest reads and
	// checks; nothing is signed without it.
	var got ops.ConfirmationRequestAnswer
	var request any
	if err := json.Unmarshal(raw, &got); err != nil || json.Unmarshal(got.Request, &request) != nil {
		return errors.New("CYFR answered no request to sign")
	}
	r, err := account.ReadRequest(request)
	if err != nil || r.Purpose != "confirm" || r.Audience != s.cfg.Address {
		return errors.New("CYFR answered no request to sign")
	}
	answer, err := r.Answer(account.Kid(s.rec.PublicKey), key.Sign)
	if err != nil {
		return err
	}
	_, err = s.ch.Call(ctx, "confirmation.confirm", map[string]any{"ref": ref, "answer": answer})
	return err
}

// Decide answers the drawn confirmation: cancelled, timed out or changed
// at the CYFR since it was drawn, nothing is signed. Otherwise the PIN
// opens the key afresh (the chip authorizes again; a passphrase decrypts
// again; the system's prompt asks again, naming the change: Reason), never
// the key this unlock holds, and that key signs the CYFR's
// request, which confirmation.confirm presents. The page says what the
// CYFR answered; confirmed is whether the CYFR took the confirmation.
func (s *Shell) Decide(ctx context.Context, ref string, confirm bool, secret []byte) (confirmed bool) {
	defer erase(secret)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	drawn := s.confirm
	if drawn == nil || drawn.Ref != ref || s.ch == nil {
		return
	}
	switch {
	case !confirm:
		s.confirm = nil
		s.say("Nothing was confirmed.")
		return
	case s.cfg.Now().Sub(drawn.drawn) >= confirmWindow:
		s.confirm = nil
		s.say("That confirmation waited too long, so nothing was signed. Ask again from the page that asked.")
		return
	}
	now, err := s.pending(ctx, ref)
	if !s.current() {
		return
	}
	if err != nil {
		s.confirm = nil
		s.say("%s Nothing was signed.", s.sentence(err))
		return
	}
	if !same(now, drawn) {
		s.confirm = nil
		s.say("The change CYFR holds is not the one shown, so nothing was signed.")
		return
	}
	fresh, err := s.fresh(ctx, s.rec, secret, drawn.Reason())
	erase(secret) // before any network; the deferred one is every other exit's
	if err != nil {
		if errors.Is(err, errUnanswered) {
			drawn.drawn = s.cfg.Now() // shown once more, for its button to ask again
		}
		return
	}
	if !s.current() {
		fresh.Erase()
		return
	}
	err = s.answer(ctx, ref, fresh)
	fresh.Erase()
	if !s.current() {
		return
	}
	s.confirm = nil
	if err != nil {
		s.say("CYFR did not take the confirmation: %s", s.sentence(err))
		return
	}
	s.say("Confirmed on this device.")
	return true
}

// errNotWaiting is a passkey request the CYFR does not hold: none by that
// ref, or one whose key is not a passkey as the log reads one.
var errNotWaiting = errors.New("CYFR holds no passkey request by that name")

// DrawPasskey fetches the passkey request ref names from the CYFR over the
// channel (pairing.waiting) and shows it on this device's own page, with
// the short code derived here from its key. Nothing a browser sent is
// drawn but the ref, and the code the CYFR names is not read: the person
// compares the one this device derives with the one the asking browser
// shows.
func (s *Shell) DrawPasskey(ctx context.Context, ref string) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if s.ch == nil {
		s.say(unlockToApprove)
		return
	}
	p, err := s.waiting(ctx, ref)
	if !s.current() {
		return
	}
	if err != nil {
		if s.passkey != nil && s.passkey.Ref == ref {
			s.passkey = nil
		}
		s.say("%s", s.waitingSentence(err))
		return
	}
	s.passkey = p
}

// waiting reads ref's passkey request from the CYFR: what this device
// draws before it signs. The key is read as the log reads one and must be
// a passkey.
func (s *Shell) waiting(ctx context.Context, ref string) (*PendingPasskey, error) {
	if ref == "" {
		return nil, errNotWaiting
	}
	raw, err := s.ch.Call(ctx, "pairing.waiting", map[string]any{"ref": ref})
	if err != nil {
		return nil, err
	}
	var got ops.PairingWaitingAnswer
	if err := json.Unmarshal(raw, &got); err != nil || len(got.Waiting) != 1 || got.Waiting[0].Ref != ref {
		return nil, errNotWaiting
	}
	// The key is the account log's own JSON, read as the log reads one.
	var listed any
	if err := json.Unmarshal(got.Waiting[0].Key, &listed); err != nil {
		return nil, errNotWaiting
	}
	key, ok := account.ReadKey(listed)
	if !ok || key.Kind != "passkey" {
		return nil, errNotWaiting
	}
	digest := keyDigest(key)
	if digest == "" {
		return nil, errNotWaiting
	}
	return &PendingPasskey{Ref: ref, Key: key, Code: account.ShortCode(key.Kid), Digest: digest, drawn: s.cfg.Now()}, nil
}

// waitingSentence is what the person reads when a passkey request could
// not be read from the CYFR.
func (s *Shell) waitingSentence(err error) string {
	if errors.Is(err, errNotWaiting) {
		return "CYFR no longer holds that request, so nothing was added."
	}
	return s.sentence(err) + " Nothing was added."
}

// DecidePasskey answers the drawn passkey request from the page that
// showed the key whose whole digest is digest (keyDigest): a page whose
// key is no longer the one drawn under ref (drawn again since, with a key
// that differs in any field, or not drawn any more), cancelled, timed out
// or changed at the CYFR since it was drawn (read again by its ref, the
// same whole key), signs nothing, and each is decided before the PIN is
// opened.
// Otherwise the PIN opens the key afresh, never the key this unlock holds,
// and that key signs the add_key entry adding the key the page showed to
// the account's log at its directory. The shell's one lock is held from
// the check to the signature, so no draw lands between them. The page
// says what happened. It answers whether the request is settled: the
// account lists the passkey now, or the person cancelled it.
func (s *Shell) DecidePasskey(ctx context.Context, ref, digest string, approve bool, secret []byte) bool {
	defer erase(secret)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return false
	}
	defer give()
	if s.ch == nil {
		s.say(unlockToApprove)
		return false
	}
	drawn := s.passkey
	switch {
	case drawn == nil || drawn.Ref != ref || digest == "" ||
		subtle.ConstantTimeCompare([]byte(drawn.Digest), []byte(digest)) != 1:
		s.say("That request changed since this window showed its code, so nothing was added. Approve it again in Settings, under Devices.")
		return false
	case !approve:
		s.passkey = nil
		s.say("Nothing was added.")
		s.settle(ctx, ref)
		return true
	case s.cfg.Now().Sub(drawn.drawn) >= confirmWindow:
		s.passkey = nil
		s.say("That request waited too long, so nothing was added. Approve it again in Settings, under Devices.")
		return false
	}
	now, err := s.waiting(ctx, ref)
	if !s.current() {
		return false
	}
	if err == nil && now.Digest != drawn.Digest {
		err = errNotWaiting
	}
	if err != nil {
		s.passkey = nil
		s.say("%s", s.waitingSentence(err))
		return false
	}
	fresh, err := s.fresh(ctx, s.rec, secret, "add the passkey "+drawn.Code+" to your account")
	erase(secret) // before any network; the deferred one is every other exit's
	if err != nil {
		if errors.Is(err, errUnanswered) {
			drawn.drawn = s.cfg.Now() // shown once more, for its button to ask again
		}
		return false
	}
	if !s.current() {
		fresh.Erase()
		return false
	}
	directory := s.rec.Directory
	if directory == "" {
		directory = s.cfg.Directory
	}
	d := account.Directory{URL: directory, Client: s.cfg.Client}
	err = account.Approve(ctx, d, s.rec.Identifier, s.rec.PublicKey, fresh.Sign, drawn.Key, s.cfg.Now().UnixMilli())
	fresh.Erase()
	if !s.current() {
		return false
	}
	s.passkey = nil
	switch {
	case err == nil:
		s.say("Added to your account. The browser that asked signs in with its passkey now.")
		s.settle(ctx, ref)
		return true
	case errors.Is(err, account.ErrListed):
		s.say("Your account lists that passkey already.")
		s.settle(ctx, ref)
		return true
	case errors.Is(err, account.ErrNotListed):
		s.say("Your account does not list this device any more, so it cannot add a passkey.")
	case errors.Is(err, account.ErrUnanswered):
		s.say("Your account's answer did not arrive, so this device does not know whether the passkey was added. " +
			"Sign in with it in the browser that asked, or look at your account's devices page, which lists every key.")
	case errors.Is(err, account.ErrUnreachable):
		s.say("Your account could not be reached just now. Nothing was added; approve it again in Settings, under Devices.")
	default:
		s.say("The passkey was not added: %s", s.sentence(err))
	}
	return false
}

// settle tells the CYFR that the person decided ref's passkey request
// here, added or refused, so their open pages show it no longer. A CYFR
// that does not hear it forgets the request when its time ends.
func (s *Shell) settle(ctx context.Context, ref string) {
	_, _ = s.ch.Call(ctx, "pairing.settle", map[string]any{"ref": ref})
}

// same is whether the confirmation at the CYFR is still the one drawn:
// its operation and preview.
func same(a, b *PendingConfirm) bool {
	return a.Operation == b.Operation && reflect.DeepEqual(a.Preview, b.Preview)
}

func erase(bufs ...[]byte) {
	for _, b := range bufs {
		clear(b)
	}
}
