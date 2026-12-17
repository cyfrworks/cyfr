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

// AddByCode adds key, a device key, to the account the recovery code names,
// signed by the recovery key the code derives (tests/fixtures/
// app_sign_in.json, answers). Where the account lists key, or one of the
// keys known names by kid, as a device's, that kid answers and nothing is
// added. It answers the account and the kid.
//
// The code is read where it lies and the secret it spells erased as the
// recovery key is derived; that key lives only until it signed the entry,
// which needs the log's head, and is erased before the entry is sent. So a
// head that moved meanwhile is ErrMoved, to be tried again from the code.
// A lost answer sends the same bytes again once; one still unanswered is
// ErrUnanswered, and the key may be on the account. Every other error means
// nothing was added: ErrNotACode, ErrTypo, ErrCodeReplaced, or the
// directory's.
func AddByCode(ctx context.Context, d Directory, code []byte, key Key, known []string, now int64) (identifier, kid string, err error) {
	identifier, recovery, err := recoveryOf(code)
	if err != nil {
		return "", "", err
	}
	defer clear(recovery)
	state, err := d.Read(ctx, identifier)
	if err != nil {
		return "", "", err
	}
	pub := recovery.Public().(ed25519.PublicKey)
	if !slices.ContainsFunc(state.Recovery, func(listed []byte) bool { return string(listed) == string(pub) }) {
		return "", "", ErrCodeReplaced
	}
	for _, kid := range append([]string{key.Kid}, known...) {
		if listed, ok := state.Key(kid); ok && listed.Kind == "device" {
			return identifier, kid, nil
		}
	}
	entry, err := Sign(Next(state, "add_key", map[string]any{"key": key.Map()}, now, RecoverySigner(pub)), recovery)
	clear(recovery)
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

// recoveryOf reads a recovery code as DecodeRecoveryCode does, from the
// bytes it was typed in: the account and its recovery key. Every copy of the
// secret it makes is erased before it answers.
func recoveryOf(code []byte) (string, ed25519.PrivateKey, error) {
	identifier, secret, err := decodeRecoveryCode(code)
	if err != nil {
		return "", nil, err
	}
	defer clear(secret)
	return identifier, RecoveryKey(secret), nil
}
