// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"errors"
	"net/netip"
	"slices"
	"strings"

	"golang.org/x/net/dns/dnsmessage"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// known is what a route's names are answered from: every name, by the
// island's resolver, or its hosts alone, by the guard itself, each with the
// addresses it was admitted with. A space reaches no IPv6 address, and is told
// of a host's all the same: one that has no other is a host it may name, and
// cannot reach. A query for one of those goes no
// further than the guard: a name may hold whatever its asker puts in it, and
// whoever runs its domain reads that.
type known struct {
	every bool
	hosts map[string][]netip.Addr
}

const (
	// maxQueryBytes is the largest query, and the largest DNS message over
	// UDP either way, as EDNS answers are sized; a larger answer comes
	// truncated, and the space asks again over TCP.
	maxQueryBytes = 4096
	// answerSeconds is how long an answer of the guard's own may be kept:
	// a host has the addresses it was admitted with for as long as its route
	// allows it.
	answerSeconds = 60
	// plainAnswerBytes is the longest answer over UDP to a query that says
	// of no longer one that it may come (RFC 1035 §4.2.1).
	plainAnswerBytes = 512
)

// knownOf is what r's reach knows.
func knownOf(r *route) known {
	if r.reach == ReachIsland || r.reach == ReachRole {
		return known{every: true}
	}
	hosts := map[string][]netip.Addr{}
	for _, h := range r.hosts {
		hosts[h.Name] = nil
		for _, a := range h.Addresses {
			if addr, err := netip.ParseAddr(a); err == nil {
				hosts[h.Name] = append(hosts[h.Name], addr)
			}
		}
	}
	return known{hosts: hosts}
}

// refusal is a name a query asked for that its asker does not reach, and why;
// the zero one is none.
type refusal struct{ name, reason string }

// answer is the answer to query, and the name it refuses: a host's addresses,
// nothing where it is asked for anything else, and NXDOMAIN for every other
// name, which a program reads at once as a name there is not (a refusal has
// some ask again until they give up). Over UDP it is no longer than the query
// takes, and says that it was cut short; over a stream it is whole. What is no
// query has no answer, nil.
func (k known) answer(query []byte, stream bool) (answer []byte, refused refusal) {
	var p dnsmessage.Parser
	asked, err := p.Start(query)
	if err != nil || asked.Response {
		return nil, refusal{}
	}
	header := dnsmessage.Header{ID: asked.ID, Response: true, OpCode: asked.OpCode,
		RecursionDesired: asked.RecursionDesired, RecursionAvailable: true}
	if asked.OpCode != 0 {
		header.RCode = dnsmessage.RCodeNotImplemented
		return packed(header, nil, nil, false), refusal{}
	}
	q, room, extended, err := questionOf(&p)
	if err != nil {
		header.RCode = dnsmessage.RCodeFormatError
		return packed(header, nil, nil, false), refusal{}
	}
	name := strings.ToLower(strings.TrimSuffix(q.Name.String(), "."))
	addresses, held := k.hosts[name]
	if !held {
		header.RCode, refused = dnsmessage.RCodeNameError, refusal{name, protocol.ReasonNotNamed}
	}
	addresses = slices.DeleteFunc(slices.Clone(addresses), func(a netip.Addr) bool {
		return q.Class != dnsmessage.ClassINET || q.Type != typeOf(a)
	})
	if held && q.Class == dnsmessage.ClassINET && q.Type == dnsmessage.TypeA && len(addresses) == 0 {
		refused = refusal{name, protocol.ReasonNoIPv4}
	}
	answer = packed(header, &q, addresses, extended)
	if !stream && len(answer) > room {
		header.Truncated = true
		answer = packed(header, &q, nil, extended)
	}
	return answer, refused
}

// questionOf is the one question p is at, how long an answer over UDP may be
// and whether the query is an extended one (EDNS, RFC 6891), whose answer is
// one too.
func questionOf(p *dnsmessage.Parser) (q dnsmessage.Question, room int, extended bool, err error) {
	if q, err = p.Question(); err != nil {
		return q, 0, false, err
	}
	if _, err := p.Question(); !errors.Is(err, dnsmessage.ErrSectionDone) {
		return q, 0, false, errors.New("more than one question")
	}
	if err := errors.Join(p.SkipAllAnswers(), p.SkipAllAuthorities()); err != nil {
		return q, 0, false, err
	}
	room = plainAnswerBytes
	for {
		h, err := p.AdditionalHeader()
		if errors.Is(err, dnsmessage.ErrSectionDone) {
			return q, room, extended, nil
		}
		if err != nil {
			return q, 0, false, err
		}
		if h.Type == dnsmessage.TypeOPT {
			extended, room = true, min(max(room, int(h.Class)), maxQueryBytes)
		}
		if err := p.SkipAdditional(); err != nil {
			return q, 0, false, err
		}
	}
}

// typeOf is the type of the record that has a.
func typeOf(a netip.Addr) dnsmessage.Type {
	if a.Is4() {
		return dnsmessage.TypeA
	}
	return dnsmessage.TypeAAAA
}

// packed is the message of header, the question it answers and its addresses,
// or nil for one that cannot be written.
func packed(header dnsmessage.Header, q *dnsmessage.Question, addresses []netip.Addr, extended bool) []byte {
	b := dnsmessage.NewBuilder(nil, header)
	b.EnableCompression()
	if q != nil {
		if b.StartQuestions() != nil || b.Question(*q) != nil || b.StartAnswers() != nil {
			return nil
		}
		for _, a := range addresses {
			h := dnsmessage.ResourceHeader{Name: q.Name, Class: dnsmessage.ClassINET, TTL: answerSeconds}
			var err error
			if a.Is4() {
				err = b.AResource(h, dnsmessage.AResource{A: a.As4()})
			} else {
				err = b.AAAAResource(h, dnsmessage.AAAAResource{AAAA: a.As16()})
			}
			if err != nil {
				return nil
			}
		}
	}
	if extended {
		var h dnsmessage.ResourceHeader
		if h.SetEDNS0(maxQueryBytes, header.RCode, false) != nil || b.StartAdditionals() != nil || b.OPTResource(h, dnsmessage.OPTResource{}) != nil {
			return nil
		}
	}
	message, err := b.Finish()
	if err != nil {
		return nil
	}
	return message
}
