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
	"strconv"
	"strings"
)

var (
	label = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)
	// number is a label that a browser reads as a number, and a name that ends
	// with one as an address.
	number = regexp.MustCompile(`^([0-9]+|0x[0-9a-f]*)$`)
	isID   = regexp.MustCompile(`^[a-z2-7]{16}$`)
)

// IsID is whether the text is written as a home's id is: 16 characters, each
// a letter in lower case or a digit from 2 to 7.
func IsID(text string) bool { return isID.MatchString(text) }

// IsName is whether the text is written as a hostname is, as a browser says
// it: in lower case, with no port and no dot at its end.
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

// NewName fails unless a new home may have the hostname, and says which rule
// it breaks. It is one that others reach the machine by and a certificate is
// made for: written as a name, of two parts or more, which is no address of
// a machine and neither localhost nor under it.
func NewName(host string) error {
	last := host[strings.LastIndex(host, ".")+1:]
	switch {
	case host == "":
		return errors.New("a home's name is not empty")
	case host != strings.ToLower(host):
		return fmt.Errorf("a home's name is in lower case, and %q is not", host)
	case !IsName(host):
		return fmt.Errorf("a home's name is of letters, digits and hyphens between its dots, 63 of them at the most and 253 in all, and %q is not", host)
	case number.MatchString(last):
		return fmt.Errorf("a home's name is no IP address, nor ends with a number as one does, and %q does", host)
	case host == "localhost" || last == "localhost":
		return fmt.Errorf("a home's name is neither localhost nor under it, which is this machine to itself alone, and %q is", host)
	case !strings.Contains(host, "."):
		return fmt.Errorf("a home's name has a dot in it, as home.example has, and %q has none", host)
	}
	return nil
}

// mostAddress is the most bytes an account directory's address spans.
const mostAddress = 2048

// segment is one part of a path: RFC 3986's pchars, one at the least.
var segment = regexp.MustCompile(`^([A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-Fa-f]{2})+$`)

// IsDirectory is whether the text is an account directory's address, as a
// home reads the one it is told (crates/prima, an identity's Address): http://
// or https://, a host name in lower case, its port where that is not the
// scheme's own, and a path that ends with no slash. It names no user, and has
// no query and no fragment, so nothing in it is a secret.
func IsDirectory(text string) bool {
	scheme, after, found := strings.Cut(text, "://")
	usual := map[string]string{"http": "80", "https": "443"}[scheme]
	if !found || usual == "" || len(text) > mostAddress {
		return false
	}
	authority, path := after, ""
	if at := strings.Index(after, "/"); at >= 0 {
		authority, path = after[:at], after[at:]
	}
	host, port, named := strings.Cut(authority, ":")
	if named {
		number, err := strconv.ParseUint(port, 10, 16)
		if err != nil || strconv.FormatUint(number, 10) != port || port == usual {
			return false
		}
	}
	if !IsName(host) {
		return false
	}
	for i, part := range strings.Split(path, "/") {
		if i > 0 && !segment.MatchString(part) {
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

// locusUsers are those that a Locus gives to what it runs, from its own services'
// to the last person's disk (contracts/vectors/locus_roles.json), and what lies
// between them. A home's process that ran as one could end or read what the Locus
// runs as it, and open what is kept as it.
var locusUsers = Users{First: 10_001, Last: 49_999}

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
	if u.First <= locusUsers.Last && u.Last >= locusUsers.First {
		return fmt.Errorf("the homes' users are none of %d to %d, which a Locus gives to what it runs, and not %d to %d",
			locusUsers.First, locusUsers.Last, u.First, u.Last)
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
