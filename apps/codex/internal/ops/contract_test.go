// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ops

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"sort"
	"strings"
	"testing"
)

// contractVector is tests/fixtures/operation_contract.json, which
// `mix ops.gen.cli` writes from the operation catalog: each operation's
// examples, each with the cast's own verdict.
type contractVector struct {
	Operations []struct {
		Tool   string   `json:"tool"`
		Action string   `json:"action"`
		Planes []string `json:"planes"`
		// Each declared entry by name: its full, least and whole examples.
		Answers  map[string]map[string]json.RawMessage `json:"answers"`
		Examples []struct {
			Name      string          `json:"name"`
			Args      json.RawMessage `json:"args"`
			TypeHolds string          `json:"type_holds"`
			Outcome   struct {
				Passed  json.RawMessage `json:"passed"`
				Refused json.RawMessage `json:"refused"`
			} `json:"outcome"`
		} `json:"examples"`
	} `json:"operations"`
}

func readContract(t *testing.T) contractVector {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "operation_contract.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vector contractVector
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatal(err)
	}
	return vector
}

// exact decodes JSON keeping every number as written.
func exact(t *testing.T, data []byte) any {
	t.Helper()
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var value any
	if err := dec.Decode(&value); err != nil {
		t.Fatal(err)
	}
	return value
}

// Each external example's verdict from the operation's generated type is
// the cast's: where the cast refuses, the type refuses too, and where it
// passes, the arguments decoded into the type and encoded again are what
// the caller gave plus the action, every number as written. The one
// difference is the vector's own data: an example with `type_holds` breaks
// only a value constraint the type carries no check for, and the type
// holds it exactly as given.
func TestGeneratedArgumentsKeepEveryExample(t *testing.T) {
	vector := readContract(t)
	counts := map[string]int{}
	for _, operation := range vector.Operations {
		external := false
		for _, plane := range operation.Planes {
			external = external || plane == "external"
		}
		if !external {
			if ArgsFor(operation.Tool, operation.Action) != nil {
				t.Errorf("%s.%s runs only in a chain and has a generated type", operation.Tool, operation.Action)
			}
			continue
		}
		for _, example := range operation.Examples {
			name := operation.Tool + "." + operation.Action + " " + example.Name
			verdict := "passed"
			switch {
			case example.TypeHolds != "" && example.Outcome.Refused == nil:
				t.Errorf("%s: type_holds on an example the cast passes", name)
			case example.TypeHolds != "":
				verdict = "type_holds"
			case example.Outcome.Refused != nil:
				verdict = "refused"
			}
			counts[verdict]++
			target := ArgsFor(operation.Tool, operation.Action)
			if target == nil {
				t.Fatalf("%s: no generated type", name)
			}
			if err := json.Unmarshal(example.Args, target); err != nil {
				if verdict != "refused" {
					t.Errorf("%s: the vector says %s and the generated type refuses it: %v", name, verdict, err)
				}
				continue
			}
			if verdict == "refused" {
				t.Errorf("%s: the cast refuses it and the generated type holds it", name)
				continue
			}
			encoded, err := json.Marshal(target)
			if err != nil {
				t.Fatalf("%s: %v", name, err)
			}
			want := exact(t, example.Args).(map[string]any)
			want["action"] = operation.Action
			if got := exact(t, encoded); !reflect.DeepEqual(got, any(want)) {
				t.Errorf("%s: sent %s for %s", name, encoded, example.Args)
			}
		}
	}
	t.Logf("external examples: %d passed, %d refused, %d type_holds", counts["passed"], counts["refused"], counts["type_holds"])
	for _, verdict := range []string{"passed", "refused", "type_holds"} {
		if counts[verdict] == 0 {
			t.Errorf("the vector holds no external example the test reads as %s", verdict)
		}
	}
}

// A number inside a JSON argument, at any depth, reaches the gate as the
// caller wrote it: decoding into a generated type never rounds an integer
// past 2^53 or rewrites 1.0 as 1.
func TestGeneratedArgumentsKeepNumbersExact(t *testing.T) {
	const nested = `{"id":9007199254740993,"deep":{"list":[9007199254740993,1.0,-0.5e-3]}}`
	for _, tc := range []struct{ tool, action, data string }{
		{"execution", "run", `{"reference":"r:local.x:1.0.0","function":"f","args":` + nested + `}`},
		{"schedule", "update", `{"schedule_id":"s","definition":"x","input":{"function":"f","args":` + nested + `}}`},
		{"webhook", "update", `{"name":"x","args_template":` + nested + `}`},
		{"feed", "bind", `{"name":"x","label":"x","reference":"x","function":"x","interval_minutes":1,"actions":{},"args":` + nested + `}`},
	} {
		name := tc.tool + "." + tc.action
		target := ArgsFor(tc.tool, tc.action)
		if err := json.Unmarshal([]byte(tc.data), target); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		encoded, err := json.Marshal(target)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		want := exact(t, []byte(tc.data)).(map[string]any)
		want["action"] = tc.action
		if got := exact(t, encoded); !reflect.DeepEqual(got, any(want)) {
			t.Errorf("%s: sent %s for %s", name, encoded, tc.data)
		}
	}
}

// Every declared answer of an external operation reads into the
// operation's generated answer type and encodes again as it was given:
// numbers as written, an absent optional field absent, a null kept null, a
// JSON value whole. The whole example, every integer written N.0, reads as
// the full one. An in-chain operation has no answer type, and an external
// one that declares has one.
func TestGeneratedAnswersKeepEveryExample(t *testing.T) {
	read := 0
	for _, operation := range readContract(t).Operations {
		name := operation.Tool + "." + operation.Action
		if !slices.Contains(operation.Planes, "external") {
			if AnswerFor(operation.Tool, operation.Action) != nil {
				t.Errorf("%s runs only in a chain and has a generated answer type", name)
			}
			continue
		}
		if operation.Answers == nil {
			continue
		}
		if AnswerFor(operation.Tool, operation.Action) == nil {
			t.Errorf("%s declares what it answers and has no generated answer type", name)
			continue
		}
		for _, entry := range sortedKeys(operation.Answers) {
			examples := operation.Answers[entry]
			for _, size := range []string{"full", "least", "whole"} {
				want := examples[size]
				if size == "whole" {
					want = examples["full"]
				}
				target := AnswerFor(operation.Tool, operation.Action)
				if err := readAnswer(t, examples[size], target); err != nil {
					t.Errorf("%s %s %s: %v", name, entry, size, err)
					continue
				}
				encoded, err := json.Marshal(target)
				if err != nil {
					t.Fatalf("%s %s %s: %v", name, entry, size, err)
				}
				if got := exact(t, encoded); !reflect.DeepEqual(got, exact(t, want)) {
					t.Errorf("%s %s %s: read and encoded as %s, given %s", name, entry, size, encoded, want)
				}
				read++
			}
		}
	}
	if read == 0 {
		t.Fatal("the vector holds no declared answer of an external operation")
	}
}

// Each least answer of a record entry is refused once it lacks a field
// every entry requires, holds null in a required field that is not
// nullable, or gives an enum field a value it does not list.
func TestGeneratedAnswersRefuseABrokenLeastAnswer(t *testing.T) {
	counts := map[string]int{}
	for _, operation := range readContract(t).Operations {
		if !slices.Contains(operation.Planes, "external") || operation.Answers == nil {
			continue
		}
		name := operation.Tool + "." + operation.Action
		probe := AnswerFor(operation.Tool, operation.Action)
		if probe == nil {
			continue
		}
		typ := reflect.TypeOf(probe).Elem()
		if typ.Kind() != reflect.Struct {
			continue
		}
		for _, entry := range sortedKeys(operation.Answers) {
			least, ok := exact(t, operation.Answers[entry]["least"]).(map[string]any)
			if !ok {
				continue
			}
			for i := 0; i < typ.NumField(); i++ {
				field := typ.Field(i)
				key, required := answerKey(field)
				if !required {
					continue
				}
				changes := map[string]any{"absent": nil}
				if nullable := field.Type.Kind() == reflect.Pointer || field.Type == rawMessage; !nullable {
					changes["null"] = nil
				}
				if enumType(field.Type) {
					changes["unlisted"] = "not-a-listed-value"
				}
				for _, change := range sortedKeys(changes) {
					broken := make(map[string]any, len(least))
					for k, v := range least {
						broken[k] = v
					}
					if change == "absent" {
						delete(broken, key)
					} else {
						broken[key] = changes[change]
					}
					if err := ReadAnswer(broken, AnswerFor(operation.Tool, operation.Action)); err == nil {
						t.Errorf("%s %s least with %s %s was read", name, entry, key, change)
					}
					counts[change]++
				}
			}
		}
	}
	t.Logf("broken least answers: %v", counts)
	for _, change := range []string{"absent", "null", "unlisted"} {
		if counts[change] == 0 {
			t.Errorf("no least answer was read with a field %s", change)
		}
	}
}

// readAnswer reads an example as a command reads a result: an object
// through ReadAnswer, any other JSON value into the type kept whole.
func readAnswer(t *testing.T, example json.RawMessage, target any) error {
	t.Helper()
	if object, ok := exact(t, example).(map[string]any); ok {
		return ReadAnswer(object, target)
	}
	return json.Unmarshal(example, target)
}

// answerKey answers a generated answer field's JSON name and whether every
// entry requires it: an optional field's tag carries an option.
func answerKey(field reflect.StructField) (string, bool) {
	tag := field.Tag.Get("json")
	if tag == "" || tag == "-" {
		return "", false
	}
	name, option, _ := strings.Cut(tag, ",")
	return name, option == ""
}

// enumType reports a generated enum: a string type of this package, or a
// pointer to one.
func enumType(typ reflect.Type) bool {
	if typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	return typ.Kind() == reflect.String && typ.Name() != "string" && typ.PkgPath() == reflect.TypeFor[Int]().PkgPath()
}

func sortedKeys[V any](values map[string]V) []string {
	keys := make([]string, 0, len(values))
	for key := range values {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}
