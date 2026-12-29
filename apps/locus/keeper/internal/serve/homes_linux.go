// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"errors"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// What a home runs here, whichever role runs it, lasts no longer than the home
// is known here. The role that serves homes sees to it itself: it closes a
// home's stream before it ends its runs, so that nobody is told of them
// (runtime.Homes). A builds or a programs role, which its home asks under a key
// of its own and whose sessions' leases the home renews, is held to it here.

// homesEvery is how often the file of each home that has work here is read
// again: with the time its work takes to end, nothing of a home whose file is
// gone is left within 5 seconds.
var homesEvery = 2 * time.Second

// homeKnownFor is how long what a home's file last said is good for while the
// file cannot be read, for a reason that is not the file's own.
const homeKnownFor = 15 * time.Second

// homesRead is when each home's file was last read, and what the log was last
// told of why it did not.
type homesRead struct {
	mu   sync.Mutex
	at   map[string]time.Time
	told map[string]string
}

func (r *homesRead) lock() {
	r.mu.Lock()
	if r.at == nil {
		r.at, r.told = map[string]time.Time{}, map[string]string{}
	}
}

// servesHomes is whether homes have their files here. A Locus that has none is
// asked by whoever holds its roles' keys, and by nobody else.
func (s *server) servesHomes() bool { return s.locus.Name != "" }

// homeOf is the home that athanor is of, or "" for an id of a wire that names
// none: that is of whichever home has this Locus, and there while any does.
func homeOf(athanor string) string {
	home, _, _ := strings.Cut(athanor, "/")
	if home == athanor {
		return ""
	}
	return home
}

// knownAs is what home is known by here now, and false for one that is not. A
// file that cannot be read for a reason of this machine's says nothing of its
// home for homeKnownFor.
func (s *server) knownAs(home string) (key macenvelope.Key, known bool) {
	var err error
	if home == "" {
		err = s.cfg.Locus.Any()
	} else {
		key, err = s.cfg.Locus.Home(home)
	}
	r := &s.homes
	r.lock()
	defer r.mu.Unlock()
	switch at, read := r.at[home]; {
	case err == nil:
		r.at[home] = now()
		delete(r.told, home)
		return key, true
	case errors.Is(err, locushomes.ErrUnknownHome):
		delete(r.at, home)
		delete(r.told, home)
		return key, false
	default:
		s.tells(home, err)
		if errors.Is(err, locushomes.ErrUnread) || !read || now().Sub(at) >= homeKnownFor {
			delete(r.at, home)
			return key, false
		}
		return macenvelope.Key{}, true
	}
}

// tells the log why the file of home did not read, once for as long as that is
// why; s.homes.mu is held.
func (s *server) tells(home string, err error) {
	if why := err.Error(); s.homes.told[home] != why {
		s.homes.told[home] = why
		s.log.Error("the file of the home %s: %v", home, err)
	}
}

// admits is what the home of athanor is known by here, for a place of theirs,
// and false where it is not known. A place that is nobody's yet is let in.
func (s *server) admits(athanor string) (macenvelope.Key, bool) {
	if athanor == "" || !s.servesHomes() {
		return macenvelope.Key{}, true
	}
	return s.knownAs(homeOf(athanor))
}

// unadmitted refuses what req asks for a home that is not known here.
func (s *server) unadmitted(c *client, req *protocol.Request) {
	s.log.Warn("%s %s of role %s refused: no such home is known here", req.Type, req.ID, c.role.spec.Name)
	s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnknownHome))
}

// watchHomes ends the work of homes that are known here no more, until stop
// closes.
func (s *server) watchHomes(stop <-chan struct{}) {
	tick := time.NewTicker(homesEvery)
	defer tick.Stop()
	for {
		select {
		case <-stop:
			return
		case <-tick.C:
			s.endUnknown()
		}
	}
}

// endUnknown ends, with no grace, every spawn of a home that is known here no
// more, or by another secret than when its place was made, of each role but the
// one that serves homes, and has no place of its that waits for a spawn be named
// by one. Its person's VM ends once the
// last session in it has. A spawn that is being made as this looks is met the
// next time.
func (s *server) endUnknown() {
	if !s.servesHomes() {
		return
	}
	homes := map[string][]*place{}
	s.mu.Lock()
	for _, r := range s.roles {
		if r.client == nil || r.spec.Homes {
			continue
		}
		for _, p := range r.client.places {
			if p.whose.Athanor != "" {
				home := homeOf(p.whose.Athanor)
				homes[home] = append(homes[home], p)
			}
		}
	}
	machines := map[string][]*machine{}
	for athanor, m := range s.vms {
		home := homeOf(athanor)
		machines[home] = append(machines[home], m)
		if _, has := homes[home]; !has {
			homes[home] = nil
		}
	}
	s.mu.Unlock()
	for home, places := range homes {
		key, known := s.knownAs(home)
		var ended []*spawn
		s.mu.Lock()
		for _, p := range places {
			if known && p.known.Zero() {
				p.known = key
			}
			if known && (key.Zero() || p.known.Equal(key)) {
				continue
			}
			p.unknown = true
			if p.spawn != nil {
				ended = append(ended, p.spawn)
			}
		}
		s.mu.Unlock()
		if len(ended) > 0 {
			s.log.Warn("the home %s is known here no more, or by another secret: %d of its spawns end", home, len(ended))
		}
		for _, sp := range ended {
			s.retire(sp, 0, true)
		}
		if !known {
			for _, m := range machines[home] {
				s.endMachine(m, "its home is known here no more")
			}
		}
	}
}
