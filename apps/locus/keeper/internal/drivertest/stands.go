// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package drivertest is what the tests of the program drivers share.
package drivertest

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// lastLines and lineBytes bound what Stands says of each text: its end, each
// line cut.
const (
	lastLines = 20
	lineBytes = 300
)

// Stands is where a driver's session stood when nothing more came of it, for a
// wait that ends unanswered to say: the last events the driver wrote, the end of
// its standard error, its stand-in's among it, and the end of each file of `kept`
// that the stand-in keeps in `home` as it is asked. So the wait says which side
// it waited on.
func Stands(wrote, stderr, home string, kept ...string) string {
	said := fmt.Sprintf("the driver wrote:\n%s\nits standard error:\n%s", last(wrote), last(stderr))
	for _, name := range kept {
		held, _ := os.ReadFile(filepath.Join(home, name))
		said += fmt.Sprintf("\nits program's %s:\n%s", name, last(string(held)))
	}
	return said
}

// last is the end of `text`, indented, each line within lineBytes.
func last(text string) string {
	lines := strings.Split(strings.TrimRight(text, "\n"), "\n")
	lines = lines[max(0, len(lines)-lastLines):]
	for n, line := range lines {
		if len(line) > lineBytes {
			lines[n] = strings.ToValidUTF8(line[:lineBytes], "") + "…"
		}
	}
	return "  " + strings.Join(lines, "\n  ")
}
