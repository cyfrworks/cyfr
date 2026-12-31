// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"reflect"
	"testing"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/drivers"
	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// A thread with a key asks OpenAI at the driver and stays its own provider's,
// started and gone on with alike, beside CYFR's tools.
func TestAThreadWithAKeyAsksOpenAIAtTheDriver(t *testing.T) {
	keys := []keyrelay.Key{{Provider: "openai", Base: "http://127.0.0.1:1", Token: "tok"}}
	server := map[string]any{"cyfr": map[string]any{"command": "stub"}}
	for name, line := range map[string][]byte{
		"started":      threadStart("1", "", server, brainwire.Config{}, accessChoices[0].Native, keys),
		"gone on with": threadResume("1", "thread", "", server, brainwire.Config{}, accessChoices[0].Native, keys),
	} {
		var asked struct {
			Params map[string]any `json:"params"`
		}
		if err := json.Unmarshal(line, &asked); err != nil {
			t.Fatal(err)
		}
		want := map[string]any{"openai_base_url": "http://127.0.0.1:1/tok", "features": map[string]any{"enable_request_compression": false},
			"mcp_servers": map[string]any{"cyfr": map[string]any{"command": "stub"}}}
		if !reflect.DeepEqual(asked.Params["config"], want) || asked.Params["modelProvider"] != nil {
			t.Errorf("a thread %s with %v", name, asked.Params)
		}
	}
}

// Signed out, Codex with a key takes a post as one signed in does.
func TestAPostWithAKeyNeedsNoSignIn(t *testing.T) {
	t.Setenv("FAKE_SIGNED_OUT", "1")
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 3, "config": map[string]any{}, "keys": []string{"openai"}})
	if e := s.expect("started"); e["account"] != nil {
		t.Fatalf("it is not said to be signed out: %v", e)
	}
	work(s, "stp_work", "trn_1")
	postText(s, "stp_post", "trn_1", "hello")
	if idle := s.until("idle"); fmt.Sprint(idle[len(idle)-1]["answered"]) != "[stp_post]" {
		t.Fatalf("the post is a turn: %v", idle)
	}
	s.end()
}

func TestCodexsKeysAreAsDeclared(t *testing.T) {
	declared := drivers.Named(driverName).Keys
	env, err := keyEnv([]keyrelay.Key{{Provider: "openai"}})
	if err != nil || len(env) != 0 || len(declared.Sets) != 0 || !reflect.DeepEqual(declared.Providers, []string{"openai"}) {
		t.Fatalf("it sets %v, declared %v (%v)", env, declared, err)
	}
	if _, err := keyEnv([]keyrelay.Key{{Provider: "anthropic"}}); err == nil {
		t.Fatal("it takes another provider's")
	}
}
