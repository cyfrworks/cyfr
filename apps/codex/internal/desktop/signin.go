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
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/shell"
)

// The app is signed in to one account, for every CYFR in it. Its key is made
// on this computer (shell.SignIn) and put on the account by the account
// service's own page, in the account window main opens, or by a device of
// the person's that approves it; or it is the first key of an account made
// here. From then on the app holds it open, and each CYFR admits it by its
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

// opening is one opening of the account window (tests/fixtures/
// app_sign_in.json): its number to main, the attempt its page is given, the
// key drawn for it alone, which no file holds, and the records kept here
// whose keys the page may answer with in its place, by kid. It ends at the
// one answer main gives, and then nothing of its key is left unless the page
// put it on an account.
type opening struct {
	id      uint64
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
// account window's page has ended.
const signInWithin = 30 * time.Second

const signedOutSentence = "Nobody is signed in to this app. Sign in first."

//go:embed assets/device.css
var deviceCSS string

// deviceStyle is the look of the sign-in's pages and of a confirmation's
// window in the app, the console's.
var deviceStyle = style(deviceCSS)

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
func (s *Service) homes() shell.Homes {
	if s.Box != "" {
		return s.Homes
	}
	if who := s.account(); who != nil {
		return s.Accounts.homes(who.rec.Identifier)
	}
	return ""
}

// signedOutElsewhere shuts an account the app's folder no longer names: every
// CYFR opened reads it first.
func (s *Service) signedOutElsewhere() {
	if who := s.account(); who != nil {
		if rec, err := s.Accounts.current(); err == nil && (rec == nil || rec.Identifier != who.rec.Identifier) {
			s.shut(nil, "")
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
		s.signInPages(nil, "")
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
	s.who = &signedIn{rec: rec, key: key}
	s.mu.Unlock()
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

// signInPages serves the sign-in's pages, for locked, the account signed in
// whose key is not open, or with nil for anyone, saying why first.
func (s *Service) signInPages(locked *holder.Record, why string) {
	cfg := shell.Config{Client: s.Client, Directory: s.Directory, DisplayName: s.DisplayName, Style: deviceStyle,
		Wrap: s.Wrap, ByStore: s.byStore(), SignIn: &shell.SignIn{Mark: template.URL(logo), Passkeys: s.Passkeys, Window: s.window, Return: s.returning, Opened: s.signIn}}
	for _, kept := range s.Accounts.kept() {
		cfg.SignIn.Kept = cfg.SignIn.Kept || !kept.ByStore()
	}
	if locked != nil {
		cfg.Record, cfg.SignIn.Leave = s.Accounts.record(locked.Identifier), s.SignOut
	}
	s.mu.Lock()
	s.passphrase = &shell.Passphrase{}
	cfg.Passphrase = s.passphrase
	s.mu.Unlock()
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
	sh, err := open()
	if err != nil && locked == nil && os.RemoveAll(filepath.Dir(cfg.Record)) == nil {
		// What was being made here cannot be read: it is given up, as
		// Sign in another way gives it up.
		sh, err = open()
	}
	var pages http.Handler = &shell.Server{Shell: sh}
	if err != nil {
		pages = http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			http.Error(w, "This app cannot sign anyone in on this computer ("+err.Error()+").", http.StatusInternalServerError)
		})
	} else if why != "" {
		sh.Tell(why)
	}
	s.mu.Lock()
	s.signing, s.signer = pages, sh
	s.mu.Unlock()
}

// signIn signs rec's account in, key open: from a page of the sign-in's
// (shell.SignIn.Opened) or the account window's end (arrived).
func (s *Service) signIn(rec *holder.Record, key *holder.Key) error {
	s.mu.Lock()
	gone := s.ended || s.who != nil
	s.mu.Unlock()
	if gone {
		return errors.New("This app is signed in already or is ending. Nothing was changed")
	}
	if err := s.Accounts.signIn(rec); err != nil {
		return errors.New("This computer could not keep your sign-in (" + err.Error() + "). Try again.")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	last := s.opening
	s.opening = nil
	if last != nil && last.key != key {
		last.end()
	}
	s.who, s.signing, s.signer, s.began = &signedIn{rec: rec, key: key}, nil, nil, false
	s.passphrase = &shell.Passphrase{}
	s.changed()
	s.Tell(Message{Type: TypeSignedIn, Rail: s.RailURL()})
	return nil
}

// returning signs in an account kept on this computer by its name and the
// PIN or passphrase its key is under (shell.SignIn.Return).
func (s *Service) returning(handle string, secret []byte) error {
	for _, rec := range s.Accounts.kept() {
		if rec.Handle != handle || rec.ByStore() {
			continue
		}
		key, err := rec.Open(secret)
		if err != nil {
			return err
		}
		if err := s.signIn(rec, key); err != nil {
			key.Erase()
			return err
		}
		return nil
	}
	return errors.New("This computer keeps no sign-in of that name. Use your recovery code, or approve this computer on your phone.")
}

// The account service's pages the app's window opens, by the way of signing
// in (shell.SignIn.Window).
var accountPages = map[string]string{shell.WayPasskey: "/account/add", shell.WayRecovery: "/account/recover"}

// window opens the account service's page for way in the account window,
// offering rec's key, drawn for this opening alone, and naming the keys kept
// here that the system's key store opens now, which the page answers with
// where the account lists one. An account service that cannot be reached is
// said here, with no window opened. An opening before it ends.
func (s *Service) window(ctx context.Context, way string, rec *holder.Record, key *holder.Key) error {
	service := account.Directory{URL: cmp.Or(s.Directory, account.DefaultDirectory), Client: s.Client}
	if _, err := service.Config(ctx); err != nil {
		key.Erase()
		return fmt.Errorf("The account service could not be reached at %s from this computer. Check its connection, then try again.", service.Origin())
	}
	o := &opening{attempt: NewToken(), rec: rec, key: key, known: map[string]*holder.Record{}}
	kids := []string{}
	if rec.ByStore() {
		for _, kept := range s.Accounts.kept() {
			if !kept.ByStore() {
				continue
			}
			if k, err := kept.Open(s.Wrap); err == nil {
				k.Erase()
				kid := account.Kid(kept.PublicKey)
				o.known[kid] = kept
				kids = append(kids, kid)
			}
		}
	}
	page := service.Origin() + accountPages[way] + "#" +
		openFragment(o.attempt, rec.PublicKey, kids)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.opening.end()
	s.openings++
	o.id, s.opening = s.openings, o
	s.Tell(Message{Type: TypeAccount, ID: o.id, URL: page})
	return nil
}

// openFragment is what the account service's page is opened with in the
// app's window (tests/fixtures/app_sign_in.json, opens): the attempt, the
// key pub offered, and the kids of the keys known here.
func openFragment(attempt string, pub []byte, known []string) string {
	return "app=1&attempt=" + attempt + "&key=" + account.B64(pub) + "&alg=ed25519&kind=device&code=" +
		account.ShortCode(account.Kid(pub)) + "&known=" + strings.Join(known, ",")
}

// doneFragment reads what that page ended at (dones): the account, the kid
// of its key this computer holds, and the attempt answered.
func doneFragment(fragment string) (identifier, kid, attempt string, ok bool) {
	q, err := url.ParseQuery(fragment)
	if err != nil || len(q) != 3 || len(q["done"]) != 1 || len(q["kid"]) != 1 || len(q["attempt"]) != 1 {
		return "", "", "", false
	}
	identifier, kid, attempt = q.Get("done"), q.Get("kid"), q.Get("attempt")
	return identifier, kid, attempt, account.IsIdentifier(identifier) && account.IsDigest(kid)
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

// AccountClosed is main's account-closed: the key drawn for that opening is
// gone, whatever its page did with it.
func (s *Service) AccountClosed(id uint64) { s.answered(id).end() }

// AccountDone is main's account-done: the account the page named is signed
// in once its log is read and lists the key named.
func (s *Service) AccountDone(id uint64, fragment string) {
	o := s.answered(id)
	if o == nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), signInWithin)
		defer cancel()
		if err := s.arrived(ctx, o, fragment); err != nil {
			o.end()
			s.mu.Lock()
			sh, ended := s.signer, s.ended
			s.mu.Unlock()
			if sh != nil && !ended {
				sh.Tell(shell.Sentence(err))
				s.Tell(Message{Type: TypeSignedOut})
			}
		}
	}()
}

// arrived signs in the account o's page ended at.
func (s *Service) arrived(ctx context.Context, o *opening, fragment string) error {
	identifier, kid, attempt, ok := doneFragment(fragment)
	rec, offered := o.known[kid], kid == account.Kid(o.rec.PublicKey)
	if offered {
		rec = o.rec
	}
	if !ok || attempt != o.attempt || rec == nil || !offered && rec.Identifier != identifier {
		return errors.New("The sign-in window answered something this app did not ask for, so nobody was signed in. Try again.")
	}
	directory := account.Directory{URL: cmp.Or(s.Directory, account.DefaultDirectory), Client: s.Client}
	state, err := directory.Read(ctx, identifier)
	if err != nil {
		return err
	}
	if listed, ok := state.Key(kid); !ok || listed.Kind != "device" {
		return errors.New("Your account does not list this computer's key, so nobody was signed in. Try again.")
	}
	key := o.key
	if offered {
		rec.Identifier, rec.Directory = identifier, directory.URL
	} else if key, err = rec.Open(s.Wrap); err != nil {
		return err
	}
	rec.Handle = cmp.Or(s.handleOf(ctx, identifier), rec.Handle)
	if err := s.signIn(rec, key); err != nil {
		key.Erase()
		return err
	}
	if !offered {
		o.end()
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
func (s *Service) SignOut() { s.shut(nil, "") }

// shut closes the app's account: to locked, that account, which stays signed
// in and whose key is opened again on the sign-in's pages, or with nil signed
// out, its name forgotten first; why is said there. main is told at once. The
// CYFR open is told, and the key erased, behind it, once nothing signs with
// it.
func (s *Service) shut(locked *holder.Record, why string) {
	if locked == nil {
		if err := s.Accounts.signOut(); err != nil {
			why = "This computer could not forget who was signed in (" + err.Error() + "): the app opens signed in at its next start."
		}
	}
	s.mu.Lock()
	who, sh, here, linked, connecting := s.who, s.sh, s.here, s.linked, s.connecting
	if s.ended {
		s.mu.Unlock()
		return // End erases what is open
	}
	s.who = nil
	s.letGo()
	s.retiring.Add(1)
	s.mu.Unlock()
	s.signInPages(locked, why)
	s.lockStep(nil)
	s.mu.Lock()
	s.opening.end()
	s.opening = nil
	s.Tell(Message{Type: TypeSignedOut})
	s.mu.Unlock()
	go func() {
		defer s.retiring.Done()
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
	}()
}

// unlisted is whether rec's account lists its key no more, as the account's
// own log says; a log that cannot be read says nothing.
func (s *Service) unlisted(ctx context.Context, rec *holder.Record) bool {
	state, err := account.Directory{URL: rec.Directory, Client: s.Client}.Read(ctx, rec.Identifier)
	if err != nil {
		return false
	}
	_, listed := state.Key(account.Kid(rec.PublicKey))
	return !listed
}
