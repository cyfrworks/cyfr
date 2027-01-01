// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"context"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
)

// A home that goes from this node to another is handed over by its claim, which
// says at every moment who may open it. The home itself writes the claim while
// it is awake; what is here is of one that is closed, and that nobody opens
// meanwhile.

var (
	// ErrElsewhere is of a home that its claim does not have be this node's.
	ErrElsewhere = errors.New("the home is another node's by its claim in the object storage, or is removed there")
	// ErrHanded is of a home that was handed to the other node by now.
	ErrHanded = errors.New("the home was handed to the other node by now, which alone may open it")
	// ErrUnsettled is of a home of which the storage may lack something that is
	// here, or has no whole copy.
	ErrUnsettled = errors.New("the object storage may lack something of the home yet")
	// ErrComes is of a home that its claim offers to this node, and ErrHere of one that it
	// names this node for.
	ErrComes = errors.New("the home's claim offers it to this node")
	ErrHere  = errors.New("the home is this node's by its claim")
	// ErrPutBack is of a home whose claim is from before its last opening. The
	// other node would refuse it, and nobody could open it any more.
	ErrPutBack = errors.New("the home's claim in the object storage is from before its last opening: the storage was put back")
)

// Settled is whether the storage has all there is of the home, by a claim that
// is this node's: the home closed after everything was acknowledged, and a whole
// copy is there. Each opening writes that it is open before it changes anything.
func (g *Group) Settled(c *Claim) bool {
	return c.Owner == g.Node && c.OfferedTo == "" && !c.Retired && !c.Open && c.Base != nil
}

// handed is whether the home was given to the node to by the claim, or is that
// node's already, since it was last open here by the opening least. The home may
// have been that node's before, and come back from it: a claim from then is
// ErrPutBack, and says nothing of whose the home is now. An offer keeps the
// generation of what it takes the place of, and an opening there has a later one.
// A home that is removed is nobody's.
func (g *Group) handed(c *Claim, to string, least int64) (bool, error) {
	if c.Retired {
		return false, nil
	}
	offered := c.Owner == g.Node && c.OfferedTo == to
	switch {
	case offered && c.Generation < least, c.Owner == to && c.Generation <= least:
		return false, ErrPutBack
	}
	return offered || c.Owner == to, nil
}

// Offer hands the home to the node to, as the last this node does with it, and
// is nil once that is there: it may be from before. What it wrote and did not
// hear of may be done yet, so it is never settled by a look alone. Asked again,
// it writes in the place of whatever is there, and one of the two is done.
//
// least is the last generation that the home's teller served. The very claim that
// this takes the place of, or finds done, is of that opening or a later one. Else
// it is ErrPutBack, and nothing is written.
//
// asks fails where the other node does not take the home, and nothing is written then. It is
// asked once the claim is read that this takes the place of. So a node that says no before it
// moves the claim (Decline) is heard, or this write is not done.
func (g *Group) Offer(ctx context.Context, home, to string, least int64, asks func(context.Context) error) error {
	return g.rewrites(ctx, home, "handing the home over", asks, func(c *Claim) (next Claim, done bool, err error) {
		handed, err := g.handed(c, to, least)
		switch {
		case handed || err != nil:
			return next, handed, err
		case c.Owner != g.Node || c.OfferedTo != "" || c.Retired:
			return next, false, ErrElsewhere
		case !g.Settled(c):
			return next, false, ErrUnsettled
		case c.Generation < least:
			return next, false, ErrPutBack
		}
		return c.offered(to), false, nil
	})
}

// Stand has the node to stand by for the home, or nobody where it is empty: it is
// said by the claim of a home that is this node's and closed, and is there once
// this is nil. It is written anew even where the claim says so already, since what
// was written before and not heard of could be done after a look. least is as
// Offer has it.
func (g *Group) Stand(ctx context.Context, home, to string, least int64) error {
	return g.rewrites(ctx, home, "saying who stands by for the home", nil, func(c *Claim) (next Claim, done bool, err error) {
		switch {
		case c.Owner != g.Node || c.OfferedTo != "" || c.Retired:
			return next, false, ErrElsewhere
		case c.Generation < least:
			return next, false, ErrPutBack
		}
		next = c.anew()
		next.Standby = to
		return next, false, nil
	})
}

// Keep has the home stay this node's, which it was to hand to the node to. It is
// nil once a claim is there that this wrote, which no earlier write of this
// node's takes the place of, and ErrHanded where the home was handed over first,
// since its opening least. Where a claim from before that says so it is ErrPutBack:
// whether it was handed over since is not known, and nothing is written.
func (g *Group) Keep(ctx context.Context, home, to string, least int64) error {
	return g.rewrites(ctx, home, "keeping the home", nil, func(c *Claim) (next Claim, done bool, err error) {
		handed, err := g.handed(c, to, least)
		switch {
		case err != nil:
			return next, false, err
		case handed:
			return next, false, ErrHanded
		case c.Owner != g.Node || c.OfferedTo != "" || c.Retired:
			return next, false, ErrElsewhere
		}
		return c.anew(), false, nil
	})
}

// Back has the home be this node's alone, which it offered to the node to, or to whomever
// where that is empty: that node says that it does not take it, or this one's operator that it
// is to stay. It is nil once a claim is there that this wrote. Nobody claims the home by the
// offer from then on, and nothing that this node wrote before is done any more. One that was
// claimed first is ErrElsewhere, and stays so.
func (g *Group) Back(ctx context.Context, home, to string) error {
	return g.rewrites(ctx, home, "having the home stay", nil, func(c *Claim) (next Claim, done bool, err error) {
		if c.Owner != g.Node || c.Retired || to != "" && c.OfferedTo != "" && c.OfferedTo != to {
			return next, false, ErrElsewhere
		}
		next = c.anew()
		next.OfferedTo = ""
		return next, false, nil
	})
}

// ErrMoved is of a home whose claim is another by now than the one that was looked at.
var ErrMoved = errors.New("the home's claim was written anew meanwhile: somebody is at work on the home")

// Take has the home be offered to this node, in the place of that version of its claim and of no
// other, by which another node has it. Whoever asks knows that nobody has the home open by that
// one: it has stood for as long as a takeover waits (Watch). So the home comes here as any that is
// handed over, and the node that had it has it no more, whatever it has of it still.
func (g *Group) Take(ctx context.Context, home, version string) error {
	claim, is, err := g.Claim(ctx, home)
	switch {
	case err != nil:
		return err
	case claim == nil || claim.Retired || claim.Owner == g.Node:
		return ErrElsewhere
	case is != version:
		return ErrMoved
	}
	return g.puts(ctx, home, "taking the home", claim.offered(g.Node), version)
}

// Decline has the home not come here from the node from, which was told so before this. It is
// nil once no offer of that node's can be done any more that it began before: the claim is
// written anew, with the same owner, in the place of the version that such an offer would be
// in the place of. Only then is what this node made for the home of no use. With back an offer
// that is there is given back by that; else it is ErrComes. A home that is this node's by its
// claim is ErrHere.
//
// The claim of a home that is open is left alone, whose own it is to write. It is of a later
// version than any that an offer is in the place of, since a home is closed for that. One that
// is another's by now, or offered to another, is offered here by nobody.
func (g *Group) Decline(ctx context.Context, home, from string, back bool) error {
	err := g.rewrites(ctx, home, "having the home stay where it is", nil, func(c *Claim) (next Claim, done bool, err error) {
		switch {
		case c.Retired:
			return next, true, nil
		case c.Owner == g.Node:
			return next, false, ErrHere
		case c.Owner != from || c.OfferedTo != "" && c.OfferedTo != g.Node || c.Open:
			return next, true, nil
		case c.OfferedTo != "" && !back:
			return next, false, ErrComes
		}
		next = c.anew()
		next.OfferedTo = ""
		return next, false, nil
	})
	if errors.Is(err, ErrElsewhere) {
		return nil // There is no claim.
	}
	return err
}

// rewrites has the home's claim be the next, in the place of the one that is
// there, unless it is done by that already. asks is asked between the two, if it is there.
func (g *Group) rewrites(ctx context.Context, home, what string, asks func(context.Context) error, next func(*Claim) (Claim, bool, error)) error {
	claim, version, err := g.Claim(ctx, home)
	if err != nil {
		return err
	}
	if claim == nil {
		return ErrElsewhere
	}
	to, done, err := next(claim)
	if done || err != nil {
		return err
	}
	if asks != nil {
		if err := asks(ctx); err != nil {
			return err
		}
	}
	if err := g.puts(ctx, home, what, to, version); !errors.Is(err, ErrMoved) {
		return err
	}
	return failed(what, Unmet) // It is asked again, and goes by what is there then.
}

// puts has the claim be there, in the place of that version.
func (g *Group) puts(ctx context.Context, home, what string, claim Claim, version string) error {
	text, err := claim.text()
	if err != nil {
		return err
	}
	put, over := context.WithTimeout(ctx, smallWithin)
	defer over()
	switch is, _ := g.of(home).Put(put, claimKey, bodyOf(text), If{Is: version}); is {
	case Done:
		return nil
	case Unmet:
		return ErrMoved
	default:
		return failed(what, is)
	}
}

// What every key begins with of what nodes say to each other: of a home that goes
// from one to another, and of one that a node stands by for. No home has a name
// for any of it: what is a home's begins otherwise, and its relay puts that before
// every key.
const (
	Transfers = "transfers/"
	Standbys  = "standby/"
)

// places is what the key of each home's page begins with: where the home keeps something on
// other nodes, and by whose word (internal/places). It stands beside the home's claim, for
// whichever node has the home next, and no home has a name for it either.
const places = "places/"

// mostPageText is the longest that a page is.
const mostPageText = 64 << 10

// Page is the home's page and its version, or nil where it has none.
func (g *Group) Page(ctx context.Context, home string) (text []byte, version string, err error) {
	if err := g.Ready(ctx); err != nil {
		return nil, "", err
	}
	ctx, done := context.WithTimeout(ctx, smallWithin)
	defer done()
	is, version, body, _ := g.pages().Get(ctx, home)
	switch is {
	case Missing:
		return nil, "", nil
	case Done:
	default:
		return nil, "", failed("reading where the home keeps something", is)
	}
	defer body.Close()
	if text, err = io.ReadAll(io.LimitReader(body, mostPageText+1)); err != nil {
		return nil, "", fmt.Errorf("%w: %w", ErrSilent, err)
	}
	return text, version, nil
}

// Turn has the text be the home's page, in the place of that version of it, or where there
// is none if it is empty. It is false where another is there by then.
func (g *Group) Turn(ctx context.Context, home string, text []byte, version string) (bool, error) {
	if len(text) > mostPageText {
		return false, fmt.Errorf("where the home keeps something takes %d bytes to say, and %d is the most", len(text), mostPageText)
	}
	ctx, done := context.WithTimeout(ctx, smallWithin)
	defer done()
	switch is, _ := g.pages().Put(ctx, home, bodyOf(text), If{Absent: version == "", Is: version}); is {
	case Done:
		return true, nil
	case Unmet, Missing:
		return false, nil
	default:
		return false, failed("writing down where the home keeps something", is)
	}
}

// Paged are the homes that have a page.
func (g *Group) Paged(ctx context.Context) (homes []string, err error) {
	if err := g.Ready(ctx); err != nil {
		return nil, err
	}
	for after := ""; ; {
		listing, done := context.WithTimeout(ctx, smallWithin)
		is, page, more := g.pages().List(listing, "", after)
		done()
		if is != Done {
			return nil, failed("a list of the homes that keep something", is)
		}
		if more && (len(page) == 0 || page[len(page)-1].Key <= after) {
			return nil, fmt.Errorf("%w: a list of the homes that keep something does not go on", ErrSilent)
		}
		for _, one := range page {
			after = one.Key
			homes = append(homes, one.Key)
		}
		if !more {
			return homes, nil
		}
	}
}

func (g *Group) pages() prefixed { return prefixed{g.Storage, g.Prefix + places} }

// mostLetter is the longest that a node says.
const mostLetter = 6 << 20

// Letters are what the nodes of the group say to each other, each at the id of
// what it is about and by its kind. Whoever has the storage's key writes here:
// what is said is known by its signature, and by nothing of this.
type Letters struct {
	group *Group
	all   prefixed
}

// Letters are those whose keys begin so.
func (g *Group) Letters(under string) Letters {
	return Letters{g, prefixed{g.Storage, g.Prefix + under}}
}

// Post has the text be there, in the place of what was.
func (l Letters) Post(ctx context.Context, about, kind string, text []byte) error {
	if err := l.group.Ready(ctx); err != nil {
		return err
	}
	ctx, done := context.WithTimeout(ctx, bodyWithin)
	defer done()
	if is, _ := l.all.Put(ctx, about+"/"+kind, bodyOf(text), If{}); is != Done {
		return failed("a message to another node", is)
	}
	return nil
}

// Read is the text that is there, or nil where none is.
func (l Letters) Read(ctx context.Context, about, kind string) ([]byte, error) {
	if err := l.group.Ready(ctx); err != nil {
		return nil, err
	}
	ctx, done := context.WithTimeout(ctx, bodyWithin)
	defer done()
	is, _, body, size := l.all.Get(ctx, about+"/"+kind)
	switch is {
	case Missing:
		return nil, nil
	case Done:
	default:
		return nil, failed("reading a message of another node", is)
	}
	defer body.Close()
	if size > mostLetter {
		return nil, fmt.Errorf("a message of another node has %d bytes, and none has as many", size)
	}
	text := make([]byte, size)
	if _, err := io.ReadFull(body, text); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrSilent, err)
	}
	return text, nil
}

// List is what is there: the kinds, by what they are about, each thing's of one moment. A page is of
// one, and the next of a later. So where what is about a page's last thing may go on in the next, that
// one begins with it anew: some of it may be gone by then, and what was gone last would look as if it
// had never been said. Nodes say far less about a thing than a page has room for.
func (l Letters) List(ctx context.Context) (map[string][]string, error) {
	if err := l.group.Ready(ctx); err != nil {
		return nil, err
	}
	all := map[string][]string{}
	for after := ""; ; {
		listing, done := context.WithTimeout(ctx, smallWithin)
		is, page, more := l.all.List(listing, "", after)
		done()
		if is != Done {
			return nil, failed("a list of what other nodes say", is)
		}
		if more && (len(page) == 0 || page[len(page)-1].Key <= after) {
			return nil, fmt.Errorf("%w: a list of what other nodes say does not go on", ErrSilent)
		}
		if more {
			last, _, _ := strings.Cut(page[len(page)-1].Key, "/")
			if i := slices.IndexFunc(page, func(one Listed) bool { return strings.HasPrefix(one.Key, last+"/") }); i > 0 {
				page = page[:i]
			}
		}
		for _, one := range page {
			after = one.Key
			if about, kind, is := strings.Cut(one.Key, "/"); is && IsKey(one.Key) {
				all[about] = append(all[about], kind)
			}
		}
		if !more {
			return all, nil
		}
	}
}

// Delete takes away what is there about something, of those kinds in their
// order.
func (l Letters) Delete(ctx context.Context, about string, kinds ...string) error {
	for _, kind := range kinds {
		deleting, done := context.WithTimeout(ctx, smallWithin)
		is := l.all.Delete(deleting, about+"/"+kind)
		done()
		if is != Done {
			return failed("deleting a message", is)
		}
	}
	return nil
}
