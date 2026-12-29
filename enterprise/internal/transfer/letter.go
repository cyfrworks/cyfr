// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"unicode"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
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
	// From the one it comes to: that it does not take the home, the key that what
	// the teller keeps is sealed to, that the home is claimed, and that it is open.
	refused   = "refused"
	importKey = "import_key"
	claimed   = "claimed"
	routed    = "routed"
)

// kinds are all of them, in the order in which they are taken away: the one that
// begins a transfer goes before all that comes of it, but for a refusal, which
// nobody looks for once that is gone, and the one that ends it goes last: what asks
// for a place is never there without it, once it was.
var kinds = []string{refused, prepare, importKey, bundle, handedOff, claimed, routed, abandon}

// said is the body of each. Which members one has is of its kind.
type said struct {
	// Home and Host are the home's, in every one.
	Home string `json:"home"`
	Host string `json:"host"`
	// Bytes are how many the home has on the disk it leaves.
	Bytes int64 `json:"bytes,omitempty"`
	// Key is what the teller's files are to be sealed to, and KID the name of the
	// one that they were.
	Key *homes.Recipient `json:"key,omitempty"`
	KID string           `json:"kid,omitempty"`
	// Bundle is those files, sealed.
	Bundle []byte `json:"bundle,omitempty"`
	// Generation is the last of the home on the node it leaves, or the first on
	// the one it comes to.
	Generation int64 `json:"generation,omitempty"`
	// Why is why the home is not taken.
	Why string `json:"why,omitempty"`
}

// has is whether the body has what one of the kind has, and nothing else.
func (s said) has(kind string) bool {
	only := said{Home: s.Home, Host: s.Host}
	is := homes.IsID(s.Home) && homes.IsName(s.Host)
	switch kind {
	case prepare:
		only.Bytes, is = s.Bytes, is && s.Bytes >= 0
	case importKey:
		only.Key, is = s.Key, is && s.Key != nil && s.Key.Whole()
	case bundle:
		only.KID, only.Bundle, only.Generation, is = s.KID, s.Bundle, s.Generation, is && s.KID != "" && len(s.Bundle) > 0 && s.Generation > 0
	case handedOff:
		only.KID, only.Generation, is = s.KID, s.Generation, is && s.KID != "" && s.Generation > 0
	case claimed, routed:
		only.Generation, is = s.Generation, is && s.Generation > 0
	case refused:
		only.Why, is = s.Why, is && s.Why != ""
	case abandon:
	default:
		return false
	}
	one, _ := json.Marshal(s)
	other, _ := json.Marshal(only)
	return is && bytes.Equal(one, other)
}

// isTransfer is a transfer's id: 32 digits, each from 0 to 9 or from a to f. It
// is part of a key of the storage, and is handed to a teller.
var isTransfer = regexp.MustCompile(`^[0-9a-f]{32}$`)

// IsID is whether the text is written as a transfer's id is.
func IsID(text string) bool { return isTransfer.MatchString(text) }

// says has the other node of the transfer be told, by the group's storage.
func (e *Transfers) says(ctx context.Context, t store.Transfer, kind string, body said) error {
	body.Home, body.Host = t.Home, t.Host
	if !body.has(kind) {
		return fmt.Errorf("a message %q lacks something, and is not sent", kind)
	}
	text, err := json.Marshal(body)
	if err != nil {
		return err
	}
	text, err = e.Key.Sign(identity.Message{From: e.self, To: e.other(t), Kind: kind, About: t.ID, Body: text})
	if err != nil {
		return err
	}
	return e.Group.Letters().Post(ctx, t.ID, kind, text)
}

// other is the other node of the transfer.
func (e *Transfers) other(t store.Transfer) string {
	if t.From == e.self {
		return t.To
	}
	return t.From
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
		e.doubts(t.ID, kind)
		return nil, nil
	}
	return body, nil
}

// reads is what is said of the kind about the transfer, and the node that said
// so to this one, or nil where nobody did that this node trusts.
func (e *Transfers) reads(ctx context.Context, id, kind string) (from string, body *said, err error) {
	text, err := e.Group.Letters().Read(ctx, id, kind)
	if err != nil || text == nil {
		return "", nil, err
	}
	// Whose key is not to be had now is nobody's word that the node is not known.
	var unread error
	message, err := identity.Verify(text, e.self, func(from string) (ed25519.PublicKey, bool) {
		public, err := e.Rows.Trusted(from)
		if err != nil && !errors.Is(err, store.ErrUntrusted) {
			unread = err
		}
		return public, err == nil
	})
	if unread != nil {
		return "", nil, unread
	}
	if err != nil || message.About != id || message.Kind != kind {
		if identity.Addressed(text) == e.self {
			e.doubts(id, kind)
		}
		return "", nil, nil
	}
	body = new(said)
	read := json.NewDecoder(bytes.NewReader(message.Body))
	read.DisallowUnknownFields()
	if read.Decode(body) != nil || read.More() || !body.has(kind) {
		e.doubts(id, kind)
		return "", nil, nil
	}
	return message.From, body, nil
}

// doubts writes down, once, that something is there which is not heeded.
func (e *Transfers) doubts(id, kind string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if !slices.Contains(e.doubted[id], kind) {
		e.doubted[id] = append(e.doubted[id], kind)
		e.Log.Warn("a message to this node is not from a node it trusts, or not of what it says, and is not heeded", "transfer", id, "kind", kind)
	}
}

// mostWhy is how much is said of why a home is not taken.
const mostWhy = 512

// printed is a text as it may be shown to an operator, whoever wrote it.
func printed(text string) string {
	text = strings.Map(func(r rune) rune {
		if unicode.IsPrint(r) {
			return r
		}
		return ' '
	}, strings.ToValidUTF8(text, ""))
	if len(text) > mostWhy {
		text = strings.ToValidUTF8(text[:mostWhy], "")
	}
	return text
}
