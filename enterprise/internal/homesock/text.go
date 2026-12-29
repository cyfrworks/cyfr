// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homesock

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"strconv"
)

// Where all that is said is one short text, it is that alone: four bytes that say
// how long it is, the greatest first, and then the text.

// ErrText is of what is no such text, or is a longer one than may be, or that says
// something else than it is to.
var ErrText = errors.New("it is no text that is said here")

// WithLength is the text as it is sent.
func WithLength(text []byte) []byte {
	return append(binary.BigEndian.AppendUint32(nil, uint32(len(text))), text...)
}

// ReadText is the next text, of most bytes at the most.
func ReadText(from io.Reader, most int) ([]byte, error) {
	var length [4]byte
	if _, err := io.ReadFull(from, length[:]); err != nil {
		return nil, err
	}
	long := binary.BigEndian.Uint32(length[:])
	if int64(long) > int64(most) {
		return nil, ErrText
	}
	text := make([]byte, long)
	_, err := io.ReadFull(from, text)
	return text, err
}

// Greatest is the greatest number that JSON spells exactly.
const Greatest = 1<<53 - 1

// Members are what one JSON object has, which has texts and numbers alone. Each is
// taken once by whoever reads it, and End says whether all of it was what it is to
// be, with nothing left.
type Members struct {
	left  map[string]json.Token
	wrong bool
}

// ReadMembers are those of the object that the text is, and of nothing else. One
// that has a member twice is none: encoding/json would take the last of two.
func ReadMembers(text []byte) *Members {
	m := &Members{left: map[string]json.Token{}, wrong: true}
	from := json.NewDecoder(bytes.NewReader(text))
	from.UseNumber()
	if begins, err := from.Token(); err != nil || begins != json.Delim('{') {
		return m
	}
	for from.More() {
		name, err := from.Token()
		if err != nil {
			return m
		}
		value, err := from.Token()
		if err != nil {
			return m
		}
		member, _ := name.(string)
		_, twice := m.left[member]
		if _, more := value.(json.Delim); twice || more {
			return m
		}
		m.left[member] = value
	}
	if _, err := from.Token(); err != nil {
		return m
	}
	_, err := from.Token()
	m.wrong = !errors.Is(err, io.EOF)
	return m
}

func (m *Members) take(name string) json.Token {
	value := m.left[name]
	delete(m.left, name)
	return value
}

// Has is whether the member is there and was not taken yet.
func (m *Members) Has(name string) bool {
	_, is := m.left[name]
	return is
}

// Text is the member, which is a text that is.
func (m *Members) Text(name string, is func(string) bool) string {
	text, isText := m.take(name).(string)
	if !isText || !is(text) {
		m.wrong = true
		return ""
	}
	return text
}

// Number is the member, which is a whole number from least to most.
func (m *Members) Number(name string, least, most int64) int64 {
	written, _ := m.take(name).(json.Number)
	is, err := strconv.ParseInt(written.String(), 10, 64)
	if err != nil || is < least || is > most {
		m.wrong = true
		return 0
	}
	return is
}

// Flag is the member, which is true or false.
func (m *Members) Flag(name string) bool {
	is, isFlag := m.take(name).(bool)
	m.wrong = m.wrong || !isFlag
	return is
}

// End is ErrText unless each member that was taken was what it is to be, and none
// is left.
func (m *Members) End() error {
	if m.wrong || len(m.left) > 0 {
		return ErrText
	}
	return nil
}
