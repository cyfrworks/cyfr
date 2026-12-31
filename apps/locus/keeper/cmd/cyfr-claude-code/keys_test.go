// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/drivers"
	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// given is what the bridge's environment says of `name`, each time it is set
// there.
func given(t *testing.T, home, name string) []string {
	t.Helper()
	env, err := os.ReadFile(filepath.Join(home, "env"))
	if err != nil {
		t.Fatal(err)
	}
	var values []string
	for _, set := range strings.Split(string(env), "\n") {
		if value, ok := strings.CutPrefix(set, name+"="); ok {
			values = append(values, value)
		}
	}
	return values
}

// Claude Code is told where to ask Anthropic and a token that is good there
// alone, and what it asks so goes to the holder with nothing of the token.
func TestClaudeCodeAsksAnthropicAtTheDriver(t *testing.T) {
	t.Setenv("ANTHROPIC_API_KEY", "another")
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 3, "config": map[string]any{}, "keys": []string{"anthropic"}, "tools": []any{filesTool}})
	if e := s.expect("started"); e["account"] != nil {
		t.Fatalf("a start with a key says nothing of an account: %v", e)
	}
	at, token := given(t, s.home, "ANTHROPIC_BASE_URL"), given(t, s.home, "ANTHROPIC_AUTH_TOKEN")
	if len(at) != 1 || !strings.HasPrefix(at[0], "http://127.0.0.1:") || len(token) != 1 || len(token[0]) != 64 {
		t.Fatalf("it is told where to ask, once: %v %v", at, token)
	}
	if other := given(t, s.home, "ANTHROPIC_API_KEY"); !slices.Equal(other, []string{""}) {
		t.Fatalf("no key stands beside it: %v", other)
	}
	req, _ := http.NewRequest("POST", at[0]+"/v1/messages?beta=true", strings.NewReader("{}"))
	req.Header.Set("Authorization", "Bearer "+token[0])
	answered := make(chan string, 1)
	go func() {
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			answered <- err.Error()
			return
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		answered <- resp.Status + " " + string(b)
	}()
	if e := s.expect("request"); e["provider"] != "anthropic" || e["path"] != "/v1/messages?beta=true" {
		t.Fatalf("it is asked for %v", e)
	}
	s.expect("more")
	s.send(map[string]any{"t": "over", "id": "r1", "why": "refused"})
	if got := <-answered; !strings.HasPrefix(got, "403 ") || !strings.Contains(got, "permission_error") {
		t.Fatalf("a key taken back is said to be so: %s", got)
	}
	if strings.Contains(s.output(), token[0]) {
		t.Fatal("the token is on the wire")
	}
	s.end()
}

// Without a key nothing of it is set.
func TestClaudeCodeWithNoKeyAsksAsItIsSetUp(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	for _, name := range drivers.Named(driverName).Keys.Sets {
		if _, set := os.LookupEnv(name); !set && len(given(t, s.home, name)) != 0 {
			t.Errorf("%s is set: %v", name, given(t, s.home, name))
		}
	}
	s.end()
}

// What the driver sets is what it is declared to, for the providers it is.
func TestClaudeCodesKeysAreAsDeclared(t *testing.T) {
	declared := drivers.Named(driverName).Keys
	env, err := keyEnv([]keyrelay.Key{{Provider: "anthropic", Base: "http://127.0.0.1:1", Token: "t"}})
	var sets []string
	for _, set := range env {
		name, _, _ := strings.Cut(set, "=")
		sets = append(sets, name)
	}
	if err != nil || !slices.Equal(sets, declared.Sets) || !slices.Equal(declared.Providers, []string{"anthropic"}) {
		t.Fatalf("it sets %v, declared %v (%v)", sets, declared, err)
	}
	if _, err := keyEnv([]keyrelay.Key{{Provider: "openai"}}); err == nil {
		t.Fatal("it takes another provider's")
	}
}
