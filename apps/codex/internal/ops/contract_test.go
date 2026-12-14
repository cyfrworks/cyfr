// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ops

import (
	"bytes"
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"sort"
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
		Answers map[string]map[string]json.RawMessage `json:"answers"`
		// Each declared entry's value schema: what the declaration requires.
		AnswerSchemas map[string]json.RawMessage `json:"answer_schemas"`
		Examples      []struct {
			Name      string          `json:"name"`
			Args      json.RawMessage `json:"args"`
			TypeHolds string          `json:"type_holds"`
			// Named marks the second action: the base call with its own
			// action among its arguments, which a dotted door refuses. The
			// command line sends MCP's form, so its types never meet it.
			Named   bool `json:"named"`
			Outcome struct {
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
			if example.Named {
				continue
			}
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
// the full one, except where the operation's type keeps a JSON value whole,
// which keeps its numbers as written. Every operation declares; an
// in-chain one has no answer type, and every external one has one.
func TestGeneratedAnswersKeepEveryExample(t *testing.T) {
	read := 0
	for _, operation := range readContract(t).Operations {
		name := operation.Tool + "." + operation.Action
		if len(operation.Answers) == 0 {
			t.Errorf("%s declares no answer", name)
			continue
		}
		if !slices.Contains(operation.Planes, "external") {
			if AnswerFor(operation.Tool, operation.Action) != nil {
				t.Errorf("%s runs only in a chain and has a generated answer type", name)
			}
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
				if _, whole := target.(*json.RawMessage); whole {
					want = examples[size]
				}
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

// Every example of a declared answer, full and least, is refused once
// it breaks what the declaration's own account says (the vector's
// `answer_schemas`, never the generated type): a required field deleted,
// null in a field that is not nullable, an enum given a value it does
// not list, at every depth the example reaches. At an answer's top, where
// one type reads every entry, a field counts as required only when every
// entry requires it and as nullable when any entry allows null. An
// operation one of whose entries is not a record (any JSON, or an object
// of any fields) has a type that keeps a JSON value whole and refuses
// nothing; no operation whose entries are all records has such a type.
func TestGeneratedAnswersRefuseWhatTheDeclarationRefuses(t *testing.T) {
	counts := map[string]int{}
	for _, operation := range readContract(t).Operations {
		if !slices.Contains(operation.Planes, "external") {
			continue
		}
		name := operation.Tool + "." + operation.Action
		if AnswerFor(operation.Tool, operation.Action) == nil {
			t.Errorf("%s declares what it answers and has no generated answer type", name)
			continue
		}
		if _, whole := AnswerFor(operation.Tool, operation.Action).(*json.RawMessage); whole {
			if everyEntryIsARecord(t, operation.AnswerSchemas) {
				t.Errorf("%s: every entry is a record and its answer type keeps a JSON value whole", name)
			}
			continue
		}
		top := mergedTop(t, operation.AnswerSchemas)
		for _, entry := range sortedKeys(operation.Answers) {
			schema := readSchema(t, operation.AnswerSchemas[entry])
			if schema.Properties != nil {
				schema = top
			}
			for _, size := range []string{"full", "least"} {
				example := exact(t, operation.Answers[entry][size])
				for _, broken := range breaks(t, schema, example, nil) {
					object, ok := broken.apply(example).(map[string]any)
					target := AnswerFor(operation.Tool, operation.Action)
					if ok && ReadAnswer(object, target) == nil {
						t.Errorf("%s %s %s with %v %s was read", name, entry, size, broken.path, broken.kind)
					}
					counts[broken.kind]++
					if len(broken.path) > 1 {
						counts["nested"]++
					}
				}
			}
		}
	}
	t.Logf("broken answers: %v", counts)
	for _, kind := range []string{"absent", "null", "unlisted", "nested"} {
		if counts[kind] == 0 {
			t.Errorf("no declared answer was broken by %s", kind)
		}
	}
}

// A null answer is read through ReadAnswer, as the client hands one to a
// command, and stays null.
func TestReadAnswerKeepsANullAnswerNull(t *testing.T) {
	var answer json.RawMessage
	if err := ReadAnswer(nil, &answer); err != nil {
		t.Fatal(err)
	}
	if encoded, err := json.Marshal(answer); err != nil || string(encoded) != "null" {
		t.Errorf("a null answer read as %s, %v", encoded, err)
	}
}

// answerSchema is the part of an answer's value schema a reader's checks
// follow.
type answerSchema struct {
	Type                 any                      `json:"type"`
	Properties           map[string]*answerSchema `json:"properties"`
	Required             []string                 `json:"required"`
	Enum                 []any                    `json:"enum"`
	Items                *answerSchema            `json:"items"`
	AdditionalProperties json.RawMessage          `json:"additionalProperties"`
}

func readSchema(t *testing.T, raw json.RawMessage) *answerSchema {
	t.Helper()
	var schema answerSchema
	if err := json.Unmarshal(raw, &schema); err != nil {
		t.Fatalf("an answer schema: %v", err)
	}
	return &schema
}

// nullable reports a schema that accepts null: one with no type (a JSON
// value) or whose types name null.
func (schema *answerSchema) nullable() bool {
	switch typ := schema.Type.(type) {
	case nil:
		return true
	case []any:
		return slices.Contains(typ, any("null"))
	}
	return false
}

// values answers the schema a map's values hold, nil for any other.
func (schema *answerSchema) values(t *testing.T) *answerSchema {
	if len(schema.AdditionalProperties) == 0 || schema.AdditionalProperties[0] != '{' {
		return nil
	}
	return readSchema(t, schema.AdditionalProperties)
}

// mergedTop answers the record the generated type reads every record
// entry of an operation with: each field required only when every entry
// requires it, nullable when any entry allows null.
func mergedTop(t *testing.T, schemas map[string]json.RawMessage) *answerSchema {
	merged := &answerSchema{Properties: map[string]*answerSchema{}}
	required := map[string]int{}
	records := 0
	for _, entry := range sortedKeys(schemas) {
		schema := readSchema(t, schemas[entry])
		if schema.Properties == nil {
			continue
		}
		records++
		for _, field := range schema.Required {
			required[field]++
		}
		for field, property := range schema.Properties {
			seen, ok := merged.Properties[field]
			if !ok || property.nullable() && !seen.nullable() {
				merged.Properties[field] = property
			}
		}
	}
	for _, field := range sortedKeys(required) {
		if required[field] == records {
			merged.Required = append(merged.Required, field)
		}
	}
	return merged
}

// everyEntryIsARecord says whether each of an operation's entries
// declares its fields.
func everyEntryIsARecord(t *testing.T, schemas map[string]json.RawMessage) bool {
	for _, entry := range sortedKeys(schemas) {
		if readSchema(t, schemas[entry]).Properties == nil {
			return false
		}
	}
	return true
}

// brokenAnswer is one change a declaration refuses: at path, the field
// deleted (absent) or given value (null, unlisted).
type brokenAnswer struct {
	kind  string
	path  []any
	value any
}

// apply answers root with the change made, root itself untouched.
func (broken brokenAnswer) apply(root any) any {
	return changed(root, broken.path, broken.kind == "absent", broken.value)
}

func changed(node any, path []any, remove bool, value any) any {
	switch step := path[0].(type) {
	case string:
		record := maps.Clone(node.(map[string]any))
		switch {
		case len(path) > 1:
			record[step] = changed(record[step], path[1:], remove, value)
		case remove:
			delete(record, step)
		default:
			record[step] = value
		}
		return record
	default:
		list := slices.Clone(node.([]any))
		list[step.(int)] = changed(list[step.(int)], path[1:], remove, value)
		return list
	}
}

// breaks answers each change of value that schema refuses, at every depth
// value reaches.
func breaks(t *testing.T, schema *answerSchema, value any, path []any) []brokenAnswer {
	var broken []brokenAnswer
	switch {
	case schema.Properties != nil:
		record, ok := value.(map[string]any)
		if !ok {
			return nil
		}
		for _, field := range sortedKeys(schema.Properties) {
			property := schema.Properties[field]
			at := append(slices.Clone(path), field)
			given, present := record[field]
			if present && slices.Contains(schema.Required, field) {
				broken = append(broken, brokenAnswer{"absent", at, nil})
			}
			if present && !property.nullable() {
				broken = append(broken, brokenAnswer{"null", at, nil})
			}
			if present && property.Enum != nil {
				broken = append(broken, brokenAnswer{"unlisted", at, "not-a-listed-value"})
			}
			if present {
				broken = append(broken, breaks(t, property, given, at)...)
			}
		}
	case schema.Items != nil:
		list, _ := value.([]any)
		for i, item := range list {
			broken = append(broken, breaks(t, schema.Items, item, append(slices.Clone(path), i))...)
		}
	case schema.values(t) != nil:
		record, _ := value.(map[string]any)
		for _, key := range sortedKeys(record) {
			broken = append(broken, breaks(t, schema.values(t), record[key], append(slices.Clone(path), key))...)
		}
	}
	return broken
}

// readAnswer reads an example as a command reads a result, through
// ReadAnswer: an object, or null as the nil result. Any other JSON value,
// which the client hands no command, is read into the type kept whole.
func readAnswer(t *testing.T, example json.RawMessage, target any) error {
	t.Helper()
	switch value := exact(t, example).(type) {
	case map[string]any:
		return ReadAnswer(value, target)
	case nil:
		return ReadAnswer(nil, target)
	default:
		return json.Unmarshal(example, target)
	}
}

func sortedKeys[V any](values map[string]V) []string {
	keys := make([]string, 0, len(values))
	for key := range values {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}
