// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strings"
	"testing"
)

// cyfr build validate answers in its exit status as in its output: a
// binary the server finds valid exits 0, one it finds not valid fails with
// the server's reason, after the answer is shown.
func TestBuildValidate_ExitsNonZeroWhenNotValid(t *testing.T) {
	valid := newCLIServer(t, "", `{"valid":true,"digest":"sha256:00","size":8,"exports":[]}`)
	if out, err := runCLI(t, valid, "build", "validate", "AGFzbQEAAAA="); err != nil {
		t.Fatalf("a valid binary answered %v:\n%s", err, out)
	}

	invalid := newCLIServer(t, "", `{"valid":false,"reason":"invalid_wasm"}`)
	out, err := runCLI(t, invalid, "build", "validate", "AAAA")
	if err == nil || ExitStatus(err) != exitFailure || err.Error() != "The binary is not valid WASM: invalid_wasm" {
		t.Fatalf("a binary that is not valid answered %v, want exit 1 with its reason:\n%s", err, out)
	}
	if !strings.Contains(out, "valid:") {
		t.Errorf("the answer was not shown before the failure:\n%s", out)
	}
}
