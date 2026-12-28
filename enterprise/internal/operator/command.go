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
	"bufio"
	"errors"
	"flag"
	"fmt"
	"io"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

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

// Command is one thing an operator asks for.
type Command struct {
	// Do is its name, of two words.
	Do string `json:"do"`
	// Host is the name of a new home.
	Host string `json:"host,omitempty"`
	// Homes are the homes it is of, each by its id or by its hostname, as it
	// was typed.
	Homes []string `json:"homes,omitempty"`
	// JSON is an answer for a program to read.
	JSON bool `json:"json,omitempty"`
	// Yes is the word of whoever has a home deleted that it is meant, and
	// Confirm the hostname they typed for it when they were asked.
	Yes     bool   `json:"yes,omitempty"`
	Confirm string `json:"confirm,omitempty"`
}

// command is one there is: how it is typed, what follows it, and what it
// does, in a line and in full.
type command struct {
	name, typed string
	// least and most are how many homes follow it.
	least, most int
	// address is a new home's, asked an answer for a program, and sure the
	// word that a home is to be deleted.
	address, asked, sure bool
	// changes is whether it does anything to a home, which is written down
	// by whoever does it.
	changes    bool
	does, more string
}

const every = 1 << 30

var all = []command{
	{
		name: "home create", typed: "home create --address https://NAME", address: true, changes: true,
		does: "make a home, and print its id and a link that sets it up",
		more: `Makes a new home at the name, closed, and prints its id (CYFR_HOME_ID=) and
a link that sets it up (CYFR_SETUP_LINK=). Whoever opens the link first is the
home's first person and administers it: give it to them alone.

NAME is the hostname the home is reached at, in lower case, with no port and
no path after it. It has a dot in it, is no IP address, and is neither
localhost nor under it. No two homes have one name.`,
	},
	{
		name: "home setup-link", typed: "home setup-link HOME", least: 1, most: 1, changes: true,
		does: "print a new link that sets the home up; whoever opens it administers the home",
		more: `Prints a new link that sets the home up (CYFR_SETUP_LINK=). With it the
link before is void. Whoever opens the link administers the home, also where
the home has people already: it is printed once and kept nowhere, so give it
to them alone.

The home is closed while the link is made, and opens again as it is asked
for. A home whose restore was declared opens once before its link is made,
which takes a cyfr-hostd that serves the homes: start it first. A barred home
has no link: ` + "`node unbar`" + ` ends that.`,
	},
	{
		name: "home open", typed: "home open HOME", least: 1, most: 1, changes: true,
		does: "open the home, whatever closed it, unless it is barred",
		more: `Opens the home and answers once it is open, whatever it ended with before.
A home that is reported, which stays shut after a fault until its operator
has seen to it, is released by this. Where the home does not open, why is
said. It takes a cyfr-hostd that serves the homes.

A barred home is not opened: ` + "`node unbar`" + ` ends that.`,
	},
	{
		name: "home close", typed: "home close HOME", least: 1, most: 1, changes: true,
		does: "close the home until it is asked for or due",
		more: `Drains the home and answers once no process of it is left. The next request
for its name opens it again, and so does work of its own that is due: ` + "`home list`" + `
shows when.`,
	},
	{
		name: "home remove", typed: "home remove HOME [--yes]", least: 1, most: 1, sure: true, changes: true,
		does: "delete the home and all it has",
		more: `Deletes the home with all it has: its folders, what its programs kept, its
users and its certificate. Nothing but a snapshot brings it back. A home that
is open is closed for it first.

At a terminal it asks for the home's hostname before anything is deleted.
--yes is that answer where a program asks, and without either nothing is
removed. It prints the id and the hostname of the home it removed.

A barred home is not removed: ` + "`node unbar`" + ` ends that.`,
	},
	{
		name: "home list", typed: "home list [--json]", asked: true,
		does: "print every home, its state, its size and when it wakes next",
		more: `Prints every home by its hostname: its id, its state, what its folders hold
on the disk, and when it wakes next.

STATE is closed, waking, open, draining, barred (held for a restore), moving,
or removed (not all of it is gone yet: ` + "`home remove`" + ` takes the rest away).
"reported" beside it is a home that ended in a way its operator has to see
to: it stays shut for everybody until ` + "`home open`" + ` releases it.

NEXT WAKE is when the home opens by itself for work of its own that is due
then, as a schedule is, and "-" where nothing is due.

--json prints the same for a program: id, host, state, reported, disk_bytes,
and next_wake in Unix milliseconds or null.`,
	},
	{
		name: "node status", typed: "node status [--json]", asked: true,
		does: "print whether a cyfr-hostd serves, the homes by state and whether the account directory answers",
		more: `Prints whether a cyfr-hostd serves the homes or none does, how many homes
are in each state, whether the account directory answers, and how many
requests came for a hostname that no home has.

The account directory is asked by cyfr-hostd itself as it starts and every
minute after, with nothing of any home. While it does not answer, nobody
signs in to a home or sets one up. A node that serves nobody does not ask.

The requests for an unknown hostname are counted since cyfr-hostd began to
serve, and which names they asked for is kept nowhere. A count that grows
fast is a proxy or a name that leads here by mistake.

--json prints the same for a program.`,
	},
	{
		name: "node stop", typed: "node stop",
		does: "close every home and end the cyfr-hostd that serves them",
		more: `Closes every home, ends the cyfr-hostd that serves them and answers once it
is gone. Where none serves it says so, and changes nothing.`,
	},
	{
		name: "node bar", typed: "node bar [HOME ...]", most: every, changes: true,
		does: "hold every home, or these, for a restore",
		more: `Closes every home, or the ones named, and holds each for a restore of its
files from a snapshot. Nobody opens a barred home, it has no setup link, and
it is not removed.

The only way out is ` + "`node unbar`" + `, which declares a restore. That signs
every person of the home out, and suspends their credentials, paired chats,
schedules, webhooks and feeds until each person turns them on again. Bar a
home only to restore it.`,
	},
	{
		name: "node unbar", typed: "node unbar [HOME ...]", most: every, changes: true,
		does: "declare the restore of every home that is held, or of these: it signs everybody out",
		more: `Declares that each barred home, or each one named, was restored, and lets
it be opened again. It prints the restore's id for each
(CYFR_RESTORE_ID=home:restore), and last how many were declared
(CYFR_RESTORE_DECLARED=). Where there are homes and none is barred, it fails.

A declared restore is run as the home opens next. It signs every person out,
ends their devices, shares, invitations and setup links, and suspends every
credential, paired chat, schedule, webhook and feed until its person turns
it on again. That is so whether or not the home's files were changed while it
was barred, which cyfr-hostd cannot know.`,
	},
	{
		name: "node parts", typed: "node parts [--json]", asked: true,
		does: "print the paths a snapshot is made of, once nothing serves the homes",
		more: `Prints the paths a snapshot of the node is made of: hostd.db and, for each
home, its folder, its teller's, and what its programs kept. It answers only
while no cyfr-hostd serves the homes and none of it can change: ` + "`node stop`" + `
first.

--json prints the same for a program.`,
	},
}

// commands are those there are, by name.
var commands = func() map[string]command {
	named := make(map[string]command, len(all))
	for _, one := range all {
		named[one.name] = one
	}
	return named
}()

// others are what is typed with one word, which this package does none of.
var others = [][2]string{
	{"serve --directory URL [...]", "serve the homes: `cyfr-hostd serve --help` says how"},
	{"version", "print which cyfr-hostd this is"},
	{"help [COMMAND]", "print this, or what one command does"},
}

// What a text of help ends with: how a home is named, where the command is
// of one, and the option that every command has.
const (
	namedBy = "HOME is a home's id, or its hostname.\n"
	rootIs  = "--root FOLDER is the folder of hostd.db and of the homes (default " + DefaultRoot + ").\n"
)

// Usage is what there is to type.
var Usage = func() string {
	var text strings.Builder
	text.WriteString("usage: cyfr-hostd <command> [--root FOLDER]\n")
	line := func(typed, does string) { fmt.Fprintf(&text, "  %-36s %s\n", typed, does) }
	group := ""
	for _, one := range all {
		if of, _, _ := strings.Cut(one.name, " "); of != group {
			group = of
			text.WriteString("\n")
		}
		line(one.typed, one.does)
	}
	text.WriteString("\n")
	for _, other := range others {
		line(other[0], other[1])
	}
	text.WriteString("\n" + namedBy + rootIs + "`cyfr-hostd COMMAND --help` says more of one command.\n")
	return text.String()
}()

// help is what is said of one command.
func (c command) help() Help {
	ends := rootIs
	if c.most > 0 {
		ends = namedBy + rootIs
	}
	return Help("usage: cyfr-hostd " + c.typed + " [--root FOLDER]\n\n" + c.more + "\n\n" + ends)
}

// follows are the second words there are after a first, as they are listed.
func follows(group string) (words []string) {
	for _, one := range all {
		if of, word, _ := strings.Cut(one.name, " "); of == group {
			words = append(words, word)
		}
	}
	return words
}

// groupHelp is what is said of the commands that begin with one word.
func groupHelp(group string) Help {
	var text strings.Builder
	text.WriteString("usage: cyfr-hostd " + group + " <" + strings.Join(follows(group), "|") + "> [--root FOLDER]\n\n")
	for _, one := range all {
		if strings.HasPrefix(one.name, group+" ") {
			fmt.Fprintf(&text, "  %-36s %s\n", one.typed, one.does)
		}
	}
	text.WriteString("\n" + namedBy + rootIs + "`cyfr-hostd " + group + " COMMAND --help` says more of one command.\n")
	return Help(text.String())
}

// Help is what was asked for in the place of a command: the text that says
// how one command is typed and what it does, or all of them. It is that text
// however it is printed.
type Help string

func (h Help) Error() string { return string(h) }

// misuse is what was typed that is no command, and how the command it was
// meant for is typed, where it was meant for one.
type misuse struct{ why, typed string }

func (m *misuse) Error() string { return m.why }

// ErrNotMeant is of a home that is not deleted, since whoever was asked for
// its hostname typed none.
var ErrNotMeant = errors.New("no hostname was typed, and nothing is removed")

// Changes is whether the command does anything to a home, which is written
// down where it is done.
func (c Command) Changes() bool { return commands[c.Do].changes }

// isHelp is whether the word asks what there is to type.
func isHelp(word string) bool { return slices.Contains([]string{"--help", "-help", "-h"}, word) }

// Read is the command that was typed, and the hosting root it is of. It is a
// Help where that is what was asked for.
func Read(args []string) (c Command, root string, err error) {
	if len(args) == 0 {
		return c, "", &misuse{why: "nothing is asked for"}
	}
	if args[0] == "help" || isHelp(args[0]) {
		return c, "", asked(args[1:])
	}
	if len(follows(args[0])) == 0 {
		return c, "", &misuse{why: fmt.Sprintf("there is no command %q", args[0])}
	}
	if len(args) == 1 {
		return c, "", &misuse{why: fmt.Sprintf("`%s` is followed by one of %s", args[0], strings.Join(follows(args[0]), ", "))}
	}
	if isHelp(args[1]) {
		return c, "", groupHelp(args[0])
	}
	c.Do = args[0] + " " + args[1]
	about, known := commands[c.Do]
	if !known {
		return c, "", &misuse{why: fmt.Sprintf("there is no command %q: `%s` is followed by one of %s", c.Do, args[0], strings.Join(follows(args[0]), ", "))}
	}
	if slices.ContainsFunc(args[2:], isHelp) {
		return c, "", about.help()
	}
	wrong := func(why error) (Command, string, error) { return c, "", &misuse{Dashes(why).Error(), about.typed} }
	flags := flag.NewFlagSet(c.Do, flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.StringVar(&root, "root", DefaultRoot, "")
	var address string
	if about.address {
		flags.StringVar(&address, "address", "", "")
	}
	if about.asked {
		flags.BoolVar(&c.JSON, "json", false, "")
	}
	if about.sure {
		flags.BoolVar(&c.Yes, "yes", false, "")
	}
	// A flag may come before a home and after it.
	for rest := args[2:]; ; {
		if err := flags.Parse(rest); err != nil {
			return wrong(err)
		}
		if rest = flags.Args(); len(rest) == 0 {
			break
		}
		c.Homes, rest = append(c.Homes, rest[0]), rest[1:]
		if len(rest) == 0 {
			break
		}
	}
	if about.address {
		if c.Host, err = hostOf(address); err != nil {
			return wrong(err)
		}
	}
	if err := c.check(); err != nil {
		return wrong(err)
	}
	if !filepath.IsAbs(root) {
		return wrong(errors.New("--root is a path from the root"))
	}
	return c, filepath.Clean(root), nil
}

// asked is what `help` is answered with, whatever follows it: all there is
// to type, what one command does, or that there is no such command.
func asked(of []string) error {
	switch {
	case len(of) == 0:
		return Help(Usage)
	case len(of) == 1 && len(follows(of[0])) > 0:
		return groupHelp(of[0])
	}
	if about, known := commands[strings.Join(of, " ")]; known {
		return about.help()
	}
	return &misuse{why: fmt.Sprintf("there is no command %q", strings.Join(of, " "))}
}

// What the flag package says of an option that was typed wrong, which names
// it with one dash.
var (
	unknown  = regexp.MustCompile(`^flag provided but not defined: -(.+)$`)
	unvalued = regexp.MustCompile(`^flag needs an argument: -(.+)$`)
	misread  = regexp.MustCompile(`^invalid (?:boolean )?value (".*") for (?:flag )?-([a-z-]+): (.*)$`)
)

// Dashes is what the flag package says of an option that was typed wrong, in
// this program's words, and with the option spelled as the help spells it:
// with two dashes.
func Dashes(why error) error {
	said := why.Error()
	said = unknown.ReplaceAllString(said, "there is no option --$1 here")
	said = unvalued.ReplaceAllString(said, "--$1 is followed by its value")
	said = misread.ReplaceAllString(said, "--$2 is not $1: $3")
	return errors.New(said)
}

// check fails unless it is a command there is, of as many homes as that is
// of, whoever has sent it.
func (c Command) check() error {
	about, known := commands[c.Do]
	if !known {
		return fmt.Errorf("there is no command %q", c.Do)
	}
	if len(c.Homes) < about.least || len(c.Homes) > about.most {
		return fmt.Errorf("`%s` is of %s", c.Do, map[bool]string{true: "one home, by its id or its hostname", false: "no home"}[about.least == 1])
	}
	for _, named := range c.Homes {
		if !homes.IsID(named) && !homes.IsName(named) {
			return fmt.Errorf("%q is neither a home's id, which is 16 letters and digits as abcdefghijklmnop is, nor a hostname, as home.example is", named)
		}
	}
	if c.JSON && !about.asked {
		return fmt.Errorf("`%s` has no answer for a program", c.Do)
	}
	if (c.Yes || c.Confirm != "") && !about.sure {
		return fmt.Errorf("`%s` asks for no word that it is meant", c.Do)
	}
	if !about.address && c.Host != "" {
		return fmt.Errorf("`%s` is of no new home's name", c.Do)
	}
	if about.address {
		return homes.NewName(c.Host)
	}
	return nil
}

// hostOf is the name in a new home's address, which is https:// and that
// name. What is wrong with another is said, by the rule it breaks.
func hostOf(address string) (string, error) {
	host, isHTTPS := strings.CutPrefix(address, "https://")
	switch {
	case address == "":
		return "", errors.New("--address is needed: https:// and the home's name, as https://home.example is")
	case !isHTTPS:
		return "", fmt.Errorf("--address begins with https://, and %q does not", address)
	case strings.ContainsAny(host, "/?#"):
		return "", fmt.Errorf("--address ends with the home's name, and %q has a path after it", address)
	case strings.Contains(host, "@"):
		return "", fmt.Errorf("--address names no user, and %q does", address)
	case strings.ContainsAny(host, ":[]"):
		return "", fmt.Errorf("--address is a name with no port, and no IP address, and %q is not", address)
	}
	if err := homes.NewName(host); err != nil {
		return "", fmt.Errorf("--address: %w", err)
	}
	return host, nil
}

// Confirmed has whoever deletes a home say that it is meant, before anything
// is asked of the node: by --yes, or at a terminal by the home's hostname,
// which is asked for at says and read from in. The node holds what was typed
// to the home's own. Where nobody can be asked the command is none.
func (c *Command) Confirmed(terminal bool, in io.Reader, says io.Writer) error {
	about := commands[c.Do]
	if !about.sure || c.Yes {
		return nil
	}
	if !terminal {
		return &misuse{fmt.Sprintf("`%s` deletes the home and all it has: --yes says that it is meant, where no terminal asks", c.Do), about.typed}
	}
	fmt.Fprintf(says, "cyfr-hostd: `%s %s` deletes the home and all it has, and nothing but a snapshot brings it back.\nType the home's hostname to delete it: ", c.Do, c.Homes[0])
	typed, _ := bufio.NewReader(in).ReadString('\n')
	if c.Confirm = strings.TrimSpace(typed); c.Confirm == "" {
		return ErrNotMeant
	}
	return nil
}
