// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix && !cyfr_v2

package cmd

import (
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// The sentence never prints a credential back: a flag marked
// credentialFlag is named with a placeholder for its value. The second
// run gets the value all the same.
func TestTheSentenceNeverPrintsACredential(t *testing.T) {
	const secret = "cyfr_sk_0123456789abcdef"
	line := []string{"--token", secret, "down"}
	t.Run("no sg", func(t *testing.T) {
		s := standInMachine(t)
		s.member, s.refused = []string{"docker"}, socketDenied
		sgProgram = filepath.Join(t.TempDir(), "sg")
		cyfrHere(t)
		err := runCommandLine(t, line...)
		if err == nil || strings.Contains(err.Error(), secret) || !strings.Contains(err.Error(), "`cyfr down --token="+credentialPlaceholder+"`") {
			t.Errorf("says %v", err)
		}
	})
	t.Run("through sg", func(t *testing.T) {
		s := standInMachine(t)
		s.member = []string{"docker"}
		record := sgStandIn(t, "0")
		cyfrHere(t)
		if err := runCommandLine(t, line...); ExitStatus(err) != 0 {
			t.Fatal(err)
		}
		if got := sgRan(t, record); !slices.Equal(got, []string{"down", "--token=" + secret}) {
			t.Errorf("sg ran %q", got)
		}
	})
}
