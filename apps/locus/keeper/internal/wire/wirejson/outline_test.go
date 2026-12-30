// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package wirejson

import (
	"encoding/base64"
	"errors"
	"math/rand/v2"
	"reflect"
	goruntime "runtime"
	"strings"
	"testing"
)

// What is checked and not built is refused where Read refuses it, and for the same
// reason, whatever a document holds: every vector, whole and as an item of each kind,
// and what a few bytes more, fewer or other make of each.
func TestWhatIsCheckedIsWhatReads(t *testing.T) {
	var docs []string
	for _, text := range encoded(t) {
		doc, err := base64.StdEncoding.DecodeString(text)
		if err != nil {
			t.Fatal(err)
		}
		if len(doc) < 4096 {
			docs = append(docs, string(doc), "["+string(doc)+"]", `{"a":`+string(doc)+`,"b":[]}`)
		}
	}
	docs = append(docs, `[]`, `{}`, ` [ [ ] , { } , {"a" : [ {"b":[[{}],1]} ]} ] `, `{"a":[1,{"b":"]"},-0.5e3],"c":{"d":null,"é\n":true}}`,
		strings.Repeat("[", 70)+strings.Repeat("]", 70), strings.Repeat(`{"a":[`, 70)+strings.Repeat("]}", 70))
	const bytes = `[]{},:"\ 0-1.eEtrufalsn` + "\t\x00\xff"
	rng := rand.New(rand.NewPCG(1, 2))
	read, refused := 0, 0
	for _, doc := range docs {
		for n := range 2000 {
			b := []byte(doc)
			for range min(n, 1+rng.IntN(3)) {
				at, c := rng.IntN(len(b)+1), bytes[rng.IntN(len(bytes))]
				switch {
				case at == len(b) || rng.IntN(3) == 0:
					b = append(b[:at], append([]byte{c}, b[at:]...)...)
				case rng.IntN(2) == 0:
					b = append(b[:at], b[at+1:]...)
				default:
					b[at] = c
				}
			}
			_, want := Read(b)
			if got := Check(b); !errors.Is(got, want) {
				t.Fatalf("%q reads as %v, and is checked as %v", b, want, got)
			}
			if want == nil {
				read++
			} else {
				refused++
			}
		}
	}
	if read < 1000 || refused < 1000 {
		t.Fatalf("%d documents read, and %d were refused", read, refused)
	}
}

// An outline has what is within its levels, and the text of what is deeper; it keeps no
// more values than it is told, and counts none it does not keep.
func TestAnOutlineKeepsWhatItIsAskedFor(t *testing.T) {
	doc := []byte(`{"v":5,"args":{"key":"k","value":{"a":[1,2,3]},"list":[ {"e":"x"}, 7 ]}}`)
	got, err := Outline(doc, 2, 6, 100)
	want := map[string]any{"v": Number("5"), "args": map[string]any{
		"key": "k", "value": Unread(`{"a":[1,2,3]}`), "list": Unread(`[ {"e":"x"}, 7 ]`)}}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("%#v, %v", got, err)
	}
	if _, err := Outline(doc, 2, 5, 100); !errors.Is(err, ErrTooMany) {
		t.Fatalf("an outline of one value more than it may keep: %v", err)
	}
	if _, err := Outline(doc, 2, 6, 5); !errors.Is(err, ErrTooMany) {
		t.Fatalf("a document of more values than are taken: %v", err)
	}
	args := want["args"].(map[string]any)
	var items []any
	if !args["list"].(Unread).Each(1, 2, func(v any) bool { items = append(items, v); return true }) ||
		!reflect.DeepEqual(items, []any{map[string]any{"e": "x"}, Number("7")}) {
		t.Fatalf("its list's items: %#v", items)
	}
	if args["value"].(Unread).Each(1, 2, func(any) bool { return true }) {
		t.Fatal("an object has items")
	}
	if args["list"].(Unread).Each(1, 1, func(any) bool { return true }) {
		t.Fatal("an item of two values was kept as one")
	}
	if !Unread("[]").Each(1, 1, func(any) bool { t.Fatal("an empty list has an item"); return false }) {
		t.Fatal("an empty list has no items to read")
	}
}

// A document that would hold many times its length holds next to nothing checked.
func TestWhatIsCheckedHoldsNothing(t *testing.T) {
	for what, doc := range map[string]string{
		"numbers": "[" + strings.Repeat("0,", 1<<19) + "0]",
		"objects": "[" + strings.Repeat("{},", 1<<18) + "{}]",
		"nested":  strings.Repeat("[", MaxDepth) + strings.Repeat("]", MaxDepth),
	} {
		data := []byte(doc)
		var before, after goruntime.MemStats
		goruntime.ReadMemStats(&before)
		err := Check(data)
		goruntime.ReadMemStats(&after)
		if took := after.TotalAlloc - before.TotalAlloc; err != nil || took > 64<<10 {
			t.Errorf("%s: %v, and %d bytes for %d", what, err, took, len(data))
		}
	}
}

// encoded is every vector's document, those that read and those that are refused.
func encoded(t *testing.T) []string {
	var docs []string
	for _, c := range vectors(t).Reads {
		docs = append(docs, c.Doc)
	}
	for _, c := range vectors(t).Refused {
		docs = append(docs, c.Doc)
	}
	return docs
}
