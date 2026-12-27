// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"maps"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"

	"github.com/cyfr/codex/internal/account"
)

// The calls a device makes of the CYFR over its channel.
const (
	callConfirm = "system.settle"
	callPending = "system.card"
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

// sent is the bytes of w as the answer or the refusal of a call.
func (w written) sent() (any, any) {
	if w.refusal != "" {
		return nil, json.RawMessage(w.refusal)
	}
	return json.RawMessage(w.answer), nil
}

// refuses is a refusal of class in the words message, as a CYFR writes one.
func refuses(class, message string) map[string]any {
	return map[string]any{"class": class, "reason": class, "message": message, "stage": "handler"}
}

// cardNamed is the id of a card made of name, as a CYFR mints one.
func cardNamed(name string) string {
	sum := sha256.Sum256([]byte(name))
	hexed := hex.EncodeToString(sum[:16])
	return "card_" + hexed[:8] + "-" + hexed[8:12] + "-7" + hexed[13:16] + "-8" + hexed[17:20] + "-" + hexed[20:32]
}

// named are the cards made of a name (refOf), by their references.
var named sync.Map

// cardOf is the id of the card the CYFR raised for the pending record ref,
// whose reference ref is: one the tests name, or one made of a name.
func cardOf(ref string) string {
	switch ref {
	case confirmRef:
		return confirmCard
	case otherRef:
		return otherCard
	}
	card, _ := named.Load(ref)
	id, _ := card.(string)
	return id
}

// recordOf is the record of the pending record ref as the CYFR stored it
// when it raised its card (cyfr-confirmation/v1): named by ref, of this
// home, with the preview the test gave it, of that home and operation and
// of the athanor Household where the test names none.
func (h *fakeHome) recordOf(ref string) map[string]any {
	rec := h.pending[ref]
	preview := map[string]any{"athanor": "Household"}
	if given, ok := rec["preview"].(map[string]any); ok {
		maps.Copy(preview, given)
	}
	preview["home"], preview["operation"] = h.srv.URL, rec["operation"]
	host, _ := url.Parse(h.srv.URL)
	challenge := sha256.Sum256([]byte("record " + ref))
	return map[string]any{"protocol": account.ConfirmationProtocol, "id": ref, "home": h.srv.URL, "rp_id": host.Hostname(),
		"athanor": "ath_01a09fee-045b-770b-b745-a62792bb8798", "person": "usr_01a09fee-0000-7000-8000-000000000001",
		"operation": rec["operation"], "args_digest": "sha256:" + strings.Repeat("0", 64), "action": "credential_entry",
		"preview": preview, "challenge": b64(challenge[:]), "expires_at": 4102444800000}
}

// signing is the request the card of the pending record ref has a device
// sign, as the CYFR keeps it from when it raised the card: it carries the
// record, whose digest is its subject, and the title of the change.
func (h *fakeHome) signing(ref string) map[string]any {
	rec := h.pending[ref]
	record := h.recordOf(ref)
	if whole, ok := rec["record"].(map[string]any); ok {
		record = whole
	}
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

// cardFor is the card the CYFR holds for the pending record ref, as
// system.card answers it.
func (h *fakeHome) cardFor(ref string) map[string]any {
	rec := h.pending[ref]
	request := h.signing(ref)
	signing, _ := account.Fragment(normalJSON(request))
	card := map[string]any{"card": cardOf(ref), "revision": 0, "kind": "fresh_confirmation", "state": "open",
		"title": request["title"], "facts": []any{}, "verdicts": []any{"cancel", "sign"}, "signing": signing}
	if words, _ := rec["words"].(map[string]any); words != nil && words["sentence"] != nil {
		card["sentence"] = words["sentence"]
	}
	if asker, _ := rec["asker"].(map[string]any); asker["kind"] == "frame" {
		card["app"] = asker["name"]
	}
	maps.Copy(card, h.cardSays[ref])
	return card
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
	case "system.card":
		ref := stringOf(args, "reference")
		if h.pending[ref] == nil || len(args) != 1 {
			return nil, refuses("not_found", "There is no such card.")
		}
		return map[string]any{"card": h.cardFor(ref)}, nil
	case "system.settle":
		ref := ""
		for _, held := range slices.Sorted(maps.Keys(h.pending)) {
			if h.cardFor(held)["card"] == args["card"] {
				ref = held
			}
		}
		if ref == "" {
			return nil, refuses("not_found", "There is no such card.")
		}
		if revision, _ := args["revision"].(json.Number); revision.String() != fmt.Sprint(h.cardFor(ref)["revision"]) {
			return nil, refuses("conflict", "That card is another one now.")
		}
		answer, err := account.ParseFragment(stringOf(args, "signed"))
		if err != nil || args["verdict"] != "sign" || !h.answered(h.signing(ref), answer, binding) {
			return nil, refuses("unauthenticated", "That answer does not confirm this change")
		}
		h.confirmed = append(h.confirmed, map[string]any{"ref": ref})
		if w := h.settleWritten; w != nil {
			return w.sent()
		}
		if h.settleRefused != nil {
			return nil, h.settleRefused
		}
		if h.settledAs["class"] != nil {
			return nil, h.settledAs
		}
		if h.settledAs != nil {
			return h.settledAs, nil
		}
		at, _ := args["revision"].(json.Number).Int64()
		return map[string]any{"settled": map[string]any{"card": args["card"], "revision": at + 1, "verdict": "sign"}}, nil
	case "pairing.waiting":
		if w := h.waitingWritten; w != nil {
			return w.sent()
		}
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
		if w := h.admitWritten; w != nil {
			return w.sent()
		}
		if h.admitRefused != nil {
			return nil, h.admitRefused
		}
		if h.admitted["class"] != nil {
			return nil, h.admitted
		}
		if h.admitted != nil {
			return h.admitted, nil
		}
		return map[string]any{"admitted": map[string]any{"device": args["device"]}}, nil
	}
	return nil, map[string]any{"class": "not_found", "reason": "not_offered_here"}
}
