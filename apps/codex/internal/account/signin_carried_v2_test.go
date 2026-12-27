// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package account

import (
	"errors"
	"maps"
	"strings"
	"testing"
)

// carrying is the vectors' confirm request carrying the record its subject
// digests (tests/fixtures/confirmation.json's) and a title.
func carrying(t *testing.T) map[string]any {
	t.Helper()
	var signIn struct {
		Requests map[string]struct {
			Request map[string]any `json:"request"`
		} `json:"requests"`
	}
	fixture(t, "sign_in.json", &signIn)
	var confirmation struct {
		Record map[string]any `json:"record"`
	}
	fixture(t, "confirmation.json", &confirmation)
	request := maps.Clone(signIn.Requests["confirm"].Request)
	request["record"], request["title"] = confirmation.Record, "Add the credential"
	return request
}

// A confirm request carries the record its subject digests and the title
// of the change, and its digest covers both; a record that is another
// one, a record with no title and a title that is no title are refused.
func TestConfirmRequest_CarriesItsRecordAndTitle(t *testing.T) {
	whole := carrying(t)
	r, err := ReadRequest(whole)
	if err != nil {
		t.Fatalf("a confirm request carrying its record: %v", err)
	}
	bare := maps.Clone(whole)
	delete(bare, "record")
	delete(bare, "title")
	plain, err := ReadRequest(bare)
	if err != nil {
		t.Fatalf("a confirm request carrying none: %v", err)
	}
	with, _ := r.Digest()
	without, _ := plain.Digest()
	if string(with) == string(without) {
		t.Error("the digest does not cover the record and the title")
	}
	for _, c := range []struct {
		name          string
		change        func(map[string]any)
		reason, field string
	}{
		{"another record", func(m map[string]any) {
			record := maps.Clone(m["record"].(map[string]any))
			record["operation"] = "vault.delete"
			m["record"] = record
		}, "invalid_field", "record"},
		{"a record that is no object", func(m map[string]any) { m["record"] = "sha256:00" }, "invalid_field", "record"},
		{"a record with no title", func(m map[string]any) { delete(m, "title") }, "missing_field", "title"},
		{"an empty title", func(m map[string]any) { m["title"] = "" }, "invalid_field", "title"},
		{"a title of two lines", func(m map[string]any) { m["title"] = "Add\nit" }, "invalid_field", "title"},
		{"a title past its bound", func(m map[string]any) { m["title"] = strings.Repeat("a", maxTitleBytes+1) }, "invalid_field", "title"},
		{"a sign-in carrying a title", func(m map[string]any) {
			delete(m, "record")
			delete(m, "subject")
			m["purpose"] = "sign_in"
		}, "unknown_field", "title"},
	} {
		request := maps.Clone(whole)
		c.change(request)
		var refusal *Refusal
		if _, err := ReadRequest(request); !errors.As(err, &refusal) || refusal.Reason != c.reason || refusal.Field != c.field {
			t.Errorf("%s: %v, want %s (%s)", c.name, err, c.reason, c.field)
		}
	}
}

// Each request's fragment is reproduced and read back to the request, and
// each text that is no fragment is refused with its reason.
func TestFragment_RequestsAndRefusals(t *testing.T) {
	var v struct {
		Requests map[string]struct {
			Request map[string]any `json:"request"`
		} `json:"requests"`
		Fragments struct {
			Requests map[string]string `json:"requests"`
			Parse    []struct {
				Name, Error, Fragment string
				Repeat                *struct {
					Char   string
					Length int
				}
			} `json:"parse"`
		} `json:"fragments"`
	}
	fixture(t, "sign_in.json", &v)
	if len(v.Fragments.Requests) == 0 || len(v.Fragments.Parse) == 0 {
		t.Fatal("the vectors name no fragment")
	}
	for name, want := range v.Fragments.Requests {
		got, err := Fragment(v.Requests[name].Request)
		if err != nil || got != want {
			t.Errorf("%s: fragment %q (%v)", name, got, err)
		}
		back, err := ParseFragment(want)
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if again, _ := Fragment(back); again != want {
			t.Errorf("%s: read back as %q", name, again)
		}
	}
	for _, c := range v.Fragments.Parse {
		text := c.Fragment
		if c.Repeat != nil {
			text = strings.Repeat(c.Repeat.Char, c.Repeat.Length)
		}
		var refusal *Refusal
		if _, err := ParseFragment(text); !errors.As(err, &refusal) || refusal.Reason != c.Error {
			t.Errorf("%s: %v, want %s", c.Name, err, c.Error)
		}
	}
}
