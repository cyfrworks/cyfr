// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"context"
	"errors"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// The kinds of what the two nodes say to each other. Each is said again in the
// place of what it said before.
const (
	// From the node that has the home: that the other is to stand by, what the
	// home's teller keeps now, and all of that, sealed.
	appoint = "appoint"
	current = "current"
	bundle  = "bundle"
	// How far the home has come, by what the node has as its rollback witness.
	witness = "witness"
	// Or that it is not to any more.
	dismiss = "dismiss"
	// From the one that stands by: that it does not, and the key that what the
	// teller keeps next is to be sealed to, with what it has of that by now.
	refused   = "refused"
	importKey = "import_key"
)

// kinds are all of them, in the order in which they are taken away: what asks a
// node to stand by is never there without what ends that, once it was.
var kinds = []string{refused, appoint, importKey, current, bundle, witness, dismiss}

// said is the body of each. Which members one has is of its kind.
type said struct {
	// Home and Host are the home's, in every one.
	Home string `json:"home"`
	Host string `json:"host"`
	// Bytes are how many the home has on the disk of the node that has it.
	Bytes int64 `json:"bytes,omitempty"`
	// Key is what the teller's files are to be sealed to, and KID the name of the
	// one that they were.
	Key *homes.Recipient `json:"key,omitempty"`
	KID string           `json:"kid,omitempty"`
	// Bundle is those files, sealed.
	Bundle []byte `json:"bundle,omitempty"`
	// Generation and Revision are of what the teller keeps: now, in the bundle, or
	// where the other node stands by.
	Generation int64  `json:"generation,omitempty"`
	Revision   string `json:"revision,omitempty"`
	// Covers is the last opening of the home, by its claim, that this was so after.
	Covers int64 `json:"covers,omitempty"`
	// AuthorityRev is how often authority was taken away in the home: with Generation,
	// how far the home has come. One that lacks it says nothing of that, which is not
	// the same as none.
	AuthorityRev *int64 `json:"authority_rev,omitempty"`
	// Seq counts what is said of the one or of the other, by which what is old is
	// known, and what the other node heard last of what the teller keeps. WitnessSeq is
	// what it heard last of how far the home has come.
	Seq        int64 `json:"seq,omitempty"`
	WitnessSeq int64 `json:"witness_seq,omitempty"`
	// Why is why the node does not stand by.
	Why string `json:"why,omitempty"`
}

func (s said) custody() store.Custody {
	return store.Custody{Generation: s.Generation, Revision: s.Revision}
}

// mark is how far the home has come, of a body that says so.
func (s said) mark() store.Mark {
	return store.Mark{Generation: s.Generation, AuthorityRev: *s.AuthorityRev}
}

// Has is whether the body has what one of the kind has, and nothing else.
func (s said) Has(kind string) bool {
	only := said{Home: s.Home, Host: s.Host}
	is := homes.IsID(s.Home) && homes.IsName(s.Host)
	kept := s.Generation > 0 && homes.IsRevision(s.Revision)
	switch kind {
	case appoint:
		only.Bytes, is = s.Bytes, is && s.Bytes >= 0
	case current:
		only.Generation, only.Revision, only.Covers, only.Seq, is = s.Generation, s.Revision, s.Covers, s.Seq, is && kept && s.Covers > 0 && s.Seq > 0
	case bundle:
		only.KID, only.Bundle, only.Generation, only.Revision, is = s.KID, s.Bundle, s.Generation, s.Revision, is && kept && s.KID != "" && len(s.Bundle) > 0
	case importKey:
		// The first is of a node that has nothing yet.
		none := s.custody() == store.Custody{}
		only.Key, only.Generation, only.Revision, only.Seq, only.WitnessSeq, is = s.Key, s.Generation, s.Revision, s.Seq, s.WitnessSeq, is && s.Key != nil && s.Key.Whole() && (kept || none) && s.Seq >= 0 && s.WitnessSeq >= 0
	case witness:
		only.Generation, only.AuthorityRev, only.Seq, is = s.Generation, s.AuthorityRev, s.Seq, is && s.Generation > 0 && s.AuthorityRev != nil && *s.AuthorityRev >= 0 && s.Seq > 0
	case refused:
		only.Why, is = s.Why, is && s.Why != ""
	case dismiss:
		// By which opening the home's own node has it, where it has that and what opens it.
		only.Generation, is = s.Generation, is && s.Generation >= 0
	default:
		return false
	}
	return is && letters.Same(s, only)
}

// says has the other of the two nodes be told, by whoever is at the standby. Who looks at what is said is at
// none, and has but answers.
func (e *Standbys) says(ctx context.Context, t *under, kind string, body said) error {
	b := e.row(t)
	body.Home, body.Host = b.Home, b.Host
	return e.box.Say(ctx, e.other(b), b.ID, kind, body)
}

// answers has the other of the two nodes be told where it asks still (letters.Box.Answer).
func (e *Standbys) answers(ctx context.Context, b store.Stand, kind string, body said, over string, asks ...string) (said bool, err error) {
	body.Home, body.Host = b.Home, b.Host
	return e.box.Answer(ctx, e.other(b), b.ID, kind, body, over, asks...)
}

// other is the other of the two nodes.
func (e *Standbys) other(b store.Stand) string {
	if b.Primary == e.self {
		return b.Node
	}
	return b.Primary
}

// clear takes away all that was said of a standby that is over, and answers whether it did. Where something is
// there that opens the home, the node that stood by, to which it was sealed, has it stay for as long as it may
// be the last (homes.Node.Spent). The home's own node leaves that to the other.
func (e *Standbys) clear(ctx context.Context, row store.Stand) (gone bool, err error) {
	gone, err = e.box.Clear(ctx, row.ID, kinds, func() (bool, error) {
		if row.Primary == e.self || row.State == store.StandbyTaken {
			return row.Primary != e.self, nil // The one that took the home over has it open.
		}
		had, err := e.had(ctx, row)
		if err != nil {
			return false, err
		}
		if over, err := e.hears(ctx, row, dismiss); err != nil {
			return false, err
		} else if over != nil && row.Restored == 0 {
			had.Said = over.Generation
		}
		return e.Homes.Spent(ctx, row.Home, had)
	})
	if errors.Is(err, homes.ErrAwake) {
		err = nil // It is looked at again.
	}
	return gone, err
}

// hears is what the other of the two nodes said of that kind, or nil where it has
// not: what is there and is not from that node, for this one, of this standby and
// of its home is as if it were not there.
func (e *Standbys) hears(ctx context.Context, b store.Stand, kind string) (*said, error) {
	body := new(said)
	from, err := e.box.Hear(ctx, b.ID, kind, body)
	if err != nil || from == "" {
		return nil, err
	}
	if from != e.other(b) || body.Home != b.Home || body.Host != b.Host {
		e.box.Doubt(b.ID, kind)
		return nil, nil
	}
	return body, nil
}
