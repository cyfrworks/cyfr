// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"crypto/rand"
	"encoding/base32"
	"errors"
	"fmt"
	"math"
	"regexp"
	"strings"
)

var label = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

// IsName is whether a home may have the hostname, which is written as a
// browser says it: in lower case, with no port and no dot at its end.
func IsName(host string) bool {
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

// DefaultUsers are those where nobody says otherwise: past every number that
// a Locus gives to what it runs, which is the machine's own user of that
// number too, and before those that systemd gives to services.
var DefaultUsers = Users{First: 50_000, Last: 59_999}

// The kernel has 32 bits for a user, of which the last two numbers are
// nobody's: one says that none is meant. Below the first are the machine's
// own.
const (
	firstUser = 1_000
	lastUser  = math.MaxUint32 - 2
)

// isNobodys is a number that some program takes for no user at all: nobody,
// and what of the last the first kernels had room for.
func isNobodys(id int) bool { return id == 65_534 || id == 65_535 }

// Check fails unless each number is a user's that a home may have. Another
// would be cut off to one that is somebody's, root's among them.
func (u Users) Check() error {
	if u.First < firstUser || u.Last <= u.First || int64(u.Last) > lastUser {
		return fmt.Errorf("the homes' users are from %d on, up to %d at the most, and not %d to %d", firstUser, int64(lastUser), u.First, u.Last)
	}
	return nil
}

// errNoUsers is of a node that has given every number it has.
var errNoUsers = errors.New("every user this node has for its homes is given")

// next is the two numbers, one after the other, that come after those whose
// first is last, and that neither a home has nor the machine: the lowest there
// are where none were given yet, and again once there are none after those. So
// it is as long as it can be before what a home that is gone has left anywhere
// is another's. It is the same two for as long as all of that is the same.
func (u Users) next(last int, given map[int]bool, known func(int) bool) (cyfrd, teller int, err error) {
	if err := u.Check(); err != nil {
		return 0, 0, err
	}
	free := func(id int) bool { return !given[id] && !isNobodys(id) && !known(id) }
	pairs, begins := (u.Last-u.First+1)/2, 0
	if last >= u.First && last < u.Last {
		begins = (last-u.First)/2 + 1
	}
	for i := range pairs {
		if first := u.First + 2*((begins+i)%pairs); free(first) && free(first+1) {
			return first, first + 1, nil
		}
	}
	return 0, 0, errNoUsers
}
