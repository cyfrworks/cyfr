// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package admission

import "time"

// The pool's fixed numbers beside FloorBytes, each Prima.LocusPool's, which
// tests/fixtures/locus_pool.json carries to this package's test.
const (
	// FloorRunners is how many fresh runners the warm floor keeps.
	FloorRunners = 1
	// RoomWait is how long a start waits for room before it is refused:
	// the close's own wait (Prima.LocusBackends.close_wait_ms).
	RoomWait = 17 * time.Second
	// AllowanceFor is how long after its spawn a place is charged at least
	// its allowance; it is so charged from its place on.
	AllowanceFor = 10 * time.Second
	// StaleAfter is how long a place may go without a reading before it is
	// charged no less than its last charge.
	StaleAfter = 3 * time.Second
)

// Class is what a kind is charged and bounded as.
type Class int

// The classes: a runner (warm, run), a build, a session (program,
// terminal).
const (
	Runner Class = iota
	Build
	Session
)

// Kinds are every kind a place may be, with its class.
var Kinds = map[string]Class{
	"warm":     Runner,
	"run":      Runner,
	"build":    Build,
	"program":  Session,
	"terminal": Session,
}

// ComputerKind is the kind of a person's VM in the ledger (NewMachine): of
// its counter and of a refusal's holding of it, which hold what the VM
// holds beyond its sessions' readings. It is no place's kind, so no role
// places one: a counter or a holding carries one of Kinds or it
// (Prima.LocusPool's counter kinds, which tests/fixtures/locus_pool.json
// carries to this package's test).
const ComputerKind = "computer"

// FloorKind says whether only the floor's role places the kind: a runner's.
func FloorKind(kind string) bool {
	c, ok := Kinds[kind]
	return ok && c == Runner
}

// Allowance is what a start of the class is charged at least for its first
// AllowanceFor, and the room it needs.
func Allowance(c Class) uint64 {
	switch c {
	case Runner:
		return FloorBytes
	case Build:
		return 800 << 20
	default:
		return 384 << 20
	}
}

// BuildCapBytes is a build's memory bound. A runner's and a session's is
// half of W, never under its least: a runner's a base of its own, the most
// a runner holds of its own beside a guest at the ceiling
// (Prima.LocusPool's), and the reagents' hard ceiling together
// (Prima.Limits.Ceiling's), so a reagent at any cap an administrator may
// allow fits beside its runner; a session's its allowance.
const BuildCapBytes uint64 = 1 << 30

// LeastCapBytes is a runner's and a session's least memory bound: 416 MiB
// for a runner, its base of 160 MiB and the 256 MiB ceiling, and 384 MiB
// for a session.
var LeastCapBytes = map[Class]uint64{Runner: 416 << 20, Session: 384 << 20}

// DefaultRunners is how many runners the floor's role has where the
// keeper's setting of them (serve.Config.Runners) is absent, and what the
// direct launcher, which stands in for a keeper given nothing, answers as
// its pool's size. It is the keeper's alone: Prima.LocusPool has none.
const DefaultRunners = 8

// Processors are each class's processors, its spawns' cpu.max: a runner's
// the default of the keeper's setting of them (serve.RunnerProcessors).
var Processors = map[Class]uint64{Runner: 1, Build: 1, Session: 2}

// Limits are one spawn's bounds, which the keeper sets by its kind: its
// memory.max and its processors.
type Limits struct {
	MemoryBytes uint64
	Processors  uint64
}

// LimitsOf is the bounds of a spawn of the kind on a pool of work W, a
// runner's at runner processors.
func LimitsOf(kind string, work, runner uint64) Limits {
	c := Kinds[kind]
	memory := BuildCapBytes
	if c != Build {
		memory = max(work/2, LeastCapBytes[c])
	}
	processors := Processors[c]
	if c == Runner {
		processors = runner
	}
	return Limits{MemoryBytes: memory, Processors: processors}
}

// MachineBaseBytes and MachinePerGiBBytes make a person's VM's own
// allowance beside its first session's (MachineBytes).
const (
	MachineBaseBytes   uint64 = 340 << 20
	MachinePerGiBBytes uint64 = 20 << 20
)

// GuestCeilingBytes is the most memory a person's VM's guest is given
// (Prima.LocusPool's guest_bytes/1, which holds its reason).
const GuestCeilingBytes uint64 = 8 << 30

// GuestBytes is a person's VM's guest memory on a pool of rest bytes: all
// of it, at most GuestCeilingBytes.
func GuestBytes(rest uint64) uint64 { return min(rest, GuestCeilingBytes) }

// MachineBytes is a person's VM's own allowance for a guest of guest bytes
// (Prima.LocusPool's machine_bytes/1, which holds the measurements):
// MachineBaseBytes, and MachinePerGiBBytes a GiB of the guest, by the
// guest's whole MiB, so no guest's size overflows it.
func MachineBytes(guest uint64) uint64 {
	return MachineBaseBytes + MachinePerGiBBytes/1024*(guest>>20)
}
