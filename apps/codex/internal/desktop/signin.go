// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"cmp"
	"context"
	_ "embed"
	"errors"
	"fmt"
	"html/template"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/shell"
)

// The app is signed in to one account, for every CYFR in it. Its key is made
// on this computer (shell.SignIn) and put on the account by a passkey on the
// account service's own page, which main shows in the app's window, by the
// account's recovery code, typed on the app's own page, or by a device of the
// person's that approves it; or it is the first key of an account made here. From then on the app holds it open, and each CYFR admits it by its
// first connection: the one thing a CYFR is given. A lock erases the open
// key, and the PIN, the passphrase or the system's prompt opens it again; a
// sign-out erases it and shows nothing of that account, whose folder waits
// for its return (Accounts).

// signedIn is the account signed in: its key's record, and the key open.
type signedIn struct {
	rec *holder.Record
	key *holder.Key
}

// called is what the app calls the account: its name, or the beginning of
// the identifier of one with none.
func (w *signedIn) called() string {
	if w.rec.Handle != "" {
		return "@" + w.rec.Handle
	}
	return w.rec.Identifier[:min(len(w.rec.Identifier), 12)]
}

// opening is one opening of the account service's passkey page (tests/
// fixtures/app_sign_in.json): its number to main, the attempt its page is
// given, the key drawn for it alone, which no file holds, and the records
// kept here whose keys the page may answer with in its place, by kid. It ends
// at the one answer main gives, and then nothing of its key is left unless the
// page put it on an account and ended at done. It is of the sign-in's pages
// it was pressed on, from, and signs nobody in once those are gone (signIn).
type opening struct {
	id      uint64
	from    *shell.Shell
	attempt string
	rec     *holder.Record
	key     *holder.Key
	known   map[string]*holder.Record
}

func (o *opening) end() {
	if o != nil {
		o.key.Erase()
	}
}

// signInWithin bounds what the app asks of the account service as the
// passkey's page has ended.
const signInWithin = 30 * time.Second

const (
	signedOutSentence = "Nobody is signed in to this app. Sign in first."
	noStoreSentence   = "This computer's key store did not answer, so the app cannot open a key kept there: quit the app and open it again."
)

// errTakenOff is a key its account's log shows added and later taken off
// (Service.standing). It is the one reason a key is deleted from this computer.
var errTakenOff = errors.New("Your account no longer lists this computer's key. Sign in another way.")

// errPagesGone ends a sign-in begun on pages the app shows no more: somebody
// signed in, signed out or locked the app meanwhile.
var errPagesGone = errors.New("This sign-in ended before it was done.")

//go:embed assets/device.css
var deviceCSS string

//go:embed assets/screen.css
var screenCSS string

// deviceStyle is the look of the sign-in's pages and of a confirmation's
// window in the app, and screenStyle of the device's pages on a box's
// screen: the console's, each.
var (
	deviceStyle = style(deviceCSS)
	screenStyle = style(screenCSS)
)

// openAt is sh's opening of its CYFR (shell.Shell.Open), which a test stands
// in for where none of it reaches a CYFR that opens a channel.
var openAt = (*shell.Shell).Open

// account is the app's account signed in, or nil: none, or a box's screen.
func (s *Service) account() *signedIn {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.who
}

// homes is the list of CYFRs here: a box's, or that of the account signed in
// to the app, an empty one with nobody signed in.
func (s *Service) homes() shell.Homes { return s.homesOf(s.account()) }

// homesOf is the list of CYFRs here for who, the account signed in: a
// box's, or who's, an empty one for nobody.
func (s *Service) homesOf(who *signedIn) shell.Homes {
	switch {
	case s.Box != "":
		return s.Homes
	case who != nil:
		return s.Accounts.homes(who.rec.Identifier)
	}
	return ""
}

// pressed is the list of the Connect in flight (Service.list).
func (s *Service) pressed() shell.Homes {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.list
}

// signedOutElsewhere shuts an account the app's folder no longer names: every
// CYFR opened reads it first.
func (s *Service) signedOutElsewhere() {
	if who := s.account(); who != nil {
		if rec, err := s.Accounts.current(); err == nil && (rec == nil || rec.Identifier != who.rec.Identifier) {
			s.shut(true, "")
		}
	}
}

// byStore is whether the app's key is made under the system's key store.
func (s *Service) byStore() bool { return s.Wrap != nil && s.Prompt }

// Start reads who is signed in to the app, before main hears ready: an
// account whose key the system's key store opens is open at once, any other
// waits on the sign-in's pages for its PIN or passphrase, and with nobody
// signed in they sign someone in.
func (s *Service) Start() {
	rec, err := s.Accounts.current()
	switch {
	case err != nil:
		_ = s.Accounts.signOut()
		s.signInPages(nil, "This computer could not read who was signed in ("+err.Error()+"). Sign in again.")
		return
	case rec == nil:
		why := ""
		if s.Prompt && s.Wrap == nil {
			why = noStoreSentence
		}
		s.signInPages(nil, why)
		return
	case !rec.ByStore():
		s.signInPages(rec, "")
		return
	}
	if s.Wrap == nil {
		s.signInPages(nil, "This computer's key store did not answer, so your key is not open. Quit the app and open it again, or sign in again.")
		return
	}
	key, err := rec.Open(s.Wrap)
	if err != nil {
		_ = s.Accounts.signOut()
		s.signInPages(nil, "This computer's key store does not open your key any more. Sign in again.")
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.setWho(rec, key)
}

// setWho gives the app rec's account and its open key, under s.mu, and asks
// again for the name of one the registry did not answer for.
func (s *Service) setWho(rec *holder.Record, key *holder.Key) {
	s.who = &signedIn{rec: rec, key: key}
	if rec.Handle == "" {
		go s.nameAccount(rec)
	}
}

// Ready is the first message main hears: the rail's address is in it where
// the rail shows.
func (s *Service) Ready() Message {
	m := Message{Type: TypeReady, URL: s.ReadyURL(), Update: s.UpdateURL()}
	if s.Box != "" || s.account() != nil {
		m.Rail = s.RailURL()
	}
	return m
}

// signInPages serves the sign-in's pages from now on (makePages).
func (s *Service) signInPages(locked *holder.Record, why string) {
	serve := s.makePages(locked, why)
	s.mu.Lock()
	defer s.mu.Unlock()
	serve()
}

// makePages makes the sign-in's pages, for locked, the account signed in
// whose key is not open, or with nil for anyone, saying why first. serve,
// under s.mu, puts them in the place of what the app shows.
func (s *Service) makePages(locked *holder.Record, why string) (serve func()) {
	var sh *shell.Shell
	passphrase := &shell.Passphrase{}
	cfg := shell.Config{Client: s.Client, Directory: s.Directory, DisplayName: s.DisplayName, Style: deviceStyle, Passphrase: passphrase,
		Wrap: s.Wrap, ByStore: s.byStore(), SignIn: &shell.SignIn{Mark: template.URL(logo), Passkeys: s.Passkeys, Return: s.returning,
			Kept: func() bool { return len(s.openable()) > 0 },
			Window: func(ctx context.Context, rec *holder.Record, key *holder.Key) error {
				return s.window(ctx, sh, rec, key)
			},
			Code: func(ctx context.Context, r *account.Recovery, rec *holder.Record, key *holder.Key) error {
				return s.byCode(ctx, sh, r, rec, key)
			},
			Underway: func() bool { return s.underway(sh) },
			Opened: func(ctx context.Context, rec *holder.Record, key *holder.Key) error {
				return s.signIn(ctx, sh, rec, key)
			}}}
	if locked != nil {
		cfg.Record, cfg.SignIn.Leave = s.Accounts.record(locked.Identifier), s.SignOut
	}
	if s.Shell != nil {
		s.Shell(&cfg)
	}
	open := func() (*shell.Shell, error) {
		if locked == nil {
			record, err := s.Accounts.making()
			if err != nil {
				return nil, err
			}
			cfg.Record = record
		}
		return shell.New(cfg)
	}
	var err error
	if sh, err = open(); err != nil && locked == nil && os.RemoveAll(filepath.Dir(cfg.Record)) == nil {
		// What was being made here cannot be read: it is given up, as
		// Sign in another way gives it up.
		sh, err = open()
	}
	// The pages' own Lock is the app's (Lock), as every Lock is: it ends a
	// sign-in under way too.
	var pages http.Handler = &shell.Server{Shell: sh, Lock: s.Lock}
	if err != nil {
		pages = http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			http.Error(w, "This app cannot sign anyone in on this computer ("+err.Error()+").", http.StatusInternalServerError)
		})
	} else if why != "" {
		sh.Tell(why)
	}
	return func() { s.signing, s.signer, s.signingFor, s.passphrase = pages, sh, locked, passphrase }
}

// signIn signs rec's account in, key open, from the sign-in's pages from: by a
// page of theirs (shell.SignIn.Opened, Code) or the passkey page's end (arrived).
// Pages the app shows no more sign nobody in, so nothing begun before a
// sign-out, a lock or another's sign-in does. The folder names the account in
// the hold that gives the app its key, so neither ever holds another's.
func (s *Service) signIn(ctx context.Context, from *shell.Shell, rec *holder.Record, key *holder.Key) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended || s.signer != from || shell.Ended(ctx) {
		return errPagesGone
	}
	if err := s.Accounts.signIn(rec); err != nil {
		return errors.New("This computer could not keep your sign-in (" + err.Error() + "). Try again.")
	}
	last := s.opening
	s.opening, s.arriving = nil, nil
	if last != nil && last.key != key {
		last.end()
	}
	s.signing, s.signer, s.signingFor, s.began = nil, nil, nil, false
	s.passphrase = &shell.Passphrase{}
	s.setWho(rec, key)
	s.changed()
	s.Tell(Message{Type: TypeSignedIn, Rail: s.RailURL()})
	return nil
}

// openable is the key's record of every account kept here whose key can be
// opened: by a PIN or a passphrase, or by the system's key store as it
// answers now.
func (s *Service) openable() []*holder.Record {
	return slices.DeleteFunc(s.Accounts.kept(), func(rec *holder.Record) bool {
		if !rec.ByStore() {
			return false
		}
		key, err := rec.Open(s.Wrap)
		if err != nil {
			return true
		}
		key.Erase()
		return false
	})
}

// returning is the key's record of the account kept on this computer by the
// name handle, for the sign-in's page to open (shell.SignIn.Return), once its
// account lets it (standing). A key taken off is gone from here from then on.
func (s *Service) returning(ctx context.Context, handle string) (*holder.Record, error) {
	unnamed := false
	for _, rec := range s.openable() {
		if rec.Handle == "" {
			rec.Handle = s.handleOf(ctx, rec.Identifier)
			unnamed = unnamed || rec.Handle == ""
		}
		if rec.Handle != handle {
			continue
		}
		err := s.standing(ctx, rec)
		if errors.Is(err, errTakenOff) {
			err = errors.Join(err, s.Accounts.drop(rec.Identifier))
		}
		if err != nil {
			return nil, err
		}
		return rec, nil
	}
	if unnamed {
		return nil, errors.New("The @names kept on this computer could not be read. Check its connection, then try again.")
	}
	return nil, errors.New("This computer keeps no sign-in of that @name. Sign in another way.")
}

// known is the record of every key kept here that the system's key store
// opens now, by kid, which a way in signs in with, in place of rec's, where
// the account lists one: none where rec is not kept so.
func (s *Service) known(rec *holder.Record) map[string]*holder.Record {
	known := map[string]*holder.Record{}
	if rec.ByStore() {
		for _, kept := range s.openable() {
			if kept.ByStore() {
				known[account.Kid(kept.PublicKey)] = kept
			}
		}
	}
	return known
}

// window opens the account service's passkey page in the app's window,
// offering rec's key, drawn for this opening alone, and naming the keys kept
// here that the system's key store opens now, which the page answers with
// where the account lists one. An account service that cannot be reached is
// said here, with no page opened, and pages the app shows no more, from,
// open none; either way key stays the caller's. An opening before it ends.
func (s *Service) window(ctx context.Context, from *shell.Shell, rec *holder.Record, key *holder.Key) error {
	service := account.Directory{URL: cmp.Or(s.Directory, account.DefaultDirectory), Client: s.Client}
	if _, err := service.Config(ctx); err != nil {
		return fmt.Errorf("The account service could not be reached at %s from this computer. Check its connection, then try again.", service.Origin())
	}
	o := &opening{from: from, attempt: NewToken(), rec: rec, key: key, known: s.known(rec)}
	page := service.Origin() + "/account/add#" + openFragment(o.attempt, rec.PublicKey, slices.Sorted(maps.Keys(o.known)))
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended || s.signer != from {
		return errPagesGone
	}
	s.opening.end()
	s.openings++
	o.id, s.opening = s.openings, o
	s.Tell(Message{Type: TypeAccount, ID: o.id, URL: page})
	return nil
}

// underway is whether a sign-in begun on from is under way: its passkey's
// page opened, or what that page answered being read (shell.SignIn.Underway).
func (s *Service) underway(from *shell.Shell) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.opening != nil && s.opening.from == from || s.arriving != nil && s.arriving.from == from
}

// openFragment is what the account service's page is opened with in the
// app's window (contracts/vectors/app_sign_in.json, opens): the attempt, the
// key pub offered, and the kids of the keys known here.
func openFragment(attempt string, pub []byte, known []string) string {
	return "app=1&attempt=" + attempt + "&key=" + account.B64(pub) + "&alg=ed25519&kind=device&code=" +
		account.ShortCode(account.Kid(pub)) + "&known=" + strings.Join(known, ",")
}

// doneFragment reads the page's ending with a key on the account (dones): the
// account, the kid of its key this computer holds, and the attempt answered.
func doneFragment(fragment string) (identifier, kid, attempt string, ok bool) {
	q, err := url.ParseQuery(fragment)
	if err != nil || len(q) != 3 || len(q["done"]) != 1 || len(q["kid"]) != 1 || len(q["attempt"]) != 1 {
		return "", "", "", false
	}
	identifier, kid, attempt = q.Get("done"), q.Get("kid"), q.Get("attempt")
	return identifier, kid, attempt, account.IsIdentifier(identifier) && account.IsDigest(kid)
}

// noneFragment reads the page's ending with no passkey used (nones): the
// attempt answered.
func noneFragment(fragment string) (attempt string, ok bool) {
	q, err := url.ParseQuery(fragment)
	if err != nil || len(q) != 2 || len(q["none"]) != 1 || q.Get("none") != "" || len(q["attempt"]) != 1 {
		return "", false
	}
	return q.Get("attempt"), true
}

// answered takes the opening numbered id, once, or nil for any other.
func (s *Service) answered(id uint64) *opening {
	s.mu.Lock()
	defer s.mu.Unlock()
	o := s.opening
	if o == nil || o.id != id || s.ended {
		return nil
	}
	s.opening = nil
	return o
}

// AccountFailed is main's account-failed: the opening came to nothing, and the
// person is told.
func (s *Service) AccountFailed(id uint64) {
	if o := s.answered(id); o != nil {
		s.nothing(o, errPageFailed)
	}
}

var (
	errPageFailed = errors.New("The account service's page did not open. Check this computer's connection, then try again.")
	errAnswered   = errors.New("The account service's page answered something this app did not ask for, so nobody was signed in. Try again.")
)

// AccountDone is main's account-done: the account the page named is signed
// in once its log is read and lists the key named; a page that ended with no
// passkey used signs nobody in.
func (s *Service) AccountDone(id uint64, fragment string) {
	o := s.answered(id)
	if o == nil {
		return
	}
	if attempt, none := noneFragment(fragment); none {
		if attempt != o.attempt {
			s.nothing(o, errAnswered)
			return
		}
		s.nothing(o, shell.ErrNoPasskey)
		return
	}
	s.mu.Lock()
	s.arriving = o
	s.mu.Unlock()
	go s.arrive(o, fragment)
}

// arrive ends the opening o at fragment.
func (s *Service) arrive(o *opening, fragment string) {
	ctx, cancel := context.WithTimeout(context.Background(), signInWithin)
	defer cancel()
	err := s.arrived(ctx, o, fragment)
	s.mu.Lock()
	if s.arriving == o {
		s.arriving = nil
	}
	s.mu.Unlock()
	if err != nil {
		s.nothing(o, err)
	}
}

// nothing ends the opening o, which came to nothing as err says: on the pages
// it was begun on, where the app still shows them and no other opening was
// begun on them since. Once they say it, main is told to show them again
// where they stand (TypeNotSignedIn): they are the same pages, and what the
// page main shows holds serves them still.
func (s *Service) nothing(o *opening, err error) {
	o.end()
	// Those pages are held here, so no action of theirs begins an opening or
	// signs in meanwhile.
	said := false
	o.from.Ended(err, func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		said = s.signer == o.from && !s.ended && s.openings == o.id
		return said
	})
	if said {
		s.Tell(Message{Type: TypeNotSignedIn})
	}
}

// arrived signs in the account o's page ended at.
func (s *Service) arrived(ctx context.Context, o *opening, fragment string) error {
	identifier, kid, attempt, ok := doneFragment(fragment)
	if !ok || attempt != o.attempt {
		return errAnswered
	}
	if err := s.landed(ctx, o.from, identifier, kid, o.rec, o.key, o.known); err != nil {
		return err
	}
	if kid != account.Kid(o.rec.PublicKey) {
		o.end()
	}
	return nil
}

// byCode puts rec's key on the account the recovery code read as r names,
// unless that account lists a key kept here, and signs the account in, from
// the sign-in's pages from (shell.SignIn.Code).
func (s *Service) byCode(ctx context.Context, from *shell.Shell, r *account.Recovery, rec *holder.Record, key *holder.Key) error {
	directory := account.Directory{URL: cmp.Or(s.Directory, account.DefaultDirectory), Client: s.Client}
	known := s.known(rec)
	identifier, kid, err := account.AddByRecovery(ctx, directory, r, account.DeviceKey(rec.PublicKey), slices.Sorted(maps.Keys(known)),
		time.Now().UnixMilli())
	if err != nil {
		return codeRefused(err)
	}
	if err := s.landed(ctx, from, identifier, kid, rec, key, known); err != nil {
		return err
	}
	if kid != account.Kid(rec.PublicKey) {
		key.Erase()
	}
	return nil
}

// codeRefused is what the person reads for a recovery code that signed nobody
// in.
func codeRefused(err error) error {
	var dir *account.DirectoryRefusal
	switch {
	case errors.Is(err, account.ErrCodeReplaced):
		return errors.New("That recovery code was replaced. Use your newest one.")
	case errors.Is(err, account.ErrMoved):
		return errors.New("Your account changed meanwhile, so nothing was added. Try again.")
	case errors.Is(err, account.ErrUnanswered):
		return errors.New("Your account did not answer in time. Try again.")
	case errors.As(err, &dir) && dir.Code == "not_found":
		return errors.New("No account has that recovery code.")
	}
	return err
}

// landed signs in the account identifier under the key kid names, once its
// log lists it as a device's: rec's, offered, or one kept here (known) for
// that same account. It takes key where it signs in with it.
func (s *Service) landed(ctx context.Context, from *shell.Shell, identifier, kid string, rec *holder.Record, key *holder.Key,
	known map[string]*holder.Record) error {
	kept, offered := known[kid], kid == account.Kid(rec.PublicKey)
	if !offered && (kept == nil || kept.Identifier != identifier) {
		return errAnswered
	}
	directory := account.Directory{URL: cmp.Or(s.Directory, account.DefaultDirectory), Client: s.Client}
	state, err := directory.Read(ctx, identifier)
	if err != nil {
		return err
	}
	if listed, ok := state.Key(kid); !ok || listed.Kind != "device" {
		return errors.New("Your account does not list this computer's key, so nobody was signed in. Try again.")
	}
	if offered {
		rec.Identifier, rec.Directory = identifier, directory.URL
	} else {
		if key, err = kept.Open(s.Wrap); err != nil {
			return err
		}
		rec = kept
	}
	rec.Handle = cmp.Or(s.handleOf(ctx, identifier), rec.Handle)
	if err := s.signIn(ctx, from, rec, key); err != nil {
		if !offered {
			key.Erase()
		}
		return err
	}
	return nil
}

// handleOf is the name the registry answers for identifier, or "".
func (s *Service) handleOf(ctx context.Context, identifier string) string {
	c, err := account.Directory{URL: cmp.Or(s.Directory, account.DefaultDirectory), Client: s.Client}.Config(ctx)
	if err != nil {
		return ""
	}
	named, err := account.Registry{Origin: c.Registry, Client: s.Client}.NameOf(ctx, identifier)
	if err != nil {
		return ""
	}
	return named.Handle
}

// nameAccount asks again for the name of an account signed in with none known.
func (s *Service) nameAccount(rec *holder.Record) {
	ctx, cancel := context.WithTimeout(context.Background(), signInWithin)
	defer cancel()
	named := *rec
	if named.Handle = s.handleOf(ctx, rec.Identifier); named.Handle == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.who != nil && s.who.rec == rec && named.Save(s.Accounts.record(rec.Identifier)) == nil {
		s.who = &signedIn{rec: &named, key: s.who.key}
		s.changed()
	}
}

// SignOut signs the app's account out. Nothing of it shows from then on, and
// its folder stays for its return.
func (s *Service) SignOut() { s.shut(true, "") }

// shut closes the app, nobody's key open once it returns, saying why on the
// sign-in's pages. Signing out, the
// account signed in is signed out, its name forgotten first, and the
// sign-in's pages are for anyone; a lock leaves the account signed in, its
// pages asking for its key again, and with nobody's key open makes the
// sign-in's pages anew for whom they were for. Which it is is decided in the
// one hold that serves the new pages, made outside it: where somebody signed
// in or out meanwhile, they are made again for what is there then. That hold
// clears the account and ends all that was begun under it or to sign in: a
// Connect, a CYFR opening, the pages before and what is in flight on them, a
// passkey's page and the answer of one, a key being opened (endSigning). main
// is told at once. The CYFR open is told, and the key erased, behind it, once
// nothing signs with it.
func (s *Service) shut(signOut bool, why string) {
	for {
		s.mu.Lock()
		forWhom := s.pagesFor(signOut)
		s.mu.Unlock()
		serve := s.makePages(forWhom, why)
		s.mu.Lock()
		if s.ended {
			s.mu.Unlock()
			return // End erases what is open
		}
		if s.pagesFor(signOut) != forWhom {
			s.mu.Unlock()
			continue
		}
		before := s.signer
		serve()
		if signOut {
			if err := s.Accounts.signOut(); err != nil && s.signer != nil {
				s.signer.Tell("This computer could not forget who was signed in (" + err.Error() + "): the app opens signed in at its next start.")
			}
		}
		who, sh, here, linked, connecting := s.who, s.sh, s.here, s.linked, s.connecting
		s.who = nil
		if signOut {
			s.forgetCYFRs()
		}
		s.letGo()
		s.past()
		s.endSigning(before)
		s.Tell(Message{Type: TypeSignedOut})
		s.retiring.Go(func() {
			if sh != nil {
				sh.Lock("")
			}
			here.end()
			linked.close()
			if connecting != nil {
				<-connecting
			}
			if who != nil {
				who.key.Erase()
			}
		})
		s.mu.Unlock()
		return
	}
}

// pagesFor is whom the sign-in's pages are made for as the app is shut,
// under s.mu: anyone at a sign-out; at a lock, the account signed in, locked,
// or, with nobody's key open, whom the pages shown are for.
func (s *Service) pagesFor(signOut bool) *holder.Record {
	switch {
	case signOut:
		return nil
	case s.who != nil:
		return s.who.rec
	}
	return s.signingFor
}

// endSigning ends, under s.mu, all begun to sign in: the passkey page's
// opening and the answer of one, and, behind the hold, the actions in flight
// on the sign-in's pages before, which are locked, the key they held erased.
func (s *Service) endSigning(before *shell.Shell) {
	s.opening.end()
	s.opening, s.arriving = nil, nil
	if before != nil {
		s.retiring.Go(func() { before.Lock("") })
	}
}

// standing is why rec's key opens its account no more, as the account service
// answers: errTakenOff, or the refusal of an account that was closed. Any other
// answer is nil and the CYFR decides, as at any unlock: a service out of reach,
// and a log that never held the key, which an older copy of it does not.
func (s *Service) standing(ctx context.Context, rec *holder.Record) error {
	state, err := account.Directory{URL: rec.Directory, Client: s.Client}.Read(ctx, rec.Identifier)
	var refused *account.DirectoryRefusal
	switch {
	case errors.As(err, &refused) && refused.Code == "gone":
		return err
	case err == nil && state.TakenOff(account.Kid(rec.PublicKey)):
		return errTakenOff
	}
	return nil
}
