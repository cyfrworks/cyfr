// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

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
	saved := destroyTerminal
	destroyTerminal = func() bool { return term.interactive }
	t.Cleanup(func() { destroyTerminal = saved })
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

// On a terminal, every marked operation shows its sentence and asks for
// the name typed: a wrong one acts on nothing, the right one acts. cyfr
// call keeps no list of its own.
func TestDestroyAsk_OnATerminalActsOnlyOnTheNameTyped(t *testing.T) {
	for operation, mark := range destroying(t) {
		t.Run(operation, func(t *testing.T) {
			term := onDestroyTerminal(t, true)
			srv := newCLIServer(t, "", `{"destroyed":"ledger"}`)
			tool, args := callArgs(t, operation, mark, "ledger")

			term.lines <- []byte("ledgr")
			out, err := runCLI(t, srv, "call", tool, args)
			if err == nil || !strings.Contains(err.Error(), "Nothing was destroyed") {
				t.Fatalf("a wrong name: err = %v, want nothing destroyed", err)
			}
			if !strings.Contains(out, mark.Sentence) {
				t.Errorf("the ask shows no sentence: %q", out)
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

// With no terminal, every marked operation runs unasked and prints what
// the owner answered it destroyed.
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
			// The name destroyed, then each labelled field of the answer;
			// an unlabelled field is the command's own output alone.
			block := operation + " destroyed " + mark.Arg + " ledger.\n"
			if label, ok := mark.Labels["destroyed"]; ok {
				block += "  " + label + ": ledger\n"
			}
			if !strings.HasSuffix(out, block) || strings.Contains(block, "CANARY") {
				t.Errorf("printed %q, want it to end %q", out, block)
			}
		})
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

// Revoking a share and removing a sign-in app are a person's own acts,
// which the home refuses to a key (the interactive consent class): at a
// terminal the command line asks nothing first, and the home's refusal is
// the first thing the person reads.
func TestDestroyAsk_APersonsOwnActIsRefusedBeforeAnyAsk(t *testing.T) {
	for _, call := range []struct{ tool, args string }{
		{"share", `{"action":"revoke","share_id":"shr_1","expected":{"audience":"everyone"}}`},
		{"oauth", `{"action":"delete_client","provider":"google","id":"opc_1"}`},
	} {
		t.Run(call.tool, func(t *testing.T) {
			term := onDestroyTerminal(t, true)
			srv := newCLIServer(t, "", "error:-32001")
			term.lines <- []byte("never typed")

			out, err := runCLI(t, srv, "call", call.tool, call.args)
			if strings.Contains(out, "Type the") {
				t.Errorf("asked before the home answered: %q", out)
			}
			if srv.count() != 1 {
				t.Fatalf("%d calls, want the one the home refuses", srv.count())
			}
			if err == nil || !strings.Contains(err.Error(), "answered -32001") {
				t.Errorf("err = %v, want the home's refusal", err)
			}
		})
	}
}
