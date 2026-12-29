// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package letters

import (
	"strings"
	"testing"
)

func TestWhatANodeSaysIsPrintedAsOneLine(t *testing.T) {
	if text := Printed("a\nb\x1b[31m" + strings.Repeat("é", mostWhy)); strings.ContainsAny(text, "\n\x1b") || len(text) > mostWhy {
		t.Errorf("it prints %q", text)
	}
}

func TestAnIDIsPartOfAKeyAndLeadsNowhereElse(t *testing.T) {
	for text, is := range map[string]bool{
		strings.Repeat("0a", 16): true, strings.Repeat("0A", 16): false, strings.Repeat("0a", 15): false, strings.Repeat("0a", 16) + "\n": false,
		strings.Repeat("0a", 15) + "/a": false, "../../homes": false, "": false,
	} {
		if IsID(text) != is {
			t.Errorf("%q is an id: %v", text, !is)
		}
	}
}
