// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"bytes"
	"encoding/json"
	"regexp"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
)

// What a home and this node say to each other, as contracts/vectors/place_wire.json
// has it.
const (
	// version is the wire's, which every question and every answer says.
	version = "cyfr-place/v1"
	// mostAsked is the longest that a question is.
	mostAsked = 1024
	// answersWithin is how long it takes at the most before it is answered, and
	// writesWithin how much longer a home has to read that.
	answersWithin = 10 * time.Second
	writesWithin  = time.Second
	// mostProcessors is how many a home may ask for at the most.
	mostProcessors = 1024
)

// isHandle is what a home calls what it asks a place for, which says nothing to
// anybody but the home.
var isHandle = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// question is what a home asks: a place for what it calls handle, or, where releases
// is set, that it needs one no more.
type question struct {
	home, handle string
	releases     bool
	// memory and processors are how much of each it is to have there, or had.
	memory, processors int64
	// node is the one it is to be on and on no other, or that it was on. leaves is the
	// one it is not to be on, and that nothing of the home is to be on once it has
	// another. Either may be empty.
	node, leaves string
	// last is whether nothing of the home is on the node any more.
	last bool
}

// reads is the question that a text is. It has what one has and nothing else, and
// each of that once.
func reads(text []byte) (q question, err error) {
	said := homesock.ReadMembers(text)
	said.Text("v", func(v string) bool { return v == version })
	q.home = said.Text("home", homes.IsID)
	q.handle = said.Text("handle", isHandle.MatchString)
	q.memory = said.Number("memory_bytes", 1, homesock.Greatest)
	switch said.Text("op", func(string) bool { return true }) {
	case "place":
		q.processors = said.Number("processors", 1, mostProcessors)
		if said.Has("node_id") {
			q.node = said.Text("node_id", identity.IsID)
		} else if said.Has("leaves") {
			q.leaves = said.Text("leaves", identity.IsID)
		}
	case "release":
		q.releases = true
		q.node = said.Text("node_id", identity.IsID)
		q.last = said.Flag("last")
	default:
		return question{}, homesock.ErrText
	}
	if err := said.End(); err != nil {
		return question{}, err
	}
	return q, nil
}

// What an answer says that it is.
const (
	// placed is that the home is known to the Locus of the node by the credential.
	placed   = "placed"
	released = "released"
	// full is that no node has room for it, or not the one that it is to be on.
	full = "full"
	// unavailable is that the node it is to be on is not to be had now, or that none
	// could be asked. No other node is taken in the place of the one that was named.
	unavailable = "unavailable"
	// refused is that the socket is another home's.
	refused = "refused"
)

// told is an answer, in canonical JSON: its members are in their order, and only
// placed has where that is.
type told struct {
	Address    string `json:"address,omitempty"`
	Backends   string `json:"backends,omitempty"`
	Builds     string `json:"builds,omitempty"`
	Credential string `json:"credential,omitempty"`
	Handle     string `json:"handle,omitempty"`
	Identities string `json:"identities,omitempty"`
	Is         string `json:"is"`
	Node       string `json:"node_id,omitempty"`
	Service    string `json:"service,omitempty"`
	V          string `json:"v"`
}

// answered is an answer that says no more than what it is.
func answered(is string, q question) told { return told{Is: is, Handle: q.handle, V: version} }

// at is the answer that has the home be on the node, whose Locus is that.
func at(node string, locus *control.Locus, q question) told {
	is := answered(placed, q)
	is.Node, is.Address, is.Builds, is.Backends = node, locus.Address, locus.Builds, locus.Backends
	is.Service, is.Identities, is.Credential = locus.Service, locus.Identities, string(locus.Secret)
	return is
}

// text is the answer as it is sent.
func (t told) text() []byte {
	var out bytes.Buffer
	into := json.NewEncoder(&out)
	into.SetEscapeHTML(false)
	_ = into.Encode(t) // Of texts alone, which it never fails for.
	return homesock.WithLength(bytes.TrimSuffix(out.Bytes(), []byte("\n")))
}

// String has the credential not be printed.
func (t told) String() string { return t.Is + " at " + t.Node }
