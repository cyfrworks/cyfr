// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"context"
	"errors"
	"fmt"
	"html/template"
	"io/fs"
	"os"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
)

// SignIn makes a Shell the CYFR app's sign-in: the shell of no CYFR, whose
// pages sign the app in to an account. It makes an account, puts this
// computer's key on one by a passkey on the account service's page, by the
// account's recovery code or by an approval on another device, or opens the
// one signed in and locked (Leave), by the same steps a box's screen takes;
// what follows is the app's (desktop.Service), which takes the key as it
// opens. The update's control is on the app's foot under these pages, as
// under every page of the app's with no CYFR in its list
// (internal/desktop/assets/rail.js).
// Config.Record is the key being made, or the locked account's.
type SignIn struct {
	// Mark is the app's mark, an image's data address, over the pages.
	Mark template.URL
	// Passkeys is whether this system uses passkeys in the app: it then
	// offers them, and otherwise an approval on another device.
	Passkeys bool
	// Kept is whether an account kept on this computer can be opened here,
	// by its name (Return).
	Kept func() bool
	// Window opens the account service's page that takes a passkey, in the
	// app's window, offering rec's key, which no file holds until that page
	// put it on an account. Opened, it took key; otherwise key stays the
	// caller's.
	Window func(ctx context.Context, rec *holder.Record, key *holder.Key) error
	// Code puts rec's key on the account the recovery code read as r names,
	// signed by r, and signs that account in. Signed in, it took key;
	// otherwise key stays the caller's. Either way r's key is erased.
	Code func(ctx context.Context, r *account.Recovery, rec *holder.Record, key *holder.Key) error
	// Underway is whether a sign-in begun on these pages is under way: the
	// passkey's page shows, or what it answered is being read. The pages
	// then say "Signing you in".
	Underway func() bool
	// Return is the key's record of the account kept here by the name
	// handle, which its page then opens.
	Return func(ctx context.Context, handle string) (*holder.Record, error)
	// Opened takes key, open, and rec, whose account lists it, for the
	// action ctx belongs to (Ended).
	Opened func(ctx context.Context, rec *holder.Record, key *holder.Key) error
	// Leave signs the locked account out; nil where none is signed in.
	Leave func()
}

// The ways in, each on a page of its own where it has something to show or
// type (Server.wayOn): the app's sign-in (WaySignIn), getting a name, and an
// approval on another device, the last two on a device's setup too.
const (
	WaySignIn = "signin"
	WayNew    = "new"
	WayPhone  = "phone"
)

// wayReturn is the page that asks for the PIN or the passphrase of the
// account kept here that was named on the first page, shown only in the answer
// to that name.
const wayReturn = "return"

// ErrNoPasskey is the passkey's page ending with no passkey used: the
// person closed the system's prompt or went back, the system had none for
// the account service, or the account takes none of those it had.
var ErrNoPasskey = errors.New("No passkey was used. If this computer has none saved for CYFR, sign in with your recovery code.")

// The ways in that cannot say which account a key they are given lands on,
// each a destination of its own, which no account's identifier is: the
// approval on a phone, and the passkey's page.
const (
	toPhone       = "the phone"
	toPasskeyPage = "the passkey's page"
)

// offer is the key a way in offers to: the account a recovery code names, or
// the destination of a way that cannot say which (toPhone, toPasskeyPage),
// to the page that holds its proof alone, and the one owner of C1
// (contracts/vectors/app_sign_in.json): one attempt, one key, one account. Where
// the system's key store keeps keys it is drawn now, for this offer alone,
// and is the caller's. Anywhere else it is the one made a moment ago under
// the PIN or the passphrase typed, which the shell holds (held): offered, it
// is bound to where it went, which it may be on from then on. There it may
// go again, a retry after a lost answer among it; offered anywhere else, it
// is given up, nothing is offered, and the pages ask for a new PIN or
// passphrase, which makes another. The caller holds the shell.
func (s *Shell) offer(proof []byte, to string) (rec *holder.Record, key *holder.Key, held bool) {
	s.refresh()
	if !s.holds(proof) {
		s.say("This page is from before, so it signs nobody in. Press Back, then try again.")
		return nil, nil, false
	}
	if s.cfg.ByStore {
		if s.rec != nil {
			return nil, nil, false
		}
		rec, err := s.drawRecord(nil, nil)
		if err != nil {
			return nil, nil, false
		}
		key, err := s.openRecord(rec, nil)
		if err != nil {
			s.say("%s", s.sentence(err))
			return nil, nil, false
		}
		return rec, key, false
	}
	if s.rec == nil || s.rec.Identifier != "" || s.key == nil || s.making != nil {
		return nil, nil, false
	}
	if s.bound != "" && s.bound != to {
		s.letGo()
		s.again = true
		s.say("The key this computer offered before may be on another account, so it makes a new one.")
		return nil, nil, false
	}
	s.bound = to
	return s.rec, s.key, true
}

// letGo gives up the key the shell held for a way in, erased, and the record
// of it. The caller holds the shell.
func (s *Shell) letGo() {
	if s.key != nil {
		s.key.Erase()
	}
	s.key, s.bound = nil, ""
	s.rec = nil
	if err := os.Remove(s.cfg.Record); err != nil && !errors.Is(err, fs.ErrNotExist) {
		s.say("This computer could not give up its key (%v).", err)
	}
}

// window opens the account service's page that takes a passkey, offering
// the key of this attempt alone (offer), which the attempt takes once the
// page is opened. A key the shell held and the page did not take stays held.
func (s *Shell) window(ctx context.Context, proof []byte) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	rec, key, held := s.offer(proof, toPasskeyPage)
	if key == nil {
		return
	}
	if !s.current() {
		if !held {
			key.Erase()
		}
		return
	}
	s.again, s.unused = false, false
	if err := s.cfg.SignIn.Window(ctx, rec, key); err != nil {
		if !held {
			key.Erase()
		}
		s.say("%s", s.sentence(err))
		s.again = true
		return
	}
	if held {
		s.key = nil // the attempt's now
		s.letGo()
	}
}

// phone shows the key held for the app's sign-in to the approval's page
// (offer), whose QR code a phone may put on any account. Only where the
// system's key store keeps no keys is there one to show.
func (s *Shell) phone(ctx context.Context, proof []byte) {
	_, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if _, key, held := s.offer(proof, toPhone); key != nil && !held {
		key.Erase()
	}
}

// waysProof is the proof the ways in are answered with where the system's
// key store keeps keys, for their forms to carry (offer); "" anywhere else,
// where the PIN or the passphrase that makes the key issues it.
func (s *Shell) waysProof(ctx context.Context) string {
	_, give, ok := s.take(ctx)
	if !ok {
		return ""
	}
	defer give()
	s.refresh()
	if !s.cfg.ByStore || s.rec != nil || !s.current() {
		return ""
	}
	return s.issueProof()
}

// code signs in with the recovery code the person typed, read, and erased,
// before anything waits on the network: what stays of it is the key it
// derives, which signs once (account.AddByRecovery). It offers the key a way
// in offers the account the code names (offer).
func (s *Shell) code(ctx context.Context, code, proof []byte) {
	r, err := account.ReadRecovery(code)
	defer r.Erase()
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if err != nil {
		s.say("%s", s.sentence(recoveryRefused(err)))
		return
	}
	rec, key, held := s.offer(proof, r.Identifier)
	if key == nil {
		return
	}
	if !s.current() {
		if !held {
			key.Erase()
		}
		return
	}
	err = s.cfg.SignIn.Code(ctx, r, rec, key)
	switch {
	case err == nil:
		s.key, s.bound = nil, ""
		return
	case !held:
		key.Erase()
	}
	s.say("%s", s.sentence(err))
}

// recoveryRefused is what the person reads for what is not a recovery code.
func recoveryRefused(err error) error {
	switch {
	case errors.Is(err, account.ErrNotACode):
		return errors.New("That is not a recovery code. Yours begins with CYFR-.")
	case errors.Is(err, account.ErrTypo):
		return errors.New("That recovery code has a typo. Check it, then try again.")
	}
	return err
}

// Ended shows the sign-in page again where still answers true, as the
// passkey's page ended without signing anyone in, saying err.
func (s *Shell) Ended(err error, still func() bool) { s.shownAgain(context.Background(), err, still) }

// shownAgain is Ended's, still asked once no page's action runs and before
// another can.
func (s *Shell) shownAgain(ctx context.Context, err error, still func() bool) {
	_, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if still() {
		s.say("%s", s.sentence(err))
		s.again, s.unused = true, errors.Is(err, ErrNoPasskey)
	}
}

// returning opens the account kept on this computer by the name handle, by
// the PIN or passphrase in secret or by the system's prompt, whichever its
// key is kept under. waits is its record while it is still to be opened: none
// typed yet, or what was asked came to nothing.
func (s *Shell) returning(ctx context.Context, handle string, secret []byte) (waits *holder.Record) {
	defer erase(secret)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return nil
	}
	defer give()
	rec, err := s.cfg.SignIn.Return(ctx, handle)
	if err != nil {
		s.typed = handle
		s.say("%s", s.sentence(err))
		return nil
	}
	if !rec.ByStore() && len(secret) == 0 {
		return rec
	}
	key, err := s.fresh(ctx, rec, secret, "sign in to your account")
	if err != nil {
		return rec
	}
	if err := s.cfg.SignIn.Opened(ctx, rec, key); err != nil {
		key.Erase()
		s.say("%s", s.sentence(err))
		return rec
	}
	return nil
}

// back is the person's Back on the sign-in's pages, an end of all begun on
// them as a lock is (Lock): it ends the generation before it takes the
// shell, so it waits for no action, and nothing begun before it signs
// anybody in (Ended). What the pages were making is then given up, its key
// and its record with it, so that the first page is shown again. An account
// its recovery code was saved for stays at the account service, and that
// code signs in to it.
func (s *Shell) back() {
	ended, _ := s.end(nil)
	s.mu.Lock()
	defer s.mu.Unlock()
	defer ended()
	s.notice, s.unreached = "", 0
	if s.cfg.SignIn.Leave != nil {
		return
	}
	if s.key != nil {
		s.key.Erase()
		s.key, s.bound = nil, ""
	}
	if s.making != nil {
		clear(s.making.key)
		s.making = nil
	}
	for _, path := range []string{s.attemptPath(), s.cfg.Record} {
		if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			s.notice = fmt.Sprintf("This computer could not give up what it was making (%v).", err)
			return
		}
	}
	s.rec, s.unfinished = nil, nil
	s.again, s.unused = false, false
}

// Ended is whether the action ctx belongs to began before a lock or a Back
// ended its generation: what it began signs nobody in and opens nothing.
func Ended(ctx context.Context) bool { return stale(ctx) }

// Open opens this CYFR for the app, which holds its account's key open
// (Config.Held): the channel connected under it, and the address that signs
// the app's pages in there once, as Ticket answers it. A shell it did not
// open is locked by its caller, which tells the CYFR nothing more.
func (s *Shell) Open(ctx context.Context) (string, error) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return "", errNotTaken
	}
	defer give()
	if err := s.connect(ctx, s.cfg.Held); err != nil {
		return "", err
	}
	return s.ticket(ctx)
}

// Tell shows sentence on the next page.
func (s *Shell) Tell(sentence string) { s.tell(context.Background(), sentence, nil) }
