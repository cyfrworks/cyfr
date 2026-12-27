// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package account

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"maps"
	"strings"
	"testing"
)

// confirmationVectors are the vectors pinning a confirmation's record.
type confirmationVectors struct {
	Digest     string         `json:"digest"`
	Record     map[string]any `json:"record"`
	Variations []struct {
		Name, Digest string
		Record       map[string]any
	} `json:"variations"`
	Refusals []struct {
		Name, Error string
		Record      map[string]any
	} `json:"refusals"`
}

func readConfirmationVectors(t *testing.T) confirmationVectors {
	t.Helper()
	var v confirmationVectors
	fixture(t, "confirmation.json", &v)
	if v.Record == nil || len(v.Variations) == 0 || len(v.Refusals) == 0 {
		t.Fatal("the vectors name no record, no variation or no refusal")
	}
	return v
}

// digestOf is the digest of v's JCS bytes, as a request's subject names it.
func digestOf(t *testing.T, v any) string {
	t.Helper()
	raw, err := JCS(normal(v.(map[string]any)))
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(raw)
	return "sha256:" + hex.EncodeToString(sum[:])
}

// confirming is the vectors' confirm request carrying record, with its
// subject the record's own digest, and a title.
func confirming(t *testing.T, record map[string]any) map[string]any {
	t.Helper()
	request := maps.Clone(readFragmentVectors(t).Requests["confirm"].Request)
	request["subject"], request["record"], request["title"] = digestOf(t, record), record, "Add the credential"
	return request
}

// The record and each variation of it read and digest as the vectors say,
// and each refusal is refused with its reason, alone and carried by a
// confirm request whose subject is that very record's digest.
func TestConfirmation_RecordsDigestsAndRefusals(t *testing.T) {
	v := readConfirmationVectors(t)
	reads := func(name string, record map[string]any, digest string) {
		read, err := ReadConfirmation(record)
		if err != nil {
			t.Errorf("%s: %v", name, err)
			return
		}
		if got := digestOf(t, read); got != digest {
			t.Errorf("%s: digest %s, want %s", name, got, digest)
		}
		if _, err := ReadRequest(confirming(t, record)); err != nil {
			t.Errorf("%s, carried: %v", name, err)
		}
	}
	reads("the record", v.Record, v.Digest)
	for _, c := range v.Variations {
		// A V2 home's reader takes no name of one label for the relying
		// party of what is below it (crates/prima/src/confirm.rs), and
		// neither does this one, which reads what such a home sends.
		if c.Record["rp_id"] == "example" {
			var refusal *Refusal
			if _, err := ReadConfirmation(c.Record); !errors.As(err, &refusal) || refusal.Reason != "invalid_rp_id" {
				t.Errorf("%s: %v, want invalid_rp_id", c.Name, err)
			}
			continue
		}
		reads(c.Name, c.Record, c.Digest)
	}
	for _, c := range v.Refusals {
		var refusal *Refusal
		if _, err := ReadConfirmation(c.Record); !errors.As(err, &refusal) || refusal.Reason != c.Error {
			t.Errorf("%s: %v, want %s", c.Name, err, c.Error)
		}
		if _, err := ReadRequest(confirming(t, c.Record)); !errors.As(err, &refusal) || refusal.Reason != "invalid_field" || refusal.Field != "record" {
			t.Errorf("%s, carried under its own digest: %v, want invalid_field (record)", c.Name, err)
		}
	}
}

// What the vectors' refusals do not reach is refused too: a record that is
// no object or lacks a field, an id that is no reference, ids of another
// kind, a preview whose texts cannot be shown or are past their bounds,
// details that are no texts, and labels that are not one for each detail.
func TestConfirmation_ARecordNoPersonMayBeShownIsRefused(t *testing.T) {
	base := readConfirmationVectors(t).Record
	preview := func(change func(map[string]any)) func(map[string]any) {
		return func(m map[string]any) {
			p := maps.Clone(m["preview"].(map[string]any))
			change(p)
			m["preview"] = p
		}
	}
	set := func(name string, value any) func(map[string]any) {
		return func(m map[string]any) { m[name] = value }
	}
	for _, c := range []struct {
		name          string
		change        func(map[string]any)
		reason, field string
	}{
		{"no id", func(m map[string]any) { delete(m, "id") }, "missing_field", "id"},
		{"an id that is a card's", set("id", "card_01a09fee-045b-770b-b745-a62792bb8798"), "invalid_field", "id"},
		{"an id of 31 bytes", set("id", "cnr_"+strings.Repeat("A", 42)), "invalid_field", "id"},
		{"a home with a path", set("home", "https://alice.example/x"), "invalid_field", "home"},
		{"an athanor that is no athanor's id", set("athanor", "Household"), "invalid_field", "athanor"},
		{"an athanor of another version", set("athanor", "ath_01a09fee-045b-470b-b745-a62792bb8798"), "invalid_field", "athanor"},
		{"arguments' digest that is none", set("args_digest", "sha256:00"), "invalid_field", "args_digest"},
		{"an action that is no word", set("action", "Credential Entry"), "invalid_field", "action"},
		{"an expiry that is no time", set("expires_at", "soon"), "invalid_field", "expires_at"},
		{"a preview that is no object", set("preview", "vault.create github"), "invalid_field", "preview"},
		{"a preview with an unknown field", preview(set("note", "x")), "unknown_field", "note"},
		{"an athanor's name that reorders what follows", preview(set("athanor", "House\u202ehold")), "invalid_field", "athanor"},
		{"a resource of two lines", preview(set("resource", "github\nmallory")), "invalid_field", "resource"},
		{"a resource past its bound", preview(set("resource", strings.Repeat("a", maxPreviewTextBytes+1))), "invalid_field", "resource"},
		{"a detail that is a number", preview(set("details", map[string]any{"count": 3})), "invalid_field", "details"},
		{"a detail under no word", preview(set("details", map[string]any{"Count": "3"})), "invalid_field", "details"},
		{"a detail that cannot be shown", preview(set("details", map[string]any{"scope": "read\u2066"})), "not_shown", "scope"},
		{"an empty detail", preview(set("details", map[string]any{"scope": ""})), "not_shown", "scope"},
		{"a detail of too many items", preview(set("details", map[string]any{"scopes": make65()})), "too_long", "scopes"},
		{"a detail named as a secret is, in words run together", preview(set("details", map[string]any{"my_access_token_id": "x"})), "secret_in_preview", ""},
		{"labels for another detail", preview(func(p map[string]any) {
			p["details"], p["labels"] = map[string]any{"scope": "read"}, []any{[]any{"other", "Scope"}}
		}), "invalid_field", "labels"},
		{"a label that cannot be shown", preview(func(p map[string]any) {
			p["details"], p["labels"] = map[string]any{"scope": "read"}, []any{[]any{"scope", "Sc\u200fope"}}
		}), "invalid_field", "labels"},
		{"a preview past its bound", preview(func(p map[string]any) {
			details := map[string]any{}
			for _, name := range strings.Split("a b c d e f g h i j k l m n o p q r s t u v", " ") {
				details[name] = strings.Repeat("x", 1000)
			}
			p["details"] = details
		}), "too_long", ""},
	} {
		record := maps.Clone(base)
		c.change(record)
		var refusal *Refusal
		if _, err := ReadConfirmation(record); !errors.As(err, &refusal) || refusal.Reason != c.reason || refusal.Field != c.field {
			t.Errorf("%s: %v, want %s (%s)", c.name, err, c.reason, c.field)
		}
	}
	if _, err := ReadConfirmation("a record"); err == nil {
		t.Error("text read as a record")
	}
}

func make65() []any {
	items := make([]any, maxPreviewItems+1)
	for i := range items {
		items[i] = "x"
	}
	return items
}

// A title that reorders what is read after it, as a text of Unicode's
// bidirectional controls does, is no title, and neither is one that holds a
// control character.
func TestConfirmRequest_ATitleThatCannotBeShownIsRefused(t *testing.T) {
	record := readConfirmationVectors(t).Record
	for name, title := range map[string]string{
		"a right-to-left override": "Add \u202egnp.exe",
		"an isolate":               "Add \u2066the credential",
		"a left-to-right mark":     "Add\u200e",
		"an Arabic letter mark":    "Add\u061c",
		"a delete":                 "Add\u007f",
		"a C1 control":             "Add\u0085",
	} {
		request := confirming(t, record)
		request["title"] = title
		var refusal *Refusal
		if _, err := ReadRequest(request); !errors.As(err, &refusal) || refusal.Reason != "invalid_field" || refusal.Field != "title" {
			t.Errorf("%s: %v, want invalid_field (title)", name, err)
		}
	}
}

// A preview's details that hold none are no member of the record as it is
// written back, so a record that spells them out digests as the one
// without, and a request that carries it is digested with its record so
// written, as a CYFR digests the request it holds.
func TestConfirmation_EmptyDetailsAreWrittenBackAsNone(t *testing.T) {
	v := readConfirmationVectors(t)
	spelled := maps.Clone(v.Record)
	preview := maps.Clone(spelled["preview"].(map[string]any))
	preview["details"] = map[string]any{}
	spelled["preview"] = preview
	read, err := ReadConfirmation(spelled)
	if err != nil {
		t.Fatal(err)
	}
	if _, kept := read["preview"].(map[string]any)["details"]; kept || digestOf(t, read) != v.Digest {
		t.Fatalf("the record reads back as %v, digest %s, want %s", read["preview"], digestOf(t, read), v.Digest)
	}
	plain, carrying := confirming(t, v.Record), confirming(t, spelled)
	carrying["subject"] = v.Digest
	want, err := ReadRequest(plain)
	if err != nil {
		t.Fatal(err)
	}
	got, err := ReadRequest(carrying)
	if err != nil {
		t.Fatalf("a request carrying the record with its empty details: %v", err)
	}
	a, _ := want.Digest()
	b, _ := got.Digest()
	if string(a) != string(b) {
		t.Error("the request is digested with the details its record spelled out")
	}
	// Labels for no detail are refused, as ever.
	preview["labels"] = []any{}
	if _, err := ReadConfirmation(spelled); err == nil {
		t.Error("labels of none read")
	}
}
