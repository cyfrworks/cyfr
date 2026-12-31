// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package places is where the homes of a hosting group keep something on other nodes than
// their own, and by whose word, as it stands beside each home's claim in the group's object
// storage: one page for each home that is kept there. A home's own node has the list in its
// hostd.db. The page is for the node that has the home next, however it comes to that, and
// for the nodes that keep something, which take the word of whoever shows them what the
// node before signed.
//
// A page has two parts, and whoever has the storage's key writes neither:
//
//	listed      the nodes, signed by the node that has the home. Another has them from it
//	            as the home comes to that one, and signs them then, with what it had them
//	            of: a page of its own from an earlier stay of the home is not taken for that.
//	handovers   what each node that had the home signed as it was another's: whose it is
//	            since when. Nobody but the next node needs it to, and it is added whoever
//	            wrote the page last.
//
// Each is written in the place of the version that was read, and the claim is read between
// the two: what a node adds that has the home no more is not written.
package places

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"sync"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Rows are where a home of this node's keeps something, and the nodes that are trusted:
// hostd.db.
type Rows interface {
	Credentials() ([]store.Credential, error)
	Inherit(home, by string, nodes []string) error
	Trusted(node string) (ed25519.PublicKey, error)
}

// Book is the pages, as one node reads and writes them.
type Book struct {
	Key   *identity.Key
	Group *replica.Group
	Rows  Rows
	Log   *slog.Logger

	mu sync.Mutex
	// wrote is what this process wrote last of where each home keeps something.
	wrote map[string][]string
}

// page is what is there for a home. Each part is a text as it was signed.
type page struct {
	Handovers [][]byte `json:"handovers,omitempty"`
	Home      string   `json:"home"`
	Listed    []byte   `json:"listed"`
}

// listed is what the node that has the home says in it.
type listed struct {
	Nodes []string `json:"nodes"`
	// Opening is the last that the home had there, said as the home is handed over: the
	// node that it comes to knows by that that this is the last word.
	Opening int64 `json:"opening,omitempty"`
	// Came is how the home came to that node, for as long as it has it. It is nothing where
	// the home was made there.
	Came came `json:"came,omitzero"`
}

// came is from which node a home came to another, and after which opening of it there. No two
// moves are of the same opening.
type came struct {
	From    string `json:"from"`
	Opening int64  `json:"opening"`
}

// What the list is signed as, among all that a node signs: to itself, as it is for whoever
// comes.
const (
	listedOf   = "home"
	listedKind = "places"
)

var (
	// ErrNoPage is of what is at a home's page and is none, or not of the node that it
	// is to be of.
	ErrNoPage = errors.New("what the object storage has of where the home keeps something is not the word of the node that had it last")
	// ErrNone is of a home that has no page, and that is to have come from another node.
	ErrNone = errors.New("where the home keeps something is not in the object storage")
	errBusy = errors.New("where the home keeps something is written by another node at the same time")
)

// attempts is how often a page is read again that another node wrote meanwhile.
const attempts = 8

func (b *Book) self() string { return b.Key.ID() }

// signer is the node that the list says it is of, by nobody's word but its own.
func (p *page) signer() string { return identity.Addressed(p.Listed) }

// read is the home's page and its version, or nil where there is none. Where something is
// there that is none it is ErrNoPage, and the version is that of it.
func (b *Book) read(ctx context.Context, home string) (*page, string, error) {
	text, version, err := b.Group.Page(ctx, home)
	if err != nil || text == nil {
		return nil, "", err
	}
	p := new(page)
	if json.Unmarshal(text, p) != nil {
		return nil, version, ErrNoPage
	}
	if again, err := json.Marshal(p); err != nil || !bytes.Equal(again, text) || p.Home != home || len(p.Handovers) > identity.MostHandovers {
		return nil, version, ErrNoPage
	}
	return p, version, nil
}

// lists is what the page's list says, by the key of the node that it is to be of.
func (b *Book) lists(p *page, by string) (is listed, err error) {
	key := b.Key.Public()
	if by != b.self() {
		if key, err = b.Rows.Trusted(by); err != nil {
			return is, fmt.Errorf("the node %s, which had the home: %w", by, err)
		}
	}
	m, err := identity.Verify(p.Listed, by, func(from string) (ed25519.PublicKey, bool) { return key, from == by })
	if err != nil || m.Of != listedOf || m.Kind != listedKind || m.About != p.Home {
		return is, ErrNoPage
	}
	read := json.NewDecoder(bytes.NewReader(m.Body))
	read.DisallowUnknownFields()
	if read.Decode(&is) != nil || read.More() || slices.ContainsFunc(is.Nodes, func(id string) bool { return !identity.IsID(id) }) {
		return is, ErrNoPage
	}
	return is, nil
}

// kept are the nodes at which the home may keep something, by what is written down here, and
// those that are named, each once and in their order.
func (b *Book) kept(home string, more ...string) ([]string, error) {
	all, err := b.Rows.Credentials()
	nodes := slices.Clone(more)
	for _, c := range all {
		if c.Home == home && c.By == b.self() {
			nodes = append(nodes, c.Node)
		}
	}
	slices.Sort(nodes)
	return slices.Compact(nodes), err
}

// signs has the list be this node's own word.
func (b *Book) signs(p *page, is listed) error {
	body, err := json.Marshal(is)
	if err == nil {
		p.Listed, err = b.Key.Sign(identity.Message{From: b.self(), To: b.self(), Of: listedOf, Kind: listedKind, About: p.Home, Body: body})
	}
	return err
}

// drops takes away what the node itself signed over before.
func (b *Book) drops(p *page) {
	p.Handovers = slices.DeleteFunc(p.Handovers, func(text []byte) bool {
		is, err := identity.Says(text)
		return err != nil || is.From == b.self()
	})
}

// turns has the page be another, by what change makes of the one that is there, which is nil
// where none is, and of the home's claim, which is read after it. Where another node wrote
// meanwhile it is done again. Nothing is written where change leaves it as it was. With anew,
// what is there and is no page is as if it were not there.
func (b *Book) turns(ctx context.Context, home string, anew bool, change func(p *page, claim *replica.Claim) (*page, error)) error {
	for range attempts {
		p, version, err := b.read(ctx, home)
		if err != nil && !(anew && errors.Is(err, ErrNoPage)) {
			return err
		}
		claim, _, err := b.Group.Claim(ctx, home)
		if err != nil {
			return err
		}
		var was []byte
		if p != nil {
			if was, err = json.Marshal(p); err != nil {
				return err
			}
		}
		next, err := change(p, claim)
		if err != nil || next == nil {
			return err
		}
		text, err := json.Marshal(next)
		if err != nil || bytes.Equal(text, was) {
			return err
		}
		if done, err := b.Group.Turn(ctx, home, text, version); done || err != nil {
			return err
		}
	}
	return errBusy
}

// Adds has it stand beside the claim of a home of this node's where the home keeps
// something, and that it may from now on at the nodes that are named. It is there once this
// is nil, and nothing is to be made at any of them before. What stood there already is
// written down here where it was not, as after hostd.db was put back. A home that is
// another's by its claim, or on its way to one, is replica.ErrElsewhere.
func (b *Book) Adds(ctx context.Context, home string, nodes ...string) error {
	is, err := b.kept(home, nodes...)
	if err != nil || b.stands(home, is) {
		return err
	}
	return b.owns(ctx, home, func(said []string) ([]string, error) {
		is, err := b.kept(home)
		if err != nil {
			return nil, err
		}
		if slices.ContainsFunc(said, func(id string) bool { return !slices.Contains(is, id) }) {
			if err := b.Rows.Inherit(home, b.self(), said); err != nil {
				return nil, err
			}
		}
		return b.kept(home, append(nodes, said...)...)
	})
}

// Drops has it stand there no more that a home of this node's keeps something at the nodes,
// each of which has said that nothing is there.
func (b *Book) Drops(ctx context.Context, home string, nodes ...string) error {
	return b.owns(ctx, home, func(said []string) ([]string, error) {
		return slices.DeleteFunc(said, func(id string) bool { return slices.Contains(nodes, id) }), nil
	})
}

// owns has the list of a home that is this node's by its claim be what change makes of it.
func (b *Book) owns(ctx context.Context, home string, change func(said []string) ([]string, error)) error {
	var is []string
	err := b.turns(ctx, home, false, func(p *page, claim *replica.Claim) (*page, error) {
		if claim == nil || claim.Owner != b.self() || claim.OfferedTo != "" || claim.Retired {
			return nil, replica.ErrElsewhere
		}
		var said listed
		if p == nil {
			p = &page{Home: home}
		} else if of, err := b.lists(p, b.self()); err != nil {
			return nil, err
		} else {
			said = of
		}
		nodes, err := change(said.Nodes)
		if err != nil {
			return nil, err
		}
		is = nodes
		return p, b.signs(p, listed{Nodes: nodes, Came: said.Came})
	})
	if b.forgets(home); err == nil {
		b.knows(home, is)
	}
	return err
}

// stands is whether that is what stands there by this process's word.
func (b *Book) stands(home string, nodes []string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	was, is := b.wrote[home]
	return is && slices.Equal(was, nodes)
}

// knows writes down what stands there by this process's word, and forgets has nothing be
// known of that any more.
func (b *Book) knows(home string, nodes []string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.wrote == nil {
		b.wrote = map[string][]string{}
	}
	b.wrote[home] = nodes
}

func (b *Book) forgets(home string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	delete(b.wrote, home)
}

// Takes has this node know where a home keeps something that has come to it from the other,
// by its claim or as the claim offers it, after that opening of it there: it is written down
// in hostd.db, and then the page is this node's own word, so that whatever the other was
// still to add is not written. With handed the other says in the page that it was the last
// opening as it handed the home over, and what it said before is replica.ErrPutBack.
//
// It may be done again: the page says of which move it is this node's word. One that this
// node wrote in an earlier stay of the home says nothing of what was added since, and is
// replica.ErrPutBack too.
func (b *Book) Takes(ctx context.Context, home, from string, opening int64, handed bool) error {
	b.forgets(home)
	putBack := fmt.Errorf("where the home keeps something: %w", replica.ErrPutBack)
	this := came{from, opening}
	return b.turns(ctx, home, false, func(p *page, claim *replica.Claim) (*page, error) {
		switch {
		case claim == nil || claim.Retired || claim.OfferedTo != b.self() && (claim.Owner != b.self() || claim.OfferedTo != ""):
			return nil, replica.ErrElsewhere
		case p == nil:
			return nil, ErrNone
		case p.signer() == b.self():
			said, err := b.lists(p, b.self())
			if err == nil && said.Came != this {
				err = putBack
			}
			return nil, err // It was done before.
		}
		said, err := b.lists(p, from)
		if err != nil {
			return nil, err
		}
		if handed && said.Opening != opening {
			return nil, putBack
		}
		if err := b.Rows.Inherit(home, b.self(), said.Nodes); err != nil {
			return nil, fmt.Errorf("where the home keeps something is not written down here: %w", err)
		}
		b.drops(p) // The home is this node's again.
		nodes, err := b.kept(home)
		if err != nil {
			return nil, err
		}
		return p, b.signs(p, listed{Nodes: nodes, Came: this})
	})
}

// Came is the node that the home came to this one from, and after which opening of it there, by this
// node's own word. It is none where that does not stand there.
func (b *Book) Came(ctx context.Context, home string) (from string, opening int64, err error) {
	p, _, err := b.read(ctx, home)
	if errors.Is(err, ErrNoPage) || err == nil && (p == nil || p.signer() != b.self()) {
		return "", 0, nil
	} else if err != nil {
		return "", 0, err
	}
	is, err := b.lists(p, b.self())
	return is.Came.From, is.Came.Opening, err
}

// Regains has the list be this node's word again, of a home that it has in the place of a node
// that is gone, or has nothing of the home: by what that one said last, if it is trusted here, and
// by what is written down here. What this node signed over is over with that.
func (b *Book) Regains(ctx context.Context, home string) error {
	b.forgets(home)
	return b.turns(ctx, home, true, func(p *page, claim *replica.Claim) (*page, error) {
		if claim == nil || claim.Retired || claim.Owner != b.self() {
			return nil, replica.ErrElsewhere
		}
		if p == nil {
			p = &page{Home: home}
		}
		by := p.signer()
		is, err := b.lists(p, by)
		switch {
		case p.Listed == nil || errors.Is(err, ErrNoPage):
			is = listed{}
		case errors.Is(err, store.ErrUntrusted):
			b.Log.Warn("a home is this node's again, and the node that had it is not trusted: where it had the home keep something is not known here", "home", home, "node", by)
			is = listed{}
		case err != nil:
			return nil, err
		}
		if by != b.self() {
			is.Came = came{by, is.Opening}
		}
		if err := b.Rows.Inherit(home, b.self(), is.Nodes); err != nil {
			return nil, fmt.Errorf("where the home keeps something is not written down here: %w", err)
		}
		b.drops(p)
		nodes, err := b.kept(home, is.Nodes...)
		if err != nil {
			return nil, err
		}
		return p, b.signs(p, listed{Nodes: nodes, Came: is.Came})
	})
}

// Passes signs a home over that this node had, after that opening, to the node that it went
// to by its claim: by an offer, or as that one took it over. It is there once this is nil,
// whichever of the two writes first, whoever has the home by then, and whatever is there
// that is no page. The list is this node's to say only for as long as the other has not
// taken it, which it may have before the claim names it: then the handover alone is added,
// also where this node was ended in between and does it again. Of a home that is no more
// nothing is signed.
//
// One that it signed for another node after the same opening is of an offer that was not taken,
// if the claim offers the home to this one by now, or names it: no two nodes have the home after
// one opening. So that goes, and this is in its place.
func (b *Book) Passes(ctx context.Context, home, to string, opening int64) error {
	signed, err := b.Key.HandsOver(home, to, opening)
	if err != nil {
		return err
	}
	b.forgets(home)
	return b.turns(ctx, home, true, func(p *page, claim *replica.Claim) (*page, error) {
		if claim == nil || claim.Retired {
			return nil, nil
		}
		mine := claim.Owner == b.self()
		if mine && claim.OfferedTo != to {
			return nil, errors.New("the home is this node's by its claim, and is signed over to nobody")
		}
		own := p == nil || p.signer() == b.self()
		if mine && !own {
			// Nobody but the one that it is offered to has written it since, or what stands there
			// was put back.
			said, err := b.lists(p, to)
			if err != nil && !errors.Is(err, ErrNoPage) {
				return nil, err
			}
			own = err != nil || said.Came.From != b.self() || said.Came.Opening < opening
		}
		// This very one stands, and the list with it: the two are written at once. So does one
		// after a later opening: this node was put back since.
		if p != nil {
			was, has := b.signed(p), claim.Owner == to || mine
			if was.Opening > opening || was.Opening == opening && (was.To == to || !has) {
				return nil, nil
			}
		}
		if p == nil {
			p = &page{Home: home}
		}
		if own {
			said, _ := b.lists(p, b.self()) // Nothing, where that is not this node's word.
			nodes, err := b.kept(home, said.Nodes...)
			if err != nil {
				return nil, err
			}
			if err := b.signs(p, listed{Nodes: nodes, Opening: opening}); err != nil {
				return nil, err
			}
		}
		b.drops(p)
		p.Handovers = append(p.Handovers, signed)
		for len(p.Handovers) > identity.MostHandovers {
			b.shortens(p)
		}
		return p, nil
	})
}

// Stays has nothing stand there that this node signed over, of a home that is its own by its
// claim, and that it offers to nobody any more: who was to have it did not take it, and is not
// to be taken for the one that has it.
func (b *Book) Stays(ctx context.Context, home string) error {
	return b.turns(ctx, home, false, func(p *page, claim *replica.Claim) (*page, error) {
		if p == nil || claim == nil || claim.Retired || claim.Owner != b.self() || claim.OfferedTo != "" {
			return nil, nil
		}
		b.drops(p)
		return p, nil
	})
}

// Had are the nodes that had the home before this one, by what stands there: the one that the
// home came here from, and each that signed it over. Whoever of them has something of it still
// may have it back, where nothing of it is here. It is nobody's word, and is only whom to tell.
func (b *Book) Had(ctx context.Context, home string) (nodes []string, err error) {
	p, _, err := b.read(ctx, home)
	if errors.Is(err, ErrNoPage) || err == nil && p == nil {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	nodes = append(nodes, p.signer())
	if is, err := b.lists(p, b.self()); err == nil {
		nodes = append(nodes, is.Came.From)
	}
	for _, text := range p.Handovers {
		if one, err := identity.Says(text); err == nil {
			nodes = append(nodes, one.From)
		}
	}
	slices.Sort(nodes)
	return slices.DeleteFunc(slices.Compact(nodes), func(id string) bool { return id == b.self() || !identity.IsID(id) }), nil
}

// shortens takes the handover away that is from longest ago.
func (b *Book) shortens(p *page) {
	first, of := 0, identity.Handover{}
	for i, text := range p.Handovers {
		if is, err := identity.Says(text); err != nil || i == 0 || is.Opening < of.Opening {
			if first, of = i, is; err != nil {
				break
			}
		}
	}
	p.Handovers = slices.Delete(p.Handovers, first, first+1)
	b.Log.Warn("a home has had more nodes than are said of it: one that keeps something of it by the word of the first of them, and was not told since, takes it for no other node's before `cyfr-hostd node rebind` says so there", "home", p.Home, "node", of.From, "most", identity.MostHandovers)
}

// Handovers are what every node that had the home signed as it was another's, for whoever
// keeps something of the home by the word of one of them.
func (b *Book) Handovers(ctx context.Context, home string) ([][]byte, error) {
	p, _, err := b.read(ctx, home)
	if err != nil || p == nil {
		return nil, err
	}
	return p.Handovers, nil
}

// Signed is what this node signed as it handed the home over last, or nothing where it did not
// since it had the home, or where something is there that is no page. Nobody else can have it be
// there, whoever has the storage's key: at the most one that was signed before it.
func (b *Book) Signed(ctx context.Context, home string) (last identity.Handover, err error) {
	p, _, err := b.read(ctx, home)
	if errors.Is(err, ErrNoPage) || err == nil && p == nil {
		return last, nil
	}
	if err != nil {
		return last, err
	}
	return b.signed(p), nil
}

// signed is the last handover in the page that is this node's own, by its signature.
func (b *Book) signed(p *page) (last identity.Handover) {
	for _, text := range p.Handovers {
		is, err := identity.ReadHandover(text, func(from string) (ed25519.PublicKey, bool) { return b.Key.Public(), from == b.self() })
		if err == nil && is.Home == p.Home && is.Opening > last.Opening {
			last = is
		}
	}
	return last
}
