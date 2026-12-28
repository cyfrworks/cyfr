// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strings"
	"testing"

	"github.com/spf13/cobra"
)

// A command whose use names no argument takes none: a word after it that is
// not to be read is refused, never passed over.
func TestACommandThatTakesNoArgumentRefusesOne(t *testing.T) {
	seen := map[string]bool{}
	var walk func(c *cobra.Command)
	walk = func(c *cobra.Command) {
		for _, sub := range c.Commands() {
			walk(sub)
		}
		if !c.HasParent() || !c.Runnable() || c.Use != c.Name() || c.HasSubCommands() || c.DisableFlagParsing || c.Name() == "help" {
			return
		}
		seen[c.CommandPath()] = true
		if c.Args == nil {
			t.Errorf("%s takes any word after it", c.CommandPath())
		} else if err := c.Args(c, []string{"banana"}); err == nil || !strings.Contains(err.Error(), `unknown command "banana" for "`+c.CommandPath()+`"`) {
			t.Errorf("%s banana answered %v", c.CommandPath(), err)
		}
	}
	walk(rootCmd)
	for _, name := range []string{"up", "down", "backup", "update", "uninstall", "access status"} {
		if !seen["cyfr "+name] {
			t.Errorf("cyfr %s was not asked", name)
		}
	}
}

// A mistyped option is answered with the one it is nearest to, and one near to
// none with where they are listed.
func TestAMistypedOptionNamesTheNearest(t *testing.T) {
	t.Setenv(folderVar, t.TempDir())
	for _, c := range []struct {
		args []string
		want string
	}{
		{[]string{"up", "--enterprize"}, "unknown flag: --enterprize. Did you mean `--enterprise`?\nRun 'cyfr up --help' for usage."},
		{[]string{"restore", "--no-strt", "x"}, "unknown flag: --no-strt. Did you mean `--no-start`?\nRun 'cyfr restore --help' for usage."},
		{[]string{"access", "browser", "domain", "--acme", "a@b.example"}, "unknown flag: --acme. Did you mean `--acme-email`?\nRun 'cyfr access browser --help' for usage."},
		{[]string{"up", "--banana"}, "unknown flag: --banana\nRun 'cyfr up --help' for usage."},
		{[]string{"access", "browser", "domain", "--domain"}, "flag needs an argument: --domain\nRun 'cyfr access browser --help' for usage."},
	} {
		if err := runCommandLine(t, c.args...); err == nil || err.Error() != c.want {
			t.Errorf("cyfr %s answered %v, want %q", strings.Join(c.args, " "), err, c.want)
		}
	}
}

// A word that is no command is answered with the command that takes it, or
// the one it is nearest to, and with the help of the command it was typed after.
func TestAWordThatIsNoCommandNamesTheOneMeant(t *testing.T) {
	access, _, err := rootCmd.Find([]string{"access"})
	if err != nil {
		t.Fatal(err)
	}
	up, _, err := rootCmd.Find([]string{"up"})
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		after *cobra.Command
		word  string
		want  string
	}{
		{access, "domain", ". Did you mean `cyfr access browser domain`?\nRun 'cyfr access --help' for usage."},
		{access, "on", ". Did you mean `cyfr access link on` or `cyfr access screen on`?\nRun 'cyfr access --help' for usage."},
		{access, "brwser", ". Did you mean `cyfr access browser`?\nRun 'cyfr access --help' for usage."},
		{access, "", "\nRun 'cyfr access --help' for usage."},
		{access, "banana", "\nRun 'cyfr access --help' for usage."},
		{rootCmd, "bakup", ". Did you mean `cyfr backup`?\nRun 'cyfr --help' for usage."},
		{up, "banana", "\nRun 'cyfr up --help' for usage."},
	} {
		refused := cobra.NoArgs(c.after, []string{c.word})
		if got, want := wordRefused(c.after, refused), refused.Error()+c.want; got.Error() != want {
			t.Errorf("%s %s answered %q, want %q", c.after.CommandPath(), c.word, got, want)
		}
	}
	if got := wordRefused(up, nil); got != nil {
		t.Errorf("a command that did not fail answered %v", got)
	}
}

// How far one word is from another is what is to change to make it.
func TestEdits(t *testing.T) {
	for _, c := range []struct {
		a, b string
		want int
	}{{"", "", 0}, {"", "abc", 3}, {"abc", "", 3}, {"start", "strt", 1}, {"kitten", "sitting", 3}, {"same", "same", 0}} {
		if got := edits(c.a, c.b); got != c.want {
			t.Errorf("%q to %q takes %d, want %d", c.a, c.b, got, c.want)
		}
	}
}
