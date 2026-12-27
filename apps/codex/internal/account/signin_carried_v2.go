// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package account

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"strings"
)

// purposeCarries is what a request of each purpose may carry beside its
// own fields: a confirm request, the confirmation's record, whose digest
// is its subject, and the title of the change.
var purposeCarries = map[string][]string{"confirm": {"record", "title"}}

// maxTitleBytes bounds a confirm request's title.
const maxTitleBytes = 255

// MaxFragmentBytes bounds a fragment, which is not decoded past it
// (tests/fixtures/sign_in.json's max_fragment_bytes).
const MaxFragmentBytes = 32768

// readCarried holds a confirm request to what it carries: a record that is
// the one its subject digests, and with a record its title.
func readCarried(m map[string]any) error {
	record, carried := m["record"]
	if carried {
		raw, err := JCS(record)
		if _, object := record.(map[string]any); !object || err != nil {
			return invalid("record")
		}
		sum := sha256.Sum256(raw)
		if "sha256:"+hex.EncodeToString(sum[:]) != m["subject"] {
			return invalid("record")
		}
	}
	title, titled := m["title"]
	switch {
	case titled && !isTitle(title):
		return invalid("title")
	case carried && !titled:
		return &Refusal{Reason: "missing_field", Field: "title"}
	}
	return nil
}

// isTitle is whether v is a title: text with no control character, of at
// most maxTitleBytes.
func isTitle(v any) bool {
	s, ok := v.(string)
	return ok && s != "" && len(s) <= maxTitleBytes &&
		!strings.ContainsFunc(s, func(r rune) bool { return r < 0x20 || r == 0x7f })
}

// Fragment is the fragment that carries a request or an answer: the
// unpadded base64url of its JCS bytes.
func Fragment(v any) (string, error) {
	raw, err := JCS(v)
	if err != nil {
		return "", err
	}
	return B64(raw), nil
}

// ParseFragment reads the object a fragment carries. One past
// MaxFragmentBytes is refused before it is decoded, and so is one whose
// bytes are not the JCS form of the object they decode to.
func ParseFragment(text string) (map[string]any, error) {
	if len(text) > MaxFragmentBytes {
		return nil, refused("too_large")
	}
	raw, err := base64.RawURLEncoding.DecodeString(text)
	if err != nil || B64(raw) != text {
		return nil, refused("invalid_fragment")
	}
	v, err := Decode(raw)
	object, ok := v.(map[string]any)
	if err != nil || !ok {
		return nil, refused("invalid_fragment")
	}
	if again, err := JCS(object); err != nil || string(again) != string(raw) {
		return nil, refused("invalid_fragment")
	}
	return object, nil
}
