// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package attested is what a Locus says of the VM that a person's programs run in
// (crates/prima/src/locus/attested.rs): the disk it has, by its own identity, the
// last checkpoint that was made with that disk, and which VM it is: the one that
// slept has its name still once it goes on, and every other that boots has one of
// its own. The keeper says it, and signs it with the key this Locus is known by
// (locushomes.Identity). A home goes on with a program that waited on that word
// alone: the role between the two carries it, and can make none.
//
// What is signed is a label and its fields, one on each line (macenvelope.Lines).
// It names the home, the athanor, this Locus, the start of the backends service
// that asked, the opening of the home that it asked for, and what that home drew
// for this one question, so that the word for one is never the word for another,
// nor for the same one later. contracts/vectors/locus_backends.json holds every
// statement to what other programs make.
package attested

import (
	"regexp"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const label = macenvelope.Domain + "/backends/vm"

var drawn = regexp.MustCompile(`^[0-9a-f]{32}$`)

// Drawn is whether text is 16 bytes in hexadecimal, as every wire here writes a
// disk's own identity, a VM's, and what a home draws for one question.
func Drawn(text string) bool { return drawn.MatchString(text) }

// VM is what is said of a person's VM that runs.
type VM struct {
	// Incarnation is which disk it has.
	Incarnation string
	// Checkpoint is the sequence of the last checkpoint that was made with that
	// disk, 0 before any. It only rises.
	Checkpoint uint64
	// ID is which VM it is. The keeper draws it as the VM boots, and it stays the
	// VM's own however often that sleeps.
	ID string
}

// Of is whom it is said of, and to: the athanor as the keeper names it, its home's
// id before its own (locushomes.In), what this Locus is called, the start of the
// backends service that asked, the opening of the home it asked for, and what that
// home drew for this question.
type Of struct {
	Athanor, Service, Boot string
	Generation             uint64
	Nonce                  string
}

var fields = []macenvelope.Field{
	{Name: "home", Type: macenvelope.String}, {Name: "athanor", Type: macenvelope.String},
	{Name: "disk_incarnation", Type: macenvelope.String}, {Name: "checkpoint_seq", Type: macenvelope.Integer},
	{Name: "vm_id", Type: macenvelope.String}, {Name: "service", Type: macenvelope.String},
	{Name: "boot", Type: macenvelope.String}, {Name: "generation", Type: macenvelope.Integer},
	{Name: "nonce", Type: macenvelope.String},
}

// Statement is what is signed of v, or the InvalidField of a field that no line
// carries.
func Statement(v VM, of Of) (string, error) {
	home, athanor := locushomes.Of(of.Athanor)
	return macenvelope.Lines(label, fields, macenvelope.Message{"home": home, "athanor": athanor,
		"disk_incarnation": v.Incarnation, "checkpoint_seq": v.Checkpoint, "vm_id": v.ID,
		"service": of.Service, "boot": of.Boot, "generation": of.Generation, "nonce": of.Nonce})
}
