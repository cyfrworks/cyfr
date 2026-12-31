// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package witness

import (
	"encoding/json"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// version is the wire's, which every question and every answer says.
	version = "cyfr-witness/v1"
	// mostText is the longest that a text is.
	mostText = 1024
	// answersWithin is how long it takes at the most before it answers unknown, and
	// writesWithin how much longer a home has to read that.
	answersWithin = 5 * time.Second
	writesWithin  = time.Second
)

// question is what a home asks: how far it has come, or, where told is not nil,
// that so far be kept.
type question struct {
	home string
	told *store.Mark
}

// reads is the question that a text is. It has what one has and nothing else, and
// each of that once.
func reads(text []byte) (q question, err error) {
	said := homesock.ReadMembers(text)
	said.Text("v", func(v string) bool { return v == version })
	q.home = said.Text("home", homes.IsID)
	switch said.Text("op", func(string) bool { return true }) {
	case "read":
	case "report":
		q.told = &store.Mark{Generation: said.Number("generation", 1, homesock.Greatest), AuthorityRev: said.Number("authority_rev", 0, homesock.Greatest)}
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
	// kept is that both numbers are on the disk, and nothing that no opening of the
	// home was ever told of.
	kept    = "kept"
	nothing = "nothing"
	// refused is that the socket is another home's, and unknown that what is kept is
	// not to be read, or that it is not known whether what was told is.
	refused = "refused"
	unknown = "unknown"
)

// answered is an answer as it is sent, in canonical JSON: its members are in their
// order, and only kept has the two numbers.
func answered(is string, mark store.Mark) []byte {
	said := struct {
		AuthorityRev *int64 `json:"authority_rev,omitempty"`
		Generation   *int64 `json:"generation,omitempty"`
		Is           string `json:"is"`
		V            string `json:"v"`
	}{Is: is, V: version}
	if is == kept {
		said.AuthorityRev, said.Generation = &mark.AuthorityRev, &mark.Generation
	}
	text, _ := json.Marshal(said) // Of texts and numbers, which it never fails for.
	return homesock.WithLength(text)
}
