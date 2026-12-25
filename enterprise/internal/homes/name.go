// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"crypto/rand"
	"encoding/base32"
	"errors"
	"regexp"
	"strings"
)

var label = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

// isName is whether a home may have the hostname, which is written as a
// browser says it: in lower case, with no port and no dot at its end.
func isName(host string) bool {
	if len(host) > 253 {
		return false
	}
	for one := range strings.SplitSeq(host, ".") {
		if !label.MatchString(one) {
			return false
		}
	}
	return true
}

// newID draws the id of a new home: 16 characters of lower-case base32.
func newID() string {
	var drawn [10]byte
	_, _ = rand.Read(drawn[:]) // It never fails.
	return strings.ToLower(base32.StdEncoding.EncodeToString(drawn[:]))
}

// Users are the numbers a node gives its homes for their users: First to
// Last, two for each home. Nothing else on the machine may run as one.
type Users struct{ First, Last int }

// errNoUsers is of a node that has given every number it has.
var errNoUsers = errors.New("every user this node has for its homes is given")

// next is the lowest two numbers, one after the other, that neither a home
// has nor the machine. It is the same two for as long as those are the same.
func (u Users) next(given map[int]bool, known func(int) bool) (cyfrd, teller int, err error) {
	for first := u.First; first < u.Last; first += 2 {
		if !given[first] && !given[first+1] && !known(first) && !known(first+1) {
			return first, first + 1, nil
		}
	}
	return 0, 0, errNoUsers
}
