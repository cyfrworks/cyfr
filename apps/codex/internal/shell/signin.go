// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"context"
	"errors"
	"html/template"
	"io/fs"
	"os"

	"github.com/cyfr/codex/internal/holder"
)

// SignIn makes a Shell the CYFR app's sign-in: the shell of no CYFR, whose
// pages sign the app in to an account. It makes an account, adds this
// computer's key to one by an approval on another device, or opens the one
// signed in and locked (Leave), by the same steps a box's screen takes; what
// follows is the app's (desktop.Service), which takes the key as it opens.
// Each page's foot holds Update CYFR, a press main answers
// (desktop/src/states.js updateSignedOut).
// Config.Record is the key being made, or the locked account's.
type SignIn struct {
	// Mark is the app's mark, an image's data address, over the first page.
	Mark template.URL
	// Passkeys is whether this system uses passkeys in the app: it then
	// offers them, and otherwise an approval on another device.
	Passkeys bool
	// Kept is whether an account kept on this computer can be opened here,
	// by its name (Return).
	Kept func() bool
	// Window opens the account service's page for way, WayPasskey or
	// WayRecovery, in the account window, offering rec's key, which no file
	// holds until that page put it on an account. It takes key.
	Window func(ctx context.Context, way string, rec *holder.Record, key *holder.Key) error
	// Return is the key's record of the account kept here by the name
	// handle, which its page then opens.
	Return func(ctx context.Context, handle string) (*holder.Record, error)
	// Opened takes key, open, and rec, whose account lists it.
	Opened func(rec *holder.Record, key *holder.Key) error
	// Leave signs the locked account out; nil where none is signed in.
	Leave func()
}

// The ways in that the first page offers, in the app's sign-in and, WayNew and
// WayPhone, on a device's setup, each on a page of its own where it has
// something to type (Server.wayOn).
const (
	WayPasskey  = "passkey"
	WayRecovery = "recovery"
	WayNew      = "new"
	WayPhone    = "phone"
)

// wayReturn is the page that asks for the PIN or the passphrase of the
// account kept here that was named on the first page, shown only in the answer
// to that name.
const wayReturn = "return"

// window makes a key and opens the account service's page for way with it.
func (s *Shell) window(ctx context.Context, way string, secret, again []byte) {
	defer erase(secret, again)
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.refresh()
	if s.rec != nil {
		return
	}
	rec, err := s.drawRecord(secret, again)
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
	if err := s.cfg.SignIn.Window(ctx, way, rec, key); err != nil {
		s.say("%s", s.sentence(err))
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

// TellIf shows sentence on the next page where still answers true (tell).
func (s *Shell) TellIf(sentence string, still func() bool) {
	s.tell(context.Background(), sentence, still)
}
