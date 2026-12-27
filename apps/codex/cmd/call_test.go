// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// exactJSON decodes JSON keeping every number as written.
func exactJSON(t *testing.T, data []byte) any {
	t.Helper()
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var value any
	if err := dec.Decode(&value); err != nil {
		t.Fatal(err)
	}
	return value
}

// What `cyfr call` sends is what it was given, numbers as written.
func TestCallSendsAnIntegerPastFloatExactly(t *testing.T) {
	args, err := callObject([]string{`{"action":"get","limit":9007199254740993}`})
	if err != nil {
		t.Fatal(err)
	}
	sent, err := json.Marshal(args)
	if err != nil {
		t.Fatal(err)
	}
	if string(sent) != `{"action":"get","limit":9007199254740993}` {
		t.Fatalf("sent %s", sent)
	}
}

// Text that is not one JSON object is refused, never read as an empty
// call.
func TestCallRefusesWhatIsNotOneObject(t *testing.T) {
	for _, text := range []string{`null`, `[]`, `"x"`, `{"a":1,"a":2}`, `{} {}`} {
		if args, err := callObject([]string{text}); err == nil {
			t.Errorf("%s read as %v", text, args)
		}
	}
}

// Every example of the operation contract's vector reaches the server as
// it was typed.
func TestCallKeepsEveryContractExample(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "operation_contract.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vector struct {
		Operations []struct {
			Examples []struct {
				Args json.RawMessage `json:"args"`
			} `json:"examples"`
		} `json:"operations"`
	}
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatal(err)
	}
	examples := 0
	for _, operation := range vector.Operations {
		for _, example := range operation.Examples {
			examples++
			args, err := callObject([]string{string(example.Args)})
			if err != nil {
				t.Fatalf("%s: %v", example.Args, err)
			}
			sent, err := json.Marshal(args)
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(exactJSON(t, sent), exactJSON(t, example.Args)) {
				t.Errorf("sent %s for %s", sent, example.Args)
			}
		}
	}
	if examples == 0 {
		t.Fatal("the vector holds no example")
	}
}
