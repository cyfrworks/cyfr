// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package account

import (
	"maps"
	"net"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"unicode"
)

// ConfirmationProtocol is the protocol a confirmation's record names.
const ConfirmationProtocol = "cyfr-confirmation/v1"

// The bounds of what a preview shows (tests/fixtures/confirmation.json's
// record, as every side reads one).
const (
	maxPreviewTextBytes  = 1024
	maxPreviewDetails    = 32
	maxPreviewItems      = 64
	maxPreviewLabelBytes = 255
	// A request that carries the record fits one fragment, with room for
	// the rest of it.
	maxPreviewBytes = MaxFragmentBytes*3/4 - 3072
)

var (
	recordFields = []string{"protocol", "id", "home", "rp_id", "athanor", "person", "operation",
		"args_digest", "action", "preview", "challenge", "expires_at"}
	// An id's tail: a UUID of version 7 and RFC 9562's variant, lowercase.
	uuidV7        = `[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}`
	athanorShape  = regexp.MustCompile(`^ath_` + uuidV7 + `$`)
	personShape   = regexp.MustCompile(`^usr_` + uuidV7 + `$`)
	wordShape     = regexp.MustCompile(`^[a-z][a-z0-9_]*$`)
	operationName = regexp.MustCompile(`^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$`)
)

// IsShown is whether a person who is shown text sees what it says: it is
// not empty, and holds no control character and none of Unicode's
// bidirectional controls (UAX #9 2), which have what is around them read
// in another order than it is written.
func IsShown(text string) bool {
	return text != "" && !strings.ContainsFunc(text, func(r rune) bool {
		return unicode.IsControl(r) || r == 0x61c || r == 0x200e || r == 0x200f ||
			(r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069)
	})
}

// shown is whether v is text of at most max bytes a person is shown.
func shown(v any, max int) bool {
	s, ok := v.(string)
	return ok && len(s) <= max && IsShown(s)
}

// isWord is whether s is a lowercase letter and then up to more lowercase
// letters, digits and underscores.
func isWord(s string, more int) bool { return len(s) <= 1+more && wordShape.MatchString(s) }

// isOperation is whether v names an operation: family.action.
func isOperation(v any) bool {
	s, ok := v.(string)
	return ok && len(s) <= 64 && operationName.MatchString(s)
}

// IsReference is whether v is the name a record carries for its card:
// cnr_ and the unpadded base64url of 32 bytes.
func IsReference(v any) bool {
	s, ok := v.(string)
	if !ok || !strings.HasPrefix(s, "cnr_") {
		return false
	}
	_, ok = UnB64(strings.TrimPrefix(s, "cnr_"), 32, 32)
	return ok
}

// ReadConfirmation reads the record of a change a person is asked to
// confirm from its JSON value, as every side writes it back and digests
// it: a preview's details that hold none are left out. It refuses one no person may be asked to
// sign: its fields exactly, each as its kind reads, a relying party that
// is the home's host or a domain above it, and a preview of the record's
// own home and operation whose every text can be shown, which names no
// secret and is within its bounds.
func ReadConfirmation(v any) (map[string]any, error) {
	m, ok := v.(map[string]any)
	if !ok {
		return nil, invalid("confirmation")
	}
	m = normal(m)
	switch p, ok := m["protocol"]; {
	case !ok:
		return nil, &Refusal{Reason: "missing_field", Field: "protocol"}
	case p != ConfirmationProtocol:
		return nil, refused("wrong_protocol")
	}
	if r := fields(m, recordFields, nil); r != nil {
		return nil, r
	}
	text := func(name string) string { s, _ := m[name].(string); return s }
	if !IsReference(m["id"]) {
		return nil, invalid("id")
	}
	if !IsHome(m["home"]) {
		return nil, invalid("home")
	}
	home, _ := url.Parse(text("home"))
	if _, ok := m["rp_id"].(string); !ok {
		return nil, invalid("rp_id")
	}
	if !isRelyingPartyOf(text("rp_id"), home.Hostname()) {
		return nil, refused("invalid_rp_id")
	}
	for _, c := range []struct {
		name string
		ok   bool
	}{
		{"athanor", athanorShape.MatchString(text("athanor"))},
		{"person", personShape.MatchString(text("person"))},
		{"operation", isOperation(m["operation"])},
		{"args_digest", IsDigest(m["args_digest"])},
		{"action", isWord(text("action"), 62)},
	} {
		if !c.ok {
			return nil, invalid(c.name)
		}
	}
	preview, err := readPreview(m["preview"])
	if err != nil {
		return nil, err
	}
	if preview["home"] != m["home"] || preview["operation"] != m["operation"] {
		return nil, refused("preview_mismatch")
	}
	if _, ok := UnB64(m["challenge"], 32, 32); !ok {
		return nil, invalid("challenge")
	}
	if _, ok := ms(m["expires_at"]); !ok {
		return nil, invalid("expires_at")
	}
	return m, nil
}

// isRelyingPartyOf is whether rp is host or a domain above it. A name of
// one label is above every domain of its kind and nobody's own, and
// nothing is above an address.
func isRelyingPartyOf(rp, host string) bool {
	above := strings.HasSuffix(host, "."+rp) && strings.Contains(rp, ".") && net.ParseIP(host).To4() == nil
	return isHost(rp) && (rp == host || above)
}

// readPreview reads a change as its person is shown it.
func readPreview(v any) (map[string]any, error) {
	p, ok := v.(map[string]any)
	if !ok {
		return nil, invalid("preview")
	}
	if r := fields(p, []string{"home", "athanor", "operation"}, []string{"resource", "details", "labels", "known"}); r != nil {
		return nil, r
	}
	switch {
	case !IsHome(p["home"]):
		return nil, invalid("home")
	case !shown(p["athanor"], maxPreviewTextBytes):
		return nil, invalid("athanor")
	case !isOperation(p["operation"]):
		return nil, invalid("operation")
	}
	if resource, has := p["resource"]; has && !shown(resource, maxPreviewTextBytes) {
		return nil, invalid("resource")
	}
	details := map[string]any{}
	if d, has := p["details"]; has {
		if details, ok = d.(map[string]any); !ok {
			return nil, invalid("details")
		}
		if err := readDetails(details); err != nil {
			return nil, err
		}
		// A preview with no detail is written without the member, and so
		// digested.
		if len(details) == 0 {
			delete(p, "details")
		}
	}
	if labels, has := p["labels"]; has && !labelsEach(labels, details) {
		return nil, invalid("labels")
	}
	if known, has := p["known"]; has && known != true {
		return nil, invalid("known")
	}
	raw, err := JCS(p)
	if err != nil {
		return nil, invalid("preview")
	}
	if len(raw) > maxPreviewBytes {
		return nil, refused("too_long")
	}
	return p, nil
}

// readDetails holds a preview's details to what may be shown: none named
// as a secret is, each a text or a list of texts under a word, every text
// one that can be shown, and no more of them than their bounds.
func readDetails(details map[string]any) error {
	names := slices.Sorted(maps.Keys(details))
	if slices.ContainsFunc(names, namesASecret) {
		return refused("secret_in_preview")
	}
	for _, name := range names {
		if _, ok := detailTexts(details[name]); !ok || !isWord(name, 63) {
			return invalid("details")
		}
	}
	for _, name := range names {
		if texts, _ := detailTexts(details[name]); slices.ContainsFunc(texts, func(text string) bool { return !IsShown(text) }) {
			return &Refusal{Reason: "not_shown", Field: name}
		}
	}
	if len(names) > maxPreviewDetails {
		return refused("too_long")
	}
	for _, name := range names {
		if items, list := details[name].([]any); list && len(items) > maxPreviewItems {
			return &Refusal{Reason: "too_long", Field: name}
		}
	}
	return nil
}

// detailTexts is the texts one detail says: its text, or each item of its
// list of texts.
func detailTexts(v any) ([]string, bool) {
	if text, one := v.(string); one {
		return []string{text}, true
	}
	items, list := v.([]any)
	texts := make([]string, 0, len(items))
	for _, item := range items {
		text, ok := item.(string)
		if !ok {
			return nil, false
		}
		texts = append(texts, text)
	}
	return texts, list
}

// labelsEach is whether v is a label for every detail, each once: pairs of
// a detail's name and what it is called to a person.
func labelsEach(v any, details map[string]any) bool {
	pairs, ok := v.([]any)
	if !ok || len(pairs) == 0 {
		return false
	}
	var named []string
	for _, each := range pairs {
		pair, _ := each.([]any)
		if len(pair) != 2 {
			return false
		}
		name, ok := pair[0].(string)
		if !ok || !shown(pair[1], maxPreviewLabelBytes) {
			return false
		}
		named = append(named, name)
	}
	slices.Sort(named)
	return slices.Equal(named, slices.Sorted(maps.Keys(details)))
}

// The words a detail's name would show a secret by: a name that is one of
// secretNames with its separators dropped, that holds one of secretRuns
// so, or one of whose words is of secretWords.
var (
	secretNames = []string{"code", "state", "key", "fields", "invitationurl", "browserurl", "fragment"}
	secretWords = []string{"password", "secret", "token", "apikey", "auth", "bearer", "credential", "credentials",
		"passwd", "pwd", "authorization", "jwt", "stripe", "cookie", "signature", "proof", "ticket", "keyring",
		"keystore", "passphrase", "confirmationid"}
	secretRuns = []string{"apikey", "accesstoken", "refreshtoken", "privatekey", "secretkey", "sessiontoken",
		"sessionid", "registrytoken", "cosignkey", "signingkey", "clientsecret", "devicecode", "basicauth",
		"codeverifier", "confirmationid", "recoverycode", "masterkey", "encryptionkey", "hmackey", "derivedkey",
		"keymaterial"}
)

// namesASecret is whether a detail of this name would show a secret.
func namesASecret(name string) bool {
	lower := strings.Map(func(r rune) rune {
		if r >= 'A' && r <= 'Z' {
			return r + 'a' - 'A'
		}
		return r
	}, name)
	joined := strings.NewReplacer("-", "", "_", "").Replace(lower)
	alphanumeric := func(r rune) bool { return (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') }
	words := strings.FieldsFunc(lower, func(r rune) bool { return !alphanumeric(r) })
	return slices.Contains(secretNames, joined) ||
		slices.ContainsFunc(secretRuns, func(run string) bool { return strings.Contains(joined, run) }) ||
		slices.ContainsFunc(words, func(word string) bool { return slices.Contains(secretWords, word) })
}
