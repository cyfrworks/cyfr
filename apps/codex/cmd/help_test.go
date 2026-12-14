// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strings"
	"testing"
)

// TestGroupCommandOrderCoversEveryCommand checks for missing commands
// and stale names in each help group.
func TestGroupCommandOrderCoversEveryCommand(t *testing.T) {
	listed := map[string]map[string]bool{}
	for group, names := range groupCommandOrder {
		listed[group] = map[string]bool{}
		for _, name := range names {
			if listed[group][name] {
				t.Errorf("groupCommandOrder[%q] lists %q twice", group, name)
			}
			listed[group][name] = true
		}
	}

	registered := map[string]map[string]bool{}
	for _, c := range rootCmd.Commands() {
		if c.GroupID == "" {
			continue
		}
		if registered[c.GroupID] == nil {
			registered[c.GroupID] = map[string]bool{}
		}
		registered[c.GroupID][c.Name()] = true

		if !listed[c.GroupID][c.Name()] {
			t.Errorf("command %q (group %q) is missing from groupCommandOrder — add it where it belongs in the group's workflow order",
				c.Name(), c.GroupID)
		}
	}

	for group, names := range groupCommandOrder {
		for _, name := range names {
			if !registered[group][name] {
				t.Errorf("groupCommandOrder[%q] lists %q, which is not a registered command in that group",
					group, name)
			}
		}
	}
}

// TestRootHelpPromisesOnlyWhatExists checks the root help's one sentence
// of what cyfr manages: there is no vault command, so the vault is reached
// by cyfr call, which takes a registered tool by name, as its own help
// says, and no other name.
func TestRootHelpPromisesOnlyWhatExists(t *testing.T) {
	if found, _, err := rootCmd.Find([]string{"vault"}); err == nil && found != rootCmd {
		t.Fatalf("a vault command exists; the root help's sentence names it as cyfr call's")
	}
	if strings.Contains(rootCmd.Long, "vault entries") {
		t.Errorf("the root help promises vault entries, which no command manages:\n%s", rootCmd.Long)
	}
	want := "and cyfr call to invoke a\nregistered MCP tool by name with a JSON object of arguments, the vault among\nthem."
	if !strings.Contains(rootCmd.Long, want) {
		t.Errorf("the root help does not point to cyfr call for the vault:\n%s", rootCmd.Long)
	}
	if found, _, err := rootCmd.Find([]string{"call"}); err != nil || found.Name() != "call" {
		t.Errorf("the root help points to cyfr call, which is not a command: %v", err)
	}
}

// TestProgramsTestHelpSaysWhatItAnswers checks cyfr programs test's help
// against what the test of a program that talks MCP answers: its status,
// how many tools it offers and what it says of itself, starting it only
// when it is not running; cyfr programs get is what lists the tools.
func TestProgramsTestHelpSaysWhatItAnswers(t *testing.T) {
	long := programsTestCmd.Long
	for _, want := range []string{
		"report its status, how many tools it offers and what it says of itself",
		"starting it when it is not running",
		"cyfr programs get lists its tools",
	} {
		if !strings.Contains(long, want) {
			t.Errorf("cyfr programs test's help does not say %q:\n%s", want, long)
		}
	}
	if strings.Contains(long, "start it again and report its tools") {
		t.Errorf("cyfr programs test's help promises a restart and its tools:\n%s", long)
	}
}
