// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package homekeys is what a role knows the homes it is asked by: a key of each,
// which the keeper makes for that role alone from the home's file
// (locushomes.RoleKey), and for how long that word is good. A role holds no list
// of homes and no secret of one. It asks the keeper after the home that somebody
// says to be (Keys.Of), and after each home that has anything there again and
// again (Keys.Until), so that nothing of a home whose file is gone or another is
// left within 5 seconds, and nobody has anything there on a word that could not
// be said again.
package homekeys

import (
	"context"
	"errors"
	"fmt"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	// Every is how often a home that has something here is asked after again: one
	// whose file is gone has nothing here within 5 seconds.
	Every = 4 * time.Second
	// Again is how soon it is asked after again where the keeper did not say.
	Again = time.Second
	// GoodFor is how long the keeper's word is good for where it does not say it
	// again: as long as a home that is not heard has anything here.
	GoodFor = locusstream.EndsAfterMs * time.Millisecond
	// LooksEvery is how often the time that is left is looked at at the most: a
	// machine that slept shows by then.
	LooksEvery = time.Second
	// askedWithin is how long the keeper has to say what a home is known by.
	askedWithin = 4 * time.Second
	// atOnce is how many questions after a home somebody only says to be are out
	// at once: whoever reaches a role's port can ask one.
	atOnce = 64
)

// ErrUnknown is a home this Locus has not, or no more.
var ErrUnknown = errors.New("homekeys: no such home")

// ErrUnread is the ErrUnknown of a home whose file is there and not as it should
// be: it has not gone, and may be who it was once the file is mended.
var ErrUnread = fmt.Errorf("%w: its file is not as it should be", ErrUnknown)

// Why a home is known no more (Keys.Until).
const (
	Gone    = "the home's file is gone"
	Unread  = "the home's file is not as it should be"
	Another = "the home is known by another key"
	Unsaid  = "nobody could say for too long that the home is known here"
)

// WhyUnknown is Gone or Unread, for err an ErrUnknown.
func WhyUnknown(err error) string {
	if errors.Is(err, ErrUnread) {
		return Unread
	}
	return Gone
}

// Keeper is what the keys are asked of: a role's client of its keeper.
type Keeper interface {
	Ask(ctx context.Context, req protocol.Request) (any, error)
}

// Keys are what a role's homes are known by there.
type Keys struct {
	keeper  Keeper
	service string
	asking  chan struct{}
	// Clock, Every and Again are SinceStart and the package's own, or a test's,
	// set before the first question.
	Clock        func() time.Duration
	Every, Again time.Duration
}

// New are the keys the keeper has for the role that asks it, whose own id is
// service, "" for a role that has none.
func New(keeper Keeper, service string) *Keys {
	return &Keys{keeper: keeper, service: service, asking: make(chan struct{}, atOnce), Clock: SinceStart, Every: Every, Again: Again}
}

// SinceStart is the time since the machine started, which goes on while it
// sleeps: what ran out meanwhile is not taken for what was just said.
func SinceStart() time.Duration {
	var t unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_BOOTTIME, &t); err != nil {
		panic(err)
	}
	return time.Duration(t.Nano())
}

// Known is what a home is known by: its key for the role, and when the keeper
// was asked for it.
type Known struct {
	Key  macenvelope.Key
	Said time.Duration
}

// Of is what home, which somebody says to be, is known by now, ErrUnknown for one
// this Locus has not, and another error where the keeper cannot say.
func (k *Keys) Of(ctx context.Context, home string) (Known, error) {
	select {
	case k.asking <- struct{}{}:
		defer func() { <-k.asking }()
	case <-ctx.Done():
		return Known{}, ctx.Err()
	}
	return k.ask(ctx, home)
}

// ask asks the keeper, which reads the home's file as it is then. It has
// askedWithin to say, and a while longer where it holds whoever asks it
// (keeperclient.ChannelWriteBound): what it says after ctx is no answer.
func (k *Keys) ask(ctx context.Context, home string) (Known, error) {
	said := k.Clock()
	within, cancel := context.WithTimeout(ctx, askedWithin)
	defer cancel()
	reply, err := k.keeper.Ask(within, protocol.Request{Type: protocol.TypeHomeKey, HomeID: home, Service: k.service})
	var refused *keeperclient.Refusal
	switch {
	case errors.As(err, &refused) && refused.Code == protocol.CodeUnknownHome:
		return Known{}, ErrUnknown
	case errors.As(err, &refused) && refused.Code == protocol.CodeUnreadHome:
		return Known{}, ErrUnread
	case err != nil:
		return Known{}, err
	case ctx.Err() != nil:
		return Known{}, ctx.Err()
	}
	keyed, ok := reply.(protocol.HomeKeyed)
	if !ok {
		return Known{}, errors.New("homekeys: the keeper answered with another reply")
	}
	key, ok := macenvelope.DecodeRoot(string(keyed.Key))
	if !ok {
		return Known{}, errors.New("homekeys: the keeper gave no key")
	}
	return Known{Key: key, Said: said}, nil
}

// Until waits until home is known here no more as known says, and answers why:
// its file is gone or not as it should be, says another key, or could not be
// read for GoodFor. It answers "" once ctx is over. A keeper that does not
// answer, or could not read the file, says nothing of the home, and is asked
// again sooner. The time of its last word is told here whatever the keeper does,
// which may hold whoever asks it for longer than they have, as while it does not
// read its channel, and is asked once at a time.
func (k *Keys) Until(ctx context.Context, home string, known Known) string {
	type word struct {
		known Known
		err   error
	}
	words, asking := make(chan word, 1), false
	ask := time.NewTimer(k.Every)
	defer ask.Stop()
	for {
		left := GoodFor - (k.Clock() - known.Said)
		if left <= 0 {
			return Unsaid
		}
		select {
		case <-ask.C:
			if !asking {
				asking = true
				go func() {
					now, err := k.ask(ctx, home)
					words <- word{now, err}
				}()
			}
		case w := <-words:
			asking = false
			switch {
			case errors.Is(w.err, ErrUnknown):
				return WhyUnknown(w.err)
			case w.err != nil:
				ask.Reset(k.Again)
			case !known.Key.Equal(w.known.Key):
				return Another
			case k.Clock()-known.Said >= GoodFor:
				// It came once that time was over, which it does not begin again.
				return Unsaid
			default:
				known.Said = w.known.Said
				ask.Reset(k.Every)
			}
		case <-time.After(min(left, LooksEvery)):
		case <-ctx.Done():
			return ""
		}
	}
}
