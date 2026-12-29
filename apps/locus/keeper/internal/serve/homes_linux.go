// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"errors"
	"maps"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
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

// unknownEndWait bounds the end of a person's VM whose home is known here no
// more, from when that is seen until its VMM is killed, whatever its guest says:
// beside homesEvery, it is over within the same 5 seconds.
const unknownEndWait = 2500 * time.Millisecond

// unknownReleaseWait is how much of that its guest has to release the sessions
// in it, before it is asked to end with them.
const unknownReleaseWait = time.Second

// homeKnownFor is how long what a home's file last said is good for while the
// file cannot be read, for a reason that is not the file's own.
const homeKnownFor = 15 * time.Second

// homesRead is what each home's file last said, and when, and what the log was
// last told of why it did not read.
type homesRead struct {
	mu   sync.Mutex
	last map[string]homeRead
	told map[string]string
}

type homeRead struct {
	key macenvelope.Key
	at  time.Time
}

func (r *homesRead) lock() {
	r.mu.Lock()
	if r.last == nil {
		r.last, r.told = map[string]homeRead{}, map[string]string{}
	}
}

// servesHomes is whether homes have their files here. A Locus that has none is
// asked by whoever holds its roles' keys, and by nobody else.
func (s *server) servesHomes() bool { return s.locus.Name != "" }

// homeOf is the home that athanor is of, or "" for an id of a wire that names
// none: that is of one of the homes that are known here, and nobody can say of
// which.
func homeOf(athanor string) string {
	home, _, _ := strings.Cut(athanor, "/")
	if home == athanor {
		return ""
	}
	return home
}

// knownBy is home, or each that is here where that is "", as they are known here
// now, each by its secret: none, where none is known here any more.
func (s *server) knownBy(home string) map[string]macenvelope.Key {
	homes := []string{home}
	if home == "" {
		homes = s.homesHere()
	}
	known := map[string]macenvelope.Key{}
	for _, home := range homes {
		if key, is := s.knownAs(home); is {
			known[home] = key
		}
	}
	return known
}

// homesHere are the homes with a file here, or those there were where this
// machine cannot say. What the file of one that is there no more last said is
// forgotten.
func (s *server) homesHere() []string {
	homes, err := s.cfg.Locus.Homes()
	s.homes.lock()
	defer s.homes.mu.Unlock()
	if err != nil {
		return slices.Collect(maps.Keys(s.homes.last))
	}
	maps.DeleteFunc(s.homes.last, func(home string, _ homeRead) bool { return !slices.Contains(homes, home) })
	return homes
}

// knownAs is the secret home is known by here now, and false for one that is not
// known. Where this machine cannot read its file, for a reason that is not the
// file's own, what it last said is good for homeKnownFor.
func (s *server) knownAs(home string) (key macenvelope.Key, known bool) {
	key, err := s.cfg.Locus.Home(home)
	r := &s.homes
	r.lock()
	defer r.mu.Unlock()
	switch last, read := r.last[home]; {
	case err == nil:
		r.last[home] = homeRead{key, now()}
		delete(r.told, home)
		return key, true
	case errors.Is(err, locushomes.ErrUnknownHome):
		delete(r.last, home)
		delete(r.told, home)
		return key, false
	default:
		s.tells(home, err)
		if errors.Is(err, locushomes.ErrUnread) || !read || now().Sub(last.at) >= homeKnownFor {
			delete(r.last, home)
			return key, false
		}
		return last.key, true
	}
}

// isKnown is whether one of the homes that known has is known here now by the
// secret it has there: what is of them all is of a home that is known still.
func isKnown(known, here map[string]macenvelope.Key) bool {
	for home, key := range known {
		if its, is := here[home]; is && its.Equal(key) {
			return true
		}
	}
	return false
}

// tells the log why the file of home did not read, once for as long as that is
// why; s.homes.mu is held.
func (s *server) tells(home string, err error) {
	if why := err.Error(); s.homes.told[home] != why {
		s.homes.told[home] = why
		s.log.Error("the file of the home %s: %v", home, err)
	}
}

// admits is what the homes athanor may be of are known by here, for a place of
// theirs, and false where none is known. A place that is nobody's yet is let in.
func (s *server) admits(athanor string) (map[string]macenvelope.Key, bool) {
	if athanor == "" || !s.servesHomes() {
		return nil, true
	}
	known := s.knownBy(homeOf(athanor))
	return known, len(known) > 0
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

// endUnknown ends, with no grace, every spawn whose home is known here no more,
// or by another secret than when its place was made, of each role but the one
// that serves homes, and has no place of its that waits for a spawn be named by
// one. A person's VM that was made for such a home ends with them
// (endUnknownMachine). A spawn that is still being made is its start's, which
// finds its place so and is refused (hold).
func (s *server) endUnknown() {
	if !s.servesHomes() {
		return
	}
	// What is of one home, or of none that is named, is looked at together.
	type work struct {
		places   []*place
		machines []*machine
	}
	all := map[string]*work{}
	of := func(athanor string) *work {
		home := homeOf(athanor)
		if all[home] == nil {
			all[home] = &work{}
		}
		return all[home]
	}
	s.mu.Lock()
	for _, r := range s.roles {
		if r.client == nil || r.spec.Homes {
			continue
		}
		for _, p := range r.client.places {
			if p.whose.Athanor != "" {
				w := of(p.whose.Athanor)
				w.places = append(w.places, p)
			}
		}
	}
	for athanor, m := range s.vms {
		w := of(athanor)
		w.machines = append(w.machines, m)
	}
	s.mu.Unlock()
	for home, w := range all {
		here := s.knownBy(home)
		var ended []*spawn
		s.mu.Lock()
		for _, p := range w.places {
			if isKnown(p.known, here) {
				continue
			}
			p.unknown = true
			if p.spawn != nil && s.spawns[p.spawn.id] == p.spawn {
				ended = append(ended, p.spawn)
			}
		}
		for _, m := range w.machines {
			s.endIfUnknown(m, here)
		}
		s.mu.Unlock()
		if len(ended) > 0 {
			s.log.Warn("the home %q is known here no more, or by another secret: %d of its spawns end", home, len(ended))
		}
		for _, sp := range ended {
			s.retire(sp, 0, true)
		}
	}
}

// unknownHome is why a VM ends that was made for a home that is known here no
// more, or by another secret.
const unknownHome = "the home it was made for is known here no more, or by another secret"

// endIfUnknown ends m (endUnknownMachine), where its end has not begun, unless
// one of the homes it was made for is known still, as known says they are now
// (admits). s.mu is held.
func (s *server) endIfUnknown(m *machine, known map[string]macenvelope.Key) {
	if !m.ending && s.servesHomes() && !isKnown(m.known, known) {
		s.endUnknownMachine(m)
	}
}

// endUnknownMachine ends m, made for a home that is known here no more, whatever
// is in it or holds it: nothing joins it, wakes it or has it sleep from here on.
// One asleep, or on its way there or back, is gone at once and its checkpoint
// with it: none of its programs runs, and its disk was whole before it was saved.
// One that runs has its sessions released with no grace, and is then asked to
// end, so that its person's disk is whole too; a guest that does neither in
// unknownEndWait is killed. One that boots is ended by its boot (bootMachine).
// s.mu is held.
func (s *server) endUnknownMachine(m *machine) {
	m.ending, m.asked = true, unknownHome
	m.wake()
	g := m.vm
	if g == nil {
		return
	}
	s.log.Warn("a person's VM ends: %s", unknownHome)
	if m.checkpoint != nil || m.handing != nil {
		go g.Kill()
		return
	}
	var sessions []*spawn
	for _, sp := range s.spawns {
		if sp.machine == m {
			sessions = append(sessions, sp)
		}
	}
	began := time.Now()
	go func() {
		for _, sp := range sessions {
			s.retire(sp, 0, true)
		}
		// Its guest's word that nothing of a session is left is enough: what it
		// wrote last is read in its role's time, which is not waited for.
		for _, sp := range sessions {
			until(sp.guestEnded, began.Add(unknownReleaseWait))
		}
		if how := g.End(time.Until(began.Add(unknownEndWait))); how != vm.EndAcknowledged {
			s.log.Warn("a person's VM's end was not acknowledged within %s: %s", unknownEndWait, how)
		}
	}()
}
