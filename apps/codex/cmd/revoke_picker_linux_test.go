// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"context"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/prompt"
)

// Picked at a terminal, a key or webhook to revoke is asked about once:
// the catalog's ask, the name typed. The picker puts no question of its
// own after the pick.
func TestRevokePickers_AskOnlyTheCatalogsQuestion(t *testing.T) {
	for _, c := range []struct {
		command, list, own string
	}{
		{"key", contractAnswer(t, "key.list", "keys", "full", map[string]any{"count": 1,
			"keys": declaredRows(t, "key.list", "keys", "keys", map[string]any{"name": "ci", "id": "selected_key"})}), "Revoke key"},
		{"webhook", webhookList(t, "ci"), "Revoke webhook"},
	} {
		t.Run(c.command, func(t *testing.T) {
			t.Setenv("HOME", t.TempDir())
			t.Setenv("CYFR_TOKEN", "cyfr-test-session")
			t.Setenv("CYFR_NO_INTERACTIVE", "")
			srv := newCLIServer(t, "", c.list, `{"revoked":true,"name":"ci","message":"gone"}`)
			onPseudoTerminal(t)

			// The picker's keys: Enter on the one option, and nothing after.
			var drawn bytes.Buffer
			t.Cleanup(prompt.UseTerminal(strings.NewReader("\r"), &drawn))

			saved := confirmationInput
			t.Cleanup(func() { confirmationInput = saved })
			typed := make(chan []byte, 1)
			typed <- []byte("ci")
			confirmationInput = func() <-chan []byte { return typed }

			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			t.Cleanup(func() {
				flagJSON, flagURL, flagContext, flagNoInteractive, flagToken = false, "", "", false, ""
				rootCmd.SetArgs(nil)
			})
			rootCmd.SetContext(nil)
			for _, sub := range rootCmd.Commands() {
				sub.SetContext(nil)
				for _, leaf := range sub.Commands() {
					leaf.SetContext(nil)
				}
			}
			rootCmd.SetArgs([]string{c.command, "revoke", "--url", srv.URL})
			err := Execute(ctx)

			if err != nil || srv.count() != 2 {
				t.Fatalf("picked and typed: %d calls, err = %v; drawn %q", srv.count(), err, drawn.String())
			}
			if args := srv.arguments(1); args["action"] != "revoke" || args["name"] != "ci" {
				t.Errorf("revoked with %v", args)
			}
			if args := srv.arguments(1); c.command == "key" && args["key_id"] != "selected_key" {
				t.Errorf("key.list showed selected_key, but revoke sent %v", args)
			}
			if strings.Contains(drawn.String(), c.own) {
				t.Errorf("the picker asked a question of its own: %q", drawn.String())
			}
		})
	}
}

// The picker before a revoke or a rotation names what is acted on: a list
// it cannot read stops the command, non-zero, before it acts.
func TestWebhookPicker_StopsOnAListItCannotRead(t *testing.T) {
	for _, command := range []string{"revoke", "rotate"} {
		t.Run(command, func(t *testing.T) {
			t.Setenv("HOME", t.TempDir())
			t.Setenv("CYFR_TOKEN", "cyfr-test-session")
			t.Setenv("CYFR_NO_INTERACTIVE", "")
			srv := newCLIServer(t, "", `{"webhooks":[{"name":"ci"}]}`, `{"revoked":true}`)
			onPseudoTerminal(t)
			var drawn bytes.Buffer
			t.Cleanup(prompt.UseTerminal(strings.NewReader("\r"), &drawn))

			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			t.Cleanup(func() {
				flagJSON, flagURL, flagContext, flagNoInteractive, flagToken = false, "", "", false, ""
				rootCmd.SetArgs(nil)
			})
			rootCmd.SetContext(nil)
			for _, sub := range rootCmd.Commands() {
				sub.SetContext(nil)
				for _, leaf := range sub.Commands() {
					leaf.SetContext(nil)
				}
			}
			rootCmd.SetArgs([]string{"webhook", command, "--url", srv.URL})
			err := Execute(ctx)

			if err == nil || !strings.Contains(err.Error(), "nothing was changed") || srv.count() != 1 {
				t.Errorf("%d calls, err = %v; want a stop after the list", srv.count(), err)
			}
		})
	}
}
