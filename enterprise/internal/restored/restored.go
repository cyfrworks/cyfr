// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package restored says what a home is by now that hostd.db says something of which is from
// before it was put back: that it was on its way to another node, or to this one, or that a
// node stood by for it. What became of that since is not known here, and nothing is done by it.
// Two things say it that no restore of this machine puts back: the home's claim, and what this
// node itself signed beside that as it handed the home over. The claim alone says who may open
// the home, and is written by whoever has the object storage's key. So nothing of a home is
// deleted here, or given to another node, by the claim alone.
//
// enterprise.md §4.7 has this as a table, a line for each case, and what is done by it.
package restored

import (
	"fmt"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
)

// Was is what the row was: all that is taken from it, but for the other node's name.
type Was int

const (
	// Had is of a home that this node had: it was to go to the other, or the other stood by
	// for it.
	Had Was = iota
	// Came is of one that was to come here from the other, and Stood of one that this node
	// stood by for.
	Came
	Stood
)

// What is what a home is by now.
type What int

const (
	// Unclear is none of the others: nothing is done before the operator says so.
	Unclear What = iota
	// Ours is this node's, which handed it to nobody.
	Ours
	// Theirs is another's: this node signed it over to Node, after Opening. Who has it since
	// may be another by now.
	Theirs
	// Offered is this node's by its claim still, which offers it to Node, and this node signed
	// it over to that one: it is to be told.
	Offered
	// Coming is of a home that was to come here, and does: its claim offers it to this node,
	// or names this one.
	Coming
	// Stands is of one that this node stands by for, by its claim.
	Stands
	// Elsewhere is another's by its claim, or nobody's, and this node signed nothing.
	Elsewhere
)

// Is is what a home is.
type Is struct {
	What What
	// Node is the one that Theirs and Offered are of, and else the one that the claim names,
	// if it does.
	Node string
	// Opening is the last that the home had here, of Theirs and Offered.
	Opening int64
	// Why is what the claim says, and what this node signed, in words.
	Why string
}

// Of is what the home is for the node self. other is the other node of the row, and last the
// last opening of the home that is known here. claim is nil where there is none, and signed is
// nothing where this node signed the home over to nobody, or has had it since.
func Of(self string, was Was, other string, last int64, claim *replica.Claim, signed identity.Handover) Is {
	is := Is{Why: says(self, claim, signed)}
	if claim != nil {
		is.Node = claim.Owner
	}
	// What it signed before the last opening that is known here is of an earlier stay.
	over := signed.To != "" && signed.Opening >= last
	to := func(what What) Is {
		is.What, is.Node, is.Opening = what, signed.To, signed.Opening
		return is
	}
	switch {
	case claim == nil || claim.Retired:
		if was != Had {
			is.What = Elsewhere
		}
	case claim.Owner == self && claim.OfferedTo != "":
		if over && signed.To == claim.OfferedTo && signed.Opening <= claim.Generation {
			return to(Offered)
		}
	case claim.Owner == self:
		switch {
		case claim.Generation < last || over && signed.Opening >= claim.Generation:
			// The claim is from before what this node knows, or signed itself.
		case was == Had:
			is.What = Ours
		case was == Came:
			is.What = Coming
		}
	case over && claim.Generation > signed.Opening:
		return to(Theirs)
	case was == Came && claim.Owner == other && claim.OfferedTo == self:
		is.What = Coming
	case was != Came && claim.Generation < last:
	case was == Stood && claim.Owner == other && claim.OfferedTo == "" && claim.Standby == self:
		is.What = Stands
	default:
		is.What = Elsewhere
	}
	return is
}

func says(self string, claim *replica.Claim, signed identity.Handover) string {
	named := func(node string) string {
		if node == self {
			return "this node"
		}
		return "the node " + node
	}
	is := ""
	switch {
	case claim == nil:
		is = "there is no claim of the home"
	case claim.Retired:
		is = "the home is removed by its claim"
	default:
		is = fmt.Sprintf("the home's claim names %s, by opening %d", named(claim.Owner), claim.Generation)
		if claim.OfferedTo != "" {
			is += ", and offers the home to " + named(claim.OfferedTo)
		}
	}
	if signed.To == "" {
		return is + ", and this node has signed it over to nobody"
	}
	return is + fmt.Sprintf(", and this node signed it over to %s after opening %d", named(signed.To), signed.Opening)
}
