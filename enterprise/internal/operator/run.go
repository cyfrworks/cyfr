// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package operator

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"slices"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/place"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/standby"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
	"github.com/cyfrworks/cyfr/enterprise/internal/transfer"
)

// Node is the homes that commands are done with. A home is found by what
// its operator names it by, and all else is done with its id.
type Node interface {
	Find(named string) (homes.Found, error)
	Create(ctx context.Context, host string) (string, error)
	SetupLink(ctx context.Context, id string) (string, error)
	Open(ctx context.Context, id string) error
	Close(ctx context.Context, id string) error
	Replicate(ctx context.Context, id string) error
	// Remove deletes a home. at is the node that has it by its claim, where only what was here
	// of it is deleted. last is their word that a keyring may go that may be the last which opens the home,
	// without which that is homes.ErrLast.
	Remove(ctx context.Context, id string, last bool) (at string, err error)
	List() []homes.Listed
	Status() Status
	Stop(ctx context.Context) error
	Bar(ctx context.Context, ids ...string) (held []string, err error)
	Unbar(ctx context.Context, ids ...string) (homes.Unbarred, error)
	// Trusts has the other nodes be trusted again that are held since hostd.db was put
	// back, once no home is, and is their ids.
	Trusts() (nodes []string, err error)
	Parts(ctx context.Context) ([]homes.Part, error)

	// Identity is what the other nodes of the hosting group know this one by, and
	// Nodes are those that this one trusts.
	Identity() (Identity, error)
	Nodes() ([]place.Listed, error)
	// Trust has a node be trusted, and be asked at the address where one is said.
	Trust(id, key, at string) error
	// Untrust is of one that is trusted no more, and kept are the homes of which something
	// stays here by that one's word, which is nobody's before Rebind.
	Untrust(ctx context.Context, id string) (kept []string, err error)
	// Rebind has a home of another node, that keeps something here, be placed here by the
	// word of the node from now on.
	Rebind(ctx context.Context, home, node string) error
	// Drain has nothing new come to this node, as one that runs virtual machines, or has
	// it be as any other again. Drained fails unless a node says itself that it is
	// drained and rid of all it had, which this one is by being asked.
	Drain(ctx context.Context, is bool) error
	Drained(ctx context.Context, id string) error
	// Transfer has a home go to another node, and is the transfer's id. Transfers
	// are all there are and were, and Abandon has nothing come of one.
	Transfer(ctx context.Context, id, to string, without bool) (string, error)
	Transfers() ([]transfer.Listed, error)
	// Abandon is what becomes of the home by that. meant is the word that it may be taken
	// from another node, or be kept from there, without which that is transfer.Unmeant.
	Abandon(ctx context.Context, id string, meant bool) (is string, err error)
	// Appoint has another node stand by for a home of this one's, and Clear has none
	// do any more. Standbys are all there are and were, and TakeOver has a home be
	// this node's that it stands by for.
	Appoint(ctx context.Context, id, node string) error
	// Clear is what becomes of what is here of the home, where that stays.
	Clear(ctx context.Context, id string) (told string, err error)
	Standbys() ([]standby.Listed, error)
	TakeOver(ctx context.Context, id string) error
}

// Identity is a node's id, and the public key that it is of.
type Identity struct{ ID, Key string }

// Status is what a node says of itself, and nothing of what is in a home.
type Status struct {
	// Serving is whether it is a cyfr-hostd that serves the homes, and not a
	// command that found none.
	Serving bool
	// States is how many homes are in each state, and Reported how many of
	// them stay shut until their operator opens them.
	States   map[store.State]int
	Reported int
	// Held is what is held yet of a hostd.db that was put back. Again is a node that has to
	// do with no other before it is started again: something was held as it started, and
	// nothing is any more.
	Held  store.Found
	Again bool
	// Directory is the account directory every home is told of.
	Directory Directory
	// Unknown is how many requests came for a hostname no home has, since the
	// node began to serve.
	Unknown int64
	// Runs is what the node says of itself as one that runs virtual machines for the
	// group's homes, or nil where it runs none, and Unmeasured why it cannot say.
	Runs       *store.Node
	Unmeasured error
}

// Directory is whether the account directory answers the node that asks it.
type Directory struct {
	URL string
	// Asked is whether it was asked, which a node that serves nobody does not
	// do, and Answers whether it answered when it was asked last. Since is
	// when that began to be so, and Why what failed where it did not answer.
	Asked, Answers bool
	Since          time.Time
	Why            string
}

// Answer is what the operator's terminal is told, which a setup link may be
// in: it is kept and written down by nobody.
type Answer struct {
	Out string `json:"out,omitempty"`
	Err string `json:"err,omitempty"`
	// Asks is what the command would come to, where it is done only once the operator says that this
	// is meant.
	Asks string `json:"asks,omitempty"`
	Exit int    `json:"exit"`
}

// Refusal is the answer to a command that is not done, and why.
func Refusal(why error) Answer {
	said := why.Error()
	if !errors.As(why, new(unsettled)) {
		said = strings.ReplaceAll(said, "\n", "; ") // Several errors, each on a line.
	}
	return Answer{Err: "cyfr-hostd: " + said + "\n", Exit: NotDone}
}

// Misuse is the answer to what is no command: why, and how the command it
// was meant for is typed, or where every command is listed.
func Misuse(why error) Answer {
	said := "cyfr-hostd: " + why.Error() + "\n"
	if wrong := new(misuse); errors.As(why, &wrong) && wrong.usage != "" {
		said += "usage: cyfr-hostd " + wrong.usage + "\n"
	} else {
		said += "`cyfr-hostd help` lists the commands\n"
	}
	return Answer{Err: said, Exit: Misused}
}

// leaving is the home that this node takes away, by its id or its hostname, as one that it
// stands by for no more: it may have no row of its own by then. Else it is why it is not found.
func leaving(node Node, named string, why error) (homes.Found, error) {
	all, err := node.Standbys()
	if err != nil {
		return homes.Found{}, err
	}
	for _, one := range all {
		if one.State == store.StandbyLeaving && (one.Home == named || one.Host == named) {
			return homes.Found{ID: one.Home, Host: one.Host}, nil
		}
	}
	return homes.Found{}, why
}

// The lines a program finds a new home by.
const (
	idLine   = "CYFR_HOME_ID="
	linkLine = "CYFR_SETUP_LINK="
)

// And those by which it finds a transfer, and a node.
const (
	transferLine = "CYFR_TRANSFER_ID="
	nodeLine     = "CYFR_NODE_ID="
	keyLine      = "CYFR_NODE_KEY="
	drainedLine  = "CYFR_NODE_DRAINED="
)

// What an operator is told beside what a command prints, of what it does
// that cannot be undone.
const (
	barsFor     = "a barred home opens again by `cyfr-hostd node unbar` alone, which declares a restore: that signs every person of the home out, and suspends their credentials, paired chats, schedules, webhooks and feeds until each person turns them on again. `cyfr-hostd home remove` takes one away whose files are lost"
	elsewhere   = "the home %s does not open here, and no restore of it is declared: %s. " + restored.Removes
	fetched     = "the home %s opens here again as somebody comes to it, by what the object storage has of it. No restore of it is declared, and nobody is signed out: what was taken away in it since the backup is taken away there too. If the bucket was put back as well, `cyfr-hostd node bar %s` and then `cyfr-hostd node unbar %s` declare one, once it has opened"
	cutOff      = "the home %s stays barred, and no restore of it is declared: %s. The node that had it before may have it still: `cyfr-hostd node unbar %s` there has it be had back, or says what does"
	keyless     = "the home %s stays barred, and no restore of it is declared: nothing is here that opens it. A node that had it before may have that still: `cyfr-hostd node unbar %s` there has it be had back, or says what does. Or a later backup of this machine has it. If neither does, `cyfr-hostd home remove %s` takes it away for good, with what object storage has of it"
	unasked     = "this cyfr-hostd has no object storage to ask whether a home went to another node since the backup. If one was kept in a bucket by then, type `cyfr-hostd node bar` with it before it opens, start `cyfr-hostd serve` with `--replica-bucket`, and type `cyfr-hostd node unbar` again"
	again       = "this cyfr-hostd started while a restore was under way, and has to do with no other node before it is started again"
	trusts      = "trusted again, as when the backup was made: %s. `cyfr-hostd node untrust` takes out one that is not to be"
	distrusts   = "no other node is trusted yet, since hostd.db was put back: `cyfr-hostd node list` shows them, `cyfr-hostd node untrust` takes out one that is not to be trusted again, and `cyfr-hostd node unbar`, with no home named, has the others be"
	goes        = "the home %s (%s) goes to the node %s, and is deleted here once it is open there: `cyfr-hostd transfer list` says how far it is. Its name has to lead to that node then"
	leads       = "the home %s (%s) is this node's from now on, and its name has to lead here. What the node that had it has of it is taken away by `cyfr-hostd home remove` there"
	hereAlone   = "the home %s (%s) is on the node %s by its claim: only what was here of it is deleted, and nothing of what that node or the object storage has"
	drains      = "nothing new comes to this node from now on: `cyfr-hostd node drained` and its id say when nothing of any home is left here, and before that its machine is not to be taken away"
	administers = "whoever opens this link administers the home %s (%s): give it to them alone. The link before it is void"
)

// Record writes down a command that was done or refused: its name, the ids
// of the homes it was of, and of the node and the transfer if it was of one, and
// how it ended. What it was answered is never written down.
func Record(log *slog.Logger, c Command, of []string, exit int) {
	said := []any{"do", c.Do, "homes", of, "exit", exit}
	if identity.IsID(c.Node) {
		said = append(said, "node", c.Node)
	}
	if transfer.IsID(c.Transfer) {
		said = append(said, "transfer", c.Transfer)
	}
	log.Info("command", said...)
}

// rests is what an operator is told once no home is held for a restore any more, and what
// else that waits for.
func rests(node Node) string {
	switch is := node.Status(); {
	case is.Held.Homes > 0:
		return ""
	case is.Held.Nodes > 0:
		return "cyfr-hostd: " + distrusts + "\n"
	case is.Again:
		return "cyfr-hostd: " + again + "\n"
	}
	return ""
}

// Run does the command, and is its answer and the ids of the homes it was
// of. database is hostd.db, which a snapshot has too.
func Run(ctx context.Context, node Node, database string, c Command) (answer Answer, of []string) {
	if err := c.check(); err != nil {
		return Refusal(err), nil
	}
	found := make([]homes.Found, len(c.Homes))
	of = make([]string, len(c.Homes))
	for i, named := range c.Homes {
		home, err := node.Find(named)
		if err != nil && c.Do == "standby clear" {
			home, err = leaving(node, named, err)
		}
		if err != nil && len(c.Homes) > 1 {
			err = fmt.Errorf("%s: %w", named, err)
		}
		if err != nil {
			return Refusal(err), nil
		}
		found[i], of[i] = home, home.ID
	}
	// What is said of one home names it both ways.
	about := func(did string) string { return fmt.Sprintf("%s %s %s\n", did, found[0].ID, found[0].Host) }
	switch c.Do {
	case "home create":
		return create(ctx, node, c.Host)
	case "home setup-link":
		link, err := node.SetupLink(ctx, of[0])
		if err != nil {
			return Refusal(err), of
		}
		return Answer{Out: linkLine + link + "\n", Err: fmt.Sprintf("cyfr-hostd: "+administers+"\n", found[0].ID, found[0].Host)}, of
	case "home open":
		return said(about("opened"), node.Open(ctx, of[0])), of
	case "home close":
		return said(about("closed"), node.Close(ctx, of[0])), of
	case "home replicate":
		return said(about("replicated"), node.Replicate(ctx, of[0])), of
	case "home remove":
		switch {
		case c.Yes || c.Confirm == found[0].Host:
		case c.Confirm == "":
			return Refusal(errors.New("`home remove` deletes the home and all it has: --yes says that it is meant, and nothing is removed without it")), of
		default:
			return Refusal(fmt.Errorf("%q is not the hostname of the home %s, and nothing is removed", c.Confirm, of[0])), of
		}
		at, err := node.Remove(ctx, of[0], c.Last)
		if errors.Is(err, homes.ErrLast) {
			answer := Refusal(fmt.Errorf("%w. Nothing is removed: --last-keyring says that this is meant too", err))
			answer.Asks = err.Error()
			return answer, of
		}
		answer := said(about("removed"), err)
		if at != "" && err == nil {
			answer.Err += fmt.Sprintf("cyfr-hostd: "+hereAlone+"\n", found[0].ID, found[0].Host, at)
		}
		answer.Err += rests(node)
		return answer, of
	case "home list":
		return list(node.List(), c.JSON), nil
	case "node status":
		return status(node.Status(), c.JSON), nil
	case "node stop":
		// A node that has begun to stop opens nothing any more, whoever waits.
		return said("stopped: every home is closed, and the cyfr-hostd that served them ends\n", node.Stop(context.WithoutCancel(ctx))), nil
	case "node bar":
		// Each home is barred by itself: where one is not, others may be, and
		// what that comes to is said of those all the same.
		held, err := node.Bar(ctx, of...)
		var answer Answer
		if err != nil {
			answer = Refusal(err)
		}
		if len(held) > 0 {
			answer.Err += "cyfr-hostd: " + barsFor + "\n"
		}
		return answer, of
	case "node unbar":
		// Those that were declared are said, and with how many only where that
		// is all: whoever reads it takes nothing else for a restore.
		is, err := node.Unbar(ctx, of...)
		var nodes []string
		if len(of) == 0 && (err == nil || errors.Is(err, homes.ErrNoneHeld)) {
			again, failed := node.Trusts()
			if nodes = again; failed != nil || len(nodes) > 0 {
				err = failed
			}
		}
		answer := Answer{Out: homes.WriteDeclared(is.Declared)}
		if err != nil {
			answer = Refusal(err)
			answer.Out = homes.WriteDeclaredSoFar(is.Declared)
		}
		for _, one := range is.Elsewhere {
			answer.Err += fmt.Sprintf("cyfr-hostd: "+elsewhere+"\n", one.Home, one.Why)
		}
		for _, one := range is.Fetched {
			answer.Err += fmt.Sprintf("cyfr-hostd: "+fetched+"\n", one, one, one)
		}
		for _, one := range is.CutOff {
			answer.Err += fmt.Sprintf("cyfr-hostd: "+cutOff+"\n", one.Home, one.Why, one.Home)
		}
		for _, one := range is.Keyless {
			answer.Err += fmt.Sprintf("cyfr-hostd: "+keyless+"\n", one, one, one)
		}
		if is.Unasked && len(is.Declared) > 0 {
			answer.Err += "cyfr-hostd: " + unasked + "\n"
		}
		if len(is.Skipped) > 0 {
			answer.Err += "cyfr-hostd: not held, and not declared: " + strings.Join(is.Skipped, " ") + "\n"
		}
		if len(nodes) > 0 {
			answer.Err += fmt.Sprintf("cyfr-hostd: "+trusts+"\n", strings.Join(nodes, " "))
		}
		if err == nil {
			answer.Err += rests(node)
		}
		if len(of) == 0 {
			for _, one := range is.Declared {
				of = append(of, one.Home)
			}
			of = append(of, is.Fetched...)
		}
		return answer, of
	case "node parts":
		all, err := node.Parts(ctx)
		if err != nil {
			return Refusal(err), nil
		}
		return parts(all, database, nil, c), nil
	case "home transfer":
		id, err := node.Transfer(ctx, of[0], c.Node, c.Without)
		if err != nil {
			return Refusal(err), of
		}
		return Answer{Out: transferLine + id + "\n", Err: fmt.Sprintf("cyfr-hostd: "+goes+"\n", found[0].ID, found[0].Host, c.Node)}, of
	case "transfer list":
		all, err := node.Transfers()
		if err != nil {
			return Refusal(err), nil
		}
		return transfers(all, c.JSON), nil
	case "transfer abandon":
		all, err := node.Transfers()
		if err != nil {
			return Refusal(err), nil
		}
		for _, one := range all {
			if one.ID == c.Transfer {
				if c.Confirm != "" && c.Confirm != one.Host {
					return Refusal(fmt.Errorf("%q is not the hostname of the home %s, and %w", c.Confirm, one.Home, errNotDone)), []string{one.Home}
				}
				is, err := node.Abandon(ctx, one.ID, c.Yes || c.Confirm != "")
				if unmeant := new(transfer.Unmeant); errors.As(err, &unmeant) {
					answer := Refusal(fmt.Errorf("%w. Nothing is done: --yes says that it is meant", err))
					answer.Asks = err.Error()
					return answer, []string{one.Home}
				}
				answer := said(fmt.Sprintf("abandoned %s: %s %s %s\n", one.ID, one.Home, one.Host, is), err)
				answer.Err += rests(node)
				return answer, []string{one.Home}
			}
		}
		return Refusal(transfer.ErrNone), nil
	case "standby set":
		return said(fmt.Sprintf("set: %s stands by for %s %s\n", c.Node, found[0].ID, found[0].Host), node.Appoint(ctx, of[0], c.Node)), of
	case "standby clear":
		told, err := node.Clear(ctx, of[0])
		done := "cleared:"
		if told != "" {
			done = "cleared, with a copy left:"
		}
		answer := said(about(done), err)
		if told != "" && err == nil {
			answer.Err = fmt.Sprintf("cyfr-hostd: of the home %s (%s) %s\n", found[0].ID, found[0].Host, told)
		}
		return answer, of
	case "standby takeover":
		answer := said(about("took over"), node.TakeOver(ctx, of[0]))
		if answer.Exit == Done {
			answer.Err = fmt.Sprintf("cyfr-hostd: "+leads+"\n", found[0].ID, found[0].Host)
		}
		return answer, of
	case "standby list":
		all, err := node.Standbys()
		if err != nil {
			return Refusal(err), nil
		}
		return standbys(all, c.JSON), nil
	case "node identity":
		is, err := node.Identity()
		if err != nil {
			return Refusal(err), nil
		}
		return Answer{Out: nodeLine + is.ID + "\n" + keyLine + is.Key + "\n"}, nil
	case "node trust":
		return said("trusted "+c.Node+"\n", node.Trust(c.Node, c.Key, c.At)), nil
	case "node untrust":
		kept, err := node.Untrust(ctx, c.Node)
		if err != nil {
			return Refusal(err), nil
		}
		answer := Answer{Out: "not trusted any more: " + c.Node + "\n"}
		for _, home := range kept {
			answer.Err += "cyfr-hostd: what the home " + home + " keeps here stays, and no node has it before `cyfr-hostd node rebind " + home + " NODE` says whose it is\n"
		}
		answer.Err += rests(node)
		return answer, nil
	case "node rebind":
		return said(fmt.Sprintf("rebound: %s is placed here by the word of %s\n", c.Home, c.Node), node.Rebind(ctx, c.Home, c.Node)), []string{c.Home}
	case "node drain":
		answer := said("draining\n", node.Drain(ctx, true))
		if answer.Exit == Done {
			answer.Err = "cyfr-hostd: " + drains + "\n"
		}
		return answer, nil
	case "node undrain":
		return said("draining no more\n", node.Drain(ctx, false)), nil
	case "node drained":
		return said(drainedLine+c.Node+"\n", node.Drained(ctx, c.Node)), nil
	case "node list":
		all, err := node.Nodes()
		if err != nil {
			return Refusal(err), nil
		}
		return nodes(all, c.JSON), nil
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
func create(ctx context.Context, node Node, host string) (Answer, []string) {
	id, err := node.Create(ctx, host)
	if err != nil {
		return Refusal(err), nil
	}
	out := idLine + id + "\n"
	link, err := node.SetupLink(ctx, id)
	if err != nil {
		answer := Refusal(fmt.Errorf("the home is made, and no link that sets it up: %w: ask for one by `cyfr-hostd home setup-link %s`", err, id))
		answer.Out = out
		return answer, []string{id}
	}
	return Answer{Out: out + linkLine + link + "\n"}, []string{id}
}

// home is a home in a list, as a program reads it.
type home struct {
	ID       string `json:"id"`
	Host     string `json:"host"`
	State    string `json:"state"`
	Reported bool   `json:"reported"`
	// Bytes is null where it cannot be said, and Why is the reason then.
	Bytes    *int64 `json:"disk_bytes"`
	Why      string `json:"disk_why,omitempty"`
	NextWake *int64 `json:"next_wake"`
}

func list(all []homes.Listed, asJSON bool) Answer {
	rows := make([]home, 0, len(all))
	cells := [][]string{{"ID", "HOST", "STATE", "DISK", "NEXT WAKE"}}
	for _, one := range all {
		row := home{ID: one.ID, Host: one.Host, State: string(one.State), Reported: one.Reported, NextWake: one.NextWake}
		var disk string
		if one.Unmeasured != nil {
			row.Why = letters.Printed(one.Unmeasured.Error())
			disk = notMeasured + row.Why
		} else {
			row.Bytes, disk = &one.Bytes, size(one.Bytes)
		}
		rows = append(rows, row)
		state, due := row.State, "-"
		if row.Reported {
			state += ", reported"
		}
		if row.NextWake != nil {
			due = at(*row.NextWake)
		}
		cells = append(cells, []string{row.ID, row.Host, state, disk, due})
	}
	return printed(rows, cells, asJSON)
}

// notMeasured is before the reason, where the machine does not say how much there is.
const notMeasured = "not to be measured: "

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

// states are the states a home may be in, as a status counts them.
var states = []store.State{store.Closed, store.Waking, store.Open, store.Draining, store.Barred, store.Moving, store.Standby, store.Removed}

// standing is what a node says of itself, as a program reads it.
type standing struct {
	Serving   bool           `json:"serving"`
	Homes     map[string]int `json:"homes"`
	Reported  int            `json:"reported"`
	Directory directory      `json:"directory"`
	Unknown   int64          `json:"unknown_host_requests"`
	Runs      *runs          `json:"runs"`
	// Held is what a restore waits for yet, or nothing where none is under way.
	Held *held `json:"held,omitempty"`
}

type held struct {
	Homes int `json:"homes"`
	Nodes int `json:"nodes"`
}

// runs is what a node has as one that runs virtual machines, as a program reads it.
type runs struct {
	State           string `json:"state"`
	KVM             bool   `json:"kvm"`
	Capacity        int64  `json:"capacity_bytes"`
	Available       int64  `json:"available_bytes"`
	Reserved        int64  `json:"reserved_bytes"`
	Processors      int64  `json:"cpu_capacity"`
	Active          int64  `json:"active_vms"`
	Hibernated      int64  `json:"hibernated_vms"`
	HibernatedBytes int64  `json:"hibernated_bytes"`
	KeptDisks       int64  `json:"kept_disks"`
	DiskFree        int64  `json:"disk_free_bytes"`
}

func runsOf(n store.Node) runs {
	return runs{string(n.State), n.KVM, n.Capacity, n.Available, n.Reserved, n.Processors, n.Active, n.Hibernated, n.HibernatedBytes, n.KeptDisks, n.DiskFree}
}

// left is how much of its memory a node has for one more, for a person.
func (r runs) left() string {
	if !r.KVM {
		return "no KVM"
	}
	return size(max(0, r.Available-r.Reserved)) + " of " + size(r.Capacity) + " left"
}

// directory is the account directory in it: answers is null where it was
// not asked, and since, in Unix milliseconds, with it.
type directory struct {
	URL     string `json:"url"`
	Answers *bool  `json:"answers"`
	Since   *int64 `json:"since"`
	Why     string `json:"why,omitempty"`
}

func status(is Status, asJSON bool) Answer {
	whole := standing{Serving: is.Serving, Homes: map[string]int{}, Reported: is.Reported, Unknown: is.Unknown, Directory: directory{URL: is.Directory.URL}}
	count, in := 0, []string{}
	for _, state := range states {
		whole.Homes[string(state)] = is.States[state]
		count += is.States[state]
		if is.States[state] > 0 {
			in = append(in, fmt.Sprintf("%d %s", is.States[state], state))
		}
	}
	serves, counted := "stopped: no cyfr-hostd serves these homes", fmt.Sprintf("%d", count)
	if is.Serving {
		serves = "serving"
	}
	if count > 0 {
		counted += ": " + strings.Join(in, ", ")
	}
	if is.Reported > 0 {
		counted += fmt.Sprintf(" (%d reported)", is.Reported)
	}
	asked, unknown := "not asked: a cyfr-hostd that serves the homes asks it", "-"
	if is.Directory.Asked {
		since := is.Directory.Since.UnixMilli()
		whole.Directory.Answers, whole.Directory.Since, whole.Directory.Why = &is.Directory.Answers, &since, is.Directory.Why
		asked = "answers, since " + is.Directory.Since.UTC().Format(time.RFC3339)
		if !is.Directory.Answers {
			asked = "does not answer, since " + is.Directory.Since.UTC().Format(time.RFC3339) + ": " + is.Directory.Why
		}
	}
	if is.Serving {
		unknown = fmt.Sprintf("%d", is.Unknown)
	}
	cells := [][]string{
		{"CYFR-HOSTD", serves},
		{"HOMES", counted},
		{"DIRECTORY", is.Directory.URL + " " + asked},
		{"UNKNOWN-HOST REQUESTS", unknown},
	}
	if is.Held != (store.Found{}) {
		whole.Held = &held{is.Held.Homes, is.Held.Nodes}
		cells = append(cells, []string{"HELD FOR A RESTORE", is.Held.What() + ": `cyfr-hostd node unbar` ends that"})
	}
	switch {
	case is.Unmeasured != nil:
		cells = append(cells, []string{"VIRTUAL MACHINES", notMeasured + letters.Printed(is.Unmeasured.Error())})
	case is.Runs != nil:
		runs := runsOf(*is.Runs)
		whole.Runs = &runs
		cells = append(cells, []string{"VIRTUAL MACHINES", fmt.Sprintf("%s: %d run, %d asleep, %d disks kept, %s", runs.State, runs.Active, runs.Hibernated, runs.KeptDisks, runs.left())})
	}
	return printed(whole, cells, asJSON)
}

// copied is what a snapshot is made of, as a program reads it.
type copied struct {
	Database string `json:"database"`
	// Beside is what is beside it, of a list of what is on the disk.
	Beside []string `json:"beside,omitempty"`
	Homes  []part   `json:"homes"`
}

type part struct {
	ID       string `json:"id"`
	Host     string `json:"host"`
	Home     string `json:"home,omitempty"`
	Teller   string `json:"teller,omitempty"`
	Programs string `json:"programs,omitempty"`
	Bundle   string `json:"bundle,omitempty"`
	// Rest is what else there is of the home, of a list of what is on the disk.
	Rest []string `json:"rest,omitempty"`
}

// Unopened is whether the command is answered without hostd.db where no cyfr-hostd serves: it
// is typed where that may be damaged, or gone.
func (c Command) Unopened() bool { return c.Do == "node stop" || c.OnDisk }

// Idle is the answer to a command that is Unopened, once no cyfr-hostd serves: all is what is
// on the disk of homes, beside what is there beside hostd.db, and stays where programs of other
// nodes' homes keep something, or may.
func Idle(c Command, database string, beside []string, all []homes.Part, stays []string) Answer {
	if err := c.check(); err != nil {
		return Refusal(err)
	}
	if c.Do == "node stop" {
		return Answer{Out: "nothing to stop: no cyfr-hostd serves these homes\n"}
	}
	if c.Stays {
		return staying(stays, c)
	}
	answer := parts(all, database, beside, c)
	for _, path := range stays {
		answer.Err += "cyfr-hostd: " + path + " is for a home that another node has, and is not in the list. Put no backup there: --stays prints each such folder.\n"
	}
	return answer
}

// unsettled is what asks an operator whose homes are, in lines of its own.
type unsettled string

func (u unsettled) Error() string { return string(u) }

// Settled is which homes are this node's own, whose programs' folders go before a backup is put
// back, and where those of other nodes' homes are: nothing is deleted there, or put there.
// Whose a home is hostd.db says, says being what it has written down and unsaid why it says
// nothing, or where it does not the operator does by the command. kept are the homes of which
// there is something to delete or to put back, and at is where. Where nobody says whose one of
// those is it is an error that asks: whoever goes on without an answer deletes what is
// another's, or has what is from the backup, or from since, where it is not to be.
func Settled(c Command, kept []string, at func(id string) string, says store.Owners, unsaid error) (ours, stays []string, err error) {
	for _, id := range c.Theirs {
		if slices.Contains(says.Ours, id) {
			return nil, nil, fmt.Errorf("the home %s is this node's own by hostd.db: type the command again without it after --theirs", id)
		}
	}
	for _, id := range c.Ours {
		if slices.Contains(says.Theirs, id) {
			return nil, nil, fmt.Errorf("the home %s is another node's by hostd.db: type the command again without it after --ours", id)
		}
	}
	once := func(ids ...[]string) []string {
		return slices.Compact(slices.Sorted(slices.Values(slices.Concat(ids...))))
	}
	ours, theirs := once(says.Ours, c.Ours), once(says.Theirs, c.Theirs)
	var open []string
	var asks strings.Builder
	for _, id := range once(kept) {
		if slices.Contains(ours, id) || slices.Contains(theirs, id) {
			continue
		}
		open = append(open, id)
		fmt.Fprintf(&asks, "\n  %s  %s", id, at(id))
		if why := says.Open[id]; why != "" {
			asks.WriteString(": " + why)
		} else if unsaid == nil {
			asks.WriteString(": hostd.db does not say whose it is")
		}
	}
	if len(open) == 0 {
		for _, id := range theirs {
			stays = append(stays, at(id))
		}
		return ours, stays, nil
	}
	because := ""
	switch {
	case errors.Is(unsaid, fs.ErrNotExist):
		because = ", and hostd.db is gone"
	case errors.Is(unsaid, store.ErrBefore):
		because = ". " + unsaid.Error() + ", so it says only what was so before"
	case unsaid != nil:
		because = ", and hostd.db does not say it: " + unsaid.Error()
	}
	return nil, nil, unsettled(fmt.Sprintf(`nothing is listed, and nothing is to be deleted or put back yet. There are files of programs, here or in the backup, whose homes may be another node's by now%s:%s
Look for each id in `+"`cyfr-hostd home list`"+` on each of your other nodes, and type this command again with the answer:
  --theirs ID  where another node lists the home, and not as standby, moving or removed: nothing in the folder changes
  --ours ID    for every other home: the folder is deleted, and the backup has what comes back
A comma stands between two ids. If you have no other node, all of them are yours: --ours %s`, because, asks.String(), strings.Join(open, ",")))
}

// staying is where nothing is put back, each folder on a line where nothing else was asked for.
func staying(paths []string, c Command) Answer {
	if c.JSON {
		return printed(struct {
			Stays []string `json:"stays"`
		}{append([]string{}, paths...)}, nil, true)
	}
	ends := "\n"
	if c.Null {
		ends = "\x00"
	}
	var out strings.Builder
	for _, path := range paths {
		if strings.Contains(path, ends) {
			return Refusal(fmt.Errorf("%q is no line: type --null too", path))
		}
		out.WriteString(path + ends)
	}
	return Answer{Out: out.String()}
}

func parts(all []homes.Part, database string, beside []string, c Command) Answer {
	whole := copied{Database: database, Beside: beside, Homes: make([]part, 0, len(all))}
	cells := [][]string{{"HOME", "HOST", "PART", "PATH"}, {"-", "-", "database", database}}
	for _, path := range beside {
		cells = append(cells, []string{"-", "-", "database", path})
	}
	for _, one := range all {
		whole.Homes = append(whole.Homes, part{one.ID, one.Host, one.Home, one.Teller, one.Kept, one.Bundle, one.Rest})
		for _, is := range [][2]string{{"home", one.Home}, {"teller", one.Teller}, {"bundle", one.Bundle}, {"programs", one.Kept}} {
			if is[1] != "" {
				cells = append(cells, []string{one.ID, one.Host, is[0], is[1]})
			}
		}
		for _, path := range one.Rest {
			cells = append(cells, []string{one.ID, one.Host, "rest", path})
		}
	}
	if !c.Null {
		return printed(whole, cells, c.JSON)
	}
	var out strings.Builder
	for _, row := range cells[1:] {
		out.WriteString(row[len(row)-1] + "\x00")
	}
	return Answer{Out: out.String()}
}

// moved is a transfer in a list, as a program reads it.
type moved struct {
	ID      string `json:"id"`
	Home    string `json:"home"`
	Host    string `json:"host"`
	From    string `json:"from"`
	To      string `json:"to"`
	State   string `json:"state"`
	Started int64  `json:"started_at"`
	Why     string `json:"why,omitempty"`
}

func transfers(all []transfer.Listed, asJSON bool) Answer {
	rows := make([]moved, 0, len(all))
	cells := [][]string{{"TRANSFER", "HOME", "HOST", "FROM", "TO", "STATE", "STARTED", "WHY"}}
	for _, one := range all {
		rows = append(rows, moved{one.ID, one.Home, one.Host, one.From, one.To, string(one.State), one.Started, one.Why})
		why := one.Why
		if why == "" {
			why = "-"
		}
		cells = append(cells, []string{one.ID, one.Home, one.Host, one.From, one.To, string(one.State), at(one.Started), why})
	}
	return printed(rows, cells, asJSON)
}

// stood is a standby in a list, as a program reads it.
type stood struct {
	Home      string `json:"home"`
	Host      string `json:"host"`
	Primary   string `json:"primary"`
	Standby   string `json:"standby"`
	State     string `json:"state"`
	Keys      string `json:"keys"`
	Unchanged *int64 `json:"unchanged_ms"`
	Started   int64  `json:"started_at"`
	Why       string `json:"why,omitempty"`
}

// keys is whether the node that stands by has what the home's teller keeps.
func keys(of store.Stand) string {
	switch {
	case of.Holds.Revision == "":
		return "none"
	case of.Current():
		return "current"
	}
	return "behind"
}

func standbys(all []standby.Listed, asJSON bool) Answer {
	rows := make([]stood, 0, len(all))
	cells := [][]string{{"HOME", "HOST", "PRIMARY", "STANDBY", "STATE", "KEYS", "UNCHANGED", "STARTED", "WHY"}}
	for _, one := range all {
		row := stood{one.Home, one.Host, one.Primary, one.Node, string(one.State), keys(one.Stand), nil, one.Started, one.Why}
		since, why := "-", one.Why
		if one.State == store.StandbyStanding || one.State == store.StandbyTaking {
			ms := one.Stood.Milliseconds()
			row.Unchanged, since = &ms, one.Stood.Truncate(time.Second).String()
		}
		if why == "" {
			why = "-"
		}
		rows = append(rows, row)
		cells = append(cells, []string{row.Home, row.Host, row.Primary, row.Standby, row.State, row.Keys, since, at(row.Started), why})
	}
	return printed(rows, cells, asJSON)
}

// trusted is a node in a list, as a program reads it.
type trusted struct {
	ID   string `json:"id"`
	Key  string `json:"public_key"`
	At   string `json:"at"`
	Held bool   `json:"held"`
	runs
	Reported *int64 `json:"reported_at"`
	Heard    *int64 `json:"heard_ms"`
}

func nodes(all []place.Listed, asJSON bool) Answer {
	rows := make([]trusted, 0, len(all))
	cells := [][]string{{"NODE", "KEY", "AT", "STATE", "MEMORY", "RUN", "ASLEEP", "DISKS", "HEARD"}}
	for _, one := range all {
		row := trusted{ID: one.ID, Key: identity.WritePublic(one.Public), At: one.Dials, Held: one.Held, runs: runsOf(one.Node)}
		at, heard, has := one.Dials, "-", []string{"-", "-", "-", "-"}
		if at == "" {
			at = "-"
		}
		if one.At > 0 {
			row.Reported = &one.At
			has = []string{row.left(), strconv.FormatInt(row.Active, 10), strconv.FormatInt(row.Hibernated, 10), strconv.FormatInt(row.KeptDisks, 10)}
		}
		if one.Heard != nil {
			ms := one.Heard.Milliseconds()
			row.Heard, heard = &ms, one.Heard.Truncate(time.Second).String()+" ago"
		}
		state := row.State
		if row.Held {
			state = "held"
		}
		rows = append(rows, row)
		cells = append(cells, slices.Concat([]string{row.ID, row.Key, at, string(state)}, has, []string{heard}))
	}
	return printed(rows, cells, asJSON)
}

// at is a moment, for a person.
func at(ms int64) string { return time.UnixMilli(ms).UTC().Format(time.RFC3339) }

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
