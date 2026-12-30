// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package restored

import (
	"os"
	"regexp"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
)

const (
	self, other, x, z = "self", "other", "x", "z"
	last              = 7
)

// What each cell of the table in enterprise.md §4.7 says, of a home whose last opening that is
// known here is of last.
var (
	claims = map[string][]*replica.Claim{
		"this node":                            {{Owner: self, Generation: last}, {Owner: self, Generation: 12, Open: true}},
		"this node, and offers it to X":        {{Owner: self, Generation: last, OfferedTo: x}, {Owner: self, Generation: 12, OfferedTo: x}},
		"this node, by an opening from before": {{Owner: self, Generation: last - 1}},
		"X, by an opening from before":         {{Owner: x, Generation: last - 1}},
		"X":                                    {{Owner: x, Generation: 13}},
		"X, or a node after it":                {{Owner: x, Generation: 13}, {Owner: z, Generation: 40}, {Owner: other, Generation: 40}, {Owner: x, Generation: 13, OfferedTo: z}},
		"nobody":                               {nil, {Owner: self, Generation: 12, Retired: true}, {Owner: x, Generation: 13, Retired: true}},
		"there is none":                        {nil},
		"it is removed":                        {{Owner: self, Generation: 12, Retired: true}, {Owner: x, Generation: 13, Retired: true}},
		"the other node":                       {{Owner: other, Generation: last}, {Owner: other, Generation: 13, OfferedTo: x}, {Owner: other, Generation: 13, Standby: x}},
		"the other node, and offers it to this one":    {{Owner: other, Generation: last, OfferedTo: self}, {Owner: other, Generation: 13, OfferedTo: self}},
		"the other node, for which this one stands by": {{Owner: other, Generation: last, Standby: self}, {Owner: other, Generation: 13, Standby: self, Open: true}},
	}
	signatures = map[string][]identity.Handover{
		// One from before the last opening is of an earlier stay.
		"nobody":  {{}, {To: x, Opening: last - 1}},
		"X":       {{To: x, Opening: last}, {To: x, Opening: 12}},
		"another": {{To: z, Opening: last}, {To: z, Opening: 12}, {To: other, Opening: last}, {To: other, Opening: 12}},
	}
	rows = map[string]Was{"was here": Had, "was to come": Came, "was stood by for": Stood, "was here alone": Alone}
	is   = map[string]What{
		"this node's": Ours, "X's": Theirs, "offered to X": Offered, "another's by the claim alone": Elsewhere, "not to be told": Unclear, "coming here": Coming, "stood by for": Stands,
	}
)

// The document's table is what is decided: each line of it is tried, with all that each of its
// cells may be.
func TestAHomeIsWhatTheTableSays(t *testing.T) {
	text, err := os.ReadFile("../../../architecture/modules/enterprise.md")
	if err != nil {
		t.Fatal(err)
	}
	lines := regexp.MustCompile(`(?m)^\| (\d+) \| ([^|]+) \| ([^|]+) \| ([^|]+) \| ([^|]+) \|$`).FindAllStringSubmatch(string(text), -1)
	if len(lines) != 16 {
		t.Fatalf("the table has %d lines", len(lines))
	}
	said, tried := map[string]bool{}, map[string]int{}
	for _, line := range lines {
		what, known := is[line[5]]
		if !known {
			t.Errorf("line %s: nothing is %q", line[1], line[5])
		}
		said[line[5]] = true
		// The first cell has commas of its own.
		for _, named := range cells(claims, line[2]) {
			for _, signed := range strings.Split(line[3], ", ") {
				for _, was := range strings.Split(line[4], ", ") {
					row, isRow := rows[was]
					all, isClaim := claims[named]
					by, isSigned := signatures[signed]
					if !isRow || !isClaim || !isSigned {
						t.Fatalf("line %s: nothing is known of %q, %q and %q", line[1], named, signed, was)
					}
					for _, claim := range all {
						for _, over := range by {
							if of(line[1], claim, over) {
								tried[line[1]]++
								got := Of(self, row, other, last, claim, over)
								if got.What != what || got.Why == "" {
									t.Errorf("line %s: of %+v, signed %+v, it is %d, and not %d: %s", line[1], claim, over, got.What, what, got.Why)
								}
								if (what == Theirs || what == Offered) && (got.Node != over.To || got.Opening != over.Opening) {
									t.Errorf("line %s: it is %+v, and was signed over as %+v", line[1], got, over)
								}
							}
						}
					}
				}
			}
		}
		if tried[line[1]] == 0 {
			t.Errorf("line %s is not tried", line[1])
		}
	}
	if len(said) != len(is) {
		t.Errorf("the table says %d of the %d things that a home may be", len(said), len(is))
	}
}

// cells are what a cell of the claim says, each of which has commas itself.
func cells(known map[string][]*replica.Claim, cell string) (all []string) {
	for _, part := range strings.Split(cell, "; ") {
		if known[part] != nil {
			all = append(all, part)
			continue
		}
		all = append(all, strings.Split(part, ", ")...)
	}
	return all
}

// of is whether the claim and the signature are of one history: what is signed after an opening
// is signed once the claim offers the home, or names another by a later one.
func of(line string, claim *replica.Claim, over identity.Handover) bool {
	switch {
	case claim == nil || over.Opening < last:
		return true
	case line == "3":
		return over.Opening <= claim.Generation
	case line == "8":
		return over.Opening < claim.Generation
	case line == "7" && over.To != "":
		return over.Opening >= claim.Generation
	}
	return true
}

// A claim that names this node, by an opening that is no later than the one after which this node
// signed the home over, was put back, or the home was given back since: which is not known.
func TestAClaimFromBeforeWhatWasSignedSaysNothing(t *testing.T) {
	for _, generation := range []int64{last, 11, 12} {
		if is := Of(self, Had, other, last, &replica.Claim{Owner: self, Generation: generation}, identity.Handover{To: x, Opening: 12}); is.What != Unclear || !strings.Contains(is.Why, "after opening 12") {
			t.Errorf("by opening %d it is %+v", generation, is)
		}
	}
	if is := Of(self, Had, other, last, &replica.Claim{Owner: self, Generation: 13}, identity.Handover{To: x, Opening: 12}); is.What != Ours {
		t.Errorf("once it was open here again it is %+v", is)
	}
	// Nor does one that names another by no later opening.
	if is := Of(self, Had, other, last, &replica.Claim{Owner: x, Generation: 12}, identity.Handover{To: x, Opening: 12}); is.What == Theirs {
		t.Errorf("it is %+v", is)
	}
}

// The home was here, went to the other node, and is offered back by that one. What this node signed as
// it left says that it is the other's, and is older than the offer: it comes here. An offer that is no
// later than that was put back, and has the home come here no more.
func TestAHomeThatIsOfferedBackComesWhateverWasSignedBefore(t *testing.T) {
	signed := identity.Handover{To: other, Opening: 12}
	for generation, want := range map[int64]What{13: Coming, 40: Coming, 12: Elsewhere, 11: Elsewhere} {
		if is := Of(self, Came, other, last, &replica.Claim{Owner: other, Generation: generation, OfferedTo: self}, signed); is.What != want {
			t.Errorf("offered by opening %d it is %+v", generation, is)
		}
	}
	// It is the other's still for whoever is not to have it back.
	for _, was := range []Was{Had, Stood} {
		if is := Of(self, was, other, last, &replica.Claim{Owner: other, Generation: 13, OfferedTo: self}, signed); is.What != Theirs {
			t.Errorf("of a home that was as %d it is %+v", was, is)
		}
	}
	if is := Of(self, Came, other, last, &replica.Claim{Owner: other, Generation: 13}, signed); is.What != Theirs {
		t.Errorf("not offered it is %+v", is)
	}
}
