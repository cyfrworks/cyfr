// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package account

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"slices"
)

// ErrCodeReplaced is a recovery code whose key the account lists no more.
var ErrCodeReplaced = errors.New("code_replaced")

// ErrMoved is an account whose log moved on between its read and the entry
// signed after that read: nothing was added.
var ErrMoved = errors.New("moved")

// ErrUnanswered is an add_key sent whose answer did not arrive, and that
// nothing after it showed the log to hold or not to hold: the directory
// may hold it. It is also ErrUnreachable.
var ErrUnanswered = errors.New("the account's answer did not arrive")

// Recovery is the account a recovery code names and the recovery key the code
// derives, held from the code's reading until that key has signed.
type Recovery struct {
	Identifier string
	key        ed25519.PrivateKey
}

// ReadRecovery reads the recovery code typed in code, which it erases as it
// reads it, whatever it finds there: the account the code names and the key
// it derives, the secret it spells erased once that key is. ErrNotACode or
// ErrTypo where it is none. What Go copies of the secret itself, on the
// stack as the key is derived, is not this function's to erase.
func ReadRecovery(code []byte) (*Recovery, error) {
	defer clear(code)
	identifier, secret, err := decodeRecoveryCode(code)
	if err != nil {
		return nil, err
	}
	defer clear(secret)
	return &Recovery{Identifier: identifier, key: RecoveryKey(secret)}, nil
}

// Erase erases r's key: r signs nothing from then on.
func (r *Recovery) Erase() {
	if r != nil {
		clear(r.key)
	}
}

// AddByRecovery adds key, a device key, to r's account, signed by r's key
// (contracts/vectors/app_sign_in.json, answers). Where the account lists key,
// or one of the keys known names by kid, as a device's, that kid answers and
// nothing is added. It answers the account and the kid.
//
// r's key lives only until it signed the entry, which needs the log's head,
// and is erased before the entry is sent, and on every way out. So a head
// that moved meanwhile is ErrMoved, to be tried again from the code. A lost
// answer sends the same bytes again once; one still unanswered is
// ErrUnanswered. From the entry's sending on, key may be on the account
// whatever is answered. Every error before it means nothing was added:
// ErrCodeReplaced, or the directory's.
func AddByRecovery(ctx context.Context, d Directory, r *Recovery, key Key, known []string, now int64) (identifier, kid string, err error) {
	defer r.Erase()
	identifier = r.Identifier
	state, err := d.Read(ctx, identifier)
	if err != nil {
		return "", "", err
	}
	pub := r.key.Public().(ed25519.PublicKey)
	if !slices.ContainsFunc(state.Recovery, func(listed []byte) bool { return string(listed) == string(pub) }) {
		return "", "", ErrCodeReplaced
	}
	for _, kid := range append([]string{key.Kid}, known...) {
		if listed, ok := state.Key(kid); ok && listed.Kind == "device" {
			return identifier, kid, nil
		}
	}
	entry, err := Sign(Next(state, "add_key", map[string]any{"key": key.Map()}, now, RecoverySigner(pub)), r.key)
	r.Erase()
	if err != nil {
		return "", "", err
	}
	_, err = d.Append(ctx, identifier, entry)
	if errors.Is(err, ErrUnreachable) {
		if _, err = d.Append(ctx, identifier, entry); errors.Is(err, ErrUnreachable) {
			return "", "", fmt.Errorf("%w: %w", ErrUnanswered, err)
		}
	}
	var ref *DirectoryRefusal
	switch {
	case err == nil, errors.As(err, &ref) && ref.Code == "duplicate_key":
		return identifier, key.Kid, nil
	case errors.As(err, &ref) && ref.Code == "stale_head":
		return "", "", ErrMoved
	}
	return "", "", err
}
