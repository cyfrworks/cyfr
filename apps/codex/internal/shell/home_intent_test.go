// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package shell

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strconv"
	"time"

	"github.com/cyfr/codex/internal/account"
)

// The calls a device makes of the CYFR over its channel.
const (
	callConfirm = "confirmation.confirm"
	callPending = "confirmation.pending"
	// callAsked is the first call a device makes once the PIN opened its
	// key to confirm.
	callAsked = "confirmation.request"
)

// unreadable has the CYFR hold the pending record ref as one a device
// cannot read: words without the sentence every operation's words carry.
func unreadable(h *fakeHome, ref string) {
	delete(h.pending[ref]["words"].(map[string]any), "sentence")
}

// intent answers one call of a device's as the CYFR does.
func (h *fakeHome) intent(op string, args, binding map[string]any) (any, any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.ops = append(h.ops, op)
	bound := func(purpose string, extra map[string]any) map[string]any {
		m := map[string]any{"purpose": purpose}
		for k, v := range binding {
			m[k] = v
		}
		for k, v := range extra {
			m[k] = v
		}
		return h.issue(m)
	}
	switch op {
	case "session.unlock":
		if proof, ok := args["proof"].(map[string]any); ok {
			held, ok := h.verify(proof, "unlock")
			if !ok {
				return nil, map[string]any{"class": "unauthenticated"}
			}
			if h.ticket != nil {
				return h.ticket(stringOf(held, "session_id")), nil
			}
			return map[string]any{"ticket": "TICKET-" + stringOf(held, "session_id"), "session_id": held["session_id"], "expires_at": 1}, nil
		}
		h.unlockSeq++
		return map[string]any{"challenge": bound("unlock", map[string]any{"session_id": "ses_" + strconv.Itoa(h.unlockSeq)})}, nil
	case "session.lock":
		proof, _ := args["proof"].(map[string]any)
		if held, ok := h.verify(proof, "lock"); ok && held["client_id"] == binding["client_id"] {
			h.locked = append(h.locked, stringOf(held, "session_id"))
			return map[string]any{"locked": true}, nil
		}
		return nil, map[string]any{"class": "unauthenticated"}
	case "confirmation.pending":
		ref, _ := args["request"].(string)
		rec := h.pending[ref]
		if rec == nil {
			return map[string]any{"confirmations": []any{}}, nil
		}
		asker := rec["asker"]
		if asker == nil {
			asker = map[string]any{"name": "Prism"}
		}
		entry := map[string]any{"ref": ref, "operation": rec["operation"], "action": rec["operation"],
			"preview": rec["preview"], "asker": asker, "state": "pending",
			"expires_at": "2026-12-15T12:00:00Z", "methods": []any{"device"}, "words": rec["words"]}
		if one, ok := rec["one_step"]; ok {
			entry["one_step"] = one
		}
		return map[string]any{"confirmations": []any{entry}}, nil
	case "pairing.waiting":
		ref, _ := args["ref"].(string)
		rec := h.waiting[ref]
		if h.onWaiting != nil {
			h.onWaiting(ref)
		}
		if rec != nil {
			return map[string]any{"waiting": []any{rec}}, nil
		}
		return map[string]any{"waiting": []any{}}, nil
	case "pairing.settle":
		h.settled = append(h.settled, stringOf(args, "ref"))
		return map[string]any{"ref": args["ref"]}, nil
	case "confirmation.request":
		ref, _ := args["ref"].(string)
		rec := h.pending[ref]
		if rec == nil {
			return nil, map[string]any{"class": "not_found"}
		}
		raw, _ := account.JCS(rec)
		sum := sha256.Sum256(raw)
		challenge := b64([]byte(fmt.Sprintf("%032d", len(h.asked)+1)))
		request := map[string]any{"protocol": account.SignInProtocol, "purpose": "confirm",
			"audience": h.srv.URL, "challenge": challenge, "expires_at": time.Now().Add(time.Minute).UnixMilli(),
			"return": h.srv.URL + "/login", "subject": "sha256:" + hex.EncodeToString(sum[:])}
		if h.asked == nil {
			h.asked = map[string]map[string]any{}
		}
		h.asked[challenge] = map[string]any{"ref": ref, "request": request}
		return map[string]any{"request": request}, nil
	case "confirmation.confirm":
		answer, _ := args["answer"].(map[string]any)
		challenge, _ := answer["challenge"].(string)
		held := h.asked[challenge]
		delete(h.asked, challenge)
		if held == nil || held["ref"] != args["ref"] || !h.answered(held["request"].(map[string]any), answer, binding) {
			return nil, map[string]any{"class": "unauthenticated", "message": "That answer does not confirm this change"}
		}
		h.confirmed = append(h.confirmed, map[string]any{"ref": args["ref"]})
		return map[string]any{"ref": args["ref"], "state": "confirmed"}, nil
	}
	return nil, map[string]any{"class": "unknown"}
}
