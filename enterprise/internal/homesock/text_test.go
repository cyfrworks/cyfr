// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homesock

import (
	"bytes"
	"errors"
	"io"
	"strings"
	"testing"
)

func TestATextIsReadAsItWasSentAndNoLongerThanItMayBe(t *testing.T) {
	for _, text := range []string{"", "{}", strings.Repeat("x", 100)} {
		from := bytes.NewReader(append(WithLength([]byte(text)), "after"...))
		if is, err := ReadText(from, 100); err != nil || string(is) != text || from.Len() != len("after") {
			t.Errorf("%d bytes: %q, %v", len(text), is, err)
		}
	}
	if is, err := ReadText(bytes.NewReader(WithLength(make([]byte, 101))), 100); !errors.Is(err, ErrText) || is != nil {
		t.Errorf("one byte more: %v", err)
	}
	for _, short := range []string{"", "\x00\x00", "\x00\x00\x00\x02x"} {
		if _, err := ReadText(strings.NewReader(short), 100); !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
			t.Errorf("%q: %v", short, err)
		}
	}
}

func TestAnObjectHasWhatItIsToHaveAndNothingElse(t *testing.T) {
	whole := func(text string) error {
		m := ReadMembers([]byte(text))
		is := func(text string) bool { return text == "one" }
		if name, count, last := m.Text("name", is), m.Number("count", 1, 10), m.Flag("last"); m.End() == nil && (name != "one" || count != 10 || !last) {
			t.Errorf("%s is read as %q, %d and %v", text, name, count, last)
		}
		return m.End()
	}
	if err := whole(` {"last":true, "count":10, "name":"one"} `); err != nil {
		t.Error(err)
	}
	for _, text := range []string{
		"", "null", "[]", `"name"`, "{", `{"name":"one"`, `{"name":"one","count":10,"last":true}{}`, `{"name":"one","count":10,"last":true} x`,
		`{"name":"one","count":10}`, `{"name":"two","count":10,"last":true}`, `{"name":1,"count":10,"last":true}`, `{"name":null,"count":10,"last":true}`,
		`{"name":"one","count":0,"last":true}`, `{"name":"one","count":11,"last":true}`, `{"name":"one","count":1e1,"last":true}`, `{"name":"one","count":"10","last":true}`, `{"name":"one","count":99999999999999999999,"last":true}`,
		`{"name":"one","count":10,"last":"true"}`, `{"name":"one","count":10,"last":true,"more":1}`, `{"name":"one","count":10,"last":true,"last":true}`, `{"name":["one"],"count":10,"last":true}`,
		`{"Name":"one","count":10,"last":true}`,
	} {
		if err := whole(text); !errors.Is(err, ErrText) {
			t.Errorf("%s: %v", text, err)
		}
	}
	if m := ReadMembers([]byte(`{"name":"one"}`)); !m.Has("name") || m.Has("count") || m.End() == nil {
		t.Error("what is there is not, or is left and is not missed")
	}
}
