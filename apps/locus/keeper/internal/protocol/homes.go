// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package protocol

import (
	"encoding/hex"
	"errors"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
)

// HomesReply is the reply to req, an identity, a vouch, a certify or a home_key of the role
// of that name, of a keeper whose Locus is id and whose homes have their files in
// f, and why a file did not read, for the keeper's log.
func HomesReply(f locushomes.Folder, id locushomes.Identity, role string, req *Request) (any, error) {
	if req.Type == TypeIdentity {
		seed := id.Seed()
		return NewIdentified(req.ID, id.Name, hex.EncodeToString(seed[:])), nil
	}
	if req.Type == TypeVouch {
		statement, err := recipient.SessionStatement(req.PublicKey, id.Name, req.Boot)
		if err != nil {
			return NewError(req.ID, "", CodeBadRequest), nil
		}
		return NewVouched(req.ID, id.Name, id.Sign(statement)), nil
	}
	if req.Type == TypeCertify {
		key, _ := macenvelope.DecodeURL(req.PublicKey)
		certificate, err := id.Certify(role, key, time.Now())
		if err != nil {
			return NewError(req.ID, "", CodeUnavailable), err
		}
		return NewCertified(req.ID, certificate), nil
	}
	secret, err := f.Home(req.HomeID)
	switch {
	case errors.Is(err, locushomes.ErrUnknownHome):
		return NewError(req.ID, "", CodeUnknownHome), nil
	case errors.Is(err, locushomes.ErrUnread):
		return NewError(req.ID, "", CodeUnreadHome), err
	case err != nil:
		return NewError(req.ID, "", CodeUnavailable), err
	}
	key := locushomes.RoleKey(secret, role, req.Service)
	return NewHomeKeyed(req.ID, string(key.AppendHex(nil))), nil
}
