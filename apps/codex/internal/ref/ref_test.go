// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ref

import (
	"testing"
)

func TestKindWord(t *testing.T) {
	for kind, want := range map[string]string{"r": "reagent", "t": "tincture", "s": "", "c": "", "": ""} {
		if got := KindWord(kind); got != want {
			t.Errorf("KindWord(%q) = %q, want %q", kind, got, want)
		}
	}
}

func TestParseRef(t *testing.T) {
	tests := []struct {
		input string
		want  ParsedRef
	}{
		{
			input: "r:local.supabase:0.1.0",
			want:  ParsedRef{Kind: "r", Namespace: "local", Name: "supabase", Version: "0.1.0", HasVersion: true},
		},
		{
			input: "t:local.dash",
			want:  ParsedRef{Kind: "t", Namespace: "local", Name: "dash"},
		},
		{
			// A long form parses its word as the kind; Validate refuses it.
			input: "reagent:local.supabase:0.1.0",
			want:  ParsedRef{Kind: "reagent", Namespace: "local", Name: "supabase", Version: "0.1.0", HasVersion: true},
		},
		{
			// A dot before the first colon: no kind, the colon is the version's.
			input: "local.supabase:0.1.0",
			want:  ParsedRef{Namespace: "local", Name: "supabase", Version: "0.1.0", HasVersion: true},
		},
		{
			// No colon at all: the whole text is the kind, which Validate refuses.
			input: "local.supabase",
			want:  ParsedRef{Namespace: "local", Name: "supabase"},
		},
		{
			// ParseRef extracts segments without normalizing @; Validate rejects this malformed input.
			input: "r:local.supabase@0.1.0",
			want:  ParsedRef{Kind: "r", Namespace: "local.supabase@0.1", Name: "0"},
		},
		{
			// Multi-label publisher — last-dot split yields
			// namespace="api.stripe.com", name="widget".
			input: "t:api.stripe.com.widget:1.0.0",
			want:  ParsedRef{Kind: "t", Namespace: "api.stripe.com", Name: "widget", Version: "1.0.0", HasVersion: true},
		},
		{
			// Version with pre-release tag — last-colon split preserves
			// the ":0.1.0-beta.1" intact.
			input: "r:stripe.com.api:0.1.0-beta.1",
			want:  ParsedRef{Kind: "r", Namespace: "stripe.com", Name: "api", Version: "0.1.0-beta.1", HasVersion: true},
		},
		{
			input: "  r:local.claude:0.1.0  ",
			want:  ParsedRef{Kind: "r", Namespace: "local", Name: "claude", Version: "0.1.0", HasVersion: true},
		},
		{
			input: "",
			want:  ParsedRef{},
		},
	}

	for _, tt := range tests {
		got := ParseRef(tt.input)
		if got != tt.want {
			t.Errorf("ParseRef(%q)\n  got  %+v\n  want %+v", tt.input, got, tt.want)
		}
	}
}

func TestCompareVersions(t *testing.T) {
	tests := []struct {
		a, b string
		want int
	}{
		{"0.3.3", "0.3.2", 1},
		{"0.3.2", "0.3.3", -1},
		{"0.3.3", "0.3.3", 0},
		{"1.0.0", "0.9.9", 1},
		{"0.10.0", "0.9.0", 1},
		{"1.0.0", "1.0", 1},
		{"1.0", "1.0.0", -1},
	}
	for _, tt := range tests {
		got := CompareVersions(tt.a, tt.b)
		if got != tt.want {
			t.Errorf("CompareVersions(%q, %q) = %d, want %d", tt.a, tt.b, got, tt.want)
		}
	}
}

func TestValidate_Personal(t *testing.T) {
	ok := []string{"alice", "alice-bob", "alice-123-bob", "a", "0"}
	for _, s := range ok {
		if err := ValidateNamespace(s); err != nil {
			t.Errorf("ValidateNamespace(%q) unexpected error: %v", s, err)
		}
	}

	bad := []string{
		"-alice",   // leading hyphen
		"alice-",   // trailing hyphen
		"alice--x", // consecutive hyphens
		"Alice",    // uppercase
		// 40 a's — exceeds 39-char limit
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}
	for _, s := range bad {
		if err := ValidateNamespace(s); err == nil {
			t.Errorf("ValidateNamespace(%q) expected error, got nil", s)
		}
	}
}

func TestValidate_Publisher(t *testing.T) {
	ok := []string{"stripe.com", "api.stripe.com", "a.b"}
	for _, s := range ok {
		if err := ValidateNamespace(s); err != nil {
			t.Errorf("ValidateNamespace(%q) unexpected error: %v", s, err)
		}
	}

	bad := []struct {
		input, contains string
	}{
		{".stripe.com", "leading"},
		{"stripe.com.", "trailing"},
		{"stripe..com", "empty"},
		{"stripe.com:8080", "port"},
		{"192.168.1.1", "IP"},
		{"Stripe.com", "RFC 1035"},
	}
	for _, tt := range bad {
		err := ValidateNamespace(tt.input)
		if err == nil {
			t.Errorf("ValidateNamespace(%q) expected error, got nil", tt.input)
			continue
		}
		if !stringContains(err.Error(), tt.contains) {
			t.Errorf("ValidateNamespace(%q) error = %q, want containing %q",
				tt.input, err.Error(), tt.contains)
		}
	}
}

func TestValidate_RejectsAt(t *testing.T) {
	if err := ValidateNamespace("@alice"); err == nil || !stringContains(err.Error(), "@") {
		t.Errorf("ValidateNamespace(\"@alice\") expected @ error, got %v", err)
	}

	// '@' anywhere in the ref surfaces via Validate on the parsed shape.
	p := ParseRef("r:local.supabase@0.1.0")
	if err := Validate(p); err == nil || !stringContains(err.Error(), "@") {
		t.Errorf("Validate on ref with '@' in name — expected @ error, got %v", err)
	}
}

func TestValidateParsedRefs(t *testing.T) {
	// Happy paths
	happy := []string{
		"r:alice.foo:0.1.0",
		"r:stripe.com.api:0.1.0",
		"t:api.stripe.com.widget:1.2.3",
		"t:local.foo",
		"r:stripe.com.api:0.1.0-beta.1",
	}
	for _, s := range happy {
		if err := Validate(ParseRef(s)); err != nil {
			t.Errorf("Validate(ParseRef(%q)) unexpected error: %v", s, err)
		}
	}

	// Each refusal names what is wrong in the words Prima.EntryRef uses.
	bad := map[string]string{
		"r:@alice.foo:0.1.0":        "'@' is not permitted",
		"r:Alice.foo:0.1.0":         "personal namespace",
		"r:stripe..com.foo:0.1.0":   "empty labels",
		"r:alice.foo:not-a-version": "must be semver",
		"r:alice.foo:latest":        "'latest' is not a version: leave the version out instead (e.g. r:local.my-tool)",
		"local.foo:0.1.0":           "a reference begins with its kind: r: for a reagent, t: for a tincture (r:local.foo:0.1.0)",
		"foo":                       "a reference begins with its kind: r: for a reagent, t: for a tincture (r:local.foo)",
		"foo:0.1.0":                 "a reference begins with its kind: r: for a reagent, t: for a tincture (r:local.foo:0.1.0)",
		"reagent:local.foo":         "reagent is not a kind: a reference begins with r: for a reagent or t: for a tincture (r:local.foo)",
		"c:local.foo:0.1.0":         "c is not a kind: a reference begins with r: for a reagent or t: for a tincture (r:local.foo:0.1.0)",
		"s:local.foo":               "s: is reserved for scrolls, which are not entries yet",
		"s:1.0.0":                   "s: is reserved for scrolls, which are not entries yet",
		"r:foo:0.1.0":               "a reference is kind:namespace.name[:version] (e.g. r:local.my-tool:1.0.0 or t:stripe.com.widget)",
	}
	for s, want := range bad {
		err := Validate(ParseRef(s))
		if err == nil || !stringContains(err.Error(), want) {
			t.Errorf("Validate(ParseRef(%q)) = %v, want an error containing %q", s, err, want)
		}
	}
}

// Local helper because testing doesn't re-export strings.Contains at the
// package boundary and we don't want to import strings just for tests.
func stringContains(haystack, needle string) bool {
	return len(haystack) >= len(needle) && indexOf(haystack, needle) >= 0
}

func indexOf(haystack, needle string) int {
	for i := 0; i+len(needle) <= len(haystack); i++ {
		if haystack[i:i+len(needle)] == needle {
			return i
		}
	}
	return -1
}

func TestParsedRef_WithVersion(t *testing.T) {
	for _, tt := range []struct{ ref, version, want string }{
		{"r:local.supabase", "0.1.0", "r:local.supabase:0.1.0"},
		{"t:stripe.com.widget:1.0.0", "2.0.0", "t:stripe.com.widget:2.0.0"},
	} {
		if got := ParseRef(tt.ref).WithVersion(tt.version); got != tt.want {
			t.Errorf("ParseRef(%q).WithVersion(%q) = %q, want %q", tt.ref, tt.version, got, tt.want)
		}
	}
}
