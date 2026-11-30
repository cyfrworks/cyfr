// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"fmt"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
)

// linesWith is every line of log holding part.
func linesWith(log *testLog, part string) []string {
	var lines []string
	for _, line := range log.all() {
		if strings.Contains(line, part) {
			lines = append(lines, line)
		}
	}
	return lines
}

// An end the keeper read from the runner's own group's counters as its
// bound is logged as one, naming the bound, the spawn and the exit; an end
// by SIGSYS is logged as one outside the runner's filter; and an end for
// the machine's memory or either, or by any other code or signal, is
// logged as neither.
func TestARunnersEndAtItsBoundOrBySIGSYSIsLoggedAsSuchAndNoOtherIs(t *testing.T) {
	code := 137
	sigsys, sigkill := "SIGSYS", "SIGKILL"
	const spawn = "spawn_4f3c2a1e"
	for _, c := range []struct {
		why  string
		exit protocol.Exited
		// want is the line, the runner's id in its %s; "" for none.
		want string
	}{
		{"at its bound", protocol.NewExited(spawn, &code, nil, ptr(protocol.MemoryCap)),
			"warning: runner %s was ended at its memory bound of 402653184 bytes (spawn spawn_4f3c2a1e, status 137)"},
		{"by SIGKILL at its bound", protocol.NewExited(spawn, nil, &sigkill, ptr(protocol.MemoryCap)),
			"warning: runner %s was ended at its memory bound of 402653184 bytes (spawn spawn_4f3c2a1e, signal SIGKILL)"},
		{"by SIGSYS at its bound", protocol.NewExited(spawn, nil, &sigsys, ptr(protocol.MemoryCap)),
			"warning: runner %s was ended at its memory bound of 402653184 bytes (spawn spawn_4f3c2a1e, signal SIGSYS)"},
		{"by SIGSYS", protocol.NewExited(spawn, nil, &sigsys, nil),
			"error: runner %s was ended by SIGSYS, a system call outside its filter: a call its list lacks or a guest past its sandbox, either worth a report (spawn spawn_4f3c2a1e, signal SIGSYS)"},
		{"by SIGSYS for the machine's memory", protocol.NewExited(spawn, nil, &sigsys, ptr(protocol.MemoryMachine)),
			"error: runner %s was ended by SIGSYS, a system call outside its filter: a call its list lacks or a guest past its sandbox, either worth a report (spawn spawn_4f3c2a1e, signal SIGSYS)"},
		{"for the machine's memory", protocol.NewExited(spawn, &code, nil, ptr(protocol.MemoryMachine)), ""},
		{"for either memory", protocol.NewExited(spawn, &code, nil, ptr(protocol.MemoryEither)), ""},
		{"status 137", protocol.NewExited(spawn, &code, nil, nil), ""},
		{"by SIGKILL", protocol.NewExited(spawn, nil, &sigkill, nil), ""},
	} {
		t.Run(c.why, func(t *testing.T) {
			k := newPoolKeeper(t)
			k.memory = 402_653_184
			p := startPool(t, k)
			h := p.attached("ath_a", "exec_1")
			k.neverRetired(h.ID(), func() {
				ps := p.spawnOf(h)
				ps.inject(keeperclient.Event{Kind: keeperclient.EventControlClosed})
				ps.inject(keeperclient.Event{Kind: keeperclient.EventExited, Exit: c.exit})
				if g := p.gone(h); g.Kind != GoneExited {
					t.Fatalf("the runner ended %+v", g)
				}
			})
			p.left(h)
			var want []string
			if c.want != "" {
				want = []string{fmt.Sprintf(c.want, h.ID())}
			}
			got := append(linesWith(p.log, "was ended at its memory bound"), linesWith(p.log, "was ended by SIGSYS")...)
			equal(t, "the end's lines", got, want)
		})
	}
}

// A keeper that cannot bound a runner's memory is logged once for each run
// of its refusals, naming the runner and what the deployment lacks; a
// runner started ends the run, and the next refusal begins another.
func TestAKeeperThatCannotBoundARunnersMemoryIsLoggedOnceForEachRunOfRefusals(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: protocol.CodeMemoryUnavailable}
	p := startPool(t, k)
	const line = "error: runner %s was not started: " +
		"cyfr-locus cannot bound a runner's memory and CPU in this container, so it starts none: start the locus service " +
		"with the security option writable-cgroups=true (Docker Engine 28 or later on a cgroup v2 host whose memory and cpu " +
		"controllers reach the container)"
	if want := workerapi.KeeperRefusal(protocol.CodeMemoryUnavailable, nil).Message; !strings.HasSuffix(line, want) {
		t.Fatalf("the refusal's message is %q", want)
	}
	notStarted := func() []string { return linesWith(p.log, " was not started: ") }
	p.waitUntil("two refusals", func() bool { return k.refused() >= 2 })
	first := notStarted()
	if len(first) != 1 || !matchesRunner(first[0], line) {
		t.Fatalf("the first run of refusals logged %q", first)
	}

	k.set(func(k *poolKeeper) { k.refuseSpawn = nil })
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
	k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: protocol.CodeMemoryUnavailable} })
	refused := k.refused()
	p.take("ath_a", "exec_1")
	p.waitUntil("two refusals more", func() bool { return k.refused() >= refused+2 })
	second := notStarted()
	if len(second) != 2 || second[0] != first[0] || !matchesRunner(second[1], line) || second[1] == first[0] {
		t.Fatalf("the second run of refusals logged %q", second)
	}
}

// The not-started line is logged once until a runner attaches, whatever
// other refusal comes between.
func TestTheNotStartedLineIsLoggedOnceUntilARunnerAttachesThoughAnotherRefusalComesBetween(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: protocol.CodeMemoryUnavailable}
	p := startPool(t, k)
	for _, reason := range []string{protocol.CodeMemoryUnavailable, protocol.CodeCapacity, protocol.CodeMemoryUnavailable} {
		k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: reason} })
		p.waitUntil(reason, func() bool {
			r := p.pool.Status().Refusal
			return r != nil && r.Reason == reason
		})
	}
	if got := len(linesWith(p.log, " was not started: ")); got != 1 {
		t.Fatalf("logged %d times while no runner attached, want 1", got)
	}
}

// Nor does a runner's release end the run, though it ends the refusal the
// pool remembers, nor a spawn the keeper made whose runner ends before it
// attaches.
func TestTheNotStartedLineIsLoggedOnceThoughARunnerIsReleasedOrEndsBeforeItAttaches(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	notStarted := func() int { return len(linesWith(p.log, " was not started: ")) }
	releases := func() int { return len(linesWith(p.log, "a runner's release ends the keeper's refusal")) }
	// The pool remembers the refusal once it has heard it, and logs the
	// line before it does.
	refused := func(what string) {
		p.waitUntil(what, func() bool {
			r := p.pool.Status().Refusal
			return r != nil && r.Reason == protocol.CodeMemoryUnavailable
		})
	}
	busy := p.attachedAfter(func() {
		k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: protocol.CodeMemoryUnavailable} })
	}, "ath_a", "exec_1")
	refused("the first refusal")
	if n := notStarted(); n != 1 {
		t.Fatalf("the first refusal logged %d lines", n)
	}

	p.say(busy, "exit 0")
	p.waitUntil("the release's end of the refusal", func() bool { return releases() == 1 })
	refused("a refusal after the release")
	if n := notStarted(); n != 1 {
		t.Fatalf("after a release, %d lines", n)
	}

	k.set(func(k *poolKeeper) { k.refuseSpawn, k.unattached = nil, true })
	p.waitUntil("a spawn that ended before it attached, released", func() bool { return releases() >= 2 })
	k.set(func(k *poolKeeper) {
		k.refuseSpawn, k.unattached = &spawnRefusal{code: protocol.CodeMemoryUnavailable}, false
	})
	refused("a refusal after it")
	if n := notStarted(); n != 1 {
		t.Fatalf("after a spawn that ended before it attached, %d lines", n)
	}
}

// matchesRunner is whether got is format with some runner's id.
func matchesRunner(got, format string) bool {
	before, after, _ := strings.Cut(format, "%s")
	id, ok := strings.CutPrefix(got, before)
	if !ok {
		return false
	}
	id, ok = strings.CutSuffix(id, after)
	return ok && id != "" && !strings.ContainsAny(id, " :")
}
