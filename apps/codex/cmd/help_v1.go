// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import "github.com/cyfr/codex/internal/ops"

// groupCommandOrder defines the display order within each help group.
// Every registered command must appear in its group.
var groupCommandOrder = map[string][]string{
	"server":   {"setup", "up", "access", "down", "update", "backup", "restore", "uninstall", "apparmor-profile"},
	"identity": {"whoami", "status", "athanor"},
	"entries": {
		"new", "build", "search", "list", "inspect", "pull",
		"run", "fork", "remove", "schedule",
	},
	"security": {"key", "webhook"},
	"admin": {
		"log", "decision", "retention", "aqua", "programs", "connections", "registry",
		"notify", "context", "call",
	},
}

// groupWords are the words the help group id says first, each a sentence of
// Prima.Glossary's (ops.Glossary): a person meets them here before any
// command that uses them.
func groupWords(id string) []string {
	if id != "entries" {
		return nil
	}
	var words []string
	for _, word := range []string{"compendium", "entry", "reagent", "tincture"} {
		words = append(words, ops.Glossary[word])
	}
	return words
}
