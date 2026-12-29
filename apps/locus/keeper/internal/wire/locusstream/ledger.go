// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusstream

import "slices"

// Ledger is what one end knows of a stream whose hello was welcomed: which
// exchanges are open and how much each end may send. What this end sends is
// written down here as it goes (Sends), and what the other sends is held to
// it (Takes). It is one goroutine's at a time.
type Ledger struct {
	own  End
	open map[uint32]*exchange
	// last is the last exchange each end opened, or 0, and count how many
	// each has open.
	last  [2]uint32
	count [2]int
	// may is how much each end may send in all exchanges.
	may [2]uint64
}

// exchange is one that is open: what of its question is still to come, how
// it is answered, and how much each end may still send in it.
type exchange struct {
	asked    uint64
	answered bool
	// left is what of an answer of a declared length is still to come, nil
	// for one that goes on until its end.
	left *uint64
	may  [2]uint64
}

// Took is what a frame of the other end's is to this one.
type Took struct {
	// Late is a frame of an exchange that is over here, which was on its
	// way. Of data the connection's credit is still to be given back.
	Late bool
	// Whole is that nothing more of the exchange comes from the other end:
	// its question is whole, or its answer is.
	Whole bool
}

// NewLedger is the ledger of the end own at a stream's start.
func NewLedger(own End) *Ledger {
	return &Ledger{own: own, open: map[uint32]*exchange{}, may: [2]uint64{ConnectionCredit, ConnectionCredit}}
}

// Next is the exchange this end opens next, and false once it has no number
// left: the stream is then over, and another begins at the first.
func (l *Ledger) Next() (uint32, bool) {
	last := l.last[l.own]
	switch {
	case last == 0:
		return l.own.first(), true
	case last > ^uint32(0)-2:
		return 0, false
	}
	return last + 2, true
}

// IsOpen is whether exchange is open.
func (l *Ledger) IsOpen(exchange uint32) bool { return l.open[exchange] != nil }

// Count is how many exchanges by opened that are open.
func (l *Ledger) Count(by End) int { return l.count[by] }

// Open are the exchanges that are open, in their order.
func (l *Ledger) Open() []uint32 {
	out := make([]uint32, 0, len(l.open))
	for exchange := range l.open {
		out = append(out, exchange)
	}
	slices.Sort(out)
	return out
}

// MaySend is how much this end may send in exchange now.
func (l *Ledger) MaySend(exchange uint32) uint64 {
	it := l.open[exchange]
	if it == nil {
		return 0
	}
	return min(it.may[l.own], l.may[l.own])
}

// Sends writes down what this end sends, and refuses what it may not.
func (l *Ledger) Sends(f Frame) error {
	_, err := l.goes(l.own, f)
	return err
}

// Takes holds the other end to what it may send.
func (l *Ledger) Takes(f Frame) (Took, error) { return l.goes(l.own.other(), f) }

// goes is f, which by sends.
func (l *Ledger) goes(by End, f Frame) (Took, error) {
	if f.Says == nil {
		return l.data(by, f.Exchange, uint64(len(f.Data)))
	}
	says := f.Says
	switch {
	case f.Exchange == 0 && says.Ping:
		return Took{}, nil
	case f.Exchange == 0 && says.Credit != nil:
		// Who gives credit lends it to the other.
		return Took{}, lend(&l.may[by.other()], *says.Credit, ConnectionCredit)
	case f.Exchange == 0:
		return Took{}, ErrOutOfOrder
	case says.Open != nil:
		return l.opens(by, f.Exchange, *says.Open)
	}
	whose := endOf(f.Exchange)
	if f.Exchange > l.last[whose] {
		return Took{}, ErrOutOfOrder
	}
	it := l.open[f.Exchange]
	if it == nil {
		return Took{Late: true}, nil
	}
	whole := false
	switch {
	case says.Credit != nil:
		if err := lend(&it.may[by.other()], *says.Credit, ExchangeCredit); err != nil {
			return Took{}, err
		}
	case says.Answer != nil && whose != by && !it.answered:
		it.answered = true
		if n := says.Answer.Bytes; n != nil {
			left := *n
			it.left, whole = &left, left == 0
		}
	case says.End && whose != by && it.answered && it.left == nil, says.Cancel:
		whole = true
	default:
		return Took{}, ErrOutOfOrder
	}
	if whole {
		l.over(f.Exchange)
	}
	return Took{Whole: whole}, nil
}

func (l *Ledger) over(exchange uint32) {
	delete(l.open, exchange)
	l.count[endOf(exchange)]--
}

func (l *Ledger) opens(by End, number uint32, open Open) (Took, error) {
	switch {
	case endOf(number) != by || number <= l.last[by]:
		return Took{}, ErrOutOfOrder
	case l.count[by] >= MaxExchanges:
		return Took{}, ErrTooMany
	}
	l.last[by] = number
	l.count[by]++
	l.open[number] = &exchange{asked: open.Bytes, may: [2]uint64{ExchangeCredit, ExchangeCredit}}
	return Took{Whole: open.Bytes == 0}, nil
}

func (l *Ledger) data(by End, number uint32, n uint64) (Took, error) {
	whose := endOf(number)
	if number > l.last[whose] {
		return Took{}, ErrOutOfOrder
	}
	if n > l.may[by] {
		return Took{}, ErrPastCredit
	}
	l.may[by] -= n
	it := l.open[number]
	if it == nil {
		return Took{Late: true}, nil
	}
	if n > it.may[by] {
		return Took{}, ErrPastCredit
	}
	it.may[by] -= n
	left := &it.asked
	switch {
	case whose == by:
	case !it.answered:
		return Took{}, ErrOutOfOrder
	case it.left == nil:
		return Took{}, nil
	default:
		left = it.left
	}
	if n > *left {
		return Took{}, ErrPastLength
	}
	*left -= n
	if *left == 0 && whose != by {
		l.over(number)
	}
	return Took{Whole: *left == 0}, nil
}

// lend is n more of may, of which there is never more than most.
func lend(may *uint64, n, most uint64) error {
	if n == 0 || n > most || *may > most-n {
		return ErrPastCredit
	}
	*may += n
	return nil
}
