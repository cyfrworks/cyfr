// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/confirmation"
)

// unlockToApprove is what a locked device says where it is asked to let a
// device in.
const unlockToApprove = "Unlock this device first, then let the device in again from the page that asked."

// maxDepth is how deep what a CYFR writes is read: far past anything the
// catalog has.
const maxDepth = 64

// eachMemberOnce reads one JSON value from dec and is whether no object of
// it, at any depth to maxDepth, names a member twice.
func eachMemberOnce(dec *json.Decoder, depth int) bool {
	opens, err := dec.Token()
	if err != nil || depth > maxDepth {
		return false
	}
	closes := json.Delim('}')
	switch opens {
	case json.Delim('{'):
		named := map[string]bool{}
		for dec.More() {
			name, err := dec.Token()
			key, text := name.(string)
			if err != nil || !text || named[key] || !eachMemberOnce(dec, depth+1) {
				return false
			}
			named[key] = true
		}
	case json.Delim('['):
		closes = json.Delim(']')
		for dec.More() {
			if !eachMemberOnce(dec, depth+1) {
				return false
			}
		}
	default:
		return true
	}
	closed, err := dec.Token()
	return err == nil && closed == closes
}

// readObject reads raw as one JSON object, each member's value as it was
// written: no member is named twice, in it or in any object within it, and
// nothing follows it. A reader that took the last of two members by one
// name would read another object than the one that was sent.
func readObject(raw []byte) (map[string]json.RawMessage, bool) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	if !eachMemberOnce(dec, 0) {
		return nil, false
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, false
	}
	var members map[string]json.RawMessage
	return members, json.Unmarshal(raw, &members) == nil && members != nil
}

// answerNamed reads the home's answer to a call as the one named name, into
// what: an object of that one member (contracts/catalog). Where what is a
// struct, the answer's body is an object of the members the struct names
// and no other, each spelled exactly as it names it: the catalog's objects
// are closed, and a body that is not one of them is no answer. Whatever
// what is, no object of the answer names a member twice, at any depth
// (readObject).
func answerNamed(raw json.RawMessage, name string, what any) bool {
	answer, ok := readObject(raw)
	if !ok || len(answer) != 1 {
		return false
	}
	body, named := answer[name]
	if !named {
		return false
	}
	if of := reflect.TypeOf(what).Elem(); of.Kind() == reflect.Struct {
		members, ok := readObject(body)
		if !ok {
			return false
		}
		declared := map[string]bool{}
		for i := range of.NumField() {
			declared[of.Field(i).Tag.Get("json")] = true
		}
		for member := range members {
			if !declared[member] {
				return false
			}
		}
	}
	return json.Unmarshal(body, what) == nil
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
// beside what it shows: the card's own id, which settles it and is shown
// to nobody, the revision it is answered at, and the request the card has
// this device sign, which carries the record it shows.
type card struct {
	id       string
	revision int64
	request  account.Request
}

// waitingCard is what this device reads of one card (system.card's answer,
// contracts/catalog/system.yaml's Card).
type waitingCard struct {
	Card     string   `json:"card"`
	Revision *int64   `json:"revision"`
	Kind     string   `json:"kind"`
	State    string   `json:"state"`
	Sentence string   `json:"sentence"`
	Verdicts []string `json:"verdicts"`
	Signing  string   `json:"signing"`
	App      string   `json:"app"`
	// What a card holds that this device draws nothing of: its facts and
	// title are the CYFR's rendering of the record, which is drawn itself.
	Title     json.RawMessage `json:"title"`
	Facts     json.RawMessage `json:"facts"`
	Deadline  json.RawMessage `json:"deadline"`
	Verdict   json.RawMessage `json:"verdict"`
	Link      json.RawMessage `json:"link"`
	Line      json.RawMessage `json:"line"`
	Operation json.RawMessage `json:"operation"`
	Payload   json.RawMessage `json:"payload"`
}

// cardID is a card's id as a CYFR mints one: card_ and a UUID of version 7
// and RFC 9562's variant, lowercase.
var cardID = regexp.MustCompile(`^card_[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

// maxRevision is the most a card's revision is (contracts/catalog): the
// last integer every reader of JSON holds exactly.
const maxRevision = 1<<53 - 1

// unknownOutcome is whether err, a call's failure, leaves this device not
// knowing whether the CYFR did what was asked: the answer did not arrive,
// or the CYFR says that it does not know, that it failed or stopped part
// way, or that what the operation answered could not be read, or its
// refusal is none this device reads whole (refusalClass). Only a refusal
// read whole, of a class by which nothing is done, is the CYFR's word that
// nothing was done.
func unknownOutcome(err error) bool {
	var refused *IntentError
	if !errors.As(err, &refused) {
		return err != nil
	}
	class, read := refusalClass(err)
	return !read || !slices.Contains(definiteClasses, class)
}

// uncertainError is a confirmation whose outcome this device does not
// know, in the sentence that says so.
type uncertainError string

func (e uncertainError) Error() string { return string(e) }

// errConfirmationUnknown is a card the CYFR may have settled: its answer
// did not arrive, or is none this device reads as the card's settlement.
const errConfirmationUnknown = uncertainError("CYFR's answer did not arrive as this device reads one, so it does not know whether the change was confirmed. Look at the page that asked.")

// unconfirmed is what the person reads of a confirmation answer failed
// with err for: that the CYFR did not take it, in the CYFR's words, or
// that this device does not know whether it did.
func (s *Shell) unconfirmed(err error) string {
	var unknown uncertainError
	if errors.As(err, &unknown) {
		return string(unknown)
	}
	return "CYFR did not take the confirmation: " + s.sentence(err)
}

// The classes a CYFR refuses a call by (crates/prima's Class): those by
// which nothing was done, and those that leave it open whether it was.
var (
	definiteClasses = []string{"unauthenticated", "forbidden", "confirmation_required", "setup_required",
		"invalid_argument", "not_found", "conflict", "stale", "rate_limited", "not_owner", "unavailable", "corrupt"}
	openClasses = []string{"timeout", "cancelled", "uncertain", "internal"}
)

// refusalStages are the stages of a call's admission a CYFR refuses at
// (crates/prima's Stage).
var refusalStages = []string{"surface", "known", "shaped", "who", "whose", "where", "may", "room", "fresh", "once", "recorded", "handler"}

// refusalClass is the class the CYFR's refusal of a call names, err being
// that refusal as every surface writes one: a closed object, no member
// named twice, of its class, one of the classes there are, a reason, a
// message and the stage that refused, one of the stages there are, each
// text so spelled and none but the message empty, and the card it raised,
// by a card's id, where and only where it asks for a confirmation. A
// refusal that is any other is not read.
func refusalClass(err error) (class string, read bool) {
	var refused *IntentError
	if !errors.As(err, &refused) {
		return "", false
	}
	said, ok := readObject(refused.Raw)
	if !ok {
		return "", false
	}
	texts := map[string]string{}
	for name, value := range said {
		var text string
		if !slices.Contains([]string{"class", "reason", "message", "stage", "card"}, name) ||
			string(bytes.TrimSpace(value)) == "null" || json.Unmarshal(value, &text) != nil {
			return "", false
		}
		texts[name] = text
	}
	_, messaged := texts["message"]
	card, carded := texts["card"]
	class = texts["class"]
	known := slices.Contains(definiteClasses, class) || slices.Contains(openClasses, class)
	if !known || texts["reason"] == "" || !slices.Contains(refusalStages, texts["stage"]) || !messaged ||
		carded != (class == "confirmation_required") || (carded && !cardID.MatchString(card)) {
		return "", false
	}
	return class, true
}

// refusedAs is whether err is the CYFR's refusal of a call, of class.
func refusedAs(err error, class string) bool {
	named, read := refusalClass(err)
	return read && named == class
}

// pending reads the one card whose record is named ref, the record's
// public reference, from the CYFR (system.card): what this device draws
// before it signs. The card's id is one a CYFR mints, of which ref is the
// reference, and its revision one the catalog allows that a settlement
// can follow. It draws a confirmation this device may sign. The
// change's title, its operation and its preview are the record's, which
// the card's own request carries and its digest binds, so those are what
// is signed, and the record must name itself ref. The card's sentence and
// the tincture whose app asked are the CYFR's words beside them, which no
// signature covers.
func (s *Shell) pending(ctx context.Context, ref string) (*PendingConfirm, error) {
	if !account.IsReference(ref) {
		return nil, errNoConfirmation
	}
	raw, err := s.ch.Call(ctx, "system.card", map[string]any{"reference": ref})
	if refusedAs(err, "not_found") {
		return nil, errNoConfirmation
	}
	if err != nil {
		return nil, err
	}
	var c waitingCard
	if !answerNamed(raw, "card", &c) || !cardID.MatchString(c.Card) || confirmation.Ref(c.Card) != ref ||
		c.Revision == nil || *c.Revision < 0 || *c.Revision >= maxRevision {
		return nil, errUnreadableConfirmation
	}
	if c.Kind != "fresh_confirmation" || c.State != "open" {
		return nil, errNoConfirmation
	}
	if !slices.Contains(c.Verdicts, "sign") {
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
	if record["id"] != ref || record["home"] != s.cfg.Address || operation == "" || preview == nil || title == "" {
		return nil, errUnreadableConfirmation
	}
	var asker map[string]any
	if c.App != "" {
		asker = map[string]any{"kind": "frame", "name": c.App}
	}
	return &PendingConfirm{Ref: ref, Operation: operation, Preview: preview, Asker: asker,
		Words: &Words{Title: title, Sentence: c.Sentence}, card: card{c.Card, *c.Revision, r}, drawn: s.cfg.Now()}, nil
}

// Bound is what the page of a drawn confirmation carries back: the digest
// of the card's id, its revision and the digest of the request it has this
// device sign, so that only the page that showed this very card answers it.
func (p *PendingConfirm) Bound() string {
	digest, err := p.card.request.Digest()
	if err != nil {
		return ""
	}
	raw, err := account.JCS(map[string]any{"card": p.card.id, "revision": json.Number(strconv.FormatInt(p.card.revision, 10)), "request": account.B64(digest)})
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(raw)
	return account.B64(sum[:])
}

// stale is whether the page that answers showed another card than the one
// drawn now, by what it carries back (Bound), and says so: a window drawn
// before the card changed signs nothing.
func (s *Shell) stale(drawn *PendingConfirm, shown string) bool {
	bound := drawn.Bound()
	if bound != "" && subtle.ConstantTimeCompare([]byte(bound), []byte(shown)) == 1 {
		return false
	}
	s.say("That change is not the one this window showed any more, so nothing was signed. Confirm it again from the page that asked.")
	return true
}

// answer signs the drawn card by key (cyfr-sign-in/v1): the digest of the
// request the card carried, which Decide found unchanged at the CYFR, and
// settles the card, by its own id and at the revision drawn, with the
// answer {challenge, kid, sig} (system.settle). The card is settled once
// the CYFR answers so of that very card, at the revision after the one
// drawn and with the verdict sign. An answer that does not arrive, or is
// any other, is errConfirmationUnknown: the CYFR may have settled it.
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
	raw, err := s.ch.Call(ctx, "system.settle", map[string]any{"card": drawn.card.id, "revision": drawn.card.revision, "verdict": "sign", "signed": signed})
	var settled struct {
		Card     string `json:"card"`
		Revision *int64 `json:"revision"`
		Verdict  string `json:"verdict"`
	}
	switch {
	case unknownOutcome(err):
		return errConfirmationUnknown
	case err != nil:
		return err
	case !answerNamed(raw, "settled", &settled) || settled.Card != drawn.card.id || settled.Revision == nil ||
		*settled.Revision != drawn.card.revision+1 || settled.Verdict != "sign":
		return errConfirmationUnknown
	}
	return nil
}

// same is whether the card at the CYFR is still the one drawn: its id, its
// revision, and the request it has this device sign, whose digest covers
// the record shown.
func same(a, b *PendingConfirm) bool {
	return a.card.id == b.card.id && a.card.revision == b.card.revision && reflect.DeepEqual(a.card.request.Map, b.card.request.Map)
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
		// The name is the device's own word for itself: one that cannot be
		// shown as it is written, or is longer than a name, is not offered.
		if device["device"] != ref || len(name) > 64 || !account.IsShown(name) || !account.IsDigest(ref) {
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
		s.say("No device was let in. It still waits: you can refuse it in CYFR, under Devices.")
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
	fresh, err := s.fresh(ctx, s.rec, secret, "let the device "+drawn.Name+", whose key's code is "+drawn.Code+", in")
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
	raw, err := s.ch.Call(ctx, "pairing.settle", map[string]any{"device": ref, "verdict": "admit"})
	if !s.current() {
		return false
	}
	s.passkey = nil
	var admitted struct {
		Device string `json:"device"`
	}
	switch {
	case err != nil && !unknownOutcome(err):
		s.say("The device was not let in: %s", s.sentence(err))
		return false
	case err != nil || !answerNamed(raw, "admitted", &admitted) || admitted.Device != ref:
		// The CYFR may have let it in: its answer did not arrive, or is
		// none this device reads.
		s.say("CYFR's answer did not arrive as this device reads one, so it does not know whether the device was let in. Look at your devices in CYFR.")
		return false
	}
	s.say("Let in. It signs in as you now.")
	return true
}
