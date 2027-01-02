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

// LocusDown is how a stack's Locus stands that is not up as a whole.
type LocusDown struct {
	// Refused is a Locus that ended by its own refusal, which no wait mends.
	Refused bool
	// Runs is a Locus that runs: what it does not answer for yet is some of
	// its roles, and the others may do their work.
	Runs bool
	// Stands is what was seen of it where it did not refuse, and Said the last
	// fault it logged of that run, "" where it logged none.
	Stands, Said string
	// Container is its container's name.
	Container string
}

// Leaves is the sentence of what such a Locus leaves of a CYFR that is open,
// without its full stop.
func (d *LocusDown) Leaves() string {
	if d.Runs {
		return "CYFR is running, but not all reagents, programs and builds can run in it yet"
	}
	return "CYFR is running, but no reagents, programs or builds can run in it yet"
}

// Why is the sentence of why, without its full stop.
func (d *LocusDown) Why() string {
	switch said := strings.TrimRight(d.Said, "."); {
	case d.Refused && said != "":
		return "The part that runs them, locus, refuses to start: " + said
	case d.Refused:
		return "The part that runs them, locus, refuses to start, and `docker logs " + d.Container + "` shows why"
	case said != "":
		return d.Stands + ", and last said: " + said
	}
	return d.Stands + ", and `docker logs " + d.Container + "` shows what it did"
}

// AwaitLocus waits until the stack's Locus is up, which its health check says,
// or refuses to start, or has done neither within limit, once at the least. It
// answers nil for one that is up and for a stack that has none. waiting, where
// it is given, is called once where the wait takes longer than a start does. An
// end of ctx, and a Docker that does not say how it stands, are errors: neither
// tells anything of Locus.
func (e *Engine) AwaitLocus(ctx context.Context, limit time.Duration, waiting func()) (*LocusDown, error) {
	began := e.now()
	for {
		down, since, settled, err := e.locusStands(ctx)
		if down == nil && err == nil {
			return nil, nil
		}
		if ctx.Err() == nil && (settled || !e.now().Before(began.Add(limit))) {
			if err != nil {
				return nil, e.redactor().err(err)
			}
			// One that was seen as it refuses runs yet, and its log has it already.
			fault := e.lastSaid(ctx, down.Container, []string{"--since", since}, locusFault)
			why, refused := strings.CutPrefix(fault, refusing)
			down.Said = e.redactor().text(why)
			if refused {
				down.Refused, down.Runs = true, false
			}
			if ctx.Err() == nil {
				return down, nil
			}
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if waiting != nil && !e.now().Before(began.Add(locusQuiet)) {
			waiting()
			waiting = nil
		}
		if err := e.sleep(ctx, ReadsApart); err != nil {
			return nil, err
		}
	}
}

// locusStands is one look at the stack's Locus: nil for one that is up or that
// the stack does not have, since when the run that was seen goes, and settled
// where waiting changes nothing.
func (e *Engine) locusStands(ctx context.Context) (down *LocusDown, since string, settled bool, err error) {
	cs, err := e.observe(ctx)
	if err != nil {
		return nil, "", false, err
	}
	name, ok := containerOf(cs, locusService)
	if !ok {
		return nil, "", true, nil
	}
	st, err := e.containerState(ctx, name)
	if err != nil {
		return nil, "", false, err
	}
	down = &LocusDown{Container: name}
	switch {
	case st.Status != "running":
		down.Refused = st.ExitCode == ExitRefused
		down.Stands = fmt.Sprintf("The part that runs them, locus, ended with status %d", st.ExitCode)
		settled = down.Refused || !running(st.Status)
	case st.Health == nil || st.Health.Status == "healthy":
		return nil, "", true, nil
	case st.Health.Status == "starting":
		down.Runs, down.Stands = true, "The part that runs them, locus, is still starting"
	default:
		down.Runs, down.Stands = true, "A part of locus, which runs them, does not answer"
	}
	return down, st.StartedAt, settled, nil
}

// The beginnings of the lines Locus says a fault on: its keeper's, its guard's,
// and those of a role that refuses to start. refusing is how the keeper's own
// refusal goes on.
const (
	keeperFault = "[cyfr-locus] error: "
	guardFault  = "[cyfr-guard] error: "
	roleFault   = "[Locus] FATAL: "
	refusing    = "refusing to start: "
)

// locusFault reads what a line of Locus's log says is wrong.
func locusFault(line string) (string, bool) {
	for _, begins := range []string{keeperFault, guardFault, roleFault} {
		if why, ok := strings.CutPrefix(line, begins); ok {
			return why, true
		}
	}
	return "", false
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
