// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import "testing"

// A value of a compose file is read with what its own .env assigns, never
// with a variable of this process, and is refused where it takes one .env
// does not assign.
func TestComposeValueReadsWithTheEnvFileAlone(t *testing.T) {
	t.Setenv("TAG", "of-the-shell")
	t.Setenv("SHELL_ONLY", "1.0.0")
	env := []byte("TAG=0.7.1\nBLANK=\nREPO='ghcr.io/cyfrworks/cyfr'\n")
	for value, want := range map[string]string{
		"ghcr.io/cyfrworks/cyfr:0.7.1": "ghcr.io/cyfrworks/cyfr:0.7.1",
		"$REPO:${TAG}":                 "ghcr.io/cyfrworks/cyfr:0.7.1",
		"cyfr:${BLANK:-0.7.2}":         "cyfr:0.7.2",
		"cyfr:$$TAG":                   "cyfr:$TAG",
	} {
		if got, err := ComposeValue(env, value); err != nil || got != want {
			t.Errorf("%q reads as %q (%v), want %q", value, got, err, want)
		}
	}
	for _, value := range []string{"cyfr:${SHELL_ONLY}", "cyfr:${SHELL_ONLY:-0.7.2}", "cyfr:$NOWHERE", "cyfr:${BLANK:?}", "cyfr:${"} {
		if got, err := ComposeValue(env, value); err == nil {
			t.Errorf("%q reads as %q, want a refusal", value, got)
		}
	}
}
