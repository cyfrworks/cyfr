// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package witness

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"strconv"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// version is the wire's, which every question and every answer says.
	version = "cyfr-witness/v1"
	// prefix is how long what says how long the text is, and mostText the longest
	// that the text is.
	prefix, mostText = 4, 1024
	// answersWithin is how long it takes at the most before it answers unknown, and
	// writesWithin how much longer a home has to read that.
	answersWithin = 5 * time.Second
	writesWithin  = time.Second
	// mostNumber is the greatest number that JSON spells exactly.
	mostNumber = 1<<53 - 1
)

// question is what a home asks: how far it has come, or, where told is not nil,
// that so far be kept.
type question struct {
	home string
	told *store.Mark
}

var errQuestion = errors.New("it is no question")

// reads is the question that a text is. It has what one has and nothing else, and
// each of that once: encoding/json would take the last of two.
func reads(text []byte) (q question, err error) {
	from := json.NewDecoder(bytes.NewReader(text))
	from.UseNumber()
	if begins, err := from.Token(); err != nil || begins != json.Delim('{') {
		return q, errQuestion
	}
	said := map[string]json.Token{}
	for from.More() {
		name, err := from.Token()
		if err != nil {
			return q, errQuestion
		}
		value, err := from.Token()
		if err != nil {
			return q, errQuestion
		}
		member, _ := name.(string)
		_, twice := said[member]
		if _, more := value.(json.Delim); twice || more {
			return q, errQuestion
		}
		said[member] = value
	}
	if _, err := from.Token(); err != nil {
		return q, errQuestion
	}
	if _, err := from.Token(); !errors.Is(err, io.EOF) {
		return q, errQuestion
	}
	taken := func(name string) json.Token {
		value := said[name]
		delete(said, name)
		return value
	}
	number := func(name string, least int64) int64 {
		written, _ := taken(name).(json.Number)
		is, wrong := strconv.ParseInt(written.String(), 10, 64)
		if wrong != nil || is < least || is > mostNumber {
			err = errQuestion
		}
		return is
	}
	if taken("v") != version {
		err = errQuestion
	}
	q.home, _ = taken("home").(string)
	if !homes.IsID(q.home) {
		err = errQuestion
	}
	switch taken("op") {
	case "read":
	case "report":
		q.told = &store.Mark{Generation: number("generation", 1), AuthorityRev: number("authority_rev", 0)}
	default:
		err = errQuestion
	}
	if err != nil || len(said) > 0 {
		return question{}, errQuestion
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
	return append(binary.BigEndian.AppendUint32(nil, uint32(len(text))), text...)
}
