// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"regexp"
)

// Claim is whose a home is that is kept in the storage, as the home itself
// writes it (contracts/vectors/replica_wire.json has what each member is). Its
// members are in the order in which canonical JSON has them.
type Claim struct {
	At         *Place `json:"at,omitempty"`
	Base       *Base  `json:"base,omitempty"`
	Fresh      bool   `json:"fresh,omitempty"`
	Generation int64  `json:"generation"`
	Home       string `json:"home"`
	OfferedTo  string `json:"offered_to,omitempty"`
	Open       bool   `json:"open"`
	Owner      string `json:"owner"`
	Retired    bool   `json:"retired"`
	Runs       []Run  `json:"runs"`
	Standby    string `json:"standby,omitempty"`
	Write      string `json:"write"`
}

// Place is how much of the home's log the storage has.
type Place struct {
	Bytes      int64  `json:"bytes"`
	Chain      string `json:"chain"`
	Fence      int64  `json:"fence"`
	Generation int64  `json:"generation"`
	Seq        int64  `json:"seq"`
}

// Base is the whole copy that the log goes on from.
type Base struct {
	Bytes  int64  `json:"bytes"`
	Chain  string `json:"chain"`
	MadeAt int64  `json:"made_at"`
	Pieces string `json:"pieces"`
	Seq    int64  `json:"seq"`
}

// Run is what one opening wrote of the log.
type Run struct {
	From       int64 `json:"from"`
	Generation int64 `json:"generation"`
	To         int64 `json:"to"`
}

// ErrNoClaim is of what is at a home's claim and is none.
var ErrNoClaim = errors.New("what the object storage has for the home's claim is none")

var errClaimTooLarge = errors.New("the home's replication claim is too large")

const mostClaim = 64 << 10
const mostSafe = 1<<53 - 1

var (
	isDigest = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
	// isName is what a node or a write is called by: what every reader spells in
	// the same way.
	isName = regexp.MustCompile(`^[0-9A-Za-z-]{1,64}$`)
)

var isHome = regexp.MustCompile(`^[a-z2-7]{16}$`)

// IsHome is whether the text is written as a home's id is: 16 characters, each
// a letter in lower case or a digit from 2 to 7.
func IsHome(text string) bool { return isHome.MatchString(text) }

// ReadClaim reads a claim, which is written in one form alone.
func ReadClaim(text []byte) (c Claim, err error) {
	if len(text) > mostClaim || json.Unmarshal(text, &c) != nil {
		return Claim{}, ErrNoClaim
	}
	if again, err := c.text(); err != nil || !bytes.Equal(again, text) {
		return Claim{}, ErrNoClaim
	}
	return c, nil
}

func (c Claim) text() ([]byte, error) {
	if !c.whole() {
		return nil, ErrNoClaim
	}
	var text bytes.Buffer
	into := json.NewEncoder(&text)
	into.SetEscapeHTML(false)
	if err := into.Encode(c); err != nil {
		return nil, err
	}
	body := bytes.TrimSuffix(text.Bytes(), []byte("\n"))
	if len(body) > mostClaim {
		return nil, errClaimTooLarge
	}
	return body, nil
}

// whole is whether what the claim says is what one can come to: the log goes
// on from the copy to where it is, each opening's after the one before.
func (c Claim) whole() bool {
	numbers := []int64{c.Generation}
	last, by := int64(0), int64(0)
	if c.Base != nil {
		last = c.Base.Seq
		numbers = append(numbers, c.Base.Bytes, c.Base.MadeAt, c.Base.Seq)
		if !isDigest.MatchString(c.Base.Chain) || !isDigest.MatchString(c.Base.Pieces) {
			return false
		}
	}
	for _, run := range c.Runs {
		numbers = append(numbers, run.From, run.Generation, run.To)
		// Without a copy the log begins wherever the one before ended.
		if begins := run.From == last+1 || last == 0 && c.Base == nil; !begins || run.To < run.From || run.Generation <= by {
			return false
		}
		last, by = run.To, run.Generation
	}
	if c.At == nil {
		if len(c.Runs) > 0 || c.Base != nil {
			return false
		}
	} else {
		numbers = append(numbers, c.At.Bytes, c.At.Fence, c.At.Generation, c.At.Seq)
		if c.Fresh || c.At.Seq != last || c.At.Generation > c.Generation || c.At.Generation < 1 || !isDigest.MatchString(c.At.Chain) {
			return false
		}
	}
	for _, number := range numbers {
		if number < 0 || number > mostSafe {
			return false
		}
	}
	for _, name := range []string{c.OfferedTo, c.Standby} {
		if name != "" && !isName.MatchString(name) {
			return false
		}
	}
	return IsHome(c.Home) && isName.MatchString(c.Write) && isName.MatchString(c.Owner) && c.Generation >= 1 && c.Runs != nil && by <= c.Generation
}

// anew is the claim as its owner writes it again: no version of it is one that
// was there before, and whatever the owner wrote in the place of an earlier one is
// not done any more. All else is as it was: only an opening has another
// generation, and only the home itself says that all it had was acknowledged, by
// a claim that is not open.
func (c Claim) anew() Claim {
	var random [16]byte
	_, _ = rand.Read(random[:])
	c.Write = hex.EncodeToString(random[:])
	return c
}

// removed is the claim of a home that is this node's and is no more, for its
// owner to write: nobody opens the home by it, this node among them.
func (c Claim) removed() Claim {
	c = c.anew()
	c.Retired, c.Open = true, false
	return c
}

// offered is the claim of a home that its owner hands to the node to, which
// alone opens it from then on: not the owner either.
func (c Claim) offered(to string) Claim {
	c = c.anew()
	c.OfferedTo = to
	return c
}

func bodyOf(text []byte) Body {
	of := sha256.Sum256(text)
	return Body{bytes.NewReader(text), int64(len(text)), hex.EncodeToString(of[:])}
}
