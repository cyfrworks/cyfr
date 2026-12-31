// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// flagRefused is err, a command line of c whose flags do not read, with the
// nearest flag c has to one it does not, and where its flags are listed.
func flagRefused(c *cobra.Command, err error) error {
	var unknown *pflag.NotExistError
	if !errors.As(err, &unknown) {
		return usageAt(c, err)
	}
	var flags []string
	c.Flags().VisitAll(func(f *pflag.Flag) {
		if !f.Hidden {
			flags = append(flags, f.Name)
		}
	})
	if near := nearest(unknown.GetSpecifiedName(), flags); near != "" {
		err = fmt.Errorf("%w. Did you mean `--%s`?", err, near)
	}
	return usageAt(c, err)
}

// usageAt is err with where c's own usage is.
func usageAt(c *cobra.Command, err error) error {
	return fmt.Errorf("%w\nRun '%s --help' for usage.", err, c.CommandPath())
}

// unknownWord is cobra's refusal of a word no command takes, the word quoted
// in it.
var unknownWord = regexp.MustCompile(`^unknown command ("(?:[^"\\]|\\.)*") for `)

// wordRefused is err, c's refusal, where a word typed after c is none of its
// commands and nothing it takes, with the command that takes it, or the one
// nearest to it, and c's own help.
func wordRefused(c *cobra.Command, err error) error {
	if err == nil {
		return nil
	}
	quoted := unknownWord.FindStringSubmatch(err.Error())
	if quoted == nil {
		return err
	}
	word, _ := strconv.Unquote(quoted[1])
	if meant := commandsMeant(c, word); len(meant) > 0 {
		err = fmt.Errorf("%w. Did you mean `%s`?", err, strings.Join(meant, "` or `"))
	}
	return usageAt(c, err)
}

// commandsMeant are the commands under c that word stands for: each that
// takes it as its own word, else the one whose name is nearest to it.
func commandsMeant(c *cobra.Command, word string) []string {
	var takes, names []string
	for _, sub := range c.Commands() {
		if !sub.IsAvailableCommand() {
			continue
		}
		names = append(names, sub.Name())
		// A command's words are in its use: browser <none|tailnet|domain|proxy>.
		_, words, takesOne := strings.Cut(sub.Use, "<")
		if takesOne && slices.Contains(strings.Split(strings.TrimSuffix(words, ">"), "|"), word) {
			takes = append(takes, sub.CommandPath()+" "+word)
		}
	}
	if len(takes) > 0 {
		return takes
	}
	if near := nearest(word, names); near != "" {
		return []string{c.CommandPath() + " " + near}
	}
	return nil
}

// nearest is the one of names closest to typed, "" where it differs from each by
// more than a third of its letters and begins none of them.
func nearest(typed string, names []string) string {
	best, at := "", 0
	for _, name := range names {
		d := edits(typed, name)
		near := d <= max(1, len(name)/3) || len(typed) >= 3 && strings.HasPrefix(name, typed)
		if near && (best == "" || d < at) {
			best, at = name, d
		}
	}
	return best
}

// edits is how many letters added, taken away or changed make a of b.
func edits(a, b string) int {
	row := make([]int, len(b)+1)
	for j := range row {
		row[j] = j
	}
	for i := range len(a) {
		diagonal := row[0]
		row[0] = i + 1
		for j := range len(b) {
			changed := diagonal
			if a[i] != b[j] {
				changed++
			}
			diagonal = row[j+1]
			row[j+1] = min(changed, row[j]+1, row[j+1]+1)
		}
	}
	return row[len(b)]
}
