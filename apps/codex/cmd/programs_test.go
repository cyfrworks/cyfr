// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"reflect"
	"strings"
	"testing"
)

// Programs and connections are two families: each list sends one request to
// its own tool, and prints that tool's rows.
func TestProgramsAndConnectionsListTheirOwnTool(t *testing.T) {
	for _, c := range []struct{ family, answer, row string }{
		{"programs", `{"programs":[{"name":"gh","status":"running","enabled":true,"tool_count":3,"talk":"mcp"}],"count":1}`, "gh"},
		{"connections", `{"connections":[{"name":"notion","status":"connected","enabled":false,"tool_count":5}],"count":1}`, "notion"},
	} {
		srv := newCLIServer(t, "", c.answer)
		out, err := runCLI(t, srv, c.family, "list")
		if err != nil {
			t.Fatalf("cyfr %s list: %v", c.family, err)
		}
		if srv.count() != 1 {
			t.Fatalf("cyfr %s list sent %d requests", c.family, srv.count())
		}
		if name, args := srv.call(0); name != c.family || !reflect.DeepEqual(args, map[string]any{"action": "list"}) {
			t.Fatalf("cyfr %s list asked %s %v", c.family, name, args)
		}
		if !strings.Contains(out, c.row) {
			t.Fatalf("cyfr %s list does not print %s:\n%s", c.family, c.row, out)
		}
	}
}
