// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package attested is what a Locus says of the VM that a person's programs run in
// (crates/prima/src/locus/attested.rs): the disk it has, by its own identity, the
// last checkpoint that was made of that disk's VM, and whether the VM that runs
// now is that one, gone on, or another that booted since. The keeper says it, and
// signs it with the key this Locus is known by (locushomes.Identity). A home goes
// on with a program that waited on that word alone: the role between the two
// carries it, and can make none.
//
// What is signed is a label and its fields, one on each line (macenvelope.Lines).
// It names the home, the athanor, this Locus, the start of the backends service
// that asked, and the opening of the home that it asked for, so that the word for
// one is never the word for another. contracts/vectors/locus_backends.json holds
// every statement to what other programs make.
package attested

import (
	"regexp"
	"strconv"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const label = macenvelope.Domain + "/backends/vm"

// incarnation is a disk's own identity: 16 bytes in hexadecimal.
var incarnation = regexp.MustCompile(`^[0-9a-f]{32}$`)

// Incarnation is whether text is a disk's identity as every wire here writes one.
func Incarnation(text string) bool { return incarnation.MatchString(text) }

// VM is what is said of a person's VM that runs.
type VM struct {
	// Incarnation is which disk it has.
	Incarnation string
	// Checkpoint is the sequence of the last checkpoint that was made with that
	// disk, 0 before any. It only rises.
	Checkpoint uint64
	// Resumed is whether that checkpoint is of the very VM that runs now, which went
	// on from it or past it. It is false of one that booted since, and before any.
	Resumed bool
}

// Of is whom it is said of and to: the athanor as this Locus calls it, its home
// before it, by the Locus called Service, to the start Boot of its backends
// service, for the opening Generation of the home.
type Of struct {
	Athanor, Service, Boot string
	Generation             uint64
}

var fields = []macenvelope.Field{
	{Name: "home", Type: macenvelope.String}, {Name: "athanor", Type: macenvelope.String},
	{Name: "disk_incarnation", Type: macenvelope.String}, {Name: "checkpoint_seq", Type: macenvelope.Integer},
	{Name: "resumed", Type: macenvelope.String}, {Name: "service", Type: macenvelope.String},
	{Name: "boot", Type: macenvelope.String}, {Name: "generation", Type: macenvelope.Integer},
}

// Statement is what is signed of v, or the InvalidField of a field that no line
// carries.
func Statement(v VM, of Of) (string, error) {
	home, athanor := locushomes.Of(of.Athanor)
	return macenvelope.Lines(label, fields, macenvelope.Message{"home": home, "athanor": athanor,
		"disk_incarnation": v.Incarnation, "checkpoint_seq": v.Checkpoint, "resumed": strconv.FormatBool(v.Resumed),
		"service": of.Service, "boot": of.Boot, "generation": of.Generation})
}
