// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// rotateSays is what a rotate prints before it is made: that the link
// changes, and no address a browser opens.
func rotateSays(string) string {
	return "This gives CYFR a new tunnel key, and with it a new link, so every installation of the CYFR app that reaches it by its link must be given the new link; each stays on the device list. The addresses a browser opens CYFR at stay as they are, " + testPrivate + " on this computer among them.\n"
}

// rotateEnds is what it prints once made, before the new link.
func rotateEnds(string) string {
	return "Done. CYFR's link is new: give every installation of the CYFR app that reaches it by its link the new link.\n"
}

// The tunnel key names the link and no address: the one CYFR has on this
// computer is the same with another key, and so is what the command says of
// itself. Its show promises no setup link, which CYFR tells once.
func TestARotateIsOfTheLinkAlone(t *testing.T) {
	s := linkScenario(t, "")
	s.edit(".env", strings.Replace(read(t, ".env"), "CYFR_SETUP_TOKEN="+linkSetupToken+"\n", "", 1))
	private := func() string {
		t.Helper()
		_, _, address, err := access.ReadProjectAlone(s.project)
		if err != nil {
			t.Fatal(err)
		}
		return address
	}
	before := private()
	if err := runLink(t.Context(), "rotate", true, "", &strings.Builder{}); err != nil {
		t.Fatal(err)
	}
	if now := private(); now != before || now != testPrivate {
		t.Errorf("a rotate moved CYFR from %s to %s", before, now)
	}
	for _, wrong := range []string{"private address", "signs in again", "/setup#"} {
		if strings.Contains(accessLinkCmd.Long, wrong) {
			t.Errorf("cyfr access link says %q of itself", wrong)
		}
	}
	if !strings.Contains(accessLinkCmd.Long, "rotate  gives CYFR a new tunnel key") {
		t.Error("cyfr access link says nothing of its rotate")
	}
}
