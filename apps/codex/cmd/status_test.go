// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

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

// cyfr status reads its answer typed: the registry's state from a whole
// answer, and one it cannot read is the command's error after it is
// printed as given.
func TestStatus_ReadsItsAnswerTyped(t *testing.T) {
	srv := newCLIServer(t, "", contractAnswer(t, "system.status", "all", "least",
		map[string]any{"services": map[string]any{"registry": "unreachable"}}))
	out, err := runCLI(t, srv, "status")
	if err != nil || !strings.Contains(out, "Registry is unreachable") {
		t.Fatalf("status of an unreachable registry: err = %v\n%s", err, out)
	}

	srv = newCLIServer(t, "", `{"status":"ok","services":{"registry":"ok"}}`)
	out, err = runCLI(t, srv, "status")
	if err == nil || !strings.Contains(out, "services.registry:") {
		t.Fatalf("status read an answer without its version: err = %v\n%s", err, out)
	}
	if !strings.Contains(err.Error(), "CYFR's answer to system.status is not the shape this command line reads; it is shown above as given.") {
		t.Errorf("unexpected error %v", err)
	}
}
