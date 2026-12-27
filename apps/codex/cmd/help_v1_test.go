// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"strings"
	"testing"
)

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
