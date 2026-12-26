// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package operator

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// Node is the homes that commands are done with.
type Node interface {
	Create(ctx context.Context, host string) (string, error)
	SetupLink(ctx context.Context, id string) (string, error)
	Open(ctx context.Context, id string) error
	Close(ctx context.Context, id string) error
	Remove(ctx context.Context, id string) error
	List() ([]homes.Listed, error)
	Stop(ctx context.Context) error
	Bar(ctx context.Context, ids ...string) error
	Unbar(ctx context.Context, ids ...string) (declared []homes.Declared, skipped []string, err error)
	Parts(ctx context.Context) ([]homes.Part, error)
}

// Answer is what the operator's terminal is told, which a setup link may be
// in: it is kept and written down by nobody.
type Answer struct {
	Out  string `json:"out,omitempty"`
	Err  string `json:"err,omitempty"`
	Exit int    `json:"exit"`
}

// Refusal is the answer to a command that is not done, and why.
func Refusal(why error) Answer {
	return Answer{Err: "cyfr-hostd: " + strings.ReplaceAll(why.Error(), "\n", "; ") + "\n", Exit: NotDone}
}

// Misuse is the answer to what is no command.
func Misuse(why error) Answer {
	return Answer{Err: "cyfr-hostd: " + why.Error() + "\n" + Usage, Exit: Misused}
}

// The lines a program finds a new home by.
const (
	idLine   = "CYFR_HOME_ID="
	linkLine = "CYFR_SETUP_LINK="
)

// Run does the command. database is hostd.db, which a snapshot has too.
func Run(ctx context.Context, node Node, database string, c Command) Answer {
	if err := c.check(); err != nil {
		return Refusal(err)
	}
	switch c.Do {
	case "home create":
		return create(ctx, node, c.Host)
	case "home setup-link":
		link, err := node.SetupLink(ctx, c.Homes[0])
		return said(linkLine+link+"\n", err)
	case "home open":
		return said("", node.Open(ctx, c.Homes[0]))
	case "home close":
		return said("", node.Close(ctx, c.Homes[0]))
	case "home remove":
		return said("", node.Remove(ctx, c.Homes[0]))
	case "home list":
		all, err := node.List()
		if err != nil {
			return Refusal(err)
		}
		return list(all, c.JSON)
	case "node stop":
		// A node that has begun to stop opens nothing any more, whoever waits.
		return said("", node.Stop(context.WithoutCancel(ctx)))
	case "node bar":
		return said("", node.Bar(ctx, c.Homes...))
	case "node unbar":
		// Those that were declared are said, and with how many only where that
		// is all: whoever reads it takes nothing else for a restore.
		declared, skipped, err := node.Unbar(ctx, c.Homes...)
		answer := Answer{Out: homes.WriteDeclared(declared)}
		if err != nil {
			answer = Refusal(err)
			answer.Out = homes.WriteDeclaredSoFar(declared)
		}
		if len(skipped) > 0 {
			answer.Err += "cyfr-hostd: not held, and not declared: " + strings.Join(skipped, " ") + "\n"
		}
		return answer
	case "node parts":
		all, err := node.Parts(ctx)
		if err != nil {
			return Refusal(err)
		}
		return parts(all, database, c.JSON)
	}
	panic("there is a command that nothing does: " + c.Do)
}

func said(out string, err error) Answer {
	if err != nil {
		return Refusal(err)
	}
	return Answer{Out: out}
}

// create makes a home and its first link. A home without one is made all the
// same, and its operator is told how to have another.
func create(ctx context.Context, node Node, host string) Answer {
	id, err := node.Create(ctx, host)
	if err != nil {
		return Refusal(err)
	}
	out := idLine + id + "\n"
	link, err := node.SetupLink(ctx, id)
	if err != nil {
		answer := Refusal(fmt.Errorf("the home is made, and no link that sets it up: %w: ask for one by `cyfr-hostd home setup-link %s`", err, id))
		answer.Out = out
		return answer
	}
	return Answer{Out: out + linkLine + link + "\n"}
}

// home is a home in a list, as a program reads it.
type home struct {
	ID       string `json:"id"`
	Host     string `json:"host"`
	State    string `json:"state"`
	Reported bool   `json:"reported"`
	Bytes    int64  `json:"disk_bytes"`
	NextWake *int64 `json:"next_wake"`
}

func list(all []homes.Listed, asJSON bool) Answer {
	rows := make([]home, 0, len(all))
	cells := [][]string{{"ID", "HOST", "STATE", "DISK", "NEXT WAKE"}}
	for _, one := range all {
		row := home{one.ID, one.Host, string(one.State), one.Reported, one.Bytes, one.NextWake}
		rows = append(rows, row)
		state, due := row.State, "-"
		if row.Reported {
			state += ", reported"
		}
		if row.NextWake != nil {
			due = time.UnixMilli(*row.NextWake).UTC().Format(time.RFC3339)
		}
		cells = append(cells, []string{row.ID, row.Host, state, size(row.Bytes), due})
	}
	return printed(rows, cells, asJSON)
}

// size is so many bytes, for a person.
func size(bytes int64) string {
	const unit = 1024
	if bytes < unit {
		return fmt.Sprintf("%d B", bytes)
	}
	left, name := float64(bytes)/unit, 0
	for ; left >= unit && name < len("KMGT")-1; name++ {
		left /= unit
	}
	return fmt.Sprintf("%.1f %ciB", left, "KMGT"[name])
}

// copied is what a snapshot is made of, as a program reads it.
type copied struct {
	Database string `json:"database"`
	Homes    []part `json:"homes"`
}

type part struct {
	ID       string `json:"id"`
	Host     string `json:"host"`
	Home     string `json:"home"`
	Teller   string `json:"teller"`
	Programs string `json:"programs,omitempty"`
}

func parts(all []homes.Part, database string, asJSON bool) Answer {
	whole := copied{Database: database, Homes: make([]part, 0, len(all))}
	cells := [][]string{{"HOME", "PART", "PATH"}, {"-", "database", database}}
	for _, one := range all {
		whole.Homes = append(whole.Homes, part{one.ID, one.Host, one.Home, one.Teller, one.Kept})
		cells = append(cells, []string{one.ID, "home", one.Home}, []string{one.ID, "teller", one.Teller})
		if one.Kept != "" {
			cells = append(cells, []string{one.ID, "programs", one.Kept})
		}
	}
	return printed(whole, cells, asJSON)
}

// printed is one of the two: value for a program, or cells for a person.
func printed(value any, cells [][]string, asJSON bool) Answer {
	var out strings.Builder
	if asJSON {
		text := json.NewEncoder(&out)
		text.SetIndent("", "  ")
		if err := text.Encode(value); err != nil {
			return Refusal(err)
		}
		return Answer{Out: out.String()}
	}
	table := tabwriter.NewWriter(&out, 0, 0, 2, ' ', 0)
	for _, row := range cells {
		fmt.Fprintln(table, strings.Join(row, "\t"))
	}
	_ = table.Flush()
	return Answer{Out: out.String()}
}
