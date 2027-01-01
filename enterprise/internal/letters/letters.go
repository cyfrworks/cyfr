// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package letters is how one node of a hosting group tells another something:
// by the object storage they share, each letter signed whole by the node it is
// from, and read by the key that this node's operator trusts that one by. Whoever
// has the storage's key can take a letter away or put an old one back, and can
// write none.
package letters

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"regexp"
	"slices"
	"strings"
	"sync"
	"unicode"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Body is what a letter says, which has what one of the kind has, and nothing
// else.
type Body interface{ Has(kind string) bool }

// Box is the letters about one sort of thing, as one node writes and reads them.
type Box struct {
	Key *identity.Key
	// Trusted is the key that a node is known by, or store.ErrUntrusted.
	Trusted func(node string) (ed25519.PublicKey, error)
	// Kept is where they are, and Of what they are about, which each is signed with:
	// one of another box is none of this one.
	Kept replica.Letters
	Of   string
	// Sealed is the kind that has what opens a home, for the one node that has the key to it. It may be the
	// last there is of that, and goes by Clear alone.
	Sealed string
	Log    *slog.Logger

	mu sync.Mutex
	// doubted are the kinds of what is there about each and is not heeded, so that
	// it is said once.
	doubted map[string][]string
	// elsewhere are what letters to other nodes are about.
	elsewhere map[string]bool
}

// isID is the id of what letters are about: 32 digits, each from 0 to 9 or from a
// to f. It is part of a key of the storage, and is handed to a teller.
var isID = regexp.MustCompile(`^[0-9a-f]{32}$`)

// IsID is whether the text is written as such an id is.
func IsID(text string) bool { return isID.MatchString(text) }

// Say has the node to be told so, in the place of what it was told of the kind
// before.
func (b *Box) Say(ctx context.Context, to, about, kind string, body Body) error {
	if !body.Has(kind) {
		return fmt.Errorf("a message %q lacks something, and is not sent", kind)
	}
	text, err := json.Marshal(body)
	if err != nil {
		return err
	}
	text, err = b.Key.Sign(identity.Message{From: b.Key.ID(), To: to, Of: b.Of, Kind: kind, About: about, Body: text})
	if err != nil {
		return err
	}
	return b.Kept.Post(ctx, about, kind, text)
}

// Hear has in body what is said of the kind to this node, and is the node that
// said so, or nothing where nobody did that this node trusts: what is there and is
// not what it says is as if it were not there.
func (b *Box) Hear(ctx context.Context, about, kind string, body Body) (from string, err error) {
	text, err := b.Kept.Read(ctx, about, kind)
	if err != nil || text == nil {
		return "", err
	}
	// Whose key is not to be had now is nobody's word that the node is not known.
	var unread error
	message, err := identity.Verify(text, b.Key.ID(), func(from string) (ed25519.PublicKey, bool) {
		public, err := b.Trusted(from)
		if err != nil && !errors.Is(err, store.ErrUntrusted) {
			unread = err
		}
		return public, err == nil
	})
	if unread != nil {
		return "", unread
	}
	if err != nil || message.Of != b.Of || message.About != about || message.Kind != kind {
		if identity.Addressed(text) == b.Key.ID() {
			b.Doubt(about, kind)
		} else if identity.IsID(identity.Addressed(text)) {
			b.passes(about)
		}
		return "", nil
	}
	read := json.NewDecoder(bytes.NewReader(message.Body))
	read.DisallowUnknownFields()
	if read.Decode(body) != nil || read.More() || !body.Has(kind) {
		b.Doubt(about, kind)
		return "", nil
	}
	return message.From, nil
}

// Said has in body what this node itself said of the kind, and is the node that it said so to,
// or nothing where nothing of its own is there.
func (b *Box) Said(ctx context.Context, about, kind string, body Body) (to string, err error) {
	text, err := b.Kept.Read(ctx, about, kind)
	if err != nil || text == nil {
		return "", err
	}
	to = identity.Addressed(text)
	message, err := identity.Verify(text, to, func(from string) (ed25519.PublicKey, bool) { return b.Key.Public(), from == b.Key.ID() })
	if err != nil || message.Of != b.Of || message.About != about || message.Kind != kind {
		return "", nil
	}
	read := json.NewDecoder(bytes.NewReader(message.Body))
	read.DisallowUnknownFields()
	if read.Decode(body) != nil || read.More() || !body.Has(kind) {
		return "", nil
	}
	return to, nil
}

// Doubt writes down, once, that something is there which is not heeded.
func (b *Box) Doubt(about, kind string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.doubted == nil {
		b.doubted = map[string][]string{}
	}
	if !slices.Contains(b.doubted[about], kind) {
		b.doubted[about] = append(b.doubted[about], kind)
		b.Log.Warn("a message to this node is not from a node it trusts, or not of what it says, and is not heeded", b.Of, about, "kind", kind)
	}
}

// passes has it be known that what is said about it is to another node.
func (b *Box) passes(about string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.elsewhere == nil {
		b.elsewhere = map[string]bool{}
	}
	b.elsewhere[about] = true
}

// Elsewhere is whether what is said about it was found to be to another node: whoever
// looks at all that is there need not read that again.
func (b *Box) Elsewhere(about string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.elsewhere[about]
}

// List is all that is there, to whichever node: the kinds, by what they are about.
func (b *Box) List(ctx context.Context) (map[string][]string, error) {
	there, err := b.Kept.List(ctx)
	if err != nil {
		return nil, err
	}
	maps.DeleteFunc(there, func(about string, _ []string) bool { return !IsID(about) })
	b.mu.Lock()
	defer b.mu.Unlock()
	maps.DeleteFunc(b.doubted, func(about string, _ []string) bool { return there[about] == nil })
	maps.DeleteFunc(b.elsewhere, func(about string, _ bool) bool { return there[about] == nil })
	return there, nil
}

// Asks is whether what was listed about it is there still: one of the kinds is, and over is not, which says
// that all of it is over, or is nothing where none does. A list is of no one moment, and all that it has may
// have been taken away since. But over is taken away last: where it is not there, and another is that is
// looked at after, it was not said.
func (b *Box) Asks(ctx context.Context, about, over string, kinds ...string) (bool, error) {
	if over != "" {
		if text, err := b.Kept.Read(ctx, about, over); err != nil || text != nil {
			return false, err
		}
	}
	for _, kind := range kinds {
		if text, err := b.Kept.Read(ctx, about, kind); err != nil || text != nil {
			return err == nil, err
		}
	}
	return false, nil
}

// Answer is Say of what answers another node, and of what was listed: it is said only where that is asked
// still (Asks), and else nothing is, which is no error. Else it would stay, for nobody.
func (b *Box) Answer(ctx context.Context, to, about, kind string, body Body, over string, asks ...string) (said bool, err error) {
	if is, err := b.Asks(ctx, about, over, asks...); err != nil || !is {
		return false, err
	}
	return true, b.Say(ctx, to, about, kind, body)
}

// Delete takes what is there about it away, of those kinds in their order.
func (b *Box) Delete(ctx context.Context, about string, kinds ...string) error {
	if slices.Contains(kinds, b.Sealed) {
		return fmt.Errorf("a message %q is not deleted so", b.Sealed)
	}
	return b.Kept.Delete(ctx, about, kinds...)
}

// Clear takes away all that is there about it, of those kinds in their order, and answers whether it did.
// Where something sealed is there, by a look just then, all stays unless spent says that nobody needs it.
func (b *Box) Clear(ctx context.Context, about string, kinds []string, spent func() (bool, error)) (gone bool, err error) {
	sealed, err := b.Kept.Read(ctx, about, b.Sealed)
	if err != nil {
		return false, err
	}
	if sealed != nil {
		if is, err := spent(); err != nil || !is {
			return false, err
		}
	}
	err = b.Kept.Delete(ctx, about, kinds...)
	return err == nil, err
}

// Same is whether the two bodies say the same: of one that has what its kind has
// and one with nothing else, that it has nothing else.
func Same(one, other Body) bool {
	first, wrong := json.Marshal(one)
	second, broken := json.Marshal(other)
	return wrong == nil && broken == nil && bytes.Equal(first, second)
}

// mostWhy is how much is said of why something is not done.
const mostWhy = 512

// Printed is a text as it may be shown to an operator, whoever wrote it.
func Printed(text string) string {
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
