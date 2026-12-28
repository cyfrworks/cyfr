// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// The pages follow the system, light and dark, by one block of colours, each a
// light and a dark value, and write no colour but these: a page's own style
// names none, but for a CYFR's tile, whose hue is its address's at the one tone
// the rail gives every CYFR, and what a device's page prints, black on the
// paper's white.
func TestThePagesWriteNoColourButTheTokens(t *testing.T) {
	read := func(name string) string {
		t.Helper()
		data, err := os.ReadFile(filepath.Join("assets", name))
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
	tokens := read("tokens.css")
	roots := regexp.MustCompile(`:root\s*\{([^}]*)\}`).FindAllStringSubmatch(tokens, -1)
	if len(roots) != 1 || !regexp.MustCompile(`html\{color-scheme:light dark\}`).MatchString(tokens) {
		t.Fatalf("tokens.css has %d blocks of colours, or forces one scheme", len(roots))
	}
	declared := regexp.MustCompile(`(--[a-z0-9-]+)\s*:\s*([^;]+);`).FindAllStringSubmatch(roots[0][1], -1)
	if len(declared) == 0 {
		t.Fatal("tokens.css declares nothing")
	}
	pair := regexp.MustCompile(`^light-dark\(#[0-9a-f]{6}, #[0-9a-f]{6}\)$`)
	names := map[string]bool{"--hue": true}
	for _, d := range declared {
		names[d[1]] = true
		if !pair.MatchString(d[2]) {
			t.Errorf("%s is %q, not a light and a dark value", d[1], d[2])
		}
	}
	colour := regexp.MustCompile(`(?i)#[0-9a-f]{3,8}\b|\b(?:rgba?|hsla?|oklch|lab|lch|color-mix)\(`)
	printed := regexp.MustCompile(`@media print\{(?:[^{}]*\{[^{}]*\})*\}`)
	uses := regexp.MustCompile(`var\((--[a-z0-9-]+)\)`)
	for _, name := range []string{"chooser.css", "rail.css", "update.css", "device.css", "screen.css"} {
		own := printed.ReplaceAllString(strings.ReplaceAll(read(name), "hsl(var(--hue) 38% 30%)", ""), "")
		if found := colour.FindAllString(own, -1); len(found) > 0 {
			t.Errorf("%s writes the colours %q of its own", name, found)
		}
		for _, used := range uses.FindAllStringSubmatch(own, -1) {
			if !names[used[1]] {
				t.Errorf("%s reads %s, which tokens.css does not declare", name, used[1])
			}
		}
	}
}
