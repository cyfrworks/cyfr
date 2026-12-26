// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package operator is what a node's operator has done with its homes: the
// commands as they are typed, what each does, and what it prints. A command
// is done by the cyfr-hostd that serves the node, which it reaches by a
// socket that is root's alone, and where none serves by itself.
//
// testdata/commands.json pins every command's name, flags and output, for
// whoever builds on them.
package operator

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"net/url"
	"path/filepath"
	"regexp"
	"slices"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// The exits a command has.
const (
	Done    = 0
	NotDone = 1
	Misused = 64
)

// DefaultRoot is the hosting root where nobody names another.
const DefaultRoot = "/var/lib/cyfr-hostd"

// Usage is what there is to type.
const Usage = `usage: cyfr-hostd <command> [--root FOLDER]

  home create --address https://NAME   make a home, and print its id and a link that sets it up
  home setup-link ID                   print a new link that sets the home up; the last one is void
  home open ID                         open the home, whatever closed it
  home close ID                        close the home until it is asked for or due
  home remove ID                       delete a closed home and all it has
  home list [--json]                   print every home, its state, its size and when it is due

  node stop                            close every home and end the cyfr-hostd that serves them
  node bar [ID ...]                    hold every home, or these, for a restore
  node unbar [ID ...]                  declare the restore of every home that is held, or of these
  node parts [--json]                  print the paths a snapshot is made of, once nothing serves the homes

  serve ...                            serve the homes: see cyfr-hostd serve --help
`

// Command is one thing an operator asks for.
type Command struct {
	// Do is its name, of two words.
	Do string `json:"do"`
	// Host is the name of a new home.
	Host string `json:"host,omitempty"`
	// Homes are the ids of the homes it is of.
	Homes []string `json:"homes,omitempty"`
	// JSON is an answer for a program to read.
	JSON bool `json:"json,omitempty"`
}

// takes is what follows a command: how many ids, from least to most.
type takes struct {
	least, most    int
	address, asked bool
}

const every = 1 << 30

var commands = map[string]takes{
	"home create":     {address: true},
	"home setup-link": {least: 1, most: 1},
	"home open":       {least: 1, most: 1},
	"home close":      {least: 1, most: 1},
	"home remove":     {least: 1, most: 1},
	"home list":       {asked: true},
	"node stop":       {},
	"node bar":        {most: every},
	"node unbar":      {most: every},
	"node parts":      {asked: true},
}

var isID = regexp.MustCompile(`^[a-z2-7]{16}$`)

// Read is the command that was typed, and the hosting root it is of. It is
// flag.ErrHelp where that is what was asked for.
func Read(args []string) (c Command, root string, err error) {
	if len(args) > 0 && slices.Contains([]string{"help", "--help", "-help", "-h"}, args[0]) {
		return c, "", flag.ErrHelp
	}
	if len(args) < 2 {
		return c, "", errors.New("a command has two words")
	}
	c.Do = args[0] + " " + args[1]
	follows, known := commands[c.Do]
	if !known {
		return c, "", fmt.Errorf("there is no command %q", c.Do)
	}
	flags := flag.NewFlagSet(c.Do, flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.StringVar(&root, "root", DefaultRoot, "")
	var address string
	if follows.address {
		flags.StringVar(&address, "address", "", "")
	}
	if follows.asked {
		flags.BoolVar(&c.JSON, "json", false, "")
	}
	// A flag may come before an id and after it.
	for rest := args[2:]; ; {
		if err := flags.Parse(rest); err != nil {
			return c, "", err
		}
		if rest = flags.Args(); len(rest) == 0 {
			break
		}
		c.Homes, rest = append(c.Homes, rest[0]), rest[1:]
		if len(rest) == 0 {
			break
		}
	}
	if follows.address {
		if c.Host, err = hostOf(address); err != nil {
			return c, "", err
		}
	}
	if err := c.check(); err != nil {
		return c, "", err
	}
	if !filepath.IsAbs(root) {
		return c, "", errors.New("--root is a path from the root")
	}
	return c, filepath.Clean(root), nil
}

// check fails unless it is a command there is, of as many homes as that is
// of, whoever has sent it.
func (c Command) check() error {
	follows, known := commands[c.Do]
	if !known {
		return fmt.Errorf("there is no command %q", c.Do)
	}
	if len(c.Homes) < follows.least || len(c.Homes) > follows.most {
		return fmt.Errorf("`%s` is of %s", c.Do, map[bool]string{true: "one home, by its id", false: "no home"}[follows.least == 1])
	}
	for _, id := range c.Homes {
		if !isID.MatchString(id) {
			return fmt.Errorf("%q is no home's id", id)
		}
	}
	if c.JSON && !follows.asked {
		return fmt.Errorf("`%s` has no answer for a program", c.Do)
	}
	if follows.address != (c.Host != "") {
		return fmt.Errorf("`%s` is of a new home's name, or of none", c.Do)
	}
	return nil
}

// hostOf is the name in a home's address, which is that and https.
func hostOf(address string) (string, error) {
	at, err := url.Parse(address)
	if err != nil || at.Scheme != "https" || address != "https://"+at.Host || !homes.IsName(at.Host) {
		return "", fmt.Errorf("--address is https:// and a name in lower case, and not %q", address)
	}
	return at.Host, nil
}
