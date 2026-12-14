// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ops

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFieldPreservesPresence(t *testing.T) {
	type input struct {
		Count    Field[int]      `json:"count,omitzero"`
		Enabled  Field[bool]     `json:"enabled,omitzero"`
		Name     Field[string]   `json:"name,omitzero"`
		Nullable Field[*string]  `json:"nullable,omitzero"`
		Items    Field[[]string] `json:"items,omitzero"`
	}
	for _, tc := range []struct {
		value input
		want  string
	}{
		{input{}, `{}`},
		{input{Count: Value(0), Enabled: Value(false), Name: Value("")}, `{"count":0,"enabled":false,"name":""}`},
		{input{Nullable: Value[*string](nil)}, `{"nullable":null}`},
		{input{Nullable: Nullable("")}, `{"nullable":""}`},
		{input{Items: Value([]string{})}, `{"items":[]}`},
	} {
		encoded, err := json.Marshal(tc.value)
		if err != nil || string(encoded) != tc.want {
			t.Fatalf("got %s, %v; want %s", encoded, err, tc.want)
		}
		var decoded input
		if err := json.Unmarshal(encoded, &decoded); err != nil {
			t.Fatal(err)
		}
		roundtrip, err := json.Marshal(decoded)
		if err != nil || string(roundtrip) != tc.want {
			t.Fatalf("roundtrip got %s, %v", roundtrip, err)
		}
	}
	var decoded input
	if err := json.Unmarshal([]byte(`{"count":null}`), &decoded); err == nil {
		t.Fatal("null became zero")
	}
}

func TestDecodeRecordRejectsLostPresenceAndUnknownKeys(t *testing.T) {
	type record struct {
		Count   int         `json:"count"`
		Label   *string     `json:"label"`
		Enabled Field[bool] `json:"enabled,omitzero"`
	}
	for _, raw := range []string{`null`, `{}`, `{"count":null,"label":null}`, `{"count":0}`, `{"count":0,"label":null,"extra":1}`} {
		var target record
		if err := decodeRecord([]byte(raw), &target); err == nil {
			t.Fatalf("accepted %s", raw)
		}
	}
	var target record
	if err := decodeRecord([]byte(`{"count":0,"label":null,"enabled":false}`), &target); err != nil {
		t.Fatal(err)
	}
	if target.Enabled.IsZero() {
		t.Fatal("explicit false was lost")
	}
}

// An answer type as the generator writes one: a record decoded by
// decodeAnswer, an enum field a string type with its values, a JSON value
// kept whole, a nested record in a list.
type answerStatus string

func (value *answerStatus) UnmarshalJSON(data []byte) error {
	return decodeEnum(data, (*string)(value), "active", "paused")
}

type answerItem struct {
	Name string `json:"name"`
}

func (answer *answerItem) UnmarshalJSON(data []byte) error {
	type fields answerItem
	var value fields
	if err := decodeAnswer(data, &value); err != nil {
		return err
	}
	*answer = answerItem(value)
	return nil
}

type answerRecord struct {
	Id      string                 `json:"id"`
	Status  answerStatus           `json:"status"`
	Input   json.RawMessage        `json:"input"`
	Next    *int                   `json:"next"`
	Items   []answerItem           `json:"items"`
	Comment Field[string]          `json:"comment,omitzero"`
	Extra   Field[json.RawMessage] `json:"extra,omitzero"`
}

func (answer *answerRecord) UnmarshalJSON(data []byte) error {
	type fields answerRecord
	var value fields
	if err := decodeAnswer(data, &value); err != nil {
		return err
	}
	*answer = answerRecord(value)
	return nil
}

func decoded(t *testing.T, raw string) map[string]any {
	t.Helper()
	var result map[string]any
	decoder := json.NewDecoder(strings.NewReader(raw))
	decoder.UseNumber()
	if err := decoder.Decode(&result); err != nil {
		t.Fatal(err)
	}
	return result
}

func TestReadAnswerHoldsTheDeclaredShape(t *testing.T) {
	whole := `{"id":"a","status":"active","input":{"n":9007199254740993,"deep":[{"x":null}]},"next":null,"items":[{"name":"x","new":1}],"later":true}`
	var answer answerRecord
	if err := ReadAnswer(decoded(t, whole), &answer); err != nil {
		t.Fatalf("a declared answer with an unknown field: %v", err)
	}
	if answer.Id != "a" || answer.Status != "active" || answer.Next != nil || answer.Items[0].Name != "x" {
		t.Errorf("read %+v", answer)
	}
	if string(answer.Input) != `{"deep":[{"x":null}],"n":9007199254740993}` {
		t.Errorf("the JSON value was not kept whole: %s", answer.Input)
	}
	if _, present := answer.Comment.Get(); present {
		t.Errorf("an absent optional field reads present")
	}

	for name, raw := range map[string]string{
		"a required field missing":       `{"status":"active","input":{},"next":1,"items":[]}`,
		"null in a required field":       `{"id":null,"status":"active","input":{},"next":1,"items":[]}`,
		"an enum value the type lacks":   `{"id":"a","status":"gone","input":{},"next":1,"items":[]}`,
		"a nested required field absent": `{"id":"a","status":"active","input":{},"next":1,"items":[{}]}`,
		"null in a list of records":      `{"id":"a","status":"active","input":{},"next":1,"items":[null]}`,
	} {
		var answer answerRecord
		if err := ReadAnswer(decoded(t, raw), &answer); err == nil {
			t.Errorf("%s was read: %s", name, raw)
		}
	}

	var present answerRecord
	if err := ReadAnswer(decoded(t, `{"id":"a","status":"paused","input":[],"next":2,"items":[],"comment":"","extra":{"k":[1]}}`), &present); err != nil {
		t.Fatal(err)
	}
	if comment, ok := present.Comment.Get(); !ok || comment != "" {
		t.Errorf("a present empty optional field read %q, %v", comment, ok)
	}
	if extra, ok := present.Extra.Get(); !ok || string(extra) != `{"k":[1]}` {
		t.Errorf("an optional JSON value read %s, %v", extra, ok)
	}
}

// An integer is read as Prima reads one: a number with no fraction is that
// integer. A field the type does not name is ignored whatever its case.
func TestReadAnswerReadsWholeNumbersAndIgnoresUnknownCase(t *testing.T) {
	var page ScheduleListAnswer
	if err := ReadAnswer(decoded(t, `{"schedules":[],"more":true,"next_offset":25.0,"Next_offset":"x"}`), &page); err != nil {
		t.Fatal(err)
	}
	if page.NextOffset == nil || *page.NextOffset != 25 {
		t.Errorf("read %v", page.NextOffset)
	}
	if err := ReadAnswer(decoded(t, `{"schedules":[],"more":true,"next_offset":25.5}`), &page); err == nil {
		t.Error("a fraction was read as an integer")
	}
}

// An answer's integer is a JSON number with no fraction that an int holds,
// as exactly as it is written: a quoted number is a string, a fraction past
// a float's precision is still a fraction, and a number past int64 is out
// of range.
func TestReadAnswerReadsOnlyAnIntegralJSONNumber(t *testing.T) {
	for _, raw := range []string{"25", "25.0", "2.5e1", "-3", "9223372036854775807"} {
		var page ScheduleListAnswer
		if err := ReadAnswer(decoded(t, `{"schedules":[],"more":true,"next_offset":`+raw+`}`), &page); err != nil || page.NextOffset == nil {
			t.Errorf("%s was refused: %v", raw, err)
		}
	}
	for _, raw := range []string{`"25"`, "25.5", "9223372036854775807.25", "25.000000000000000001", "9223372036854775808", "-9223372036854775809", "1e19"} {
		var page ScheduleListAnswer
		if err := ReadAnswer(decoded(t, `{"schedules":[],"more":true,"next_offset":`+raw+`}`), &page); err == nil {
			t.Errorf("%s was read as %v", raw, *page.NextOffset)
		}
	}
}

// Every declared answer example the vector carries reads into its
// generated type, from the vector's own bytes.
func TestReadAnswerReadsEveryVectorExample(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "operation_contract.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vector struct {
		Operations []struct {
			Tool    string                                `json:"tool"`
			Action  string                                `json:"action"`
			Answers map[string]map[string]json.RawMessage `json:"answers"`
		} `json:"operations"`
	}
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatal(err)
	}
	read := 0
	for _, op := range vector.Operations {
		for entry, sizes := range op.Answers {
			for size, example := range sizes {
				target := AnswerFor(op.Tool, op.Action)
				if target == nil {
					continue
				}
				var result map[string]any
				decoder := json.NewDecoder(bytes.NewReader(example))
				decoder.UseNumber()
				if err := decoder.Decode(&result); err != nil {
					continue
				}
				if err := ReadAnswer(result, target); err != nil {
					t.Errorf("%s.%s %s %s: %v", op.Tool, op.Action, entry, size, err)
				}
				read++
			}
		}
	}
	if read == 0 {
		t.Fatal("no example read")
	}
}
