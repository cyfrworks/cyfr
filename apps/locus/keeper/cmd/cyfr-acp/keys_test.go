// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/drivers"
	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// Each program is told where to ask by the variables its driver is declared to
// set, for the providers it is, and one declared to take no key has no way to.
func TestEachProgramsKeysAreAsDeclared(t *testing.T) {
	for name, p := range profiles {
		declared := drivers.Named(name).Keys
		if p.program.KeyEnv == nil {
			if len(declared.Providers)+len(declared.Sets) != 0 {
				t.Errorf("%s takes no key, declared %v", name, declared)
			}
			continue
		}
		for _, provider := range declared.Providers {
			env, err := p.program.KeyEnv([]keyrelay.Key{{Provider: provider, Base: "http://127.0.0.1:1", Token: "tok"}})
			var sets []string
			for _, set := range env {
				name, _, _ := strings.Cut(set, "=")
				sets = append(sets, name)
			}
			if err != nil || !slices.Equal(sets, declared.Sets) {
				t.Errorf("%s sets %v for %s, declared %v (%v)", name, sets, provider, declared.Sets, err)
			}
		}
	}
	if antigravity.program.KeyEnv != nil || opencode.program.KeyEnv == nil || grok.program.KeyEnv == nil {
		t.Error("a key is OpenCode's and Grok's to take, and not Antigravity's")
	}
}

// OpenCode is told of every provider in one variable, Anthropic's address with
// its API's version, which OpenCode leaves to it.
func TestOpenCodeAsksEachProviderAtTheDriver(t *testing.T) {
	env, err := openCodeKeys([]keyrelay.Key{{Provider: "anthropic", Base: "http://127.0.0.1:1", Token: "a"}, {Provider: "xai", Base: "http://127.0.0.1:1", Token: "x"}})
	if err != nil {
		t.Fatal(err)
	}
	var got any
	if err := json.Unmarshal([]byte(strings.TrimPrefix(env[0], "OPENCODE_CONFIG_CONTENT=")), &got); err != nil {
		t.Fatal(err)
	}
	of := func(at, token string) any {
		return map[string]any{"settings": map[string]any{"baseURL": at, "apiKey": token}}
	}
	if want := map[string]any{"providers": map[string]any{"anthropic": of("http://127.0.0.1:1/a/v1", "a"), "xai": of("http://127.0.0.1:1/x", "x")}}; !reflect.DeepEqual(got, want) {
		t.Fatalf("it is told %v", got)
	}
}

// Grok uses a sign-in before any key, so with one it is run with none: its
// status says which it would use, and a listing why nothing was asked.
func TestGrokSignedInIsNotRunWithAKey(t *testing.T) {
	for says, want := range map[string]string{`{"isAuthenticated":true}`: "signed_in", `{"isAuthenticated":false}`: "key"} {
		s := commandStandIn(t, grok, "grok 2.0.25 (d45bc0d81417, public 1.0.116) [unified]", says, 0)
		s.send(map[string]any{"t": "status", "id": "s", "keys": []string{"xai"}})
		if e := s.expect("status"); e["account"] != want {
			t.Errorf("%s: it stands %v", says, e)
		}
		s.end()
	}
	s := commandStandIn(t, grok, "grok 2.0.25 (d45bc0d81417, public 1.0.116) [unified]", `{"isAuthenticated":true}`, 0)
	s.send(map[string]any{"t": "models", "id": "m", "keys": []string{"xai"}})
	if e := s.expect("refused"); !strings.HasPrefix(e["reason"].(string), "Grok Build is signed in, and uses that before the key you gave it.") {
		t.Errorf("it is refused %v", e)
	}
	s.end()
}
