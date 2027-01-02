// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package drivers is the brain drivers CYFR ships, from the one
// declaration of them (drivers.json, whose comment says what each member
// is). Each driver reads its own by the name it runs under, the image
// links the ones that share a program (links), and the home holds its own
// list of them to the same file (crates/opus/src/core/program.rs).
package drivers

import (
	"bytes"
	_ "embed"
	"encoding/json"
)

//go:embed drivers.json
var declared []byte

// Driver is one shipped driver.
type Driver struct {
	Driver  string `json:"driver"`
	Binary  string `json:"binary"`
	Name    string `json:"name"`
	Title   string `json:"title"`
	Program string `json:"program"`
	SignIn  string `json:"sign_in"`
	Packs   bool   `json:"packs"`
	Beside  string `json:"beside"`
	Tools   Tools  `json:"tools"`
	Keys    Keys   `json:"keys"`
}

// Keys are the providers a program asks with a key that never reaches it, and
// the variables its driver sets to have it do so.
type Keys struct {
	Providers []string `json:"providers"`
	Sets      []string `json:"sets"`
}

// Tools are what a program takes of a turn's tools beyond the wire's own
// bounds, each zero for no bound.
type Tools struct {
	MaxDescription int `json:"max_description"`
}

var all = read()

func read() []Driver {
	var file struct {
		Comment string   `json:"comment"`
		Drivers []Driver `json:"drivers"`
	}
	decoder := json.NewDecoder(bytes.NewReader(declared))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&file); err != nil {
		panic("drivers.json: " + err.Error())
	}
	return file.Drivers
}

// All are the shipped drivers, in the order CYFR lists them.
func All() []Driver { return append([]Driver{}, all...) }

// Named is the driver `word` names. A name of none is a driver built with
// no declaration, which must not run.
func Named(word string) Driver {
	for _, d := range all {
		if d.Driver == word {
			return d
		}
	}
	panic("drivers.json declares no " + word)
}
