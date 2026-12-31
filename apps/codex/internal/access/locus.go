// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"fmt"
	"strings"
	"time"
)

const (
	// LocusDeadline bounds the wait for a Locus that neither answers nor
	// refuses: twice what its health check takes to call it unhealthy
	// (Dockerfile.locus).
	LocusDeadline = 2 * time.Minute
	// locusQuiet is how long a wait for Locus goes on before it is said.
	locusQuiet = 10 * time.Second
)

// LocusDown is how a stack's Locus stands that does not run: without it CYFR
// is open, and nothing runs in it.
type LocusDown struct {
	// Refused is a Locus that ended by its own refusal, which no wait mends.
	Refused bool
	// Stands is what was seen of its container, and Said the last fault it
	// logged of that run, "" where it logged none.
	Stands, Said string
	// Container is its container's name.
	Container string
}

// Why is the sentence of it, without its full stop.
func (d *LocusDown) Why() string {
	switch said := strings.TrimRight(d.Said, "."); {
	case d.Refused && said != "":
		return "Its Locus refuses to start: " + said
	case d.Refused:
		return "Its Locus refuses to start, and `docker logs " + d.Container + "` shows why"
	case said != "":
		return "Its Locus is not up (" + d.Stands + "), and last said: " + said
	}
	return "Its Locus is not up (" + d.Stands + "), and `docker logs " + d.Container + "` shows what it did"
}

// AwaitLocus waits until the stack's Locus is up, which its health check says,
// or refuses to start, or has done neither within limit, once at the least. It
// answers nil for one that is up and for a stack that has none. waiting, where
// it is given, is called once where the wait takes longer than a start does. An
// end of ctx ends the wait.
func (e *Engine) AwaitLocus(ctx context.Context, limit time.Duration, waiting func()) *LocusDown {
	began := e.now()
	for {
		down, since, settled := e.locusStands(ctx)
		if down == nil {
			return nil
		}
		// said is down with what Locus logged of the run that was seen. One that
		// was seen as it refuses runs yet, and its log has it already.
		said := func() *LocusDown {
			if since != "" {
				fault := e.lastSaid(ctx, down.Container, []string{"--since", since}, locusFault)
				why, refused := strings.CutPrefix(fault, refusing)
				down.Refused, down.Said = down.Refused || refused, e.redactor().text(why)
			}
			return down
		}
		if settled || !e.now().Before(began.Add(limit)) {
			return said()
		}
		if waiting != nil && !e.now().Before(began.Add(locusQuiet)) {
			waiting()
			waiting = nil
		}
		if err := e.sleep(ctx, ReadsApart); err != nil {
			return said()
		}
	}
}

// locusStands is one look at the stack's Locus: nil for one that is up or that
// the stack does not have, since when the run that was seen goes, and settled
// where waiting changes nothing.
func (e *Engine) locusStands(ctx context.Context) (down *LocusDown, since string, settled bool) {
	cs, err := e.observe(ctx)
	if err != nil {
		return &LocusDown{Stands: e.redactor().text(err.Error()), Container: locusService}, "", false
	}
	name, ok := containerOf(cs, locusService)
	if !ok {
		return nil, "", true
	}
	down = &LocusDown{Container: name}
	st, err := e.containerState(ctx, name)
	switch {
	case err != nil:
		down.Stands = err.Error()
		return down, "", false
	case st.Status != "running":
		down.Refused = st.ExitCode == exitRefused
		down.Stands = fmt.Sprintf("it ended with status %d", st.ExitCode)
		settled = down.Refused || !running(st.Status)
	case st.Health == nil || st.Health.Status == "healthy":
		return nil, "", true
	case st.Health.Status == "starting":
		down.Stands = "it is starting"
	default:
		down.Stands = "it does not answer"
	}
	return down, st.StartedAt, settled
}

// The beginnings of the lines Locus says a fault on: its keeper's, and those of
// a role that refuses to start. refusing is how the keeper's own refusal goes on.
const (
	keeperFault = "[cyfr-locus] error: "
	roleFault   = "[Locus] FATAL: "
	refusing    = "refusing to start: "
)

// locusFault reads what a line of Locus's log says is wrong.
func locusFault(line string) (string, bool) {
	if why, ok := strings.CutPrefix(line, keeperFault); ok {
		return why, true
	}
	return strings.CutPrefix(line, roleFault)
}

// removeEndedLocus removes a Locus that Docker is starting again after its last
// run ended, so that a start makes it afresh: compose leaves such a container
// as it is, waiting out Docker's pause between two starts, and what refused it
// before may be mended.
func (e *Engine) removeEndedLocus(ctx context.Context) string {
	cs, err := e.observe(ctx)
	if err != nil {
		return err.Error()
	}
	for _, c := range cs {
		if c.Service == locusService && c.State == "restarting" {
			return e.stopRemove(ctx, []string{c.Name})
		}
	}
	return ""
}
