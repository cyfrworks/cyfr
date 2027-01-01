// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package drivertest

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// What a wait that ends unanswered says is the end of each text, every line
// within its bound, and of the files named those that are there.
func TestStandsSaysTheEndOfEachWithinItsBounds(t *testing.T) {
	home := t.TempDir()
	if err := os.WriteFile(filepath.Join(home, "answered"), []byte("{\"id\":1}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var wrote []string
	for n := range 30 {
		wrote = append(wrote, strings.Repeat("€", 200)+string(rune('a'+n%26)))
	}
	said := Stands(strings.Join(wrote, "\n")+"\n", "its words\n", home, "asked", "answered")
	lines := strings.Split(said, "\n")
	want := 1 + lastLines + 1 + 1 + 1 + 1 + 1 + 1
	if len(lines) != want || lines[0] != "the driver wrote:" || !strings.HasSuffix(lines[1], "€…") || len(lines[1]) > 2+lineBytes+len("…") {
		t.Fatalf("the last %d events, each cut: %d lines, the first %q", lastLines, len(lines), lines[1])
	}
	if end := strings.Join(lines[1+lastLines:], "\n"); end != "its standard error:\n  its words\nits program's asked:\n  \nits program's answered:\n  {\"id\":1}" {
		t.Fatalf("the rest as it is: %q", end)
	}
}
