// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"context"
	"errors"
	"fmt"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// The kinds of what the two nodes of a transfer say to each other, in the order
// in which they come to it. Each is said once, or again in the same words.
const (
	// From the node the home leaves: it asks for a place, hands on what the teller
	// keeps, and says that the home was handed over.
	prepare   = "prepare"
	bundle    = "bundle"
	handedOff = "handed_off"
	// Or that nothing comes of it.
	abandon = "abandon"
	// Whether the node that has the home by its claim has it, by that opening or a later one,
	// before anything of it is deleted here. It says routed to that, or refused. That is by
	// an id of its own. With the name of a key it is asked by the node that the home is offered
	// to, which has what was sealed to that: whether the home could be had back at the node that
	// sent it.
	confirm = "confirm"
	// From the one it comes to: that it does not take the home, the key that what
	// the teller keeps is sealed to, that the home is claimed, and that it is open.
	refused   = "refused"
	importKey = "import_key"
	claimed   = "claimed"
	routed    = "routed"
	// From a node that was put back, and that has a home by its claim of which nothing is
	// there that opens it: whoever had the home before may have that still. It is of no
	// transfer yet.
	missing = "missing"
)

// kinds are all of them, in the order in which they are taken away: the one that
// begins a transfer goes before all that comes of it, but for a refusal, which
// nobody looks for once that is gone, and the one that ends it goes last: what asks
// for a place is never there without it, once it was.
var kinds = []string{refused, prepare, confirm, missing, importKey, bundle, handedOff, claimed, routed, abandon}

// answers are those of a question, in the order in which they are taken away (confirm).
var answers = []string{refused, confirm, routed}

// said is the body of each. Which members one has is of its kind.
type said struct {
	// Home and Host are the home's, in every one but missing: whoever says that knows the
	// name of the home no more.
	Home string `json:"home"`
	Host string `json:"host,omitempty"`
	// Bytes are how many the home has on the disk it leaves.
	Bytes int64 `json:"bytes,omitempty"`
	// Key is what the teller's files are to be sealed to, and KID the name of the
	// one that they were.
	Key *homes.Recipient `json:"key,omitempty"`
	KID string           `json:"kid,omitempty"`
	// Bundle is those files, sealed.
	Bundle []byte `json:"bundle,omitempty"`
	// Generation is the last of the home on the node it leaves, or the first on
	// the one it comes to, or the least that is asked about.
	Generation int64 `json:"generation,omitempty"`
	// AuthorityRev is how often authority was taken away in the home by then, as the
	// witness of the node it leaves has it: with Generation, how far the home had
	// come. One that lacks it says nothing of that, which is not the same as none.
	AuthorityRev *int64 `json:"authority_rev,omitempty"`
	// Why is why the home is not taken.
	Why string `json:"why,omitempty"`
}

// mark is how far the home had come, of a body that says so.
func (s said) mark() store.Mark {
	return store.Mark{Generation: s.Generation, AuthorityRev: *s.AuthorityRev}
}

// Has is whether the body has what one of the kind has, and nothing else.
func (s said) Has(kind string) bool {
	only := said{Home: s.Home, Host: s.Host}
	is := homes.IsID(s.Home) && homes.IsName(s.Host)
	marked := s.Generation > 0 && s.AuthorityRev != nil && *s.AuthorityRev >= 0
	switch kind {
	case prepare:
		only.Bytes, is = s.Bytes, is && s.Bytes >= 0
	case importKey:
		only.Key, is = s.Key, is && s.Key != nil && s.Key.Whole()
	case bundle:
		only.KID, only.Bundle, only.Generation, only.AuthorityRev, is = s.KID, s.Bundle, s.Generation, s.AuthorityRev, is && marked && s.KID != "" && len(s.Bundle) > 0
	case handedOff:
		only.KID, only.Generation, only.AuthorityRev, is = s.KID, s.Generation, s.AuthorityRev, is && marked && s.KID != ""
	case claimed, routed:
		only.Generation, is = s.Generation, is && s.Generation > 0
	case confirm:
		only.KID, only.Generation, is = s.KID, s.Generation, is && s.Generation > 0
	case refused:
		only.Why, is = s.Why, is && s.Why != ""
	case abandon:
		// By which opening the node that says it has the home, where it has that and what opens it.
		only.Generation, is = s.Generation, is && s.Generation >= 0
	case missing:
		is = homes.IsID(s.Home) && s.Host == ""
	default:
		return false
	}
	return is && letters.Same(s, only)
}

// IsID is whether the text is written as a transfer's id is.
func IsID(text string) bool { return letters.IsID(text) }

// says has the other node of the transfer be told, by whoever is at that. Who looks at what is said is at
// none, and has but answers.
func (e *Transfers) says(ctx context.Context, t *under, kind string, body said) error {
	row := e.row(t)
	body.Home, body.Host = row.Home, row.Host
	return e.box.Say(ctx, e.other(row), row.ID, kind, body)
}

// answers has the other node be told where it asks still (letters.Box.Answer).
func (e *Transfers) answers(row store.Transfer, kind string, body said, over string, asks ...string) error {
	body.Home, body.Host = row.Home, row.Host
	_, err := e.box.Answer(e.ctx, e.other(row), row.ID, kind, body, over, asks...)
	return err
}

// other is the other node of the transfer.
func (e *Transfers) other(t store.Transfer) string {
	if t.From == e.self {
		return t.To
	}
	return t.From
}

// clear takes away all that was said of a transfer that is over, and answers whether it did. Where what opens
// the home was sent, the node that it was sealed to has it stay for as long as it may be the last
// (homes.Node.Spent). The one that sent it leaves that to the other, unless the home is open there.
func (e *Transfers) clear(ctx context.Context, row store.Transfer) (gone bool, err error) {
	stays := fmt.Sprintf("What was sent of it to the node %s stays in the object storage until that one has heard of this: it may be the last that opens the home. Nothing waits for that", row.To)
	gone, err = e.box.Clear(ctx, row.ID, kinds, func() (bool, error) {
		if row.From == e.self {
			return row.State == store.TransferDone, nil
		}
		stays = fmt.Sprintf("What was sent of it may be the last that opens the home, with the key that is here, and stays in the object storage until the node %s says that it has the home, or until `cyfr-hostd home remove %s`, typed here, which deletes that key", row.From, row.Home)
		had, err := e.had(ctx, row)
		if err != nil {
			return false, err
		}
		if over, err := e.hears(ctx, row, abandon); err != nil {
			return false, err
		} else if over != nil && row.Restored == 0 {
			had.Said = over.Generation
		}
		return e.Homes.Spent(ctx, row.Home, had)
	})
	if errors.Is(err, homes.ErrAwake) {
		return false, nil // It is looked at again.
	}
	if err != nil || gone {
		return gone, err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.kept[row.ID] = stays
	return false, nil
}

// hears is what the other node of the transfer said of that kind, or nil where
// it has not: what is there and is not from that node, for this one, of this
// transfer and of its home is as if it were not there.
func (e *Transfers) hears(ctx context.Context, t store.Transfer, kind string) (*said, error) {
	from, body, err := e.reads(ctx, t.ID, kind)
	if err != nil || body == nil {
		return nil, err
	}
	if from != e.other(t) || body.Home != t.Home || body.Host != t.Host {
		e.box.Doubt(t.ID, kind)
		return nil, nil
	}
	return body, nil
}

// reads is what is said of the kind about the transfer, and the node that said
// so to this one, or nil where nobody did that this node trusts.
func (e *Transfers) reads(ctx context.Context, id, kind string) (from string, body *said, err error) {
	body = new(said)
	if from, err = e.box.Hear(ctx, id, kind, body); err != nil || from == "" {
		return "", nil, err
	}
	return from, body, nil
}
