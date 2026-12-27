// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package shell

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"reflect"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/ops"
)

// unlockToApprove is what a locked device says where it is asked to
// approve.
const unlockToApprove = "Unlock this device first, then approve the passkey again in Settings, under Devices."

// card is what a drawn confirmation keeps of its record beside what it
// shows: nothing, as the CYFR is asked for the request to sign by the
// record's ref.
type card struct{}

// unconfirmed is what the person reads of a confirmation the CYFR did not
// take, as answer failed with err.
func (s *Shell) unconfirmed(err error) string {
	return "CYFR did not take the confirmation: " + s.sentence(err)
}

// stale is whether the page that answers showed another record than the
// one drawn now: never, as the record is read again by its ref and held to
// the one drawn (same).
func (s *Shell) stale(*PendingConfirm, string) bool { return false }

// unlockChallenge is the challenge session.unlock answers a device that
// sent no proof.
func unlockChallenge(raw json.RawMessage) (json.RawMessage, error) {
	var asked ops.SessionUnlockAnswer
	if err := json.Unmarshal(raw, &asked); err != nil {
		return nil, err
	}
	challenge, _ := asked.Challenge.Get()
	return challenge, nil
}

// unlockTicket is the ticket session.unlock answers a proof with, read as
// the ticket for session.
func unlockTicket(raw json.RawMessage, session string) (string, bool) {
	var got ops.SessionUnlockAnswer
	if err := json.Unmarshal(raw, &got); err != nil {
		return "", false
	}
	ticket, hasTicket := got.Ticket.Get()
	id, hasSession := got.SessionId.Get()
	_, hasExpiry := got.ExpiresAt.Get()
	return ticket, hasTicket && hasSession && hasExpiry && ticket != "" && id == session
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
		words = &Words{Title: r.Words.Title, Sentence: r.Words.Sentence}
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
