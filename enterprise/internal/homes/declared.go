// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// Of a restore, as contracts/vectors/restore_barrier.json has it for whoever
// spells any of it: the variable that says one is under way, and what is
// written of the homes whose own was declared.
const (
	RestoreBar     = "CYFR_RESTORE_INCOMPLETE"
	declaredPrefix = "CYFR_RESTORE_ID="
	countPrefix    = "CYFR_RESTORE_DECLARED="
)

var restoreID = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

// ReadDeclared reads what says whose restore was declared: a line for each,
// and one last with how many they are. Other lines may be among them.
func ReadDeclared(said string) ([]Declared, error) {
	var declared []Declared
	seen, count, counted := map[string]bool{}, 0, false
	for line := range strings.SplitSeq(said, "\n") {
		line = strings.TrimSuffix(line, "\r")
		if text, is := strings.CutPrefix(line, countPrefix); is {
			number, err := strconv.ParseUint(text, 10, 31)
			if err != nil || counted || strconv.FormatUint(number, 10) != text {
				return nil, errors.New("a restore was declared for no number of homes, or for two")
			}
			count, counted = int(number), true
			continue
		}
		text, is := strings.CutPrefix(line, declaredPrefix)
		if !is {
			continue
		}
		home, restore, _ := strings.Cut(text, ":")
		if counted || !restoreID.MatchString(home) || !restoreID.MatchString(restore) || seen[home] {
			return nil, errors.New("a restore was declared of no home, twice, or too late")
		}
		seen[home] = true
		declared = append(declared, Declared{home, restore})
	}
	if !counted {
		return nil, errors.New("it is not said for how many homes a restore was declared")
	}
	if count != len(declared) {
		return nil, fmt.Errorf("the restores of %d homes were declared, and of %d it is said", len(declared), count)
	}
	return declared, nil
}

// WriteDeclared is what says whose restore was declared, and that this is
// all there was to declare.
func WriteDeclared(declared []Declared) string {
	return fmt.Sprintf("%s%s%d\n", WriteDeclaredSoFar(declared), countPrefix, len(declared))
}

// WriteDeclaredSoFar is what says it of those before one that was not, which
// whoever reads it takes for no restore.
func WriteDeclaredSoFar(declared []Declared) string {
	var said strings.Builder
	for _, one := range declared {
		fmt.Fprintf(&said, "%s%s:%s\n", declaredPrefix, one.Home, one.Restore)
	}
	return said.String()
}
