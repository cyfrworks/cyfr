// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strings"
	"testing"
)

// cyfr status prints each nested value as a row of its own, named under
// its key, never as a JSON block.
func TestStatus_PrintsNestedValuesAsRows(t *testing.T) {
	srv := newCLIServer(t, "", `{"status":"ok","version":"1.0","uptime_seconds":55,"services":{"arca":"ok","aqua":"ok"},"mcp":{"protocol_version":"1.1","tools_count":20,"resources_count":3}}`)
	out, err := runCLI(t, srv, "status")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out, "\nservices.aqua:       ok\n") || !strings.Contains(out, "\nmcp.tools_count:     20\n") || strings.Contains(out, "{") {
		t.Errorf("status did not print its nested values as rows:\n%s", out)
	}
}
