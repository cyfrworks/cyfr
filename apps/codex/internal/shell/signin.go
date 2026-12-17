// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"context"
	"errors"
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
// opens. Each page's foot holds Update CYFR, a press main answers
// (desktop/src/states.js updateSignedOut).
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
	// Code puts rec's key on the account the recovery code names and signs
	// that account in. Signed in, it took key; otherwise key stays the
	// caller's, and an error of account.ErrUnanswered says the key may be on
	// the account all the same.
	Code func(ctx context.Context, code []byte, rec *holder.Record, key *holder.Key) error
	// Underway is whether a sign-in begun on these pages is under way: the
	// passkey's page shows, or what it answered is being read. The pages
	// then say "Signing you in".
	Underway func() bool
	// Return is the key's record of the account kept here by the name
	// handle, which its page then opens.
	Return func(ctx context.Context, handle string) (*holder.Record, error)
	// Opened takes key, open, and rec, whose account lists it.
	Opened func(rec *holder.Record, key *holder.Key) error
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

// offered is the key a way in offers an account: drawn now under the
// system's key store, or, where this computer keeps keys under a PIN or a
// passphrase, the one made a moment ago under what the person typed, which
// the shell holds, for the page that holds its proof (held). The caller
// holds the shell.
func (s *Shell) offered(proof []byte) (rec *holder.Record, key *holder.Key, held bool) {
	s.refresh()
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
	if s.rec == nil || s.rec.Identifier != "" || s.key == nil || s.making != nil || !s.holds(proof) {
		return nil, nil, false
	}
	return s.rec, s.key, true
}

// letGo gives up the key the shell held for a way in, and the record of it,
// which the way's attempt holds from here or which may be on an account
// nobody signed in to. The caller holds the shell.
func (s *Shell) letGo() {
	s.key = nil
	s.rec = nil
	if err := os.Remove(s.cfg.Record); err != nil && !errors.Is(err, fs.ErrNotExist) {
		s.say("This computer could not give up its key (%v).", err)
	}
}

// window opens the account service's page that takes a passkey, offering
// the key of this attempt alone (offered), which the attempt takes once the
// page is opened. A key the shell held and the page did not take stays held.
func (s *Shell) window(ctx context.Context, proof []byte) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	rec, key, held := s.offered(proof)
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
		s.letGo()
	}
}

// code signs in with the recovery code the person typed, offering the key
// a way in offers (offered). A key the shell held stays held for another
// try, but where the account's answer was lost and the key may be on it.
func (s *Shell) code(ctx context.Context, code, proof []byte) {
	defer erase(code)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	rec, key, held := s.offered(proof)
	if key == nil {
		return
	}
	if !s.current() {
		if !held {
			key.Erase()
		}
		return
	}
	err := s.cfg.SignIn.Code(ctx, code, rec, key)
	switch {
	case err == nil:
		s.key = nil
		return
	case !held:
		key.Erase()
	case errors.Is(err, account.ErrUnanswered):
		key.Erase()
		s.letGo()
	}
	s.say("%s", s.sentence(err))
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
	if err := s.cfg.SignIn.Opened(rec, key); err != nil {
		key.Erase()
		s.say("%s", s.sentence(err))
		return rec
	}
	return nil
}

// startOver gives up what the pages were making, its key and its record
// with it, so that the first page is shown again. An account its recovery
// code was saved for stays at the account service, and that code signs in
// to it.
func (s *Shell) startOver(ctx context.Context) {
	_, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	if s.cfg.SignIn.Leave != nil || !s.current() {
		return
	}
	if s.key != nil {
		s.key.Erase()
		s.key = nil
	}
	if s.making != nil {
		clear(s.making.key)
		s.making = nil
	}
	for _, path := range []string{s.attemptPath(), s.cfg.Record} {
		if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			s.say("This computer could not give up what it was making (%v).", err)
			return
		}
	}
	s.rec, s.unfinished = nil, nil
	s.again, s.unused = false, false
}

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
