// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

import (
	"crypto/sha256"
	"encoding/hex"
	"maps"
	"slices"
	"strconv"

	"github.com/cyfr/codex/internal/account"
)

// The calls a device makes of the CYFR over its channel.
const (
	callConfirm = "system.settle"
	callPending = "system.cards"
	// callAsked is the first call a device makes once the PIN opened its
	// key to confirm.
	callAsked = "system.settle"
)

// unreadable has the CYFR hold the pending record ref as one a device
// cannot read: a card whose request to sign is no request.
func unreadable(h *fakeHome, ref string) {
	if h.cardSays == nil {
		h.cardSays = map[string]map[string]any{}
	}
	h.cardSays[ref] = map[string]any{"signing": "e30"}
}

// signing is the request the card of the pending record ref has a device
// sign, as the CYFR keeps it from when it raised the card: it carries the
// record, whose digest is its subject, and the title of the change.
func (h *fakeHome) signing(ref string) map[string]any {
	rec := h.pending[ref]
	record := map[string]any{"operation": rec["operation"], "preview": rec["preview"]}
	raw, _ := account.JCS(normalJSON(record))
	sum := sha256.Sum256(raw)
	challenge := sha256.Sum256([]byte(ref))
	title, _ := rec["operation"].(string)
	if words, _ := rec["words"].(map[string]any); words != nil && words["title"] != nil {
		title, _ = words["title"].(string)
	}
	return map[string]any{"protocol": account.SignInProtocol, "purpose": "confirm", "audience": h.srv.URL,
		"challenge": b64(challenge[:]), "expires_at": 4102444800000, "return": h.srv.URL + "/login",
		"subject": "sha256:" + hex.EncodeToString(sum[:]), "record": record, "title": title}
}

// normalJSON is v as it reads once sent.
func normalJSON(v any) any {
	raw, _ := account.JCS(v)
	read, _ := account.Decode(raw)
	return read
}

// intent answers one call of a device's as the CYFR does
// (contracts/catalog).
func (h *fakeHome) intent(op string, args, binding map[string]any) (any, any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.ops = append(h.ops, op)
	bound := func(purpose string, extra map[string]any) map[string]any {
		m := map[string]any{"purpose": purpose}
		maps.Copy(m, binding)
		maps.Copy(m, extra)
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
				return map[string]any{"ticketed": h.ticket(stringOf(held, "session_id"))}, nil
			}
			return map[string]any{"ticketed": map[string]any{"ticket": "TICKET-" + stringOf(held, "session_id"), "session_id": held["session_id"], "expires_at": 1}}, nil
		}
		h.unlockSeq++
		return map[string]any{"challenge": bound("unlock", map[string]any{"session_id": "ses_" + strconv.Itoa(h.unlockSeq)})}, nil
	case "session.lock":
		proof, _ := args["proof"].(map[string]any)
		if held, ok := h.verify(proof, "lock"); ok && held["client_id"] == binding["client_id"] {
			h.locked = append(h.locked, stringOf(held, "session_id"))
			return map[string]any{"locked": map[string]any{}}, nil
		}
		return nil, map[string]any{"class": "unauthenticated"}
	case "system.cards":
		cards := []any{}
		for _, ref := range slices.Sorted(maps.Keys(h.pending)) {
			rec := h.pending[ref]
			request := h.signing(ref)
			signing, _ := account.Fragment(normalJSON(request))
			card := map[string]any{"card": ref, "revision": 0, "kind": "fresh_confirmation", "state": "open",
				"title": request["title"], "facts": []any{}, "verdicts": []any{"cancel", "sign"}, "signing": signing}
			if words, _ := rec["words"].(map[string]any); words != nil && words["sentence"] != nil {
				card["sentence"] = words["sentence"]
			}
			if asker, _ := rec["asker"].(map[string]any); asker["kind"] == "frame" {
				card["app"] = asker["name"]
			}
			maps.Copy(card, h.cardSays[ref])
			cards = append(cards, card)
		}
		return map[string]any{"cards": cards}, nil
	case "system.settle":
		ref := stringOf(args, "card")
		if h.pending[ref] == nil {
			return nil, map[string]any{"class": "not_found"}
		}
		answer, err := account.ParseFragment(stringOf(args, "signed"))
		if err != nil || args["verdict"] != "sign" || !h.answered(h.signing(ref), answer, binding) {
			return nil, map[string]any{"class": "unauthenticated", "message": "That answer does not confirm this change"}
		}
		h.confirmed = append(h.confirmed, map[string]any{"ref": ref})
		return map[string]any{"settled": map[string]any{"card": ref, "revision": args["revision"], "verdict": "sign"}}, nil
	case "pairing.waiting":
		devices := []any{}
		for _, ref := range slices.Sorted(maps.Keys(h.waiting)) {
			devices = append(devices, h.waiting[ref])
		}
		if h.onWaiting != nil {
			h.onWaiting("")
		}
		return map[string]any{"waiting": map[string]any{"devices": devices}}, nil
	case "pairing.settle":
		h.settled = append(h.settled, stringOf(args, "device")+" "+stringOf(args, "verdict"))
		return map[string]any{"admitted": map[string]any{"device": args["device"]}}, nil
	}
	return nil, map[string]any{"class": "not_found", "reason": "not_offered_here"}
}
