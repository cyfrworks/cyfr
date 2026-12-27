// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"reflect"
	"slices"
	"time"

	"github.com/cyfr/codex/internal/account"
)

// unlockToApprove is what a locked device says where it is asked to let a
// device in.
const unlockToApprove = "Unlock this device first, then let the device in again from the page that asked."

// answerNamed reads the home's answer to a call as the one named name, into
// what: an object of that one member (contracts/catalog).
func answerNamed(raw json.RawMessage, name string, what any) bool {
	var answer map[string]json.RawMessage
	if json.Unmarshal(raw, &answer) != nil || len(answer) != 1 {
		return false
	}
	body, named := answer[name]
	return named && json.Unmarshal(body, what) == nil
}

// unlockChallenge is the challenge session.unlock answers a device that
// sent no proof.
func unlockChallenge(raw json.RawMessage) (json.RawMessage, error) {
	var challenge json.RawMessage
	if !answerNamed(raw, "challenge", &challenge) {
		return nil, errors.New("no challenge")
	}
	return challenge, nil
}

// unlockTicket is the ticket session.unlock answers a proof with, read as
// the ticket for session.
func unlockTicket(raw json.RawMessage, session string) (string, bool) {
	var got struct {
		ExpiresAt *int64 `json:"expires_at"`
		SessionID string `json:"session_id"`
		Ticket    string `json:"ticket"`
	}
	ok := answerNamed(raw, "ticketed", &got)
	return got.Ticket, ok && got.ExpiresAt != nil && got.Ticket != "" && got.SessionID == session
}

// card is what a drawn confirmation keeps of the card it was read from
// beside what it shows: the revision it is answered at, and the request
// the card has this device sign, which carries the record it shows.
type card struct {
	revision int64
	request  account.Request
}

// waitingCard is what this device reads of one card of system.cards
// (contracts/catalog/system.yaml's Card).
type waitingCard struct {
	Card     string   `json:"card"`
	Revision *int64   `json:"revision"`
	Kind     string   `json:"kind"`
	State    string   `json:"state"`
	Sentence string   `json:"sentence"`
	Verdicts []string `json:"verdicts"`
	Signing  string   `json:"signing"`
	App      string   `json:"app"`
}

// pending reads the card ref names from the cards that wait for this
// device's person (system.cards): what this device draws before it signs.
// It draws a confirmation this device may sign, from the record the
// card's own request carries and binds, so what is shown is what is
// signed.
func (s *Shell) pending(ctx context.Context, ref string) (*PendingConfirm, error) {
	raw, err := s.ch.Call(ctx, "system.cards", nil)
	if err != nil {
		return nil, err
	}
	var got struct {
		Cards []waitingCard `json:"cards"`
	}
	if err := json.Unmarshal(raw, &got); err != nil {
		return nil, errUnreadableConfirmation
	}
	at := slices.IndexFunc(got.Cards, func(c waitingCard) bool {
		return c.Card == ref && c.Kind == "fresh_confirmation" && c.State == "open"
	})
	if ref == "" || at < 0 {
		return nil, errNoConfirmation
	}
	c := got.Cards[at]
	if c.Revision == nil || !slices.Contains(c.Verdicts, "sign") {
		return nil, errUnreadableConfirmation
	}
	// The request is cyfr-sign-in/v1's own JSON, which ReadRequest reads and
	// checks, its record among it; nothing is drawn or signed without it.
	fragment, err := account.ParseFragment(c.Signing)
	if err != nil {
		return nil, errUnreadableConfirmation
	}
	r, err := account.ReadRequest(fragment)
	if err != nil || r.Purpose != "confirm" || r.Audience != s.cfg.Address {
		return nil, errUnreadableConfirmation
	}
	record, _ := r.Map["record"].(map[string]any)
	operation, _ := record["operation"].(string)
	preview, _ := record["preview"].(map[string]any)
	title, _ := r.Map["title"].(string)
	if operation == "" || preview == nil || title == "" {
		return nil, errUnreadableConfirmation
	}
	var asker map[string]any
	if c.App != "" {
		asker = map[string]any{"kind": "frame", "name": c.App}
	}
	return &PendingConfirm{Ref: ref, Operation: operation, Preview: preview, Asker: asker,
		Words: &Words{Title: title, Sentence: c.Sentence}, card: card{*c.Revision, r}, drawn: s.cfg.Now()}, nil
}

// answer signs the drawn card ref by key (cyfr-sign-in/v1): the digest of the
// request the card carried, which Decide found unchanged at the CYFR, and
// settles the card with the answer {challenge, kid, sig} (system.settle).
func (s *Shell) answer(ctx context.Context, ref string, key Signer) error {
	drawn := s.confirm
	if drawn == nil || drawn.Ref != ref {
		return errNoConfirmation
	}
	answer, err := drawn.card.request.Answer(account.Kid(s.rec.PublicKey), key.Sign)
	if err != nil {
		return err
	}
	signed, err := account.Fragment(answer)
	if err != nil {
		return err
	}
	_, err = s.ch.Call(ctx, "system.settle", map[string]any{"card": ref, "revision": drawn.card.revision, "verdict": "sign", "signed": signed})
	return err
}

// same is whether the card at the CYFR is still the one drawn: its
// revision, and the request it has this device sign, whose digest covers
// the record shown.
func same(a, b *PendingConfirm) bool {
	return a.card.revision == b.card.revision && reflect.DeepEqual(a.card.request.Map, b.card.request.Map)
}

// PendingPasskey is a device that waits to be let in to the CYFR as this
// device's person, as the shell drew it from the CYFR: its ref, the id of
// its key, the name it gave, the short code derived here from that id, the
// digest of what the CYFR said of it, which the page's form carries back,
// and when it was drawn.
type PendingPasskey struct {
	Ref    string
	Name   string
	Code   string
	Digest string
	drawn  time.Time
}

// waiting reads the device ref names from the devices that wait
// (pairing.waiting): what this device draws before its person lets it in.
func (s *Shell) waiting(ctx context.Context, ref string) (*PendingPasskey, error) {
	if ref == "" {
		return nil, errNotWaiting
	}
	raw, err := s.ch.Call(ctx, "pairing.waiting", nil)
	if err != nil {
		return nil, err
	}
	var got struct {
		Devices []map[string]any `json:"devices"`
	}
	if !answerNamed(raw, "waiting", &got) {
		return nil, errNotWaiting
	}
	for _, device := range got.Devices {
		name, _ := device["name"].(string)
		if device["device"] != ref || name == "" || !account.IsDigest(ref) {
			continue
		}
		said, err := account.JCS(device)
		if err != nil {
			return nil, errNotWaiting
		}
		sum := sha256.Sum256(said)
		return &PendingPasskey{Ref: ref, Name: name, Code: account.ShortCode(ref), Digest: account.B64(sum[:]), drawn: s.cfg.Now()}, nil
	}
	return nil, errNotWaiting
}

// waitingSentence is what the person reads when a device that waits could
// not be read from the CYFR.
func (s *Shell) waitingSentence(err error) string {
	if errors.Is(err, errNotWaiting) {
		return "CYFR no longer holds that request, so no device was let in."
	}
	return s.sentence(err) + " No device was let in."
}

// DecidePasskey answers the drawn device from the page that showed what
// the CYFR said of it, whose digest is digest: a page whose device is no
// longer the one drawn under ref, cancelled, timed out or changed at the
// CYFR since it was drawn, lets nothing in, and each is decided before the
// PIN is opened. Otherwise the PIN opens the key afresh, as the person's
// word that it is they who answer, and the CYFR is told to let the device
// in (pairing.settle). A cancelled request waits on at the CYFR, where its
// person can refuse it. The shell's one lock is held from the check to the
// answer, so no draw lands between them. The page says what happened. It
// answers whether the request is settled here: the device is let in, or
// the person cancelled.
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
		s.say("That request changed since this window showed its code, so no device was let in. Answer it again from the page that asked.")
		return false
	case !approve:
		s.passkey = nil
		s.say("No device was let in.")
		return true
	case s.cfg.Now().Sub(drawn.drawn) >= confirmWindow:
		s.passkey = nil
		s.say("That request waited too long, so no device was let in. Answer it again from the page that asked.")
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
	fresh, err := s.fresh(ctx, s.rec, secret, "let the device "+drawn.Name+" in")
	erase(secret) // before any network; the deferred one is every other exit's
	if err != nil {
		if errors.Is(err, errUnanswered) {
			drawn.drawn = s.cfg.Now() // shown once more, for its button to ask again
		}
		return false
	}
	fresh.Erase()
	if !s.current() {
		return false
	}
	_, err = s.ch.Call(ctx, "pairing.settle", map[string]any{"device": ref, "verdict": "admit"})
	if !s.current() {
		return false
	}
	s.passkey = nil
	if err != nil {
		s.say("The device was not let in: %s", s.sentence(err))
		return false
	}
	s.say("Let in. It signs in as you now.")
	return true
}
