// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ops

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestGeneratedArgumentsSupplyActionAndKeepZero(t *testing.T) {
	args := RetentionSetArgs{Settings: RetentionSetArgsSettings{Executions: Value(0)}}
	encoded, err := json.Marshal(args)
	if err != nil {
		t.Fatal(err)
	}
	if string(encoded) != `{"action":"set","settings":{"executions":0}}` {
		t.Fatalf("unexpected request: %s", encoded)
	}
}

func TestGeneratedNestedRecordRejectsUnknownAndInvalidPresence(t *testing.T) {
	generic := []string{`{"unknown":1}`, `{"Console":true}`, `{"console":null}`, `{"tool_patterns":[null]}`, `{"backends":[]}`}
	for _, raw := range append(generic, `{"headers":{"Authorization":null}}`) {
		var config ConnectionsCreateArgsConfig
		if err := json.Unmarshal([]byte(raw), &config); err == nil {
			t.Fatalf("a connection's config accepted %s", raw)
		}
	}
	for _, raw := range append(generic, `{"command":null}`, `{"env":null}`, `{"env":{"MODE":null}}`) {
		var config ProgramsCreateArgsConfig
		if err := json.Unmarshal([]byte(raw), &config); err == nil {
			t.Fatalf("a program's config accepted %s", raw)
		}
	}
	var config ProgramsCreateArgsConfig
	raw := `{"console":false,"command":"run","env":{"MODE":""},"talk":"terminal"}`
	if err := json.Unmarshal([]byte(raw), &config); err != nil {
		t.Fatal(err)
	}
	encoded, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(encoded), `"console":false`) || !strings.Contains(string(encoded), `"MODE":""`) {
		t.Fatalf("values were lost: %s", encoded)
	}
}
