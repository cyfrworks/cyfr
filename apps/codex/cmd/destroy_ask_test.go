// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"maps"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
)

// The operation planted beside the catalog's own, so the ask is proven
// whether or not the catalog marks any operation yet.
const plantedDestroy = "vault.delete"

// destroying is every operation the generated catalog marks as destroying
// what an argument names, and one planted for the test.
func destroying(t *testing.T) map[string]ops.Destroy {
	t.Helper()
	saved := ops.Destroys
	marked := maps.Clone(saved)
	if _, ok := marked[plantedDestroy]; !ok {
		marked[plantedDestroy] = ops.Destroy{
			Arg:      "name",
			Title:    "Delete the entry",
			Sentence: "The entry and its value are gone.",
			Labels:   map[string]string{"destroyed": "Destroyed"},
		}
	}
	ops.Destroys = marked
	t.Cleanup(func() { ops.Destroys = saved })
	return marked
}

// onDestroyTerminal makes every client in this test ask on term, or not.
func onDestroyTerminal(t *testing.T, interactive bool) *terminal {
	t.Helper()
	term := onTerminal(t, interactive)
	saved := personAtTerminal
	personAtTerminal = func() bool { return term.interactive }
	t.Cleanup(func() { personAtTerminal = saved })
	return term
}

// callArgs is cyfr call's JSON for operation, naming target by mark's
// argument.
func callArgs(t *testing.T, operation string, mark ops.Destroy, target string) (string, string) {
	t.Helper()
	tool, action, _ := strings.Cut(operation, ".")
	encoded, err := json.Marshal(map[string]any{"action": action, mark.Arg: target})
	if err != nil {
		t.Fatal(err)
	}
	return tool, string(encoded)
}

// The question is the page's: the name in the title's own place, else
// after it.
func TestDestroyAsk_AsksThePagesQuestion(t *testing.T) {
	for operation, want := range map[string]string{
		"schedule.delete":      "Delete the schedule ana?",
		"feed.remove":          "Remove the feed ana?",
		"connections.delete":   "Remove the connection ana?",
		"invitation.revoke":    "Cancel the invitation ana?",
		"shared_thread.remove": "Remove ana from this chat?",
	} {
		if got := asked(ops.Destroys[operation], "ana"); got != want {
			t.Errorf("%s asks %q, want %q", operation, got, want)
		}
	}
}

// On a terminal, every marked operation shows its question and asks for
// the name typed: a wrong one acts on nothing, the right one acts. cyfr
// call keeps no list of its own.
func TestDestroyAsk_OnATerminalActsOnlyOnTheNameTyped(t *testing.T) {
	for operation, mark := range destroying(t) {
		if mark.Person {
			continue
		}
		t.Run(operation, func(t *testing.T) {
			term := onDestroyTerminal(t, true)
			srv := newCLIServer(t, "", `{"destroyed":"ledger"}`)
			tool, args := callArgs(t, operation, mark, "ledger")

			term.lines <- []byte("ledgr")
			out, err := runCLI(t, srv, "call", tool, args)
			if err == nil || !strings.Contains(err.Error(), "Nothing was destroyed") {
				t.Fatalf("a wrong name: err = %v, want nothing destroyed", err)
			}
			if want := strings.TrimSpace(asked(mark, "ledger")+" "+mark.Sentence) + "\n"; !strings.HasPrefix(out, want) {
				t.Errorf("asked %q, want it to start %q", out, want)
			}
			if srv.count() != 0 {
				t.Fatalf("a wrong name reached the home: %d calls", srv.count())
			}

			term.lines <- []byte("ledger")
			if _, err := runCLI(t, srv, "call", tool, args); err != nil {
				t.Fatalf("the right name: %v", err)
			}
			if srv.count() != 1 {
				t.Fatalf("the right name: %d calls, want 1", srv.count())
			}
			if name, sent := srv.call(0); name != tool || sent[mark.Arg] != "ledger" {
				t.Errorf("called %s with %v", name, sent)
			}
		})
	}
}

// With no terminal, every marked operation runs unasked and prints its
// own sentence of what goes, by the name it acted on, then what the owner
// answered it took: never a fixed "destroyed" the act may not have done.
func TestDestroyAsk_WithNoTerminalRunsAndPrintsWhatWent(t *testing.T) {
	for operation, mark := range destroying(t) {
		t.Run(operation, func(t *testing.T) {
			onDestroyTerminal(t, false)
			srv := newCLIServer(t, "", `{"destroyed":"ledger","api_key":"CANARY"}`)
			tool, args := callArgs(t, operation, mark, "ledger")

			out, err := runCLI(t, srv, "call", tool, args)
			if err != nil {
				t.Fatalf("with no terminal: %v", err)
			}
			if srv.count() != 1 {
				t.Fatalf("with no terminal: %d calls, want 1", srv.count())
			}
			// The act's sentence by the name it acted on, then each
			// labelled field of the answer; an unlabelled field is the
			// command's own output alone.
			block := operation + " " + mark.Arg + " ledger"
			if mark.Sentence != "" {
				block += ": " + mark.Sentence
			}
			block += "\n"
			if label, ok := mark.Labels["destroyed"]; ok {
				block += "  " + label + ": ledger\n"
			}
			if !strings.HasSuffix(out, block) || strings.Contains(block, "CANARY") {
				t.Errorf("printed %q, want it to end %q", out, block)
			}
			if strings.Contains(out, "destroyed "+mark.Arg) {
				t.Errorf("printed a fixed destroyed: %q", out)
			}
		})
	}
}

// A reset with no terminal says what it replaced, as its owner answered:
// the shipped copy stays, so nothing says the reference was destroyed.
func TestDestroyAsk_AResetSaysWhatItReplacedNeverThatItDestroyed(t *testing.T) {
	onDestroyTerminal(t, false)
	srv := newCLIServer(t, "", `{"status":"reset","reference":"r:local.files:1.0.3","replaced":"its copy, by the version CYFR ships"}`)
	out, err := runCLI(t, srv, "call", "entry", `{"action":"reset","reference":"r:local.files:1.0.3"}`)
	if err != nil {
		t.Fatalf("reset: %v", err)
	}
	want := "entry.reset reference r:local.files:1.0.3: " + ops.Destroys["entry.reset"].Sentence + "\n" +
		"  Replaced: its copy, by the version CYFR ships\n"
	if !strings.HasSuffix(out, want) || strings.Contains(out, "destroyed") {
		t.Errorf("printed %q, want it to end %q", out, want)
	}
}

// An operation the catalog does not mark is asked nothing, on a terminal
// or off one.
func TestDestroyAsk_AnUnmarkedOperationIsAskedNothing(t *testing.T) {
	destroying(t)
	onDestroyTerminal(t, true)
	srv := newCLIServer(t, "", `{"entries":[]}`)

	if _, err := runCLI(t, srv, "call", "vault", `{"action":"list"}`); err != nil {
		t.Fatal(err)
	}
	if srv.count() != 1 {
		t.Fatalf("%d calls, want 1", srv.count())
	}
}

// With no terminal, each marked act's line ends with its owner's real
// answer by label: a revoked token's namespace and id, a removed member's
// namespace and slug, a reset's replaced copy.
func TestDestroyAsk_WithNoTerminalEachActPrintsItsOwnersAnswer(t *testing.T) {
	for _, c := range []struct{ tool, args, reply, want string }{
		{"registry", `{"action":"tokens_revoke","token_id":"tok1","slug":"acme"}`,
			`{"namespace":"acme","revoked":"tok1"}`, "  Namespace: acme\n  Revoked token: tok1\n"},
		{"registry", `{"action":"members_remove","target_personal_slug":"bob","slug":"acme"}`,
			`{"namespace":"acme","removed":"bob"}`, "  Namespace: acme\n  Removed member: bob\n"},
		{"entry", `{"action":"reset","reference":"r:local.test:1.0.0"}`,
			`{"replaced":"its copy, by the version CYFR ships"}`, "  Replaced: its copy, by the version CYFR ships\n"},
	} {
		t.Run(c.tool+" "+c.args, func(t *testing.T) {
			onDestroyTerminal(t, false)
			srv := newCLIServer(t, "", c.reply)
			out, err := runCLI(t, srv, "call", c.tool, c.args)
			if err != nil || !strings.HasSuffix(out, c.want) {
				t.Errorf("printed %q (%v), want it to end %q", out, err, c.want)
			}
		})
	}
}

// The gate's refusal of an act only a signed-in person makes, to an API
// key (Sanctum.Consent.Authz.message/1).
const keyRefused = "Only a person signed in to CYFR can do this; an API key cannot."

// An act only a signed-in person makes (its consent: :interactive, the
// gate's own source) is asked nothing at a terminal: the command line
// carries an API key, so it sends the one call and the gate's refusal is
// its answer, never a question before a call that cannot pass.
func TestDestroyAsk_AnActOnlyAPersonMakesIsAskedNothing(t *testing.T) {
	persons := 0
	for operation, mark := range ops.Destroys {
		if !mark.Person {
			continue
		}
		persons++
		t.Run(operation, func(t *testing.T) {
			term := onDestroyTerminal(t, true)
			srv := newCLIServer(t, "", "refused:"+keyRefused)
			tool, args := callArgs(t, operation, mark, "ledger")

			// A line waits at the terminal: an ask would read it, refuse it
			// and send nothing; no ask leaves it there.
			term.lines <- []byte("ledgr")
			out, err := runCLI(t, srv, "call", tool, args)
			if len(term.lines) != 1 {
				t.Fatalf("the terminal was asked: %q (%v)", out, err)
			}
			<-term.lines
			if strings.Contains(out, "to go on") || strings.Contains(out, asked(mark, "ledger")) ||
				mark.Sentence != "" && strings.Contains(out, mark.Sentence) {
				t.Errorf("a question was printed: %q", out)
			}
			if srv.count() != 1 {
				t.Fatalf("%d calls, want the one the gate answers", srv.count())
			}
			if name, sent := srv.call(0); name != tool || sent[mark.Arg] != "ledger" {
				t.Errorf("called %s with %v", name, sent)
			}
			if err == nil || !strings.Contains(err.Error(), keyRefused) {
				t.Errorf("the answer is %v, not the gate's refusal", err)
			}
		})
	}
	if persons == 0 {
		t.Fatal("the catalog marks no act only a person makes")
	}
}
