// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"crypto/sha256"
	"fmt"

	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// What one home may hold here, however long it goes on and whatever it sends.
// Each bound is the home's own, so one that reaches it is refused, or loses what
// it had first, and no other home is. Beside them, what a home's requests hold,
// with whatever they leave running, is bounded by its share of the role's room
// for them (listener.Held), what it is answered by its share of the answering
// count, and what its programs wrote by the role's unread bound, past which the
// home that holds most drops first (buffers).
const (
	// maxKept is the most bytes the definitions of a home's owners hold
	// together, each as owner.weigh has it: some thousands of programs of a few
	// kilobytes. A sync past it is refused unavailable, which CYFR takes as not
	// just now, with what the owner had before left as it was.
	maxKept = 32 << 20
	// maxSpent is how many of the lifetimes that are over the home is held to
	// (spent).
	maxSpent = 65_536
	// maxHomeNonces is the most live nonces of a home, over all its owner
	// versions, each of which has at most lb.MaxNonces: some thousand messages
	// a second for as long as a nonce is kept.
	maxHomeNonces = 8 * lb.MaxNonces
	// maxHomes is how many kept homes the table knows of at once. Past it the
	// ones nobody is in and nothing changes are forgotten together, as all are
	// when the home is known here no more: the keeper, whose records are the
	// authority, is asked again of one that is named again.
	maxHomes = 8_192
	// maxProgramHomes is how many kept homes a status adds up for one program.
	// Past it those are forgotten that no session of its owner's is in.
	maxProgramHomes = 4 * lb.MaxSessions
	// maxCrashKeys is how many session keys of one owner's have crashes counted
	// against them at once. Past it the ones whose crashes have passed out of
	// the window are forgotten, and with none of those all are: a key that had
	// failed may then be tried again.
	maxCrashKeys = 32
)

// What the owner of a home holds beside the text of its definition: of itself
// and its records, of each program and what is told of it, and of each text, a
// variable's twice.
const (
	ownerBytes   = 4 << 10
	programBytes = 1 << 10
	textBytes    = 48
)

// weigh is what own's definition holds, its environment among it.
func (own *owner) weigh() int64 {
	n := ownerBytes + len(own.athanor) + len(own.server)
	texts := func(of []string) {
		for _, text := range of {
			n += textBytes + len(text)
		}
	}
	for _, p := range own.programs {
		n += programBytes + len(p.Name) + len(p.Command)
		texts(p.EnvNames)
		texts(p.Hosts)
		for name, value := range own.env[p.Name] {
			n += 2*textBytes + len(name) + len(value)
		}
	}
	return int64(n + textBytes*len(own.secrets))
}

// spent are the lifetimes of a home that are over and hold nothing, so that an
// open of one said again starts nothing: the last maxSpent of them, each by the
// digest of what it is, whatever its names' lengths. The records of a boot grow
// by one for each lifetime, and a boot may last for months, so no lifetime is
// refused for want of one: the oldest is let go of instead. An open of that one
// said again would start its program again. It would have to be signed anew,
// since its nonce is taken once, after its home had closed or ended maxSpent
// lifetimes more, where CYFR says an open again within minutes.
type spent struct {
	of    map[[sha256.Size]byte]struct{}
	order [][sha256.Size]byte // a ring once it holds maxSpent, the oldest at next
	next  int
}

func (k lifeKey) digest() [sha256.Size]byte {
	return sha256.Sum256(fmt.Appendf(nil, "%q %q %q %q %q %q %d %d %q", k.gate.athanor, k.gate.server, k.gate.program,
		k.gate.homeID, k.gate.key, k.gate.mode, k.v.g, k.v.e, k.lifetime))
}

func (s *spent) has(k lifeKey) bool {
	_, over := s.of[k.digest()]
	return over
}

func (s *spent) add(k lifeKey) {
	d := k.digest()
	if _, over := s.of[d]; over {
		return
	}
	if len(s.order) < maxSpent {
		s.order = append(s.order, d)
	} else {
		delete(s.of, s.order[s.next])
		s.order[s.next] = d
		s.next = (s.next + 1) % maxSpent
	}
	s.of[d] = struct{}{}
}
