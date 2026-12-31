// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A home that this node gave away is here still until it is known to be on the other. That one
// may have been put back since, or be lost, and what is here is the last that opens the home then.
// Its claim does not say so, nor does anything that was said or signed before. So one rule holds
// for every home of which something is here and that another node has by its claim:
//
//   - What is here is deleted only once the node that the claim names now has said that it has the
//     home, by a later opening than the one after which this node signed it away: to a question that
//     this process asked. A node that was put back deletes what it sent of the home by that alone
//     too, whether anything of the home is here or not: the other may open it by nothing else.
//   - The home is opened here again by its operator's word alone, and only where the claim is this
//     node's own, or has stood still for as long as a takeover waits.

// question asks a node whether it has a home.
type question struct {
	// id is its own, which nobody knows before it is asked. to is the node, and least the
	// opening that it has to have had the home open by, or a later one.
	id, to string
	least  int64
	// kid is the key that what the node sent is sealed to, where the home is offered to this one.
	kid string
	// said is whether it is there for that node, and at when this node began to ask it: what is
	// said to it is said after that.
	said bool
	at   time.Time
}

// answer is what the node said to that.
type answer int

const (
	// silent is that it has said nothing yet, or is not heard here. has is that the home is
	// there, and hasNot that nothing is there that opens it.
	silent answer = iota
	has
	hasNot
)

// looksAt is the home's claim and its version, and has this node know by that how long it stands.
func (e *Transfers) looksAt(ctx context.Context, t *under) (*replica.Claim, string, error) {
	began := e.Now()
	claim, version, err := e.Group.Claim(ctx, e.row(t).Home)
	if err != nil {
		return nil, "", fmt.Errorf("whose the home is by now is not known: %w", err)
	}
	answered := e.Now()
	e.mu.Lock()
	defer e.mu.Unlock()
	t.watch.Sees(version, began, answered)
	return claim, version, nil
}

// wonders asks the node that the claim names whether it has the home of the transfer by that
// opening or a later one, and is what it has answered. The question is this process's own, and is
// another for another node: what was said before is no answer to it.
func (e *Transfers) wonders(ctx context.Context, t *under, to string, least int64) (is answer, why string, err error) {
	row := e.row(t)
	return e.wonder(ctx, &t.asked, row.Home, row.Host, to, least, "")
}

// wonder is wonders by the question asked, which is of mu, of any home.
func (e *Transfers) wonder(ctx context.Context, asked *question, home, host, to string, least int64, kid string) (is answer, why string, err error) {
	if _, err := e.Rows.Trusted(to); errors.Is(err, store.ErrUntrusted) {
		return silent, "", nil // Nothing that it says is heard.
	} else if err != nil {
		return silent, "", err
	}
	e.mu.Lock()
	was := *asked
	e.mu.Unlock()
	if was.to != to || was.least != least || was.kid != kid {
		if err := e.unask(ctx, asked); err != nil {
			return silent, "", err
		}
		was = question{id: newID(), to: to, least: least, kid: kid, at: time.Now()}
	}
	sets := func(now question) {
		e.mu.Lock()
		defer e.mu.Unlock()
		*asked = now
	}
	if !was.said {
		sets(was)
		if err := e.box.Say(ctx, to, was.id, confirm, said{Home: home, Host: host, Generation: least, KID: kid}); err != nil {
			return silent, "", err
		}
		was.said = true
		sets(was)
	}
	hears := func(kind string) (*said, error) {
		from, body, err := e.reads(ctx, was.id, kind)
		if err != nil || body == nil || from != to || body.Home != home {
			return nil, err
		}
		return body, nil
	}
	if no, err := hears(refused); err != nil {
		return silent, "", err
	} else if no != nil {
		return hasNot, letters.Printed(no.Why), nil
	}
	if yes, err := hears(routed); err != nil || yes == nil || yes.Generation < least {
		return silent, "", err
	}
	return has, "", nil
}

// justNow is how long after it was asked a node's word that it has a home is one that it has just
// said: it may lie here unread for longer. It is longer than any step waits to be tried again, or
// the answer to a question would always come too late.
const justNow = 2 * longest

// Has is nil where another node has just said that it has the home and what opens it, by which what
// is here of the home may go (homes.Config.Has). That is the node that its claim names, or where it
// names nobody any more, as of a home that was removed, the one that had it last. It has said so
// where it had this node be done with the home, if its claim names it still. Else it is asked.
func (e *Transfers) Has(ctx context.Context, home store.Home, had homes.Had) error {
	claim, _, err := e.Group.Claim(ctx, home.ID)
	if err != nil {
		return fmt.Errorf("whose the home is by now is not known: %w", err)
	}
	node := had.Node
	if claim != nil && !claim.Retired {
		node = claim.Owner
	}
	// This one may be to stand by for the home again since: its copy is not what was let go of then.
	again := claim != nil && !claim.Retired && claim.OfferedTo == "" && claim.Standby == e.self
	if had.Said >= had.Opening && node == had.Node && !again {
		return nil // Or it was removed since, by its operator's word.
	}
	switch {
	case node == e.self:
		return &homes.Unanswered{Node: node, Why: "the home is this node's by its claim, and no other says that it has it", Final: true}
	case node == "" && claim != nil:
		return nil // It is removed, by the word of an operator of the node that had it.
	case node == "":
		return &homes.Unanswered{Why: "the home has no claim, and no other node is known to have it", Final: true}
	}
	if e.rests {
		return &homes.Unanswered{Node: node, Why: "no other node is heard before the restore here is over", Final: true}
	}
	is, why, err := e.just(ctx, e.question(home.ID, node, had.Opening), home.ID, home.Host, node, had.Opening, "")
	switch {
	case err != nil:
		return err
	case is == has:
		return nil
	case is == hasNot:
		return &homes.Unanswered{Node: node, Why: fmt.Sprintf("the node %s says that it does not have the home: %s", node, why), Final: true}
	}
	if _, err := e.Rows.Trusted(node); errors.Is(err, store.ErrUntrusted) {
		return &homes.Unanswered{Node: node, Why: fmt.Sprintf("the node %s, which may have it, is not trusted here, and whether it does is not heard", node), Final: true}
	} else if err != nil {
		return err
	}
	return &homes.Unanswered{Node: node, Why: fmt.Sprintf("the node %s has not said that it has the home", node)}
}

// just is wonder, but that the node has it only where it has just said so.
func (e *Transfers) just(ctx context.Context, asked *question, home, host, to string, least int64, kid string) (is answer, why string, err error) {
	e.mu.Lock()
	old := asked.id != "" && since(asked.at) > justNow
	e.mu.Unlock()
	if old {
		if err := e.unask(ctx, asked); err != nil {
			return silent, "", err
		}
	}
	return e.wonder(ctx, asked, home, host, to, least, kid)
}

// givesBack fails unless a home that is on its way here may be given back to the node that sent it, by
// this one's operator. It is offered to this node, and what was sent opens by the key that is here: that
// may be the last that opens the home, where the other one was put back since, or is lost. So that one
// is asked before the claim is moved. If it has nothing of the home all stays here as it is. If it
// does not say, the operator has to mean it (Unmeant).
func (e *Transfers) givesBack(ctx context.Context, t *under, row store.Transfer, meant bool) error {
	claim, _, err := e.Group.Claim(ctx, row.Home)
	if err != nil {
		return err
	}
	if claim == nil || claim.Retired || claim.Owner != row.From || claim.OfferedTo != e.self {
		return nil
	}
	if row.KID == "" {
		return nil // Nothing here opens it.
	}
	had, err := e.had(ctx, row)
	if err != nil || had.Unsent {
		return err
	}
	for until := time.Now().Add(e.Answers); ; {
		is, why := silent, ""
		_, err := e.Rows.Trusted(row.From)
		heard := err == nil && !e.rests
		if err != nil && !errors.Is(err, store.ErrUntrusted) {
			return err
		}
		if heard {
			if is, why, err = e.just(ctx, &t.asked, row.Home, row.Host, row.From, had.Opening, row.KID); err != nil {
				return err
			}
		}
		switch {
		case is == has:
			return nil
		case is == hasNot:
			// It is asked anew the next time: a later backup may have the home there by then.
			if err := e.unask(ctx, &t.asked); err != nil {
				return err
			}
			return fmt.Errorf("the node %s, which sent the home, says that it does not have it any more. What is here may be the last that opens the home, so nothing was done, and it stays here: `cyfr-hostd transfer list` says what the home waits for. That node says: %s", row.From, why)
		case !heard || time.Now().After(until):
			if meant {
				return nil
			}
			return &Unmeant{Node: row.From, Sent: true}
		}
		select {
		case <-time.After(min(e.Looks, e.Listens)):
		case <-ctx.Done():
			return context.Cause(ctx)
		case <-e.ctx.Done():
			return errStops
		}
	}
}

// since is how long ago that was: by the wall's clock too, where that says more. The other one stands
// still while the machine is put to sleep, and what was said before that is not of now.
func since(at time.Time) time.Duration {
	return max(time.Since(at), time.Now().Round(0).Sub(at.Round(0)))
}

// question is what this process asks of the home: that of its transfer where that asks the very
// same, and else one of its own.
func (e *Transfers) question(home, node string, least int64) *question {
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, t := range e.under {
		if t.Home == home && t.asked.to == node && t.asked.least == least && t.asked.kid == "" {
			return &t.asked
		}
	}
	if e.wondered[home] == nil {
		e.wondered[home] = new(question)
	}
	return e.wondered[home]
}

// settled takes away what was asked of homes of which nothing is here any more.
func (e *Transfers) settled() error {
	e.mu.Lock()
	all := maps.Clone(e.wondered)
	e.mu.Unlock()
	if len(all) == 0 {
		return nil
	}
	rows, err := e.Rows.Homes()
	if err != nil {
		return err
	}
	var failed error
	for home, asked := range all {
		if slices.ContainsFunc(rows, func(row store.Home) bool {
			return row.ID == home && row.State != store.Barred && row.State != store.Closed
		}) {
			continue
		}
		if err := e.unask(e.ctx, asked); err != nil {
			failed = errors.Join(failed, err)
			continue
		}
		e.mu.Lock()
		delete(e.wondered, home)
		e.mu.Unlock()
	}
	return failed
}

// has is what this node says with it as it has a home stay: by which opening it has the home, where
// that is here and what opens it is. The node that hears it has nothing more to ask then.
func (e *Transfers) has(ctx context.Context, row store.Transfer) said {
	if row.From != e.self {
		return said{}
	}
	rows, err := e.Rows.Homes()
	i := slices.IndexFunc(rows, func(home store.Home) bool { return home.ID == row.Home })
	if err != nil || i < 0 || rows[i].State == store.Removed || rows[i].Generation == 0 || e.Homes.Keys(ctx, row.Home) != nil {
		return said{}
	}
	return said{Generation: rows[i].Generation}
}

// waits has it be known what a transfer waits for, which is no fault of any step.
func (e *Transfers) waits(t *under, format string, more ...any) {
	e.mu.Lock()
	defer e.mu.Unlock()
	t.next = fmt.Sprintf(format, more...)
}

// gone is of a home that went to the node, and of which that one says nothing, or nothing is
// heard: what may be so, and what ends that.
func (e *Transfers) gone(row store.Transfer, node string, here store.State, keys keyed) string {
	if here == "" {
		return e.nothing(row)
	}
	if keys.none {
		return "That node may not trust this one: `cyfr-hostd node trust` there has it answer. " + keys.bars(row)
	}
	if keys.unknown != nil {
		return "That node may not trust this one: `cyfr-hostd node trust` there has it answer. " + keys.says()
	}
	return fmt.Sprintf("That node may not trust this one: `cyfr-hostd node trust` there has it answer. If that machine is gone for good, `cyfr-hostd transfer abandon %s` has the home open here again, by what the object storage has of it, once its claim has stood still for %s: the node %s must not come back with this home then, and where it does the home stays shut there", row.ID, e.Silent, node)
}

// nothing is of a home of which nothing is here: what ends its transfer.
func (e *Transfers) nothing(row store.Transfer) string {
	return fmt.Sprintf("Nothing of the home is here, and what this node sent of it stays for that one, which has to trust this one. `cyfr-hostd transfer abandon %s` ends this transfer", row.ID)
}

// keyed is whether what opens a home is here, of which something is. none is that nothing does: this
// node was put back to before it had that. cutOff is that this is so though its keyring is here, which may be
// the last (homes.CutOff). unknown is why its teller could not be asked.
type keyed struct {
	none, cutOff bool
	unknown      error
}

// lacks is what an operator is told of a home that nothing here opens.
func (k keyed) lacks() string {
	if k.cutOff {
		return "no teller serves by the keyring that is here, whose import was cut off"
	}
	return "nothing is here that opens it"
}

// bars is what an operator types of a home that nothing here opens, once no other node does either.
func (k keyed) bars(row store.Transfer) string {
	if k.cutOff {
		return fmt.Sprintf("If that machine is gone for good, that keyring may be the last that opens the home: `cyfr-hostd transfer abandon %s` has the home be barred here, with all that is here of it, and says what has that import be over", row.ID)
	}
	return fmt.Sprintf("If that machine is gone for good, nothing opens the home but a later backup of one of the two: `cyfr-hostd transfer abandon %s` has it be barred here, and `cyfr-hostd home remove` takes away what is here of it then", row.ID)
}

// says is what an operator is told where it is not known.
func (k keyed) says() string {
	return fmt.Sprintf("Whether what is here opens the home is not known, and is asked again: %s", letters.Printed(k.unknown.Error()))
}

// keyed asks the home's teller. What it says is so for as long as this process runs, since only another
// restore has it be otherwise. One that could not be asked has said nothing.
func (e *Transfers) keyed(ctx context.Context, t *under, here store.State) (is keyed, err error) {
	if here != store.Moving {
		return keyed{}, nil
	}
	if t.keys == nil {
		err := e.Homes.Keys(ctx, e.row(t).Home)
		if errors.Is(err, homes.ErrAwake) || ctx.Err() != nil {
			return keyed{}, err
		}
		if err != nil && !errors.Is(err, homes.ErrKeyless) {
			return keyed{unknown: err}, nil
		}
		t.keys = &keyed{none: err != nil, cutOff: errors.As(err, new(*homes.CutOff))}
	}
	return *t.keys, nil
}

// left is whether another node has the home by its claim, by a later opening than the one after
// which this node signed it away: it has been open there.
func (e *Transfers) left(row store.Transfer, claim *replica.Claim, signed identity.Handover) bool {
	return claim != nil && !claim.Retired && claim.Owner != e.self && claim.OfferedTo != e.self && gave(row, signed) && claim.Generation > signed.Opening
}

// gave is whether this node signed the home away since it was open here last. What it signed
// before that is of an earlier stay, and gives nobody this one.
func gave(row store.Transfer, signed identity.Handover) bool {
	return signed.To != "" && signed.Opening >= row.Predecessor
}

// lacking is of a home that the node has by its claim, or is offered, and says that it does not
// have.
func (e *Transfers) lacking(row store.Transfer, node, why string, here store.State, keys keyed) error {
	if here == "" {
		return fmt.Errorf("the node %s, which the home went to, says that it does not have it. %s. That node says: %s", node, e.nothing(row), why)
	}
	if keys.none {
		return fmt.Errorf("the node %s, which the home went to, says that it does not have it, and %s. %s. That node says: %s", node, keys.lacks(), keys.bars(row), why)
	}
	if keys.unknown != nil {
		return fmt.Errorf("the node %s, which the home went to, says that it does not have it. %s. If that stays so, `cyfr-hostd transfer abandon %s` has the home be barred here, and takes nothing of it away. That node says: %s", node, keys.says(), row.ID, why)
	}
	return fmt.Errorf("the node %s says that it does not have the home, which is that one's by its claim: `cyfr-hostd transfer abandon %s` has the home open here again, by what the object storage has of it, once its claim has stood still for %s. That node says: %s", node, row.ID, e.Silent, why)
}

// lets is the last of a home that this node gave away: what is here of it is deleted, and what
// this node sent, once the node that the claim names says that it has it. Where nothing of it is
// here any more it was let go of before, and is over, unless hostd.db was put back since.
func (e *Transfers) lets(ctx context.Context, t *under, row store.Transfer) error {
	here, err := e.here(row.Home)
	if err != nil {
		return err
	}
	signed, err := e.Book.Signed(ctx, row.Home)
	if err != nil {
		return err
	}
	if here != "" || row.Restored != 0 {
		claim, _, err := e.looksAt(ctx, t)
		if err != nil {
			return err
		}
		// One that was removed where it went has no claim, or one that says so.
		node := row.To
		if claim != nil {
			node = claim.Owner
		}
		if node == e.self {
			return errors.New("the claim of the home names this node still, and nothing of the home is deleted here")
		}
		if claim != nil && claim.OfferedTo == e.self && here != "" {
			// This node took it, and it did not open. Nobody else may open it by now.
			return fmt.Errorf("the home is this node's to open by its claim, and is not open here: `cyfr-hostd transfer abandon %s` has it open", row.ID)
		}
		is, why, err := e.wonders(ctx, t, node, row.Predecessor+1)
		if err != nil {
			return err
		}
		keys, err := e.keyed(ctx, t, here)
		if err != nil {
			return err
		}
		switch {
		case is == hasNot:
			return e.lacking(row, node, why, here, keys)
		case is == silent:
			more := e.gone(row, node, here, keys)
			if _, err := e.Rows.Trusted(node); errors.Is(err, store.ErrUntrusted) {
				e.waits(t, "the home is the node %s's by its claim, which is not trusted here: whether it has the home is not heard, and nothing of the home is deleted here. `cyfr-hostd node trust` has it be heard. %s", node, more)
				return nil
			}
			e.waits(t, "it waits for the node %s, which has the home by its claim, to say that the home is there: before that nothing of it is deleted here. %s", node, more)
			return nil
		case here != "" && !gave(row, signed):
			// This node has given the home to nobody, and deletes nothing of it.
			e.since(row, "the home is that node's by its claim, and by its own word")
			return e.stays(ctx, t, row, homes.Barred)
		}
	}
	return e.parts(ctx, t, row, signed)
}

// parts has nothing be left of a home here that another node has, nor of what was said of it, and
// the transfer be over.
func (e *Transfers) parts(ctx context.Context, t *under, row store.Transfer, signed identity.Handover) error {
	// Where another node had it be placed here before it came, whose it is here is that of the
	// one it went to, once nothing is left of it. Until then it is nobody's.
	//
	// Where this node was put back, what is kept here may be what the other has had the home keep
	// since: that stays, and is that one's too.
	stays, to := row.Restored != 0 || row.Claimed == 0, row.To
	if gave(row, signed) {
		to = signed.To
	}
	if err := e.Rows.Follows(row.Home, e.self, to, row.Predecessor, stays); err != nil {
		return err
	}
	if err := e.Homes.Depart(ctx, row.Home, !stays, homes.Had{Node: row.To, Opening: row.Predecessor + 1}); err != nil {
		return err
	}
	if err := e.forgets(ctx, t, row); err != nil {
		return err
	}
	row.State = store.TransferDone
	return e.is(t, row, e.Rows.MoveTransfer)
}

// Removes has what is here of a home be deleted that went to another node, as its operator asks, once
// that node has said that it has the home. It is that node: by the home's claim, and by a later opening
// than the one that this node signed away. Of any other home it is nothing, and nothing is done.
//
// It waits for the answer, which that node may be about to give. Without one it fails, as where that node says that it does not have the
// home: what is here may be the last of it, and nobody but that node knows.
func (e *Transfers) Removes(ctx context.Context, home string) (at string, err error) {
	var t *under
	e.mu.Lock()
	for _, one := range e.under {
		if one.Home == home && one.From == e.self {
			t = one
		}
	}
	e.mu.Unlock()
	if t == nil {
		return "", nil
	}
	for until := e.Now().Add(e.Answers); ; {
		done, err := e.takes(ctx, t)
		if err != nil {
			return "", err
		}
		over, err := e.removes(ctx, t, &at, e.Now().After(until))
		done()
		if err != nil {
			return "", err
		}
		if over {
			return at, nil
		}
		select {
		case <-time.After(min(e.Looks, e.Listens)):
		case <-ctx.Done():
			return "", context.Cause(ctx)
		case <-e.ctx.Done():
			return "", errStops
		}
	}
}

// removes is one look of Removes, of which over is whether it was the last. at is the node that was
// asked, once one was, and late that no answer is waited for any more.
func (e *Transfers) removes(ctx context.Context, t *under, at *string, late bool) (over bool, err error) {
	row := e.row(t)
	if *at != "" && row.State == store.TransferDone {
		return true, nil // The transfer has heard it meanwhile, and what was here is gone.
	}
	if *at != "" && row.State.Finished() {
		return true, e.over(row.ID)
	}
	if !handed(row.State) || row.Restored == store.Before {
		return true, nil
	}
	here, err := e.here(row.Home)
	if err != nil || here != "" && here != store.Moving {
		return true, err
	}
	claim, _, err := e.looksAt(ctx, t)
	if err != nil {
		return true, err
	}
	signed, err := e.Book.Signed(ctx, row.Home)
	if err != nil || !e.left(row, claim, signed) {
		return true, err
	}
	*at = claim.Owner
	is, why, err := e.wonders(ctx, t, claim.Owner, row.Predecessor+1)
	if err != nil {
		return true, err
	}
	if is == silent && row.Restored == 0 {
		// It may have said so of the transfer itself.
		if no, err := e.hears(ctx, row, refused); err != nil {
			return true, err
		} else if no != nil {
			is, why = hasNot, letters.Printed(no.Why)
		}
	}
	switch is {
	case has:
		return true, e.parts(ctx, t, row, signed)
	case hasNot:
		return true, e.lacking(row, claim.Owner, why, here, keyed{})
	}
	if _, err := e.Rows.Trusted(claim.Owner); errors.Is(err, store.ErrUntrusted) {
		return true, fmt.Errorf("nothing is deleted: the home is the node %s's by its claim, which is not trusted here, and whether it has the home is not heard. `cyfr-hostd node trust` has it be heard. %s", claim.Owner, e.gone(row, claim.Owner, here, keyed{}))
	} else if err != nil {
		return true, err
	}
	if !late {
		return false, nil
	}
	return true, fmt.Errorf("nothing is deleted: the node %s has the home by its claim, and has not said that it is there. What is here may be the last of it. %s", claim.Owner, e.gone(row, claim.Owner, here, keyed{}))
}

// forgets takes away what the two nodes said of the transfer, and what this one asked.
func (e *Transfers) forgets(ctx context.Context, t *under, row store.Transfer) error {
	return errors.Join(e.unasks(ctx, t), e.box.Delete(ctx, row.ID, kinds...))
}

// unasks takes away what this process asked of the home, and what was said to that.
func (e *Transfers) unasks(ctx context.Context, t *under) error { return e.unask(ctx, &t.asked) }

func (e *Transfers) unask(ctx context.Context, asked *question) error {
	e.mu.Lock()
	id := asked.id
	e.mu.Unlock()
	if id == "" {
		return nil
	}
	if err := e.box.Delete(ctx, id, kinds...); err != nil {
		return err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if asked.id == id {
		*asked = question{}
	}
	return nil
}

// known is the next step of a home that this node gave away before hostd.db was put back
// (store.Known), by its claim as it is now. Nothing that the other node said by the transfer's id
// counts: it may be from before.
func (e *Transfers) known(ctx context.Context, t *under, row store.Transfer) error {
	here, err := e.here(row.Home)
	if err != nil {
		return err
	}
	if here != "" && here != store.Moving {
		return e.opened(ctx, t, row) // It is open here again, and that was not written down.
	}
	claim, _, err := e.looksAt(ctx, t)
	if err != nil {
		return err
	}
	if claim == nil || claim.Owner != e.self {
		if row.State != store.TransferClaimed {
			if row.State = store.TransferClaimed; claim != nil {
				row.Claimed = claim.Generation
			}
			return e.is(t, row, e.Rows.MoveTransfer)
		}
		return e.lets(ctx, t, row)
	}
	if claim.Retired || claim.OfferedTo == "" {
		// The one that it was offered to gave it back, or it was removed.
		if here == "" {
			return e.gives(ctx, t, "the home is this node's by its claim, and nothing of it is here", false)
		}
		e.since(row, "the home is this node's by its claim")
		return e.stays(ctx, t, row, homes.Closed)
	}
	keys, err := e.keyed(ctx, t, here)
	if err != nil {
		return err
	}
	stay := fmt.Sprintf("`cyfr-hostd transfer abandon %s` has it stay here", row.ID)
	switch {
	case here == "":
		stay = e.nothing(row)
	case keys.none:
		stay = upper(keys.lacks()) + ", and it goes on to that node. " + keys.bars(row)
	case keys.unknown != nil:
		stay = "It goes on to that node. " + keys.says()
	}
	if _, err := e.Rows.Trusted(claim.OfferedTo); errors.Is(err, store.ErrUntrusted) {
		return fmt.Errorf("the home was offered to the node %s, which has not taken it and is not trusted here: `cyfr-hostd node trust` has it go there. %s", claim.OfferedTo, stay)
	} else if err != nil {
		return err
	}
	if err := e.hands(ctx, t, row); err != nil {
		return fmt.Errorf("%w. %s", err, stay)
	}
	is, why, err := e.wonders(ctx, t, claim.OfferedTo, row.Predecessor+1)
	if err != nil {
		return err
	}
	if is == hasNot && (here == "" || keys.none || keys.unknown != nil) {
		return e.lacking(row, claim.OfferedTo, why, here, keys)
	}
	if is == hasNot {
		return e.declined(ctx, t, row, why)
	}
	e.waits(t, "the home was offered to the node %s, which has yet to take it. %s", claim.OfferedTo, stay)
	return nil
}

// opened writes down that a home is this node's again which is open here in the place of the node
// that had it, or was: where it keeps something, and that the transfer is over.
func (e *Transfers) opened(ctx context.Context, t *under, row store.Transfer) error {
	claim, _, err := e.looksAt(ctx, t)
	if err != nil {
		return err
	}
	if claim == nil || claim.Owner != e.self {
		return errors.New("the home was open here, and is another node's by its claim")
	}
	if err := e.Book.Regains(ctx, row.Home); err != nil {
		return fmt.Errorf("the home is open here, and where it keeps something on other nodes is not known yet: %w", err)
	}
	e.since(row, "this node has the home again, in the place of the node that had it by its claim")
	next := row
	next.State = store.TransferAbandoned
	if err := e.is(t, next, e.Rows.MoveTransfer); err != nil {
		return err
	}
	return errors.Join(e.unasks(ctx, t), e.says(ctx, row, abandon, e.has(ctx, row)))
}

// regains has a home stay that was handed over, or be this node's again, by its operator's word:
// where the other node is gone for good, has nothing of the home, or is not heard. It waits for as
// long as a takeover does. A claim that has stood still for that has nobody at work on the home,
// and is taken by its very version. One that is written anew all along has: the home is that
// node's then, and what is here of it stays, and opens for nobody.
//
// The transfer goes on meanwhile. Where the other node says that it has the home, that is the end.
// Where it says nothing the home is taken only with meant, and else the operator is told what that
// comes to (Unmeant): that node may be well, and trust this one no more.
func (e *Transfers) regains(ctx context.Context, t *under, meant bool) (told string, err error) {
	opens := false
	for until := e.Now().Add(2 * e.Silent); ; {
		done, err := e.takes(ctx, t)
		if err != nil {
			return "", err
		}
		told, over, err := e.regain(ctx, t, meant, &opens, e.Now().After(until))
		done()
		if over || err != nil {
			return told, err
		}
		select {
		case <-time.After(min(e.Looks, e.Silent/10)):
		case <-ctx.Done():
			return "", context.Cause(ctx)
		case <-e.ctx.Done():
			return "", errStops
		}
	}
}

// Unmeant is of a transfer that ends only by what its operator has to mean: by taking the home from the
// node that has it by its claim, and that has not said whether it does. Where Keyless says so it is by
// keeping it from the node that it is offered to, though nothing is here that opens it, or, as Unknown
// has it, though it is not known whether anything does. CutOff is of one that is Keyless though its keyring
// is here. Where Sent says so it is by giving it back to the node that sent it, and that has not said whether
// it has it still.
type Unmeant struct {
	Node                  string
	Keyless, CutOff, Sent bool
	Unknown               string
}

func (t *Unmeant) Error() string {
	if t.Sent {
		return fmt.Sprintf("this gives the home back to the node %s, which sent it and has not said that it has it still. If that one was put back, or is gone for good, what is here is the last that opens the home. It is given up by this: the home opens nowhere then, and is barred here. Left alone, what opens it stays here", t.Node)
	}
	if t.Unknown != "" {
		return fmt.Sprintf("whether what is here opens the home is not known, and it is on its way to the node %s, which opens it by what was sent as soon as it is there. This keeps it from there: if nothing here opens the home it opens nowhere then, and it is barred here. What is known of it: %s", t.Node, t.Unknown)
	}
	if t.Keyless {
		then := "the home opens nowhere then, and is barred here"
		if t.CutOff {
			then = "the home is barred here then, and opens nowhere before that import is over"
		}
		return fmt.Sprintf("%s, and the home is on its way to the node %s, which opens it by what was sent as soon as it is there. This keeps it from there, and is for where that machine is gone for good: %s", keyed{cutOff: t.CutOff}.lacks(), t.Node, then)
	}
	return fmt.Sprintf("this takes the home from the node %s, which has it by its claim and has not said whether it is there. The home opens here by what the object storage has of it, and stays shut there from then on, also where that machine is well and the home is only closed. If the home is there, `cyfr-hostd node trust` there has that node say so, and what is here of it is deleted then", t.Node)
}

// errStops is of a node that is stopping.
var errStops = errors.New("the node is stopping, and nothing was done: ask again")

// regain is one look of regains, of which over is whether it was the last. opens is whether it was
// seen already that what opens the home is here, and late that nothing more is waited for.
func (e *Transfers) regain(ctx context.Context, t *under, meant bool, opens *bool, late bool) (told string, over bool, err error) {
	row := e.row(t)
	if row.State.Finished() {
		return "", true, e.over(row.ID)
	}
	here, err := e.here(row.Home)
	if err != nil {
		return "", true, err
	}
	switch here {
	case store.Moving:
	case "":
		if row.Restored == 0 {
			return "", true, replica.ErrHanded // It is let go of already.
		}
		return Nowhere, true, e.gives(ctx, t, "by its operator's word, as nothing of the home is here", false)
	default:
		return Stays, true, e.opened(ctx, t, row)
	}
	claim, version, err := e.looksAt(ctx, t)
	if errors.Is(err, replica.ErrSilent) && !late {
		return "", false, nil
	}
	if err != nil {
		return "", true, err
	}
	e.mu.Lock()
	stood := t.watch.Stood()
	e.mu.Unlock()
	barred := func(why string) (string, bool, error) {
		e.since(row, why)
		return NotOurs, true, e.stays(ctx, t, row, homes.Barred)
	}
	switch {
	case claim == nil || claim.Retired:
		return barred("the home is removed by its claim, or has none")
	case claim.Owner == e.self:
		// It is this node's still. One that was handed over a moment ago is about to be taken.
		if row.Restored == 0 && claim.OfferedTo != "" && stood < e.Silent && !late {
			return "", false, nil
		}
		// One that this node cannot open is the other's to open, and is kept from there by its
		// operator's word alone.
		told, as := Stays, homes.Closed
		if claim.OfferedTo != "" {
			if err := e.Homes.Keys(ctx, row.Home); errors.Is(err, homes.ErrAwake) || ctx.Err() != nil {
				return "", true, err
			} else if none := errors.Is(err, homes.ErrKeyless); err != nil && !none {
				told, as = Unread, homes.Barred
				if !meant {
					return "", true, &Unmeant{Node: claim.OfferedTo, Unknown: letters.Printed(err.Error())}
				}
			} else if none {
				told, as = owned(err), homes.Barred
				if !meant {
					return "", true, &Unmeant{Node: claim.OfferedTo, Keyless: true, CutOff: errors.As(err, new(*homes.CutOff))}
				}
			}
		}
		if err := e.asks(ctx, func() error { return e.back(ctx, row, "") }); errors.Is(err, replica.ErrElsewhere) {
			return "", false, nil // It was taken at this moment.
		} else if err != nil {
			return "", true, err
		}
		e.since(row, "by its operator's word, as the other node had not taken it")
		return told, true, e.stays(ctx, t, row, as)
	}
	is, why, err := e.wonders(ctx, t, claim.Owner, row.Predecessor+1)
	if err != nil {
		return "", true, err
	}
	if is == has {
		return "", true, fmt.Errorf("the node %s says that the home is there: %w", claim.Owner, replica.ErrHanded)
	}
	if !*opens {
		if err := e.Homes.Keys(ctx, row.Home); errors.Is(err, homes.ErrKeyless) {
			return barred(keyed{cutOff: errors.As(err, new(*homes.CutOff))}.lacks())
		} else if err != nil && !late {
			return "", false, nil // It is asked again.
		} else if err != nil {
			return barred("whether what is here opens the home is not known: " + letters.Printed(err.Error()))
		}
		*opens = true
	}
	switch {
	case claim.OfferedTo != e.self && stood < e.Silent && late:
		return barred("somebody is at work on the home, by its claim")
	case claim.OfferedTo != e.self && stood < e.Silent:
		return "", false, nil
	}
	if claim.OfferedTo != e.self {
		if is == silent && !meant {
			return "", true, &Unmeant{Node: claim.Owner}
		}
		e.Log.Warn("a home is taken by its operator's word from the node that has it by its claim", "transfer", row.ID, "home", row.Home, "node", claim.Owner, "answered", is == hasNot, "why", why)
		if err := e.Group.Take(ctx, row.Home, version); errors.Is(err, replica.ErrMoved) {
			return "", false, nil
		} else if err != nil {
			return "", true, err
		}
	}
	err = e.Homes.Renews(ctx, row.Home)
	if err == nil {
		err = e.Homes.Arrive(ctx, row.Home)
	}
	if err != nil {
		if told, _, failed := barred("it did not open here"); failed != nil {
			return told, true, errors.Join(err, failed)
		}
		return "", true, fmt.Errorf("%w. It is barred here: `cyfr-hostd node unbar` with this home begins anew, and `cyfr-hostd home remove` takes away what is here of it", err)
	}
	if told = Taken; is == hasNot {
		told = Stays
	}
	return told, true, e.opened(ctx, t, row)
}

// Ask has the node that has a home by its claim be asked whether it does, by this node's operator:
// of a home of which something is here, and with which nothing is under way. There is a transfer of
// it by that.
func (e *Transfers) Ask(home string) error {
	rows, err := e.Rows.Homes()
	if err != nil {
		return err
	}
	if i := slices.IndexFunc(rows, func(row store.Home) bool { return row.ID == home }); i >= 0 {
		_, err = e.asksOf(rows[i])
	}
	return err
}
