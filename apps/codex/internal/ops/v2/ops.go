// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

// Package ops names the operations a terminal may call, one generated file
// for each family of the catalog that has any.
package ops

import "slices"

// Operation is one operation of the catalog, as a terminal offers it.
type Operation struct {
	Name    string
	Title   string
	Summary string
	// Replay is what to do when an answer is lost: "safe" asks again,
	// "keyed" asks again under the same key, and "never" does neither.
	Replay string
	// Confirm names the argument a person types to confirm what cannot be
	// undone, and is empty for everything else.
	Confirm   string
	Arguments []Argument
}

// Argument is one argument of an operation.
type Argument struct {
	Name string
	// Kind is "text", "choice", "integer", "boolean", "list" or "json".
	Kind     string
	Required bool
	Label    string
	Choices  []string
}

var operations []Operation

// All answers every operation, by name.
func All() []Operation {
	return slices.SortedFunc(slices.Values(operations), func(a, b Operation) int {
		if a.Name < b.Name {
			return -1
		}
		return 1
	})
}

func add(name, title, summary, replay, confirm string, arguments ...Argument) {
	operations = append(operations, Operation{name, title, summary, replay, confirm, arguments})
}

func argument(name, kind string, required bool, label string, choices ...string) Argument {
	return Argument{name, kind, required, label, choices}
}
