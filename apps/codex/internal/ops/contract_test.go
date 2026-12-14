// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ops

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// contractVector is tests/fixtures/operation_contract.json, which
// `mix ops.gen.cli` writes from the operation catalog: each operation's
// examples, each with the cast's own verdict.
type contractVector struct {
	Operations []struct {
		Tool     string   `json:"tool"`
		Action   string   `json:"action"`
		Planes   []string `json:"planes"`
		Examples []struct {
			Name    string          `json:"name"`
			Args    json.RawMessage `json:"args"`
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

// Each external example's arguments, decoded into the operation's
// generated type and encoded again, are what the caller gave plus the
// action: the command line never adds, drops or changes an argument, and
// never refuses one the cast passes.
func TestGeneratedArgumentsKeepEveryExample(t *testing.T) {
	vector := readContract(t)
	examples := 0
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
			examples++
			name := operation.Tool + "." + operation.Action + " " + example.Name
			target := ArgsFor(operation.Tool, operation.Action)
			if target == nil {
				t.Fatalf("%s: no generated type", name)
			}
			if err := json.Unmarshal(example.Args, target); err != nil {
				if example.Outcome.Refused == nil {
					t.Errorf("%s: the cast passes it and the generated type refuses it: %v", name, err)
				}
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
	if examples == 0 {
		t.Fatal("the vector holds no external example")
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
