// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// TestCommandTree holds the commands this build registers, each with the
// flags of its own, to the build's own list (commandsGolden), so a command
// one build lost, or one both files of a pair register, fails here.
// CYFR_WRITE_GOLDEN=1 writes the list.
func TestCommandTree(t *testing.T) {
	var lines []string
	var walk func(c *cobra.Command)
	walk = func(c *cobra.Command) {
		line := c.CommandPath()
		if c.Hidden {
			line += " (hidden)"
		}
		c.LocalNonPersistentFlags().VisitAll(func(f *pflag.Flag) {
			if f.Name != "help" && (f.Name != "version" || c != rootCmd) {
				line += " --" + f.Name
			}
		})
		c.PersistentFlags().VisitAll(func(f *pflag.Flag) { line += " [--" + f.Name + "]" })
		lines = append(lines, line)
		subs := slices.Clone(c.Commands())
		slices.SortFunc(subs, func(a, b *cobra.Command) int { return strings.Compare(a.Name(), b.Name()) })
		for i, sub := range subs {
			if i > 0 && subs[i-1].Name() == sub.Name() {
				t.Errorf("%s is registered twice", sub.CommandPath())
			}
			// Cobra's own, which it adds as a command first runs.
			if sub.Name() != "help" && sub.Name() != "completion" {
				walk(sub)
			}
		}
	}
	walk(rootCmd)
	got := strings.Join(lines, "\n") + "\n"
	golden := filepath.Join("testdata", commandsGolden)
	if os.Getenv("CYFR_WRITE_GOLDEN") != "" {
		if err := os.WriteFile(golden, []byte(got), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	want, err := os.ReadFile(golden)
	if err != nil {
		t.Fatal(err)
	}
	if got != string(want) {
		t.Errorf("the registered commands are not %s:\n%s", golden, got)
	}
}
